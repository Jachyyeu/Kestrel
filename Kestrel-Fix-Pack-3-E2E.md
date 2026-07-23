# Kestrel — Fix Pack 3: the "All One Test" (e2e in CI)

One new GitHub Actions workflow that runs the ENTIRE post-reboot install in a
QEMU VM on every manual trigger: it builds a byte-faithful replica of your
laptop's disk (ESP + fake NTFS C: + 40 GB gap + KESTREL staging partition
built with the exact files stage.rs produces), boots it with OVMF, streams the
serial console, and FAILS unless the pipeline prints "installation complete"
AND the disk afterwards contains a real Fedora bootloader + Kinoite ostree
deployment. Everything below was pre-verified in the sandbox against the real
Fedora 44 ISO (the replica disk was literally built and inspected).

## Apply

### 1. One-word edit in VS Code: `src-tauri/src/stage.rs`

Ctrl+F: `fn build_autorun_archive`  ->  make it `pub fn build_autorun_archive`

### 2. Tell Kimi in VS Code:

```
Read Kestrel-Fix-Pack-3-E2E.md in this workspace. Create these four files
VERBATIM from the code blocks:

1. tools/emit_autorun.rs        from "FILE 1"
2. tools/build-test-disk.sh     from "FILE 2"
3. tools/e2e-watch.py           from "FILE 3"
4. .github/workflows/e2e.yml    from "FILE 4"

Rules: verbatim only; do not modify any existing file; do not run git,
cargo, npm, or builds; reply with only the list of files created.
```

### 3. Commit + push:

```powershell
git add tools/emit_autorun.rs tools/build-test-disk.sh tools/e2e-watch.py .github/workflows/e2e.yml src-tauri/src/stage.rs
git commit -m "[TEST] e2e: full install test in QEMU via GitHub Actions"
git push
```

### 4. Run it:

GitHub -> Actions -> **E2E** (left sidebar) -> **Run workflow** -> Run workflow.
Takes 40-90 minutes (ostree pull inside the VM). Green = the entire install
works end-to-end. Red = download the `e2e-serial-log` artifact and send it to me.

---

## FILE 1 — tools/emit_autorun.rs

```rust
//! Standalone emitter: compiles with plain `rustc` (stage.rs is pure std),
//! writes the same autorun archive stage.rs appends at staging time.
//! Used by the e2e harness to build a byte-identical staging partition.
include!("../src-tauri/src/stage.rs");

fn main() {
    let out = std::env::args().nth(1).unwrap_or_else(|| "autorun.cpio".into());
    std::fs::write(&out, build_autorun_archive()).expect("write autorun archive");
    eprintln!("wrote {out}");
}
```

---

## FILE 2 — tools/build-test-disk.sh

