use std::path::{Path, PathBuf};
use std::process::Command;

/**
 * The staging module: turns the downloaded Fedora Live ISO into a bootable
 * installer on a small FAT32 partition at the END of the gap freed by the
 * C: shrink.
 *
 * Why the end of the gap: disk.sh (proven in VM testing) computes the free
 * region as "immediately after C:". Placing the staging partition at the
 * end of the gap leaves disk.sh's math untouched — it creates the Fedora
 * partition between C: and the staging partition without modification.
 *
 * Staging partition layout (label KESTREL, FAT32 — readable by GRUB, the
 * boot initramfs, and the live environment; NTFS would not be):
 *   /EFI/BOOT/        signed shim + GRUB from the ISO + our grub.cfg
 *   /boot/vmlinuz0     live kernel (Fedora-signed)
 *   /boot/initrd.img   live initramfs + appended Kestrel autorun archive
 *   /LiveOS/squashfs.img  the live system image
 *   /                  live-bridge.sh + pipeline scripts + install-config.json
 */

const STAGING_LABEL: &str = "KESTREL";
const STAGING_SIZE_GB: u64 = 5;
const MIN_FEDORA_GIB: u64 = 20;
const DRIVE_LETTER: &str = "S";

// The pipeline scripts are compiled into the binary so the app never needs
// to fetch them at runtime. They live in the repo and are versioned with it.
const SCRIPT_LIVE_BRIDGE: &str = include_str!("../../scripts/linux/live-bridge.sh");
const SCRIPT_DISK: &str = include_str!("../../scripts/linux/disk.sh");
const SCRIPT_BOOTSTRAP: &str = include_str!("../../scripts/linux/bootstrap.sh");
const SCRIPT_DRIVERS: &str = include_str!("../../scripts/linux/drivers.sh");
const SCRIPT_BOOTLOADER: &str = include_str!("../../scripts/linux/bootloader.sh");
const SCRIPT_NETWORK: &str = include_str!("../../scripts/linux/network.sh");
const SCRIPT_FIRST_BOOT: &str = include_str!("../../scripts/linux/first-boot.sh");
const SCRIPT_FIRST_BOOT_DESKTOP: &str = include_str!("../../scripts/linux/first-boot.desktop");

/// Static GRUB config: find the staging partition by label and boot the
/// live environment from files (no ISO loopback needed).
const GRUB_CFG: &str = r#"set default=0
set timeout=3
insmod part_gpt
insmod fat
search --no-floppy --label KESTREL --set=root

menuentry "Kestrel Linux Installer (Fedora Live)" {
    linux /boot/vmlinuz0 root=live:LABEL=KESTREL rd.live.image
    initrd /boot/initrd.img
}
"#;

/// Dracut pre-pivot hook injected into the initramfs. Before the boot
/// switches into the live system root, it plants a systemd unit that mounts
/// the staging partition and runs the proven pipeline. Files written into
/// $NEWROOT land in the live overlay and are visible to systemd.
const PRE_PIVOT_HOOK: &str = r#"#!/bin/sh
mkdir -p "$NEWROOT/etc/systemd/system/multi-user.target.wants"
cat > "$NEWROOT/etc/systemd/system/kestrel-setup.service" <<'KESTREL_EOF'
[Unit]
Description=Kestrel Installer Orchestrator
After=NetworkManager.service

[Service]
Type=oneshot
ExecStartPre=/usr/bin/mkdir -p /opt/kestrel /tmp/kestrel
ExecStartPre=/usr/bin/mount -L KESTREL /opt/kestrel
ExecStartPre=/usr/bin/cp /opt/kestrel/install-config.json /tmp/kestrel/install-config.json
ExecStart=/opt/kestrel/live-bridge.sh
StandardOutput=journal+console
StandardError=journal+console
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
KESTREL_EOF
ln -sf ../kestrel-setup.service "$NEWROOT/etc/systemd/system/multi-user.target.wants/kestrel-setup.service"
"#;

fn integration_test_mode() -> bool {
    cfg!(feature = "integration-test")
}

/// Returns the root path used for staging files. In integration-test mode this
/// is a temp directory so no real partition is created; in production it is the
/// assigned staging drive letter.
fn staging_root() -> PathBuf {
    if integration_test_mode() {
        std::env::temp_dir().join("kestrel-staging-test")
    } else {
        PathBuf::from(format!("{DRIVE_LETTER}:\\"))
    }
}

fn staging_file(rel: &str) -> PathBuf {
    staging_root().join(rel)
}

/**
 * Prepare the staging partition from the downloaded ISO.
 * Returns the drive letter assigned to the staging partition so the BCD
 * entry can reference it. On any failure, no BCD entry has been written
 * yet — the machine still boots Windows cleanly.
 */
