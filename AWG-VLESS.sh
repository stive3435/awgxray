#!/usr/bin/env bash

set -Eeuo pipefail

# ==================================================
# VPN MANAGER
# AmneziaWG 3.1 + Xray VLESS XHTTP TLS + DNS
# ==================================================

VERSION="0.1.0"
BASE_DIR="/opt/vpn-manager"
DATA_DIR="$BASE_DIR/data"
BACKUP_DIR="$DATA_DIR/backups"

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

    [[ "$os_id" == "ubuntu" ]] || die "Поддерживается только Ubuntu."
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

    apt-get install -y \
        dnsmasq \
        curl

    log "Зависимости DNS установлены."
}


# ==================================================
# AWG SETTINGS
# ==================================================

AWG_INTERFACE="awg0"
AWG_CONFIG="/etc/amnezia/amneziawg/awg0.conf"
AWG_SETTINGS="$DATA_DIR/awg/server.env"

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

check_awg_port_conflict() {
    # Собственный работающий интерфейс уже занимает этот порт штатно.
    if ip link show "$AWG_INTERFACE" >/dev/null 2>&1; then
        log "Интерфейс $AWG_INTERFACE уже существует: проверка занятого UDP-порта пропущена."
        return 0
    fi

    if ss -H -u -l -n "sport = :$AWG_PORT" 2>/dev/null | grep -q .; then
        die "UDP-порт $AWG_PORT уже занят другим процессом. Выберите другой порт."
    fi
}

check_awg_subnet_conflict() {
    # Не проверяем уже работающий интерфейс: его маршрут — собственный маршрут AWG.
    if ip link show "$AWG_INTERFACE" >/dev/null 2>&1; then
        log "Интерфейс $AWG_INTERFACE уже существует: проверка конфликта подсети пропущена."
        return 0
    fi

    python3 - "$AWG_SUBNET" <<'PY'
import ipaddress
import subprocess
import sys

requested = ipaddress.IPv4Network(sys.argv[1], strict=True)
output = subprocess.check_output(
    ["ip", "-o", "-4", "addr", "show"], text=True
)

for line in output.splitlines():
    fields = line.split()
    if "inet" not in fields:
        continue
    address = fields[fields.index("inet") + 1]
    existing = ipaddress.IPv4Interface(address).network
    if requested.overlaps(existing):
        print(f"Конфликт подсети {requested} с адресом {address}", file=sys.stderr)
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
# SERVER CONFIGURATION
# ==================================================

generate_awg_server_keys() {
    local private_key="$DATA_DIR/awg/server_private.key"
    local public_key="$DATA_DIR/awg/server_public.key"

    mkdir -p "$DATA_DIR/awg"
    chmod 700 "$DATA_DIR/awg"

    if [[ ! -s "$private_key" ]]; then
        log "Генерируем ключи сервера..."

        umask 077
        awg genkey > "$private_key"
        chmod 600 "$private_key"
    fi

    awg pubkey < "$private_key" > "$public_key"
    chmod 600 "$public_key"

    log "Ключи сервера готовы."
}

generate_awg_server_config() {
    log "Создаём конфигурацию AWG..."

    mkdir -p "$(dirname "$AWG_CONFIG")"
    chmod 700 "$(dirname "$AWG_CONFIG")"

    local private_key
    private_key="$(cat "$DATA_DIR/awg/server_private.key")"

    local header_protection_key_file="$DATA_DIR/awg/header_protection.key"
    local header_protection_key

    # Этот ключ должен быть сгенерирован именно awg genkey и не должен меняться
    # при повторном запуске: он нужен уже выданным клиентам.
    if [[ ! -s "$header_protection_key_file" ]]; then
        umask 077
        awg genkey > "$header_protection_key_file"
        chmod 600 "$header_protection_key_file"
    fi

    header_protection_key="$(<"$header_protection_key_file")"

    {
        cat <<EOF
[Interface]
Address = $AWG_SERVER_ADDRESS
ListenPort = $AWG_PORT
PrivateKey = $private_key

# AmneziaWG 3.1
Jc = 9
Jmin = 62
Jmax = 176
S1 = 34
S2 = 144
S3 = 26
S4 = 26
H1 = 1
H2 = 2
H3 = 3
H4 = 4
I2 = <b 0x6d15e477d74415a6c98fec9a817d3a740a928f86b27d8e14af659d17cf0d29906530a2dd><r 16>
I3 = <t><rc 36><rd 4>
I4 = <r 85>
I5 = <t><b 0xdb4fb5d754ebec94497b9a75b5331cc34281c46ebb><r 20>
I1 = <r 2><b 0x858000010001000000001b><rc 27><b 0x0463646e730669636c6f756403636f6d0000010001c00c00010001000003840004bd408b06>
HeaderProtectionKey = $header_protection_key
ContentPaddingAddition = 22-47
RekeyAfterTime = 116-132
RekeyTimeout = 5-6
RejectAfterTime = 190-238
KeepaliveTimeout = 9-11
MaxHandshakeAttempts = 17-21
EOF

        local rule

        for rule in "${AWG_POST_UP[@]}"; do
            printf 'PostUp = %s\n' "$rule"
        done

        for rule in "${AWG_POST_DOWN[@]}"; do
            printf 'PostDown = %s\n' "$rule"
        done

    } > "$AWG_CONFIG"

    chmod 600 "$AWG_CONFIG"

    log "Конфигурация создана: $AWG_CONFIG"
}

backup_awg_state() {
    local target="${1:-$PWD/awg-state-$(date +%Y%m%d-%H%M%S).tar.gz}"

    [[ -f "$AWG_SETTINGS" ]] || die "Нет сохранённых настроек AWG: нечего архивировать."
    [[ -s "$DATA_DIR/awg/server_private.key" ]] || die "Нет приватного ключа AWG: нечего архивировать."
    [[ -s "$DATA_DIR/awg/header_protection.key" ]] || die "Нет HeaderProtectionKey: нечего архивировать."
    [[ ! -e "$target" ]] || die "Файл резервной копии уже существует: $target"

    umask 077
    tar -C "$DATA_DIR" -czf "$target" awg
    chmod 600 "$target"

    log "Состояние AWG сохранено: $target"
    warn "Архив содержит приватные ключи. Храните его вне общего доступа."
}

restore_awg_state() {
    local archive="$1"
    local entry

    [[ -n "$archive" && -f "$archive" ]] || \
        die "Укажите существующий архив: install awg --restore /путь/к/awg-state.tar.gz"

    while IFS= read -r entry; do
        [[ "$entry" =~ ^awg/$ || "$entry" =~ ^awg/clients/$ || \
           "$entry" =~ ^awg/[^/]+$ || "$entry" =~ ^awg/clients/[^/]+$ ]] || \
            die "Архив содержит недопустимый путь: $entry"
    done < <(tar -tzf "$archive")

    for entry in awg/server.env awg/server_private.key awg/header_protection.key; do
        tar -tzf "$archive" | grep -Fxq "$entry" || \
            die "В архиве отсутствует обязательный файл: $entry"
    done

    tar -xzf "$archive" -C "$DATA_DIR" --no-same-owner --no-same-permissions
    chmod 700 "$DATA_DIR/awg" "$DATA_DIR/awg/clients" 2>/dev/null || true
    chmod 600 "$DATA_DIR/awg/server.env" \
        "$DATA_DIR/awg/server_private.key" \
        "$DATA_DIR/awg/header_protection.key"

    log "Состояние AWG восстановлено из: $archive"
}


# ==================================================
# INSTALLATION
# ==================================================


install_awg() {
    local os_id

    log "Начинаем установку AmneziaWG 3.1"

    os_id="$(
        . /etc/os-release
        printf '%s' "$ID"
    )"

    [[ "$os_id" == "ubuntu" ]] || \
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

    # До изменения сети проверяем, что выбранные значения не пересекаются с уже занятыми.
    check_awg_port_conflict
    check_awg_subnet_conflict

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

    systemctl enable awg-quick@awg0 || \
        die "Не удалось включить AWG в автозапуск."

    # restart нужен и при повторном запуске: enable --now не перечитывает
    # изменённый конфиг, если unit уже имеет состояние active.
    systemctl restart awg-quick@awg0 || \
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

    warn "Установка Xray пока не реализована."
}

