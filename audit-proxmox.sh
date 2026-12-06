#!/usr/bin/env bash
set -euo pipefail

echo "=== 1. KERNEL & PVE ==="
uname -r
pveversion

echo "=== 2. SSH CONFIG ==="
sshd -T | grep -E "^(port|permitrootlogin|passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication) "

echo "=== 3. FAIL2BAN ==="
systemctl is-active fail2ban || true
fail2ban-client status sshd 2>/dev/null || echo "fail2ban sshd jail not active"

echo "=== 4. FIREWALL & NAT (IPV4 + IPV6) ==="
echo "-- iptables INPUT --"
iptables -L INPUT -n -v --line-numbers
echo "-- ip6tables INPUT --"
ip6tables -L INPUT -n -v --line-numbers
echo "-- iptables NAT PREROUTING --"
iptables -t nat -L PREROUTING -n -v --line-numbers
echo "-- iptables NAT POSTROUTING --"
iptables -t nat -L POSTROUTING -n -v --line-numbers

echo "=== 5. PERSISTENCE CHECK (/etc/network/interfaces) ==="
grep -E "8006|111|3128|MASQUERADE|DNAT" /etc/network/interfaces || echo "WARNING: No persistent firewall/NAT rules found"

echo "=== 6. INTERFACES & DNSMASQ ==="
ip -br addr show vmbr0
ip -br addr show vmbr1
ss -ulnp | grep dnsmasq || echo "WARNING: dnsmasq not listening"

echo "=== 7. CADDY PROXY (CT 100) ==="
pct status 100 || true
pct exec 100 -- systemctl is-active caddy || true

echo "=== 8. PROXMOX USERS & TFA ==="
pveum user list
grep -c "" /etc/pve/priv/tfa.cfg 2>/dev/null | xargs -I{} echo "TFA entries: {}" || echo "No tfa.cfg entries"

echo "=== 9. LISTENING PORTS ==="
ss -tlnp

echo "=== 10. PENDING UPDATES ==="
apt list --upgradable 2>/dev/null
