#!/usr/bin/env bash
#
# Systemd unit ownership (Ubuntu 26 full images):
# - runner-user.sh: base disables for every full image (timers.target, snapd,
#   unused services); minimal images use runner-finalize-units.sh instead
# - configure-full-rolaunch.sh (this script): base full-image rolaunch contract
#   (rolaunch.service, networkd/resolved, default target, unused generators/units)
# - finalize-rolaunch-descendant.sh: descendant-only re-enforcement after extra
#   package installs (must not override descendant default.target or custom units)

set -euo pipefail

IMAGE_OS="${IMAGE_OS:-}"
ROLAUNCH_SOURCE="${ROLAUNCH_SOURCE:-}"

if [[ "${IMAGE_OS}" != "ubuntu26" ]]; then
  echo "[configure-full-rolaunch] keeping cloud-init for ${IMAGE_OS}"
  exit 0
fi

if [[ -z "${ROLAUNCH_SOURCE}" || ! -x "${ROLAUNCH_SOURCE}" ]]; then
  echo "Missing rolaunch binary at ${ROLAUNCH_SOURCE:-<unset>}" >&2
  exit 1
fi

echo "[configure-full-rolaunch] installing rolaunch and the measured fast-boot contract"

. /etc/os-release
if [[ "${VERSION_CODENAME:-}" != "resolute" ]]; then
  echo "Expected Ubuntu Resolute for ${IMAGE_OS}, found ${VERSION_CODENAME:-unknown}" >&2
  exit 1
fi

debian_arch="$(dpkg --print-architecture)"
case "${debian_arch}" in
  amd64)
    ubuntu_mirror="https://archive.ubuntu.com/ubuntu/"
    ubuntu_security_mirror="https://security.ubuntu.com/ubuntu/"
    ;;
  arm64)
    ubuntu_mirror="https://ports.ubuntu.com/ubuntu-ports/"
    ubuntu_security_mirror="https://ports.ubuntu.com/ubuntu-ports/"
    ;;
  *)
    echo "Unsupported Debian architecture for full rolaunch: ${debian_arch}" >&2
    exit 1
    ;;
esac

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y linux-aws

install -D -m 0755 "${ROLAUNCH_SOURCE}" /usr/bin/rolaunch

# rolaunch starts once the local filesystems are mounted and the resolver is
# up, not after basic.target: growing the root to its volume takes 0.3 to
# 0.5 s, the user data waits for it, and started here it runs while the
# network comes up. (It cannot start earlier: runs-on-syn-reroll.service is
# ordered before it.)
# The user data is therefore no longer ordered after basic.target. That of a
# RunsOn stack (v2.12 and later) only writes and starts the agent's unit,
# which has default dependencies and waits for basic.target itself.
#
# A runner whose launcher failed never starts its agent. Power it off so that
# InstanceInitiatedShutdownBehavior=terminate retires it within seconds instead
# of leaving it to idle until housekeeping.
cat > /etc/systemd/system/rolaunch.service <<'EOF'
[Unit]
Description=ROLaunch
DefaultDependencies=no
Wants=systemd-networkd.service systemd-resolved.service
After=local-fs.target systemd-tmpfiles-setup.service systemd-resolved.service
Conflicts=shutdown.target
Before=shutdown.target
FailureAction=poweroff

[Service]
Type=oneshot
TimeoutStartSec=infinity
ExecStart=/usr/bin/rolaunch --mode=full --timeout=60s
RemainAfterExit=yes
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=multi-user.target
EOF

# Cloud-init previously selected these mirrors during first boot. Seal the
# architecture-appropriate Resolute sources into the image instead.
cat > /etc/apt/sources.list.d/ubuntu.sources <<EOF
Types: deb
URIs: ${ubuntu_mirror}
Suites: resolute resolute-updates resolute-backports
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: ${ubuntu_security_mirror}
Suites: resolute-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
rm -f /etc/apt/sources.list

# RunsOn launches Ubuntu 26 on Nitro instances with one primary ENA. Let
# networkd obtain IPv4, IPv6, DNS, domains, NTP, routes, and MTU directly from
# the VPC instead of starting cloud-init and netplan on every runner.
install -d -m 0755 /etc/systemd/network
cat > /etc/systemd/network/10-runs-on-ec2.network <<'EOF'
[Match]
Driver=ena

[Network]
DHCP=yes
IPv6AcceptRA=yes
IPv6DuplicateAddressDetection=0
DNSDefaultRoute=yes
LLMNR=no

[DHCPv4]
UseDNS=yes
UseDomains=yes
UseHostname=no
UseNTP=yes
UseMTU=yes
RouteMetric=100