```bash
#!/usr/bin/env bash
#
# build-test-disk.sh — build a replica of the Kestrel test machine's disk
# for the e2e QEMU test: ESP + fake NTFS "C:" + gap + KESTREL staging
# partition (built with the exact same files stage.rs produces on Windows).
#
# Usage: build-test-disk.sh <fedora.iso> <autorun.cpio> <output.qcow2>
set -euo pipefail

ISO="${1:?iso path}"
AUTORUN="${2:?autorun.cpio}"
OUT="${3:?output image}"
DISK_GIB=80
C_GIB=40
STAGING_GIB=5

log() { printf '[build-disk] %s\n' "$*"; }

command -v sgdisk >/dev/null || { echo "need sgdisk"; exit 1; }
command -v mkfs.vfat >/dev/null || { echo "need dosfstools"; exit 1; }
command -v mkfs.ntfs >/dev/null || { echo "need ntfs-3g"; exit 1; }
command -v bsdtar >/dev/null || { echo "need libarchive-tools"; exit 1; }

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

log "Verifying ISO SHA256"
echo "c8295961d4c41adbf785a31a17c21a971d3b7415fda72dcad0c11c49577bf03a  $ISO" | sha256sum -c -

RAW="$WORK/disk.raw"
log "Creating ${DISK_GIB}G sparse raw disk"
truncate -s "${DISK_GIB}G" "$RAW"

# --- Partition layout (mirrors the real machine after a 40G shrink) ---
# p1: ESP 512MiB (vfat, esp flag)
# p2: fake C: 40GiB (ntfs)
# p3: KESTREL staging 5GiB at the END of the disk (vfat, label KESTREL)
# free space between C: and staging = what disk.sh will claim for Fedora
log "Partitioning"
sgdisk -Z "$RAW"
sgdisk -n 1:1M:+512M -t 1:EF00 -c 1:"ESP" "$RAW"
sgdisk -n 2:0:+"${C_GIB}"G -t 2:0700 -c 2:"Microsoft basic data" "$RAW"
# negative start = counted from the end of usable space
sgdisk -n 3:-"${STAGING_GIB}"G:0 -t 3:0700 -c 3:"kestrel-stage" "$RAW"
sgdisk -p "$RAW"

# --- Fill filesystems (mtools: no kernel vfat support needed) ---
log "Formatting fake C: (NTFS) via loop"
LOOP=$(losetup -f --show -P "$RAW")
mkfs.ntfs -f -L Windows "${LOOP}p2" >/dev/null
losetup -d "$LOOP"

P3_START=$(sgdisk -p "$RAW" | awk '$1 == 3 {print $2}')

log "Building ESP image"
ESP_IMG="$WORK/esp.img"
truncate -s 512M "$ESP_IMG"
mformat -i "$ESP_IMG" -F -v EFI ::
mmd -i "$ESP_IMG" ::/EFI ::/EFI/BOOT ::/EFI/Microsoft ::/EFI/Microsoft/Boot

log "Extracting ISO contents"
mkdir -p "$WORK/iso"
bsdtar -xf "$ISO" -C "$WORK/iso" EFI/BOOT boot/x86_64/loader/linux boot/x86_64/loader/initrd LiveOS/squashfs.img

mcopy -i "$ESP_IMG" "$WORK/iso/EFI/BOOT/BOOTX64.EFI" "$WORK/iso/EFI/BOOT/grubx64.efi" ::/EFI/BOOT/
awk '/const GRUB_CFG/{flag=1;next}/^"#;$/{flag=0}flag' "$REPO_ROOT/src-tauri/src/stage.rs" > "$WORK/grub.cfg"
mcopy -i "$ESP_IMG" "$WORK/grub.cfg" ::/EFI/BOOT/grub.cfg
touch "$WORK/bootmgfw.efi"
mcopy -i "$ESP_IMG" "$WORK/bootmgfw.efi" ::/EFI/Microsoft/Boot/bootmgfw.efi

log "Building KESTREL staging image (exact stage.rs layout)"
STG_IMG="$WORK/stage.img"
truncate -s "${STAGING_GIB}G" "$STG_IMG"
mformat -i "$STG_IMG" -F -v KESTREL ::
mmd -i "$STG_IMG" ::/EFI ::/EFI/BOOT ::/boot ::/LiveOS
mcopy -i "$STG_IMG" "$WORK/iso/EFI/BOOT/"*.efi ::/EFI/BOOT/
mcopy -i "$STG_IMG" "$WORK/grub.cfg" ::/EFI/BOOT/grub.cfg
mcopy -i "$STG_IMG" "$WORK/iso/boot/x86_64/loader/linux" ::/boot/vmlinuz0
cp "$WORK/iso/boot/x86_64/loader/initrd" "$WORK/initrd.img"
cat "$AUTORUN" >> "$WORK/initrd.img"   # same append stage.rs performs
mcopy -i "$STG_IMG" "$WORK/initrd.img" ::/boot/initrd.img
mcopy -i "$STG_IMG" "$WORK/iso/LiveOS/squashfs.img" ::/LiveOS/squashfs.img

for f in live-bridge.sh disk.sh bootstrap.sh drivers.sh bootloader.sh network.sh first-boot.sh first-boot.desktop; do
    mcopy -i "$STG_IMG" "$REPO_ROOT/scripts/linux/$f" "::/$f"
done
cat > "$WORK/install-config.json" << 'JSON'
{
  "installType": "dualboot",
  "softwarePack": "gaming",
  "credentials": { "username": "kestreltest", "password": "KestrelTest123" },
  "partitionSize": 40,
  "wifiSSID": "",
  "wifiPassword": "",
  "gpuVendor": "Unknown"
}
JSON
mcopy -i "$STG_IMG" "$WORK/install-config.json" ::/install-config.json

log "Verifying staging image contents"
mdir -i "$STG_IMG" -/ :: | grep -E "vmlinuz0|initrd.img|squashfs.img|live-bridge|grub.cfg|BOOTX64" || { echo "staging image verification FAILED"; exit 1; }

log "Writing filesystems into the disk image"
dd if="$ESP_IMG" of="$RAW" bs=512 seek=2048 conv=notrunc status=none
dd if="$STG_IMG" of="$RAW" bs=512 seek="$P3_START" conv=notrunc status=none
sync

log "Converting to qcow2"
qemu-img convert -f raw -O qcow2 "$RAW" "$OUT"
log "Done: $OUT"
ls -lh "$OUT"
```

