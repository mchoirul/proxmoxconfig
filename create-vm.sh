#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Proxmox VE Ubuntu 24.04 LTS (Cloud-Init) KVM Provisioning Script
# Supports both:
#   - Public IP mode  (vmbr0, spare /29 public IPv4)
#   - Private IP mode (vmbr1, 10.10.10.0/24 static or DHCP)
# Plus a read-only --check-ips discovery mode for both bridges.
#
# Security defaults applied via Cloud-Init user-data snippet:
#   - Root account disabled (locked password + PermitRootLogin no)
#   - Dedicated non-root sudo user with password required for sudo (no NOPASSWD)
#   - Interactive prompt to enable SSH key auth (user supplies public key)
#
# Usage on the Proxmox host (use ssh -t for interactive password/key prompts):
#   scp ./create-vm.sh <admin>@<pve-host>:~/
#   ssh -t <admin>@<pve-host> 'sudo bash ~/create-vm.sh --check-ips'
#
#   ssh -t <admin>@<pve-host> 'sudo bash ~/create-vm.sh \
#     --name new-vm --network public --ip <SPARE_PUBLIC_IP> \
#     --cores 2 --memory 4096 --disk 40G --user new-vm-user'
#
#   ssh -t <admin>@<pve-host> 'sudo bash ~/create-vm.sh \
#     --name app-dev --network private --ip 10.10.10.20 \
#     --cores 2 --memory 4096 --disk 40G --user new-vm-user'
# ==============================================================================

IMAGE_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
SHA256_URL="https://cloud-images.ubuntu.com/noble/current/SHA256SUMS"
IMAGE_DIR="/var/lib/vz/template/cache"
IMAGE_NAME="noble-server-cloudimg-amd64.img"
IMAGE_PATH="${IMAGE_DIR}/${IMAGE_NAME}"
SNIPPET_DIR="/var/lib/vz/snippets"

# Defaults
MODE="create"
VM_NAME=""
VMID=""
NETWORK=""
VM_IP=""
VM_PREFIX=""
VM_GW=""
BRIDGE=""
CORES=2
MEMORY=4096
DISK_SIZE="40G"
STORAGE="local-lvm"
CI_USER=""
SSH_KEY=""
SSH_KEY_FILE=""
ENABLE_SSH_KEY=""
MAC_ADDR=""
NAMESERVER="1.1.1.1 8.8.8.8"
START_VM=true
SKIP_VERIFY=false

# Colors (only when stdout is a TTY)
if [ -t 1 ]; then
  GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; RED='\033[0;31m'; NC='\033[0m'
else
  GREEN=''; YELLOW=''; BLUE=''; RED=''; NC=''
fi

info() { printf "${BLUE}[INFO]${NC} %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${NC}   %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${NC} %s\n" "$*"; }
err()  { printf "${RED}[ERR]${NC}  %s\n" "$*" >&2; }

