#!/usr/bin/env bash
#
# forward-install.sh — интерактивная безопасная установка HTTP forward-прокси
# для TMDB (tinyproxy в Docker) — для NUM (поля «свой прокси-сервер»: host/port/
# тип http/имя/пароль) и любых клиентов, которым нужен именно forward-прокси.
#
# Для Lampa нужен ДРУГОЙ скрипт — install.sh (reverse-proxy / зеркало).
#
# Безопасно: отдельный свободный порт, изолированный Docker-контейнер, не трогает
# чужие сервисы; обязательная авторизация + фильтр «только TMDB» (не открытый
# релей); генерирует скрипт удаления.
#
set -uo pipefail

if [[ -t 1 ]]; then
  C_RST=$'\e[0m'; C_B=$'\e[1m'; C_R=$'\e[31m'; C_G=$'\e[32m'
  C_Y=$'\e[33m'; C_BL=$'\e[34m'; C_C=$'\e[36m'; C_DIM=$'\e[2m'
else C_RST=; C_B=; C_R=; C_G=; C_Y=; C_BL=; C_C=; C_DIM=; fi
say()  { printf '%s\n' "$*"; }
hd()   { printf '\n%s%s%s\n' "$C_B$C_BL" "$*" "$C_RST"; }
ok()   { printf '%s✔%s %s\n' "$C_G" "$C_RST" "$*"; }
warn() { printf '%s!%s %s\n' "$C_Y" "$C_RST" "$*"; }
err()  { printf '%s✖%s %s\n' "$C_R" "$C_RST" "$*" >&2; }
dim()  { printf '%s%s%s\n' "$C_DIM" "$*" "$C_RST"; }
ask() {
  local q="$1" def="${2:-}" ans
  if [[ -n "$def" ]]; then read -r -p "$(printf '%s%s%s [%s]: ' "$C_C" "$q" "$C_RST" "$def")" ans || true
  else read -r -p "$(printf '%s%s%s: ' "$C_C" "$q" "$C_RST")" ans || true; fi
  printf '%s' "${ans:-$def}"
}
yesno() {
  local q="$1" def="${2:-N}" ans hint="[y/N]"
  [[ "${def^^}" == "Y" ]] && hint="[Y/n]"
  read -r -p "$(printf '%s%s%s %s ' "$C_C" "$q" "$C_RST" "$hint")" ans || true
  ans="${ans:-$def}"; [[ "${ans,,}" == y* ]]
}

TS="$(date +%Y%m%d-%H%M%S)"
CONTAINER="tmdb-forward-proxy"
IMAGE="tmdb-forward-proxy:local"
DIR="/opt/tmdb-forward-proxy"
CAND_PORTS=(8080 8088 8118 8888 3128 8090 9080 9088)
SS=""

