import subprocess
import time
import os
import sys
import shutil

def log(msg):
    print(f"[expect-host] {msg}")

def main():
    # Clean up logs
    for f in ["vm-dry-run.log", "qemu-stderr.log", "vm-boot-verify.log", "qemu-stderr-boot.log"]:
        if os.path.exists(f):
            os.remove(f)

    # Initialize writable UEFI variables file from the template
    log("Setting up writable UEFI variables (OVMF_VARS) for Stage 2...")
    if os.path.exists("vars_target.fd"):
        os.remove("vars_target.fd")
    shutil.copyfile("/usr/share/edk2/x64/OVMF_VARS.4m.fd", "vars_target.fd")

    # Stage 1: Installation VM (Legacy BIOS mode to avoid OVMF firmware boot-services page faults)
    qemu_cmd = [
        "qemu-system-x86_64",
        "-cpu", "host",
        "-m", "4096", # Allocate 4GB to prevent OOM
        "-enable-kvm",
        "-nographic",
        "-drive", "file=dummy_target.img,format=qcow2",
        "-cdrom", "kestrel-installer-updated.iso",
        "-boot", "d",
        "-device", "virtio-net-pci,netdev=net0",
        "-netdev", "user,id=net0",
        "-serial", "file:vm-dry-run.log",
        "-smp", "2"
    ]

    log("Starting installer QEMU VM in legacy BIOS mode (instant boot)...")
    qemu_stderr = open("qemu-stderr.log", "w")
    proc = subprocess.Popen(
        qemu_cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=qemu_stderr
    )

    # Allow 5 seconds for instant boot to trigger
    time.sleep(5)
    log("Monitoring installation logs...")
    
    # Read vm-dry-run.log and print Kestrel installation progress
    success = False
    logged_positions = 0
    start_time = time.time()
    
    while time.time() - start_time < 3600:
        if os.path.exists("vm-dry-run.log"):
            with open("vm-dry-run.log", "r", errors="ignore") as f:
                f.seek(logged_positions)
                lines = f.readlines()
                logged_positions = f.tell()
                
                for line in lines:
                    if "FATAL" in line:
                        print(line.strip())
                        log("Fatal error detected in guest logs.")
                        proc.terminate()
                        sys.exit(1)
                    if any(tag in line for tag in ["[live-bridge]", "[disk]", "[bootstrap]", "[drivers]", "[bootloader]", "Kestrel installation"]):
                        print(line.strip())
                        if "Kestrel installation is complete" in line:
                            success = True
                if success:
                    # Let it run a bit longer to print final clean up logs
                    time.sleep(5)
                    break
        time.sleep(2)
        if proc.poll() is not None:
            log("QEMU exited unexpectedly.")
            break

    log("Terminating installer QEMU VM...")
    proc.terminate()
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill()
    qemu_stderr.close()

    if not success:
        log("Dry run installation failed or timed out.")
        sys.exit(1)

    log("Dry run installation succeeded! Proceeding to UEFI Secure Boot verification phase...")
    time.sleep(2)

    # -------------------------------------------------------------------------
    # Stage 2: Boot Verification Phase (TCG Secure Boot UEFI mode)
    # -------------------------------------------------------------------------
    qemu_boot_cmd = [
        "qemu-system-x86_64",
        "-machine", "q35,smm=on",
        "-global", "driver=cfi.pflash01,property=secure,value=on",
        "-cpu", "max",
        "-m", "2048",
        "-nographic",
        "-drive", "if=pflash,format=raw,readonly=on,unit=0,file=/usr/share/edk2/x64/OVMF_CODE.secboot.4m.fd",
        "-drive", "if=pflash,format=raw,unit=1,file=vars_target.fd",
        "-drive", "file=dummy_target.img,format=qcow2",
        "-device", "virtio-net-pci,netdev=net0",
        "-netdev", "user,id=net0",
        "-serial", "file:vm-boot-verify.log",
        "-smp", "2"
    ]

    log("Starting UEFI Secure Boot verification QEMU VM from target disk (TCG mode)...")
    qemu_stderr_boot = open("qemu-stderr-boot.log", "w")
    proc_boot = subprocess.Popen(
        qemu_boot_cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=qemu_stderr_boot
    )

    boot_success = False
    grub_seen_kestrel = False
    grub_seen_windows = False
    login_seen = False
    logged_positions_boot = 0
    boot_start_time = time.time()

    # Wait up to 300 seconds for boot verification to complete
    while time.time() - boot_start_time < 300:
        if os.path.exists("vm-boot-verify.log"):
            with open("vm-boot-verify.log", "r", errors="ignore") as f:
                f.seek(logged_positions_boot)
                lines = f.readlines()
                logged_positions_boot = f.tell()

                for line in lines:
                    line_clean = line.strip()
                    if line_clean:
                        print(f"[boot-verify-guest] {line_clean}")
                    if "Windows Boot Manager" in line:
                        grub_seen_windows = True
                        log("Boot verification: Windows Boot Manager entry detected in GRUB menu!")
                    if "Kestrel" in line:
                        grub_seen_kestrel = True
                        log("Boot verification: Kestrel entry detected in GRUB menu!")
                    if "login:" in line or "kestrel-pc login:" in line:
                        login_seen = True
                        log("Boot verification: Deployed system reached login prompt!")
                        
        if grub_seen_kestrel and grub_seen_windows and login_seen:
            boot_success = True
            break
            
        time.sleep(2)
        if proc_boot.poll() is not None:
            log("QEMU boot verification VM exited unexpectedly.")
            break

    log("Terminating boot verification QEMU VM...")
    proc_boot.terminate()
    try:
        proc_boot.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc_boot.kill()
    qemu_stderr_boot.close()

    if boot_success:
        log("Boot verification completed successfully!")
    else:
        log("Boot verification failed.")
        sys.exit(1)

if __name__ == '__main__':
    main()
