use std::process::Command;

/**
 * Detect the primary GPU vendor by querying WMI (Win32_VideoController).
 *
 * Returns one of "NVIDIA", "AMD", "Intel", or "Unknown". The detection is
 * done in PowerShell so the Rust side does not need to initialize COM or pull
 * in a WMI crate.
 */
pub fn detect_gpu() -> Result<String, String> {
    let script = r#"
$controller = Get-CimInstance Win32_VideoController | Select-Object -First 1
$name = if ($controller) { $controller.Name } else { "" }

if ($name -match 'NVIDIA') {
    "NVIDIA"
} elseif ($name -match 'AMD|Radeon|ATI') {
    "AMD"
} elseif ($name -match 'Intel') {
    "Intel"
} else {
    "Unknown"
}
"#;

    let output = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-Command",
            script,
        ])
        .output()
        .map_err(|e| format!("Failed to launch PowerShell for GPU detection: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("GPU detection PowerShell script failed: {stderr}"));
    }

    let vendor = String::from_utf8_lossy(&output.stdout)
        .trim()
        .to_string();

    Ok(vendor)
}
