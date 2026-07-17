# kestrel-live.ks
# Kickstart file for building the custom Fedora Kinoite Live ISO for Kestrel.

# Use the official Fedora Kinoite ostree reference
ostreesetup --osname="fedora" --remote="fedora" --url="https://ostree.fedoraproject.org" --ref="fedora/41/x86_64/kinoite" --nogpg

# Keyboard, language, and timezone settings
keyboard us
lang en_US.UTF-8
timezone UTC

# Enable firewall and set up basic networking
firewall --enabled --service=ssh
network --bootproto=dhcp --device=link --activate

# Repository configuration for package inclusion
repo --name=fedora --mirrorlist=https://mirrors.fedoraproject.org/mirrorlist?repo=fedora-41&arch=x86_64
repo --name=updates --mirrorlist=https://mirrors.fedoraproject.org/mirrorlist?repo=updates-released-f41&arch=x86_64

# Package list for the Live ISO environment
%packages
@core
kernel
kernel-modules
kernel-modules-extra
jq
ostree
btrfs-progs
util-linux
networkmanager
bash
coreutils
%end

%pre
# This section runs in the live installer environment on boot of the ISO.
# We set up the files and service in the live environment and trigger live-bridge.sh.

# Create directories for the installation scripts and config
mkdir -p /opt/kestrel
mkdir -p /tmp/kestrel

# Copy our scripts, setup service, and config payload from the mounted installer media
cp -r /run/install/repo/linux/* /opt/kestrel/
cp /run/install/repo/kestrel-setup.service /etc/systemd/system/
cp /run/install/repo/install-config.json /tmp/kestrel/install-config.json

# Reload systemd and start the installation service immediately
systemctl daemon-reload
systemctl start kestrel-setup.service
%end
