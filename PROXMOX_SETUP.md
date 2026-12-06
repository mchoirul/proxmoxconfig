# Proxmox VE 9 Bare-Metal Setup & Hardening Guide

## Server Configuration

| Hardware / Network Item | Value |
| --- | --- |
| **Processor** | Intel® Xeon® E3-1270 v3 (4 cores / 8 threads) |
| **Memory** | 32GB DDR3 (+ 8GB Swap) |
| **Disk** | 480GB SSD (`local` ~94GB dir + `local-lvm` ~320GB LVM-thin) |
| **Hypervisor / OS** | Proxmox VE 9.3.0 (`pve-manager 9.3.1`), Debian 13 (`trixie`), Kernel `7.0.14-32-pve` |
| **IP Allocation** | `117.zz.xx.yy/29` (1 primary host IP + 4 spare usable public IPv4s) |
| **IPv6 Address** | `xxxx:cb42:0:abcd::2/64` |
| **IPv6 Gateway** | `xxxx:cb42:0:abcd::1` |
| **Private NAT Subnet** | `10.10.10.0/24` (Host Gateway `10.10.10.1`) |

## Objectives

- Run multiple **LXC containers** and **KVM virtual machines** on a single bare-metal server despite having only a `/29` public IPv4 allocation.
- Expose private web workloads and the Proxmox Web UI over **trusted HTTPS** with automatic TLS certificates.
- Provide secure **SSH access** to both the Proxmox host and private VMs/LXCs without exposing individual VM SSH ports to the internet.
- Harden the host OS, firewall (IPv4 & IPv6), and Proxmox Web UI authentication with repeatable, reboot-persistent configuration.

## Technical Decisions Taken

| Area | Decision |
| --- | --- |
| **APT Repositories** | Disabled Enterprise repos and enabled `pve-no-subscription` (`trixie`) so updates work without a paid subscription key. |
| **Network Topology** | Dual-bridge layout: `vmbr0` for public IPv4/IPv6 and `vmbr1` (`10.10.10.0/24`) for unlimited NAT-backed private LXCs/KVMs. |
| **Private IP Management** | `dnsmasq` bound strictly to `vmbr1` for DHCP (`10.10.10.100–250`), reserving `.2–.99` for static infrastructure IPs. |
| **HTTP/HTTPS Ingress** | Dedicated unprivileged LXC (`CT 100`) running **Caddy** at `10.10.10.2`, receiving ports `80`/`443` via host `iptables` DNAT. |
| **Private VM SSH** | SSH `ProxyJump` through the Proxmox host instead of opening per-VM public SSH ports. |
| **Host & Web UI Security** | Non-root `sudo` user with Ed25519 key-only SSH, `fail2ban`, IPv4/IPv6 drops on `vmbr0` (`111,3128,8006`), and a dedicated `@pve` Web UI admin with TOTP 2FA (`root@pam` disabled). |

---

## Platform Architecture & Network Layout

The platform is a single bare-metal server running Proxmox VE as the hypervisor. The host itself only does hypervisor, routing, NAT, DHCP, and firewall work. Everything user-facing (reverse proxy, apps, databases) runs inside guests. That keeps the host small, makes guests disposable, and puts one clear ingress point (Caddy) in front of every private web workload.

**Placeholders used in the diagrams**

| Placeholder | Meaning |
| --- | --- |
| `HOST_PUBLIC_IP` | Primary usable IP from `117.zz.xx.yy/29`, bound to `vmbr0` on the host |
| `SPARE_PUBLIC_IP` | One of the 4 remaining usable IPs in the `/29`, for guests that need their own public address |
| `PUBLIC_GATEWAY_IP` | Upstream IPv4 gateway of the `/29` |
| `pve.example.com` | Public DNS name of the Proxmox Web UI (served by Caddy) |

### Component Roles

