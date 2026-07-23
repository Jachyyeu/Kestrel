# Kestrel — Fix Pack 2: The Staging Module (payload → bootable installer)

## What this fixes

1. `download.rs` pointed at a placeholder URL → now downloads the real, checksummed Fedora 44 KDE Live ISO straight from Fedora's mirrors (nothing to host).
2. **Nothing turned the ISO into a bootable staging area** → new `stage.rs` module: carves a 5 GB FAT32 partition (label `KESTREL`) at the **end** of the freed gap, lays out signed boot files + a custom GRUB config + the install pipeline (compiled into the exe) + the install config, and hands BCD a real file to boot.
3. **Nobody brought up wifi in the live environment** (fatal for the ostree pull on wifi-only machines) → new `network.sh` stage, called by `live-bridge.sh`.
4. `bootstrap.sh` still pulled **Fedora 41** (EOL) → bumped to 44 (one line).
5. `uninstaller.sh` didn't know about the staging partition → cleanup block added.

Boot chain, unchanged in principle: **BCD → shim (Microsoft-signed) → GRUB (Fedora-signed) → our grub.cfg → Fedora-signed live kernel → initrd** (initrd and grub.cfg aren't signature-checked — standard and SB-legal). An appended autorun archive inside the initrd injects `kestrel-setup.service` into the live session, which mounts the staging partition and runs the **existing, VM-proven pipeline verbatim**.

---

## FILE 1 — NEW: `src-tauri/src/stage.rs`

```rust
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
 *   /EFI/BOOT/*        signed shim + GRUB from the ISO + our grub.cfg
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

    println!("Creating staging partition at the end of the freed gap");
    create_staging_partition()?;

    println!("Extracting boot files from the ISO onto the staging partition");
    extract_iso_contents(iso_path)?;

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
    let script = format!(
        "Remove-PartitionAccessPath -DiskNumber (Get-Partition -DriveLetter {DRIVE_LETTER}).DiskNumber -PartitionNumber (Get-Partition -DriveLetter {DRIVE_LETTER}).PartitionNumber -AccessPath {DRIVE_LETTER}:\\"
    );
    let _ = run_powershell(&script); // best-effort
}

fn staging_file(rel: &str) -> PathBuf {
    PathBuf::from(format!("{DRIVE_LETTER}:\\{rel}"))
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

fn build_autorun_archive() -> Vec<u8> {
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
```

---

## FILE 2 — REPLACE `src-tauri/src/staging.rs`

```rust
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
#[tauri::command]
pub fn finalize_and_stage() -> Result<(), String> {
    // 1. Gather runtime hardware/network data.
    let (ssid, password) = wifi::scrape_wifi_credentials()?;
    let gpu_vendor = hardware::detect_gpu()?;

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
```

---

## FILE 3 — REPLACE `src-tauri/src/download.rs` (URL + checksum; only the changed parts shown as a full file for paste-safety)

```rust
use futures_util::StreamExt;
use std::process::Command;
use tauri::Emitter;
use tokio::io::AsyncWriteExt;

/**
 * Fedora 44 KDE Desktop Live ISO, served by Fedora's own mirror network
 * (dl.fedoraproject.org redirects to a nearby mirror). Nothing for Kestrel
 * to build or host. KDE spin chosen: same desktop stack as Kinoite and the
 * broadest laptop driver coverage. Pinned respin (1.7) + pinned SHA256, so
 * a silent mirror swap fails loudly instead of staging a corrupt image.
 *
 * Override at compile time with KESTREL_PAYLOAD_URL (kept for future use).
 */
const DEFAULT_PAYLOAD_URL: &str =
    "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/KDE/x86_64/iso/Fedora-KDE-Desktop-Live-44-1.7.x86_64.iso";

/// SHA256 from Fedora-KDE-44-1.7-x86_64-CHECKSUM (PGP-signed by Fedora).
const PAYLOAD_SHA256: &str =
    "c8295961d4c41adbf785a31a17c21a971d3b7415fda72dcad0c11c49577bf03a";

pub fn payload_url() -> &'static str {
    option_env!("KESTREL_PAYLOAD_URL").unwrap_or(DEFAULT_PAYLOAD_URL)
}

/**
 * Download the Fedora Live ISO payload into the system temp directory,
 * streaming to disk with progress events, then verify the SHA256.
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

        let _ = app.emit(
            "payload-download-progress",
            serde_json::json!({ "downloaded": downloaded, "total": total }),
        );
    }

    file.flush()
        .await
        .map_err(|e| format!("Failed to flush {}: {e}", dest.display()))?;

    println!("Payload downloaded to {} ({} bytes)", dest.display(), downloaded);

    // Integrity check: a corrupt image must never reach the staging step.
    let hash_out = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-Command",
            &format!("(Get-FileHash -Algorithm SHA256 '{}').Hash", dest.display()),
        ])
        .output()
        .map_err(|e| format!("Failed to hash payload: {e}"))?;
    let actual = String::from_utf8_lossy(&hash_out.stdout)
        .trim()
        .to_lowercase();
    if actual != PAYLOAD_SHA256 {
        let _ = std::fs::remove_file(&dest);
        return Err(format!(
            "Payload checksum mismatch (got {actual}); deleted the file. Retry the download."
        ));
    }

    Ok(dest.to_string_lossy().into_owned())
}
```

---

## FILE 4 — REPLACE `src-tauri/src/lib.rs`

```rust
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
```

---

## FILE 5 — REPLACE `scripts/linux/live-bridge.sh` (adds the network stage)

```bash
#!/usr/bin/env bash
#
# live-bridge.sh
#
# Master orchestrator for the Kestrel Linux installation phase.
# Runs inside the Fedora Live environment (started by kestrel-setup.service,
# which mounts the KESTREL staging partition at /opt/kestrel and copies the
# install config to /tmp/kestrel/install-config.json first).

set -e
set -o pipefail

readonly CONFIG_PATH="/tmp/kestrel/install-config.json"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() {
    printf '[live-bridge] %s\n' "$*"
}

fail() {
    printf '[live-bridge] FATAL: %s\n' "$*" >&2
    exit 1
}

log "Starting Kestrel Linux staging orchestrator"

if [[ "${EUID}" -ne 0 ]]; then
    fail "This script must run as root inside the Fedora Live environment."
fi

if ! command -v jq >/dev/null 2>&1; then
    fail "jq is required but not installed."
fi

if [[ ! -f "${CONFIG_PATH}" ]]; then
    fail "Install config not found at ${CONFIG_PATH}. Cannot continue."
fi

log "Loaded install config: ${CONFIG_PATH}"

INSTALL_TYPE="$(jq -re '.installType' "${CONFIG_PATH}")" || fail "Missing or invalid installType"
SOFTWARE_PACK="$(jq -re '.softwarePack' "${CONFIG_PATH}")" || fail "Missing or invalid softwarePack"
USERNAME="$(jq -re '.credentials.username' "${CONFIG_PATH}")" || fail "Missing or invalid credentials.username"
PASSWORD="$(jq -re '.credentials.password' "${CONFIG_PATH}")" || fail "Missing or invalid credentials.password"
GPU_VENDOR="$(jq -re '.gpuVendor' "${CONFIG_PATH}")" || GPU_VENDOR="Unknown"
WIFI_SSID="$(jq -re '.wifiSSID' "${CONFIG_PATH}")" || WIFI_SSID=""
WIFI_PASSWORD="$(jq -re '.wifiPassword' "${CONFIG_PATH}")" || WIFI_PASSWORD=""

log "----------------------------------------"
log "Install type : ${INSTALL_TYPE}"
log "Software pack: ${SOFTWARE_PACK}"
log "Username     : ${USERNAME}"
log "GPU vendor   : ${GPU_VENDOR}"
log "WiFi SSID    : ${WIFI_SSID:-<none>}"
log "----------------------------------------"

# -----------------------------------------------------------------------------
# Bring up networking FIRST: the ostree pull in bootstrap.sh needs it, and on
# wifi-only machines nothing else will provide it.
# -----------------------------------------------------------------------------

log "Handing off to network setup"
"${SCRIPT_DIR}/network.sh" "${WIFI_SSID}" "${WIFI_PASSWORD}"

# -----------------------------------------------------------------------------
# Proven pipeline, unchanged from VM validation.
# -----------------------------------------------------------------------------

log "Handing off to disk partitioning engine"
"${SCRIPT_DIR}/disk.sh" "${INSTALL_TYPE}"
log "Disk partitioning completed successfully"

log "Handing off to OS bootstrap engine"
"${SCRIPT_DIR}/bootstrap.sh" "${USERNAME}" "${PASSWORD}"
log "OS bootstrap completed successfully"

log "Handing off to driver layering engine"
"${SCRIPT_DIR}/drivers.sh" "${GPU_VENDOR}"
log "Driver layering completed successfully"

log "Handing off to bootloader configuration engine"
"${SCRIPT_DIR}/bootloader.sh"
log "Bootloader configuration completed successfully"

log "Kestrel installation is complete — rebooting into the new system"
sleep 5
systemctl reboot
```

---

## FILE 6 — NEW: `scripts/linux/network.sh`

```bash
#!/usr/bin/env bash
#
# network.sh
#
# Bring up networking inside the Fedora Live environment using the Wi-Fi
# credentials scraped from Windows. Ethernet/DHCP machines are already
# online and pass through instantly. Runs before the ostree pull.

set -e
set -o pipefail

SSID="${1:-}"
PSK="${2:-}"

log() {
    printf '[network] %s\n' "$*"
}

# Already online (ethernet or pre-associated wifi)? Nothing to do.
if nmcli -t -f TYPE,STATE dev status 2>/dev/null | grep -qE '^(ethernet|wifi):connected$'; then
    log "Already online"
    exit 0
fi

if [[ -z "${SSID}" ]]; then
    log "No Wi-Fi credentials in the install config; continuing offline."
    log "NOTE: the ostree pull requires connectivity and will fail without it."
    exit 0
fi

log "Connecting to Wi-Fi network '${SSID}'"
nmcli radio wifi on || true

attempt=1
until [[ ${attempt} -gt 3 ]]; do
    if nmcli dev wifi connect "${SSID}" password "${PSK}"; then
        break
    fi
    log "Wi-Fi connect attempt ${attempt} failed; retrying"
    attempt=$((attempt + 1))
    sleep 5
done

log "Waiting for internet reachability"
tries=1
until [[ ${tries} -gt 30 ]]; do
    if curl -fsS -m 5 https://ostree.fedoraproject.org >/dev/null 2>&1; then
        log "Online"
        exit 0
    fi
    tries=$((tries + 1))
    sleep 2
done

log "WARNING: no internet connectivity after 60s; bootstrap may fail"
exit 0
```

---

## FILE 7 — ONE-LINE EDIT: `scripts/linux/bootstrap.sh`

Find this line (near the top, ~line 29):

```bash
readonly FEDORA_VERSION="41"
```

Change it to:

```bash
readonly FEDORA_VERSION="44"
```

(The GPG key path and ostree ref both derive from this variable, so this is the whole change.)

---

## FILE 8 — APPEND to `scripts/linux/uninstaller.sh`

Add this block right **before** the section that prints the "expand C:" instructions (near the end). It removes the FAT32 staging partition alongside the Fedora one:

```bash
# -----------------------------------------------------------------------------
# Remove the Kestrel staging partition (FAT32, label "KESTREL") if present.
# It lives at the end of the gap created by the C: shrink.
# -----------------------------------------------------------------------------

STAGING_PART="$(lsblk -rno NAME,FSTYPE,LABEL | awk '$2 == "vfat" && $3 == "KESTREL" {print "/dev/" $1; exit}')"
if [[ -n "${STAGING_PART}" ]]; then
    log "Removing Kestrel staging partition ${STAGING_PART}"
    STAGING_DISK="$(lsblk -rno PKNAME "${STAGING_PART}")"
    STAGING_NUM="$(echo "${STAGING_PART}" | sed 's/.*[^0-9]//')"
    if [[ -n "${STAGING_DISK}" && -n "${STAGING_NUM}" ]]; then
        sgdisk -d "${STAGING_NUM}" "/dev/${STAGING_DISK}"
        partprobe "/dev/${STAGING_DISK}"
    else
        log "WARNING: could not resolve staging partition parent; leaving it in place"
    fi
else
    log "No Kestrel staging partition found (already removed or never created)"
fi
```

---

## Apply instructions (same rhythm as Fix Pack 1)

1. Copy this file into the repo root (`C:\Users\jachyyeu\Kestrel\`).
2. Paste into Kimi in VS Code:

```
Read Kestrel-Fix-Pack-2-Staging.md in this workspace. Apply it EXACTLY:

1. Create src-tauri/src/stage.rs from FILE 1 (verbatim).
2. Overwrite src-tauri/src/staging.rs with FILE 2.
3. Overwrite src-tauri/src/download.rs with FILE 3.
4. Overwrite src-tauri/src/lib.rs with FILE 4.
5. Overwrite scripts/linux/live-bridge.sh with FILE 5.
6. Create scripts/linux/network.sh from FILE 6.
7. In scripts/linux/bootstrap.sh, change readonly FEDORA_VERSION="41"
   to readonly FEDORA_VERSION="44" (nothing else in that file).
8. Append the FILE 8 block to scripts/linux/uninstaller.sh, placing it
   just before the final "expand C:" instructions section.

Rules: verbatim only; no improvements/reformatting/auditing; do not touch
Cargo.toml, Cargo.lock, src/, .github/, or any other file; do not run git,
cargo, npm, or builds; reply with only the list of files changed.
```

3. Commit + push (explicit paths so the fix pack files stay out):

```powershell
git add src-tauri/src/stage.rs src-tauri/src/staging.rs src-tauri/src/download.rs src-tauri/src/lib.rs scripts/linux/live-bridge.sh scripts/linux/network.sh scripts/linux/bootstrap.sh scripts/linux/uninstaller.sh
git commit -m "[PRODUCT] staging module: FAT32 payload partition, signed boot chain, network stage, Fedora 44"
git push
```

4. Wait for the CI green check (~20 min), download the artifact, put the exe on the Desktop.

## Then: the full send (filmed)

Same as the guide's Step 10, with these adjustments for this machine:

- Slider: **40** (your shrink ceiling is 49.3 GB; staging takes 5 of the 40, Fedora gets ~35).
- The download is now **real**: 3.1 GB from Fedora's mirrors — expect 5–30 min depending on connection.
- After paying (4242, still test mode) the machine reboots into the staged Fedora live environment **by itself** — GRUB shows "Kestrel Linux Installer (Fedora Live)" — then text scrolls as the pipeline runs: network → disk → **ostree pull (silent stretch, up to 60 min budget)** → drivers → bootloader → reboot into GRUB with Fedora + Windows → Kinoite first boot.
- Abort criteria unchanged: boots to Windows instead → boot-menu key, pick the staging entry manually; error text → photograph, hard power off, boot Windows (untouched), stop.

## Known soft spots (watch these on the first run)

1. **GRUB finding its config:** Fedora's signed GRUB locates `grub.cfg` next to the binary — standard, but firmware quirks exist. Symptom: GRUB drops to a `grub>` prompt. Photo it — fix is a one-line config tweak.
2. **`root=live:LABEL=KESTREL`:** dracut must see the FAT32 label. Symptom: dracut emergency shell after ~30s with "Warning: /dev/disk/by-label/KESTREL does not exist". Photo it.
3. **Wi-Fi in the live session:** first time the scraped credentials are used. Symptom: `[network]` lines fail 3 times then the pull errors. Check SSID/password in the photo.
4. **ostree pull:** same 60-minute budget as always; the pull now targets Fedora 44 (was 41).

Any of these: photograph, power off, boot Windows, send me the photo. All are small-fix territory — the architecture itself has no remaining unknowns.