pub fn prepare_staging(iso_path: &Path, config_path: &Path) -> Result<String, String> {
    if !iso_path.exists() {
        return Err(format!(
            "Payload ISO not found at {} — did the download step complete?",
            iso_path.display()
        ));
    }

    if integration_test_mode() {
        println!("INTEGRATION TEST MODE: preparing staging in {}", staging_root().display());
        // Clean any previous test run so the assertions are deterministic.
        let _ = std::fs::remove_dir_all(&staging_root());
        std::fs::create_dir_all(staging_file("EFI\\BOOT"))
            .map_err(|e| format!("Failed to create test staging tree: {e}"))?;
        std::fs::create_dir_all(staging_file("boot"))
            .map_err(|e| format!("Failed to create test staging tree: {e}"))?;
        std::fs::create_dir_all(staging_file("LiveOS"))
            .map_err(|e| format!("Failed to create test staging tree: {e}"))?;
    } else {
        println!("Creating staging partition at the end of the freed gap");
        create_staging_partition()?;

        println!("Extracting boot files from the ISO onto the staging partition");
        extract_iso_contents(iso_path)?;
    }

    println!("Appending Kestrel autorun to the initramfs");
    append_autorun_to_initrd(&staging_file("boot\\initrd.img"))?;

    println!("Writing GRUB config");
    std::fs::write(staging_file("EFI\\BOOT\\grub.cfg"), GRUB_CFG)
        .map_err(|e| format!("Failed to write grub.cfg: {e}"))?;

    println!("Writing install pipeline to the staging partition");
    write_pipeline(config_path)?;

    Ok(DRIVE_LETTER.to_string())
}

/** Remove the temporary drive letter (BCD has already resolved it). */
pub fn remove_drive_letter() {
    if integration_test_mode() {
        return;
    }
    let script = format!(
        "Remove-PartitionAccessPath -DiskNumber (Get-Partition -DriveLetter {DRIVE_LETTER}).DiskNumber -PartitionNumber (Get-Partition -DriveLetter {DRIVE_LETTER}).PartitionNumber -AccessPath {DRIVE_LETTER}:\\"
    );
    let _ = run_powershell(&script); // best-effort
}

/** PowerShell: create + format + letter the staging partition at gap end. */
fn create_staging_partition() -> Result<(), String> {
    let script = format!(
        r#"
$ErrorActionPreference = 'Stop'
$c = Get-Partition -DriveLetter C
$diskNum = $c.DiskNumber
$disk = Get-Disk -Number $diskNum
$parts = Get-Partition -DiskNumber $diskNum | Sort-Object Offset
$next = $parts | Where-Object {{ $_.Offset -gt $c.Offset }} | Select-Object -First 1
$gapStart = $c.Offset + $c.Size
$gapEnd = if ($next) {{ $next.Offset }} else {{ $disk.Size }}
$gapSize = $gapEnd - $gapStart
$stagingBytes = [int64]{staging_gb} * 1GB

if ($gapSize -lt ($stagingBytes + ([int64]{min_fedora} * 1GB))) {{
    $gapGB = [math]::Round($gapSize / 1GB, 1)
    throw "Free gap after C: is only $gapGB GB; need {staging_gb} GB staging + {min_fedora} GB for Fedora."
}}

$offset = $gapStart + ($gapSize - $stagingBytes)
$p = New-Partition -DiskNumber $diskNum -Offset $offset -Size $stagingBytes -AssignDriveLetter
Format-Volume -Partition $p -FileSystem FAT32 -NewFileSystemLabel '{label}' -Confirm:$false | Out-Null

# Re-read to learn the assigned letter, then force our known letter.
$p = Get-Partition -DiskNumber $diskNum -PartitionNumber $p.PartitionNumber
if ($p.DriveLetter -ne '{letter}') {{
    Set-Partition -DiskNumber $diskNum -PartitionNumber $p.PartitionNumber -NewDriveLetter '{letter}'
}}
"#,
        staging_gb = STAGING_SIZE_GB,
        min_fedora = MIN_FEDORA_GIB,
        label = STAGING_LABEL,
        letter = DRIVE_LETTER
    );
    run_powershell(&script).map(|_| ())
}