usage() {
  cat <<'EOF'
Usage:
  create-vm.sh --check-ips
  create-vm.sh --name <name> --network <public|private> [options]

Modes:
  --check-ips             Read-only check of available public (vmbr0) and private (vmbr1)
                          IPs, next free KVM VMID (200-299), and storage space.

Required (for VM creation):
  --name <name>           VM hostname / Proxmox name (e.g. new-vm)
  --network <type>        Network type: "public" (vmbr0) or "private" (vmbr1)
    --public              Shorthand for --network public
    --private             Shorthand for --network private

Networking options:
  --ip <ip|dhcp>          IPv4 address for the VM.
                          - public mode : REQUIRED (spare IP from vmbr0 /29)
                          - private mode: static IP in 10.10.10.x, or "dhcp" (default)
  --prefix <bits>         CIDR prefix length (auto-detected from bridge if omitted)
  --gw <ipv4>             Default gateway (auto-detected from bridge if omitted)
  --bridge <name>         Override Proxmox bridge (default: vmbr0 for public, vmbr1 for private)
  --mac <addr>            Optional MAC address (e.g. provider virtual MAC for public vmbr0)
  --nameserver <dns>      DNS servers (default: "1.1.1.1 8.8.8.8")

VM sizing & access options:
  --vmid <id>             Proxmox VMID (default: next free ID in 200-299)
  --cores <n>             vCPU cores (default: 2)
  --memory <MB>           RAM in MB (default: 4096)
  --disk <size>           Disk size, e.g. 40G (default: 40G)
  --storage <pool>        Proxmox storage pool (default: local-lvm)
  --user <username>       New non-root sudo user (prompted interactively if omitted)
  --ssh-key "<pubkey>"    SSH public key string (enables key-only SSH)
  --ssh-key-file <path>   Path to SSH public key file on the Proxmox host
  --no-start              Create and configure the VM without starting it
  --skip-verify           Skip SHA256 verification of the Ubuntu cloud image
  -h, --help              Show this help message

Note:
  The script always disables root login, prompts for the new sudo user's
  password (required for sudo — no NOPASSWD), and asks whether to enable
  SSH public key login (requiring the user's public key if enabled).
  Run over SSH with 'ssh -t' so interactive prompts work properly.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check-ips)    MODE="check"; shift ;;
    --name)         VM_NAME="${2:-}"; shift 2 ;;
    --vmid)         VMID="${2:-}"; shift 2 ;;
    --network)      NETWORK="${2:-}"; shift 2 ;;
    --public)       NETWORK="public"; shift ;;
    --private)      NETWORK="private"; shift ;;
    --ip)           VM_IP="${2:-}"; shift 2 ;;
    --prefix)       VM_PREFIX="${2:-}"; shift 2 ;;
    --gw)           VM_GW="${2:-}"; shift 2 ;;
    --bridge)       BRIDGE="${2:-}"; shift 2 ;;
    --mac)          MAC_ADDR="${2:-}"; shift 2 ;;
    --nameserver)   NAMESERVER="${2:-}"; shift 2 ;;
    --cores)        CORES="${2:-}"; shift 2 ;;
    --memory)       MEMORY="${2:-}"; shift 2 ;;
    --disk)         DISK_SIZE="${2:-}"; shift 2 ;;
    --storage)      STORAGE="${2:-}"; shift 2 ;;
    --user)         CI_USER="${2:-}"; shift 2 ;;
    --ssh-key)      SSH_KEY="${2:-}"; ENABLE_SSH_KEY="yes"; shift 2 ;;
    --ssh-key-file) SSH_KEY_FILE="${2:-}"; ENABLE_SSH_KEY="yes"; shift 2 ;;
    --no-start)     START_VM=false; shift ;;
    --skip-verify)  SKIP_VERIFY=true; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)
      err "Unknown option: $1"
      usage >&2
      exit 1
      ;;
  esac
done

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  err "Please run as root (e.g. sudo bash ...)."
  exit 1
fi

for bin in qm pvesm ip python3 openssl; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    err "Required command '$bin' not found. Run this script on the Proxmox VE host."
    exit 1
  fi
done

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------
next_free_vmid() {
  local id
  for id in $(seq 200 299); do
    if [ ! -f "/etc/pve/qemu-server/${id}.conf" ] && [ ! -f "/etc/pve/lxc/${id}.conf" ]; then
      echo "$id"
      return 0
    fi
  done
  return 1
}

