#!/usr/bin/env bash
tproxy_select_carrier() {
    local choice=${1:-}
    if [[ -z "$choice" ]]; then
        printf '%s\n' 'Транспорт Telegram WEB Proxy' '1) HTTPS' '2) HTTPS Lanes' '3) WebSocket (по умолчанию)' '4) WebSocket Lanes' >&2
        read -r -p 'Выберите режим [3] > ' choice || choice=3
    fi
    case "${choice:-3}" in
        1|https) TPROXY_CARRIER_MODE=https ;;
        2|https-lanes) TPROXY_CARRIER_MODE=https-lanes ;;
        3|websocket|ws) TPROXY_CARRIER_MODE=websocket ;;
        4|websocket-lanes) TPROXY_CARRIER_MODE=websocket-lanes ;;
        *) echo "Неизвестный режим" >&2; return 1 ;;
    esac
}

tproxy_change_carrier() (
    set -euo pipefail
    umask 077
    local file=/etc/tproxy-server/profiles.json tmp backup
    tproxy_select_carrier "${1:-}"
    jq -e '[.profiles[] | select(.name == "default")] | length == 1' "$file" >/dev/null
    if jq -e --arg m "$TPROXY_CARRIER_MODE" '.profiles[] | select(.name == "default") | (.carrier_mode // "https") == $m' "$file" >/dev/null; then
        echo "Режим уже установлен ($TPROXY_CARRIER_MODE)"
        exit 0
    fi
    tmp=$(mktemp "$file.new.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    jq --arg m "$TPROXY_CARRIER_MODE" '(.profiles[] | select(.name == "default") | .carrier_mode) = $m' "$file" > "$tmp"
    chown --reference="$file" "$tmp"
    chmod --reference="$file" "$tmp"
    backup=$(mktemp "$file.bak.XXXXXX")
    cp -p "$file" "$backup"
    echo "Резервная копия $backup"
    mv "$tmp" "$file"
    if systemctl restart tproxy-server && sleep 2 && systemctl is-active --quiet tproxy-server &&
       curl -fsS --max-time 4 http://127.0.0.1:8081/metrics | grep '^tproxy_sessions_live ' >/dev/null; then
        echo "Применён режим $TPROXY_CARRIER_MODE"
    else
        echo "Проверка не прошла, восстанавливаю исходный профиль" >&2
        cp -p "$backup" "$file"
        systemctl restart tproxy-server
        exit 1
    fi
)

if [[ "${BASH_SOURCE[0]}" == "$0" || -z "${BASH_SOURCE[0]}" ]]; then
    [[ ${1:-} == --set-carrier ]] || { echo "Для смены транспорта укажите --set-carrier [режим]" >&2; exit 1; }
    tproxy_change_carrier "${2:-}"
    exit $?
fi

# Старые установщики используют stdin для исходного кода.
if [[ ${BASH_SOURCE[0]} == /dev/stdin ]]; then
    tproxy_select_carrier "${TPROXY_CARRIER_MODE:-websocket}" || return 1
else
    tproxy_select_carrier "${TPROXY_CARRIER_MODE:-}" || return 1
fi

# === Telegram Web Proxy (TeleMT Classic + tproxy-server) ===
echo -e "${GRN}Версия: 117 ${NC}"
sleep 1
echo -e "\n${GRN}=== Установка бэкенда TeleMT и Web Proxy шлюза ===${NC}"

# Генерируем 16-байтный (32 hex) секрет для Web Proxy
SECRET=$(openssl rand -hex 16)

(
set -eo pipefail
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
TMP_SRC="$TMP_DIR/src"
mkdir -p "$TMP_SRC" "$TMP_DIR/go"
echo "Загрузка TeleMT..."
ARCH_TYPE=$(uname -m)
LIBC_TYPE=$(ldd --version 2>&1 | grep -iq musl && echo musl || echo gnu)

echo "Скачивание актуального релиза TeleMT..."
curl -fsSL --retry 2 "https://github.com/telemt/telemt/releases/latest/download/telemt-${ARCH_TYPE}-linux-${LIBC_TYPE}.tar.gz" \
    | tar -xz -C "$TMP_DIR" || { echo -e "${RED}❌ Ошибка скачивания TeleMT${NC}"; exit 1; }

[ -f "$TMP_DIR/telemt" ] || { echo -e "${RED}❌ Бинарник TeleMT не найден в архиве${NC}"; exit 1; }

echo "Сборка tproxy-server..."
GO_ARCH=$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')
GO_BIN=""

# Проверяем, есть ли уже подходящий системный Go (требуется >= 1.20)
if command -v go &>/dev/null; then
    SYS_GO_VER=$(go version 2>/dev/null | grep -oE 'go1\.[0-9]+' | cut -d. -f2 || true)
    if [ -n "$SYS_GO_VER" ] && [ "$SYS_GO_VER" -ge 20 ] 2>/dev/null; then
        GO_BIN=$(command -v go)
        echo "Используется системный Go: $(go version)"
    fi
fi

# Если системного нет или он старый — скачиваем Go 1.22.6 с зеркалом и валидацией хеша
if [ -z "$GO_BIN" ]; then
    echo "Загрузка Go 1.22.6..."
    GO_TGZ="go1.22.6.linux-${GO_ARCH}.tar.gz"

    case "$GO_ARCH" in
        amd64) GO_SHA256="999805bed7d9039ec3da1a53bfbcafc13e367da52aa823cb60b68ba22d44c616" ;;
        arm64) GO_SHA256="c15fa895341b8eaf7f219fada25c36a610eb042985dc1a912410c1c90098eaf2" ;;
        *) echo -e "${RED}❌ Неподдерживаемая архитектура: $GO_ARCH${NC}"; exit 1 ;;
    esac


    for url in "https://go.dev/dl/$GO_TGZ" "https://mirrors.aliyun.com/golang/$GO_TGZ"; do
        if curl -fsSL --retry 2 "$url" -o "$TMP_DIR/go.tgz" && \
           echo "$GO_SHA256  $TMP_DIR/go.tgz" | sha256sum -c --quiet - && \
           tar -C "$TMP_DIR/go" --strip-components=1 -xzf "$TMP_DIR/go.tgz"; then
            break
        fi
        echo -e "${YEL}Не удалось скачать Go с $url, пробую зеркало...${NC}"
    done
    rm -f "$TMP_DIR/go.tgz"

    [ -x "$TMP_DIR/go/bin/go" ] || { echo -e "${RED}❌ Не удалось развернуть Go тулчейн${NC}"; exit 1; }
    GO_BIN="$TMP_DIR/go/bin/go"
