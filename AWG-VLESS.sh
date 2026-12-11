#!/usr/bin/env bash

set -Eeuo pipefail

# ==================================================
# VPN MANAGER
# AmneziaWG 3.1 + Xray VLESS XHTTP TLS + DNS
# ==================================================

VERSION="0.3.0"
BASE_DIR="/opt/vpn-manager"
DATA_DIR="$BASE_DIR/data"
BACKUP_DIR="$DATA_DIR/backups"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DNS_LIST_SOURCE="$SCRIPT_DIR/blocked-domains.conf"
DNS_LIST_URL="https://github.com/lib4u/amnezia-tunneling-ru/releases/download/latest/amnezia.json"

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

log() {
    echo -e "${GREEN}[+]${NC} $*"
}

warn() {
    echo -e "${YELLOW}[!]${NC} $*" >&2
}

error() {
    echo -e "${RED}[-]${NC} $*" >&2
}

die() {
    error "$*"
    exit 1
}

check_root() {
    [[ $EUID -eq 0 ]] || die "Я тебе че без рута делать буду?"
}

check_os() {
    local os_id

    [[ -f /etc/os-release ]] || die "Не удалось определить ОС."

    os_id="$(
        . /etc/os-release
        printf '%s' "$ID"
    )"

    [[ "$os_id" == "ubuntu" || "$os_id" == "debian" ]] \
        || die "Поддерживаются только Ubuntu и Debian."
}

init_directories() {
    mkdir -p \
        "$DATA_DIR/awg/clients" \
        "$DATA_DIR/xray/clients" \
        "$DATA_DIR/dns" \
        "$BACKUP_DIR"

    chmod 700 "$BASE_DIR" "$DATA_DIR" "$BACKUP_DIR"
}

# ==================================================
# DEPENDENCIES
# У каждого компонента собственные зависимости
# ==================================================

install_awg_dependencies() {
    log "Установка зависимостей AWG..."

    export DEBIAN_FRONTEND=noninteractive

    apt-get update

    apt-get install -y \
        software-properties-common \
        python3-launchpadlib \
        gnupg2 \
        ca-certificates \
        iproute2 \
        iptables \
        python3 \
        qrencode \
        linux-headers-"$(uname -r)" \
        linux-headers-generic 

    log "Зависимости AWG установлены."
}

install_xray_dependencies() {
    log "Установка зависимостей Xray..."

    apt-get update

    apt-get install -y \
        curl \
        unzip \
        nginx \
        certbot \
        python3-certbot-nginx

    log "Зависимости Xray установлены."
}

install_dns_dependencies() {
    log "Установка зависимостей DNS..."

    apt-get update

    # На Ubuntu сервис dnsmasq может не подняться из-за systemd-resolved.
    # Это не ошибка установки: конфигурацию и запуск настраиваем ниже.
    apt-get install -y curl dnsmasq python3 || \
        warn "Пакет dnsmasq сообщил об ошибке запуска, продолжаем настройку."

    command -v dnsmasq >/dev/null || \
        die "Не удалось установить dnsmasq."

    log "Зависимости DNS установлены."
}

# ==================================================
# AWG SETTINGS
# ==================================================

AWG_INTERFACE="awg0"
AWG_CONFIG="/etc/amnezia/amneziawg/awg0.conf"
AWG_SETTINGS="$DATA_DIR/awg/server.env"
AWG_CLIENTS_DIR="$DATA_DIR/awg/clients"
AWG_ENDPOINT_FILE="$DATA_DIR/awg/endpoint"

detect_wan_interface() {
    local iface

    iface="$(
        ip -4 route get 1.1.1.1 2>/dev/null |
        awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}'
    )"

    if [[ -z "$iface" ]]; then
        iface="$(
            ip -4 route show default |
            awk 'NR==1 {print $5}'
        )"
    fi

    echo "$iface"
}

valid_ipv4_cidr() {
    python3 - "$1" <<'PY'
import ipaddress
import sys

try:
    ipaddress.IPv4Network(sys.argv[1], strict=True)
except ValueError:
    sys.exit(1)
PY
}

valid_awg_address() {
    python3 - "$1" "$2" <<'PY'
import ipaddress
import sys

try:
    address = ipaddress.IPv4Interface(sys.argv[1])
    network = ipaddress.IPv4Network(sys.argv[2], strict=True)

    if address.network != network:
        sys.exit(1)

    if address.ip in (network.network_address, network.broadcast_address):
        sys.exit(1)

except ValueError:
    sys.exit(1)
PY
}

save_awg_settings() {
    umask 077

    cat > "$AWG_SETTINGS" <<EOF
AWG_WAN_IF=$(printf '%q' "$AWG_WAN_IF")
AWG_PORT=$(printf '%q' "$AWG_PORT")
AWG_SUBNET=$(printf '%q' "$AWG_SUBNET")
AWG_SERVER_ADDRESS=$(printf '%q' "$AWG_SERVER_ADDRESS")
EOF

    chmod 600 "$AWG_SETTINGS"
}

