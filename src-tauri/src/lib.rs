mod disk;
mod download;
mod hardware;
mod payments;
mod preflight;
mod stage;
mod staging;
mod wifi;

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_shell::init())
        .invoke_handler(tauri::generate_handler![
            preflight::run_preflight_checks,
            disk::shrink_c_drive,
            download::download_payload,
            payments::generate_stripe_session,
            staging::finalize_and_stage
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
