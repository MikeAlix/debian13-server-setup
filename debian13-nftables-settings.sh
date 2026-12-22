#!/usr/bin/env bash
# =============================================================================
#  debian13-nftables-settings.sh
#  Управление nftables для Debian 13: открытие/закрытие портов, DNAT-проброс
#  портов во внутреннюю сеть Incus и базовые правила безопасности.
#
#  Скрипт не изменяет таблицу Incus inet incus и не пересоздаёт базовую
#  таблицу inet debian13_setup. Порты добавляются в input базовой таблицы
#  отдельными правилами с комментариями, NAT и security — в собственную
#  таблицу inet debian13_settings, подключаемую через /etc/nftables.d.
# =============================================================================

set -Eeuo pipefail
umask 077

SCRIPT_VERSION="1.1.0"

STATE_DIR="/etc/debian13-nftables-settings"
PORTS_FILE="${STATE_DIR}/ports.conf"
FORWARDS_FILE="${STATE_DIR}/forwards.conf"
NFT_DIR="/etc/nftables.d"
INCLUDE_FILE="${NFT_DIR}/90-debian13-settings.nft"
NFT_CONFIG="/etc/nftables.conf"
OPEN_COMMENT_PREFIX="d13ns-open:"

if [[ -t 1 ]]; then
  C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
  C_BLUE=$'\e[34m'; C_BOLD=$'\e[1m'; C_RESET=$'\e[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_BOLD=""; C_RESET=""
fi

info() { printf '%s[*]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
debian13-nftables-settings.sh — управление nftables для Debian 13

Использование:
  sudo bash debian13-nftables-settings.sh                 # интерактивное меню
  sudo bash debian13-nftables-settings.sh <команда> ...   # CLI для автоматизации

Интерактивный режим:
  menu, interactive                   Открыть меню (также без аргументов)

Порты:
  open <port>[/tcp|udp] [tcp|udp]    Открыть входящий порт (по умолчанию tcp)
  close <port>[/tcp|udp] [tcp|udp]   Закрыть порт, открытый этим скриптом
  ports                              Показать дополнительные открытые порты

Проброс портов (DNAT, IPv4):
  forward add <tcp|udp> <внешний_порт> <ip_назначения>:<порт> [--iface IFACE]
  forward del <tcp|udp> <внешний_порт> [--iface IFACE]
  forward list

Настройки и безопасность:
  apply       Применить сохранённые порты, пробросы и правила безопасности
  security    Применить правила безопасности (входят также в apply)
  status      Показать состояние таблиц, портов и пробросов

Примеры:
  sudo bash debian13-nftables-settings.sh              # меню с подсказками
  sudo bash debian13-nftables-settings.sh open 8080
  sudo bash debian13-nftables-settings.sh open 443/tcp
  sudo bash debian13-nftables-settings.sh open 51820/udp
  sudo bash debian13-nftables-settings.sh close 8080
  sudo bash debian13-nftables-settings.sh forward add tcp 8080 10.10.0.25:80
  sudo bash debian13-nftables-settings.sh forward add udp 51820 10.10.0.30:51820 --iface eth0
  sudo bash debian13-nftables-settings.sh forward del tcp 8080
  sudo bash debian13-nftables-settings.sh forward list
  sudo bash debian13-nftables-settings.sh status

Важно:
  - Требуется базовая таблица inet debian13_setup, созданная
    debian13-server-setup.sh.
  - Команды open/close управляют только портами, открытыми этим скриптом.
    SSH-порты и порты из debian13-server-setup.sh остаются под управлением
    debian13-server-setup.sh.
  - Таблица Incus inet incus не изменяется. Для проброса нужен включённый
    forwarding и доступный маршрут до внутреннего IP Incus.
  - Внешний интерфейс для проброса определяется по default route; при
    нескольких маршрутах укажите его в меню или через --iface.
EOF
}

require_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Запустите скрипт от root (sudo bash $0 ...)."
}

