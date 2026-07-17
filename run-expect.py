import subprocess
import time
import os
import sys

def log(msg):
    print(f"[expect-host] {msg}")

def send_string(proc, s):
    key_map = {
        ' ': 'spc',
        '.': 'dot',
        '-': 'minus',
        '=': 'equal',
        '/': 'slash',
        '_': 'shift-minus',
    }
    for char in s:
        key = key_map.get(char, char)
        proc.stdin.write(f"sendkey {key}\n".encode())
        proc.stdin.flush()
        time.sleep(0.1)  # 100ms delay to prevent buffer overflow

def main():
    # Clean up logs
    for f in ["vm-dry-run.log", "qemu-stderr.log"]:
        if os.path.exists(f):
            os.remove(f)

    qemu_cmd = [
        "qemu-system-x86_64",
        "-m", "2048",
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

    log("Starting QEMU VM...")
    qemu_stderr = open("qemu-stderr.log", "w")
    proc = subprocess.Popen(
        qemu_cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=qemu_stderr
    )

    # Wait for the log file to be created and for GRUB to load
    log("Waiting for GRUB menu to load...")
    grub_loaded = False
    start_time = time.time()
    
    while time.time() - start_time < 60:
        if os.path.exists("vm-dry-run.log"):
            with open("vm-dry-run.log", "r", errors="ignore") as f:
                content = f.read()
                if "Install Fedora 41" in content or "Test this media" in content:
                    grub_loaded = True
                    break
        time.sleep(0.5)

    if not grub_loaded:
        log("GRUB menu did not load within 60 seconds.")
        proc.terminate()
        sys.exit(1)

    log("GRUB menu detected. Ingesting edit commands...")
    # Press 'e' to edit
    proc.stdin.write(b"sendkey e\n")
    proc.stdin.flush()
    time.sleep(1.5)

    # Move to the end of the line
    proc.stdin.write(b"sendkey end\n")
    proc.stdin.flush()
    time.sleep(0.5)

    # Type parameter
    log("Injecting systemd.unit=multi-user.target...")
    send_string(proc, " systemd.unit=multi-user.target")
    time.sleep(0.5)

    # Press Ctrl+X to boot
    log("Sending boot command (Ctrl+X)...")
    proc.stdin.write(b"sendkey ctrl-x\n")
    proc.stdin.flush()
    
    log("VM booting in headless mode. Monitoring logs...")
    
    # Read vm-dry-run.log and print Kestrel installation progress
    success = False
    logged_positions = 0
    start_time = time.time()
    
    while time.time() - start_time < 1200:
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

    log("Terminating QEMU VM...")
    proc.terminate()
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill()
    qemu_stderr.close()

    if success:
        log("Dry run completed successfully.")
    else:
        log("Dry run failed or timed out.")
        sys.exit(1)

if __name__ == '__main__':
    main()