[DHCPv6]
UseDNS=yes
UseDomains=yes
UseHostname=no
UseNTP=yes
WithoutRA=solicit
RouteMetric=100

[IPv6AcceptRA]
UseDNS=yes
UseDomains=yes
RouteMetric=100
EOF

# The builder's network identity must not enter the AMI. Netplan stays
# installed for the full-image tool contract, but it does no work during boot.
rm -f /etc/netplan/*.yaml
rm -f /etc/cloud/cloud.cfg.d/99-runs-on-rolaunch-network.cfg

# Preserve DNS servers and search domains from the VPC DHCP option set.
rm -f /etc/resolv.conf
ln -s ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf

cloud-init clean --logs || true
rm -rf /var/lib/cloud/*
install -D -m 0644 /dev/null /etc/cloud/cloud-init.disabled
systemctl disable \
  cloud-init-main.service \
  cloud-init-local.service \
  cloud-init-network.service \
  cloud-config.service \
  cloud-final.service \
  cloud-init-hotplugd.service \
  cloud-init-hotplugd.socket \
  netplan-configure.service
systemctl mask \
  cloud-init-main.service \
  cloud-init-local.service \
  cloud-init-network.service \
  cloud-config.service \
  cloud-final.service \
  cloud-init-hotplugd.service \
  cloud-init-hotplugd.socket \
  netplan-configure.service
systemctl unmask \
  systemd-networkd.service \
  systemd-networkd.socket \
  systemd-resolved.service
systemctl enable systemd-networkd.service systemd-resolved.service
systemctl mask \
  systemd-networkd-wait-online.service \
  systemd-networkd-wait-online@.service
for unit in \
  cloud-init-main.service \
  cloud-init-local.service \
  cloud-init-network.service \
  cloud-config.service \
  cloud-final.service \
  cloud-init-hotplugd.service \
  cloud-init-hotplugd.socket \
  netplan-configure.service; do
  [[ "$(systemctl is-enabled "${unit}")" == "masked" ]]
done

# Keep the full image's service surface. Remove only measured boot-path work
# that rolaunch replaces or that does not contribute to a one-shot runner.
systemctl unmask \
  proc-sys-fs-binfmt_misc.automount \
  ssh.service \
  ssh.socket \
  systemd-networkd.service \
  systemd-networkd.socket
systemctl disable systemd-binfmt.service ssh.service ssh.socket ldconfig.service || true
# Keep Podman's DHCP proxy and the disk manager available on demand without
# starting either daemon on every headless runner boot.
systemctl disable netavark-dhcp-proxy.service udisks2.service
systemctl enable netavark-dhcp-proxy.socket
systemctl mask systemd-journal-flush.service
rm -f \
  /etc/systemd/system/sysinit.target.wants/systemd-binfmt.service \
  /etc/systemd/system/ldconfig-after-rolaunch.service \
  /etc/systemd/system/sysinit.target.wants/ldconfig.service \
  /lib/systemd/system/sysinit.target.wants/systemd-binfmt.service \
  /lib/systemd/system/sysinit.target.wants/ldconfig.service \
  /usr/lib/systemd/system/sysinit.target.wants/systemd-binfmt.service \
  /usr/lib/systemd/system/sysinit.target.wants/ldconfig.service

# Default to multi-user.target on headless runners instead of graphical.target.
systemctl set-default multi-user.target

# Mask unused systemd generators so PID 1 and daemon-reload (triggered by
# user-data's `systemctl enable --now runs-on-bootstrap.service`) skip
# cloud-init, netplan, VMware/LXD, and TPM/verity/hibernate probes while
# keeping fstab, getty, postgresql, crypttab, rc.local, Quadlet, and ssh.
install -d -m 0755 /etc/systemd/system-generators
for generator in \
  cloud-init-generator \
  friendly-recovery \
  lxd-agent-generator \
  netplan \
  nfsroot-generator \
  open-vm-tools-apparmor-generator \
  rpc-pipefs-generator \
  systemd-debug-generator \
  systemd-factory-reset-generator \
  systemd-gpt-auto-generator \
  systemd-hibernate-resume-generator \
  systemd-import-generator \
  systemd-integritysetup-generator \
  systemd-run-generator \
  systemd-system-update-generator \
  systemd-sysv-generator \
  systemd-tpm2-generator \
  systemd-veritysetup-generator; do
  ln -sfn /dev/null "/etc/systemd/system-generators/${generator}"
done

# Disable unused boot-time services, sockets, and timers that add CPU/IO
# contention during runner startup without affecting the full runner contract
# or descendant remote-fs/EFS mounts.
systemctl disable \
  networkd-dispatcher.service \
  virtlockd.service virtlockd.socket virtlockd-admin.socket \
  virtlogd.service virtlogd.socket virtlogd-admin.socket \
  sysstat.service sysstat-collect.timer sysstat-rotate.timer sysstat-summary.timer \
  rpcbind.service rpcbind.socket \
  acpid.service acpid.socket acpid.path \
  blk-availability.service open-iscsi.service iscsid.socket \
  dm-event.socket lvm2-lvmpolld.socket \
  lxd-installer.socket \
  apport.service apport-autoreport.path apport-autoreport.timer apport-forward.socket \
  dmesg.service finalrd.service \
  pollinate.service open-vm-tools.service secureboot-db.service \
  ua-reboot-cmds.service ssl-cert.service stunnel.target \
  sshd-keygen.service uuidd.socket machines.target \
  netavark-firewalld-reload.service \
  xfs_scrub_all.timer e2scrub_all.timer fstrim.timer man-db.timer \
  mdcheck_continue.timer mdcheck_start.timer mdmonitor-oneshot.timer \
  motd-news.timer logrotate.timer ua-timer.timer \
  tpm-udev.path \
  2>/dev/null || true

# Mask static early-boot units that still activate via /usr/lib/systemd/system/*.wants
# and perform no useful work on ephemeral Nitro runners.
systemctl mask \
  systemd-fsck-root.service \
  systemd-network-generator.service \
  systemd-pstore.service \
  modprobe@efi_pstore.service \
  systemd-udev-load-credentials.service \
  dracut-shutdown.service \
  systemd-ask-password-console.path \
  systemd-ask-password-wall.path \
  systemd-ask-password.socket \
  systemd-creds.socket \
  systemd-factory-reset.socket \
  systemd-importd.socket \
  systemd-mute-console.socket \
  systemd-sysext.socket \
  systemd-firstboot.service \
  systemd-hwdb-update.service \
  systemd-journal-catalog-update.service \
  systemd-update-done.service \
  systemd-hibernate-clear.service \
  systemd-pcrmachine.service \
  systemd-pcrnvdone.service \
  systemd-pcrphase-sysinit.service \
  systemd-pcrphase.service \
  systemd-pcrproduct.service \
  systemd-tpm2-setup-early.service \
  systemd-tpm2-setup.service \
  systemd-pcrextend.socket \
  systemd-pcrlock.socket \
  2>/dev/null || true

# Start systemd-networkd in parallel with systemd-udevd (keeping
# network-pre.target for runs-on-syn-reroll and descendant firewalls) instead
# of serializing networkd's ~130-190 ms startup behind udevd's ~115-170 ms.
cp /usr/lib/systemd/system/systemd-networkd.service /etc/systemd/system/systemd-networkd.service
sed -i 's/^After=.*/After=network-pre.target systemd-modules-load.service systemd-sysctl.service systemd-sysusers.service/' /etc/systemd/system/systemd-networkd.service
grep -qxF 'After=network-pre.target systemd-modules-load.service systemd-sysctl.service systemd-sysusers.service' /etc/systemd/system/systemd-networkd.service