fi

# Скачивание свежих исходников tproxy-server
echo "Скачивание исходников tproxy-server..."
curl -fsSL --retry 2 "https://github.com/telegramdesktop/tproxy-server/archive/refs/heads/master.tar.gz" \
    | tar -xz -C "$TMP_SRC" --strip-components=1 || { echo -e "${RED}❌ Ошибка скачивания исходников tproxy-server${NC}"; exit 1; }

echo "Компиляция бинарника..."
cd "$TMP_SRC"
CGO_ENABLED=0 "$GO_BIN" build -trimpath -ldflags="-s -w" -o "$TMP_DIR/tproxy-server" ./cmd/tproxy-server \
    || { echo -e "${RED}❌ Ошибка сборки tproxy-server${NC}"; exit 1; }

install -m 755 "$TMP_DIR/telemt" /usr/local/bin/telemt
install -m 755 "$TMP_DIR/tproxy-server" /usr/local/bin/tproxy-server
)
[[ $? == 0 ]] || exit 1

mkdir -p /etc/telemt /opt/telemt

cat <<EOF > "/etc/telemt/telemt.toml"
[general]
prefer_ipv6 = false
fast_mode = true
use_middle_proxy = false

[general.modes]
classic = true
secure = false
tls = false

[server]
port = 9000
listen_addr_ipv4 = "127.0.0.1"

[timeouts]
client_handshake = 15
client_keepalive = 60
client_ack = 300

[server.api]
enabled = true
listen = "127.0.0.1:9091"
whitelist = ["127.0.0.1/32"]

[access.users]
default = "$SECRET"

[[upstreams]]
type = "socks5"
address = "127.0.0.1:10443"
username = "$socksUser"
password = "$socksPasw"
weight = 10
enabled = true
EOF

id -u telemt &>/dev/null || useradd -d /opt/telemt -m -r -U telemt
chown -R telemt:telemt /etc/telemt /opt/telemt

