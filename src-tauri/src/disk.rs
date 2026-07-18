use std::process::Command;

/**
 * Minimum amount of space to leave on the C: drive after shrinking (in bytes).
 * A small safety margin prevents the partition from being resized to the edge
 * of the filesystem.
 */
const MIN_RESIDUAL_GB: u64 = 5;

/**
 * Shrink the Windows C: drive by `allocate_gb` gigabytes.
 *
 * The app must already be running with Administrator privileges (enforced by
 * the embedded UAC manifest). This command queries the current partition size,
 * validates that enough space remains, and invokes `Resize-Partition`.
 *
 * NOTE: This is destructive system-level operations. In a production build you
 * should add additional guards (backups, chkdsk, volume shrink preparation,
 * and undo logic) before running this on a user machine.
 */
#[tauri::command]
pub fn shrink_c_drive(allocate_gb: u64) -> Result<(), String> {
    if allocate_gb == 0 {
        return Err("Allocate size must be greater than 0 GB".to_string());
    }

    // PowerShell script:
    // 1. Convert requested GB to bytes.
    // 2. Read the current C: partition size.
    // 3. Verify we are not shrinking beyond the safety margin.
    // 4. Resize the partition to (current - allocate).
    //
    // Curly braces are doubled because this string is passed to Rust's format!
    // macro; the resulting script sent to PowerShell contains single braces.
    let script = format!(
        r#"
$ErrorActionPreference = 'Stop'
$allocateBytes = [int64]{allocate_gb} * 1GB
$minResidualBytes = [int64]{min_residual} * 1GB
$suspendedBitLocker = $false

try {{
    # BitLocker must be suspended before resizing an encrypted volume.
    $bl = Get-BitLockerVolume -MountPoint C: -ErrorAction SilentlyContinue
    if ($bl -and $bl.ProtectionStatus -eq 1) {{
        Suspend-BitLocker -MountPoint C: -RebootCount 0
        $suspendedBitLocker = $true
    }}

    $partition = Get-Partition -DriveLetter C
    $currentSize = $partition.Size

    if ($allocateBytes + $minResidualBytes -ge $currentSize) {{
        $currentGB = [math]::Round($currentSize / 1GB, 2)
        throw "Cannot allocate {allocate_gb} GB: only $currentGB GB available and {min_residual} GB must remain."
    }}

    $newSize = $currentSize - $allocateBytes
    Resize-Partition -DriveLetter C -Size $newSize

    if ($suspendedBitLocker) {{
        Resume-BitLocker -MountPoint C:
    }}
}} catch {{
    # Always try to re-enable BitLocker if we suspended it, even on failure.
    if ($suspendedBitLocker) {{
        Resume-BitLocker -MountPoint C: -ErrorAction SilentlyContinue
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
