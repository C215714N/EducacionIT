#!/usr/bin/env bash
set -euo pipefail
# Busca la lista de sitios permitidos
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SITES_FILE=${SITES_FILE:-/etc/iptables/sites.txt}
if [[ ! -r "$SITES_FILE" ]]; then
    SITES_FILE="$SCRIPT_DIR/sites.txt"
fi
if [[ ! -r "$SITES_FILE" ]]; then
    printf 'No se puede leer la lista de sitios: %s\n' "$SITES_FILE" >&2
    exit 1
fi
# Verifica que las Herramientas esten instaladas
for command_name in iptables ip6tables getent; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        printf 'Falta el comando requerido: %s\n' "$command_name" >&2
        exit 1
    fi
done
# Ejecuta iptables con privilegios
run_privileged() {
    if [[ $EUID -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}
# Utiliza servidores DNS de la configuracion local.
if [[ -z "${DNS_SERVERS:-}" ]]; then
    DNS_SERVERS=$(awk '$1 == "nameserver" { printf "%s%s", separator, $2; separator = "," } END { if (separator != "") print "" }' /etc/resolv.conf)
fi
if [[ -z "$DNS_SERVERS" ]]; then
    printf 'No se encontraron resolvers en /etc/resolv.conf; define DNS_SERVERS.\n' >&2
    exit 1
fi

# Guarda por separado las IP encontradas para generar reglas en cada familia.
declare -A IPV4_ADDRESSES=()
declare -A IPV6_ADDRESSES=()

# Lee sitios.txt: ignora comentarios/vacios, valida nombres y resuelve IPv4 e IPv6.
while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%%#*}
    if [[ "$line" =~ ^[[:space:]]*([^[:space:]]+)[[:space:]]*$ ]]; then
        site=${BASH_REMATCH[1]}
    else
        continue
    fi
    if [[ ! "$site" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || [[ "$site" == *..* ]]; then
        printf 'Nombre de sitio inválido en %s: %s\n' "$SITES_FILE" "$site" >&2
        exit 1
    fi
    resolved_any=false
    for family in 4 6; do
        if addresses=$(getent "ahostsv${family}" "$site" | awk '{ print $1 }' | sort -u) && [[ -n "$addresses" ]]; then
            resolved_any=true
            while IFS= read -r address; do
                if [[ "$family" == 4 ]]; then
                    IPV4_ADDRESSES["$address"]=1
                else
                    IPV6_ADDRESSES["$address"]=1
                fi
            done <<< "$addresses"
        fi
    done
    if [[ "$resolved_any" == false ]]; then
        printf 'Aviso: no se pudo resolver %s; no se agregaron reglas para ese sitio.\n' "$site" >&2
    fi
done < "$SITES_FILE"

# Valida la lista de servidores DNS antes de usarla como destino en las reglas.
IFS=',' read -r -a DNS_SERVER_LIST <<< "$DNS_SERVERS"
for dns_server in "${DNS_SERVER_LIST[@]}"; do
    if [[ ! "$dns_server" =~ ^[0-9A-Fa-f:.]+$ ]]; then
        printf 'Dirección de DNS inválida en DNS_SERVERS: %s\n' "$dns_server" >&2
        exit 1
    fi
done

# Evita aceptar un puerto SSH fuera del rango valido.
SSH_PORT=${SSH_PORT:-22}
if [[ ! "$SSH_PORT" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
    printf 'Puerto SSH inválido: %s\n' "$SSH_PORT" >&2
    exit 1
fi

# Resuelve y valida todo antes de reemplazar las reglas actuales para reducir el riesgo
# de dejar el firewall vacio si la lista tiene errores.
run_privileged iptables -F
run_privileged iptables -Z
run_privileged ip6tables -F
run_privileged ip6tables -Z

# Acepta loopback y conexiones existentes; abre SSH y los puertos web entrantes.
for firewall in iptables ip6tables; do
    run_privileged "$firewall" -A INPUT -i lo -j ACCEPT
    run_privileged "$firewall" -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    run_privileged "$firewall" -A INPUT -m conntrack --ctstate INVALID -j DROP
    run_privileged "$firewall" -A INPUT -p tcp --dport "$SSH_PORT" -j ACCEPT
    run_privileged "$firewall" -A INPUT -p tcp -m multiport --dports 80,443 -j ACCEPT
done

# ICMP facilita diagnostico IPv4; ICMPv6 tambien es necesario para funciones basicas de IPv6.
run_privileged iptables -A INPUT -p icmp -j ACCEPT
run_privileged ip6tables -A INPUT -p ipv6-icmp -j ACCEPT
run_privileged ip6tables -A OUTPUT -p ipv6-icmp -j ACCEPT

# Permite consultas DNS unicamente a los servidores configurados.
for dns_server in "${DNS_SERVER_LIST[@]}"; do
    if [[ "$dns_server" == *:* ]]; then
        firewall=ip6tables
    else
        firewall=iptables
    fi
    run_privileged "$firewall" -A OUTPUT -d "$dns_server" -p udp --dport 53 -j ACCEPT
    run_privileged "$firewall" -A OUTPUT -d "$dns_server" -p tcp --dport 53 -j ACCEPT
done

# Permite HTTP/HTTPS saliente solo hacia las IP que se resolvieron desde sites.txt.
for address in "${!IPV4_ADDRESSES[@]}"; do
    run_privileged iptables -A OUTPUT -d "$address" -p tcp -m multiport --dports 80,443 -j ACCEPT
done
for address in "${!IPV6_ADDRESSES[@]}"; do
    run_privileged ip6tables -A OUTPUT -d "$address" -p tcp -m multiport --dports 80,443 -j ACCEPT
done

# Abre DNS entrante solo si el servidor va a prestar ese servicio.
if [[ "${ALLOW_DNS_INBOUND:-no}" == yes ]]; then
    for firewall in iptables ip6tables; do
        run_privileged "$firewall" -A INPUT -p udp --dport 53 -j ACCEPT
        run_privileged "$firewall" -A INPUT -p tcp --dport 53 -j ACCEPT
    done
fi

# Permite salida local y respuestas de conexiones iniciadas; bloquea trafico invalido.
# Las politicas DROP finales restringen todo lo que no haya sido aceptado antes.
for firewall in iptables ip6tables; do
    run_privileged "$firewall" -A OUTPUT -o lo -j ACCEPT
    run_privileged "$firewall" -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    run_privileged "$firewall" -A OUTPUT -m conntrack --ctstate INVALID -j DROP
    run_privileged "$firewall" -P INPUT DROP
    run_privileged "$firewall" -P OUTPUT DROP
    run_privileged "$firewall" -P FORWARD DROP
done

# Guarda las reglas para los gestores de persistencia habituales de Debian y Red Hat.
run_privileged mkdir -p /etc/iptables
run_privileged sh -c 'iptables-save > /etc/iptables/rules.v4'
run_privileged sh -c 'ip6tables-save > /etc/iptables/rules.v6'
if [[ -d /etc/sysconfig ]]; then
    run_privileged sh -c 'iptables-save > /etc/sysconfig/iptables'
    run_privileged sh -c 'ip6tables-save > /etc/sysconfig/ip6tables'
fi

# Informa cuantas direcciones de repositorios quedaron autorizadas.
printf 'Reglas aplicadas. Sitios IPv4: %d; sitios IPv6: %d.\n' \
    "${#IPV4_ADDRESSES[@]}" "${#IPV6_ADDRESSES[@]}"
