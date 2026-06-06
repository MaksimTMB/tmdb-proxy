#!/usr/bin/env bash
#
# tmdb-proxy-setup.sh — интерактивная безопасная установка реверс-прокси для TMDB
# (api.themoviedb.org + image.tmdb.org) для Lampa / Lampac / num и подобных.
#
# ГЛАВНЫЙ ПРИНЦИП: НЕ СЛОМАТЬ то, что уже работает на сервере.
#   - сначала только разведка (read-only), показываем отчёт;
#   - слушаем ОТДЕЛЬНЫЙ свободный порт, порты 80/443 не трогаем, если заняты;
#   - не редактируем чужие конфиги, только добавляем свой уникально названный;
#   - бэкап перед любой записью, nginx -t ДО reload, при ошибке — откат;
#   - reload, а не restart; на каждое изменение спрашиваем подтверждение;
#   - в конце генерируется скрипт удаления tmdb-proxy-uninstall.sh.
#
# Запуск:  sudo bash tmdb-proxy-setup.sh
#
# НЕ используем `set -e`: в скрипте много идиом `условие && действие`, которые
# легитимно возвращают не-ноль (нет netstat, нет nginx и т.п.) — с -e скрипт
# молча умирал бы. Критичные операции проверяем явно (nginx -t, docker run).
set -uo pipefail

# ─────────────────────────────── оформление ────────────────────────────────
if [[ -t 1 ]]; then
  C_RST=$'\e[0m'; C_B=$'\e[1m'; C_R=$'\e[31m'; C_G=$'\e[32m'
  C_Y=$'\e[33m'; C_BL=$'\e[34m'; C_C=$'\e[36m'; C_DIM=$'\e[2m'
else
  C_RST=; C_B=; C_R=; C_G=; C_Y=; C_BL=; C_C=; C_DIM=
fi
say()  { printf '%s\n' "$*"; }
hd()   { printf '\n%s%s%s\n' "$C_B$C_BL" "$*" "$C_RST"; }
ok()   { printf '%s✔%s %s\n' "$C_G" "$C_RST" "$*"; }
warn() { printf '%s!%s %s\n' "$C_Y" "$C_RST" "$*"; }
err()  { printf '%s✖%s %s\n' "$C_R" "$C_RST" "$*" >&2; }
dim()  { printf '%s%s%s\n' "$C_DIM" "$*" "$C_RST"; }

ask() { # ask "вопрос" "default"  -> echo ответ
  local q="$1" def="${2:-}" ans
  if [[ -n "$def" ]]; then read -r -p "$(printf '%s%s%s [%s]: ' "$C_C" "$q" "$C_RST" "$def")" ans || true
  else read -r -p "$(printf '%s%s%s: ' "$C_C" "$q" "$C_RST")" ans || true; fi
  printf '%s' "${ans:-$def}"
}
yesno() { # yesno "вопрос" "Y|N"  -> код 0=да
  local q="$1" def="${2:-N}" ans hint="[y/N]"
  [[ "${def^^}" == "Y" ]] && hint="[Y/n]"
  read -r -p "$(printf '%s%s%s %s ' "$C_C" "$q" "$C_RST" "$hint")" ans || true
  ans="${ans:-$def}"
  [[ "${ans,,}" == y* ]]
}

TS="$(date +%Y%m%d-%H%M%S)"

# ─────────────────────────────── константы ─────────────────────────────────
CONTAINER="tmdb-proxy"
DOCKER_DIR="/opt/tmdb-proxy"
NGINX_CONF_NAME="tmdb-proxy.conf"
CAND_PORTS=(8090 8091 8092 8095 8181 8188 8443 9090 9091 9095)
UPSTREAM_API="api.themoviedb.org"
UPSTREAM_IMG="image.tmdb.org"
RESOLVERS="1.1.1.1 8.8.8.8"

# ───────────────────────────── разведка (RO) ───────────────────────────────
OS_ID=""; PKG=""; HAVE_DOCKER=0; DOCKER_OK=0
HAVE_NGINX_BIN=0; NGINX_RUNNING=0; NGINX_CONFD=0; NGINX_SITES=0
SS=""

detect_ss() {
  if   command -v ss      >/dev/null 2>&1; then SS="ss"
  elif command -v netstat >/dev/null 2>&1; then SS="netstat"
  fi
  return 0
}