/** PowerShell: mount the ISO, copy the boot payload, dismount. */
fn extract_iso_contents(iso_path: &Path) -> Result<(), String> {
    let script = format!(
        r#"
$ErrorActionPreference = 'Stop'
$img = Mount-DiskImage -ImagePath '{iso}' -PassThru
try {{
    $v = ($img | Get-Volume).DriveLetter
    New-Item -ItemType Directory -Force -Path '{s}:\EFI\BOOT', '{s}:\boot', '{s}:\LiveOS' | Out-Null
    Copy-Item "${{v}}:\EFI\BOOT\*" '{s}:\EFI\BOOT\' -Force
    Copy-Item "${{v}}:\images\pxeboot\vmlinuz" '{s}:\boot\vmlinuz0' -Force
    Copy-Item "${{v}}:\images\pxeboot\initrd.img" '{s}:\boot\initrd.img' -Force
    Copy-Item "${{v}}:\LiveOS\squashfs.img" '{s}:\LiveOS\squashfs.img' -Force
}} finally {{
    Dismount-DiskImage -ImagePath '{iso}' | Out-Null
}}
foreach ($req in '{s}:\EFI\BOOT\BOOTX64.EFI','{s}:\EFI\BOOT\grubx64.efi','{s}:\boot\vmlinuz0','{s}:\boot\initrd.img','{s}:\LiveOS\squashfs.img') {{
    if (-not (Test-Path $req)) {{ throw "Required boot file missing after extraction: $req" }}
}}
"#,
        iso = iso_path.display(),
        s = DRIVE_LETTER
    );
    run_powershell(&script).map(|_| ())
}

/** Write the pipeline scripts and the install config to the staging root. */
fn write_pipeline(config_path: &Path) -> Result<(), String> {
    let files: [(&str, &str); 8] = [
        ("live-bridge.sh", SCRIPT_LIVE_BRIDGE),
        ("disk.sh", SCRIPT_DISK),
        ("bootstrap.sh", SCRIPT_BOOTSTRAP),
        ("drivers.sh", SCRIPT_DRIVERS),
        ("bootloader.sh", SCRIPT_BOOTLOADER),
        ("network.sh", SCRIPT_NETWORK),
        ("first-boot.sh", SCRIPT_FIRST_BOOT),
        ("first-boot.desktop", SCRIPT_FIRST_BOOT_DESKTOP),
    ];
    for (name, contents) in files {
        std::fs::write(staging_file(name), contents)
            .map_err(|e| format!("Failed to write {name} to staging partition: {e}"))?;
    }
    let config = std::fs::read(config_path)
        .map_err(|e| format!("Failed to read {}: {e}", config_path.display()))?;
    std::fs::write(staging_file("install-config.json"), config)
        .map_err(|e| format!("Failed to write install-config.json to staging partition: {e}"))?;
    Ok(())
}

// ---------------------------------------------------------------------------
// Minimal "newc" cpio writer — the kernel accepts an initramfs made of
// concatenated archives, so we append our uncompressed autorun archive to
// the stock gzipped initrd. No compression library needed.
// ---------------------------------------------------------------------------

fn pad4(buf: &mut Vec<u8>) {
    while buf.len() % 4 != 0 {
        buf.push(0);
    }
}

fn push_entry(buf: &mut Vec<u8>, name: &str, mode: u32, data: &[u8]) {
    let header = format!(
        "070701{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}",
        0u32,             // ino
        mode,
        0u32,             // uid
        0u32,             // gid
        1u32,             // nlink
        0u32,             // mtime
        data.len() as u32,
        0u32, 0u32, 0u32, 0u32, // dev/rdev
        (name.len() + 1) as u32,
        0u32              // check
    );
    buf.extend_from_slice(header.as_bytes());
    buf.extend_from_slice(name.as_bytes());
    buf.push(0);
    pad4(buf);
    buf.extend_from_slice(data);
    pad4(buf);
}

fn push_dir(buf: &mut Vec<u8>, path: &str) {
    push_entry(buf, path, 0o040755, &[]);
}

pub fn build_autorun_archive() -> Vec<u8> {
    let mut buf = Vec::new();
    push_dir(&mut buf, "lib");
    push_dir(&mut buf, "lib/dracut");
    push_dir(&mut buf, "lib/dracut/hooks");
    push_dir(&mut buf, "lib/dracut/hooks/pre-pivot");
    push_entry(&mut buf, "lib/dracut/hooks/pre-pivot/99-kestrel.sh", 0o100755, PRE_PIVOT_HOOK.as_bytes());
    push_entry(&mut buf, "TRAILER!!!", 0, &[]);
    buf
}

fn append_autorun_to_initrd(initrd: &Path) -> Result<(), String> {
    if integration_test_mode() && !initrd.exists() {
        // The dummy ISO has no initrd to append to; create a minimal file.
        std::fs::write(initrd, b"KESTREL-TEST-INITRD")
            .map_err(|e| format!("Failed to write dummy initrd {}: {e}", initrd.display()))?;
    }
    let mut bytes =
        std::fs::read(initrd).map_err(|e| format!("Failed to read {}: {e}", initrd.display()))?;
    bytes.extend_from_slice(&build_autorun_archive());
    std::fs::write(initrd, bytes)
        .map_err(|e| format!("Failed to write {}: {e}", initrd.display()))
}

/** Run a PowerShell script, returning stdout on success. */
fn run_powershell(script: &str) -> Result<String, String> {
    let output = Command::new("powershell.exe")
        .args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script])
        .output()
        .map_err(|e| format!("Failed to launch PowerShell: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("Staging PowerShell step failed: {stderr}"));
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}