# Trigger and settle net devices first so eth0 is initialized in <5 ms instead
# of queuing behind 100+ coldplug uevents, then trigger all remaining devices.
install -d -m 0755 /etc/systemd/system/systemd-udev-trigger.service.d
cat > /etc/systemd/system/systemd-udev-trigger.service.d/10-prioritize-net.conf <<'EOF'
[Unit]
After=systemd-udevd.service

[Service]
ExecStart=
ExecStart=-udevadm trigger --type=devices --subsystem-match=net --action=add --settle
ExecStart=-udevadm trigger --type=all --action=add --subsystem-nomatch=net --prioritized-subsystem=module,block,tpmrm,tty,input
EOF

# Scope 99-readahead.rules to whole block disks so udev coldplug does not fire
# failing sysfs lookups on partitions and bus drivers (sdei, sdio, sd).
if [[ -f /etc/udev/rules.d/99-readahead.rules ]]; then
  cat > /etc/udev/rules.d/99-readahead.rules <<'EOF'
ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="sd*|nvme*n*", ATTR{queue/read_ahead_kb}="128"
EOF
fi

# Remove dead cloud-init login profile scripts.
rm -f /etc/profile.d/Z99-cloud-locale-test.sh /etc/profile.d/Z99-cloudinit-warnings.sh