port_busy() { # port_busy PORT -> 0 если занят
  local p="$1"
  if [[ "$SS" == "ss" ]]; then
    ss -tlnH "( sport = :$p )" 2>/dev/null | grep -q .
  elif [[ "$SS" == "netstat" ]]; then
    netstat -tln 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$p$"
  else
    # без инструментов — пробуем bash /dev/tcp как грубую проверку localhost
    (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null && { exec 3>&- 3<&-; return 0; } || return 1
  fi
}

who_holds() { # who_holds PORT -> строка с процессом
  [[ "$SS" == "ss" ]] || { echo "?"; return; }
  ss -tlnpH "( sport = :$1 )" 2>/dev/null | sed -E 's/.*users:\(\("([^"]+)".*/\1/' | head -n1
}

detect_os() {
  if [[ -r /etc/os-release ]]; then . /etc/os-release; OS_ID="${ID:-}"; fi
  if   command -v apt-get >/dev/null 2>&1; then PKG="apt"
  elif command -v dnf     >/dev/null 2>&1; then PKG="dnf"
  elif command -v yum     >/dev/null 2>&1; then PKG="yum"
  elif command -v apk     >/dev/null 2>&1; then PKG="apk"
  else PKG=""; fi
  return 0
}

detect_docker() {
  command -v docker >/dev/null 2>&1 && HAVE_DOCKER=1 || return 0
  docker info >/dev/null 2>&1 && DOCKER_OK=1 || DOCKER_OK=0
  return 0
}

detect_nginx() {
  command -v nginx >/dev/null 2>&1 && HAVE_NGINX_BIN=1 || true
  if pgrep -x nginx >/dev/null 2>&1; then NGINX_RUNNING=1; fi
  [[ -d /etc/nginx/conf.d ]] && NGINX_CONFD=1
  [[ -d /etc/nginx/sites-enabled ]] && NGINX_SITES=1
  return 0
}

recon() {
  detect_ss; detect_os; detect_docker; detect_nginx
  hd "1) Разведка сервера (ничего не меняем)"
  say "  ОС:            ${C_B}${PRETTY_NAME:-$OS_ID linux}${C_RST}   (пакетный менеджер: ${PKG:-нет})"
  if [[ $HAVE_DOCKER -eq 1 ]]; then
    if [[ $DOCKER_OK -eq 1 ]]; then ok "Docker установлен и работает"; else warn "Docker установлен, но демон не отвечает (docker info)"; fi
  else dim "  Docker: не установлен"; fi

  if [[ $HAVE_NGINX_BIN -eq 1 || $NGINX_RUNNING -eq 1 ]]; then
    ok "nginx: бинарь=$([[ $HAVE_NGINX_BIN -eq 1 ]] && echo да || echo нет), запущен=$([[ $NGINX_RUNNING -eq 1 ]] && echo да || echo нет)"
  else dim "  nginx: не обнаружен"; fi

  # прочие веб-серверы / прокси — только информируем
  for svc in apache2 httpd caddy traefik; do
    pgrep -x "$svc" >/dev/null 2>&1 && warn "Обнаружен сервис: ${C_B}$svc${C_RST} — мы его НЕ трогаем"
  done
  if [[ $HAVE_DOCKER -eq 1 && $DOCKER_OK -eq 1 ]]; then
    local nc; nc="$(docker ps --format '{{.Names}} ({{.Image}}) :{{.Ports}}' 2>/dev/null | grep -Ei 'proxy-manager|traefik|caddy|nginx' || true)"
    [[ -n "$nc" ]] && { warn "Похожие на reverse-proxy контейнеры:"; printf '     %s\n' "$nc"; }
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER" && warn "Контейнер с именем '$CONTAINER' уже существует"
  fi

  hd "   Карта занятых портов (важные)"
  for p in 80 443 81; do
    if port_busy "$p"; then printf '   :%-5s %sзанят%s — %s\n' "$p" "$C_Y" "$C_RST" "$(who_holds "$p")"
    else printf '   :%-5s %sсвободен%s\n' "$p" "$C_G" "$C_RST"; fi
  done
  dim "   (порты 80/443 мы НЕ занимаем, если они заняты — прокси встанет на отдельный порт)"
}

pick_port() {
  local chosen=""
  for p in "${CAND_PORTS[@]}"; do
    if ! port_busy "$p"; then chosen="$p"; break; fi
  done
  echo "$chosen"
}

# ────────────────────────── генерация nginx-конфига ─────────────────────────
# $1 = listen-директива (например "8090" или "8090 ssl"); $2 = server_name;
# $3 = путь к ssl_cert (или пусто); $4 = путь к ssl_key (или пусто)
gen_nginx_server() {
  local listen="$1" sname="$2" cert="${3:-}" key="${4:-}"
  cat <<EOF
# ============================================================================
#  TMDB reverse-proxy — сгенерировано tmdb-proxy-setup.sh ($TS)
#  Зеркалит api.themoviedb.org (/3/, /4/) и image.tmdb.org (/t/p/).
#  Изолированный server-блок на отдельном порту. Удаляется uninstall-скриптом.
# ============================================================================
server {
    listen ${listen};
    server_name ${sname};
EOF
  if [[ -n "$cert" && -n "$key" ]]; then
    cat <<EOF
    ssl_certificate     ${cert};
    ssl_certificate_key ${key};
    ssl_protocols       TLSv1.2 TLSv1.3;
EOF
  fi
  cat <<EOF

    resolver ${RESOLVERS} ipv6=off valid=300s;   # ipv6=off: на IPv4-only серверах TMDB по IPv6 недоступен -> иначе плавающие таймауты
    proxy_ssl_server_name on;
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    client_max_body_size 16m;

    # ── TMDB API: /3/... и /4/... → ${UPSTREAM_API}
    location ~ ^/(3|4)/ {
        set \$tmdb_api ${UPSTREAM_API};
        proxy_pass https://\$tmdb_api\$request_uri;
        proxy_set_header Host ${UPSTREAM_API};
        proxy_ssl_name ${UPSTREAM_API};
        proxy_hide_header Access-Control-Allow-Origin;
        add_header Access-Control-Allow-Origin  "*" always;
        add_header Access-Control-Allow-Methods "GET, OPTIONS" always;
        add_header Access-Control-Allow-Headers "*" always;
        if (\$request_method = OPTIONS) { return 204; }
    }

    # ── Картинки: /t/p/... → ${UPSTREAM_IMG}
    location /t/p/ {
        set \$tmdb_img ${UPSTREAM_IMG};
        proxy_pass https://\$tmdb_img\$request_uri;
        proxy_set_header Host ${UPSTREAM_IMG};
        proxy_ssl_name ${UPSTREAM_IMG};
        proxy_hide_header Access-Control-Allow-Origin;
        add_header Access-Control-Allow-Origin "*" always;
        # лёгкое кэширование картинок в памяти клиента/посредников
        proxy_set_header If-None-Match \$http_if_none_match;
    }

    # ── healthcheck
    location = /healthz { default_type text/plain; return 200 "tmdb-proxy ok\n"; }

    location / { default_type text/plain; return 404 "tmdb-proxy: use /3/ /4/ or /t/p/\n"; }
}
EOF
}

# ───────────────────────────── ветка: Docker ───────────────────────────────
deploy_docker() {
  local port="$1" tls="$2"
  hd "3) План (Docker)"
  say "  • каталог конфигов: ${C_B}$DOCKER_DIR${C_RST}"
  say "  • контейнер:        ${C_B}$CONTAINER${C_RST} (nginx:alpine, --restart unless-stopped)"
  say "  • публикуем порт:   ${C_B}0.0.0.0:$port${C_RST} → :$([[ "$tls" == self ]] && echo 443 || echo 80) (внутри контейнера)"
  say "  • существующие контейнеры/сервисы НЕ затрагиваются"
  echo
  yesno "Создать и запустить контейнер?" "Y" || { warn "Отменено пользователем."; exit 0; }

  if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER"; then
    warn "Контейнер '$CONTAINER' уже существует."
    if yesno "Удалить старый '$CONTAINER' и пересоздать?" "N"; then
      docker rm -f "$CONTAINER" >/dev/null && ok "Старый контейнер удалён"
    else warn "Оставляю как есть, выходим."; exit 0; fi
  fi

  mkdir -p "$DOCKER_DIR/conf.d"
  local cert="" key="" inner=80 listen="80"
  if [[ "$tls" == self ]]; then
    inner=443; listen="443 ssl"; cert="/etc/nginx/certs/tmdb.crt"; key="/etc/nginx/certs/tmdb.key"
    mkdir -p "$DOCKER_DIR/certs"
    if [[ ! -s "$DOCKER_DIR/certs/tmdb.crt" ]]; then
      openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -keyout "$DOCKER_DIR/certs/tmdb.key" -out "$DOCKER_DIR/certs/tmdb.crt" \
        -subj "/CN=tmdb-proxy" >/dev/null 2>&1
      ok "Сгенерирован self-signed сертификат"
    fi
  fi
  gen_nginx_server "$listen" "_" "$cert" "$key" > "$DOCKER_DIR/conf.d/$NGINX_CONF_NAME"
  ok "Конфиг записан: $DOCKER_DIR/conf.d/$NGINX_CONF_NAME"

  local mounts=(-v "$DOCKER_DIR/conf.d:/etc/nginx/conf.d:ro")
  [[ "$tls" == self ]] && mounts+=(-v "$DOCKER_DIR/certs:/etc/nginx/certs:ro")

  if ! docker run -d --name "$CONTAINER" --restart unless-stopped \
        -p "${port}:${inner}" "${mounts[@]}" nginx:alpine >/dev/null; then
    err "Не удалось запустить контейнер (см. вывод docker выше). Ничего чужого не тронуто."
    exit 1
  fi
  ok "Контейнер запущен"
  PROXY_SCHEME=$([[ "$tls" == self ]] && echo https || echo http)
}

# ───────────────────────────── ветка: native nginx ─────────────────────────
deploy_nginx() {
  local port="$1" tls="$2"
  # выбираем куда класть конфиг
  local target=""
  if [[ $NGINX_CONFD -eq 1 ]] && grep -Rqs "conf.d/\*\.conf" /etc/nginx/nginx.conf 2>/dev/null; then
    target="/etc/nginx/conf.d/$NGINX_CONF_NAME"
  elif [[ $NGINX_SITES -eq 1 ]]; then
    target="/etc/nginx/sites-available/$NGINX_CONF_NAME"
  elif [[ $NGINX_CONFD -eq 1 ]]; then
    target="/etc/nginx/conf.d/$NGINX_CONF_NAME"
  else
    err "Не нашёл стандартный каталог nginx-конфигов. Используй вариант Docker."; exit 1
  fi

  local cert="" key="" listen="$port"
  if [[ "$tls" == self ]]; then
    listen="$port ssl"
    mkdir -p /etc/nginx/certs
    cert="/etc/nginx/certs/tmdb.crt"; key="/etc/nginx/certs/tmdb.key"
    if [[ ! -s "$cert" ]]; then
      openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$key" -out "$cert" -subj "/CN=tmdb-proxy" >/dev/null 2>&1
      ok "Сгенерирован self-signed сертификат"
    fi
  fi

  hd "3) План (нативный nginx)"
  say "  • новый изолированный файл: ${C_B}$target${C_RST}"
  say "  • слушает порт: ${C_B}$port${C_RST}; существующие server-блоки НЕ редактируются"
  say "  • перед reload — nginx -t; при ошибке откат, reload НЕ выполняется"
  echo
  yesno "Записать конфиг и применить?" "Y" || { warn "Отменено пользователем."; exit 0; }

  # бэкап, если файл уже существует
  if [[ -e "$target" ]]; then
    cp -a "$target" "$target.bak-$TS"; warn "Старый $target сохранён в $target.bak-$TS"
  fi
  gen_nginx_server "$listen" "_" "$cert" "$key" > "$target"
  [[ "$target" == *sites-available* ]] && ln -sf "$target" "/etc/nginx/sites-enabled/$NGINX_CONF_NAME"
  ok "Конфиг записан: $target"

  # проверка ДО reload
  if nginx -t 2>/tmp/tmdb_nginx_test.log; then
    ok "nginx -t: OK"
  else
    err "nginx -t упал! Откатываю наш файл, reload НЕ делаю (рабочий nginx не тронут):"
    sed 's/^/    /' /tmp/tmdb_nginx_test.log >&2
    rm -f "$target"; [[ -L "/etc/nginx/sites-enabled/$NGINX_CONF_NAME" ]] && rm -f "/etc/nginx/sites-enabled/$NGINX_CONF_NAME"
    [[ -e "$target.bak-$TS" ]] && mv "$target.bak-$TS" "$target"
    exit 1
  fi

  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet nginx; then
    systemctl reload nginx && ok "nginx reload (graceful) выполнен"
  else
    nginx -s reload && ok "nginx -s reload выполнен"
  fi
  PROXY_SCHEME=$([[ "$tls" == self ]] && echo https || echo http)
}

# ───────────────────────── скрипт деинсталляции ─────────────────────────────
write_uninstaller() {
  local method="$1" target="${2:-}"
  mkdir -p "$DOCKER_DIR"
  local out="$DOCKER_DIR/tmdb-proxy-uninstall.sh"   # стабильный путь (работает и при запуске через curl|bash)
  if [[ "$method" == docker ]]; then
    cat > "$out" <<EOF
#!/usr/bin/env bash
set -e
echo "Удаляю контейнер $CONTAINER ..."
docker rm -f "$CONTAINER" 2>/dev/null || true
echo "Каталог $DOCKER_DIR оставлен (удали вручную если нужно: rm -rf $DOCKER_DIR)"
echo "Готово. Другие сервисы не затронуты."
EOF
  else
    cat > "$out" <<EOF
#!/usr/bin/env bash
set -e
F="$target"
[[ -L "/etc/nginx/sites-enabled/$NGINX_CONF_NAME" ]] && rm -f "/etc/nginx/sites-enabled/$NGINX_CONF_NAME"
[[ -e "\$F" ]] && rm -f "\$F" && echo "Удалён \$F"
if nginx -t; then
  (systemctl reload nginx 2>/dev/null || nginx -s reload) && echo "nginx reload OK"
else
  echo "ВНИМАНИЕ: nginx -t упал ПОСЛЕ удаления — проверь вручную."; exit 1
fi
echo "Готово. Другие server-блоки не затронуты."
EOF
  fi
  chmod +x "$out"
  ok "Скрипт удаления: $out"
}

# ─────────────────────────────── проверка ──────────────────────────────────
verify() {
  local base="$1"
  hd "4) Проверка прокси"
  local code1 code2
  # /3/configuration вернёт 401 без api_key — это норм (значит, до TMDB достучались)
  code1="$(curl -ks -o /dev/null -w '%{http_code}' "$base/3/configuration" || echo 000)"
  code2="$(curl -ks -o /dev/null -w '%{http_code}' "$base/t/p/w200/wwemzKWzjKYJFfCeiB57q3r4Bcm.png" || echo 000)"
  if [[ "$code1" =~ ^(200|401)$ ]]; then ok "API доступен через прокси (HTTP $code1)"; else warn "API: HTTP $code1 (проверь сеть/файрвол/TMDB-блокировку у апстрима)"; fi
  if [[ "$code2" == "200" ]]; then ok "Картинки доступны через прокси (HTTP $code2)"; else warn "Картинки: HTTP $code2"; fi
}

# ──────────────────────────────── итог ─────────────────────────────────────
final_report() {
  local base="$1"
  hd "Готово ✅  Прокси TMDB поднят"
  say "  Базовый URL прокси:  ${C_B}$base${C_RST}"
  echo
  say "  ${C_B}Что вписать в приложение (Lampa / Lampac / num):${C_RST}"
  say "   • TMDB API  (вместо api.themoviedb.org):  ${C_G}$base${C_RST}   (пути /3/, /4/ сохраняются)"
  say "   • TMDB IMG  (вместо image.tmdb.org):      ${C_G}$base${C_RST}   (путь /t/p/ сохраняется)"
  echo
  dim   "   Lampa: Настройки → (TMDB / прокси) → указать домен прокси."
  dim   "   Lampac (init.conf, секция \"tmdb\"): apihost=$base/3, imagehost=$base/t/p"
  echo
  say "  ${C_B}TLS:${C_RST}"
  if [[ "$base" == http://* ]]; then
    warn "Сейчас прокси по HTTP. Если приложение открывается по HTTPS — браузер заблокирует."
    dim  "   Рекомендация: пробрось этот порт через свой существующий reverse-proxy"
    dim  "   (Nginx Proxy Manager / Caddy / Traefik) с реальным сертификатом — это безопаснее,"
    dim  "   чем держать 443 здесь. Тогда в приложении укажешь https://tmdb.твойдомен."
  fi
  echo
  say "  Откатить всё: ${C_B}sudo bash $DOCKER_DIR/tmdb-proxy-uninstall.sh${C_RST}"
}

# ──────────────────────────────── main ─────────────────────────────────────
main() {
  hd "TMDB reverse-proxy — безопасная интерактивная установка"
  dim "Для Lampa / Lampac / num. Не ломает существующие сервисы."

  [[ "${EUID:-$(id -u)}" -eq 0 ]] || { err "Нужны root-права. Запусти: sudo bash $0"; exit 1; }

  recon

  hd "2) Выбор способа установки"
  local method=""
  if [[ $HAVE_DOCKER -eq 1 && $DOCKER_OK -eq 1 ]]; then
    say "  [1] Docker-контейнер  ${C_G}(рекомендуется — полная изоляция, удаляется 1 командой)${C_RST}"
    say "  [2] Нативный nginx    (отдельный conf.d-файл, существующие vhost не трогаем)"
    local m; m="$(ask 'Вариант' '1')"
    [[ "$m" == 2 ]] && method=nginx || method=docker
  elif [[ $HAVE_NGINX_BIN -eq 1 ]]; then
    say "  Docker не доступен. Доступен нативный nginx."
    yesno "Ставим как отдельный nginx-конфиг?" "Y" && method=nginx || { warn "Отменено."; exit 0; }
  else
    warn "Ни Docker, ни nginx не найдены."
    if [[ -n "$PKG" ]] && yesno "Установить nginx через $PKG и продолжить?" "N"; then
      case "$PKG" in
        apt) apt-get update -qq && apt-get install -y -qq nginx ;;
        dnf) dnf install -y nginx ;; yum) yum install -y nginx ;; apk) apk add --no-cache nginx ;;
      esac
      detect_nginx; method=nginx
    else
      err "Нет движка для прокси. Поставь docker или nginx и запусти снова."; exit 1
    fi
  fi

  # порт
  local sugg; sugg="$(pick_port)"
  [[ -z "$sugg" ]] && sugg=8090
  hd "   Порт прокси"
  dim "   Предлагаю свободный порт. 80/443 намеренно не предлагаются, чтобы не конфликтовать."
  local PORT
  while :; do
    PORT="$(ask 'Порт' "$sugg")"
    [[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT>=1 && PORT<=65535 )) || { warn "Некорректный порт."; continue; }
    if port_busy "$PORT"; then warn "Порт $PORT занят ($(who_holds "$PORT")). Выбери другой."; continue; fi
    break
  done

  # TLS
  hd "   TLS"
  say "  [1] HTTP only        ${C_G}(рекомендуется; TLS лучше дать внешним reverse-proxy)${C_RST}"
  say "  [2] Self-signed TLS  (для тестов; браузеры будут ругаться на сертификат)"
  local t; t="$(ask 'Вариант' '1')"; local TLS=none; [[ "$t" == 2 ]] && TLS=self

  PROXY_SCHEME=http
  local nginx_target=""
  if [[ "$method" == docker ]]; then
    deploy_docker "$PORT" "$TLS"
    write_uninstaller docker
  else
    if [[ $NGINX_CONFD -eq 1 ]] && grep -Rqs "conf.d/\*\.conf" /etc/nginx/nginx.conf 2>/dev/null; then
      nginx_target="/etc/nginx/conf.d/$NGINX_CONF_NAME"
    elif [[ $NGINX_SITES -eq 1 ]]; then nginx_target="/etc/nginx/sites-available/$NGINX_CONF_NAME"
    else nginx_target="/etc/nginx/conf.d/$NGINX_CONF_NAME"; fi
    deploy_nginx "$PORT" "$TLS"
    write_uninstaller nginx "$nginx_target"
  fi

  # внешний адрес (best-effort)
  local host_ip; host_ip="$(curl -s --max-time 4 ifconfig.me 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}')"
  [[ -z "$host_ip" ]] && host_ip="<IP_СЕРВЕРА>"
  local base="${PROXY_SCHEME}://${host_ip}:${PORT}"

  verify "${PROXY_SCHEME}://127.0.0.1:${PORT}"
  final_report "$base"
}

main "$@"