| Component | Runs On | Role |
| --- | --- | --- |
| **Bare-metal server** | Physical hardware | Provides CPU, RAM, SSD, and the `eno1` uplink to the provider network. |
| **Proxmox VE host** | Debian 13 on bare metal | Hypervisor for LXC/KVM, owns `vmbr0`/`vmbr1`, routes and NATs guest traffic, filters inbound traffic, runs `dnsmasq`, and hosts the Web UI/API (`pveproxy :8006`, internal only). |
| **`vmbr0` (public bridge)** | Host | Connects the host and any optional public guests to the internet via `eno1` (IPv4 `/29` + IPv6 `/64`). |
| **`vmbr1` (private bridge)** | Host | Isolated `10.10.10.0/24` network with no physical port. All private guests attach here and reach the internet through host NAT. |
| **`dnsmasq`** | Host (bound to `vmbr1` only) | Gives private guests DHCP leases (`.100–.250`), gateway, and DNS settings. |
| **CT 100 `proxy` (Caddy)** | Unprivileged LXC, `10.10.10.2` | The only HTTP/HTTPS ingress. Terminates TLS (Let's Encrypt) and routes by hostname to the Proxmox UI or private apps. |
| **Future private LXCs** | `vmbr1`, `10.10.10.x` | Lightweight Linux services (web apps, APIs, databases, workers). |
| **Future private KVMs** | `vmbr1`, `10.10.10.x` | Full VMs for workloads that need their own kernel, Windows, Docker hosts, or stronger isolation. |
| **Optional public guests** | `vmbr0`, `SPARE_PUBLIC_IP` | Guests that need a dedicated public IP (mail, VPN endpoint, game servers, non-HTTP protocols). |
| **Admin workstation** | Off-site | Holds the Ed25519 private key (backed up in KeePassXC). Reaches the host over SSH and private guests via `ProxyJump`. |

### Architecture Diagram

```mermaid
flowchart TB
    subgraph EXT["Outside the server"]
        ADMIN["Admin workstation - SSH key + TOTP"]
        USERS["Internet users and clients"]
        DNS["Public DNS - A records point to HOST_PUBLIC_IP"]
        ACME["Let's Encrypt ACME"]
    end

    subgraph BM["Bare-metal server - Xeon E3-1270 v3, 32GB RAM, 480GB SSD"]
        subgraph HOST["Proxmox VE 9 host - Debian 13"]
            SSHD["sshd port 22 - key-only, root login disabled"]
            F2B["Fail2Ban - sshd jail"]
            FW["iptables and ip6tables - DROP 111, 3128, 8006 on vmbr0"]
            NAT["Kernel routing - DNAT 80/443 and MASQUERADE"]
            PVE["pveproxy 8006 - Web UI and API, 2FA"]
            DHCP["dnsmasq - DHCP and DNS on vmbr1"]
            STORE["Storage - local dir and local-lvm thin pool"]
        end

        subgraph GUESTS["Guest workloads"]
            PROXY["CT 100 proxy - Caddy - 10.10.10.2"]
            LXC["Private LXCs - 10.10.10.x"]
            KVM["Private KVMs - 10.10.10.x"]
            PUBG["Optional public guests - SPARE_PUBLIC_IP"]
        end
    end

    USERS -->|"HTTPS 443 / HTTP 80"| NAT
    ADMIN -->|"SSH 22"| SSHD
    F2B -.->|"bans abusive IPs"| SSHD
    FW -.->|"filters inbound on vmbr0"| NAT
    NAT -->|"DNAT to 10.10.10.2"| PROXY
    PROXY -->|"pve.example.com"| PVE
    PROXY -->|"app1.example.com"| LXC
    PROXY -->|"app2.example.com"| KVM
    ACME -.->|"TLS-ALPN / HTTP-01 challenge"| PROXY
    DNS -.-> USERS
    SSHD -.->|"ProxyJump"| LXC
    SSHD -.->|"ProxyJump"| KVM
    DHCP -.->|"leases"| LXC
    DHCP -.->|"leases"| KVM
    STORE -.->|"rootfs and disks"| GUESTS
    USERS -->|"direct, bridged"| PUBG
```

### Network Layout

Private guests plug into `vmbr1` and never touch the public network directly: outbound traffic is masqueraded behind `HOST_PUBLIC_IP`, and inbound traffic only arrives through Caddy (web) or the host's SSH jump. Guests that truly need their own public address plug into `vmbr0` with a spare `/29` IP.

```mermaid
flowchart TB
    INET(("Internet"))
    GW4["Upstream IPv4 gateway - PUBLIC_GATEWAY_IP"]
    GW6["Upstream IPv6 gateway - xxxx:cb42:0:abcd::1"]
    ENO1["eno1 - physical NIC"]

    INET --- GW4
    INET --- GW6
    GW4 --- ENO1
    GW6 --- ENO1

    subgraph PVEHOST["Proxmox VE host"]
        VMBR0["vmbr0 - public bridge - HOST_PUBLIC_IP/29 and xxxx:cb42:0:abcd::2/64"]
        ROUTE["Host kernel - ip_forward=1, iptables NAT, conntrack"]
        VMBR1["vmbr1 - private bridge - 10.10.10.1/24 - no physical port"]
        DNSMASQ["dnsmasq - DHCP 10.10.10.100 to 250"]
    end

    ENO1 --- VMBR0
    VMBR0 <--> ROUTE
    ROUTE <--> VMBR1
    DNSMASQ -.- VMBR1

    subgraph PUBNET["Public segment on vmbr0 - optional"]
        PUBVM["Future public guest - net0 bridge=vmbr0, ip=SPARE_PUBLIC_IP/29, gw=PUBLIC_GATEWAY_IP"]
    end

    subgraph PRIVNET["Private segment on vmbr1 - 10.10.10.0/24"]
        CT100["CT 100 proxy - Caddy - 10.10.10.2 static"]
        SLXC["Future LXC - static 10.10.10.10 to 99, gw 10.10.10.1"]
        SKVM["Future KVM - static 10.10.10.10 to 99, gw 10.10.10.1"]
        DLXC["Future LXC - DHCP lease 10.10.10.100 to 250"]
        DKVM["Future KVM - DHCP lease 10.10.10.100 to 250"]
    end

    VMBR0 --- PUBVM
    VMBR1 --- CT100
    VMBR1 --- SLXC
    VMBR1 --- SKVM
    VMBR1 --- DLXC
    VMBR1 --- DKVM
```

### Private Address Plan (`10.10.10.0/24`)

| Range | Purpose |
| --- | --- |
| `10.10.10.1` | Proxmox host gateway on `vmbr1` (also reachable by Caddy for the Web UI on `:8006`) |
| `10.10.10.2` | CT 100 `proxy` (Caddy) |
| `10.10.10.3 – 10.10.10.9` | Reserved for future infrastructure (DNS, VPN, monitoring, backup) |
| `10.10.10.10 – 10.10.10.99` | Static IPs for long-lived services, especially anything Caddy routes to |
| `10.10.10.100 – 10.10.10.250` | `dnsmasq` DHCP pool for test/ephemeral guests |

Suggested VMID convention: `100–199` for LXCs and `200–299` for KVMs, so the guest type is obvious from the ID.

### Traffic Flows

**Inbound HTTPS (web apps and Proxmox UI)**

```mermaid
sequenceDiagram
    autonumber
    participant U as Internet user
    participant H as Proxmox host vmbr0
    participant C as CT 100 Caddy
    participant B as Backend - Proxmox UI or private guest
    U->>H: HTTPS to HOST_PUBLIC_IP port 443 for app1.example.com
    H->>C: iptables DNAT to 10.10.10.2 port 443
    C->>C: Terminate TLS with Let's Encrypt cert and match hostname
    C->>B: reverse_proxy to 10.10.10.1 port 8006 or 10.10.10.x app port
    B-->>C: HTTP response
    C-->>H: Encrypted response
    H-->>U: conntrack rewrites source back to HOST_PUBLIC_IP
```

**Admin SSH to a private guest (ProxyJump)**

```mermaid
sequenceDiagram
    autonumber
    participant A as Admin workstation
    participant H as Proxmox host sshd port 22
    participant G as Private guest 10.10.10.x
    A->>H: SSH with Ed25519 key as admin user
    Note over H: Fail2Ban watches auth, root and password login disabled
    A->>H: ProxyJump request to 10.10.10.x port 22
    H->>G: TCP forward across vmbr1
    A-->>G: End-to-end encrypted SSH session with the guest
```

**Outbound internet from a private guest (NAT)**

```mermaid
sequenceDiagram
    autonumber
    participant G as Private guest 10.10.10.x
    participant H as Proxmox host
    participant I as Internet
    G->>H: Packet to default gateway 10.10.10.1
    H->>I: MASQUERADE source to HOST_PUBLIC_IP
    I-->>H: Reply to HOST_PUBLIC_IP
    H-->>G: conntrack translates destination back to 10.10.10.x
```

---

## 1. APT Repositories & OS Updates

Fresh Proxmox VE 9 installations enable the paid Enterprise repositories by default, which return `401 Unauthorized` without a subscription key. Switching to the official free `pve-no-subscription` repository for Debian 13 (`trixie`) allows security patches, kernel updates, and package installations to work cleanly.

### Configuration
1. Disable the enterprise `.sources` files by appending `Enabled: no` to `/etc/apt/sources.list.d/pve-enterprise.sources` and `/etc/apt/sources.list.d/ceph.sources`.
2. Create `/etc/apt/sources.list.d/pve-no-subscription.sources`:
   ```deb822
   Types: deb
   URIs: http://download.proxmox.com/debian/pve
   Suites: trixie
   Components: pve-no-subscription
   Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
   ```

### How to Apply & Update
```bash
for f in /etc/apt/sources.list.d/pve-enterprise.sources /etc/apt/sources.list.d/ceph.sources; do
  [ -f "$f" ] && ! grep -q "^Enabled:" "$f" && echo "Enabled: no" | sudo tee -a "$f"
done

sudo apt-get update && sudo apt-get full-upgrade -y
```

---

## 2. Network Layout, Bridges & NAT

With a `/29` IPv4 block (5 usable IPs total: 1 for the host and 4 spare), assigning a public IP to every container or VM does not scale. A dual-bridge design keeps `vmbr0` for public IPv4/IPv6 traffic (preserving the 4 spare public IPs for workloads that truly need them) while `vmbr1` provides an isolated `10.10.10.0/24` NAT network for unlimited LXCs and KVMs.

### Traffic Flow
```text
Internet
   │
   ▼
[eno1 / vmbr0]  <HOST_PUBLIC_IP>/29  |  xxxx:cb42:0:abcd::2/64
   ├── TCP 22            ──► Host SSH (non-root, key-only, Fail2Ban)
   ├── TCP 111,3128,8006 ──► DROPPED on vmbr0 (IPv4 & IPv6)
   ├── TCP 80, 443       ──► DNAT to 10.10.10.2 (CT 100 Caddy)
   │
   ▼ (IP forwarding + MASQUERADE)
[vmbr1]  10.10.10.1/24  (dnsmasq DHCP: 10.10.10.100–250)
   ├── 10.10.10.2        ──► CT 100 (Caddy) ──► https://10.10.10.1:8006 (Proxmox UI)
   └── 10.10.10.x        ──► Private LXCs & KVMs
```

### Enable IP Forwarding (`/etc/sysctl.d/99-proxmox-nat.conf`)
```ini
net.ipv4.ip_forward=1
```
Apply with:
```bash
sudo sysctl -p /etc/sysctl.d/99-proxmox-nat.conf
```

### Interfaces Configuration (`/etc/network/interfaces`)
Back up the original file (`sudo cp /etc/network/interfaces /etc/network/interfaces.bak`), then configure `vmbr0` and `vmbr1` with idempotent `post-up` / `post-down` rules so NAT, DNAT, and firewall drops survive reboots:

```ini
auto lo
iface lo inet loopback

iface eno1 inet manual

auto vmbr0
iface vmbr0 inet static
	address <HOST_PUBLIC_IP>/29
	gateway <PUBLIC_GATEWAY_IP>
	bridge-ports eno1
	bridge-stp off
	bridge-fd 0
	post-up iptables -C INPUT -i vmbr0 -p tcp -m multiport --dports 111,3128,8006 -j DROP 2>/dev/null || iptables -A INPUT -i vmbr0 -p tcp -m multiport --dports 111,3128,8006 -j DROP
	post-up ip6tables -C INPUT -i vmbr0 -p tcp -m multiport --dports 111,3128,8006 -j DROP 2>/dev/null || ip6tables -A INPUT -i vmbr0 -p tcp -m multiport --dports 111,3128,8006 -j DROP

iface vmbr0 inet6 static
	address xxxx:cb42:0:abcd::2/64
	gateway xxxx:cb42:0:abcd::1

auto vmbr1
iface vmbr1 inet static
	address 10.10.10.1/24
	bridge-ports none
	bridge-stp off
	bridge-fd 0
	post-up iptables -t nat -C POSTROUTING -s 10.10.10.0/24 -o vmbr0 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s 10.10.10.0/24 -o vmbr0 -j MASQUERADE
	post-up iptables -C FORWARD -i vmbr1 -o vmbr0 -j ACCEPT 2>/dev/null || iptables -A FORWARD -i vmbr1 -o vmbr0 -j ACCEPT
	post-up iptables -C FORWARD -i vmbr0 -o vmbr1 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -A FORWARD -i vmbr0 -o vmbr1 -m state --state RELATED,ESTABLISHED -j ACCEPT
	post-up iptables -t nat -C PREROUTING -i vmbr0 -d <HOST_PUBLIC_IP> -p tcp --dport 80 -j DNAT --to-destination 10.10.10.2:80 2>/dev/null || iptables -t nat -A PREROUTING -i vmbr0 -d <HOST_PUBLIC_IP> -p tcp --dport 80 -j DNAT --to-destination 10.10.10.2:80
	post-up iptables -t nat -C PREROUTING -i vmbr0 -d <HOST_PUBLIC_IP> -p tcp --dport 443 -j DNAT --to-destination 10.10.10.2:443 2>/dev/null || iptables -t nat -A PREROUTING -i vmbr0 -d <HOST_PUBLIC_IP> -p tcp --dport 443 -j DNAT --to-destination 10.10.10.2:443
	post-up iptables -C FORWARD -i vmbr0 -o vmbr1 -d 10.10.10.2 -p tcp -m multiport --dports 80,443 -j ACCEPT 2>/dev/null || iptables -A FORWARD -i vmbr0 -o vmbr1 -d 10.10.10.2 -p tcp -m multiport --dports 80,443 -j ACCEPT
	post-down iptables -t nat -D POSTROUTING -s 10.10.10.0/24 -o vmbr0 -j MASQUERADE 2>/dev/null || true
	post-down iptables -D FORWARD -i vmbr1 -o vmbr0 -j ACCEPT 2>/dev/null || true
	post-down iptables -D FORWARD -i vmbr0 -o vmbr1 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
	post-down iptables -t nat -D PREROUTING -i vmbr0 -d <HOST_PUBLIC_IP> -p tcp --dport 80 -j DNAT --to-destination 10.10.10.2:80 2>/dev/null || true
	post-down iptables -t nat -D PREROUTING -i vmbr0 -d <HOST_PUBLIC_IP> -p tcp --dport 443 -j DNAT --to-destination 10.10.10.2:443 2>/dev/null || true
	post-down iptables -D FORWARD -i vmbr0 -o vmbr1 -d 10.10.10.2 -p tcp -m multiport --dports 80,443 -j ACCEPT 2>/dev/null || true

source /etc/network/interfaces.d/*
```

Apply without dropping SSH:
```bash
sudo ifreload -a
```

---

## 3. Private DHCP & DNS (`dnsmasq` on `vmbr1`)

Running `dnsmasq` strictly bound to `vmbr1` gives newly created KVMs and LXCs automatic private IP addresses while preventing DHCP from ever leaking onto the public `vmbr0` interface. Reserving `10.10.10.2–.99` keeps static IPs cleanly separated from dynamic leases.

### Configuration
1. Install `dnsmasq` and set `DNSMASQ_EXCEPT="lo"` in `/etc/default/dnsmasq` so the host's `/etc/resolv.conf` is untouched.
2. Create `/etc/dnsmasq.d/vmbr1.conf`:
   ```ini
   interface=vmbr1
   bind-interfaces
   dhcp-range=10.10.10.100,10.10.10.250,24h
   dhcp-option=option:router,10.10.10.1
   dhcp-option=option:dns-server,8.8.8.8,1.1.1.1
   ```
3. Restart and verify binding:
   ```bash
   sudo systemctl restart dnsmasq
   sudo ss -ulnp | grep dnsmasq
   ```

---

## 4. Reverse Proxy (`CT 100` — Caddy)

Proxmox's built-in `:8006` interface uses a self-signed certificate, and private `10.10.10.x` web apps cannot be reached directly from the internet. Forwarding TCP `80`/`443` from the host to an isolated Caddy LXC (`10.10.10.2`) provides automatic Let's Encrypt HTTPS, native WebSocket/noVNC support for Proxmox, and domain-based routing to any number of private backends.

### How to Create `CT 100` & Install Caddy
```bash
sudo pveam update
sudo pveam download local debian-13-standard_13.6-1_amd64.tar.zst

sudo pct create 100 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst \
  --hostname proxy \
  --cores 1 --memory 512 --swap 512 \
  --rootfs local-lvm:8 \
  --net0 name=eth0,bridge=vmbr1,ip=10.10.10.2/24,gw=10.10.10.1 \
  --nameserver 8.8.8.8 \
  --unprivileged 1 --features nesting=1 --onboot 1

sudo pct start 100
sudo pct exec 100 -- bash -c "apt-get update && apt-get install -y caddy"
```

### Caddyfile (`/etc/caddy/Caddyfile` inside `CT 100`)
Point the DNS `A` record for `pve.example.com` to `<HOST_PUBLIC_IP>` (**DNS only / gray cloud** if using Cloudflare, so both HTTPS and SSH port `22` work directly):

```caddy
pve.example.com {
    reverse_proxy https://10.10.10.1:8006 {
        transport http {
            tls_insecure_skip_verify
        }
    }
}

# Example private web app
# app1.example.com {
#     reverse_proxy 10.10.10.10:8080
# }
```

Validate and reload after any change:
```bash
sudo pct exec 100 -- caddy validate --config /etc/caddy/Caddyfile
sudo pct exec 100 -- systemctl reload caddy
```

---

## 5. Security & Authentication Hardening

Exposing a bare-metal hypervisor to the internet requires defense in depth across OS access, network ports, and Proxmox Web UI authentication. Separating SSH administration from `root`, enforcing key-only auth + Fail2Ban, blocking direct management ports on `vmbr0` (both IPv4 and IPv6), and requiring TOTP 2FA on a dedicated `@pve` Web UI user eliminates common brute-force and credential-stuffing paths while preserving local/IPMI recovery.

### 5.1 Non-Root `sudo` User & SSH Key-Only Auth
1. Generate an Ed25519 key pair on your local workstation (`ssh-keygen -t ed25519`) and back up the private key in an encrypted password manager (e.g., KeePassXC).
2. On the Proxmox host, install `sudo`, create an admin user, and add your public key:
   ```bash
   apt-get install -y sudo
   adduser <admin_user>
   usermod -aG sudo <admin_user>
   mkdir -p /home/<admin_user>/.ssh
   # Append your id_ed25519.pub to /home/<admin_user>/.ssh/authorized_keys
   chown -R <admin_user>:<admin_user> /home/<admin_user>/.ssh
   chmod 700 /home/<admin_user>/.ssh && chmod 600 /home/<admin_user>/.ssh/authorized_keys
   ```
3. Verify `ssh <admin_user>@pve.example.com` and `sudo whoami` in a second terminal, then disable root and password SSH in `/etc/ssh/sshd_config.d/99-hardening.conf`:
   ```ini
   PermitRootLogin no
   PasswordAuthentication no
   KbdInteractiveAuthentication no
   PubkeyAuthentication yes
   ```
   Validate and reload:
   ```bash
   sudo sshd -t && sudo systemctl reload ssh
   ```
4. Rotate the local `root` password (`sudo passwd root`), keeping `root` unlocked for local/IPMI console recovery.

### 5.2 Fail2Ban (SSH Protection)
```bash
sudo apt-get install -y fail2ban
sudo systemctl enable --now fail2ban
sudo fail2ban-client status sshd
```

### 5.3 Proxmox Web UI Admin & 2FA (TOTP)
1. Create a `pve`-realm user (no Linux shell account) and grant `Administrator` on `/`:
   ```bash
   sudo pveum user add <pve_admin>@pve --comment "Proxmox Web UI Admin"
   sudo pveum passwd <pve_admin>@pve
   sudo pveum aclmod / -user <pve_admin>@pve -role Administrator
   ```
2. Log into `https://pve.example.com` as `<pve_admin>` (`Proxmox VE authentication server` realm), enable **TOTP 2FA** under **Datacenter → Permissions → Two Factor → Add → TOTP**, and save the recovery keys.
3. After verifying `<pve_admin>@pve` + 2FA login, disable `root@pam` in Proxmox:
   ```bash
   sudo pveum user modify root@pam -enable 0
   ```

### 5.4 Host Firewall (IPv4 & IPv6)
Because `pveproxy` (`8006`), `spiceproxy` (`3128`), and `rpcbind` (`111`) listen on wildcard addresses (IPv4 and IPv6), both `iptables` and `ip6tables` `INPUT` rules on `vmbr0` drop external access to TCP `111,3128,8006` (configured persistently in `/etc/network/interfaces` above).

---

## 6. Hooking Up Future LXC & KVM Guests

Every new guest should follow the same small set of patterns so networking, exposure, and access stay predictable. The default is a private guest on `vmbr1` with no public exposure. Exposure is then added deliberately: web traffic through Caddy, admin SSH through `ProxyJump`, and a dedicated public IP only when a workload genuinely needs one.

### Decision Flow

```mermaid
flowchart TD
    START["New workload"] --> TYPE{"Needs its own kernel, Windows, or strong isolation?"}
    TYPE -->|"No"| MKLXC["Create LXC - pct create"]
    TYPE -->|"Yes"| MKKVM["Create KVM - qm create"]
    MKLXC --> PUBQ{"Needs a dedicated public IP or non-HTTP public port?"}
    MKKVM --> PUBQ
    PUBQ -->|"No - default"| PRIV["Attach to vmbr1 - static 10.10.10.10 to 99 or DHCP"]
    PUBQ -->|"Yes"| PUB["Attach to vmbr0 with SPARE_PUBLIC_IP and enable guest firewall"]
    PRIV --> WEBQ{"Serves HTTP or HTTPS to the internet?"}
    WEBQ -->|"Yes"| CADDY["Add DNS A record and a Caddyfile block in CT 100"]
    WEBQ -->|"No"| INTERNAL["Internal only - reachable from other guests"]
    CADDY --> SSHQ["Admin SSH via ProxyJump through the host"]
    INTERNAL --> SSHQ
    PUB --> SSHPUB["Admin SSH directly, key-only, Fail2Ban inside guest"]
```

### Private LXC on `vmbr1` (default)
```bash
# Static IP (recommended for anything Caddy routes to)
sudo pct create 101 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst \
  --hostname app1 \
  --cores 2 --memory 2048 --swap 512 \
  --rootfs local-lvm:16 \
  --net0 name=eth0,bridge=vmbr1,ip=10.10.10.10/24,gw=10.10.10.1 \
  --nameserver 10.10.10.1 \
  --unprivileged 1 --features nesting=1 --onboot 1

# DHCP instead of static
#   --net0 name=eth0,bridge=vmbr1,ip=dhcp

sudo pct start 101
```

### Private KVM on `vmbr1`
Upload an installer ISO to `local` (Web UI: **local → ISO Images → Upload**), then:
```bash
sudo qm create 200 --name app-vm --ostype l26 \
  --cores 2 --memory 4096 --cpu host \
  --scsihw virtio-scsi-single --scsi0 local-lvm:32 \
  --net0 virtio,bridge=vmbr1 \
  --ide2 local:iso/<installer>.iso,media=cdrom \
  --boot 'order=scsi0;ide2' --onboot 1

sudo qm start 200
```
During OS installation, either accept DHCP (`10.10.10.100–250`) or configure a static IP in `10.10.10.10–99` with gateway `10.10.10.1`.

### Optional Public Guest on `vmbr0`
```bash
--net0 name=eth0,bridge=vmbr0,ip=<SPARE_PUBLIC_IP>/29,gw=<PUBLIC_GATEWAY_IP>   # LXC
--net0 virtio,bridge=vmbr0                                                    # KVM, set IP inside the guest
```
- Host `INPUT` rules do **not** protect bridged guests, so configure a firewall inside the guest (or enable the Proxmox guest firewall) and harden its SSH the same way as the host.
- Some providers only accept traffic from the server's registered MAC address. If a guest on `vmbr0` gets no connectivity, request virtual MACs from the provider or switch to a routed setup.

### Publish a Private Web App Through Caddy
1. Create a DNS `A` record, e.g. `app1.example.com` → `HOST_PUBLIC_IP`.
2. Add a site block to `/etc/caddy/Caddyfile` in CT 100:
   ```caddy
   app1.example.com {
       reverse_proxy 10.10.10.10:8080
   }
   ```
3. Validate and reload:
   ```bash
   sudo pct exec 100 -- caddy validate --config /etc/caddy/Caddyfile
   sudo pct exec 100 -- systemctl reload caddy
   ```

### Non-HTTP Ports for a Private Guest (only if required)
Prefer `ProxyJump` or a VPN for admin access. If a TCP service must be public, add a DNAT pair under `vmbr1` in `/etc/network/interfaces` using an unused host port:
```ini
post-up iptables -t nat -C PREROUTING -i vmbr0 -d <HOST_PUBLIC_IP> -p tcp --dport 25565 -j DNAT --to-destination 10.10.10.20:25565 2>/dev/null || iptables -t nat -A PREROUTING -i vmbr0 -d <HOST_PUBLIC_IP> -p tcp --dport 25565 -j DNAT --to-destination 10.10.10.20:25565
post-up iptables -C FORWARD -i vmbr0 -o vmbr1 -d 10.10.10.20 -p tcp --dport 25565 -j ACCEPT 2>/dev/null || iptables -A FORWARD -i vmbr0 -o vmbr1 -d 10.10.10.20 -p tcp --dport 25565 -j ACCEPT
```
Then run `sudo ifreload -a`.

---

## 7. Day-2 Operations & Auditing

Standardizing SSH access to private guests and keeping a repeatable audit script makes post-reboot checks and day-to-day administration fast and predictable.

### SSH to Private `10.10.10.x` VMs/LXCs via `ProxyJump`
Add to your local `~/.ssh/config`:
```sshconfig
Host pve-host
    HostName pve.example.com
    User <admin_user>

Host 10.10.10.*
    ProxyJump pve-host
```
Connect directly with:
```bash
ssh <vm_user>@10.10.10.10
```

### Run the Security & Configuration Audit
Execute [audit-proxmox.sh](./audit-proxmox.sh) remotely (before and after reboots or maintenance):
```bash
ssh <admin_user>@pve.example.com 'sudo bash -s' < ./audit-proxmox.sh
```
