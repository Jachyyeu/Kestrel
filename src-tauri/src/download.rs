use futures_util::StreamExt;
use tauri::Emitter;
use tokio::io::AsyncWriteExt;

/**
 * Production URL of the ~4 GB Linux Live ISO payload.
 *
 * Placeholder — point this at the real storage bucket before release, or
 * override it at compile time by setting the `KESTREL_PAYLOAD_URL`
 * environment variable when running `tauri build`.
 */
const DEFAULT_PAYLOAD_URL: &str = "https://your-storage-bucket.com/kestrel-installer.iso";

/**
 * Resolve the payload URL. A compile-time `KESTREL_PAYLOAD_URL` environment
 * variable takes precedence; otherwise the default constant above is used.
 */
pub fn payload_url() -> &'static str {
    option_env!("KESTREL_PAYLOAD_URL").unwrap_or(DEFAULT_PAYLOAD_URL)
}

/**
 * Download the Linux Live ISO payload into the system temp directory.
 *
 * The response is streamed to disk in chunks so the multi-GB file never has
 * to fit in memory. Progress is reported to the frontend via
 * `payload-download-progress` events carrying
 * `{ downloaded: u64, total: u64 }` (`total` is 0 when the server does not
 * send a Content-Length).
 *
 * Returns the absolute path of the downloaded ISO on success.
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

        // Best-effort progress notification; a dropped receiver is not fatal.
        let _ = app.emit(
            "payload-download-progress",
            serde_json::json!({ "downloaded": downloaded, "total": total }),
        );
    }

    file.flush()
        .await
        .map_err(|e| format!("Failed to flush {}: {e}", dest.display()))?;

    println!(
        "Payload downloaded to {} ({} bytes)",
        dest.display(),
        downloaded
    );
    Ok(dest.to_string_lossy().into_owned())
}
