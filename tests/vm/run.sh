#!/usr/bin/env bash
# VM-based end-to-end tests for st-zfs-send-recv.
#
# Topology (all QEMU/KVM, unprivileged, no root needed on the host):
#
#   server  10.99.0.10   runs st-zfs-send-recv, pool "backup" (zfs recv)
#   client1 10.99.0.11   pool "tank"  (zfs send, via ssh from the server)
#   client2 10.99.0.12   pool "tank"
#
# Each VM has two NICs: user-mode NIC (internet + host ssh port-forward on
# 127.0.0.1:2231x) and a NIC on a shared L2 segment (qemu socket mcast).
# Guests are Ubuntu 24.04 cloud images (ships a zfs kernel module) with
# zfsutils-linux preinstalled in a one-time base image; each VM is a qcow2
# overlay on it, so teardown is just deleting the overlays.
#
# Usage: tests/vm/run.sh [image|up|test|down|ssh <vm>|all]   (default: all)
# Env:   ST_VM_DIR (default ~/.cache/st-vm-tests), ST_VM_MEM (MB, default 1536),
#        ST_VM_BIN (binary to test; default: cargo build, target/debug)
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WORK=${ST_VM_DIR:-$HOME/.cache/st-vm-tests}
MEM=${ST_VM_MEM:-1536}
IMG_URL=${ST_VM_IMG_URL:-https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img}
KEY=$WORK/id_test
MCAST=230.0.0.1:41999
declare -A IP=([server]=10.99.0.10 [client1]=10.99.0.11 [client2]=10.99.0.12)
declare -A PORT=([server]=22310 [client1]=22311 [client2]=22312)
declare -A MAC=([server]=52:54:00:99:00:10 [client1]=52:54:00:99:00:11 [client2]=52:54:00:99:00:12)
VMS=(server client1 client2)

log() { printf '\033[1m== %s\033[0m\n' "$*" >&2; }
die() { echo "ERROR: $*" >&2; exit 1; }

SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes)
vm_ssh() { local vm=$1; shift; ssh "${SSH_OPTS[@]}" -p "${PORT[$vm]}" root@127.0.0.1 "$@"; }
vm_scp() { local vm=$1; shift; scp "${SSH_OPTS[@]}" -P "${PORT[$vm]}" "$@"; }

need() { for c in "$@"; do command -v "$c" >/dev/null || die "missing host tool: $c"; done; }

make_seed() { # make_seed <name> <user-data-extra-file|""> <network-config|"">  -> $WORK/<name>-seed.iso
  local name=$1 d; d=$(mktemp -d)
  printf 'instance-id: %s-%s\nlocal-hostname: %s\n' "$name" "$RANDOM" "$name" >"$d/meta-data"
  cat >"$d/user-data" <<UD
#cloud-config
disable_root: false
ssh_pwauth: false
users:
  - name: root
    ssh_authorized_keys:
      - $(cat "$KEY.pub")
$(cat "${2:-/dev/null}")
UD
  if [[ -n ${3:-} ]]; then cp "$3" "$d/network-config"; fi
  xorriso -as mkisofs -quiet -o "$WORK/$name-seed.iso" -V cidata -J -r "$d" >/dev/null 2>&1
  rm -rf "$d"
}

qemu_run() { # qemu_run <name> <disk> <seed> <netargs...>  (daemonized, pidfile in $WORK)
  local name=$1 disk=$2 seed=$3; shift 3
  qemu-system-x86_64 -name "$name" -machine q35,accel=kvm -cpu host -smp 2 -m "$MEM" \
    -drive "file=$disk,if=virtio,format=qcow2" \
    -drive "file=$seed,if=virtio,format=raw,media=cdrom,readonly=on" \
    -display none -serial "file:$WORK/$name.console" \
    -pidfile "$WORK/$name.pid" -daemonize "$@"
}

wait_ssh() { # wait_ssh <vm> [tries]
  local vm=$1 i
  for ((i = 0; i < ${2:-90}; i++)); do
    vm_ssh "$vm" true 2>/dev/null && return 0; sleep 2
  done
  die "$vm did not become reachable over ssh (see $WORK/$vm.console)"
}