# PID 1 starts no mount unit while its mount monitor is rate limited (five
# changes a second, which the API mounts of early boot exceed). A mount
# ordered before local-fs.target then holds sysinit.target, and every unit
# after it, for about 0.8 s. No job needs /boot or the EFI partition that
# early: nofail takes them out of local-fs.target and they mount beside the
# boot. grub-initrd-fallback.service clears initrdfail in /boot/grub/grubenv
# and must wait for /boot itself, or the next GRUB boot loads the initramfs.
sed -i -E '/[[:space:]]\/boot(\/efi)?[[:space:]]/{/nofail/!s/^(\S+\s+\S+\s+\S+\s+)(\S+)/\1\2,nofail/}' /etc/fstab
# Skip boot-time fsck passes on ephemeral EBS volumes.
awk 'BEGIN{OFS="\t"} /^#/ || NF<6 {print; next} {$6="0"; print}' /etc/fstab > /etc/fstab.new
mv /etc/fstab.new /etc/fstab
if awk '$1 !~ /^#/ && $2 ~ /^\/boot(\/efi)?$/ && $4 !~ /(^|,)nofail(,|$)/' /etc/fstab | grep -q .; then
  echo "a /boot entry of /etc/fstab is still ordered before local-fs.target" >&2
  exit 1
fi
install -d -m 0755 /etc/systemd/system/grub-initrd-fallback.service.d
cat > /etc/systemd/system/grub-initrd-fallback.service.d/10-boot-mount.conf <<'EOF'
[Unit]
RequiresMountsFor=/boot
EOF
# The same wait, for an image file (/var/lib/machines.raw) no runner has.
systemctl mask var-lib-machines.mount

for unit in \
  amazon-ssm-agent.service \
  chrony.service \
  irqbalance.service \
  systemd-networkd.service \
  grub-common.service \
  grub-initrd-fallback.service; do
  if systemctl list-unit-files "${unit}" --no-legend | grep -q "^${unit}"; then
    systemctl enable "${unit}"
  fi
done

sed -i 's/^Storage=Volatile$/Storage=volatile/' /etc/systemd/journald.conf
grep -qxF 'Storage=volatile' /etc/systemd/journald.conf || echo 'Storage=volatile' >> /etc/systemd/journald.conf

# The same console and network arguments prepare-direct-uefi.sh adds to the
# direct x64 boot, for arm64 and for the GRUB fallback: systemd 259 otherwise
# waits 333 ms for each of three serial-console replies that never come, and
# net.ifnames=0 keeps the network card eth0 (no rename before DHCP). Mount / rw
# directly and include fstab's discard,errors=remount-ro in rootflags so
# systemd-fsck-root is skipped cleanly.
install -d -m 0755 /etc/default/grub.d
cat > /etc/default/grub.d/95-runs-on-console.cfg <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT quiet net.ifnames=0 systemd.tty.term.console=linux systemd.tty.rows.console=24 systemd.tty.columns.console=80 rw"
EOF
for grub_cfg in /etc/default/grub.d/*.cfg; do
  if grep -q 'rootflags=' "${grub_cfg}"; then
    grep -qE "rootflags=[^ \"']*discard" "${grub_cfg}" || sed -i -E "s/(rootflags=[^ \"']+)/\1,discard/g" "${grub_cfg}"
    grep -qE "rootflags=[^ \"']*errors=remount-ro" "${grub_cfg}" || sed -i -E "s/(rootflags=[^ \"']+)/\1,errors=remount-ro/g" "${grub_cfg}"
  fi
done

# Load the NIC driver with systemd-modules-load; udev coldplug only probes it
# about 1.5 s into userspace.
install -d -m 0755 /etc/modules-load.d
printf 'ena\n' > /etc/modules-load.d/ena.conf

# Legacy parallel-port and wireless stacks are unused on EC2 runners.
install -d -m 0755 /etc/modprobe.d
cat > /etc/modprobe.d/runs-on-ec2-blacklist.conf <<'EOF'
blacklist ppdev
blacklist parport_pc
blacklist parport
blacklist cfg80211
EOF

update-grub
for variable in \
  initrdfail \
  initrdless_boot_fallback_triggered \
  recordfail \
  prev_entry; do
  grub-editenv /boot/grub/grubenv unset "${variable}" || true
done

# No builder identity, key, or completion marker may survive into the AMI.
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
rm -f /etc/ssh/ssh_host_*
rm -f /home/ubuntu/.ssh/authorized_keys /root/.ssh/authorized_keys
rm -f \
  /var/lib/rolaunch/instance-identity.json \
  /var/lib/rolaunch/runs-on-user-data.done \
  /var/lib/rolaunch/timings.json \
  /var/lib/rolaunch/user-data.sh
rm -rf /var/lib/rolaunch/prefetched

systemctl daemon-reload
systemctl enable rolaunch.service
systemd-analyze verify --man=no rolaunch.service systemd-networkd.service systemd-udev-trigger.service

apt-get clean
rm -rf /var/lib/apt/lists/*
sync
sync