install_dns() {
    install_dns_dependencies

    log "Начинаем настройку DNS-фильтрации"

    # TODO:
    # Настройка dnsmasq
    # Создание списков
    # Настройка DNS для AWG и Xray

    warn "DNS пока не настроен."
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

    local command="${1:-help}"
    local component="${2:-}"
    local option="${3:-}"
    local option_value="${4:-}"

    # help обязан быть полностью read-only: не создавать серверные каталоги.
    [[ "$command" == "help" ]] || init_directories

    case "$command" in
        install)
            case "$component" in
                awg)
                    if [[ "$option" == "--restore" ]]; then
                        restore_awg_state "$option_value"
                    elif [[ -n "$option" ]]; then
                        die "Использование: install awg [--restore /путь/к/awg-state.tar.gz]"
                    fi
                    install_awg
                    ;;
                xray) install_xray ;;
                dns)  install_dns ;;
                all)  install_all ;;
                *)    die "Использование: install {awg|xray|dns|all}" ;;
            esac
            ;;

        backup)
            case "$component" in
                awg) backup_awg_state "$option" ;;
                *)   die "Использование: backup awg [путь/к/файлу.tar.gz]" ;;
            esac
            ;;

        help)
            echo "VPN Manager v$VERSION"
            echo
            echo "Команды:"
            echo "  install awg [--restore /путь/к/awg-state.tar.gz]"
            echo "  install xray"
            echo "  install dns"
            echo "  install all"
            echo "  backup awg [путь/к/файлу.tar.gz]"
            ;;

        *)
            die "Неизвестная команда: $command"
            ;;
    esac
}

main "$@"
