#!/bin/bash

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

TARGET_VOLUME_SIZE_GB="${TARGET_VOLUME_SIZE_GB:-2}"
TARGET_ARCH="${TARGET_ARCH:-amd64}"
UBUNTU_RELEASE="${UBUNTU_RELEASE:-noble}"
MINIMAL_HOSTNAME="${IMAGE_OS:-ubuntu24}-minimal"
UBUNTU_MIRROR="${UBUNTU_MIRROR:-http://archive.ubuntu.com/ubuntu}"
UBUNTU_SECURITY_MIRROR="${UBUNTU_SECURITY_MIRROR:-http://security.ubuntu.com/ubuntu}"
BOOTSTRAP_APT_TIMEOUT_SECONDS="${BOOTSTRAP_APT_TIMEOUT_SECONDS:-900}"
DEBOOTSTRAP_TIMEOUT_SECONDS="${DEBOOTSTRAP_TIMEOUT_SECONDS:-1200}"
CHROOT_APT_TIMEOUT_SECONDS="${CHROOT_APT_TIMEOUT_SECONDS:-900}"
TARGET_ROOT_MOUNT="${TARGET_ROOT_MOUNT:-/mnt/minimal-root}"
SPARSE_IMAGE="${SPARSE_IMAGE:-/var/tmp/${MINIMAL_HOSTNAME}-root.img}"
MINIMAL_TARGET_STATE_FILE="${MINIMAL_TARGET_STATE_FILE:-/var/lib/runs-on/minimal-target/state.env}"
ROLAUNCH_SOURCE="${ROLAUNCH_SOURCE:-}"
LOOP_DISK=""

step() {
  echo "[minimal-base] $*"
}

run_logged() {
  local description="$1"
  shift

  step "$description"
  "$@"
}

run_logged_timeout() {
  local description="$1"
  local timeout_seconds="$2"
  shift 2

  step "$description (timeout=${timeout_seconds}s)"
  timeout --foreground --signal=TERM --kill-after=30s "${timeout_seconds}" "$@"
}

cleanup_root() {
  local root="$1"

  set +e
  for mountpoint in \
    "$root/boot/efi" \
    "$root/dev/pts" \
    "$root/dev" \
    "$root/proc" \
    "$root/sys" \
    "$root/run" \
    "$root"
  do
    mountpoint -q "$mountpoint" && umount "$mountpoint"
  done
  set -e
}

cleanup_on_error() {
  local exit_code=$?

  echo "[minimal-base] base bootstrap failed" >&2
  cleanup_root "$TARGET_ROOT_MOUNT"
  if [[ -n "$LOOP_DISK" ]]; then
    losetup -d "$LOOP_DISK" || true
  fi
  rm -f "$SPARSE_IMAGE"
  exit "$exit_code"
}

trap cleanup_on_error ERR

root_source="$(findmnt -n -o SOURCE /)"
root_parent_disk="/dev/$(lsblk -nro PKNAME "$root_source" | head -n1)"
target_bytes=$((TARGET_VOLUME_SIZE_GB * 1024 * 1024 * 1024))

if [[ "${TARGET_ARCH}" != "amd64" && "${TARGET_ARCH}" != "arm64" ]]; then
  echo "Unsupported TARGET_ARCH=${TARGET_ARCH}; expected amd64 or arm64" >&2
  exit 1
fi

find_target_disk() {
  while read -r name type size; do
    local disk="/dev/$name"
    if [[ "$type" == "disk" && "$size" == "$target_bytes" && "$disk" != "$root_parent_disk" ]]; then
      echo "$disk"
      return 0
    fi
  done < <(lsblk -b -dn -o NAME,TYPE,SIZE)

  return 1
}

partition_path() {
  local disk="$1"

  if [[ "$disk" =~ [0-9]$ ]]; then
    echo "${disk}p1"
  else
    echo "${disk}1"
  fi
}

mount_chroot_root() {
  local root="$1"

  mkdir -p \
    "$root/dev" \
    "$root/dev/pts" \
    "$root/proc" \
    "$root/sys" \
    "$root/run"

  mount --bind /dev "$root/dev"
  mount --bind /dev/pts "$root/dev/pts"
  mount -t proc proc "$root/proc"
  mount -t sysfs sysfs "$root/sys"
  mount --bind /run "$root/run"
  cp /etc/resolv.conf "$root/etc/resolv.conf"
}

