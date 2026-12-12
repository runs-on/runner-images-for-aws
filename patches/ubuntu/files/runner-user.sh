#!/bin/bash
set -ex

# make sure we have the latest packages
apt-get update
apt-get upgrade -y

echo "Setting up runner user..."
adduser --shell /bin/bash --disabled-password --gecos "" --uid 1001 runner
usermod -aG sudo runner
echo "%sudo   ALL=(ALL:ALL) NOPASSWD:ALL" >> /etc/sudoers
echo "Defaults env_keep += \"DEBIAN_FRONTEND\"" >> /etc/sudoers

# add bc, probably installed by PHP script originally
apt-get install -y bc
# add git-crypt
apt-get install -y git-crypt
# add ncdu
apt-get install -y ncdu
# add fio for warming up the runner
apt-get install -y fio

case "$(uname -m)" in
  x86_64) qemu_package=qemu-system-x86 ;;
  aarch64) qemu_package=qemu-system-arm ;;
  *) echo "Unsupported QEMU architecture" >&2; exit 1 ;;
esac

# add kvm virt, only available on metal instances
apt-get install -y "$qemu_package" libvirt-daemon-system libvirt-clients bridge-utils virtinst
modprobe kvm
usermod -aG kvm runner

# https://github.com/runs-on/runs-on/issues/261 for apptainer
# install uidmap and squashfs-tools
add-apt-repository universe
apt-get update -qq
apt-get install -y uidmap squashfs-tools
add-apt-repository -r universe

# install archive from cache
archive_name=$(ls /opt/runner-cache)
archive_path="/opt/runner-cache/$archive_name"
echo "Installing runner from $archive_path"
tar xzf "$archive_path" -C /home/runner
rm -rf /opt/runner-cache
# test presence of run.sh
test -s /home/runner/run.sh

# warmup runner
/home/runner/bin/Runner.Listener warmup && rm -rf /home/runner/_diag

# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/set-time.html
echo 'server 169.254.169.123 prefer iburst minpoll 4 maxpoll 4' >  /etc/chrony/chrony.conf

# journald only accepts the lowercase value: "Volatile" is ignored and leaves a
# persistent journal on the root volume.
echo "Storage=volatile" >> /etc/systemd/journald.conf
echo "RuntimeMaxUse=64M" >> /etc/systemd/journald.conf
# A volatile journal has no per-user files (journald only splits by UID on
# persistent storage), so the runner reads /run/log/journal through the
# journal groups, as on GitHub-hosted runners.
usermod -aG adm,systemd-journal runner

apt-get purge plymouth update-notifier-common multipath-tools -y

# speed-up boot
systemctl disable timers.target
#  dev-hugepages.mount
# grub-common and grub-initrd-fallback stay enabled: they clear the GRUB flags
# that otherwise pin every later boot to the full initramfs.
systemctl disable console-setup.service hibinit-agent.service qemu-kvm.service lvm2-monitor.service rsyslog.service ubuntu-advantage.service vgauth.service setvtrgb.service systemd-journal-flush.service
systemctl disable snapd.seeded.service snapd.autoimport.service snapd.core-fixup.service snapd.recovery-chooser-trigger.service snapd.system-shutdown.service
# only on ubuntu 22.04
systemctl disable update-notifier-download.service plymouth-quit.service plymouth-quit-wait.service || true
systemctl disable libvirt-guests.service libvirtd.service systemd-machined.service || true
systemctl disable mono-xsp4.service || true
systemctl disable containerd.service docker.service
systemctl disable apport.service logrotate.service keyboard-setup.service systemd-update-utmp.service systemd-fsck-root.service systemd-tmpfiles-setup.service apparmor.service e2scrub_reap.service || true
systemctl disable ufw.service snapd.service snap.lxd.activate.service snapd.apparmor.service ec2-instance-connect.service snap.amazon-ssm-agent.amazon-ssm-agent.service cron.service || true
# With apparmor.service disabled, Ubuntu's runc and crun profiles are never
# loaded and runc runs unconfined. Ubuntu 26 forbids an unconfined process from
# changing profile (kernel.apparmor_restrict_unprivileged_unconfined=1), and
# from kernel 7.0.0-1016 that stacks every container's profile as
# docker-default//&unconfined, which denies signals between a container's own
# processes (issue 116). The bwrap and unprivileged_userns profiles are not
# loaded either, so kernel.apparmor_restrict_unprivileged_userns=1 (Ubuntu 24
# and 26) denies every unprivileged user namespace: bwrap, and with it Codex's
# sandbox, and `unshare -U` fail with "Permission denied". Runners hand out
# passwordless sudo, so neither restriction protects anything here: turn both
# off, as Ubuntu 22 has them. The leading "-" keeps systemd-sysctl quiet on
# kernels without the knob.
cat > /etc/sysctl.d/20-apparmor.conf <<'EOF'
# Ubuntu sets these to 1 in /usr/lib/sysctl.d/10-apparmor.conf (Ubuntu 24 the
# userns one only). These images do not start apparmor.service, so no profile
# is loaded: the kernel would stack every container's profile as
# docker-default//&unconfined, which denies signals between a container's own
# processes, and deny user namespaces to every unprivileged sandbox (bwrap).
# https://github.com/runs-on/runner-images-for-aws/issues/116
-kernel.apparmor_restrict_unprivileged_unconfined = 0
-kernel.apparmor_restrict_unprivileged_userns = 0
EOF
# Disable firmware update services, not needed for one-shot runners
systemctl disable fwupd.service fwupd-refresh.service || true
# Disable dpkg-db-backup service, not needed for one-shot runners
systemctl disable dpkg-db-backup.service dpkg-db-backup.timer || true
# Can spawn every 24h, not needed for one-shot runners
systemctl disable apt-news.service esm-cache.service || true
systemctl disable ec2-instance-connect.service ec2-instance-connect-harvest-hostkeys.service || true
systemctl disable ModemManager.service || true

