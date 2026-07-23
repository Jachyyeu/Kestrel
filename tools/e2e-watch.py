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
