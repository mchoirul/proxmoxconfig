#!/usr/bin/env bash
set -euo pipefail

# Daily Proxmox VE Host Health Email Report
# Configure MAIL_TO (and optionally MAIL_FROM) in /etc/default/proxmox-health-report
if [ -f /etc/default/proxmox-health-report ]; then
  # shellcheck disable=SC1091
  source /etc/default/proxmox-health-report
fi

MAIL_TO="${MAIL_TO:-}"
MAIL_FROM="${MAIL_FROM:-proxmox@$(hostname -f)}"
HOST_FQDN="$(hostname -f)"
DATE_STR="$(date '+%Y-%m-%d %H:%M %Z')"

if [ -z "$MAIL_TO" ]; then
  echo "ERROR: MAIL_TO is not set. Set MAIL_TO in /etc/default/proxmox-health-report" >&2
  exit 1
fi

FAILED_UNITS="$(systemctl --failed --no-legend --plain 2>/dev/null || true)"
UPGRADABLE_COUNT="$(apt list --upgradable 2>/dev/null | tail -n +2 | wc -l || echo 0)"
SMART_STATUS="smartctl not installed"
if command -v smartctl >/dev/null 2>&1; then
  SMART_STATUS="$(smartctl -H /dev/sda 2>/dev/null | grep -iE 'overall-health|SMART Health' || echo 'Unable to read SMART')"
fi

STATUS_TAG="OK"
if [ -n "$FAILED_UNITS" ] || echo "$SMART_STATUS" | grep -qi "FAILED"; then
  STATUS_TAG="ALERT"
fi

REPORT="$(cat <<EOF
From: ${MAIL_FROM}
To: ${MAIL_TO}
Subject: [${STATUS_TAG}] Proxmox Daily Health Report - ${HOST_FQDN} (${DATE_STR})
Content-Type: text/plain; charset=UTF-8

Proxmox VE Daily Host Health Report
Host: ${HOST_FQDN}
Date: ${DATE_STR}
Overall Status: ${STATUS_TAG}

=== 1. SYSTEM & UPTIME ===
Kernel: $(uname -r)
PVE: $(pveversion 2>/dev/null || echo "N/A")
Uptime / Load: $(uptime)

=== 2. MEMORY & SWAP ===
$(free -h)

=== 3. DISK & PROXMOX STORAGE ===
$(df -h / /boot/efi 2>/dev/null || df -h /)

$(pvesm status 2>/dev/null || true)

=== 4. SSD SMART HEALTH (/dev/sda) ===
${SMART_STATUS}

=== 5. GUESTS & REVERSE PROXY ===
-- LXC Containers --
$(pct list 2>/dev/null || echo "None")

-- KVM VMs --
$(qm list 2>/dev/null || echo "None")

-- Caddy (CT 100) --
$(pct exec 100 -- systemctl is-active caddy 2>/dev/null || echo "Unavailable")

=== 6. SECURITY & SERVICES ===
-- Failed Systemd Units --
${FAILED_UNITS:-None}

-- Fail2Ban (sshd) --
$(fail2ban-client status sshd 2>/dev/null || echo "Fail2Ban sshd jail not active")

-- Pending APT Updates --
${UPGRADABLE_COUNT} package(s) upgradable
EOF
)"

if command -v msmtp >/dev/null 2>&1 && [ -f /etc/msmtprc ]; then
  printf '%s\n' "$REPORT" | msmtp -t
elif command -v sendmail >/dev/null 2>&1; then
  printf '%s\n' "$REPORT" | sendmail -t
else
  echo "ERROR: Neither msmtp (/etc/msmtprc) nor sendmail is configured." >&2
  exit 1
fi
