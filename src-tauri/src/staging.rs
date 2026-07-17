use crate::{hardware, wifi};
use serde_json::{json, Value};
use std::process::Command;

/**
 * Finalize the install configuration and hand the machine off to the Linux
 * staging environment on reboot.
 *
 * This command:
 * 1. Scrapes the current Wi-Fi credentials.
 * 2. Detects the primary GPU vendor.
 * 3. Reads the existing `install-config.json` from the temp directory and
 *    appends `wifiSSID`, `wifiPassword`, and `gpuVendor`.
 * 4. Writes the updated config back to disk.
 * 5. Configures the Windows BCD for a one-time boot into the staging EFI file
 *    and reboots.
 *
 * In debug builds the BCD/shutdown steps are skipped and a message is printed
 * to the console so development machines do not reboot unexpectedly.
 */
#[tauri::command]
pub fn finalize_and_stage() -> Result<(), String> {
    // 1. Gather runtime hardware/network data.
    let (ssid, password) = wifi::scrape_wifi_credentials()?;
    let gpu_vendor = hardware::detect_gpu()?;

    println!(
        "Collected staging data — SSID: {:?}, GPU: {}",
        ssid, gpu_vendor
    );

    // 2. Merge into the existing install config.
    let config_path = std::env::temp_dir().join("install-config.json");
    let mut config: Value = if config_path.exists() {
        let contents = std::fs::read_to_string(&config_path)
            .map_err(|e| format!("Failed to read {}: {e}", config_path.display()))?;
        serde_json::from_str(&contents)
            .map_err(|e| format!("Failed to parse {}: {e}", config_path.display()))?
    } else {
        json!({})
    };

    if let Some(obj) = config.as_object_mut() {
        obj.insert("wifiSSID".to_string(), json!(ssid));
        obj.insert("wifiPassword".to_string(), json!(password));
        obj.insert("gpuVendor".to_string(), json!(gpu_vendor));
    }

    let updated_json = serde_json::to_string_pretty(&config)
        .map_err(|e| format!("Failed to serialize updated config: {e}"))?;

    std::fs::write(&config_path, updated_json)
        .map_err(|e| format!("Failed to write {}: {e}", config_path.display()))?;

    println!("Finalized config written to {}", config_path.display());

    // 3. BCD hand-off and reboot (skipped in debug builds).
    stage_bcd_reboot()
}

/**
 * Configure a one-time boot entry pointing to the staging EFI file and reboot.
 *
 * In debug builds this function prints an interception message and returns
 * immediately. In release builds it performs the actual `bcdedit` and
 * `shutdown` calls.
 */
fn stage_bcd_reboot() -> Result<(), String> {
    if cfg!(debug_assertions) {
        println!(
            "DEBUG BUILD: BCD handoff and reboot intercepted to protect the development machine."
        );
        return Ok(());
    }

    // Copy the current Windows boot entry.
    let copy_output = Command::new("bcdedit")
        .args(["/copy", "{current}", "/d", "Kestrel Linux Staging"])
        .output()
        .map_err(|e| format!("Failed to run bcdedit /copy: {e}"))?;

    if !copy_output.status.success() {
        let stderr = String::from_utf8_lossy(&copy_output.stderr);
        return Err(format!("bcdedit /copy failed: {stderr}"));
    }

    let copy_stdout = String::from_utf8_lossy(&copy_output.stdout);
    let guid = parse_guid(&copy_stdout)?;
    println!("Created staging BCD entry {}", guid);

    // Point the new entry at the staging UEFI file on C:.
    run_bcdedit(&["/set", &guid, "device", "partition=C:"])?;
    run_bcdedit(&["/set", &guid, "path", "\\kestrel-stage\\bootx64.efi"])?;
    run_bcdedit(&["/set", &guid, "description", "Kestrel Linux Staging"])?;

    // Set it as the one-time boot sequence.
    run_bcdedit(&["/bootsequence", &guid])?;

    println!("Staging boot sequence configured; rebooting now.");

    // Immediate reboot.
    Command::new("shutdown")
        .args(["/r", "/t", "0"])
        .spawn()
        .map_err(|e| format!("Failed to initiate shutdown: {e}"))?;

    Ok(())
}

/** Run a single bcdedit command and surface any error. */
fn run_bcdedit(args: &[&str]) -> Result<(), String> {
    let output = Command::new("bcdedit")
        .args(args)
        .output()
        .map_err(|e| format!("Failed to run bcdedit {:?}: {e}", args))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("bcdedit {:?} failed: {stderr}", args));
    }
    Ok(())
}

/** Extract `{GUID}` from bcdedit's "entry was successfully copied" output. */
fn parse_guid(output: &str) -> Result<String, String> {
    let start = output
        .find('{')
        .ok_or("GUID start not found in bcdedit output")?;
    let end = output
        .find('}')
        .ok_or("GUID end not found in bcdedit output")?;
    Ok(output[start..=end].to_string())
}
