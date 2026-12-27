# Proxmox VE 9 Bare-Metal Configuration

Documentation and audit tooling for a single-node **Proxmox VE 9** (Debian 13 `trixie`) bare-metal setup designed to host multiple LXC containers and KVM virtual machines behind a dual-bridge NAT network and a Caddy HTTPS reverse proxy.

## Contents

| File | Description |
| --- | --- |
| [PROXMOX_SETUP.md](./PROXMOX_SETUP.md) | Full setup guide covering server specs, architecture & network diagrams, APT (`pve-no-subscription`), `vmbr0`/`vmbr1` NAT, `dnsmasq`, Caddy (`CT 100`), security hardening, and guest provisioning. |
| [create-vm.sh](./create-vm.sh) | Ubuntu 24.04 LTS Cloud-Init KVM provisioning script supporting both **public IP** (`vmbr0`) and **private IP** (`vmbr1` static/DHCP) modes, plus `--check-ips` availability discovery. |
| [audit-proxmox.sh](./audit-proxmox.sh) | Read-only security and configuration audit script (kernel, SSH, Fail2Ban, IPv4/IPv6 firewall & NAT rules, `dnsmasq`, Caddy, Proxmox users/TFA, and pending updates). |
| [health-report.sh](./health-report.sh) | Daily host health email report script (uptime, RAM/disk/storage, SSD SMART, LXC/KVM status, Caddy, failed units, Fail2Ban, and pending updates) via `msmtp` or `sendmail`. |

## Quick Usage

Run the read-only audit remotely against your Proxmox host:

```bash
ssh <admin_user>@pve.example.com 'sudo bash -s' < ./audit-proxmox.sh
```

Check available public (`vmbr0`) and private (`vmbr1`) IPs, next free VMID, and storage:

```bash
scp ./create-vm.sh <admin_user>@pve.example.com:~/
ssh -t <admin_user>@pve.example.com 'sudo bash ~/create-vm.sh --check-ips'
```

Provision a new Ubuntu 24.04 LTS VM (public or private IP) — disables `root`, prompts for the new sudo user's password, and asks whether to enable SSH public key login:

```bash
# Public IP (vmbr0)
ssh -t <admin_user>@pve.example.com 'sudo bash ~/create-vm.sh \
  --name new-vm --network public --ip <SPARE_PUBLIC_IP> \
  --cores 2 --memory 4096 --disk 40G --user new-vm-user'

# Private IP (vmbr1, static or dhcp)
ssh -t <admin_user>@pve.example.com 'sudo bash ~/create-vm.sh \
  --name app-dev --network private --ip 10.10.10.20 \
  --cores 2 --memory 4096 --disk 40G --user new-vm-user'
```