configure_awg_settings() {
    local detected
    local answer

    log "Настройка параметров AWG..."

    # Если настройки уже существуют, загружаем их
    if [[ -f "$AWG_SETTINGS" ]]; then
        source "$AWG_SETTINGS"

        log "Найдены сохранённые настройки AWG."

        return 0
    fi

    # Не перезаписываем неизвестную существующую конфигурацию
    [[ ! -f "$AWG_CONFIG" ]] || \
        die "Найден существующий AWG-конфиг без базы настроек. Отмена."

    # WAN-интерфейс
    detected="$(detect_wan_interface)"

    [[ -n "$detected" ]] || \
        die "Не удалось автоматически определить внешний интерфейс."

    echo
    log "Обнаружен внешний интерфейс: $detected"

    read -r -p "Использовать его? [Y/n]: " answer

    if [[ "$answer" =~ ^[Nn]$ ]]; then
        while true; do
            read -r -p "Введите имя внешнего интерфейса: " AWG_WAN_IF

            if [[ "$AWG_WAN_IF" =~ ^[a-zA-Z0-9_.-]+$ ]] &&
               ip link show dev "$AWG_WAN_IF" &>/dev/null; then
                break
            fi

            warn "Такого интерфейса нет."
        done
    else
        AWG_WAN_IF="$detected"
    fi

    # UDP-порт
    while true; do
        read -r -p "UDP-порт [51820]: " AWG_PORT
        AWG_PORT="${AWG_PORT:-51820}"

        if [[ "$AWG_PORT" =~ ^[0-9]+$ ]] &&
           (( AWG_PORT >= 1 && AWG_PORT <= 65535 )); then
            break
        fi

        warn "Некорректный порт."
    done

    # VPN-подсеть
    while true; do
        read -r -p "VPN-подсеть [10.8.0.0/24]: " AWG_SUBNET
        AWG_SUBNET="${AWG_SUBNET:-10.8.0.0/24}"

        if valid_ipv4_cidr "$AWG_SUBNET"; then
            break
        fi

        warn "Некорректная подсеть IPv4."
    done

    # Адрес сервера
    while true; do
        read -r -p "Адрес сервера [10.8.0.1/24]: " AWG_SERVER_ADDRESS
        AWG_SERVER_ADDRESS="${AWG_SERVER_ADDRESS:-10.8.0.1/24}"

        if valid_awg_address "$AWG_SERVER_ADDRESS" "$AWG_SUBNET"; then
            break
        fi

        warn "Адрес должен находиться внутри выбранной подсети."
    done

    save_awg_settings

    echo
    log "Параметры AWG сохранены."
}

# ==================================================
# NETWORK CONFIGURATION
# ==================================================

configure_ip_forwarding() {
    log "Включаем IPv4 forwarding..."

    cat > /etc/sysctl.d/99-vpn-manager-awg.conf <<EOF
net.ipv4.ip_forward=1
EOF

    sysctl --system >/dev/null

    [[ "$(sysctl -n net.ipv4.ip_forward)" == "1" ]] || \
        die "Не удалось включить IP forwarding."

    log "IPv4 forwarding включён."
}

configure_awg_firewall() {
    log "Настраиваем firewall для AWG..."

    local network="$AWG_SUBNET"
    local wan="$AWG_WAN_IF"
    local port="$AWG_PORT"

    # Разрешаем входящий UDP-порт, если используется UFW
    if command -v ufw >/dev/null &&
       ufw status | grep -q "Status: active"; then

        if ! ufw status | grep -Eq \
            "^[[:space:]]*${port}/udp([[:space:]]|$)"; then
            ufw allow "${port}/udp" comment 'VPN Manager AWG'
        fi
    fi

    # Правила будут добавляться при запуске awg0
    # и удаляться при остановке awg0.

    AWG_POST_UP=(
        "iptables -C FORWARD -i %i -o $wan -s $network -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i %i -o $wan -s $network -j ACCEPT"
        "iptables -C FORWARD -i $wan -o %i -d $network -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i $wan -o %i -d $network -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
        "iptables -t nat -C POSTROUTING -s $network -o $wan -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s $network -o $wan -j MASQUERADE"
    )

    AWG_POST_DOWN=(
        "iptables -D FORWARD -i %i -o $wan -s $network -j ACCEPT 2>/dev/null || true"
        "iptables -D FORWARD -i $wan -o %i -d $network -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true"
        "iptables -t nat -D POSTROUTING -s $network -o $wan -j MASQUERADE 2>/dev/null || true"
    )

    log "Правила firewall подготовлены."
}

# ==================================================
# DNS FILTER SETTINGS
# ==================================================