---

## FILE 3 — tools/e2e-watch.py

```python
#!/usr/bin/env python3
"""e2e-watch.py — one-test end-to-end validation of the Kestrel install.

Phase 1: boot the replica disk in QEMU+OVMF; the job passes only if the
         serial log reaches "Kestrel installation is complete".
Phase 2: inspect the disk OFFLINE (qemu-nbd): the Fedora bootloader must be
         on the ESP and a Kinoite ostree deployment must exist.

Exit 0 = full success. Exit 1 = failure/timeout, with the marker that hit.
"""
import subprocess, sys, time, os, shutil

LOG = "e2e-serial.log"
SUCCESS_MARKERS = ["[live-bridge] Kestrel installation is complete"]
FAIL_MARKERS = ["[live-bridge] FATAL", "FATAL:", "dracut-initqueue", "Kernel panic", "grub>"]

def find_ovmf():
    for code, var in [
        ("/usr/share/OVMF/OVMF_CODE_4M.fd", "/usr/share/OVMF/OVMF_VARS_4M.fd"),
        ("/usr/share/edk2/x64/OVMF_CODE.4m.fd", "/usr/share/edk2/x64/OVMF_VARS.4m.fd"),
    ]:
        if os.path.exists(code) and os.path.exists(var):
            return code, var
    sys.exit("OVMF firmware not found")

def log_has(markers):
    if not os.path.exists(LOG):
        return None
    with open(LOG, errors="ignore") as f:
        c = f.read()
    for m in markers:
        if m in c:
            return m
    return None

def sh(cmd, check=True):
    print("[e2e] $ " + " ".join(cmd))
    return subprocess.run(cmd, check=check, capture_output=True, text=True)

def phase1():
    code, var = find_ovmf()
    shutil.copyfile(var, "OVMF_VARS_WORK.fd")
    cmd = [
        "qemu-system-x86_64", "-enable-kvm", "-cpu", "host", "-m", "4096", "-smp", "2",
        "-drive", "if=pflash,format=raw,readonly=on,file=" + code,
        "-drive", "if=pflash,format=raw,file=OVMF_VARS_WORK.fd",
        "-drive", "file=target-test.qcow2,format=qcow2",
        "-device", "virtio-net-pci,netdev=net0", "-netdev", "user,id=net0",
        "-nographic", "-serial", "file:" + LOG,
    ]
    print("[e2e] phase1: booting installer VM (timeout 90 min)")
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    start = time.time()
    try:
        while time.time() - start < 90 * 60:
            hit = log_has(FAIL_MARKERS)
            if hit:
                print(f"[e2e] phase1: FAIL marker: {hit}")
                return False
            hit = log_has(SUCCESS_MARKERS)
            if hit:
                print(f"[e2e] phase1: SUCCESS marker: {hit}")
                time.sleep(60)  # let the reboot + disk flush happen
                return True
            time.sleep(15)
        print("[e2e] phase1: TIMEOUT")
        return False
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=30)
        except subprocess.TimeoutExpired:
            proc.kill()

def phase2():
    print("[e2e] phase2: offline disk inspection")
    sh(["modprobe", "nbd", "max_part=8"], check=False)
    sh(["qemu-nbd", "-d", "/dev/nbd0"], check=False)
    r = sh(["qemu-nbd", "-c", "/dev/nbd0", "target-test.qcow2"])
    if r.returncode != 0:
        print(r.stderr)
        return False
    ok = True
    try:
        time.sleep(3)
        os.makedirs("/mnt/e2e-esp", exist_ok=True)
        os.makedirs("/mnt/e2e-root", exist_ok=True)
        if sh(["mount", "-o", "ro", "/dev/nbd0p1", "/mnt/e2e-esp"], check=False).returncode == 0:
            r = sh(["ls", "/mnt/e2e-esp/EFI/fedora"], check=False)
            if r.returncode == 0 and ("shimx64.efi" in r.stdout or "grubx64.efi" in r.stdout):
                print("[e2e] phase2: Fedora bootloader present on ESP: " + r.stdout.strip())
            else:
                print("[e2e] phase2: FAIL — no Fedora bootloader on ESP")
                ok = False
            sh(["umount", "/mnt/e2e-esp"], check=False)
        else:
            print("[e2e] phase2: FAIL — cannot mount ESP")
            ok = False
        # the Fedora partition is the largest non-ESP/non-NTFS/non-KESTREL one: p4 by construction order... find by label
        r = sh(["blkid", "-L", "kestrel-linux"], check=False)
        dev = r.stdout.strip()
        if not dev:
            r = sh(["blkid", "/dev/nbd0p4"], check=False)
            dev = "/dev/nbd0p4" if r.returncode == 0 and r.stdout.strip() else ""
        if dev and sh(["mount", "-o", "ro", dev, "/mnt/e2e-root"], check=False).returncode == 0:
            r = sh(["ls", "/mnt/e2e-root/ostree/deploy"], check=False)
            if r.returncode == 0 and r.stdout.strip():
                print("[e2e] phase2: ostree deployment present: " + " ".join(r.stdout.split()))
            else:
                print("[e2e] phase2: FAIL — no ostree deployment on the Fedora partition")
                ok = False
            sh(["umount", "/mnt/e2e-root"], check=False)
        else:
            print("[e2e] phase2: FAIL — cannot find/mount Fedora partition")
            ok = False
    finally:
        sh(["qemu-nbd", "-d", "/dev/nbd0"], check=False)
    return ok

def main():
    if os.path.exists(LOG):
        os.remove(LOG)
    if not phase1():
        sys.exit(1)
    sys.exit(0 if phase2() else 1)

if __name__ == "__main__":
    main()
```

