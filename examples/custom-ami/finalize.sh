#!/bin/bash
set -euo pipefail

# Wait for the builder's boot script before clearing its state.
if [[ -f /etc/systemd/system/rolaunch.service ]]; then
  systemctl start rolaunch.service
  rm -f \
    /var/lib/rolaunch/instance-identity.json \
    /var/lib/rolaunch/runs-on-user-data.done \
    /var/lib/rolaunch/timings.json \
    /var/lib/rolaunch/user-data.sh
  rm -rf /var/lib/rolaunch/prefetched
  truncate -s 0 /etc/machine-id
  rm -f /var/lib/dbus/machine-id
else
  cloud-init status --wait
  cloud-init clean --logs --machine-id
  rm -rf /var/lib/cloud/*
fi

# Ubuntu 26 full uses networkd directly. Restore its boot settings
# in case a package enabled extra services during installation.
if [[ -f /etc/systemd/network/10-runs-on-ec2.network ]]; then
  rm -f /etc/netplan/*.yaml
  systemctl disable netavark-dhcp-proxy.service udisks2.service
  systemctl enable netavark-dhcp-proxy.socket
  rm -f \
    /etc/systemd/system/sysinit.target.wants/systemd-binfmt.service \
    /lib/systemd/system/sysinit.target.wants/systemd-binfmt.service \
    /usr/lib/systemd/system/sysinit.target.wants/systemd-binfmt.service
fi

# Remove the temporary copies of local packages and binaries.
rm -rf /tmp/ami-files

# Leave the current SSH session running until Packer finishes.
systemctl disable ssh.service
if systemctl is-enabled --quiet ssh.socket; then
  systemctl disable ssh.socket
fi
rm -f /home/ubuntu/.ssh/authorized_keys /root/.ssh/authorized_keys
shred -u /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub

if [[ -d /var/log/journal ]]; then
  find /var/log/journal -mindepth 1 -delete
fi
sync
