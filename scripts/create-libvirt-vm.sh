#!/usr/bin/env bash
# Optional workstation setup: creates an isolated Ubuntu 24.04 KVM/libvirt VM
# for self-hosted GitHub Actions runners with nftables rules blocking home LAN,
# host, and Tailscale egress from the VM.
#
# Usage:
#   sudo ./scripts/create-libvirt-vm.sh --ssh-key ~/.ssh/id_ed25519.pub \
#     [--name github-runner] [--vcpus 8] [--memory 32768] [--disk 100] [--dry-run]
set -euo pipefail

VM_NAME="github-runner"
VCPUS="8"
MEMORY_MB="32768"
DISK_GB="100"
SSH_KEY_FILE=""
DRY_RUN=false
NET_NAME="ci-runners"
BRIDGE_NAME="virbr-ci"
SUBNET_PREFIX="192.168.124"
IMAGE_DIR="${IMAGE_DIR:-/var/lib/libvirt/images}"
BASE_IMAGE_URL="${BASE_IMAGE_URL:-https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img}"
PROVISION_URL="${PROVISION_URL:-https://raw.githubusercontent.com/mikelward/runners/main/scripts/provision.sh}"
NFT_CONF="${NFT_CONF:-/etc/nftables/ci-runners.nft}"

usage() {
  cat >&2 <<EOF
Usage: $0 --ssh-key <path-to-pubkey> [options]

Options:
  --name <name>       VM name (default: ${VM_NAME})
  --vcpus <count>     vCPU count (default: ${VCPUS})
  --memory <MB>       RAM in MiB (default: ${MEMORY_MB})
  --disk <GB>         Disk size in GiB (default: ${DISK_GB})
  --ssh-key <file>    SSH public key file for the ubuntu admin user (required)
  --dry-run           Generate configs and print commands without modifying the host
EOF
  exit 2
}

log() {
  printf '%s create-libvirt-vm: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --name) [ $# -ge 2 ] || usage; VM_NAME="$2"; shift 2 ;;
    --vcpus) [ $# -ge 2 ] || usage; VCPUS="$2"; shift 2 ;;
    --memory) [ $# -ge 2 ] || usage; MEMORY_MB="$2"; shift 2 ;;
    --disk) [ $# -ge 2 ] || usage; DISK_GB="$2"; shift 2 ;;
    --ssh-key) [ $# -ge 2 ] || usage; SSH_KEY_FILE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage ;;
    *) log "error: unknown argument: $1"; usage ;;
  esac
done

if [ -z "$SSH_KEY_FILE" ] || [ ! -r "$SSH_KEY_FILE" ]; then
  log "error: --ssh-key must point to a readable SSH public key file"
  exit 2
fi

if ! printf '%s' "$VM_NAME" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]*$'; then
  log "error: invalid --name '$VM_NAME'"
  exit 2
fi

for pair in "vcpus:$VCPUS" "memory:$MEMORY_MB" "disk:$DISK_GB"; do
  key="${pair%%:*}"
  val="${pair#*:}"
  if ! printf '%s' "$val" | grep -Eq '^[1-9][0-9]*$'; then
    log "error: invalid --${key} '$val' (expected positive integer)"
    exit 2
  fi
done

if [ "$DRY_RUN" = false ] && [ "$(id -u)" -ne 0 ]; then
  log "error: must run as root (or pass --dry-run)"
  exit 1
fi

SSH_PUBKEY="$(tr -d '\r\n' < "$SSH_KEY_FILE")"
if ! printf '%s' "$SSH_PUBKEY" | grep -Eq '^ssh-(ed25519|rsa)|^ecdsa-sha2-|^sk-'; then
  log "error: '$SSH_KEY_FILE' does not look like an SSH public key"
  exit 2
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
  local status=$?
  rm -rf "$TMP_DIR"
  if [ "$status" -eq 0 ]; then
    log "ended: success"
  else
    log "ended: failed with status $status"
  fi
}
trap cleanup EXIT

log "started (name=${VM_NAME}, vcpus=${VCPUS}, memory=${MEMORY_MB}MiB, disk=${DISK_GB}GiB, dry_run=${DRY_RUN})"

# 1. Libvirt isolated NAT network XML.
NET_XML="$TMP_DIR/${NET_NAME}.xml"
cat > "$NET_XML" <<EOF
<network>
  <name>${NET_NAME}</name>
  <forward mode='nat'/>
  <bridge name='${BRIDGE_NAME}' stp='on' delay='0'/>
  <ip address='${SUBNET_PREFIX}.1' netmask='255.255.255.0'>
    <dhcp>
      <range start='${SUBNET_PREFIX}.10' end='${SUBNET_PREFIX}.250'/>
    </dhcp>
  </ip>
</network>
EOF

# 2. nftables egress isolation: allow DNS/DHCP + outbound internet only;
#    block the VM from reaching the host, home LAN (RFC1918), link-local, and Tailscale.
NFT_RULES="$TMP_DIR/ci-runners.nft"
cat > "$NFT_RULES" <<EOF
table inet ci_runners
delete table inet ci_runners