# disable all podman services
find /lib/systemd/system -name 'podman*' -type f -exec systemctl disable {} \;

# disable all php services
find /lib/systemd/system -name 'php*' -type f -exec systemctl disable {} \;

# cleanup
rm -f /home/ubuntu/minikube-linux-amd64
rm -rf /usr/share/doc
rm -rf /usr/share/man
rm -rf /usr/share/icons

# Make sure to keep linux kernel source code, useful for compiling modules etc.
# rm -rf /usr/src/linux-*

rm -rf /usr/local/n
rm -rf /usr/local/doc

rm -rf /var/lib/gems/**/doc ; rm -rf /var/lib/gems/**/cache ; rm -rf /usr/share/ri
rm -rf /usr/local/share/vcpkg/.git
rm -rf /var/lib/ubuntu-advantage

# Remove test folders from cached python versions, they take up a lot of space
for dir in /opt/hostedtoolcache/Python/**/**/lib/python*/test; do
  echo "Removing $dir"
  rm -rf "$dir"
done

for dir in /opt/hostedtoolcache/go/**/**/test; do
  echo "Removing $dir"
  rm -rf "$dir"
done

for dir in /opt/hostedtoolcache/PyPy/**/**/lib/pypy*/test; do
  echo "Removing $dir"
  rm -rf "$dir"
done

# Those dirs end up being duplicated between /etc/skel and /home/runner, just move them over
for dir in .sbt .cargo .rustup .nvm .dotnet; do
  if [ -d "/etc/skel/$dir" ]; then
    rm -rf /home/runner/$dir && mv /etc/skel/$dir /home/runner/
  fi
  rm -rf /root/$dir
done

# reset root files to blank state
cp /etc/skel/.bashrc /root/
cp /etc/skel/.profile /root/

apt autoremove --purge snapd -y
apt-mark hold snapd
rm -rf /var/cache/snapd/ /root/snap

# make sure runner user owns everything in their home directory
chown -R runner:runner /home/runner

# Ubuntu 26's cloud image creates an ext4 orphan_file (~155 blocks) that the
# kernel reads block-by-block on every root mount (~60-90 ms per boot). Strip
# it offline during the build's upcoming reboot via a temporary dracut
# pre-mount hook, which after-reboot.sh removes once the feature is gone.
root_dev="$(findmnt -n -o SOURCE / || true)"
if [ -d /usr/lib/dracut/modules.d ] && [ -b "${root_dev}" ] && dumpe2fs -h "${root_dev}" 2>/dev/null | grep -q 'orphan_file'; then
  moddir="/usr/lib/dracut/modules.d/99runs-on-strip-orphan"
  mkdir -p "${moddir}" /etc/dracut.conf.d
  cat > "${moddir}/module-setup.sh" <<'EOF'
#!/bin/bash
check() { return 0; }
depends() { return 0; }
install() {
  inst_multiple tune2fs e2fsck blkid
  inst_hook pre-mount 99 "$moddir/strip-orphan.sh"
}
EOF
  chmod 0755 "${moddir}/module-setup.sh"
  cat > "${moddir}/strip-orphan.sh" <<'EOF'
#!/bin/sh
dev=""
if [ -n "${root:-}" ]; then
  cand="${root#block:}"
  [ -b "$cand" ] && dev="$cand"
fi
if [ -z "$dev" ]; then
  for arg in $(cat /proc/cmdline); do
    case "$arg" in
      root=PARTUUID=*)
        dev="$(blkid -t "PARTUUID=${arg#root=PARTUUID=}" -o device 2>/dev/null | head -n1)"
        ;;
    esac
  done
fi
if [ -n "$dev" ] && [ -b "$dev" ] && command -v tune2fs >/dev/null 2>&1; then
  e2fsck -fp "$dev" >/dev/null 2>&1 || true
  tune2fs -O ^orphan_file "$dev" >/dev/null 2>&1 || true
fi
EOF
  chmod 0755 "${moddir}/strip-orphan.sh"
  printf 'add_dracutmodules+=" runs-on-strip-orphan "\n' > /etc/dracut.conf.d/99-runs-on-strip-orphan.conf
  update-initramfs -u -k all
  grub-editenv /boot/grub/grubenv set initrdfail=1
fi