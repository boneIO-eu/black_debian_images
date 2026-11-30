#!/bin/bash
## RUN sudo ./prepare_image.sh
# Check if script is run with sudo/root privileges
if [[ $EUID -ne 0 ]]; then
   echo "ERROR: This script must be run with sudo privileges!" 
   echo "Usage: sudo $0"
   exit 1
fi

echo "--- START: Preparing Debian 13 image ---"

# --- 0. UTF-8 CONFIGURATION ---
echo "0/5: Configuring UTF-8 locale..."
sed -i 's/# en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen en_US.UTF-8
update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

# --- 1. ONE-TIME HOSTNAME SETUP ---
echo "1/5: Installing one-time hostname setup service..."

cat << 'EOF' > /usr/local/bin/set-hostname-once.sh
#!/bin/bash
MAC=$(cat /sys/class/net/eth0/address 2>/dev/null)
if [ -n "$MAC" ] && [ "$MAC" != "none" ]; then
    MAC_CLEAN=$(echo $MAC | tr -d ':')
    ID=${MAC_CLEAN: -6}
    NEW_HOSTNAME="blk$ID"
    hostnamectl set-hostname "$NEW_HOSTNAME"
    sed -i "s/127.0.1.1.*/127.0.1.1\t$NEW_HOSTNAME/g" /etc/hosts
fi
# Disable service after execution
systemctl disable set-hostname-once.service
EOF
chmod +x /usr/local/bin/set-hostname-once.sh

cat << 'EOF' > /etc/systemd/system/set-hostname-once.service
[Unit]
Description=Set hostname based on MAC (runs once)
After=network-pre.target
Before=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/set-hostname-once.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl enable set-hostname-once.service
echo "   Service set-hostname-once.service installed"

# --- 2. APT CLEANUP ---
echo "2/5: Cleaning packages and APT cache..."
apt-get autoremove -y
apt-get clean

# --- 3. SYSTEM CLEANUP ---
echo "3/5: Removing unique identifiers and logs..."

# Clean systemd logs
journalctl --vacuum-time=0d

# Clean Machine ID (important for DHCP)
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
ln -sf /etc/machine-id /var/lib/dbus/machine-id

# Remove DHCP leases
rm -rf /var/lib/dhcp/*
rm -rf /var/lib/NetworkManager/*.lease

# Remove SSH host keys; sshd makes new ones on the device at first start.
# Host keys are made by sshd's own unit, on the device, the first time it
# starts: ssh-keygen -A creates only the keys that are missing. This used to be
# bbbio-set-sysconf's job, through /etc/bbb.io/ssh_regenerate, and it never ran:
# the unit is conditioned on /boot/firmware/sysconf.txt, and since that mount
# became nofail (1.6.24) nothing orders it before the check — so a fresh image
# booted with no host keys and sshd refused to start, every time. No marker
# either, or sysconf would regenerate the keys on a later boot that won the
# race and change the host's fingerprint under everyone who trusted it.
mkdir -p /etc/systemd/system/ssh.service.d
cat > /etc/systemd/system/ssh.service.d/10-boneio-hostkeys.conf <<'HOSTKEYS_EOF'
[Service]
ExecStartPre=
ExecStartPre=/usr/bin/ssh-keygen -A
ExecStartPre=/usr/sbin/sshd -t
HOSTKEYS_EOF
rm -f /etc/ssh/ssh_host_* /etc/bbb.io/ssh_regenerate

# Clean text logs and tmp directories
find /var/log -type f -exec truncate -s 0 {} \;
rm -rf /tmp/*
rm -rf /var/tmp/*
# The build board's runtime state, relay polarity flags included.
rm -f /home/boneio/boneiostate.json
# Panel accounts: an image must reach every owner at the first-run wizard.
rm -f /home/boneio/boneio/users.json /home/boneio/boneio/users.json.*

# Drop the build-time sudo rule and expire the shipped password (F-04).
#
# setup_boneio.sh does this too, in its own sealing step. Repeated here because
# this script is the standalone way to seal an image, and an image sealed only
# this way would otherwise ship with 'boneio ALL=(ALL) NOPASSWD: ALL' left
# behind by build_image_usb.sh.
if [ -e /etc/sudoers.d/boneio-setup ]; then
    rm -f /etc/sudoers.d/boneio-setup
    echo "   Removed the build-time NOPASSWD sudo rule"
fi
if id boneio >/dev/null 2>&1; then
    chage -d 0 boneio 2>/dev/null && echo "   boneio must set a new password at first login"
fi

# Clear Caddy certificates (so new device generates fresh certs with correct hostname)
CADDY_DATA_DIR="/home/boneio/docker/nodered/caddy/data"
CADDY_CONFIG_DIR="/home/boneio/docker/nodered/caddy/config"
if [ -d "$CADDY_DATA_DIR" ]; then
    rm -rf "$CADDY_DATA_DIR"/*
    echo "   Cleared Caddy data directory"
fi
if [ -d "$CADDY_CONFIG_DIR" ]; then
    rm -rf "$CADDY_CONFIG_DIR"/*
    echo "   Cleared Caddy config directory"
fi

# The packaged Caddy's authority, certificates and the proxy's per-device files.
# A fresh device mints its own on the first start.
rm -rf /var/lib/caddy/.local/share/caddy/pki /var/lib/caddy/.local/share/caddy/certificates
rm -f /var/lib/boneio/proxy/last_hostname /var/lib/boneio/proxy/root.crt \
      /var/lib/boneio/proxy/switch.json /var/lib/boneio/proxy/switch.log \
      /var/lib/boneio/proxy/compose.before
rm -rf /run/boneio-proxy
echo "   Cleared the packaged Caddy's authority and proxy state"

# --- 4. FINALIZATION ---
echo "4/5: Shutting down system..."
echo "--------------------------------------------------------"
echo "DONE! Hostname will be set to blk[MAC] on first boot."
echo "System will shut down in 3 seconds. Then remove the card and create image."
echo "--------------------------------------------------------"

sleep 3
# Clear bash history
history -c
rm -f /root/.bash_history
rm -f /home/*/.bash_history
sync
halt -f