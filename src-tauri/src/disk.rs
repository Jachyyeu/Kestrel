use std::process::Command;

/**
 * Minimum amount of space to leave on the C: drive after shrinking (in bytes).
 */
const MIN_RESIDUAL_GB: u64 = 5;

fn integration_test_mode() -> bool {
    cfg!(feature = "integration-test")
}

/**
 * Shrink the Windows C: drive by `allocate_gb` gigabytes.
 *
 * BitLocker handling is SKU-aware:
 * - Pro/Enterprise: Get-BitLockerVolume + Suspend/Resume-BitLocker.
 * - Home (Device Encryption): the BitLocker PS module is absent, so
 *   protection state is read via WMI and suspended with
 *   `manage-bde -protectors -disable C:` (resumed with `-enable`).
 * If suspension fails on any path, the script throws BEFORE resizing.
 */
#[tauri::command]
pub fn shrink_c_drive(allocate_gb: u64) -> Result<(), String> {
    if allocate_gb == 0 {
        return Err("Allocate size must be greater than 0 GB".to_string());
    }

    if integration_test_mode() {
        println!("INTEGRATION TEST MODE: skipping C: drive shrink");
        return Ok(());
    }

    // Curly braces are doubled for Rust's format! macro.
    let script = format!(
        r#"
$ErrorActionPreference = 'Stop'
$allocateBytes = [int64]{allocate_gb} * 1GB
$minResidualBytes = [int64]{min_residual} * 1GB
$suspended = $false
$usedManageBde = $false

try {{
    # --- Suspend disk encryption (SKU-aware) ---
    $bl = Get-BitLockerVolume -MountPoint C: -ErrorAction SilentlyContinue
    if ($bl -and $bl.ProtectionStatus -eq 1) {{
        Suspend-BitLocker -MountPoint C: -RebootCount 0
        $suspended = $true
    }} elseif (-not $bl) {{
        # Windows Home: no BitLocker module. Check Device Encryption via WMI.
        $vol = Get-CimInstance -Namespace 'root\cimv2\security\microsoftvolumeencryption' `
            -ClassName Win32_EncryptableVolume -Filter "DriveLetter='C:'" -ErrorAction SilentlyContinue
        if ($vol) {{
            $st = Invoke-CimMethod -InputObject $vol -MethodName GetProtectionStatus -ErrorAction SilentlyContinue
            if ($st -and $st.ProtectionStatus -eq 1) {{
                manage-bde -protectors -disable C: | Out-Null
                if ($LASTEXITCODE -ne 0) {{
                    throw "manage-bde suspend failed (exit $LASTEXITCODE). Refusing to resize an encrypted volume."
                }}
                $suspended = $true
                $usedManageBde = $true
            }}
        }}
    }}

    $partition = Get-Partition -DriveLetter C
    $currentSize = $partition.Size

    if ($allocateBytes + $minResidualBytes -ge $currentSize) {{
        $currentGB = [math]::Round($currentSize / 1GB, 2)
        throw "Cannot allocate {allocate_gb} GB: only $currentGB GB available and {min_residual} GB must remain."
    }}

    $newSize = $currentSize - $allocateBytes
    Resize-Partition -DriveLetter C -Size $newSize

    if ($suspended) {{
        if ($usedManageBde) {{
            manage-bde -protectors -enable C: | Out-Null
        }} else {{
            Resume-BitLocker -MountPoint C:
        }}
    }}
}} catch {{
    if ($suspended) {{
        if ($usedManageBde) {{
            manage-bde -protectors -enable C: | Out-Null
        }} else {{
            Resume-BitLocker -MountPoint C: -ErrorAction SilentlyContinue
        }}
    }}
    throw
}}
"#,
        min_residual = MIN_RESIDUAL_GB
    );

    println!("Shrinking C: drive by {} GB", allocate_gb);

    let output = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-Command",
            &script,
        ])
        .output()
        .map_err(|e| format!("Failed to launch PowerShell: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("Failed to shrink C: drive: {stderr}"));
    }

    println!("C: drive resized successfully");
    Ok(())
}
