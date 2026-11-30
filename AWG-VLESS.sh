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
    [[ -f /etc/os-release ]] || die "Не удалось определить ОС."

    source /etc/os-release

    [[ "$ID" == "ubuntu" || "$ID" == "debian" ]] \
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
    log "Проверка зависимостей AWG..."

    export DEBIAN_FRONTEND=noninteractive

    apt-get update

    apt-get install -y \
        software-properties-common \
        python3-launchpadlib \
        gnupg2 \
        ca-certificates \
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
# INSTALLATION
# ==================================================

install_awg() {
    log "Начинаем установку AmneziaWG 3.1"

    # Проверяем ОС
    if [[ ! -f /etc/os-release ]]; then
        die "Не удалось определить ОС."
    fi

    source /etc/os-release

    [[ "$ID" == "ubuntu" ]] || \
        die "Для текущей версии установщика AWG требуется Ubuntu."

    # Проверяем архитектуру
    case "$(dpkg --print-architecture)" in
        amd64|arm64) ;;
        *) die "Неподдерживаемая архитектура." ;;
    esac

    # Проверяем, не установлен ли AWG
    if modinfo amneziawg &>/dev/null; then
        warn "Модуль AWG уже установлен."
    else
        install_awg_dependencies

        # Добавляем официальный репозиторий
        if ! grep -Rqs "ppa.launchpadcontent.net/amnezia/ppa" \
            /etc/apt/sources.list.d/; then

            log "Добавляем официальный Amnezia PPA..."

            add-apt-repository -y ppa:amnezia/ppa
        else
            log "Amnezia PPA уже добавлен."
        fi

        apt-get update

        # Проверяем доступность пакета
        local candidate

        candidate="$(apt-cache policy amneziawg | \
            awk '/Candidate:/ {print $2}')"

        [[ -n "$candidate" && "$candidate" != "(none)" ]] || \
            die "Пакет amneziawg недоступен в репозитории."

        # Устанавливаем AWG
        log "Устанавливаем пакет AmneziaWG..."

        apt-get install -y amneziawg
    fi

    # Загружаем kernel module
    log "Загружаем модуль AWG..."

    modprobe amneziawg || \
        die "Не удалось загрузить модуль AWG."

    # Автозагрузка после перезагрузки
    echo "amneziawg" > /etc/modules-load.d/amneziawg.conf

    # Проверяем наличие инструментов
    command -v awg >/dev/null || \
        die "Не найден инструмент awg."

    command -v awg-quick >/dev/null || \
        die "Не найден инструмент awg-quick."

    # Финальная проверка
    modinfo amneziawg >/dev/null || \
        die "Проверка kernel module завершилась ошибкой."

    log "AmneziaWG успешно установлен!"
    log "Версия модуля: $(modinfo -F version amneziawg)"
    log "Интерфейсные инструменты: $(command -v awg)"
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
    init_directories

    local command="${1:-help}"
    local component="${2:-}"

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

        help)
            echo "VPN Manager v$VERSION"
            echo
            echo "Команды:"
            echo "  install awg"
            echo "  install xray"
            echo "  install dns"
            echo "  install all"
            ;;

        *)
            die "Неизвестная команда: $command"
            ;;
    esac
}

main "$@"