chroot_exec() {
  local root="$1"
  shift

  chroot "$root" /usr/bin/env DEBIAN_FRONTEND=noninteractive "$@"
}

write_target_state() {
  local target_disk="$1"
  local loop_disk="$2"
  local root_partuuid="$3"

  install -d -m 0755 "$(dirname "$MINIMAL_TARGET_STATE_FILE")"
  {
    printf 'TARGET_ROOT_MOUNT=%q\n' "$TARGET_ROOT_MOUNT"
    printf 'SPARSE_IMAGE=%q\n' "$SPARSE_IMAGE"
    printf 'TARGET_DISK=%q\n' "$target_disk"
    printf 'LOOP_DISK=%q\n' "$loop_disk"
    printf 'ROOT_PARTUUID=%q\n' "$root_partuuid"
    printf 'MINIMAL_TARGET_STATE_FILE=%q\n' "$MINIMAL_TARGET_STATE_FILE"
  } > "$MINIMAL_TARGET_STATE_FILE"
}

install_target_helpers() {
  install -d -m 0755 /usr/local/bin

  cat > /usr/local/bin/ro-run-in-target <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

STATE_FILE="${MINIMAL_TARGET_STATE_FILE:-/var/lib/runs-on/minimal-target/state.env}"
if [[ -f "$STATE_FILE" ]]; then
  source "$STATE_FILE"
fi

TARGET_ROOT_MOUNT="${TARGET_ROOT_MOUNT:-/mnt/minimal-root}"
DEBIAN_FRONTEND="${DEBIAN_FRONTEND:-noninteractive}"
IMAGE_FOLDER="${IMAGE_FOLDER:-/imagegeneration}"
HELPER_SCRIPTS="${HELPER_SCRIPTS:-${IMAGE_FOLDER}/helpers}"
HELPER_SCRIPT_FOLDER="${HELPER_SCRIPT_FOLDER:-${HELPER_SCRIPTS}}"
INSTALLER_SCRIPT_FOLDER="${INSTALLER_SCRIPT_FOLDER:-${IMAGE_FOLDER}/installers}"
IMAGEDATA_FILE="${IMAGEDATA_FILE:-${IMAGE_FOLDER}/imagedata.json}"

if [[ $# -eq 0 ]]; then
  echo "usage: ro-run-in-target <command>" >&2
  exit 64
fi

command="$*"
chroot "$TARGET_ROOT_MOUNT" /usr/bin/env \
  "IMAGE_VERSION=${IMAGE_VERSION-}" \
  "IMAGE_OS=${IMAGE_OS-}" \
  "IMAGE_FOLDER=${IMAGE_FOLDER}" \
  "HELPER_SCRIPTS=${HELPER_SCRIPTS}" \
  "HELPER_SCRIPT_FOLDER=${HELPER_SCRIPT_FOLDER}" \
  "INSTALLER_SCRIPT_FOLDER=${INSTALLER_SCRIPT_FOLDER}" \
  "IMAGEDATA_FILE=${IMAGEDATA_FILE}" \
  "TARGET_UBUNTU_MIRROR=${TARGET_UBUNTU_MIRROR-}" \
  "TARGET_UBUNTU_SECURITY_MIRROR=${TARGET_UBUNTU_SECURITY_MIRROR-}" \
  "MINIMAL_INCLUDE_FULL_INSTALLERS=${MINIMAL_INCLUDE_FULL_INSTALLERS-false}" \
  "DEBIAN_FRONTEND=${DEBIAN_FRONTEND}" \
  "SUDO_USER=${SUDO_USER:-runner}" \
  /bin/bash -lc "$command"
EOF

  cat > /usr/local/bin/ro-run-script-in-target <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

STATE_FILE="${MINIMAL_TARGET_STATE_FILE:-/var/lib/runs-on/minimal-target/state.env}"
if [[ -f "$STATE_FILE" ]]; then
  source "$STATE_FILE"
fi

TARGET_ROOT_MOUNT="${TARGET_ROOT_MOUNT:-/mnt/minimal-root}"
DEBIAN_FRONTEND="${DEBIAN_FRONTEND:-noninteractive}"
IMAGE_FOLDER="${IMAGE_FOLDER:-/imagegeneration}"
HELPER_SCRIPTS="${HELPER_SCRIPTS:-${IMAGE_FOLDER}/helpers}"
HELPER_SCRIPT_FOLDER="${HELPER_SCRIPT_FOLDER:-${HELPER_SCRIPTS}}"
INSTALLER_SCRIPT_FOLDER="${INSTALLER_SCRIPT_FOLDER:-${IMAGE_FOLDER}/installers}"
IMAGEDATA_FILE="${IMAGEDATA_FILE:-${IMAGE_FOLDER}/imagedata.json}"

if [[ $# -lt 1 ]]; then
  echo "usage: ro-run-script-in-target <script> [args...]" >&2
  exit 64
fi

script_path="$1"
shift

chroot "$TARGET_ROOT_MOUNT" /usr/bin/env \
  "IMAGE_VERSION=${IMAGE_VERSION-}" \
  "IMAGE_OS=${IMAGE_OS-}" \
  "IMAGE_FOLDER=${IMAGE_FOLDER}" \
  "HELPER_SCRIPTS=${HELPER_SCRIPTS}" \
  "HELPER_SCRIPT_FOLDER=${HELPER_SCRIPT_FOLDER}" \
  "INSTALLER_SCRIPT_FOLDER=${INSTALLER_SCRIPT_FOLDER}" \
  "IMAGEDATA_FILE=${IMAGEDATA_FILE}" \
  "TARGET_UBUNTU_MIRROR=${TARGET_UBUNTU_MIRROR-}" \
  "TARGET_UBUNTU_SECURITY_MIRROR=${TARGET_UBUNTU_SECURITY_MIRROR-}" \
  "MINIMAL_INCLUDE_FULL_INSTALLERS=${MINIMAL_INCLUDE_FULL_INSTALLERS-false}" \
  "DEBIAN_FRONTEND=${DEBIAN_FRONTEND}" \
  "SUDO_USER=${SUDO_USER:-runner}" \
  /bin/bash "$script_path" "$@"
EOF

  cat > /usr/local/bin/ro-bash-in-target <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

STATE_FILE="${MINIMAL_TARGET_STATE_FILE:-/var/lib/runs-on/minimal-target/state.env}"
if [[ -f "$STATE_FILE" ]]; then
  source "$STATE_FILE"
fi

TARGET_ROOT_MOUNT="${TARGET_ROOT_MOUNT:-/mnt/minimal-root}"
DEBIAN_FRONTEND="${DEBIAN_FRONTEND:-noninteractive}"
IMAGE_FOLDER="${IMAGE_FOLDER:-/imagegeneration}"
HELPER_SCRIPTS="${HELPER_SCRIPTS:-${IMAGE_FOLDER}/helpers}"
HELPER_SCRIPT_FOLDER="${HELPER_SCRIPT_FOLDER:-${HELPER_SCRIPTS}}"
INSTALLER_SCRIPT_FOLDER="${INSTALLER_SCRIPT_FOLDER:-${IMAGE_FOLDER}/installers}"
IMAGEDATA_FILE="${IMAGEDATA_FILE:-${IMAGE_FOLDER}/imagedata.json}"

chroot "$TARGET_ROOT_MOUNT" /usr/bin/env \
  "IMAGE_VERSION=${IMAGE_VERSION-}" \
  "IMAGE_OS=${IMAGE_OS-}" \
  "IMAGE_FOLDER=${IMAGE_FOLDER}" \
  "HELPER_SCRIPTS=${HELPER_SCRIPTS}" \
  "HELPER_SCRIPT_FOLDER=${HELPER_SCRIPT_FOLDER}" \
  "INSTALLER_SCRIPT_FOLDER=${INSTALLER_SCRIPT_FOLDER}" \
  "IMAGEDATA_FILE=${IMAGEDATA_FILE}" \
  "TARGET_UBUNTU_MIRROR=${TARGET_UBUNTU_MIRROR-}" \
  "TARGET_UBUNTU_SECURITY_MIRROR=${TARGET_UBUNTU_SECURITY_MIRROR-}" \
  "MINIMAL_INCLUDE_FULL_INSTALLERS=${MINIMAL_INCLUDE_FULL_INSTALLERS-false}" \
  "DEBIAN_FRONTEND=${DEBIAN_FRONTEND}" \
  "SUDO_USER=${SUDO_USER:-runner}" \
  /bin/bash -s "$@"
EOF

  chmod 0755 \
    /usr/local/bin/ro-run-in-target \
    /usr/local/bin/ro-run-script-in-target \
    /usr/local/bin/ro-bash-in-target
}

target_disk="$(find_target_disk)"
if [[ -z "$target_disk" ]]; then
  echo "Failed to find target disk of size ${TARGET_VOLUME_SIZE_GB} GiB" >&2
  lsblk >&2
  exit 1
fi

step "target disk: $target_disk (${TARGET_VOLUME_SIZE_GB} GiB)"

run_logged_timeout "installing bootstrap dependencies" "$BOOTSTRAP_APT_TIMEOUT_SECONDS" apt-get update
run_logged_timeout "installing bootstrap packages" "$BOOTSTRAP_APT_TIMEOUT_SECONDS" apt-get install -y debootstrap parted rsync dosfstools
if ! command -v ddpt >/dev/null 2>&1; then
  run_logged_timeout "installing ddpt" "$BOOTSTRAP_APT_TIMEOUT_SECONDS" apt-get install -y ddpt || \
    run_logged_timeout "installing sg3-utils fallback" "$BOOTSTRAP_APT_TIMEOUT_SECONDS" apt-get install -y sg3-utils
fi

if ! command -v ddpt >/dev/null 2>&1; then
  echo "ddpt is required for sparse image materialization" >&2
  exit 1
fi

rm -f "$SPARSE_IMAGE"
truncate -s "${TARGET_VOLUME_SIZE_GB}G" "$SPARSE_IMAGE"

LOOP_DISK="$(losetup --find --show -P "$SPARSE_IMAGE")"
loop_partition="$(partition_path "$LOOP_DISK")"
efi_partition=""
root_partition="$loop_partition"

run_logged "partitioning sparse loop disk $LOOP_DISK" wipefs -af "$LOOP_DISK"
if [[ "${TARGET_ARCH}" == "arm64" ]]; then
  efi_partition="$loop_partition"
  root_partition="${LOOP_DISK}p2"
  run_logged "creating GPT partition table on $LOOP_DISK" parted -s "$LOOP_DISK" mklabel gpt
  run_logged "creating EFI partition on $LOOP_DISK" parted -s -a optimal "$LOOP_DISK" mkpart ESP fat32 1MiB 261MiB
  run_logged "marking EFI partition on $LOOP_DISK" parted -s "$LOOP_DISK" set 1 esp on
  run_logged "creating root partition on $LOOP_DISK" parted -s -a optimal "$LOOP_DISK" mkpart primary ext4 261MiB 100%
else
  # UEFI boots the UKI from the EFI partition; the BIOS boot partition keeps
  # GRUB for instance types that only boot legacy BIOS.
  efi_partition="${LOOP_DISK}p2"
  root_partition="${LOOP_DISK}p3"
  run_logged "creating GPT partition table on $LOOP_DISK" parted -s "$LOOP_DISK" mklabel gpt
  run_logged "creating BIOS boot partition on $LOOP_DISK" parted -s -a optimal "$LOOP_DISK" mkpart bios 1MiB 2MiB
  run_logged "marking BIOS boot partition on $LOOP_DISK" parted -s "$LOOP_DISK" set 1 bios_grub on
  run_logged "creating EFI partition on $LOOP_DISK" parted -s -a optimal "$LOOP_DISK" mkpart ESP fat32 2MiB 66MiB
  run_logged "marking EFI partition on $LOOP_DISK" parted -s "$LOOP_DISK" set 2 esp on
  run_logged "creating root partition on $LOOP_DISK" parted -s -a optimal "$LOOP_DISK" mkpart primary ext4 66MiB 100%
fi
partprobe "$LOOP_DISK" || true
udevadm settle
if [[ ! -b "${root_partition}" ]]; then
  echo "Failed to find root partition ${root_partition}" >&2
  lsblk "$LOOP_DISK" >&2
  exit 1
fi

ROOT_PARTUUID="$(blkid -s PARTUUID -o value "$root_partition")"
if [[ -z "$ROOT_PARTUUID" ]]; then
  echo "Failed to determine PARTUUID for $root_partition" >&2
  exit 1
fi

# The kernel reads the orphan file block by block at every mount of the root:
# mke2fs gives a 4 GB filesystem about 250 blocks (0.16-0.18 s of each boot).
# 32 blocks read in 0.02 s and hold 32,000 orphans; past that, ext4 falls back
# to its orphan list.
run_logged "formatting $root_partition as ext4" mkfs.ext4 -F -i 65536 -m 0 -E lazy_itable_init=0,lazy_journal_init=0,orphan_file_size=128k -L cloudimg-rootfs "$root_partition"
if [[ -n "$efi_partition" ]]; then
  run_logged "formatting $efi_partition as EFI system partition" mkfs.vfat -F 32 "$efi_partition"
fi
mkdir -p "$TARGET_ROOT_MOUNT"
run_logged "mounting sparse root filesystem" mount -o discard "$root_partition" "$TARGET_ROOT_MOUNT"
if [[ -n "$efi_partition" ]]; then
  mkdir -p "$TARGET_ROOT_MOUNT/boot/efi"
  run_logged "mounting EFI system partition" mount "$efi_partition" "$TARGET_ROOT_MOUNT/boot/efi"
fi

run_logged_timeout "debootstrap $UBUNTU_RELEASE rootfs" "$DEBOOTSTRAP_TIMEOUT_SECONDS" \
  debootstrap --arch="$TARGET_ARCH" --variant=minbase "$UBUNTU_RELEASE" "$TARGET_ROOT_MOUNT" "$UBUNTU_MIRROR"

cat > "$TARGET_ROOT_MOUNT/etc/apt/sources.list" <<EOF
deb $UBUNTU_MIRROR $UBUNTU_RELEASE main restricted universe multiverse
deb $UBUNTU_MIRROR ${UBUNTU_RELEASE}-updates main restricted universe multiverse
deb $UBUNTU_SECURITY_MIRROR ${UBUNTU_RELEASE}-security main restricted universe multiverse
EOF

mkdir -p \
  "$TARGET_ROOT_MOUNT/etc/dpkg/dpkg.cfg.d" \
  "$TARGET_ROOT_MOUNT/etc/systemd/system/systemd-networkd-wait-online.service.d" \
  "$TARGET_ROOT_MOUNT/etc/modprobe.d" \
  "$TARGET_ROOT_MOUNT/etc/ssh/sshd_config.d"

cat > "$TARGET_ROOT_MOUNT/etc/dpkg/dpkg.cfg.d/01lean" <<'EOF'
path-exclude=/usr/share/doc/*
path-include=/usr/share/doc/*/copyright
path-exclude=/usr/share/man/*
path-exclude=/usr/share/groff/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/lintian/*
path-exclude=/usr/share/linda/*
path-exclude=/usr/share/locale/*
path-include=/usr/share/locale/en*
EOF

step "mounting chroot bind mounts"
mount_chroot_root "$TARGET_ROOT_MOUNT"

run_logged_timeout "updating apt inside target rootfs" "$CHROOT_APT_TIMEOUT_SECONDS" \
  chroot "$TARGET_ROOT_MOUNT" /usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get update
boot_packages=(
  grub-pc-bin
  grub2-common
)
if [[ "${TARGET_ARCH}" == "arm64" ]]; then
  boot_packages=(
    grub-efi-arm64
    grub-efi-arm64-bin
    grub2-common
  )
fi
# systemd-stub, for the UKI finalize-minimal-rootfs.sh builds.
boot_packages+=(systemd-boot-efi)

run_logged_timeout "installing minimal runtime packages" "$CHROOT_APT_TIMEOUT_SECONDS" \
  chroot "$TARGET_ROOT_MOUNT" /usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    linux-image-aws \
    "${boot_packages[@]}" \
    cloud-guest-utils \
    openssh-server \
    ca-certificates \
    iproute2 \
    mdadm \
    ncdu \
    sudo \
    systemd-sysv \
    udev

run_logged "installing RunsOn bootstrap binaries into target rootfs" \
  bash /tmp/install-runs-on-bootstrap.sh "$TARGET_ROOT_MOUNT"

run_logged "creating ubuntu user" chroot_exec "$TARGET_ROOT_MOUNT" /bin/bash -lc '
  set -euo pipefail
  if ! id -u ubuntu >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash --groups sudo ubuntu
  fi
  passwd -l ubuntu >/dev/null 2>&1 || true
  install -d -m 0755 /etc/sudoers.d
  printf "%s\n" \
    "ubuntu ALL=(ALL:ALL) NOPASSWD:ALL" \
    "Defaults:ubuntu env_keep += \"DEBIAN_FRONTEND\"" \
    > /etc/sudoers.d/90-ubuntu-nopasswd
  chmod 0440 /etc/sudoers.d/90-ubuntu-nopasswd
'

if [[ -z "$ROLAUNCH_SOURCE" || ! -f "$ROLAUNCH_SOURCE" ]]; then
  echo "Missing rolaunch binary at $ROLAUNCH_SOURCE" >&2
  exit 1
fi

install -D -m 0755 "$ROLAUNCH_SOURCE" "$TARGET_ROOT_MOUNT/usr/bin/rolaunch"

cat > "$TARGET_ROOT_MOUNT/etc/fstab" <<EOF
PARTUUID=$ROOT_PARTUUID / ext4 defaults 0 0
EOF

cat > "$TARGET_ROOT_MOUNT/etc/hostname" <<EOF
$MINIMAL_HOSTNAME
EOF

cat > "$TARGET_ROOT_MOUNT/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 $MINIMAL_HOSTNAME

::1 localhost ip6-localhost ip6-loopback
ff02::1 ip6-allnodes
ff02::2 ip6-allrouters
EOF

# networkd takes the primary NIC's IPv4 address over DHCP. Netplan would
# only render this file, and on 26.04 it needs netplan-configure.service at
# boot to do so.
install -d -m 0755 "$TARGET_ROOT_MOUNT/etc/systemd/network"
cat > "$TARGET_ROOT_MOUNT/etc/systemd/network/10-ec2.network" <<'EOF'
[Match]
Name=en* eth*

[Network]
DHCP=ipv4

[DHCPv4]
RouteMetric=100
UseMTU=yes
EOF

cat > "$TARGET_ROOT_MOUNT/etc/ssh/sshd_config.d/10-hostkeys.conf" <<'EOF'
HostKey /etc/ssh/ssh_host_ed25519_key
PermitRootLogin yes
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF

cat > "$TARGET_ROOT_MOUNT/etc/systemd/system/rolaunch.service" <<'EOF'
[Unit]
Description=ROLaunch

[Service]
Type=oneshot
ExecStart=/usr/bin/rolaunch
RemainAfterExit=yes
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=multi-user.target
EOF

# Start networkd as soon as udev runs and rolaunch as soon as the network is
# up, instead of waiting for sysinit.target and basic.target. With the ENA
# driver loaded by systemd-modules-load below, DHCP completes a few
# milliseconds after networkd starts and rolaunch no longer waits for IMDS.
install -d "$TARGET_ROOT_MOUNT/etc/systemd/system/systemd-networkd.service.d" "$TARGET_ROOT_MOUNT/etc/systemd/system/rolaunch.service.d"
cat > "$TARGET_ROOT_MOUNT/etc/systemd/system/systemd-networkd.service.d/10-early.conf" <<'EOF'
[Unit]
DefaultDependencies=no
After=systemd-udevd.service systemd-modules-load.service systemd-sysusers.service systemd-sysctl.service systemd-tmpfiles-setup-dev.service systemd-tmpfiles-setup.service network-pre.target
Conflicts=shutdown.target
Before=shutdown.target
EOF
cat > "$TARGET_ROOT_MOUNT/etc/systemd/system/rolaunch.service.d/10-early.conf" <<'EOF'
[Unit]
DefaultDependencies=no
After=systemd-networkd.service systemd-remount-fs.service systemd-tmpfiles-setup.service systemd-journald.socket local-fs.target runs-on-syn-reroll.service
Conflicts=shutdown.target
Before=shutdown.target multi-user.target
EOF

rm -f "$TARGET_ROOT_MOUNT/etc/systemd/system/ldconfig-after-rolaunch.service"

cat > "$TARGET_ROOT_MOUNT/etc/default/grub" <<'EOF'
GRUB_DEFAULT=0
GRUB_TIMEOUT=0
# Every boot sets recordfail, and grub-common.service, which clears it after
# a good boot, is disabled on minimal images: without this, every reboot or
# restart from stopped waits 30 s at the menu.
GRUB_RECORDFAIL_TIMEOUT=0
GRUB_DISTRIBUTOR=`( . /etc/os-release; echo ${NAME:-Ubuntu} ) 2>/dev/null || echo Ubuntu`
# quiet: the serial console is emulated and every kernel line costs a VM exit.
# net.ifnames=0: networkd configures eth0 at once instead of after the rename.
# systemd.tty.*: systemd 259 otherwise queries the serial console for its
# terminfo, size and background colour and waits 333 ms for each reply that
# never comes (0.7-1 s per boot in PID 1, before the first unit starts).
GRUB_CMDLINE_LINUX_DEFAULT="console=ttyS0 nvme_core.io_timeout=4294967295 panic=-1 raid=noautodetect i8042.nokbd i8042.noaux i8042.nomux i8042.nopnp quiet net.ifnames=0 systemd.tty.term.console=linux systemd.tty.rows.console=24 systemd.tty.columns.console=80"
GRUB_CMDLINE_LINUX=""
GRUB_TERMINAL="console serial"
GRUB_SERIAL_COMMAND="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1"
EOF

cat > "$TARGET_ROOT_MOUNT/etc/systemd/system/systemd-networkd-wait-online.service.d/override.conf" <<'EOF'
[Service]
ExecStart=
ExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any --ipv4 --timeout=5
EOF

cat > "$TARGET_ROOT_MOUNT/etc/default/locale" <<'EOF'
LANG=C.UTF-8
LC_ALL=C.UTF-8
EOF

cat > "$TARGET_ROOT_MOUNT/etc/apt/apt.conf.d/80-retries" <<'EOF'
Acquire::Retries "5";
Acquire::http::Timeout "20";
Acquire::https::Timeout "20";
EOF

cat > "$TARGET_ROOT_MOUNT/etc/apt/apt.conf.d/90assumeyes" <<'EOF'
APT::Get::Assume-Yes "true";
EOF

cat > "$TARGET_ROOT_MOUNT/etc/apt/apt.conf.d/99-phased-updates" <<'EOF'
APT::Get::Always-Include-Phased-Updates "true";
EOF

install -d -m 0755 "$TARGET_ROOT_MOUNT/etc/modules-load.d"
# Load the NIC driver with systemd-modules-load; udev coldplug only probed it
# about 1.5 s into userspace.
printf 'ena\n' > "$TARGET_ROOT_MOUNT/etc/modules-load.d/ena.conf"

cat > "$TARGET_ROOT_MOUNT/etc/modprobe.d/runs-on-minimal-blacklist.conf" <<'EOF'
# Legacy parallel-port stack is not useful on EC2 runner images.
blacklist ppdev
blacklist parport_pc
blacklist parport
EOF

if [[ "${TARGET_ARCH}" == "arm64" ]]; then
  run_logged "installing arm64 EFI grub to $LOOP_DISK" \
    chroot_exec "$TARGET_ROOT_MOUNT" grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=ubuntu --removable --no-nvram
else
  run_logged "installing grub to $LOOP_DISK" chroot_exec "$TARGET_ROOT_MOUNT" grub-install --target=i386-pc "$LOOP_DISK"
fi
run_logged "generating grub config" chroot_exec "$TARGET_ROOT_MOUNT" update-grub

write_target_state "$target_disk" "$LOOP_DISK" "$ROOT_PARTUUID"
install_target_helpers

step "base bootstrap completed; target root mounted at $TARGET_ROOT_MOUNT"
step "state recorded in $MINIMAL_TARGET_STATE_FILE"
