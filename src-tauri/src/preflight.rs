use serde::{Deserialize, Serialize};
use std::process::Command;

/// Minimum free space required on the C: drive (in gigabytes).
const MIN_FREE_GB: f64 = 40.0;

/// Mirrors the `InstallState` shape sent by the React frontend.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InstallState {
    pub install_type: Option<String>,
    pub software_pack: Option<String>,
    pub credentials: Credentials,
    pub partition_size: u8,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Credentials {
    pub username: String,
    pub password: String,
}

/// Subset of the PowerShell output. Fields use PascalCase because that is how
/// PowerShell serializes its hashtable keys by default.
#[derive(Debug, Clone, Deserialize)]
struct PsSummary {
    #[serde(rename = "freeSpaceGB")]
    free_space_gb: f64,
    #[serde(rename = "totalRamGB")]
    total_ram_gb: f64,
    #[serde(rename = "cpuName")]
    cpu_name: String,
    #[serde(rename = "protectionStatus")]
    protection_status: i32,
    #[serde(rename = "secureBoot")]
    secure_boot: Option<bool>,
    #[serde(rename = "diskCount")]
    disk_count: u32,
    #[serde(rename = "partitionStyle")]
    partition_style: String,
    errors: Vec<String>,
}

/// True when the `integration-test` Cargo feature is enabled. This stubs out
/// destructive or environment-dependent steps so the whole pre-reboot flow can
/// run in `cargo test` on any machine.
fn integration_test_mode() -> bool {
    cfg!(feature = "integration-test")
}

/// Runs a single combined PowerShell script that gathers disk space, system
/// specs, BitLocker/Device-Encryption status, and Secure Boot status.
///
/// BitLocker detection is layered because the BitLocker PowerShell module is
/// Pro/Enterprise-only while most customers run Windows Home with Device
/// Encryption:
///   1. Get-BitLockerVolume (Pro/Enterprise)
///   2. WMI Win32_EncryptableVolume::GetProtectionStatus (locale-independent)
///   3. manage-bde -status C: output parsing (English output)
/// If all three fail, protectionStatus stays -1 and the install refuses —
/// a refusal is a support ticket, not a lost disk.
fn run_powershell_summary() -> Result<PsSummary, String> {
    let script = r#"
$result = @{
    freeSpaceGB = 0
    totalRamGB = 0
    cpuName = ""
    protectionStatus = -1
    secureBoot = $null
    diskCount = 0
    partitionStyle = ""
    errors = @()
}

try {
    $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
    $result.freeSpaceGB = [math]::Round($disk.FreeSpace / 1GB, 2)
} catch {
    $result.errors += ("disk:" + $_.Exception.Message)
}

try {
    $cs = Get-CimInstance Win32_ComputerSystem
    $proc = Get-CimInstance Win32_Processor | Select-Object -First 1
    $result.totalRamGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 2)
    $result.cpuName = $proc.Name
} catch {
    $result.errors += ("specs:" + $_.Exception.Message)
}

# --- BitLocker / Device Encryption (layered, Home-SKU safe) ---
try {
    $bl = Get-BitLockerVolume -MountPoint C: -ErrorAction Stop
    $result.protectionStatus = [int]$bl.ProtectionStatus
} catch {
    # BitLocker module missing -> likely Windows Home. Try WMI next.
    try {
        $vol = Get-CimInstance -Namespace 'root\cimv2\security\microsoftvolumeencryption' `
            -ClassName Win32_EncryptableVolume -Filter "DriveLetter='C:'" -ErrorAction Stop
        $st = Invoke-CimMethod -InputObject $vol -MethodName GetProtectionStatus -ErrorAction Stop
        $result.protectionStatus = [int]$st.ProtectionStatus
    } catch {
        # Last resort: manage-bde ships on Home. Output is localized, so this
        # only recognizes English strings; anything else refuses safely.
        try {
            $mbde = (manage-bde -status C: 2>$null) -join "`n"
            if ($mbde -match 'Protection Status:\s*Protection On') {
                $result.protectionStatus = 1
            } elseif ($mbde -match 'Protection Status:\s*Protection Off') {
                if ($mbde -match 'Conversion Status:\s*Fully Decrypted') {
                    $result.protectionStatus = 0
                } else {
                    # Encrypted but protection suspended (or conversion running).
                    $result.protectionStatus = 2
                }
            } else {
                $result.errors += "bitlocker: unrecognized manage-bde output (localized OS?)"
            }
        } catch {
            $result.errors += ("bitlocker:" + $_.Exception.Message)
        }
    }
}