DNSMASQ_MAIN_CONFIG="/etc/dnsmasq.d/vpn-manager.conf"
DNSMASQ_BLOCKLIST_CONFIG="/etc/dnsmasq.d/vpn-manager-blocklist.conf"
DNS_DOMAINS_FILE="$DATA_DIR/dns/domains.list"
DNS_REDIRECT_HELPER="/usr/local/sbin/vpn-manager-dns-redirect"
DNS_REDIRECT_UNIT="/etc/systemd/system/vpn-manager-dns-redirect.service"

load_awg_runtime_settings() {
    if [[ -f "$AWG_SETTINGS" ]]; then
        source "$AWG_SETTINGS"
    else
        AWG_SUBNET="10.8.0.0/24"
        AWG_SERVER_ADDRESS="10.8.0.1/24"
        AWG_PORT="51820"

        warn "Настройки AWG не найдены, используем значения по умолчанию."
    fi
}

download_domain_list() {
    local output="$1"
    local json_file domains_file

    mkdir -p "$DATA_DIR/dns"
    chmod 700 "$DATA_DIR/dns"

    json_file="$(mktemp "$DATA_DIR/dns/amnezia.XXXXXX.json")"
    domains_file="$(mktemp "$DATA_DIR/dns/amnezia.XXXXXX.txt")"

    log "Скачиваем список доменов: $DNS_LIST_URL"

    if ! curl -fLsS --retry 2 --connect-timeout 10 \
        -o "$json_file" "$DNS_LIST_URL"; then
        rm -f "$json_file" "$domains_file"
        return 1
    fi

    if ! python3 - "$json_file" > "$domains_file" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    entries = json.load(handle)

domains = set()

for entry in entries:
    hostname = str(entry.get("hostname", "")).strip().lower()

    if not hostname or hostname.endswith(".arpa") or "." not in hostname:
        continue

    domains.add(hostname)

for domain in sorted(domains):
    print(domain)
PY
    then
        rm -f "$json_file" "$domains_file"
        return 1
    fi

    rm -f "$json_file"

    if [[ ! -s "$domains_file" ]]; then
        rm -f "$domains_file"
        return 1
    fi

    mv "$domains_file" "$output"
}

import_domain_list() {
    local source="${1:-$DNS_LIST_SOURCE}"

    [[ -f "$source" ]] || \
        die "Не найден список доменов: $source"

    log "Загружаем список доменов из $source"

    mkdir -p "$DATA_DIR/dns"
    chmod 700 "$DATA_DIR/dns"

    # Поддерживаем формат dnsmasq (address=/домен/#, server=/домен/...)
    # и обычный список по одному домену в строке.
    awk '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*$/ { next }

        /^[[:space:]]*address=\// {
            line = $0
            sub(/^[[:space:]]*address=\//, "", line)
            sub(/\/.*$/, "", line)
            print tolower(line)
            next
        }

        /^[[:space:]]*server=\// {
            line = $0
            sub(/^[[:space:]]*server=\//, "", line)
            sub(/\/.*$/, "", line)
            print tolower(line)
            next
        }

        { print tolower($1) }
    ' "$source" |
        tr -d '\r' |
        grep -E '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$' |
        awk '!seen[$0]++' > "$DNS_DOMAINS_FILE"

    local count
    count="$(wc -l < "$DNS_DOMAINS_FILE" | tr -d '[:space:]')"

    [[ "$count" -gt 0 ]] || \
        die "В списке не найдено ни одного корректного домена."

    chmod 600 "$DNS_DOMAINS_FILE"

    log "Доменов загружено: $count"
}

generate_dns_blocklist() {
    local domain

    log "Генерируем блоклист dnsmasq..."

    {
        printf '# Сгенерировано VPN Manager. Не редактировать вручную.\n'

        while IFS= read -r domain; do
            [[ -n "$domain" ]] || continue
            printf 'address=/%s/#\n' "$domain"
        done < "$DNS_DOMAINS_FILE"
    } > "$DNSMASQ_BLOCKLIST_CONFIG"

    chmod 644 "$DNSMASQ_BLOCKLIST_CONFIG"

    log "Блоклист создан: $DNSMASQ_BLOCKLIST_CONFIG"
}

configure_dnsmasq() {
    log "Настраиваем dnsmasq..."

    mkdir -p /etc/dnsmasq.d

    cat > "$DNSMASQ_MAIN_CONFIG" <<'EOF'
# VPN Manager DNS filter
# Слушаем только VPN-интерфейс; сервер пользуется своим DNS напрямую.
interface=awg0
bind-dynamic

domain-needed
bogus-priv
cache-size=1000
EOF

    # systemd-resolved отдаёт свой stub на 127.0.0.53, но dnsmasq
    # обращается к нему с адреса awg0 и получает REFUSED. Берём реальные
    # upstream-серверы из его служебного resolv.conf.
    if [[ -f /run/systemd/resolve/resolv.conf ]]; then
        printf 'resolv-file=/run/systemd/resolve/resolv.conf\n' \
            >> "$DNSMASQ_MAIN_CONFIG"
    fi

    chmod 644 "$DNSMASQ_MAIN_CONFIG"

    dnsmasq --test || \
        die "Проверка конфигурации dnsmasq не прошла."

    systemctl enable dnsmasq >/dev/null 2>&1 || true
    systemctl restart dnsmasq || \
        die "Не удалось запустить dnsmasq."

    systemctl is-active --quiet dnsmasq || \
        die "Служба dnsmasq не запущена."

    log "dnsmasq запущен."
}