is_valid_ssh_pubkey() {
  local key="$1"
  [[ "$key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?$ ]]
}

ensure_snippets_enabled() {
  local status_out
  status_out="$(pvesm status --storage local --content snippets 2>/dev/null || true)"
  if ! printf '%s\n' "$status_out" | grep -q '^local '; then
    info "Enabling 'snippets' content type on Proxmox 'local' storage..."
    local current
    current="$(awk '/^dir: local$/{f=1;next} /^[^ \t]/{f=0} f && /content/{print $2; exit}' /etc/pve/storage.cfg)"
    if [ -n "$current" ]; then
      pvesm set local --content "${current},snippets"
    else
      pvesm set local --content "iso,vztmpl,backup,snippets"
    fi
    ok "Enabled 'snippets' on 'local' storage"
  fi
  mkdir -p "$SNIPPET_DIR"
}

# ------------------------------------------------------------------------------
# Mode 1: Read-Only IP, VMID & Storage Discovery (--check-ips)
# ------------------------------------------------------------------------------
run_check_ips() {
  echo "============================================================"
  echo "  Proxmox Network & Resource Availability Check"
  echo "============================================================"

  python3 - <<'PY'
import glob, ipaddress, os, re, subprocess

def scan_guests():
    assigned = {}
    vmbr0_guests = []
    for path in sorted(glob.glob("/etc/pve/qemu-server/*.conf") + glob.glob("/etc/pve/lxc/*.conf")):
        kind = "KVM" if "qemu-server" in path else "LXC"
        vmid = os.path.basename(path).replace(".conf", "")
        text = open(path, errors="ignore").read()
        name_m = re.search(r"^(?:name|hostname):\s*(\S+)", text, re.M)
        name = name_m.group(1) if name_m else "unnamed"
        if re.search(r"bridge=vmbr0\b", text):
            vmbr0_guests.append(f"{kind} {vmid} ({name})")
        for m in re.finditer(r"ip=(\d+\.\d+\.\d+\.\d+)", text):
            assigned[m.group(1)] = f"{kind} {vmid} ({name})"
    return assigned, vmbr0_guests

assigned, vmbr0_guests = scan_guests()

# --- Public bridge (vmbr0) ---
print("\n=== 1. PUBLIC NETWORK (vmbr0) ===")
try:
    addr_out = subprocess.check_output(["ip", "-4", "-o", "addr", "show", "dev", "vmbr0"], text=True)
    cidr = re.search(r"inet\s+(\S+)", addr_out).group(1)
    iface = ipaddress.IPv4Interface(cidr)
    route_out = subprocess.check_output(["ip", "-4", "route", "show", "default"], text=True)
    gw_m = re.search(r"via\s+(\S+)", route_out)
    gw = gw_m.group(1) if gw_m else None

    print(f"Subnet  : {iface.network}")
    print(f"Host IP : {iface.ip} | Gateway: {gw}")
    print("Addresses:")
    for ip in iface.network.hosts():
        s = str(ip)
        if s == gw:
            status = "IN USE (gateway)"
        elif s == str(iface.ip):
            status = "IN USE (Proxmox host)"
        elif s in assigned:
            status = f"IN USE ({assigned[s]})"
        else:
            alive = subprocess.call(
                ["ping", "-c", "1", "-W", "1", s],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
            ) == 0
            status = "RESPONDING TO PING (check manually)" if alive else "AVAILABLE"
        print(f"  {s:<16} -> {status}")

    if vmbr0_guests:
        print("Guests attached to vmbr0 (verify manual OS IPs if stopped):")
        for g in vmbr0_guests:
            print(f"  - {g}")
except Exception as e:
    print(f"Could not inspect vmbr0: {e}")

# --- Private bridge (vmbr1) ---
print("\n=== 2. PRIVATE NETWORK (vmbr1) ===")
try:
    addr_out = subprocess.check_output(["ip", "-4", "-o", "addr", "show", "dev", "vmbr1"], text=True)
    cidr = re.search(r"inet\s+(\S+)", addr_out).group(1)
    iface = ipaddress.IPv4Interface(cidr)
    print(f"Subnet  : {iface.network} (Gateway: {iface.ip})")

    priv_used = {ip: who for ip, who in assigned.items() if ipaddress.IPv4Address(ip) in iface.network}
    if priv_used:
        print("Assigned static private IPs:")
        for ip in sorted(priv_used, key=lambda x: ipaddress.IPv4Address(x)):
            print(f"  {ip:<16} -> {priv_used[ip]}")
    else:
        print("Assigned static private IPs: none")

    # Suggest next free static IP in .10-.99
    net_base = int(iface.network.network_address)
    suggested = None
    for last_octet in range(10, 100):
        cand = str(ipaddress.IPv4Address(net_base + last_octet))
        if cand != str(iface.ip) and cand not in priv_used:
            suggested = cand
            break
    if suggested:
        print(f"Next suggested static IP (.10-.99): {suggested}")

    leases_file = "/var/lib/misc/dnsmasq.leases"
    if os.path.isfile(leases_file) and os.path.getsize(leases_file) > 0:
        print("Active dnsmasq DHCP leases:")
        for line in open(leases_file):
            parts = line.strip().split()
            if len(parts) >= 4:
                print(f"  {parts[2]:<16} -> {parts[3]} (MAC {parts[1]})")
    else:
        print("Active dnsmasq DHCP leases: none")
except Exception as e:
    print(f"Could not inspect vmbr1: {e}")
PY

  echo ""
  echo "=== 3. NEXT FREE KVM VMID (200-299) ==="
  NEXT_ID="$(next_free_vmid || echo 'none')"
  echo "Next free VMID: ${NEXT_ID}"

  echo ""
  echo "=== 4. STORAGE STATUS ==="
  pvesm status
}

if [ "$MODE" = "check" ]; then
  run_check_ips
  exit 0
fi

# ------------------------------------------------------------------------------
# Mode 2: Create Ubuntu 24.04 LTS Cloud-Init VM
# ------------------------------------------------------------------------------
if [ -z "$VM_NAME" ]; then
  err "--name is required (e.g. --name new-vm)."
  usage >&2
  exit 1
fi

if [[ ! "$VM_NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]]; then
  err "Invalid --name '${VM_NAME}'. Use letters, digits, and hyphens only."
  exit 1
fi

if [ "$NETWORK" != "public" ] && [ "$NETWORK" != "private" ]; then
  err "--network must be 'public' or 'private' (or use --public / --private)."
  usage >&2
  exit 1
fi

if [ ! -t 0 ]; then
  err "Interactive terminal required for sudo user password & SSH key setup."
  err "Copy create-vm.sh to the Proxmox host and run with 'ssh -t <admin>@<pve-host> \"sudo bash ~/create-vm.sh ...\"'."
  exit 1
fi

# Determine bridge & IP defaults per network mode
if [ "$NETWORK" = "public" ]; then
  BRIDGE="${BRIDGE:-vmbr0}"
  if [ -z "$VM_IP" ] || [ "$VM_IP" = "dhcp" ]; then
    err "Public mode requires an explicit --ip <SPARE_PUBLIC_IP>. Run --check-ips first to see available IPs."
    exit 1
  fi
else
  BRIDGE="${BRIDGE:-vmbr1}"
  VM_IP="${VM_IP:-dhcp}"
fi

# Validate bridge exists and auto-detect CIDR / gateway when using a static IP
BRIDGE_CIDR="$(ip -4 -o addr show dev "$BRIDGE" 2>/dev/null | awk '{print $4}' | head -n1 || true)"
if [ -z "$BRIDGE_CIDR" ]; then
  err "Bridge '${BRIDGE}' not found or has no IPv4 address."
  exit 1
fi

BRIDGE_IP="${BRIDGE_CIDR%/*}"
BRIDGE_PREFIX="${BRIDGE_CIDR#*/}"

if [ "$VM_IP" != "dhcp" ]; then
  VM_PREFIX="${VM_PREFIX:-$BRIDGE_PREFIX}"
  if [ -z "$VM_GW" ]; then
    if [ "$NETWORK" = "public" ]; then
      VM_GW="$(ip -4 route show default | awk '/via/ {print $3; exit}')"
    else
      VM_GW="$BRIDGE_IP"
    fi
  fi

  if [ -z "$VM_GW" ]; then
    err "Could not auto-detect gateway for '${BRIDGE}'. Pass --gw <ipv4> explicitly."
    exit 1
  fi

  # Validate IP belongs to bridge subnet and isn't host/gateway/already assigned
  python3 - "$BRIDGE_CIDR" "$VM_IP" "$VM_GW" <<'PY'
import glob, ipaddress, os, re, sys

bridge_cidr, vm_ip, vm_gw = sys.argv[1:4]
iface = ipaddress.IPv4Interface(bridge_cidr)
ip = ipaddress.IPv4Address(vm_ip)

if ip not in iface.network:
    sys.exit(f"ERROR: {vm_ip} is not inside {iface.network} ({bridge_cidr}).")
if ip == iface.network.network_address or ip == iface.network.broadcast_address:
    sys.exit(f"ERROR: {vm_ip} is the network or broadcast address of {iface.network}.")
if ip == iface.ip:
    sys.exit(f"ERROR: {vm_ip} is the Proxmox host's own IP.")
if str(ip) == vm_gw:
    sys.exit(f"ERROR: {vm_ip} is the gateway IP.")

for path in glob.glob("/etc/pve/qemu-server/*.conf") + glob.glob("/etc/pve/lxc/*.conf"):
    text = open(path, errors="ignore").read()
    if re.search(rf"ip={re.escape(vm_ip)}(?:/|,|\s|$)", text):
        vmid = os.path.basename(path).replace(".conf", "")
        sys.exit(f"ERROR: {vm_ip} is already configured on guest {vmid} ({path}).")
PY

  IPCONFIG="ip=${VM_IP}/${VM_PREFIX},gw=${VM_GW}"
else
  IPCONFIG="ip=dhcp"
fi

# Resolve VMID
if [ -z "$VMID" ]; then
  VMID="$(next_free_vmid)" || { err "No free VMID found in 200-299. Pass --vmid explicitly."; exit 1; }
fi

if [ -f "/etc/pve/qemu-server/${VMID}.conf" ] || [ -f "/etc/pve/lxc/${VMID}.conf" ]; then
  err "VMID ${VMID} already exists."
  exit 1
fi

# Verify storage pool exists
if ! pvesm status --storage "$STORAGE" >/dev/null 2>&1; then
  err "Proxmox storage pool '${STORAGE}' not found."
  exit 1
fi

# ------------------------------------------------------------------------------
# Interactive User, Password & SSH Key Setup
# ------------------------------------------------------------------------------
echo "============================================================"
echo "  VM User & Security Setup (root login disabled)"
echo "============================================================"

# 1. Sudo username
while true; do
  if [ -z "$CI_USER" ]; then
    read -r -p "New non-root sudo username [new-vm-user]: " CI_USER
    CI_USER="${CI_USER:-new-vm-user}"
  fi
  if [ "$CI_USER" = "root" ]; then
    warn "Root account is disabled by design. Choose a non-root username."
    CI_USER=""
  elif [[ ! "$CI_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    warn "Invalid Linux username '${CI_USER}'. Use lowercase letters, digits, '-' or '_'."
    CI_USER=""
  else
    break
  fi
done

# 2. Sudo user password (hashed with SHA-512; never stored in plaintext)
while true; do
  read -r -s -p "Set password for '${CI_USER}' (used for sudo): " USER_PASS
  echo ""
  if [ -z "$USER_PASS" ]; then
    warn "Password cannot be empty."
    continue
  fi
  read -r -s -p "Confirm password for '${CI_USER}': " USER_PASS_CONFIRM
  echo ""
  if [ "$USER_PASS" != "$USER_PASS_CONFIRM" ]; then
    warn "Passwords do not match. Try again."
    continue
  fi
  break
done

PASS_HASH="$(printf '%s\n' "$USER_PASS" | openssl passwd -6 -stdin)"
unset USER_PASS USER_PASS_CONFIRM

# 3. SSH public key authentication prompt
if [ -z "$ENABLE_SSH_KEY" ]; then
  read -r -p "Enable SSH public key authentication (disables SSH password login)? [Y/n]: " SSH_KEY_REPLY
  SSH_KEY_REPLY="${SSH_KEY_REPLY:-y}"
  if [[ "$SSH_KEY_REPLY" =~ ^[Yy]$ ]]; then
    ENABLE_SSH_KEY="yes"
  else
    ENABLE_SSH_KEY="no"
  fi
fi

if [ "$ENABLE_SSH_KEY" = "yes" ]; then
  if [ -n "$SSH_KEY_FILE" ]; then
    if [ ! -s "$SSH_KEY_FILE" ]; then
      err "SSH key file not found or empty: ${SSH_KEY_FILE}"
      exit 1
    fi
    SSH_KEY="$(grep -v '^[[:space:]]*$' "$SSH_KEY_FILE" | head -n1)"
  fi

  while [ -z "$SSH_KEY" ] || ! is_valid_ssh_pubkey "$SSH_KEY"; do
    if [ -n "$SSH_KEY" ]; then
      warn "Invalid SSH public key format (must start with ssh-ed25519, ssh-rsa, ecdsa-sha2-*, or sk-*)."
    fi
    read -r -p "Paste SSH public key for '${CI_USER}' (required): " SSH_KEY
  done
  SSH_AUTH_MODE="key-only (PasswordAuthentication=no)"
else
  SSH_KEY=""
  SSH_AUTH_MODE="password (PasswordAuthentication=yes, PermitRootLogin=no)"
  warn "SSH key auth disabled — SSH password login will be enabled for '${CI_USER}'."
fi

# ------------------------------------------------------------------------------
# Print Plan Summary
# ------------------------------------------------------------------------------
echo ""
echo "============================================================"
echo "  Creating Ubuntu 24.04 LTS Cloud-Init VM"
echo "============================================================"
echo "VMID       : ${VMID}"
echo "Name       : ${VM_NAME}"
echo "Network    : ${NETWORK} (bridge=${BRIDGE})"
echo "IP Config  : ${IPCONFIG}"
echo "DNS        : ${NAMESERVER}"
echo "Resources  : ${CORES} vCPU | ${MEMORY} MB RAM | ${DISK_SIZE} disk (${STORAGE})"
echo "Root Login : DISABLED (locked + PermitRootLogin=no)"
echo "Sudo User  : ${CI_USER} (password required for sudo)"
echo "SSH Auth   : ${SSH_AUTH_MODE}"
[ -n "$MAC_ADDR" ] && echo "MAC Addr   : ${MAC_ADDR}"
echo "============================================================"

# ------------------------------------------------------------------------------
# Generate Cloud-Init User-Data Snippet (disables root, sets hashed password,
# requires password for sudo, configures SSH key / password auth)
# ------------------------------------------------------------------------------
ensure_snippets_enabled
SNIPPET_NAME="vm-${VMID}-user.yaml"
SNIPPET_PATH="${SNIPPET_DIR}/${SNIPPET_NAME}"

python3 - "$SNIPPET_PATH" "$VM_NAME" "$CI_USER" "$PASS_HASH" "$ENABLE_SSH_KEY" "$SSH_KEY" <<'PY'
import json, os, sys

snippet_path, vm_name, ci_user, pass_hash, enable_ssh_key, ssh_key = sys.argv[1:7]
use_key = (enable_ssh_key == "yes")

pw_auth_bool = "false" if use_key else "true"
pw_auth_sshd = "no" if use_key else "yes"
pk_auth_sshd = "yes" if use_key else "no"

lines = [
    "#cloud-config",
    f"hostname: {json.dumps(vm_name)}",
    f"fqdn: {json.dumps(vm_name)}",
    "manage_etc_hosts: true",
    "disable_root: true",
    f"ssh_pwauth: {pw_auth_bool}",
    "package_upgrade: true",
    "users:",
    f"  - name: {json.dumps(ci_user)}",
    "    groups: [sudo]",
    "    shell: /bin/bash",
    "    lock_passwd: false",
    f"    passwd: {json.dumps(pass_hash)}",
    "    sudo: ALL=(ALL:ALL) ALL",
]

if use_key and ssh_key:
    lines.append("    ssh_authorized_keys:")
    lines.append(f"      - {json.dumps(ssh_key)}")

lines += [
    "write_files:",
    "  - path: /etc/ssh/sshd_config.d/10-vm-hardening.conf",
    "    permissions: '0644'",
    "    content: |",
    "      PermitRootLogin no",
    f"      PasswordAuthentication {pw_auth_sshd}",
    f"      KbdInteractiveAuthentication {pw_auth_sshd}",
    f"      PubkeyAuthentication {pk_auth_sshd}",
    "runcmd:",
    "  - passwd -l root",
    "  - systemctl reload ssh || systemctl restart ssh || true",
]

with open(snippet_path, "w") as f:
    f.write("\n".join(lines) + "\n")
os.chmod(snippet_path, 0o600)
PY
ok "Generated Cloud-Init user-data snippet: ${SNIPPET_PATH}"

# ------------------------------------------------------------------------------
# Download & Verify Ubuntu 24.04 LTS Cloud Image (cached)
# ------------------------------------------------------------------------------
mkdir -p "$IMAGE_DIR"
if [ ! -f "$IMAGE_PATH" ]; then
  info "Downloading Ubuntu 24.04 LTS cloud image to ${IMAGE_PATH}..."
  curl -fL --progress-bar "$IMAGE_URL" -o "${IMAGE_PATH}.tmp"
  mv "${IMAGE_PATH}.tmp" "$IMAGE_PATH"
  ok "Downloaded ${IMAGE_NAME}"
else
  info "Using cached cloud image: ${IMAGE_PATH}"
fi

if [ "$SKIP_VERIFY" = false ]; then
  info "Verifying SHA256 checksum..."
  EXPECTED_SHA="$(curl -fsSL "$SHA256_URL" | awk -v f="$IMAGE_NAME" '$2 == "*"f || $2 == f {print $1; exit}')"
  if [ -n "$EXPECTED_SHA" ]; then
    ACTUAL_SHA="$(sha256sum "$IMAGE_PATH" | awk '{print $1}')"
    if [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
      warn "Cached image SHA256 mismatch (upstream image may have updated). Re-downloading..."
      curl -fL --progress-bar "$IMAGE_URL" -o "${IMAGE_PATH}.tmp"
      ACTUAL_SHA="$(sha256sum "${IMAGE_PATH}.tmp" | awk '{print $1}')"
      if [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
        rm -f "${IMAGE_PATH}.tmp"
        err "SHA256 verification failed after re-download!"
        exit 1
      fi
      mv "${IMAGE_PATH}.tmp" "$IMAGE_PATH"
    fi
    ok "SHA256 verified"
  else
    warn "Could not parse expected SHA256 from ${SHA256_URL}; continuing."
  fi
fi

# ------------------------------------------------------------------------------
# Create VM, Import Disk, Configure Cloud-Init
# ------------------------------------------------------------------------------
NET0="virtio,bridge=${BRIDGE}"
[ "$NETWORK" = "public" ] && NET0="${NET0},firewall=1"
[ -n "$MAC_ADDR" ] && NET0="${NET0},macaddr=${MAC_ADDR}"

info "Creating KVM ${VMID} (${VM_NAME})..."
qm create "$VMID" \
  --name "$VM_NAME" \
  --ostype l26 \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --cpu host \
  --scsihw virtio-scsi-single \
  --net0 "$NET0" \
  --serial0 socket \
  --vga std \
  --agent enabled=1 \
  --onboot 1

info "Importing Ubuntu 24.04 cloud image into ${STORAGE}..."
IMPORT_OUT="$(qm importdisk "$VMID" "$IMAGE_PATH" "$STORAGE" --format raw 2>&1 | tee /dev/stderr)"
DISK_REF="$(printf '%s\n' "$IMPORT_OUT" | sed -n "s/.*'\([^']*\)'.*/\1/p" | tail -n1)"
DISK_REF="${DISK_REF#unused*:}"
if [ -z "$DISK_REF" ]; then
  DISK_REF="${STORAGE}:vm-${VMID}-disk-0"
fi

info "Attaching and resizing disk (${DISK_REF} -> ${DISK_SIZE})..."
qm set "$VMID" --scsi0 "${DISK_REF},discard=on,ssd=1"
qm set "$VMID" --boot order=scsi0
qm disk resize "$VMID" scsi0 "$DISK_SIZE"

info "Configuring Cloud-Init drive..."
qm set "$VMID" \
  --ide2 "${STORAGE}:cloudinit" \
  --cicustom "user=local:snippets/${SNIPPET_NAME}" \
  --ipconfig0 "$IPCONFIG" \
  --nameserver "$NAMESERVER"

if [ "$START_VM" = true ]; then
  info "Starting VM ${VMID}..."
  qm start "$VMID"
  ok "VM ${VMID} (${VM_NAME}) is running!"
else
  ok "VM ${VMID} (${VM_NAME}) created (not started due to --no-start)."
fi

# ------------------------------------------------------------------------------
# Next Steps
# ------------------------------------------------------------------------------
echo ""
echo "============================================================"
echo "  Next Steps"
echo "============================================================"
if [ "$NETWORK" = "public" ]; then
  echo "1. Wait ~30-60s for Cloud-Init, then test SSH:"
  echo "     ssh ${CI_USER}@${VM_IP}"
  echo ""
  echo "2. Harden the public VM (firewall, Fail2Ban, qemu-guest-agent):"
  echo "     scp ./vm-bootstrap.sh ${CI_USER}@${VM_IP}:~/"
  echo "     ssh -t ${CI_USER}@${VM_IP} 'sudo bash ~/vm-bootstrap.sh && rm ~/vm-bootstrap.sh'"
  echo ""
  echo "   Note: Host iptables INPUT rules do NOT filter bridged vmbr0 guests."
  echo "   If the VM has no internet on vmbr0, check if your provider requires a"
  echo "   virtual MAC address and set it via: qm set ${VMID} --net0 virtio,bridge=${BRIDGE},firewall=1,macaddr=<MAC>"
else
  if [ "$VM_IP" = "dhcp" ]; then
    TARGET_IP="<LEASE_IP>"
    echo "1. Wait ~30-60s for Cloud-Init, then check the DHCP lease on the host:"
    echo "     cat /var/lib/misc/dnsmasq.leases"
    echo "   Then connect via ProxyJump:"
    echo "     ssh -J <admin>@<pve-host> ${CI_USER}@${TARGET_IP}"
  else
    TARGET_IP="${VM_IP}"
    echo "1. Wait ~30-60s for Cloud-Init, then connect via ProxyJump:"
    echo "     ssh -J <admin>@<pve-host> ${CI_USER}@${TARGET_IP}"
    echo ""
    echo "2. Optional — expose a web app via Caddy (CT 100):"
    echo "     Add a reverse_proxy block pointing to ${TARGET_IP}:<PORT> in /etc/caddy/Caddyfile"
  fi
  echo ""
  echo "3. Bootstrap & install qemu-guest-agent inside the VM:"
  echo "     scp -J <admin>@<pve-host> ./vm-bootstrap.sh ${CI_USER}@${TARGET_IP}:~/"
  echo "     ssh -t -J <admin>@<pve-host> ${CI_USER}@${TARGET_IP} 'sudo bash ~/vm-bootstrap.sh && rm ~/vm-bootstrap.sh'"
fi
echo "============================================================"
