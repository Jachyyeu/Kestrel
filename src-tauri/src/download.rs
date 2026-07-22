use futures_util::StreamExt;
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

pub fn payload_url() -> &'static str {
    option_env!("KESTREL_PAYLOAD_URL").unwrap_or(DEFAULT_PAYLOAD_URL)
}

/**
 * Download the Fedora Live ISO payload into the system temp directory,
 * streaming to disk with progress events, then verify the SHA256.
 */
#[tauri::command]
pub async fn download_payload(app: tauri::AppHandle) -> Result<String, String> {
    let url = payload_url();
    let dest = std::env::temp_dir().join("kestrel-installer.iso");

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
    let mut file = tokio::fs::File::create(&dest)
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

        let _ = app.emit(
            "payload-download-progress",
            serde_json::json!({ "downloaded": downloaded, "total": total }),
        );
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
        let _ = std::fs::remove_file(&dest);
        return Err(format!(
            "Payload checksum mismatch (got {actual}); deleted the file. Retry the download."
        ));
    }

    Ok(dest.to_string_lossy().into_owned())
}
