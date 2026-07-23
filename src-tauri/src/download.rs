use futures_util::StreamExt;
use std::path::Path;
use std::process::Command;
use tauri::Emitter;
use tokio::io::AsyncWriteExt;

/**
 * Fedora 44 KDE Desktop Live ISO, served by Fedora's own mirror network
 * (dl.fedoraproject.org redirects to a nearby mirror). Nothing for Kestrel
 * to build or host. KDE spin chosen: same desktop stack as Kinoite and the
 * broadest laptop driver coverage. Pinned respin (1.7) + pinned SHA256, so
 * a silent mirror swap fails loudly instead of staging a corrupt image.
 *
 * Override at compile time with KESTREL_PAYLOAD_URL (kept for future use).
 */
const DEFAULT_PAYLOAD_URL: &str =
    "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/KDE/x86_64/iso/Fedora-KDE-Desktop-Live-44-1.7.x86_64.iso";

/// SHA256 from Fedora-KDE-44-1.7-x86_64-CHECKSUM (PGP-signed by Fedora).
const PAYLOAD_SHA256: &str =
    "c8295961d4c41adbf785a31a17c21a971d3b7415fda72dcad0c11c49577bf03a";

/// Dummy ISO contents used by the integration-test feature. The staging step
/// only checks that the file exists, so a tiny marker file is enough to
/// exercise the flow without downloading ~4 GB.
const DUMMY_ISO_CONTENTS: &[u8] = b"KESTREL-INTEGRATION-TEST-ISO";

pub fn payload_url() -> &'static str {
    option_env!("KESTREL_PAYLOAD_URL").unwrap_or(DEFAULT_PAYLOAD_URL)
}

fn integration_test_mode() -> bool {
    cfg!(feature = "integration-test")
}

/**
 * Download the Fedora Live ISO payload into `dest`, streaming to disk with
 * progress callbacks, then verify the SHA256.
 *
 * The progress callback receives `(downloaded, total)` byte counts and can
 * forward them to a Tauri frontend, a test harness, or a no-op.
 */
pub async fn download_payload_to<F>(dest: &Path, mut on_progress: F) -> Result<String, String>
where
    F: FnMut(u64, u64),
{
    if integration_test_mode() {
        println!("INTEGRATION TEST MODE: writing dummy ISO to {}", dest.display());
        tokio::fs::write(dest, DUMMY_ISO_CONTENTS)
            .await
            .map_err(|e| format!("Failed to write dummy ISO {}: {e}", dest.display()))?;
        on_progress(DUMMY_ISO_CONTENTS.len() as u64, DUMMY_ISO_CONTENTS.len() as u64);
        return Ok(dest.to_string_lossy().into_owned());
    }

    let url = payload_url();

    let response = reqwest::get(url)
        .await
        .map_err(|e| format!("Failed to start payload download from {url}: {e}"))?;

    if !response.status().is_success() {
        return Err(format!(
            "Payload download from {url} failed with HTTP {}",
            response.status()
        ));
    }

    let total = response.content_length().unwrap_or(0);
    let mut file = tokio::fs::File::create(dest)
        .await
        .map_err(|e| format!("Failed to create {}: {e}", dest.display()))?;

    let mut stream = response.bytes_stream();
    let mut downloaded: u64 = 0;

    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|e| format!("Payload download interrupted: {e}"))?;
        file.write_all(&chunk)
            .await
            .map_err(|e| format!("Failed to write {}: {e}", dest.display()))?;
        downloaded += chunk.len() as u64;
        on_progress(downloaded, total);
    }

    file.flush()
        .await
        .map_err(|e| format!("Failed to flush {}: {e}", dest.display()))?;

    println!("Payload downloaded to {} ({} bytes)", dest.display(), downloaded);

    // Integrity check: a corrupt image must never reach the staging step.
    let hash_out = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-Command",
            &format!("(Get-FileHash -Algorithm SHA256 '{}').Hash", dest.display()),
        ])
        .output()
        .map_err(|e| format!("Failed to hash payload: {e}"))?;
    let actual = String::from_utf8_lossy(&hash_out.stdout)
        .trim()
        .to_lowercase();
    if actual != PAYLOAD_SHA256 {
        let _ = tokio::fs::remove_file(dest).await;
        return Err(format!(
            "Payload checksum mismatch (got {actual}); deleted the file. Retry the download."
        ));
    }

    Ok(dest.to_string_lossy().into_owned())
}

/**
 * Download the Fedora Live ISO payload into the system temp directory,
 * streaming to disk with progress events, then verify the SHA256.
 */
#[tauri::command]
pub async fn download_payload(app: tauri::AppHandle) -> Result<String, String> {
    let dest = std::env::temp_dir().join("kestrel-installer.iso");
    download_payload_to(&dest, |downloaded, total| {
        let _ = app.emit(
            "payload-download-progress",
            serde_json::json!({ "downloaded": downloaded, "total": total }),
        );
    })
    .await
}