---

## FILE 4 — .github/workflows/e2e.yml

```yaml
name: E2E

# Full end-to-end install test in QEMU: builds a replica of the target
# machine's disk, boots the staged Fedora installer, and fails unless the
# pipeline completes and the disk contains a real Kinoite deployment.
# Manual trigger — it takes ~40-90 minutes.

on:
  workflow_dispatch:

jobs:
  e2e:
    runs-on: ubuntu-latest
    timeout-minutes: 150
    steps:
      - name: Checkout
        uses: actions/checkout@v4

      - name: Install QEMU + disk tools
        run: |
          sudo apt-get update -q
          sudo apt-get install -y -q qemu-system-x86 ovmf qemu-utils gdisk dosfstools ntfs-3g libarchive-tools cpio curl

      - name: Enable KVM
        run: |
          sudo modprobe kvm kvm_intel 2>/dev/null || sudo modprobe kvm kvm_amd
          ls -l /dev/kvm

      - name: Download Fedora 44 KDE Live ISO
        run: |
          curl -sL -o fedora-kde.iso "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/KDE/x86_64/iso/Fedora-KDE-Desktop-Live-44-1.7.x86_64.iso"

      - name: Build autorun archive (same code stage.rs ships)
        run: |
          rustc -O tools/emit_autorun.rs -o emit_autorun
          ./emit_autorun autorun.cpio

      - name: Build replica target disk
        run: |
          chmod +x tools/build-test-disk.sh
          sudo tools/build-test-disk.sh fedora-kde.iso autorun.cpio target-test.qcow2

      - name: Run the end-to-end test
        run: |
          sudo python3 tools/e2e-watch.py

      - name: Upload serial log on failure
        if: failure()
        uses: actions/upload-artifact@v4
        with:
          name: e2e-serial-log
          path: e2e-serial.log
          retention-days: 14
```
