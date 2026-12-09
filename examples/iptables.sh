#!/usr/bin/env bash
set -euo pipefail
# Variables de configuración Red Local.
SERVER_IP="192.168.0.170"
NETWORK_CIDR="192.168.0.0/24"
NETWORK_IPV6_CIDR=""
GATEWAY_IP="192.168.0.1"
DNS_IPV4=("8.8.8.8" "8.8.4.4")
DNS_IPV6=("2001:4860:4860::8888" "2001:4860:4860::8844")
SSH_PORT=22
# Verificaciones de Privilegios
if [[ $EUID -ne 0 ]]; then
    printf 'Ejecuta este script como root: sudo bash %s\n' "$0" >&2
    exit 1
fi
for command_name in iptables ip6tables; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        printf 'Falta el comando requerido: %s\n' "$command_name" >&2
        exit 1
    fi
done
# Limpia las reglas existentes e instala reglas básicas IPv4 e IPv6.
for firewall in iptables ip6tables; do
    "$firewall" -F
    "$firewall" -Z
    "$firewall" -A INPUT -i lo -j ACCEPT
    "$firewall" -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    "$firewall" -A INPUT -m conntrack --ctstate INVALID -j DROP
    "$firewall" -A INPUT -p tcp -m multiport --dports 80,443 -j ACCEPT
    "$firewall" -A OUTPUT -o lo -j ACCEPT
    "$firewall" -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    "$firewall" -A OUTPUT -p tcp -m multiport --dports 80,443 -j ACCEPT
done
# Conexiones SSH de la red local
iptables -A INPUT -s "$NETWORK_CIDR" -d "$SERVER_IP" -p tcp --dport "$SSH_PORT" -j ACCEPT
if [[ -n "$NETWORK_IPV6_CIDR" ]]; then
    ip6tables -A INPUT -s "$NETWORK_IPV6_CIDR" -p tcp --dport "$SSH_PORT" -j ACCEPT
fi
ip6tables -A INPUT -p ipv6-icmp -j ACCEPT
ip6tables -A OUTPUT -p ipv6-icmp -j ACCEPT
iptables -A INPUT -s "$GATEWAY_IP" -p icmp -j ACCEPT
# Trafico DNS
for dns_server in "${DNS_IPV4[@]}"; do
    iptables -A OUTPUT -d "$dns_server" -p udp --dport 53 -j ACCEPT
    iptables -A OUTPUT -d "$dns_server" -p tcp --dport 53 -j ACCEPT
done
for dns_server in "${DNS_IPV6[@]}"; do
    ip6tables -A OUTPUT -d "$dns_server" -p udp --dport 53 -j ACCEPT
    ip6tables -A OUTPUT -d "$dns_server" -p tcp --dport 53 -j ACCEPT
done
# Directivas predetermimnadas
for firewall in iptables ip6tables; do
    "$firewall" -P INPUT DROP
    "$firewall" -P OUTPUT DROP
    "$firewall" -P FORWARD DROP
done
# Almacenar configuracion
mkdir -p /etc/iptables
iptables-save > /etc/iptables/rules.v4
ip6tables-save > /etc/iptables/rules.v6
if [[ -d /etc/sysconfig ]]; then
    iptables-save > /etc/sysconfig/iptables
    ip6tables-save > /etc/sysconfig/ip6tables
fi
printf 'Reglas básicas IPv4 e IPv6 aplicadas.\n'