try {
    $sb = Confirm-SecureBootUEFI -ErrorAction Stop
    $result.secureBoot = $sb
} catch {
    try {
        $val = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -Name UEFISecureBootEnabled -ErrorAction Stop
        $result.secureBoot = ($val.UEFISecureBootEnabled -eq 1)
    } catch {
        $result.secureBoot = $null
        $result.errors += ("secureboot:" + $_.Exception.Message)
    }
}

try {
    # USB drives are excluded: a plugged-in flash stick must not read as
    # a multi-disk system.
    $physical = Get-PhysicalDisk | Where-Object { $_.BusType -ne 'USB' }
    $result.diskCount = @($physical).Count
    if ($result.diskCount -gt 1) {
        $result.errors += ("multi-disk: " + $result.diskCount + " physical disks detected")
    }

    $cPartition = Get-Partition -DriveLetter C
    $cDisk = Get-Disk -Number $cPartition.DiskNumber
    $result.partitionStyle = $cDisk.PartitionStyle
    if ($result.partitionStyle -ne 'GPT') {
        $result.errors += ("partition-layout: C: drive is on a " + $result.partitionStyle + " disk; GPT is required")
    }
} catch {
    $result.errors += ("partition-layout:" + $_.Exception.Message)
}

$result | ConvertTo-Json -Compress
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
        .map_err(|e| format!("Failed to launch PowerShell: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("PowerShell pre-flight script failed: {stderr}"));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    serde_json::from_str::<PsSummary>(&stdout)
        .map_err(|e| format!("Failed to parse PowerShell output ({stdout}): {e}"))
}

fn bitlocker_description(status: i32) -> &'static str {
    match status {
        0 => "Off",
        1 => "On (encrypted and protected)",
        2 => "Unknown / suspended",
        -1 => "Could not be determined",
        _ => "Unexpected status",
    }
}

fn secure_boot_description(status: Option<bool>) -> String {
    match status {
        Some(true) => "Enabled".to_string(),
        Some(false) => "Disabled".to_string(),
        None => "Not available or indeterminate".to_string(),
    }
}

/// Tauri command exposed to the frontend.
#[tauri::command]
pub fn run_preflight_checks(payload: InstallState) -> Result<(), String> {
    let summary = run_powershell_summary()?;

    if integration_test_mode() {
        println!("INTEGRATION TEST MODE: skipping strict preflight gate");
    } else {
        if summary.free_space_gb < MIN_FREE_GB {
            return Err(format!(
                "Insufficient free space on C: drive. Found {:.2} GB, need at least {} GB.",
                summary.free_space_gb, MIN_FREE_GB
            ));
        }

        if summary.total_ram_gb == 0.0 || summary.cpu_name.trim().is_empty() {
            return Err(
                "System information could not be read (WMI/CIM). This configuration is not supported yet."
                    .to_string(),
            );
        }

        if summary.protection_status == -1 {
            return Err(
                "BitLocker state could not be determined. This configuration is not supported yet."
                    .to_string(),
            );
        }

        if summary.secure_boot.is_none() {
            return Err(
                "Secure Boot status could not be determined. This configuration is not supported yet."
                    .to_string(),
            );
        }

        if !summary.errors.is_empty() {
            return Err(format!(
                "Unsupported configuration detected: {}. This configuration is not supported yet.",
                summary.errors.join("; ")
            ));
        }
    }

    println!(
        "Pre-flight summary — Free space: {:.2} GB | RAM: {:.2} GB | CPU: {} | BitLocker: {} ({}) | Secure Boot: {} | Disks: {} | Partition style: {}",
        summary.free_space_gb,
        summary.total_ram_gb,
        summary.cpu_name,
        summary.protection_status,
        bitlocker_description(summary.protection_status),
        secure_boot_description(summary.secure_boot),
        summary.disk_count,
        summary.partition_style
    );

    // NOTE: password is stored in plaintext in %TEMP%. Acceptable for the
    // 48-hour test window; before public launch, restrict the file ACL or
    // delete it once staging has consumed it.
    let json = serde_json::to_string_pretty(&payload)
        .map_err(|e| format!("Failed to serialize install state: {e}"))?;

    let config_path = std::env::temp_dir().join("install-config.json");
    std::fs::write(&config_path, json)
        .map_err(|_e| format!("Failed to write {}", config_path.display()))?;

    println!("Install config written to {}", config_path.display());

    Ok(())
}