cat <<EOF > "/etc/systemd/system/telemt.service"
[Unit]
Description=TeleMT Classic MTProto Backend
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=telemt
Group=telemt
WorkingDirectory=/opt/telemt
ExecStart=/usr/local/bin/telemt /etc/telemt/telemt.toml
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable telemt && systemctl restart telemt || exit 1

# 3. Конфигурация tproxy-server
echo -e "${GRN}[3/4] Настройка конфигурации tproxy-server...${NC}"
mkdir -p /etc/tproxy-server

# Токен подписи (строго 32 байта)
if [ ! -s /etc/tproxy-server/token.key ] || [ "$(wc -c < /etc/tproxy-server/token.key)" -ne 32 ]; then
    head -c 32 /dev/urandom > /etc/tproxy-server/token.key
fi

# Гарантируем наличие каталога и index.html
mkdir -p "$WEB_PATH"
if [ ! -f "$WEB_PATH/index.html" ]; then
    echo "<!DOCTYPE html><html><head><meta charset='utf-8'><title>$DOMAIN</title></head><body><h1>Server Ready</h1></body></html>" > "$WEB_PATH/index.html"
fi
chmod 755 "$WEB_PATH"

cat <<EOF > /etc/tproxy-server/config.json
{
  "public_hostname": "$DOMAIN",
  "listen": "127.0.0.1:8080",
  "admin_listen": "127.0.0.1:8081",
  "public_dir": "$WEB_PATH",
  "profiles_file": "/etc/tproxy-server/profiles.json",
  "token_key_file": "/etc/tproxy-server/token.key",
  "enable_pprof": false,
  "limits": {
    "max_header_bytes": 16384,
    "max_body_bytes": 2097152,
    "max_frame_payload": 1048576,
    "carrier_batch_bytes": 2097152,
    "max_streams_per_session": 128,
    "max_closed_stream_ids": 4096,
    "max_pending_per_session": 33554432,
    "max_pending_global": 536870912,
    "max_pending_items_per_session": 16384,
    "max_pending_items_global": 262144,
    "max_sessions_per_ip": 0,
    "max_sessions_global": 256,
    "max_streams_global": 4096,
    "max_backend_dials_in_flight": 256,
    "new_sessions_per_minute": 600,
    "new_sessions_burst": 128,
    "new_streams_per_minute": 6000,
    "new_streams_burst": 512,
    "max_bootstraps_per_ip": 0,
    "max_bootstraps_global": 512,
    "new_bootstraps_per_minute": 1200,
    "new_bootstraps_burst": 256,
    "max_profiles": 32
  },
  "timeouts": {
    "backend_dial": "5s",
    "long_poll": "25s",
    "reconnect_grace": "2m",
    "bootstrap_lifetime": "2m",
    "read_header": "10s",
    "idle": "75s",
    "shutdown": "15s"
  }
}
EOF

cat <<EOF > /etc/tproxy-server/profiles.json
{
  "profiles": [
    {
      "name": "default",
      "secret": "$SECRET",
      "backend": "127.0.0.1:9000",
      "carrier_mode": "$TPROXY_CARRIER_MODE"
    }
  ]
}
EOF

# Настройка прав
chmod 0400 /etc/tproxy-server/token.key
chmod 0600 /etc/tproxy-server/profiles.json
chown -R telemt:telemt /etc/tproxy-server

# Служба tproxy-server
cat <<EOF > "/etc/systemd/system/tproxy-server.service"
[Unit]
Description=Telegram Web Proxy Relay
After=network.target telemt.service
Wants=telemt.service

[Service]
Type=simple
User=telemt
Group=telemt
ExecStart=/usr/local/bin/tproxy-server -config /etc/tproxy-server/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable tproxy-server && systemctl restart tproxy-server || exit 1

# 4. Экспорт переменной для родительского скрипта autoXRAY
export MTProto="tg://webproxy?server=${DOMAIN}&secret=${SECRET}"

sleep 2
if systemctl is-active --quiet telemt && systemctl is-active --quiet tproxy-server; then
    echo -e "${GRN}✅ TeleMT (9000) и tproxy-server (8080) успешно запущены! (${DOMAIN})${NC}"
else
    echo -e "${RED}⚠️ Ошибка запуска! Проверьте логи: journalctl -u telemt -u tproxy-server -e${NC}"
    exit 1
fi
sleep 1
