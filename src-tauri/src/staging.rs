use crate::{hardware, stage, wifi};
use serde_json::{json, Value};
use std::process::Command;

/**
 * Finalize the install configuration, build the staging partition, and hand
 * the machine off to the staged Fedora installer on reboot.
 *
 * Flow: scrape wifi + GPU -> merge into install-config.json -> build the
 * staging partition from the downloaded ISO (stage.rs) -> BCD one-time boot
 * entry pointing at the signed shim on the staging partition -> reboot.
 *
 * In debug builds the BCD/reboot steps are intercepted.
 */

fn integration_test_mode() -> bool {
    cfg!(feature = "integration-test")
}

#[tauri::command]
pub fn finalize_and_stage() -> Result<(), String> {
    // 1. Gather runtime hardware/network data.
    let (ssid, password) = if integration_test_mode() {
        wifi::scrape_wifi_credentials().unwrap_or_else(|e| {
            println!("INTEGRATION TEST MODE: Wi-Fi scrape failed ({e}); using empty credentials");
            (None, None)
        })
    } else {
        wifi::scrape_wifi_credentials()?
    };

    let gpu_vendor = if integration_test_mode() {
        hardware::detect_gpu().unwrap_or_else(|e| {
            println!("INTEGRATION TEST MODE: GPU detection failed ({e}); using Unknown");
            "Unknown".to_string()
        })
    } else {
        hardware::detect_gpu()?
    };

    println!("Collected staging data — SSID: {:?}, GPU: {}", ssid, gpu_vendor);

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

    // 3. Build the staging partition from the downloaded payload.
    let iso_path = std::env::temp_dir().join("kestrel-installer.iso");
    let staging_letter = stage::prepare_staging(&iso_path, &config_path)?;

    // 4. BCD hand-off and reboot (intercepted in debug builds).
    stage_bcd_reboot(&staging_letter)
}

/**
 * Configure a one-time boot entry pointing at the signed shim on the
 * staging partition, then reboot. Debug builds print and return instead.
 */
fn stage_bcd_reboot(staging_letter: &str) -> Result<(), String> {
    if cfg!(debug_assertions) {
        println!("DEBUG BUILD: staging prepared; BCD handoff and reboot intercepted.");
        return Ok(());
    }

    if integration_test_mode() {
        println!("INTEGRATION TEST MODE: BCD handoff and reboot intercepted.");
        return Ok(());
    }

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

    run_bcdedit(&["/set", &guid, "device", &format!("partition={staging_letter}:")])?;
    run_bcdedit(&["/set", &guid, "path", "\\EFI\\BOOT\\BOOTX64.EFI"])?;
    run_bcdedit(&["/set", &guid, "description", "Kestrel Linux Staging"])?;
    run_bcdedit(&["/bootsequence", &guid])?;

    // The BCD entry has resolved the partition; drop the temporary letter.
    stage::remove_drive_letter();

    println!("Staging boot sequence configured; rebooting now.");

    Command::new("shutdown")
        .args(["/r", "/t", "0"])
        .spawn()
        .map_err(|e| format!("Failed to initiate shutdown: {e}"))?;

    Ok(())
}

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

fn parse_guid(output: &str) -> Result<String, String> {
    let start = output.find('{').ok_or("GUID start not found in bcdedit output")?;
    let end = output.find('}').ok_or("GUID end not found in bcdedit output")?;
    Ok(output[start..=end].to_string())
}