detect_ss() { command -v ss >/dev/null 2>&1 && SS="ss"; command -v netstat >/dev/null 2>&1 && [[ -z "$SS" ]] && SS="netstat"; return 0; }
port_busy() {
  local p="$1"
  if [[ "$SS" == "ss" ]]; then ss -tlnH "( sport = :$p )" 2>/dev/null | grep -q .
  elif [[ "$SS" == "netstat" ]]; then netstat -tln 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$p$"
  else (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null && { exec 3>&- 3<&-; return 0; } || return 1; fi
}
who_holds() { [[ "$SS" == "ss" ]] || { echo "?"; return; }; ss -tlnpH "( sport = :$1 )" 2>/dev/null | sed -E 's/.*users:\(\("([^"]+)".*/\1/' | head -n1; }
pick_port() { local p; for p in "${CAND_PORTS[@]}"; do port_busy "$p" || { echo "$p"; return; }; done; echo 8080; }

gen_password() { tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 16 || echo "tmdb$(date +%s)"; }

write_uninstaller() {
  mkdir -p "$DIR"
  local out="$DIR/uninstall.sh"
  cat > "$out" <<EOF
#!/usr/bin/env bash
echo "Удаляю контейнер $CONTAINER ..."
docker rm -f "$CONTAINER" 2>/dev/null || true
docker rmi "$IMAGE" 2>/dev/null || true
echo "Каталог $DIR оставлен (rm -rf $DIR если нужно)."
echo "Готово. Другие сервисы не затронуты."
EOF
  chmod +x "$out"; ok "Скрипт удаления: $out"
}

main() {
  hd "TMDB forward-прокси (tinyproxy) — безопасная установка для NUM"
  dim "Для поля NUM «свой прокси-сервер» (host/port/http/имя/пароль). Не ломает существующее."

  [[ "${EUID:-$(id -u)}" -eq 0 ]] || { err "Нужны root-права. Запусти через sudo."; exit 1; }
  detect_ss

  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    err "Нужен работающий Docker (этот установщик собирает изолированный контейнер)."
    dim "Поставь docker и запусти снова, либо настрой tinyproxy вручную."
    exit 1
  fi
  ok "Docker доступен"

  # порт
  local sugg; sugg="$(pick_port)"
  hd "Порт прокси"
  dim "Предлагаю свободный порт (80/443 не предлагаются)."
  local PORT
  while :; do
    PORT="$(ask 'Порт' "$sugg")"
    [[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT>=1 && PORT<=65535 )) || { warn "Некорректный порт."; continue; }
    port_busy "$PORT" && { warn "Порт $PORT занят ($(who_holds "$PORT")). Другой."; continue; }
    break
  done

  # авторизация (обязательна)
  hd "Авторизация (обязательна — иначе открытый прокси растащат боты)"
  local USERNAME PASSWORD
  USERNAME="$(ask 'Имя пользователя' 'tmdb')"
  local defpass; defpass="$(gen_password)"
  PASSWORD="$(ask 'Пароль (Enter — сгенерировать)' "$defpass")"
  case "$PASSWORD" in *" "*) warn "Пароль с пробелом не поддерживается tinyproxy — заменяю на сгенерированный."; PASSWORD="$defpass";; esac

  if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER"; then
    warn "Контейнер '$CONTAINER' уже существует."
    yesno "Удалить старый и пересоздать?" "N" && docker rm -f "$CONTAINER" >/dev/null && ok "Старый удалён" || { warn "Выходим."; exit 0; }
  fi

  hd "План"
  say "  • контейнер:  ${C_B}$CONTAINER${C_RST} (tinyproxy на alpine, --restart unless-stopped)"
  say "  • порт:       ${C_B}0.0.0.0:$PORT${C_RST}"
  say "  • доступ:     логин ${C_B}$USERNAME${C_RST} + пароль (обязательно), хосты — только TMDB"
  say "  • файлы:      ${C_B}$DIR/build/${C_RST}; чужие сервисы НЕ затрагиваются"
  echo
  yesno "Собрать и запустить?" "Y" || { warn "Отменено."; exit 0; }

  mkdir -p "$DIR/build"
  cat > "$DIR/build/tinyproxy.conf" <<EOF
Port 8888
Listen 0.0.0.0
Timeout 600
User nobody
Group nobody
LogLevel Warning
MaxClients 200
StartServers 5
BasicAuth $USERNAME $PASSWORD
ConnectPort 443
ConnectPort 80
Filter "/etc/tinyproxy/filter"
FilterDefaultDeny Yes
FilterExtended On
FilterCaseSensitive Off
EOF
  cat > "$DIR/build/filter" <<'EOF'
(^|\.)themoviedb\.org$
(^|\.)tmdb\.org$
EOF
  cat > "$DIR/build/Dockerfile" <<'EOF'
FROM alpine:3.20
RUN apk add --no-cache tinyproxy
COPY tinyproxy.conf /etc/tinyproxy/tinyproxy.conf
COPY filter /etc/tinyproxy/filter
CMD ["tinyproxy","-d","-c","/etc/tinyproxy/tinyproxy.conf"]
EOF

  hd "Сборка образа"
  if ! docker build -q -t "$IMAGE" "$DIR/build" >/dev/null; then
    err "Сборка не удалась (нужен интернет для apk). Ничего чужого не тронуто."; exit 1
  fi
  ok "Образ собран"

  if ! docker run -d --name "$CONTAINER" --restart unless-stopped -p "${PORT}:8888" "$IMAGE" >/dev/null; then
    err "Не удалось запустить контейнер. Ничего чужого не тронуто."; exit 1
  fi
  ok "Контейнер запущен"
  write_uninstaller

  # проверка
  hd "Проверка"
  sleep 1
  local code
  code="$(curl -s -m 12 -x "http://${USERNAME}:${PASSWORD}@127.0.0.1:${PORT}" "https://api.themoviedb.org/3/configuration" -o /dev/null -w '%{http_code}' 2>/dev/null || echo 000)"
  if [[ "$code" =~ ^(200|401)$ ]]; then ok "TMDB через forward-прокси доступен (HTTP $code)"
  else warn "TMDB через прокси: HTTP $code — нода может не видеть TMDB (в РФ режут) или нет интернета у контейнера"; fi

  # внешний IP
  local ip; ip="$(curl -s --max-time 4 ifconfig.me 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}')"
  [[ -z "$ip" ]] && ip="<IP_СЕРВЕРА>"

  hd "Готово ✅  Forward-прокси поднят"
  say "  ${C_B}Впиши в NUM (Настройки TMDB → использовать свой прокси-сервер):${C_RST}"
  say "   • Прокси хост / IP : ${C_G}$ip${C_RST}"
  say "   • Порт            : ${C_G}$PORT${C_RST}"
  say "   • Тип прокси      : ${C_G}HTTP${C_RST}"
  say "   • Имя             : ${C_G}$USERNAME${C_RST}"
  say "   • Пароль          : ${C_G}$PASSWORD${C_RST}"
  echo
  dim  "  «Сервер Api Tmdb» и «Сервер изображений» оставь по умолчанию (Tmdb)."
  dim  "  Docker публикует порт сам (обычно в обход ufw), отдельно открывать не нужно."
  dim  "  Если клиент всё же не достучится — проверь фаервол: ufw allow $PORT/tcp."
  echo
  say "  Откатить: ${C_B}sudo bash $DIR/uninstall.sh${C_RST}"
}
main "$@"