table inet ci_runners {
  chain input {
    type filter hook input priority -10; policy accept;
    iifname "${BRIDGE_NAME}" ct state established,related accept
    iifname "${BRIDGE_NAME}" udp dport { 53, 67 } accept
    iifname "${BRIDGE_NAME}" tcp dport 53 accept
    iifname "${BRIDGE_NAME}" drop
  }

  chain forward {
    type filter hook forward priority -10; policy accept;
    iifname "${BRIDGE_NAME}" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10 } drop
    iifname "${BRIDGE_NAME}" ip6 daddr { fc00::/7, fe80::/10 } drop
  }
}
EOF

# 3. Cloud-init user-data: key-only SSH for ubuntu + provision.sh on first boot.
USER_DATA="$TMP_DIR/user-data.yaml"
cat > "$USER_DATA" <<EOF
#cloud-config
hostname: ${VM_NAME}
package_update: true
users:
  - name: ubuntu
    groups: [sudo]
    shell: /bin/bash
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    lock_passwd: true
    ssh_authorized_keys:
      - ${SSH_PUBKEY}
write_files:
  - path: /etc/ssh/sshd_config.d/99-key-only.conf
    permissions: "0644"
    content: |
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      PermitRootLogin no
runcmd:
  - [systemctl, reload, ssh]
  - [bash, -lc, "curl -fsSL ${PROVISION_URL} | bash"]
EOF

if [ "$DRY_RUN" = true ]; then
  log "dry-run: generated network XML, nftables rules, and cloud-init user-data"
  echo "--- ${NET_NAME}.xml ---"
  cat "$NET_XML"
  echo "--- ci-runners.nft ---"
  cat "$NFT_RULES"
  echo "--- user-data.yaml ---"
  cat "$USER_DATA"
  exit 0
fi

for bin in virsh virt-install qemu-img nft curl; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    log "error: required command '$bin' not found (install libvirt, virt-install, qemu-img, nftables)"
    exit 1
  fi
done

if virsh dominfo "$VM_NAME" >/dev/null 2>&1; then
  log "error: VM '$VM_NAME' already exists; remove it first or pick another --name"
  exit 1
fi

# Define and start the isolated libvirt network if missing.
if ! virsh net-info "$NET_NAME" >/dev/null 2>&1; then
  log "defining libvirt network ${NET_NAME} (${BRIDGE_NAME})"
  virsh net-define "$NET_XML"
fi
virsh net-autostart "$NET_NAME" >/dev/null
if [ "$(virsh net-info "$NET_NAME" | awk '/^Active:/ {print $2}')" != "yes" ]; then
  virsh net-start "$NET_NAME"
fi

# Install persistent nftables rules blocking host/LAN/Tailscale access from virbr-ci.
log "installing nftables isolation rules at ${NFT_CONF}"
install -d -m 0755 "$(dirname "$NFT_CONF")"
install -m 0644 "$NFT_RULES" "$NFT_CONF"
nft -f "$NFT_CONF"

cat > /etc/systemd/system/ci-runners-firewall.service <<EOF
[Unit]
Description=Isolate libvirt CI runner bridge from host, LAN, and Tailscale
After=network.target libvirtd.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f ${NFT_CONF}

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable ci-runners-firewall.service >/dev/null

# Download Ubuntu 24.04 cloud image (cached in IMAGE_DIR) and create VM disk.
BASE_IMG="${IMAGE_DIR}/ubuntu-24.04-server-cloudimg-amd64.img"
VM_DISK="${IMAGE_DIR}/${VM_NAME}.qcow2"
install -d -m 0755 "$IMAGE_DIR"
if [ ! -f "$BASE_IMG" ]; then
  log "downloading Ubuntu 24.04 cloud image to ${BASE_IMG}"
  curl -fsSL --retry 4 --retry-delay 2 "$BASE_IMAGE_URL" -o "${BASE_IMG}.tmp"
  mv "${BASE_IMG}.tmp" "$BASE_IMG"
fi

log "creating ${DISK_GB}GiB VM disk at ${VM_DISK}"
qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMG" "$VM_DISK" "${DISK_GB}G" >/dev/null

log "launching KVM VM ${VM_NAME}"
virt-install \
  --name "$VM_NAME" \
  --memory "$MEMORY_MB" \
  --vcpus "$VCPUS" \
  --cputune shares=512 \
  --cpu host-passthrough \
  --disk "path=${VM_DISK},format=qcow2,bus=virtio" \
  --os-variant ubuntu24.04 \
  --network "network=${NET_NAME},model=virtio" \
  --graphics none \
  --noautoconsole \
  --import \
  --cloud-init "user-data=${USER_DATA}"

log "VM '${VM_NAME}' created. Find its IP with: sudo virsh domifaddr ${VM_NAME}"
log "Then SSH from this host: ssh ubuntu@<vm-ip> (cloud-init runs provision.sh automatically on first boot)."
