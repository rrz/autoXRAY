#!/bin/bash
# XHTTP TLS bridge inspired by xVRVx/autoXRAY/caddyBridge.sh.
# Subscriptions in this fork contain share links only, without routing rules.
set -euo pipefail

usage() {
    echo "Использование: $0 [--render-only КАТАЛОГ] ДОМЕН \"vless://XHTTP_TLS\" [...]" >&2
    exit 1
}

RENDER_ONLY=false
if [[ ${1:-} == --render-only ]]; then
    [[ $# -ge 4 ]] || usage
    RENDER_ONLY=true
    OUTPUT=$2
    shift 2
fi
[[ $# -ge 2 ]] || usage
DOMAIN=$1
shift

if ! "$RENDER_ONLY"; then
    [[ $EUID -eq 0 ]] || { echo 'Нужны root права.' >&2; exit 1; }
    . /etc/os-release
    [[ $ID == debian || $ID == ubuntu ]] || { echo 'Нужен Debian или Ubuntu.' >&2; exit 1; }
    [[ ! -e /etc/caddy/Caddyfile && ! -e /var/www/$DOMAIN ]] || {
        echo 'Конфигурация Caddy или каталог сайта уже существует. Нужен чистый VPS.' >&2; exit 1;
    }
    command -v ss >/dev/null || { echo 'Установите iproute2.' >&2; exit 1; }
    if [[ -n $(ss -H -ltn '( sport = :80 or sport = :443 )') ]]; then
        echo 'TCP-порт 80 или 443 занят. Нужен отдельный сервер для моста.' >&2; exit 1
    fi
    if ! command -v python3 >/dev/null; then
        apt-get update
        apt-get install -y python3
    fi
    OUTPUT=$(mktemp -d)
    trap 'rm -rf "$OUTPUT"' EXIT
fi

# Parse links and render before installing Caddy or changing its configuration.
python3 - "$OUTPUT" "$DOMAIN" "$@" <<'PY'
import base64
import ipaddress
import json
from pathlib import Path
import re
import secrets
import sys
from urllib.parse import parse_qsl, quote, urlencode, urlsplit, urlunsplit
from uuid import UUID


def hostname(value):
    if not value or len(value) > 253:
        raise ValueError('пустой или слишком длинный адрес')
    try:
        ipaddress.ip_address(value)
        return value
    except ValueError:
        pass
    if not all(re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', label)
               for label in value.split('.')):
        raise ValueError('некорректный адрес или домен')
    return value


def render(output, domain, urls):
    hostname(domain)
    if '.' not in domain or ':' in domain:
        raise ValueError('для моста нужен публичный DNS-домен')
    try:
        ipaddress.ip_address(domain)
    except ValueError:
        pass
    else:
        raise ValueError('для моста нужен DNS-домен, а не IP')
    handlers, links = [], []
    for number, raw in enumerate(urls, 1):
        url = urlsplit(raw)
        if url.scheme != 'vless' or not url.username or url.password or not url.hostname:
            raise ValueError('ожидается VLESS-ссылка с UUID и адресом')
        UUID(url.username)
        address = hostname(url.hostname)
        port = url.port or 443
        if not 1 <= port <= 65535:
            raise ValueError('неверный порт')
        pairs = parse_qsl(url.query, keep_blank_values=True)
        params = dict(pairs)
        if len(params) != len(pairs):
            raise ValueError('повторяющиеся параметры ссылки')
        if params.get('type') != 'xhttp' or params.get('security') != 'tls':
            raise ValueError('поддерживается только type=xhttp&security=tls')
        if params.get('mode', 'auto') not in ('auto', 'stream-up', 'packet-up', 'stream-one'):
            raise ValueError('неподдерживаемый режим XHTTP')
        if params.get('flow'):
            raise ValueError('XHTTP не поддерживает flow VISION')
        if any(params.get(key, '').lower() not in ('', '0', 'false')
               for key in ('allowInsecure', 'insecure')):
            raise ValueError('небезопасная проверка TLS не поддерживается')
        sni = hostname(params.get('sni') or address)
        host = hostname(params.get('host') or sni)
        path = params.get('path') or '/'
        if not re.fullmatch(r'/[A-Za-z0-9/_.~%-]*', path):
            raise ValueError('XHTTP path содержит неподдерживаемые символы')
        if 'extra' in params:
            extra = json.loads(params['extra'])
            if not isinstance(extra, dict) or 'downloadSettings' in extra:
                raise ValueError('extra должен быть объектом без отдельного downloadSettings')
        # Unique namespace per link; rewriting preserves the entire XHTTP suffix.
        prefix = f'/bridge-{number}'
        bridge_path = prefix + path
        upstream = f'[{address}]' if ':' in address else address
        handlers.append(f'''    handle {prefix}/* {{
        uri strip_prefix {prefix}
        reverse_proxy https://{upstream}:{port} {{
            header_up Host {host}
            transport http {{
                tls_server_name {sni}
                versions 2
                compression off
            }}
            flush_interval -1
        }}
    }}''')
        params.update(sni=domain, host=domain, path=bridge_path, alpn='h2')
        links.append(urlunsplit(('vless', f'{url.username}@{domain}:443', '',
                                 urlencode(params), quote(f'RU-EU XHTTP {number}'))))
        links.append(raw)
    token = secrets.token_urlsafe(24)
    config = f'''{{
    servers {{
        protocols h1 h2
    }}
}}

{domain} {{
    root * /var/www/{domain}
    @subscription path /{token}.json
    handle @subscription {{
        header Content-Type "text/plain; charset=utf-8"
        header profile-title "base64:YXV0b1hSQVk="
        header Cache-Control "no-store"
        file_server
    }}
{chr(10).join(handlers)}
    handle {{
        file_server
    }}
}}
'''
    output.mkdir(parents=True, exist_ok=True)
    if any(output.iterdir()):
        raise ValueError('каталог результата должен быть пустым')
    (output / 'Caddyfile').write_text(config)
    (output / f'{token}.json').write_bytes(base64.b64encode(('\n'.join(links)+'\n').encode()) + b'\n')
    (output / 'index.html').write_text('<!doctype html><html lang="en"><meta charset="utf-8">'
                                      '<title>Welcome</title><h1>Welcome</h1></html>\n')
    print(f'Подписка: https://{domain}/{token}.json')


try:
    render(Path(sys.argv[1]), sys.argv[2], sys.argv[3:])
except (ValueError, OSError) as exc:
    sys.exit(f'Ошибка: {exc}')
PY

if "$RENDER_ONLY"; then
    echo "Файлы для проверки: $OUTPUT"
    exit 0
fi

apt-get update
apt-get install -y curl gnupg ca-certificates debian-keyring debian-archive-keyring apt-transport-https
curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key -o "$OUTPUT/caddy.key"
gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg "$OUTPUT/caddy.key"
curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt -o /etc/apt/sources.list.d/caddy-stable.list
chmod 644 /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
apt-get update
apt-get install -y caddy

caddy fmt --overwrite "$OUTPUT/Caddyfile"
caddy validate --config "$OUTPUT/Caddyfile" --adapter caddyfile
install -d -m 755 "/var/www/$DOMAIN"
install -m 644 "$OUTPUT/index.html" "$OUTPUT/"*.json "/var/www/$DOMAIN/"
install -m 644 "$OUTPUT/Caddyfile" /etc/caddy/Caddyfile
systemctl enable caddy
systemctl restart caddy

for attempt in {1..30}; do
    if curl -fsS --resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/" -o /dev/null; then
        echo 'Caddy запущен, HTTPS проверен. Ссылка на подписку указана выше.'
        exit 0
    fi
    sleep 2
done
echo 'HTTPS пока недоступен. Проверьте DNS, порты и journalctl -u caddy.' >&2
exit 1