require_nft() {
  command -v nft >/dev/null 2>&1 || die "Команда nft не найдена (пакет nftables)."
}

base_table_present() {
  nft list table inet debian13_setup >/dev/null 2>&1
}

settings_table_present() {
  nft list table inet debian13_settings >/dev/null 2>&1
}

normalize_port() {
  local value="$1"
  [[ "$value" =~ ^[0-9]{1,5}$ ]] || return 1
  value=$((10#$value))
  (( value >= 1 && value <= 65535 )) || return 1
  printf '%s' "$value"
}

validate_proto() {
  [[ "$1" == "tcp" || "$1" == "udp" ]]
}

validate_iface() {
  local iface="$1"
  [[ "$iface" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]] || return 1
  ip link show dev "$iface" >/dev/null 2>&1
}

validate_ipv4() {
  local ip="$1" a b c d octet
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r a b c d <<< "$ip"
  for octet in "$a" "$b" "$c" "$d"; do
    [[ "$octet" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    (( 10#$octet <= 255 )) || return 1
  done
  # Не разрешаем unspecified, loopback и multicast/broadcast в качестве цели.
  (( 10#$a != 0 && 10#$a != 127 && 10#$a < 224 )) || return 1
  return 0
}

detect_wan_iface() {
  local iface=""
  iface=$(ip -4 route show default 2>/dev/null \
    | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
  if [[ -z "$iface" ]]; then
    iface=$(ip -6 route show default 2>/dev/null \
      | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
  fi
  [[ -n "$iface" ]] || return 1
  printf '%s' "$iface"
}

ensure_include() {
  [[ -f "$NFT_CONFIG" ]] || die "Не найден ${NFT_CONFIG}. Сначала настройте firewall через debian13-server-setup.sh."
  if grep -Eq 'include[[:space:]]+"/etc/nftables\.d/[^"]*"' "$NFT_CONFIG" 2>/dev/null; then
    return 0
  fi
  local backup
  backup="${STATE_DIR}/nftables.conf.before-include.$(date +%Y%m%d-%H%M%S).bak"
  cp -a "$NFT_CONFIG" "$backup" || die "Не удалось сохранить резервную копию ${NFT_CONFIG}"
  printf '\n# Managed by debian13-nftables-settings.sh\ninclude "/etc/nftables.d/*.nft"\n' >> "$NFT_CONFIG" \
    || die "Не удалось добавить include в ${NFT_CONFIG}"
  info "В ${NFT_CONFIG} добавлен include /etc/nftables.d/*.nft (бэкап: ${backup})"
}

ensure_ready() {
  require_root
  require_nft
  command -v ip >/dev/null 2>&1 || die "Команда ip не найдена (пакет iproute2)."
  base_table_present || die "Таблица inet debian13_setup не найдена. Сначала запустите debian13-server-setup.sh."
  install -d -m 700 "$STATE_DIR" || die "Не удалось создать ${STATE_DIR}"
  install -d -m 755 "$NFT_DIR" || die "Не удалось создать ${NFT_DIR}"
  [[ -f "$PORTS_FILE" ]] || : >> "$PORTS_FILE" || die "Не удалось создать ${PORTS_FILE}"
  [[ -f "$FORWARDS_FILE" ]] || : >> "$FORWARDS_FILE" || die "Не удалось создать ${FORWARDS_FILE}"
  chmod 600 "$PORTS_FILE" "$FORWARDS_FILE" || die "Не удалось выставить права на файлы состояния"
  ensure_include
}

load_ports() {
  PORTS=()
  local proto port
  [[ -f "$PORTS_FILE" ]] || return 0
  while read -r proto port; do
    if [[ -z "$proto" && -z "$port" ]]; then continue; fi
    if validate_proto "$proto" && [[ "$port" =~ ^[0-9]+$ ]]; then
      PORTS+=("${proto} ${port}")
    fi
  done < "$PORTS_FILE"
}

save_ports() {
  local tmp
  tmp=$(mktemp "${STATE_DIR}/.ports.XXXXXX") || return 1
  if (( ${#PORTS[@]} > 0 )); then
    printf '%s\n' "${PORTS[@]}" | sort -u > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    : > "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$PORTS_FILE"
}

load_forwards() {
  FORWARDS=()
  local proto ext_port iface target_ip target_port
  [[ -f "$FORWARDS_FILE" ]] || return 0
  while read -r proto ext_port iface target_ip target_port; do
    if [[ -z "$proto" && -z "$ext_port" && -z "$iface" && -z "$target_ip" && -z "$target_port" ]]; then
      continue
    fi
    if validate_proto "$proto" \
       && [[ "$ext_port" =~ ^[0-9]+$ ]] \
       && [[ "$iface" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]] \
       && [[ "$target_ip" =~ ^[0-9.]+$ ]] \
       && [[ "$target_port" =~ ^[0-9]+$ ]]; then
      FORWARDS+=("${proto} ${ext_port} ${iface} ${target_ip} ${target_port}")
    fi
  done < "$FORWARDS_FILE"
}

save_forwards() {
  local tmp
  tmp=$(mktemp "${STATE_DIR}/.forwards.XXXXXX") || return 1
  if (( ${#FORWARDS[@]} > 0 )); then
    printf '%s\n' "${FORWARDS[@]}" | sort -u > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    : > "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$FORWARDS_FILE"
}

parse_port_command() {
  [[ $# -ge 1 && $# -le 2 ]] || die "Укажите порт: <port>[/tcp|udp] [tcp|udp]."
  local spec="$1" extra="${2:-}" p="" inproto=""
  PROTO=""
  if [[ -n "$extra" ]]; then
    validate_proto "$extra" || die "Протокол должен быть tcp или udp: ${extra}"
    PROTO="$extra"
  fi
  if [[ "$spec" == */* ]]; then
    p="${spec%%/*}"
    inproto="${spec#*/}"
    validate_proto "$inproto" || die "Протокол должен быть tcp или udp: ${inproto}"
    if [[ -n "$PROTO" && "$PROTO" != "$inproto" ]]; then
      die "Протокол указан дважды и не совпадает: ${spec} и ${extra}"
    fi
    PROTO="$inproto"
  else
    p="$spec"
  fi
  [[ -n "$PROTO" ]] || PROTO="tcp"
  PORT=$(normalize_port "$p") || die "Некорректный порт: ${p} (ожидается 1..65535)"
}

generate_settings_file() {
  local path="$1"
  local entry proto ext_port iface target_ip target_port port
  {
    cat <<'EOF'
#!/usr/sbin/nft -f
# Managed by debian13-nftables-settings.sh
# Таблица Incus inet incus не изменяется.

table inet debian13_settings
delete table inet debian13_settings

table inet debian13_settings {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
EOF
    if (( ${#FORWARDS[@]} > 0 )); then
      for entry in "${FORWARDS[@]}"; do
        read -r proto ext_port iface target_ip target_port <<< "$entry"
        printf '        iifname "%s" meta nfproto ipv4 %s dport %s dnat ip to %s:%s comment "d13ns-fwd:%s:%s"\n' \
          "$iface" "$proto" "$ext_port" "$target_ip" "$target_port" "$proto" "$ext_port"
      done
    fi
    cat <<'EOF'
    }

    chain security_input {
        type filter hook input priority 10; policy accept;

        ct state invalid drop
        iifname != "lo" ip saddr 127.0.0.0/8 drop
        iifname != "lo" ip6 saddr ::1 drop

        # Отбрасываем NULL, XMAS и заведомо некорректные комбинации TCP-флагов.
        tcp flags & (fin|syn|rst|psh|ack|urg) == 0 drop
        tcp flags & (fin|syn|rst|psh|ack|urg) == (fin|psh|urg) drop
        tcp flags & (fin|syn) == (fin|syn) drop
        tcp flags & (syn|rst) == (syn|rst) drop

        # Ограничиваем ICMP ping, не затрагивая важные ICMP-ошибки и NDP/RA.
        icmp type echo-request limit rate 5/second burst 10 packets accept
        icmp type echo-request drop
        icmpv6 type echo-request limit rate 5/second burst 10 packets accept
        icmpv6 type echo-request drop
    }

    chain security_forward {
        type filter hook forward priority 10; policy accept;
        ct state invalid drop
    }
}
EOF
    if (( ${#PORTS[@]} > 0 )); then
      printf '\n# Дополнительные порты в input базовой таблицы inet debian13_setup\n'
      for entry in "${PORTS[@]}"; do
        read -r proto port <<< "$entry"
        printf 'add rule inet debian13_setup input %s dport %s accept comment "d13ns-open:%s/%s"\n' \
          "$proto" "$port" "$port" "$proto"
      done
    fi
  } > "$path"
}

collect_open_rule_handles() {
  nft -a list chain inet debian13_setup input 2>/dev/null \
    | grep -F "$OPEN_COMMENT_PREFIX" \
    | sed -n 's/.*# handle \([0-9][0-9]*\).*/\1/p' || true
}

apply_settings() {
  ensure_ready
  load_ports
  load_forwards

  local persistent_tmp runtime_tmp backup_file="" handles="" handle
  persistent_tmp=$(mktemp "${NFT_DIR}/.90-debian13-settings.XXXXXX") \
    || die "Не удалось создать временный файл настроек nftables"
  runtime_tmp=$(mktemp "${STATE_DIR}/.runtime-rules.XXXXXX") \
    || { rm -f "$persistent_tmp"; die "Не удалось создать временный файл применения правил"; }

  generate_settings_file "$persistent_tmp" \
    || { rm -f "$persistent_tmp" "$runtime_tmp"; die "Не удалось сформировать правила nftables"; }
  chmod 644 "$persistent_tmp" || { rm -f "$persistent_tmp" "$runtime_tmp"; die "Не удалось выставить права на файл настроек"; }

  handles=$(collect_open_rule_handles)
  {
    while IFS= read -r handle; do
      [[ -n "$handle" ]] || continue
      printf 'delete rule inet debian13_setup input handle %s\n' "$handle"
    done <<< "$handles"
    cat "$persistent_tmp"
  } > "$runtime_tmp"

  if ! nft -c -f "$runtime_tmp" >/dev/null 2>&1; then
    nft -c -f "$runtime_tmp" >&2 || true
    rm -f "$persistent_tmp" "$runtime_tmp"
    die "nftables: проверка конфигурации не прошла; действующие правила не изменены"
  fi

  if [[ -f "$INCLUDE_FILE" ]]; then
    backup_file=$(mktemp "${STATE_DIR}/.include-backup.XXXXXX") \
      || { rm -f "$persistent_tmp" "$runtime_tmp"; die "Не удалось создать резервную копию include-файла"; }
    cp -a "$INCLUDE_FILE" "$backup_file" \
      || { rm -f "$persistent_tmp" "$runtime_tmp" "$backup_file"; die "Не удалось сохранить резервную копию include-файла"; }
  fi

  mv -f "$persistent_tmp" "$INCLUDE_FILE" \
    || { rm -f "$persistent_tmp" "$runtime_tmp" "$backup_file"; die "Не удалось записать ${INCLUDE_FILE}"; }
  if ! nft -f "$runtime_tmp"; then
    if [[ -n "$backup_file" ]]; then mv -f "$backup_file" "$INCLUDE_FILE" || true; fi
    rm -f "$runtime_tmp"
    die "nftables: не удалось применить правила; действующая конфигурация не изменена"
  fi
  rm -f "$runtime_tmp" "$backup_file"
  ok "nftables применены: портов ${#PORTS[@]}, пробросов ${#FORWARDS[@]}, security rules включены"
}

cmd_open() {
  parse_port_command "$@"
  ensure_ready
  load_ports
  local entry="${PROTO} ${PORT}" found=0 item
  for item in "${PORTS[@]:-}"; do
    if [[ "$item" == "$entry" ]]; then found=1; break; fi
  done
  if [[ "$found" == "0" ]]; then
    PORTS+=("$entry")
    save_ports || die "Не удалось сохранить список портов"
  fi
  apply_settings
  if [[ "$found" == "1" ]]; then
    ok "Порт ${PORT}/${PROTO} уже открыт этим скриптом"
  else
    ok "Порт ${PORT}/${PROTO} открыт"
  fi
}

cmd_close() {
  parse_port_command "$@"
  ensure_ready
  load_ports
  local entry="${PROTO} ${PORT}" found=0 item
  local -a next=()
  for item in "${PORTS[@]:-}"; do
    [[ -n "$item" ]] || continue
    if [[ "$item" == "$entry" ]]; then
      found=1
    else
      next+=("$item")
    fi
  done
  if [[ "$found" == "0" ]]; then
    info "Порт ${PORT}/${PROTO} не открывался этим скриптом; базовые правила не изменяю."
    return 0
  fi
  if (( ${#next[@]} > 0 )); then PORTS=("${next[@]}"); else PORTS=(); fi
  save_ports || die "Не удалось сохранить список портов"
  apply_settings
  ok "Порт ${PORT}/${PROTO} закрыт"
}

cmd_ports() {
  require_root
  load_ports
  printf 'Дополнительные открытые порты (debian13-nftables-settings):\n'
  if (( ${#PORTS[@]} == 0 )); then
    printf '  нет\n'
    return 0
  fi
  local entry proto port
  for entry in "${PORTS[@]}"; do
    read -r proto port <<< "$entry"
    printf '  %s/%s\n' "$port" "$proto"
  done
}

cmd_forward_add() {
  local proto="" ext_port="" target="" iface="" p="" ep="" iif="" tip="" tport="" entry=""
  local -a pos=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --iface) [[ $# -ge 2 ]] || die "--iface требует имя интерфейса"; iface="$2"; shift 2 ;;
      --iface=*) iface="${1#*=}"; shift ;;
      -*) die "Неизвестная опция: $1" ;;
      *) pos+=("$1"); shift ;;
    esac
  done
  [[ ${#pos[@]} -eq 3 ]] || die "Использование: forward add <tcp|udp> <внешний_порт> <ip_назначения>:<порт> [--iface IFACE]"
  proto="${pos[0]}"; ext_port="${pos[1]}"; target="${pos[2]}"
  validate_proto "$proto" || die "Протокол должен быть tcp или udp: ${proto}"
  ext_port=$(normalize_port "$ext_port") || die "Некорректный внешний порт: ${pos[1]}"
  [[ "$target" != *:*:* ]] || die "IPv6-адрес назначения пока не поддерживается; укажите IPv4."
  [[ "$target" == *:* ]] || die "Цель должна быть в формате <ip_назначения>:<порт>, например 10.10.0.25:80"
  tip="${target%:*}"; tport="${target##*:}"
  validate_ipv4 "$tip" || die "Некорректный IPv4-адрес назначения: ${tip}"
  tport=$(normalize_port "$tport") || die "Некорректный внутренний порт: ${target##*:}"

  if [[ -z "$iface" ]]; then
    iface=$(detect_wan_iface) || die "Не удалось определить внешний интерфейс по default route. Укажите --iface явно."
  fi
  validate_iface "$iface" || die "Интерфейс не найден или имеет некорректное имя: ${iface}"

  ensure_ready
  load_forwards
  entry="${proto} ${ext_port} ${iface} ${tip} ${tport}"
  for existing in "${FORWARDS[@]:-}"; do
    [[ -n "$existing" ]] || continue
    read -r p ep iif existing_tip existing_tport <<< "$existing"
    if [[ "$p" == "$proto" && "$ep" == "$ext_port" && "$iif" == "$iface" ]]; then
      if [[ "$existing_tip" == "$tip" && "$existing_tport" == "$tport" ]]; then
        ok "Такой проброс уже настроен: ${iface}:${ext_port}/${proto} -> ${tip}:${tport}"
        return 0
      fi
      die "Проброс ${proto}/${ext_port} на ${iface} уже настроен на ${existing_tip}:${existing_tport}. Сначала удалите его."
    fi
  done

  FORWARDS+=("$entry")
  save_forwards || die "Не удалось сохранить список пробросов"
  apply_settings
  ok "Проброс добавлен: ${iface}:${ext_port}/${proto} -> ${tip}:${tport}"
}

cmd_forward_del() {
  local proto="" ext_port="" iface="" p="" ep="" iif="" tip="" tport="" item=""
  local -a pos=() next=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --iface) [[ $# -ge 2 ]] || die "--iface требует имя интерфейса"; iface="$2"; shift 2 ;;
      --iface=*) iface="${1#*=}"; shift ;;
      -*) die "Неизвестная опция: $1" ;;
      *) pos+=("$1"); shift ;;
    esac
  done
  [[ ${#pos[@]} -eq 2 ]] || die "Использование: forward del <tcp|udp> <внешний_порт> [--iface IFACE]"
  proto="${pos[0]}"; ext_port="${pos[1]}"
  validate_proto "$proto" || die "Протокол должен быть tcp или udp: ${proto}"
  ext_port=$(normalize_port "$ext_port") || die "Некорректный внешний порт: ${pos[1]}"
  if [[ -n "$iface" ]]; then validate_iface "$iface" || die "Интерфейс не найден: ${iface}"; fi

  ensure_ready
  load_forwards
  local found=0
  for item in "${FORWARDS[@]:-}"; do
    [[ -n "$item" ]] || continue
    read -r p ep iif tip tport <<< "$item"
    if [[ "$p" == "$proto" && "$ep" == "$ext_port" ]] && { [[ -z "$iface" ]] || [[ "$iif" == "$iface" ]]; }; then
      found=1
    else
      next+=("$item")
    fi
  done
  if [[ "$found" == "0" ]]; then
    info "Проброс ${proto}/${ext_port} не найден."
    return 0
  fi
  if (( ${#next[@]} > 0 )); then FORWARDS=("${next[@]}"); else FORWARDS=(); fi
  save_forwards || die "Не удалось сохранить список пробросов"
  apply_settings
  ok "Проброс ${proto}/${ext_port} удалён"
}

cmd_forward_list() {
  require_root
  load_forwards
  printf 'Пробросы портов (DNAT, IPv4):\n'
  if (( ${#FORWARDS[@]} == 0 )); then
    printf '  нет\n'
    return 0
  fi
  printf '  %-5s %-8s %-10s %s\n' "PROTO" "EXT" "IFACE" "TARGET"
  local proto ext_port iface target_ip target_port
  for item in "${FORWARDS[@]}"; do
    read -r proto ext_port iface target_ip target_port <<< "$item"
    printf '  %-5s %-8s %-10s %s:%s\n' "$proto" "$ext_port" "$iface" "$target_ip" "$target_port"
  done
}

cmd_forward() {
  local action="${1:-}"
  [[ -n "$action" ]] || die "Использование: forward <add|del|list> ..."
  shift
  case "$action" in
    add) cmd_forward_add "$@" ;;
    del|delete|remove) cmd_forward_del "$@" ;;
    list|ls)
      [[ $# -eq 0 ]] || die "Команда forward list не принимает аргументы"
      cmd_forward_list
      ;;
    *) die "Неизвестное действие forward: ${action} (ожидается add, del или list)" ;;
  esac
}

cmd_status() {
  require_root
  require_nft
  load_ports
  load_forwards
  local base_state="отсутствует" settings_state="отсутствует" item proto port iface tip tport
  if base_table_present; then base_state="активна"; fi
  if settings_table_present; then settings_state="активна"; fi

  printf '\n%s=== debian13-nftables-settings ===%s\n' "$C_BOLD" "$C_RESET"
  printf '  Базовая таблица inet debian13_setup: %s\n' "$base_state"
  printf '  Таблица настроек inet debian13_settings: %s\n' "$settings_state"
  printf '  Дополнительные порты:\n'
  if (( ${#PORTS[@]} == 0 )); then
    printf '    нет\n'
  else
    for item in "${PORTS[@]}"; do
      read -r proto port <<< "$item"
      printf '    %s/%s\n' "$port" "$proto"
    done
  fi
  printf '  Пробросы DNAT:\n'
  if (( ${#FORWARDS[@]} == 0 )); then
    printf '    нет\n'
  else
    for item in "${FORWARDS[@]}"; do
      read -r proto ext_port iface tip tport <<< "$item"
      printf '    %s/%s (%s) -> %s:%s\n' "$ext_port" "$proto" "$iface" "$tip" "$tport"
    done
  fi
  printf '  Security rules: входят в таблицу inet debian13_settings\n'
  printf '  Состояние: %s\n' "$STATE_DIR"
  printf '  Include: %s\n' "$INCLUDE_FILE"
}

prompt_value() {
  local prompt="$1" def="${2:-}" answer=""
  if [[ -n "$def" ]]; then
    read -r -p "${prompt} [${def}]: " answer || return 1
    answer="${answer:-$def}"
  else
    read -r -p "${prompt}: " answer || return 1
  fi
  printf '%s' "$answer"
}

prompt_port_interactive() {
  local prompt="$1" answer
  while true; do
    answer=$(prompt_value "$prompt") || return 1
    if [[ "$answer" =~ ^[0-9]{1,5}$ ]] && (( 10#$answer >= 1 && 10#$answer <= 65535 )); then
      printf '%s' "$((10#$answer))"
      return 0
    fi
    warn "Введите целое число от 1 до 65535."
  done
}

prompt_proto_interactive() {
  local answer
  while true; do
    answer=$(prompt_value "Протокол (tcp/udp)" "tcp") || return 1
    answer="${answer,,}"
    if validate_proto "$answer"; then
      printf '%s' "$answer"
      return 0
    fi
    warn "Протокол должен быть tcp или udp."
  done
}

prompt_target_interactive() {
  local target tip tport
  while true; do
    target=$(prompt_value "IP:порт назначения (например 10.10.0.25:80)") || return 1
    if [[ "$target" == *:*:* ]]; then
      warn "IPv6-адрес назначения пока не поддерживается; введите IPv4."
      continue
    fi
    if [[ "$target" != *:* ]]; then
      warn "Формат должен быть IP:порт, например 10.10.0.25:80."
      continue
    fi
    tip="${target%:*}"
    tport="${target##*:}"
    if ! validate_ipv4 "$tip"; then
      warn "Некорректный IPv4-адрес назначения: ${tip}"
      continue
    fi
    if ! tport=$(normalize_port "$tport"); then
      warn "Некорректный порт назначения: ${target##*:}"
      continue
    fi
    printf '%s:%s' "$tip" "$tport"
    return 0
  done
}

prompt_iface_interactive() {
  local detected answer
  detected=$(detect_wan_iface 2>/dev/null || true)
  while true; do
    answer=$(prompt_value "Внешний интерфейс" "$detected") || return 1
    if validate_iface "$answer"; then
      printf '%s' "$answer"
      return 0
    fi
    warn "Интерфейс '${answer}' не найден. Укажите существующий внешний интерфейс."
  done
}

menu_open_port() {
  local port proto
  port=$(prompt_port_interactive "Порт") || return 1
  proto=$(prompt_proto_interactive) || return 1
  ( cmd_open "$port" "$proto" )
}

menu_close_port() {
  local port proto
  ( cmd_ports )
  port=$(prompt_port_interactive "Какой порт закрыть") || return 1
  proto=$(prompt_proto_interactive) || return 1
  ( cmd_close "$port" "$proto" )
}

menu_add_forward() {
  local proto ext_port target iface
  proto=$(prompt_proto_interactive) || return 1
  ext_port=$(prompt_port_interactive "Внешний порт") || return 1
  target=$(prompt_target_interactive) || return 1
  iface=$(prompt_iface_interactive) || return 1
  ( cmd_forward_add "$proto" "$ext_port" "$target" --iface "$iface" )
}

menu_del_forward() {
  local proto ext_port iface
  local -a args=()
  ( cmd_forward_list )
  load_forwards
  if (( ${#FORWARDS[@]} == 0 )); then
    info "Пробросов нет — удалять нечего."
    return 0
  fi
  proto=$(prompt_proto_interactive) || return 1
  ext_port=$(prompt_port_interactive "Внешний порт") || return 1
  while true; do
    iface=$(prompt_value "Интерфейс (Enter — удалить для всех интерфейсов)") || return 1
    if [[ -z "$iface" ]] || validate_iface "$iface"; then break; fi
    warn "Интерфейс '${iface}' не найден."
  done
  args=("$proto" "$ext_port")
  if [[ -n "$iface" ]]; then args+=(--iface "$iface"); fi
  ( cmd_forward_del "${args[@]}" )
}

press_enter() {
  read -r -p "Нажмите Enter для продолжения..." || true
}

interactive_menu() {
  require_root
  require_nft
  local choice
  while true; do
    printf '\n%s=== debian13-nftables-settings: меню ===%s\n' "$C_BOLD" "$C_RESET"
    cat <<'EOF'
  1) Открыть порт
  2) Закрыть порт
  3) Показать открытые порты
  4) Добавить проброс порта (DNAT в сеть Incus)
  5) Удалить проброс порта
  6) Показать пробросы
  7) Применить настройки и security-правила
  8) Статус
  0) Выход
EOF
    read -r -p "Выберите действие [0-8]: " choice || { printf '\n'; break; }
    case "$choice" in
      1) menu_open_port || true ;;
      2) menu_close_port || true ;;
      3) ( cmd_ports ) || true ;;
      4) menu_add_forward || true ;;
      5) menu_del_forward || true ;;
      6) ( cmd_forward_list ) || true ;;
      7) ( apply_settings && ok "security: правила безопасности включены" ) || true ;;
      8) ( cmd_status ) || true ;;
      0|q|Q|exit|выход) break ;;
      *) warn "Нет такого пункта меню." ;;
    esac
    if [[ "$choice" == "0" || "$choice" == "q" || "$choice" == "Q" || "$choice" == "exit" || "$choice" == "выход" ]]; then
      break
    fi
    press_enter
  done
}

main() {
  local command="${1:-}"
  case "$command" in
    "")
      if [[ -t 0 && -t 1 ]]; then
        interactive_menu
      else
        usage >&2
        exit 2
      fi
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --version)
      printf 'debian13-nftables-settings %s\n' "$SCRIPT_VERSION"
      exit 0
      ;;
    menu|interactive)
      shift
      [[ $# -eq 0 ]] || die "Команда ${command} не принимает аргументы"
      interactive_menu
      ;;
    open) shift; cmd_open "$@" ;;
    close) shift; cmd_close "$@" ;;
    ports) shift; [[ $# -eq 0 ]] || die "Команда ports не принимает аргументы"; cmd_ports ;;
    forward) shift; cmd_forward "$@" ;;
    apply) shift; [[ $# -eq 0 ]] || die "Команда apply не принимает аргументы"; apply_settings ;;
    security) shift; [[ $# -eq 0 ]] || die "Команда security не принимает аргументы"; apply_settings; ok "security: правила безопасности включены" ;;
    status) shift; [[ $# -eq 0 ]] || die "Команда status не принимает аргументы"; cmd_status ;;
    *) die "Неизвестная команда: ${command} (см. --help)" ;;
  esac
}

main "$@"