cmd_image() {
  need qemu-system-x86_64 qemu-img xorriso ssh ssh-keygen curl
  [[ -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm not accessible"
  mkdir -p "$WORK"
  [[ -f $KEY ]] || ssh-keygen -q -t ed25519 -N '' -C st-vm-test -f "$KEY"
  [[ -f $WORK/base.qcow2 ]] && { log "base image exists: $WORK/base.qcow2"; return; }

  [[ -f $WORK/upstream.img ]] || { log "downloading $IMG_URL"; curl -fL -o "$WORK/upstream.img.part" "$IMG_URL"; mv "$WORK/upstream.img.part" "$WORK/upstream.img"; }
  log "building base image (installs zfsutils-linux; needs internet, a few minutes)"
  cp "$WORK/upstream.img" "$WORK/base.build.qcow2"
  qemu-img resize -q "$WORK/base.build.qcow2" 8G
  cat >"$WORK/base-ud.part" <<'UD'
package_update: true
packages: [zfsutils-linux, lz4, zstd]
runcmd:
  - [sh, -c, 'modprobe zfs && zfs version > /var/log/base-zfs-ok || echo FAIL > /var/log/base-zfs-ok']
  - [sh, -c, 'systemctl disable --now unattended-upgrades apt-daily.timer apt-daily-upgrade.timer || true']
power_state: {mode: poweroff, timeout: 30, condition: true}
UD
  make_seed base "$WORK/base-ud.part" ""
  qemu_run base "$WORK/base.build.qcow2" "$WORK/base-seed.iso" -netdev user,id=n0 -device virtio-net-pci,netdev=n0
  local pid i; pid=$(cat "$WORK/base.pid")
  for ((i = 0; i < 300; i++)); do [[ -d /proc/$pid ]] || break; sleep 2; done
  [[ -d /proc/$pid ]] && { kill "$pid"; die "base image build timed out (see $WORK/base.console)"; }
  # `up` fails loudly if zfs is unusable in the guest; base.console has the details.
  mv "$WORK/base.build.qcow2" "$WORK/base.qcow2"
  log "base image ready"
}

cmd_up() {
  cmd_image
  local vm
  for vm in "${VMS[@]}"; do
    [[ -f $WORK/$vm.pid && -d /proc/$(cat "$WORK/$vm.pid") ]] && { log "$vm already running"; continue; }
    log "starting $vm"
    qemu-img create -q -f qcow2 -b "$WORK/base.qcow2" -F qcow2 "$WORK/$vm.qcow2"
    cat >"$WORK/$vm-net.yaml" <<NC
version: 2
ethernets:
  wan:
    match: {macaddress: "52:54:00:12:34:${PORT[$vm]: -2}"}
    dhcp4: true
  lan:
    match: {macaddress: "${MAC[$vm]}"}
    addresses: ["${IP[$vm]}/24"]
NC
    make_seed "$vm" "" "$WORK/$vm-net.yaml"
    qemu_run "$vm" "$WORK/$vm.qcow2" "$WORK/$vm-seed.iso" \
      -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT[$vm]}-:22" \
      -device "virtio-net-pci,netdev=n0,mac=52:54:00:12:34:${PORT[$vm]: -2}" \
      -netdev "socket,id=n1,mcast=$MCAST" -device "virtio-net-pci,netdev=n1,mac=${MAC[$vm]}"
  done
  for vm in "${VMS[@]}"; do wait_ssh "$vm"; vm_ssh "$vm" 'cloud-init status --wait >/dev/null; modprobe zfs && zfs version >/dev/null' \
    || die "$vm: zfs not usable (does the guest kernel ship zfs.ko?)"; done
  log "all VMs up"
}

cmd_down() {
  local vm
  for vm in "${VMS[@]}"; do
    [[ -f $WORK/$vm.pid ]] && kill "$(cat "$WORK/$vm.pid")" 2>/dev/null || true
    rm -f "$WORK/$vm.pid" "$WORK/$vm.qcow2" "$WORK/$vm-seed.iso" "$WORK/$vm-net.yaml"
  done
  log "VMs stopped, overlays removed (base image kept in $WORK)"
}

build_bin() {
  if [[ -n ${ST_VM_BIN:-} ]]; then BIN=$ST_VM_BIN; return; fi
  log "building st-zfs-send-recv"
  (cd "$REPO" && cargo build -q)
  BIN=$REPO/target/debug/st-zfs-send-recv
  # guest is Ubuntu 24.04 (glibc 2.39): refuse a binary needing newer symbols
  local max; max=$(objdump -T "$BIN" | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -1)
  [[ $(printf '%s\nGLIBC_2.39\n' "$max" | sort -V | tail -1) == GLIBC_2.39 ]] \
    || die "binary needs $max but guests have glibc 2.39; build against an older libc or musl and set ST_VM_BIN"
}

cmd_test() {
  build_bin
  local c
  log "provisioning"
  vm_scp server "$BIN" root@127.0.0.1:/usr/local/bin/st-zfs-send-recv
  vm_scp server "$KEY" root@127.0.0.1:/root/.ssh/id_ed25519
  for c in client1 client2; do
    vm_scp "$c" "$HERE/guest-client-setup.sh" root@127.0.0.1:/root/
    vm_ssh "$c" bash /root/guest-client-setup.sh
  done
  # scripts are copied, not piped through `ssh bash -s`: inner ssh calls would eat the script from stdin
  vm_scp server "$HERE"/guest-server-setup.sh "$HERE"/guest-scenario.sh root@127.0.0.1:/root/
  vm_ssh server bash /root/guest-server-setup.sh
  log "running scenario on server"
  vm_ssh server "CLIENTS='${IP[client1]} ${IP[client2]}' bash /root/guest-scenario.sh" \
    && log "PASS" || { log "FAIL"; return 1; }
}

case ${1:-all} in
  image) cmd_image ;;
  up)    cmd_up ;;
  test)  cmd_test ;;
  down)  cmd_down ;;
  ssh)   shift; vm=${1:?vm name}; shift; vm_ssh "$vm" "$@" ;;
  all)   trap cmd_down EXIT; cmd_up; cmd_test ;;
  *) die "usage: $0 [image|up|test|down|ssh <vm>|all]" ;;
esac