configure_dns_redirect() {
    local network="$AWG_SUBNET"
    local server_ip="${AWG_SERVER_ADDRESS%%/*}"

    # Заставляем клиентов AWG использовать DNS сервера,
    # иначе блокировка по доменам обходится сменой DNS в один клик.
    log "Настраиваем перенаправление DNS-запросов клиентов AWG..."

    install -d -m 755 /usr/local/sbin

    cat > "$DNS_REDIRECT_HELPER" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail

NETWORK="$network"
DNS_SERVER="$server_ip"

add_rule() {
    local table="\$1"
    local chain="\$2"
    shift 2

    iptables -t "\$table" -C "\$chain" "\$@" 2>/dev/null ||
        iptables -t "\$table" -I "\$chain" 1 "\$@"
}

del_rule() {
    local table="\$1"
    local chain="\$2"
    shift 2

    iptables -t "\$table" -D "\$chain" "\$@" 2>/dev/null || true
}

case "\${1:-}" in
    up)
        add_rule nat PREROUTING -s "\$NETWORK" -p udp --dport 53 \
            -j DNAT --to-destination "\$DNS_SERVER:53"
        add_rule nat PREROUTING -s "\$NETWORK" -p tcp --dport 53 \
            -j DNAT --to-destination "\$DNS_SERVER:53"
        ;;
    down)
        del_rule nat PREROUTING -s "\$NETWORK" -p udp --dport 53 \
            -j DNAT --to-destination "\$DNS_SERVER:53"
        del_rule nat PREROUTING -s "\$NETWORK" -p tcp --dport 53 \
            -j DNAT --to-destination "\$DNS_SERVER:53"
        ;;
    *)
        echo "Использование: \$0 {up|down}" >&2
        exit 2
        ;;
esac
EOF

    chmod 700 "$DNS_REDIRECT_HELPER"

    cat > "$DNS_REDIRECT_UNIT" <<EOF
[Unit]
Description=VPN Manager DNS redirect for AWG clients
After=network-online.target awg-quick@awg0.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$DNS_REDIRECT_HELPER up
ExecStop=$DNS_REDIRECT_HELPER down

[Install]
WantedBy=multi-user.target
EOF

    chmod 644 "$DNS_REDIRECT_UNIT"

    systemctl daemon-reload
    systemctl enable vpn-manager-dns-redirect.service >/dev/null 2>&1 || true
    systemctl restart vpn-manager-dns-redirect.service || \
        die "Не удалось применить перенаправление DNS."

    log "DNS-запросы клиентов AWG перенаправлены на $server_ip:53."
}

# ==================================================
# SERVER CONFIGURATION
# ==================================================

generate_awg_server_keys() {
    local private_key="$DATA_DIR/awg/server_private.key"
    local public_key="$DATA_DIR/awg/server_public.key"
    local header_protection_key="$DATA_DIR/awg/header_protection.key"

    mkdir -p "$DATA_DIR/awg"
    chmod 700 "$DATA_DIR/awg"

    if [[ ! -s "$private_key" ]]; then
        log "Генерируем ключи сервера..."

        umask 077
        awg genkey > "$private_key"
        chmod 600 "$private_key"
    fi

    if [[ ! -s "$header_protection_key" ]]; then

        umask 077
        awg genkey > "$header_protection_key"
        chmod 600 "$header_protection_key"
    fi

    awg pubkey < "$private_key" > "$public_key"
    chmod 600 "$public_key"

    log "Ключи сервера готовы."
}

emit_awg_obfuscation() {
    local header_protection_key="$1"

    cat <<EOF
# AmneziaWG 3.1
Jc = 9
Jmin = 62
Jmax = 176
S1 = 34
S2 = 34
S3 = 34
S4 = 34
H1 = 1
H2 = 2
H3 = 3
H4 = 4
I2 = <b 0x6d15e477d74415a6c98fec9a817d3a740a928f86b27d8e14af659d17cf0d29906530a2dd><r 16>
I3 = <t><rc 36><rd 4>
I4 = <r 85>
I5 = <t><b 0xdb4fb5d754ebec94497b9a75b5331cc34281c46ebb><r 20>
I1 = <r 2><b 0x858000010001000000001b><rc 27><b 0x0463646e730669636c6f756403636f6d0000010001c00c00010001000003840004bd408b06>
RandomTrailers = on
DisableCookies = on
HeaderProtectionKey = $header_protection_key
ContentPaddingAddition = 22-47
RekeyAfterTime = 116-132
RekeyTimeout = 5-6
RejectAfterTime = 190-238
KeepaliveTimeout = 9-11
MaxHandshakeAttempts = 17-21
EOF
}

