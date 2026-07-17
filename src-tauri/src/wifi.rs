use serde::Deserialize;
use std::process::Command;

/// Result returned by the PowerShell Wi-Fi scraper.
#[derive(Debug, Deserialize)]
struct WifiResult {
    ssid: Option<String>,
    password: Option<String>,
}

/**
 * Scrape the currently connected Wi-Fi SSID and plaintext password.
 *
 * Uses `netsh wlan show interfaces` to find the active SSID, then
 * `netsh wlan show profile name="<SSID>" key=clear` to extract the key.
 * Parsing is done in PowerShell with regular expressions so the Rust side
 * stays decoupled from `netsh`'s whitespace-heavy output format.
 *
 * Returns `(Some(ssid), Some(password))` when connected to a secured network,
 * `(Some(ssid), None)` for open networks, and `(None, None)` if no Wi-Fi is
 * currently active.
 */
pub fn scrape_wifi_credentials() -> Result<(Option<String>, Option<String>), String> {
    let script = r#"
# Find the active interface's SSID. netsh uses a fixed-ish layout, so regex
# is safer than splitting on colons.
$interface = netsh wlan show interfaces |
    Select-String -Pattern '^\s*SSID\s*:\s*(.+)$' |
    Select-Object -First 1

$ssid = if ($interface) { $interface.Matches.Groups[1].Value.Trim() } else { $null }

$password = $null
if ($ssid) {
    # netsh requires the profile name to be quoted, even if it contains spaces.
    $profileOutput = netsh wlan show profile name="$ssid" key=clear
    $keyLine = $profileOutput |
        Select-String -Pattern '^\s*Key Content\s*:\s*(.+)$' |
        Select-Object -First 1
    if ($keyLine) { $password = $keyLine.Matches.Groups[1].Value.Trim() }
}

@{ ssid = $ssid; password = $password } | ConvertTo-Json -Compress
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
        .map_err(|e| format!("Failed to launch PowerShell for Wi-Fi scrape: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("Wi-Fi scrape PowerShell script failed: {stderr}"));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    let result: WifiResult = serde_json::from_str(&stdout)
        .map_err(|e| format!("Failed to parse Wi-Fi scrape output ({stdout}): {e}"))?;

    Ok((result.ssid, result.password))
}
