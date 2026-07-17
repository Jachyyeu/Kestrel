import subprocess
import os
import sys
import time
import shutil
import socket

def log(msg):
    print(f"[dry-run-host] {msg}")

def main():
    log("Preparing OVMF variables...")
    if os.path.exists("OVMF_VARS.fd"):
        os.remove("OVMF_VARS.fd")
    shutil.copy("/usr/share/edk2/x64/OVMF_VARS.4m.fd", "OVMF_VARS.fd")

    # Ensure clean logs and screenshots
    for f in ["vm.log", "screenshot.ppm", "qemu-monitor.sock", "qemu-stderr.log"]:
        if os.path.exists(f):
            try:
                os.remove(f)
            except Exception:
                pass

    # Command to run QEMU (using file-backed serial and direct UEFI kernel boot)
    qemu_cmd = [
        "qemu-system-x86_64",
        "-enable-kvm",
        "-cpu", "host",
        "-m", "4096",
        "-smp", "2",
        "-drive", "if=pflash,format=raw,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.4m.fd",
        "-drive", "if=pflash,format=raw,file=OVMF_VARS.fd",
        # VirtIO SCSI Controller for CD-ROM
        "-device", "virtio-scsi-pci,id=scsi0",
        "-drive", "file=kestrel-installer.iso,media=cdrom,if=none,id=cd0",
        "-device", "scsi-cd,bus=scsi0.0,drive=cd0",
        # VirtIO Block for target disk
        "-drive", "file=target-disk.img,format=raw,if=virtio",
        "-kernel", "vmlinuz",
        "-initrd", "initrd.img",
        "-append", "inst.stage2=hd:LABEL=Fedora-Knt-ostree-x86_64-41 console=tty0 console=ttyS0 inst.ks=hd:LABEL=Fedora-Knt-ostree-x86_64-41:/kestrel-live.ks",
        "-serial", "file:vm.log", # Write serial output directly to file
        "-display", "none",
        "-monitor", "unix:qemu-monitor.sock,server,nowait",
        # VirtIO Network
        "-netdev", "user,id=net0",
        "-device", "virtio-net-pci,netdev=net0"
    ]

    log("Starting QEMU VM...")
    qemu_stderr = open("qemu-stderr.log", "w")
    proc = subprocess.Popen(
        qemu_cmd,
        stdout=subprocess.DEVNULL,
        stderr=qemu_stderr
    )

    # Wait for the log file to be created
    log("Waiting for serial log file to be initialized...")
    while not os.path.exists("vm.log"):
        time.sleep(0.1)
        if proc.poll() is not None:
            log("QEMU exited before initializing serial log.")
            sys.exit(1)

    success = False
    setup_logs = []
    
    # Timeout settings: 10 minutes (600 seconds)
    start_time = time.time()
    last_screenshot_time = start_time
    timeout = 600

    try:
        with open("vm.log", "r", errors="ignore") as f:
            while True:
                # Check for timeout
                current_time = time.time()
                if current_time - start_time > timeout:
                    log("TIMEOUT reached!")
                    break

                # Check if QEMU process terminated
                if proc.poll() is not None:
                    # Drain any remaining lines
                    for line in f.readlines():
                        if any(tag in line for tag in ["[live-bridge]", "[disk]", "[bootstrap]", "[bootloader]", "[drivers]"]):
                            setup_logs.append(line.strip())
                            print(line.strip())
                        if "Kestrel installation is complete" in line:
                            success = True
                    log("QEMU process exited early.")
                    break

                # Read line from file
                line = f.readline()
                if not line:
                    time.sleep(0.1)
                    
                    # Take a screenshot every 15 seconds to monitor progress
                    if time.time() - last_screenshot_time > 15:
                        last_screenshot_time = time.time()
                        if os.path.exists("qemu-monitor.sock"):
                            try:
                                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                                s.connect("qemu-monitor.sock")
                                s.sendall(b"screendump screenshot.ppm\n")
                                resp = s.recv(1024)
                                s.close()
                                log(f"Screen snapshot dumped at {int(time.time() - start_time)}s. Monitor response: {resp.decode().strip()}")
                            except Exception as ex:
                                log(f"Monitor connection failed: {ex}")
                    continue

                # Filter and print setup progress logs
                if any(tag in line for tag in ["[live-bridge]", "[disk]", "[bootstrap]", "[bootloader]", "[drivers]"]):
                    setup_logs.append(line.strip())
                    print(line.strip())

                # Detect success condition
                if "Kestrel installation is complete" in line:
                    log("SUCCESS detected in console output!")
                    success = True
                    break

    except Exception as e:
        log(f"Exception during VM run: {e}")
    finally:
        log("Terminating QEMU VM...")
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
        try:
            qemu_stderr.close()
        except Exception:
            pass

    if not success:
        log("Dry run failed.")
        sys.exit(1)

    log("Dry run logs gathered successfully.")
    
    # Verify the partition structure on the target-disk.img inside the container
    log("Verifying partition structure on target-disk.img inside the container...")
    verify_cmd = [
        "docker", "exec", "kestrel-builder", "bash", "-c",
        """
        set -e
        loopdev=$(losetup --find --show /work/target-disk.img)
        kpartx -av "$loopdev" >/dev/null
        sleep 1
        
        # Verify btrfs partition exists
        part_device="/dev/mapper/$(basename "$loopdev")p3"
        if [ ! -b "$part_device" ]; then
            echo "ERROR: Partition p3 not found"
            kpartx -d "$loopdev"
            losetup -d "$loopdev"
            exit 1
        fi
        
        # Mount and list subvolumes
        mkdir -p /tmp/mount_test
        mount "$part_device" /tmp/mount_test
        echo "=== Btrfs Subvolume List ==="
        btrfs subvolume list /tmp/mount_test
        umount /tmp/mount_test
        
        kpartx -d "$loopdev"
        losetup -d "$loopdev"
        """
    ]
    
    verify_proc = subprocess.run(verify_cmd, capture_output=True, text=True)
    print(verify_proc.stdout)
    if verify_proc.returncode != 0:
        log("Verification failed.")
        print(verify_proc.stderr)
        sys.exit(1)
        
    log("Verification succeeded!")
    
    # Write summary of last 10 lines of setup logs
    print("\n=== Last 10 Lines of Setup Log ===")
    for log_line in setup_logs[-10:]:
        print(log_line)

if __name__ == "__main__":
    main()
