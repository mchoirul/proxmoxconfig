# Proxmox VE 9 Bare-Metal Configuration

Documentation and audit tooling for a single-node **Proxmox VE 9** (Debian 13 `trixie`) bare-metal setup designed to host multiple LXC containers and KVM virtual machines behind a dual-bridge NAT network and a Caddy HTTPS reverse proxy.

## Contents

| File | Description |
| --- | --- |
| [PROXMOX_SETUP.md](./PROXMOX_SETUP.md) | Full setup guide covering server specs, architecture & network diagrams, APT (`pve-no-subscription`), `vmbr0`/`vmbr1` NAT, `dnsmasq`, Caddy (`CT 100`), security hardening, and guest provisioning. |
| [audit-proxmox.sh](./audit-proxmox.sh) | Read-only security and configuration audit script (kernel, SSH, Fail2Ban, IPv4/IPv6 firewall & NAT rules, `dnsmasq`, Caddy, Proxmox users/TFA, and pending updates). |
| [health-report.sh](./health-report.sh) | Daily host health email report script (uptime, RAM/disk/storage, SSD SMART, LXC/KVM status, Caddy, failed units, Fail2Ban, and pending updates) via `msmtp` or `sendmail`. |

## Quick Usage

Run the read-only audit remotely against your Proxmox host:

```bash
ssh <admin_user>@pve.example.com 'sudo bash -s' < ./audit-proxmox.sh
```