generate_awg_server_config() {
    log "Создаём конфигурацию AWG..."

    mkdir -p "$(dirname "$AWG_CONFIG")"
    chmod 700 "$(dirname "$AWG_CONFIG")"

    local private_key
    private_key="$(cat "$DATA_DIR/awg/server_private.key")"
    local header_protection_key
    header_protection_key="$(cat "$DATA_DIR/awg/header_protection.key")"

    {
        cat <<EOF
[Interface]
Address = $AWG_SERVER_ADDRESS
ListenPort = $AWG_PORT
PrivateKey = $private_key

EOF

        emit_awg_obfuscation "$header_protection_key"

        local rule

        for rule in "${AWG_POST_UP[@]}"; do
            printf 'PostUp = %s\n' "$rule"
        done

        for rule in "${AWG_POST_DOWN[@]}"; do
            printf 'PostDown = %s\n' "$rule"
        done

        # Клиентские Peer'ы
        local client_dir name client_public client_preshared client_address

        for client_dir in "$AWG_CLIENTS_DIR"/*; do
            [[ -d "$client_dir" ]] || continue

            name="$(basename "$client_dir")"
            client_public="$client_dir/public.key"
            client_preshared="$client_dir/preshared.key"
            client_address="$client_dir/address"

            [[ -s "$client_public" ]] || continue
            [[ -s "$client_preshared" ]] || continue
            [[ -s "$client_address" ]] || continue

            cat <<EOF

[Peer]
# $name
PublicKey = $(cat "$client_public")
PresharedKey = $(cat "$client_preshared")
AllowedIPs = $(cat "$client_address")/32
EOF
        done

    } > "$AWG_CONFIG"

    chmod 600 "$AWG_CONFIG"

    log "Конфигурация создана: $AWG_CONFIG"
}


# ==================================================
# AWG CLIENT MANAGEMENT
# ==================================================

client_dir_for() {
    printf '%s/%s' "$AWG_CLIENTS_DIR" "$1"
}

validate_client_name() {
    local name="$1"

    [[ -n "$name" ]] || \
        die "Укажите имя пользователя."

    [[ "$name" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || \
        die "Имя может содержать только латиницу, цифры, _ и - (до 32 символов)."
}

require_awg_server() {
    command -v awg >/dev/null || \
        die "Не найден awg. Сначала выполните: install awg"

    [[ -f "$AWG_SETTINGS" ]] || \
        die "Настройки AWG не найдены. Сначала выполните: install awg"

    [[ -s "$DATA_DIR/awg/server_private.key" ]] || \
        die "Ключи сервера не найдены. Сначала выполните: install awg"

    load_awg_runtime_settings

    mkdir -p "$AWG_CLIENTS_DIR"
    chmod 700 "$AWG_CLIENTS_DIR"
}

ensure_qrencode() {
    if ! command -v qrencode >/dev/null; then
        log "Устанавливаем qrencode..."

        apt-get update >/dev/null 2>&1 || true
        apt-get install -y qrencode || \
            die "Не удалось установить qrencode."
    fi
}

resolve_awg_endpoint() {
    if [[ -s "$AWG_ENDPOINT_FILE" ]]; then
        AWG_ENDPOINT="$(tr -d '[:space:]' < "$AWG_ENDPOINT_FILE")"
        return 0
    fi

    if [[ -n "${AWG_ENDPOINT:-}" ]]; then
        printf '%s\n' "$AWG_ENDPOINT" > "$AWG_ENDPOINT_FILE"
        chmod 600 "$AWG_ENDPOINT_FILE"
        return 0
    fi

    local detected=""
    local answer=""

    if command -v curl >/dev/null; then
        detected="$(
            curl -4 -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true
        )"
    fi

    if [[ -n "$detected" ]]; then
        echo
        log "Похоже, публичный адрес сервера: $detected"
        read -r -p "Адрес для клиентов [$detected]: " answer
        AWG_ENDPOINT="${answer:-$detected}"
    else
        while true; do
            read -r -p "Введите публичный IP или домен сервера: " answer

            if [[ "$answer" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
                AWG_ENDPOINT="$answer"
                break
            fi

            warn "Некорректный адрес."
        done
    fi

    [[ "$AWG_ENDPOINT" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || \
        die "Некорректный адрес сервера: $AWG_ENDPOINT"

    printf '%s\n' "$AWG_ENDPOINT" > "$AWG_ENDPOINT_FILE"
    chmod 600 "$AWG_ENDPOINT_FILE"

    log "Адрес сервера сохранён: $AWG_ENDPOINT"
}

allocate_client_address() {
    python3 - "$AWG_SUBNET" "$AWG_SERVER_ADDRESS" "$AWG_CLIENTS_DIR" <<'PY'
import ipaddress
import os
import sys

try:
    subnet = ipaddress.ip_network(sys.argv[1], strict=False)
    server = ipaddress.ip_interface(sys.argv[2]).ip
except ValueError:
    sys.exit(1)

used = {server}

for name in os.listdir(sys.argv[3]):
    path = os.path.join(sys.argv[3], name, "address")

    try:
        with open(path, encoding="utf-8") as handle:
            used.add(ipaddress.ip_address(handle.read().strip()))
    except (OSError, ValueError):
        continue

for host in subnet.hosts():
    if host not in used:
        print(host)
        sys.exit(0)

sys.exit(1)
PY
}

generate_client_config() {
    local name="$1"
    local dir="$2"
    local address="$3"

    local private_key
    private_key="$(cat "$dir/private.key")"
    local preshared_key
    preshared_key="$(cat "$dir/preshared.key")"
    local server_public_key
    server_public_key="$(cat "$DATA_DIR/awg/server_public.key")"
    local header_protection_key
    header_protection_key="$(cat "$DATA_DIR/awg/header_protection.key")"

    local dns="${AWG_SERVER_ADDRESS%%/*}"
    local endpoint="$AWG_ENDPOINT:$AWG_PORT"

    {
        cat <<EOF
[Interface]
Address = $address/32
PrivateKey = $private_key
DNS = $dns

EOF

        emit_awg_obfuscation "$header_protection_key"

        cat <<EOF

[Peer]
# $name
PublicKey = $server_public_key
PresharedKey = $preshared_key
Endpoint = $endpoint
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
    } > "$dir/client.conf"

    chmod 600 "$dir/client.conf"
}

refresh_awg_server() {
    configure_awg_firewall
    generate_awg_server_config

    if systemctl is-active --quiet awg-quick@awg0; then
        systemctl restart awg-quick@awg0 || \
            die "Не удалось перезапустить AWG с новым конфигом."
    else
        warn "Служба awg-quick@awg0 не запущена: конфиг обновлён, но не применён."
    fi
}

client_conf_path() {
    local name="$1"

    validate_client_name "$name"

    local dir
    dir="$(client_dir_for "$name")"

    [[ -d "$dir" ]] || die "Пользователь не найден: $name"
    [[ -s "$dir/client.conf" ]] || die "У пользователя нет client.conf: $name"

    printf '%s' "$dir/client.conf"
}

add_awg_client() {
    local name="${1:-}"

    validate_client_name "$name"
    require_awg_server
    resolve_awg_endpoint

    local dir
    dir="$(client_dir_for "$name")"

    [[ ! -e "$dir" ]] || die "Пользователь уже существует: $name"

    local address
    address="$(allocate_client_address)" || \
        die "В подсети $AWG_SUBNET нет свободных адресов."

    log "Добавляем пользователя $name ($address)..."

    umask 077
    mkdir -p "$dir"
    chmod 700 "$dir"

    awg genkey > "$dir/private.key"
    awg pubkey < "$dir/private.key" > "$dir/public.key"
    awg genpsk > "$dir/preshared.key"
    printf '%s\n' "$address" > "$dir/address"

    chmod 600 \
        "$dir/private.key" \
        "$dir/public.key" \
        "$dir/preshared.key" \
        "$dir/address"

    generate_client_config "$name" "$dir" "$address"
    refresh_awg_server

    log "Пользователь $name добавлен."

    echo
    cat "$dir/client.conf"
    echo

    ensure_qrencode

    log "QR-код для $name:"
    qrencode -t ANSIUTF8 -o - < "$dir/client.conf"

    echo
    log "Ссылка awg:// для $name:"
    show_awg_client_link "$name"
}

delete_awg_client() {
    local name="${1:-}"

    validate_client_name "$name"
    require_awg_server

    local dir
    dir="$(client_dir_for "$name")"

    [[ -d "$dir" ]] || die "Пользователь не найден: $name"

    log "Удаляем пользователя $name..."

    rm -rf -- "$dir"
    refresh_awg_server

    log "Пользователь $name удалён."
}

list_awg_clients() {
    load_awg_runtime_settings

    local dir name address found=0

    printf '%-20s %-15s %s\n' "ИМЯ" "АДРЕС" "КОНФИГ"

    for dir in "$AWG_CLIENTS_DIR"/*; do
        [[ -d "$dir" ]] || continue

        name="$(basename "$dir")"
        address="$(cat "$dir/address" 2>/dev/null || printf '?')"

        printf '%-20s %-15s %s\n' "$name" "$address" "$dir/client.conf"
        found=1
    done

    if [[ "$found" -eq 0 ]]; then
        log "Пользователей пока нет."
    fi
}

show_awg_client_qr() {
    local name="${1:-}"

    local conf
    conf="$(client_conf_path "$name")"

    ensure_qrencode
    qrencode -t ANSIUTF8 -o - < "$conf"
}

show_awg_client_link() {
    local name="${1:-}"

    local conf
    conf="$(client_conf_path "$name")"

    python3 - "$conf" <<'PY'
import sys
import urllib.parse

param_names = {
    "privatekey": "private_key",
    "address": "local_address",
    "mtu": "mtu",
    "publickey": "public_key",
    "presharedkey": "pre_shared_key",
    "persistentkeepalive": "persistent_keepalive_interval",
    "jc": "jc",
    "jmin": "jmin",
    "jmax": "jmax",
    "s1": "s1",
    "s2": "s2",
    "s3": "s3",
    "s4": "s4",
    "h1": "h1",
    "h2": "h2",
    "h3": "h3",
    "h4": "h4",
    "i1": "i1",
    "i2": "i2",
    "i3": "i3",
    "i4": "i4",
    "i5": "i5",
    "headerprotectionkey": "header_protection_key",
    "contentpaddingaddition": "content_padding_addition",
    "rekeyaftertime": "rekey_after_time",
    "rekeytimeout": "rekey_timeout",
    "rejectaftertime": "reject_after_time",
    "keepalivetimeout": "keepalive_timeout",
    "maxhandshakeattempts": "max_handshake_attempts",
    "randomtrailers": "random_trailers",
    "disablecookies": "disable_cookies",
}

boolean_params = {"random_trailers", "disable_cookies"}
params = []
endpoint = None

with open(sys.argv[1], encoding="utf-8") as handle:
    for line in handle:
        line = line.split("#", 1)[0].strip()

        if not line or "=" not in line:
            continue

        key, value = line.split("=", 1)
        key = key.strip().lower()
        value = value.strip()

        if key == "endpoint":
            endpoint = value
        elif key in param_names:
            target = param_names[key]

            if target in boolean_params:
                value = "true" if value.lower() in {"1", "on", "true", "yes"} else "false"

            params.append((target, value))

if not endpoint:
    sys.exit("В конфиге нет Endpoint.")

host, _, port = endpoint.rpartition(":")
host = host.strip("[]")

if not host or not port.isdigit():
    sys.exit("Не удалось разобрать Endpoint.")

if ":" in host:
    host = f"[{host}]"

params.append(("enable_amnezia", "true"))

query = "&".join(
    f"{urllib.parse.quote(key, safe='')}={urllib.parse.quote(value, safe='')}"
    for key, value in params
)

print(f"awg://{host}:{port}?{query}")
PY
}


# ==================================================
# INSTALLATION
# ==================================================


install_awg() {
    log "Начинаем установку AmneziaWG 3.1"

    source /etc/os-release

    [[ "$ID" == "ubuntu" ]] || \
        die "Поддерживается только Ubuntu."

    install_awg_dependencies

    # Устанавливаем репозиторий, если модуль отсутствует
    if ! modinfo amneziawg &>/dev/null; then

        if ! grep -Rqs \
            "ppa.launchpadcontent.net/amnezia/ppa" \
            /etc/apt/sources.list.d/; then

            log "Добавляем официальный Amnezia PPA..."

            add-apt-repository -y ppa:amnezia/ppa
        fi

        apt-get update

        local candidate
        candidate="$(apt-cache policy amneziawg |
            awk '/Candidate:/ {print $2}')"

        [[ -n "$candidate" && "$candidate" != "(none)" ]] || \
            die "Пакет amneziawg недоступен."

        apt-get install -y amneziawg
    else
        log "Модуль AWG уже установлен."
    fi

    # Проверяем инструменты
    command -v awg >/dev/null || \
        die "Не найден awg."

    command -v awg-quick >/dev/null || \
        die "Не найден awg-quick."

    # Загружаем модуль
    modprobe amneziawg || \
        die "Не удалось загрузить модуль AWG."

    echo "amneziawg" > /etc/modules-load.d/amneziawg.conf

    # Получаем настройки
    configure_awg_settings

    # Настраиваем маршрутизацию
    configure_ip_forwarding
    configure_awg_firewall

    # Генерируем ключи
    generate_awg_server_keys

    # Создаём конфигурацию
    generate_awg_server_config

    # Проверяем наличие systemd unit
    systemctl cat awg-quick@.service >/dev/null 2>&1 || \
        die "Не найден systemd unit awg-quick@."

    # Запускаем VPN
    log "Запускаем AWG..."

    systemctl enable --now awg-quick@awg0 || \
        die "Не удалось запустить AWG."

    # Проверяем интерфейс
    ip link show awg0 >/dev/null 2>&1 || \
        die "Интерфейс awg0 не создан."

    # Проверяем forwarding
    [[ "$(sysctl -n net.ipv4.ip_forward)" == "1" ]] || \
        die "IP forwarding отключён."

    log "======================================"
    log "AmneziaWG успешно настроен!"
    log "Интерфейс: awg0"
    log "WAN: $AWG_WAN_IF"
    log "VPN: $AWG_SUBNET"
    log "UDP порт: $AWG_PORT"
    log "Публичный ключ:"
    cat "$DATA_DIR/awg/server_public.key"
    log "======================================"
}


install_xray() {
    install_xray_dependencies

    log "Начинаем установку Xray"

    # TODO:
    # Установка Xray
    # Настройка VLESS + XHTTP + TLS
    # Настройка Nginx
    # Настройка сертификатов
    #
    # TODO (фильтрация): Xray работает в userspace и не проходит через
    # FORWARD/PostUp AWG, поэтому DNS-блоклист этого модуля на него
    # не действует. Для Xray нужны routing-правила blackhole по тем же
    # доменам (а позже — и по IP) в его собственном конфиге.

    warn "Установка Xray пока не реализована."
}

install_dns() {
    log "Начинаем установку DNS-фильтра"

    install_dns_dependencies
    load_awg_runtime_settings

    if download_domain_list "$DATA_DIR/dns/amnezia-domains.txt"; then
        import_domain_list "$DATA_DIR/dns/amnezia-domains.txt"
    else
        warn "Не удалось скачать свежий список, используем локальный: $DNS_LIST_SOURCE"
        import_domain_list
    fi

    generate_dns_blocklist
    configure_dnsmasq
    configure_dns_redirect

    log "======================================"
    log "DNS-фильтр успешно настроен!"
    log "Слушатель: ${AWG_SERVER_ADDRESS%%/*}:53 (интерфейс awg0)"
    log "Доменов в блоклисте: $(wc -l < "$DNS_DOMAINS_FILE" | tr -d '[:space:]')"
    log "Список: $DNS_DOMAINS_FILE"
    log "Конфиг: $DNSMASQ_BLOCKLIST_CONFIG"
    log "======================================"

    warn "Блокируются только домены через DNS. Запросы по IP, DoH и DoT пока не фильтруются."
    warn "Трафик Xray этим модулем не фильтруется: нужны blackhole-правила в конфиге Xray (TODO)."
}

update_dns_blocklist() {
    command -v dnsmasq >/dev/null || \
        die "DNS-фильтр не установлен. Сначала выполните: install dns"

    log "Обновляем DNS-блоклист"

    download_domain_list "$DATA_DIR/dns/amnezia-domains.txt" || \
        die "Не удалось скачать список доменов: $DNS_LIST_URL"

    import_domain_list "$DATA_DIR/dns/amnezia-domains.txt"
    generate_dns_blocklist

    if systemctl is-active --quiet dnsmasq; then
        systemctl restart dnsmasq || \
            die "Не удалось перезапустить dnsmasq."
        log "dnsmasq перезапущен."
    else
        warn "dnsmasq не запущен. Выполните: install dns"
    fi

    log "Доменов в блоклисте: $(wc -l < "$DNS_DOMAINS_FILE" | tr -d '[:space:]')"
}

install_all() {
    install_awg
    install_xray
    install_dns
}

# ==================================================
# MAIN
# ==================================================

main() {
    check_root
    check_os
    init_directories

    local command="${1:-help}"
    local component="${2:-}"
    local argument="${3:-}"

    case "$command" in
        install)
            case "$component" in
                awg)  install_awg ;;
                xray) install_xray ;;
                dns)  install_dns ;;
                all)  install_all ;;
                *)    die "Использование: install {awg|xray|dns|all}" ;;
            esac
            ;;

        user|users)
            case "$component" in
                list|ls)          list_awg_clients ;;
                add)              add_awg_client "$argument" ;;
                del|delete|rm)    delete_awg_client "$argument" ;;
                qr)               show_awg_client_qr "$argument" ;;
                link)             show_awg_client_link "$argument" ;;
                *)                die "Использование: user {list|add|del|qr|link} [имя]" ;;
            esac
            ;;

        dns)
            case "$component" in
                update)           update_dns_blocklist ;;
                *)                die "Использование: dns update" ;;
            esac
            ;;

        help)
            echo "VPN Manager v$VERSION"
            echo
            echo "Команды:"
            echo "  install awg"
            echo "  install xray"
            echo "  install dns     DNS-блоклист по доменам (dnsmasq)"
            echo "  install all"
            echo
            echo "DNS:"
            echo "  dns update                обновить блоклист из GitHub"
            echo
            echo "Пользователи AWG:"
            echo "  user list                 список пользователей"
            echo "  user add <имя>            добавить (конфиг + QR + ссылка)"
            echo "  user del <имя>            удалить"
            echo "  user qr <имя>             показать QR-код"
            echo "  user link <имя>           показать awg:// ссылку"
            echo
            echo "Список доменов по умолчанию: $DNS_LIST_SOURCE"
            ;;

        *)
            die "Неизвестная команда: $command"
            ;;
    esac
}

main "$@"
