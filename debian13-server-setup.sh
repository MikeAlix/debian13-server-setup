#!/usr/bin/env bash
# =============================================================================
#  Базовая настройка сервера Debian 13 (trixie), nftables и SSH hardening
#
#  Базовая часть:
#    - apt-get update и apt-get upgrade -y для установленных пакетов;
#    - базовые пакеты и утилиты: mc, nano, htop, net-tools, nftables и др.;
#    - цветной prompt (PS1) в конец .bashrc;
#    - vm.swappiness = 1 через /etc/sysctl.d/99-swappiness.conf.
#    - интерактивное создание /swapfile (размер в ГБ) и запись в /etc/fstab.
#    - unattended-upgrades (security), NTP, sysctl security/network tuning
#      и BBR (если поддерживается ядром).
#    - journald с лимитом из диалога (по умолчанию 500M) и logrotate: daily,
#      maxsize 10% лимита, rotate 7, compress; logrotate.timer каждые 6 часов.
#    - nftables: собственная таблица inet debian13_setup, входящий default
#      drop; таблица Incus inet incus не изменяется;
#    - по желанию — установка Incus LTS 7.0 из Debian backports и btrfs-progs.
#  SSH часть (по умолчанию):
#    - sudo-пользователь, отключение root-логина, один SSH-порт (текущий),
#      fail2ban.
#
#  Примеры:
#    bash debian13-server-setup.sh                         # меню в TTY; без TTY — полная настройка
#    bash debian13-server-setup.sh --action full           # база + SSH-hardening
#    bash debian13-server-setup.sh --menu                  # меню выбора действия
#    bash debian13-server-setup.sh --action swap --swap-size 4
#    bash debian13-server-setup.sh --action incus
#    bash debian13-server-setup.sh --action logging --log-size 1
#    bash debian13-server-setup.sh --action firewall --allow-tcp 443
#    bash debian13-server-setup.sh --base-only             # только база
#    bash debian13-server-setup.sh --base-only --swap-size 2 --yes  # swapfile 2G
#    bash debian13-server-setup.sh --ssh-only              # только SSH-hardening
#    bash debian13-server-setup.sh --ssh-ports "2222"
#    bash debian13-server-setup.sh --admin-user myadmin --admin-pubkey "ssh-ed25519 AAAA..."
#    bash debian13-server-setup.sh --incus                 # установить Incus LTS 7.0
#    bash debian13-server-setup.sh --allow-tcp "443,8443"
#    bash debian13-server-setup.sh --list
#    bash debian13-server-setup.sh --dry-run
# =============================================================================

set -Eeuo pipefail
umask 022
# Не позволяем needrestart автоматически перезапускать ssh/сеть во время apt:
# иначе текущая SSH-сессия может оборваться посреди установки.
export NEEDRESTART_MODE=l

SCRIPT_VERSION="3.15.0"
SETUP_ERRORS=0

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

# ------------------------------ параметры запуска -----------------------------
SSH_PORTS_ARG=""
ADMIN_USER_ARG=""
SSH_KEYS_ONLY_CLI=""
ASSUME_YES=0
ALLOW_UNVERIFIED_SSH=0
SKIP_LOCALE_CONFIG=0
DRY_RUN=0
DRY_RUN_DIR=""
LIST_ONLY=0
MANAGE_FIREWALL=1
FAIL2BAN=1
SSH_HARDENING=1
BASE_SETUP=1
SWAPPINESS="${SWAPPINESS:-1}"
SWAPPINESS_ARG=""
SWAP_SIZE_ARG=""
SWAP_DEFAULT_GB=2
NO_SWAP=0
SWAPFILE="/swapfile"
AUTO_UPDATES=1
TUNING=1
LOG_LIMIT_GB="${LOG_LIMIT_GB:-0.5}"
LOG_SIZE_ARG=""
LOG_LIMIT_MB=""
LOG_ROTATE_MAXSIZE_MB=""
BASE_ONLY=0
SSH_ONLY=0
INCUS_INSTALL=0
INCUS_ARG=""
ALLOW_TCP_PORTS_ARG=""
ALLOW_UDP_PORTS_ARG=""
ALLOWED_TCP_PORTS=""
ALLOWED_UDP_PORTS=""
FIREWALL_STATE_LOADED=0
INCUS_BRIDGE_NAMES=()
ACTION=""
HAS_CLI_OPTIONS=0
SHOW_MENU=0

# ------------------------------ пути -----------------------------------------
STATE_DIR="/etc/ssh-hardening"
STATE_FILE="${STATE_DIR}/state.env"
FIREWALL_STATE_FILE="${STATE_DIR}/firewall.env"
BACKUP_DIR="/root/ssh-hardening-backups"
LEGACY_GENERATED_KEYS_DIR="/etc/ssh-hardening/generated-keys"
SSH_BACKUP_DIR=""
SSH_CONFIG_DIR="/etc/ssh/sshd_config.d"
SSH_HARDENING_CONF="${SSH_CONFIG_DIR}/00-debian13-server-setup-hardening.conf"
SSH_FORWARDING_CONF="${SSH_CONFIG_DIR}/00-debian13-server-setup-forwarding.conf"
SSH_PORTS_CONF="${SSH_CONFIG_DIR}/10-debian13-server-setup-ports.conf"
SSH_SOCKET_CONF="/etc/systemd/system/ssh.socket.d/99-debian13-server-setup.conf"
FAIL2BAN_JAIL="/etc/fail2ban/jail.d/99-debian13-server-setup-ssh.conf"
NFT_CONFIG="/etc/nftables.conf"
NFT_TABLE_FAMILY="inet"
NFT_TABLE_NAME="debian13_setup"
NFT_TABLE="${NFT_TABLE_FAMILY} ${NFT_TABLE_NAME}"

# ------------------------------ значения по умолчанию ------------------------
ADMIN_USER="debianuser"
ADMIN_PASSWORD=""
ADMIN_PUBKEY=""
ADMIN_GENERATED_KEY=""
GENERATED_SSH_KEY_NAME=""
SKIP_ROOT_KEYS_COPY=0
ADMIN_PASSWORD_SET=0
ADMIN_PASSWORD_GENERATED=0
SSH_PORTS=""
SSH_KEYS_ONLY=0

usage() {
  cat <<'EOF'
Базовая настройка сервера Debian 13, nftables и SSH hardening

Использование:
  bash debian13-server-setup.sh [опции]

Опции:
  --action <name>         Выполнить только одно действие (см. список ниже);
                          без --action в интерактивном TTY открывается меню,
                          с --yes или без TTY выполняется полная настройка
  --only <name>           Синоним --action
  --menu                  Принудительно показать меню выбора действия
  --base-only             Только базовая настройка: пакеты (mc, nano, htop,
                          net-tools и др.), PS1 в .bashrc, vm.swappiness,
                          swap, nftables. Без SSH-hardening
  --no-ssh-hardening      Синоним --base-only
  --ssh-only              Только SSH-hardening и nftables (без apt upgrade,
                          PS1/swap/tuning; ставит минимальные openssh/sudo/nftables/iproute2)
  --swappiness <0..100>   Значение vm.swappiness (0..100; по умолчанию: 1;
                          без флага — интерактивный вопрос)
  --swap-size <GB>        Создать /swapfile (1..128 ГБ); активный /swapfile
                          пересоздаётся, если его размер отличается
                          без интерактивного вопроса (для автоматизации)
  --no-swap               Не создавать swapfile
  --log-size <GB>         Лимит журнала journald в ГБ (0.1..100; по умолчанию
                          0.5); maxsize logrotate = 10% лимита (10..500 МБ)
  --no-auto-updates       Не включать автоматические security-обновления
  --no-tuning             Не применять sysctl/BBR-тюнинг сети и ядра
  --no-locale-config      Не запускать интерактивные dpkg-reconfigure locales/tzdata
  --ssh-ports <list>      SSH-порты через пробел/запятую (явно заданный список
                          заменяет порт; без флага берётся значение из state.env,
                          на чистом сервере — текущий порт sshd)
  --admin-user <name>     Имя sudo-пользователя (по умолчанию: debianuser)
  --admin-password <pass> Пароль sudo-пользователя (иначе спросит/сгенерирует)
  --admin-pubkey <key>    Добавить публичный SSH-ключ администратору
  --ssh-keys-only         Отключить SSH-вход по паролю (нужен ключ у администратора;
                          пароль учётной записи для sudo/консоли всё равно задаётся)
  --ssh-password-auth     Разрешить парольный вход (отменить --ssh-keys-only)
  --allow-unverified-ssh  Разрешить отключение root-логина, даже если вход
                          администратора нельзя проверить автоматически
                          (нужно указать явно; -y его не заменяет)
  --no-fail2ban           Не настраивать fail2ban
  --fail2ban              Включить fail2ban (по умолчанию)
  --incus                 Установить Incus LTS 7.0 из Debian backports
                          (trixie-backports), btrfs-progs для btrfs storage
                          pool и запустить incus.service без вопроса
  --no-incus              Не устанавливать Incus и не задавать вопрос
  --allow-tcp <ports>     Дополнительные входящие TCP-порты (через запятую или
                          пробел); добавляются в сохраняемый список nftables
  --allow-udp <ports>     Дополнительные входящие UDP-порты (через запятую или
                          пробел); добавляются в сохраняемый список nftables
  --no-firewall           Не настраивать nftables (не рекомендуется)
  --dry-run               Показать план, ничего не меняя
  --list                  Показать текущее состояние и выйти
  -y, --yes               Отвечать "да" на подтверждения с ответом "да" по
                          умолчанию (кроме отключения root-логина без проверки
                          входа администратора; Incus без --incus не ставится)
  -h, --help              Показать эту справку
  --version               Показать версию

Действия для --action (--only):
  full                    Полная настройка сервера (по умолчанию)
  base                    Только базовая настройка (как --base-only)
  ssh                     Только SSH-hardening и nftables (как --ssh-only)
  packages                Установить/обновить базовые пакеты
  swap                    Создать или пересоздать /swapfile
  incus                   Установить Incus LTS 7.0 и btrfs-progs
  hostname                Изменить имя хоста (/etc/hostname и /etc/hosts)
  prompt                  Настроить цветной PS1 в .bashrc
  swappiness              Настроить vm.swappiness
  tuning                  Настроить sysctl/BBR-тюнинг
  auto-updates            Настроить unattended-upgrades
  ntp                     Включить синхронизацию времени (systemd-timesyncd)
  logging                 Настроить journald и logrotate
  firewall                Настроить nftables
  fail2ban                Настроить fail2ban sshd jail
  locale                  Настроить locales и часовой пояс

Для выбора отдельного действия с параметрами используйте, например:
  bash debian13-server-setup.sh --action swap --swap-size 4
  bash debian13-server-setup.sh --action incus
  bash debian13-server-setup.sh --action logging --log-size 1
  bash debian13-server-setup.sh --action firewall --allow-tcp 443

Базовая часть (по умолчанию):
  - apt-get update и apt-get upgrade -y для уже установленных пакетов
    (неинтерактивно, NEEDRESTART_MODE=l — сервисы не перезапускаются); затем установка mc, nano, htop,
    net-tools, nftables и других базовых пакетов;
  - в конец /root/.bashrc (и .bashrc администратора, если он есть)
    добавляется цветной PS1;
  - /etc/sysctl.d/99-swappiness.conf с vm.swappiness = 1 и sysctl --system;
  - интерактивно предлагается создать /swapfile (размер в ГБ, по умолчанию 2);
    запись добавляется в /etc/fstab. Если /swapfile уже активен, можно
    подтвердить его пересоздание с другим размером; с --swap-size <GB>
    активный /swapfile пересоздаётся автоматически при отличии размера.
    В неинтерактивном режиме без --swap-size новый swapfile не создаётся;
  - включаются unattended-upgrades (security), NTP (systemd-timesyncd) и
    sysctl-тюнинг безопасности/сети (BBR — если поддерживается ядром);
  - интерактивно запрашивается лимит логов в ГБ (0.1..100; по умолчанию 0.5;
    без вопроса — --log-size <GB>). journald ограничивается этим объёмом
    (файлы до 10% лимита/сутки, хранение 14 дней); logrotate настраивается
    на daily, maxsize 10% лимита (10..500M), rotate 7 с сжатием, а
    logrotate.timer запускается каждые 6 часов;
  - в интерактивном режиме предлагается установить Incus LTS 7.0 из Debian
    backports (по умолчанию — нет). Для неинтерактивной установки используйте
    --incus;
  - nftables: таблица inet debian13_setup с default deny на входящем трафике
    (loopback, established/related, служебный ICMP/ICMPv6, DHCP-клиент, SSH и
    явно разрешённые порты). Для мостов Incus разрешаются DHCP/DNS до хоста.
    Правила Incus в таблице inet incus не изменяются и не сбрасываются;
    forwarded-трафик Incus пропускается к его собственным правилам, остальной
    transit-трафик через сервер отбрасывается.

Важно:
  - По умолчанию создаётся sudo-пользователь debianuser, root-логин по SSH
    отключается. Скрипт оставляет один текущий SSH-порт (на чистом сервере 22).
  - В интерактивном режиме скрипт спросит имя хоста для /etc/hostname, имя
    администратора, предложит настроить вход по SSH-ключу (существующие ключи,
    вставка публичного ключа или автогенерация ed25519) и перенести SSH на
    другой порт.
    При выборе «только ключ» вход по ключу проверяется до отключения root;
    если на сервере нет приватного ключа для локальной проверки, парольный
    вход остаётся включённым, чтобы не заблокировать сервер.
    При согласии старый порт 22 отключается только после успешной проверки
    входа на новом порту; не забудьте открыть новый порт у провайдера.
  - Явный --ssh-ports заменяет порт; без него берётся значение из state.env
    (на чистом сервере — единственный текущий порт sshd).
  - При переносе SSH nftables сначала разрешает и старый, и новый порт;
    старый закрывается в правилах только после успешного входа на новом.
  - При первом включении nftables сохраняются уже слушающие публичные TCP/UDP-
    порты, чтобы не отключить работающие сервисы. Если мосты Incus уже есть,
    автоматическое сохранение не выполняется: перечислите нужные порты через
    --allow-tcp/--allow-udp.
  - Пароль сгенерированного администратора сохраняется в
    /etc/ssh-hardening/admin-credentials.txt (600).
  - --incus подключает Debian backports (trixie-backports), устанавливает
    Incus 7.0.x LTS и btrfs-progs из backports и запускает incus.service.
    Сторонние apt-источники Incus отключаются. Администратор добавляется в
    группы incus-admin и incus, если уже создан.
  - В конце интерактивной базовой установки запускаются
    dpkg-reconfigure locales и dpkg-reconfigure tzdata. При --yes,
    --dry-run или отсутствии TTY они пропускаются.
  - В самом конце скрипт напоминает, что для применения изменений нужна
    перезагрузка сервера.
EOF
}

normalize_action() {
  case "${1,,}" in
    full|all)                          printf 'full' ;;
    base|base-only)                    printf 'base' ;;
    ssh|ssh-only|ssh-hardening)        printf 'ssh' ;;
    packages|package|base-packages)    printf 'packages' ;;
    swap|swapfile)                     printf 'swap' ;;
    incus|incus-install)               printf 'incus' ;;
    hostname|host)                     printf 'hostname' ;;
    prompt|ps1|terminal)               printf 'prompt' ;;
    swappiness)                        printf 'swappiness' ;;
    tuning|sysctl|bbr)                 printf 'tuning' ;;
    auto-updates|auto-update|updates|unattended-upgrades)
                                       printf 'auto-updates' ;;
    ntp|timesync|time-sync)            printf 'ntp' ;;
    logging|logs|log|journald|logrotate)
                                       printf 'logging' ;;
    firewall|nftables|nft)             printf 'firewall' ;;
    fail2ban|f2b)                      printf 'fail2ban' ;;
    locale|locales|timezone|tz)        printf 'locale' ;;
    *) return 1 ;;
  esac
}

validate_action() {
  [[ -n "$ACTION" ]] || return 0
  local normalized
  if ! normalized=$(normalize_action "$ACTION"); then
    die "Неизвестное действие --action: ${ACTION}. Используйте: full, base, ssh, packages, swap, incus, hostname, prompt, swappiness, tuning, auto-updates, ntp, logging, firewall, fail2ban, locale."
  fi
  ACTION="$normalized"
  case "$ACTION" in
    swap)
      [[ "$NO_SWAP" != "1" ]] || die "--action swap нельзя использовать вместе с --no-swap."
      ;;
    incus)
      [[ "$INCUS_ARG" != "0" ]] || die "--action incus нельзя использовать вместе с --no-incus."
      ;;
    firewall)
      [[ "$MANAGE_FIREWALL" == "1" ]] || die "--action firewall нельзя использовать вместе с --no-firewall."
      ;;
    fail2ban)
      [[ "$FAIL2BAN" == "1" ]] || die "--action fail2ban нельзя использовать вместе с --no-fail2ban."
      ;;
    tuning)
      [[ "$TUNING" == "1" ]] || die "--action tuning нельзя использовать вместе с --no-tuning."
      ;;
    auto-updates)
      [[ "$AUTO_UPDATES" == "1" ]] || die "--action auto-updates нельзя использовать вместе с --no-auto-updates."
      ;;
  esac
  if [[ "$ACTION" != "full" && "$ACTION" != "base" && "$ACTION" != "ssh" ]]; then
    if [[ "$BASE_ONLY" == "1" || "$SSH_ONLY" == "1" ]]; then
      die "--action ${ACTION} нельзя сочетать с --base-only/--ssh-only."
    fi
  fi
  if [[ "$ACTION" == "base" && "$SSH_ONLY" == "1" ]]; then
    die "--action base нельзя сочетать с --ssh-only."
  fi
  if [[ "$ACTION" == "ssh" && "$BASE_ONLY" == "1" ]]; then
    die "--action ssh нельзя сочетать с --base-only."
  fi
}

action_label() {
  case "$1" in
    full)         printf 'полная настройка сервера' ;;
    base)         printf 'базовая настройка' ;;
    ssh)          printf 'SSH-hardening и nftables' ;;
    packages)     printf 'базовые пакеты' ;;
    swap)         printf 'swapfile' ;;
    incus)        printf 'Incus' ;;
    hostname)     printf 'имя хоста' ;;
    prompt)       printf 'PS1' ;;
    swappiness)   printf 'vm.swappiness' ;;
    tuning)       printf 'sysctl/BBR' ;;
    auto-updates) printf 'автообновления' ;;
    ntp)          printf 'NTP' ;;
    logging)      printf 'журналирование' ;;
    firewall)     printf 'nftables' ;;
    fail2ban)     printf 'fail2ban' ;;
    locale)       printf 'locales и часовой пояс' ;;
    *)            printf '%s' "$1" ;;
  esac
}

choose_action() {
  [[ -z "$ACTION" ]] || return 0
  if [[ "$LIST_ONLY" == "1" || ! -t 0 ]]; then
    if [[ "$SHOW_MENU" == "1" ]]; then
      die "--menu требует интерактивный TTY."
    fi
    ACTION="full"
    return 0
  fi
  if [[ "$SHOW_MENU" != "1" && ( "$ASSUME_YES" == "1" || "$HAS_CLI_OPTIONS" == "1" ) ]]; then
    ACTION="full"
    return 0
  fi
  local choice=""
  printf '\n%sЧто выполнить?%s\n' "$C_BOLD" "$C_RESET"
  printf '  1) Полная настройка сервера (пакеты, swap, сеть, логи, SSH, nftables, Incus по вопросу)\n'
  printf '  2) Только базовая настройка (без SSH-hardening)\n'
  printf '  3) Только SSH-hardening и nftables\n'
  printf '  4) Создать или изменить swapfile\n'
  printf '  5) Установить Incus LTS 7.0\n'
  printf '  6) Установить или обновить базовые пакеты\n'
  printf '  7) Изменить имя хоста\n'
  printf '  8) Настроить цветной PS1\n'
  printf '  9) Настроить vm.swappiness\n'
  printf ' 10) Настроить sysctl/BBR-тюнинг\n'
  printf ' 11) Настроить автообновления\n'
  printf ' 12) Настроить NTP\n'
  printf ' 13) Настроить журналирование (journald/logrotate)\n'
  printf ' 14) Настроить nftables\n'
  printf ' 15) Настроить fail2ban\n'
  printf ' 16) Настроить locales и часовой пояс\n'
  printf '  0) Выход\n\n'
  while true; do
    read -r -p "Выберите пункт [1]: " choice || { info "Выбор не получен — выход."; exit 0; }
    choice="${choice:-1}"
    case "$choice" in
      1|full|all)             ACTION="full" ;;
      2|base|base-only)       ACTION="base" ;;
      3|ssh|ssh-only)         ACTION="ssh" ;;
      4|swap|swapfile)        ACTION="swap" ;;
      5|incus)                ACTION="incus" ;;
      6|packages|package)     ACTION="packages" ;;
      7|hostname|host)        ACTION="hostname" ;;
      8|prompt|ps1)           ACTION="prompt" ;;
      9|swappiness)           ACTION="swappiness" ;;
      10|tuning|sysctl)       ACTION="tuning" ;;
      11|auto-updates|updates) ACTION="auto-updates" ;;
      12|ntp)                 ACTION="ntp" ;;
      13|logging|logs)        ACTION="logging" ;;
      14|firewall|nftables)   ACTION="firewall" ;;
      15|fail2ban|f2b)        ACTION="fail2ban" ;;
      16|locale|locales|tz)   ACTION="locale" ;;
      0|q|exit|quit|в)        info "Выход."; exit 0 ;;
      *) warn "Введите номер пункта от 0 до 16."; continue ;;
    esac
    return 0
  done
}

parse_args() {
  if (( $# > 0 )); then HAS_CLI_OPTIONS=1; fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --action|--only)
        [[ $# -ge 2 ]] || die "$1 требует название действия"
        ACTION="$2"; shift 2 ;;
      --action=*|--only=*)
        ACTION="${1#*=}"; shift ;;
      --menu)          SHOW_MENU=1; shift ;;
      --ssh-ports)     [[ $# -ge 2 ]] || die "--ssh-ports требует значение"; SSH_PORTS_ARG="$2"; shift 2 ;;
      --ssh-ports=*)   SSH_PORTS_ARG="${1#*=}"; shift ;;
      --admin-user)    [[ $# -ge 2 ]] || die "--admin-user требует значение"; ADMIN_USER_ARG="$2"; shift 2 ;;
      --admin-user=*)  ADMIN_USER_ARG="${1#*=}"; shift ;;
      --admin-password) [[ $# -ge 2 ]] || die "--admin-password требует значение"; ADMIN_PASSWORD="$2"; shift 2 ;;
      --admin-password=*) ADMIN_PASSWORD="${1#*=}"; shift ;;
      --admin-pubkey)  [[ $# -ge 2 ]] || die "--admin-pubkey требует значение"; ADMIN_PUBKEY="$2"; shift 2 ;;
      --admin-pubkey=*) ADMIN_PUBKEY="${1#*=}"; shift ;;
      --ssh-keys-only) SSH_KEYS_ONLY_CLI=1; shift ;;
      --ssh-password-auth) SSH_KEYS_ONLY_CLI=0; shift ;;
      --allow-unverified-ssh) ALLOW_UNVERIFIED_SSH=1; shift ;;
      --base-only|--no-ssh-hardening) SSH_HARDENING=0; BASE_ONLY=1; shift ;;
      --ssh-only) BASE_SETUP=0; SSH_ONLY=1; shift ;;
      --swappiness) [[ $# -ge 2 ]] || die "--swappiness требует значение"; SWAPPINESS_ARG="$2"; shift 2 ;;
      --swappiness=*) SWAPPINESS_ARG="${1#*=}"; shift ;;
      --swap-size) [[ $# -ge 2 ]] || die "--swap-size требует значение (ГБ)"; SWAP_SIZE_ARG="$2"; shift 2 ;;
      --swap-size=*) SWAP_SIZE_ARG="${1#*=}"; shift ;;
      --no-swap) NO_SWAP=1; shift ;;
      --log-size) [[ $# -ge 2 ]] || die "--log-size требует значение (ГБ)"; LOG_SIZE_ARG="$2"; shift 2 ;;
      --log-size=*) LOG_SIZE_ARG="${1#*=}"; shift ;;
      --no-auto-updates) AUTO_UPDATES=0; shift ;;
      --no-tuning) TUNING=0; shift ;;
      --no-locale-config) SKIP_LOCALE_CONFIG=1; shift ;;
      --no-fail2ban)   FAIL2BAN=0; shift ;;
      --fail2ban)      FAIL2BAN=1; shift ;;
      --incus)         INCUS_ARG="1"; INCUS_INSTALL=1; shift ;;
      --no-incus)      INCUS_ARG="0"; INCUS_INSTALL=0; shift ;;
      --allow-tcp)     [[ $# -ge 2 ]] || die "--allow-tcp требует список портов"; ALLOW_TCP_PORTS_ARG="${ALLOW_TCP_PORTS_ARG:+${ALLOW_TCP_PORTS_ARG} }$2"; shift 2 ;;
      --allow-tcp=*)   ALLOW_TCP_PORTS_ARG="${ALLOW_TCP_PORTS_ARG:+${ALLOW_TCP_PORTS_ARG} }${1#*=}"; shift ;;
      --allow-udp)     [[ $# -ge 2 ]] || die "--allow-udp требует список портов"; ALLOW_UDP_PORTS_ARG="${ALLOW_UDP_PORTS_ARG:+${ALLOW_UDP_PORTS_ARG} }$2"; shift 2 ;;
      --allow-udp=*)   ALLOW_UDP_PORTS_ARG="${ALLOW_UDP_PORTS_ARG:+${ALLOW_UDP_PORTS_ARG} }${1#*=}"; shift ;;
      --no-firewall)   MANAGE_FIREWALL=0; shift ;;
      --dry-run)       DRY_RUN=1; shift ;;
      --list|--status) LIST_ONLY=1; shift ;;
      -y|--yes)        ASSUME_YES=1; shift ;;
      -h|--help)       usage; exit 0 ;;
      --version)       echo "debian13-server-setup ${SCRIPT_VERSION}"; exit 0 ;;
      *)               die "Неизвестный аргумент: $1 (см. --help)" ;;
    esac
  done
}

validate_early_args() {
  if [[ -n "$ADMIN_USER_ARG" ]]; then
    [[ "$ADMIN_USER_ARG" =~ ^[a-z_][a-z0-9_-]{0,31}$ && "$ADMIN_USER_ARG" != "root" ]] \
      || die "Некорректное имя администратора: ${ADMIN_USER_ARG} (строчные латинские буквы, цифры, '_' и '-', не root)."
  fi
  if [[ "$NO_SWAP" == "1" && -n "$SWAP_SIZE_ARG" ]]; then
    die "--no-swap и --swap-size нельзя использовать вместе."
  fi
  if [[ -n "$SWAP_SIZE_ARG" ]]; then
    if [[ ! "$SWAP_SIZE_ARG" =~ ^[0-9]+$ ]] || ! (( 10#$SWAP_SIZE_ARG >= 1 && 10#$SWAP_SIZE_ARG <= 128 )); then
      die "Некорректный --swap-size: ${SWAP_SIZE_ARG} (ожидается целое 1..128 ГБ)."
    fi
  fi
  if [[ -n "$SWAPPINESS_ARG" ]]; then
    if [[ ! "$SWAPPINESS_ARG" =~ ^[0-9]+$ ]] || ! (( 10#$SWAPPINESS_ARG >= 0 && 10#$SWAPPINESS_ARG <= 100 )); then
      die "Некорректный --swappiness: ${SWAPPINESS_ARG} (ожидается 0..100)."
    fi
  fi
  if [[ -n "$SSH_PORTS_ARG" ]]; then
    normalize_ssh_ports "$SSH_PORTS_ARG" >/dev/null
  fi
  if [[ -n "$LOG_SIZE_ARG" ]]; then
    set_log_limits_from_gb "$LOG_SIZE_ARG" \
      || die "Некорректный --log-size: ${LOG_SIZE_ARG} (ожидается от 0.1 до 100 ГБ)"
  fi
}

apply_dry_run_paths() {
  [[ "$DRY_RUN" == "1" ]] || return 0
  local root
  root=$(mktemp -d /tmp/ssh-hardening-dryrun.XXXXXX) \
    || die "Не удалось создать временный каталог для dry-run"
  DRY_RUN_DIR="$root"
  chmod 700 "$root" 2>/dev/null || true
  trap 'rm -rf "${DRY_RUN_DIR:-}"' EXIT
  STATE_DIR="${root}/state"
  STATE_FILE="${STATE_DIR}/state.env"
  FIREWALL_STATE_FILE="${STATE_DIR}/firewall.env"
  BACKUP_DIR="${root}/backups"
  info "Dry-run: изоляция состояния во временном каталоге ${root} (0700)"
}

ask_yes_no() {
  local prompt="$1" def="${2:-n}" ans=""
  if [[ "$ASSUME_YES" == "1" ]]; then
    [[ "$def" == "y" ]]
    return
  fi
  if [[ ! -t 0 ]]; then
    [[ "$def" == "y" ]]
    return
  fi
  if [[ "$def" == "y" ]]; then
    read -r -p "${prompt} [Y/n]: " ans || true
    ans="${ans:-y}"
  else
    read -r -p "${prompt} [y/N]: " ans || true
    ans="${ans:-n}"
  fi
  case "$ans" in
    [Yy]|[Yy][Ee][Ss]|д|Д|да|Да|ДА|дА) return 0 ;;
    *) return 1 ;;
  esac
}

prompt_hostname() {
  [[ "$BASE_SETUP" == "1" ]] || return 0
  [[ "$DRY_RUN" != "1" && "$ASSUME_YES" != "1" && -t 0 ]] || return 0
  local current answer backup_dir tmp
  current=$(tr -d '[:space:]' < /etc/hostname 2>/dev/null || true)
  [[ -n "$current" ]] || current=$(hostname 2>/dev/null || echo "localhost")
  current=$(printf '%s' "$current" | tr '[:upper:]' '[:lower:]')
  while true; do
    read -r -p "Имя хоста (/etc/hostname) [${current}]: " answer || true
    answer="${answer:-$current}"
    answer=$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')
    if [[ ${#answer} -le 253 && "$answer" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]; then
      break
    fi
    warn "Некорректное имя хоста: ${answer}. Используйте латинские буквы, цифры, '-' и '.' (каждая метка до 63 символов)."
  done
  [[ "$answer" == "$current" ]] && return 0

  backup_dir="${BACKUP_DIR}/hostname-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$backup_dir" || { warn "Не удалось создать ${backup_dir} — имя хоста не меняю"; return 1; }
  cp -a /etc/hostname "${backup_dir}/hostname" 2>/dev/null || true
  cp -a /etc/hosts "${backup_dir}/hosts" 2>/dev/null || true

  if command -v hostnamectl >/dev/null 2>&1; then
    if ! hostnamectl set-hostname "$answer"; then
      warn "hostnamectl set-hostname завершился с ошибкой — имя хоста не изменено"
      return 1
    fi
  else
    printf '%s\n' "$answer" > /etc/hostname || { warn "Не удалось записать /etc/hostname"; return 1; }
    hostname "$answer" || { warn "Не удалось применить имя хоста"; return 1; }
  fi

  # Обновляем первую запись 127.0.1.1 в /etc/hosts, чтобы sudo и локальные
  # сервисы не ругались на неразрешимое новое имя хоста.
  if grep -qE '^[[:space:]]*127\.0\.1\.1[[:space:]]' /etc/hosts; then
    tmp=$(mktemp /etc/.hosts.XXXXXX) || { warn "Не удалось создать временный /etc/hosts"; return 0; }
    chmod 644 "$tmp" 2>/dev/null || true
    if awk -v new="$answer" '
      /^[[:space:]]*127\.0\.1\.1[[:space:]]/ && !done {
        if (NF >= 2) { $2 = new } else { $0 = $0 " " new }
        done = 1
      }
      { print }
    ' /etc/hosts > "$tmp"; then
      mv -f "$tmp" /etc/hosts || warn "Не удалось обновить /etc/hosts"
    fi
    rm -f "$tmp"
  else
    printf '\n127.0.1.1 %s\n' "$answer" >> /etc/hosts || warn "Не удалось добавить имя хоста в /etc/hosts"
  fi
  ok "Имя хоста изменено: ${answer} (бэкап: ${backup_dir})"
}

set_log_limits_from_gb() {
  local raw="${1//,/.}" mb max gb
  [[ "$raw" =~ ^[0-9]+([.][0-9]+)?$ ]] || return 1
  mb=$(LC_ALL=C awk -v g="$raw" 'BEGIN { printf "%d", int(g * 1000 + 0.5) }') || return 1
  [[ "$mb" =~ ^[0-9]+$ ]] || return 1
  if (( mb < 100 || mb > 100000 )); then return 1; fi
  gb=$(LC_ALL=C awk -v m="$mb" 'BEGIN { s = sprintf("%.3f", m / 1000); sub(/0+$/, "", s); sub(/\.$/, "", s); print s }') || return 1
  LOG_LIMIT_GB="$gb"
  LOG_LIMIT_MB="$mb"
  max=$(( mb / 10 ))
  if (( max < 10 )); then max=10; fi
  if (( max > 500 )); then max=500; fi
  LOG_ROTATE_MAXSIZE_MB="$max"
  return 0
}

prompt_log_size() {
  [[ "$BASE_SETUP" == "1" ]] || return 0
  local dropin="/etc/systemd/journald.conf.d/99-debian13-server-setup.conf"
  local cur_mb="" cur_gb="" answer=""

  if [[ -n "$LOG_SIZE_ARG" ]]; then
    if ! set_log_limits_from_gb "$LOG_SIZE_ARG"; then
      die "Некорректный --log-size: ${LOG_SIZE_ARG} (ожидается от 0.1 до 100 ГБ)"
    fi
    return 0
  fi

  # При повторном запуске предлагаем текущий сохранённый лимит.
  if [[ -f "$dropin" ]]; then
    cur_mb=$(awk -F= '$1=="SystemMaxUse" {v=$2; sub(/M$/, "", v); print v; exit}' "$dropin" 2>/dev/null || true)
    if [[ "$cur_mb" =~ ^[0-9]+$ ]] && (( cur_mb >= 100 && cur_mb <= 100000 )); then
      cur_gb=$(LC_ALL=C awk -v m="$cur_mb" 'BEGIN { s = sprintf("%.3f", m / 1000); sub(/0+$/, "", s); sub(/\.$/, "", s); print s }') || true
      if [[ -n "$cur_gb" ]]; then set_log_limits_from_gb "$cur_gb" || true; fi
    fi
  fi
  if ! set_log_limits_from_gb "$LOG_LIMIT_GB"; then
    LOG_LIMIT_GB="0.5"
    set_log_limits_from_gb "$LOG_LIMIT_GB" || die "Не удалось вычислить лимит логов"
  fi
  if [[ "$DRY_RUN" == "1" || "$ASSUME_YES" == "1" || ! -t 0 ]]; then
    return 0
  fi

  while true; do
    read -r -p "Лимит логов в ГБ (journald, 0.1–100) [${LOG_LIMIT_GB}]: " answer || true
    answer="${answer:-$LOG_LIMIT_GB}"
    if set_log_limits_from_gb "$answer"; then break; fi
    warn "Некорректный объём. Введите число от 0.1 до 100 ГБ, например 0.5 или 1."
  done
  info "Лимит логов: ${LOG_LIMIT_MB} МБ; maxsize logrotate/journald: ${LOG_ROTATE_MAXSIZE_MB} МБ"
  return 0
}

prompt_admin_username() {
  [[ "$SSH_HARDENING" == "1" ]] || return 0
  [[ "$DRY_RUN" != "1" && -z "$ADMIN_USER_ARG" && "$ASSUME_YES" != "1" && -t 0 ]] || return 0
  local default_user="${ADMIN_USER:-debianuser}" answer new_home
  while true; do
    read -r -p "Имя администратора [${default_user}]: " answer || true
    answer="${answer:-$default_user}"
    if [[ "$answer" =~ ^[a-z_][a-z0-9_-]{0,31}$ && "$answer" != "root" ]]; then
      if [[ "$answer" != "$default_user" ]]; then
        info "Администратор: ${answer}."
      fi
      ADMIN_USER="$answer"
      if [[ -n "${ADMIN_GENERATED_KEY:-}" ]]; then
        new_home=$(admin_home_path "$ADMIN_USER")
        case "$ADMIN_GENERATED_KEY" in
          "${new_home}/.ssh/"*) ;;
          *) ADMIN_GENERATED_KEY="" ;;
        esac
        if [[ -n "$ADMIN_GENERATED_KEY" && ! -f "$ADMIN_GENERATED_KEY" ]]; then ADMIN_GENERATED_KEY=""; fi
      fi
      if [[ "$answer" != "$default_user" ]]; then GENERATED_SSH_KEY_NAME=""; fi
      return 0
    fi
    warn "Некорректное имя. Допустимы строчные латинские буквы, цифры, '_' и '-', не root."
  done
}

admin_home_path() {
  local user="${1:-$ADMIN_USER}" home
  home=$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || true)
  if [[ -z "$home" ]]; then home="/home/${user}"; fi
  printf '%s' "$home"
}

generated_user_key_path() {
  local user="${1:-$ADMIN_USER}" home
  home=$(admin_home_path "$user")
  printf '%s/.ssh/id_ed25519' "$home"
}

current_generated_key_path() {
  local candidate
  for candidate in "${ADMIN_GENERATED_KEY:-}" "$(generated_user_key_path "$ADMIN_USER")" "${LEGACY_GENERATED_KEYS_DIR}/${ADMIN_USER}_ed25519"; do
    if [[ -n "$candidate" && -s "$candidate" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

migrate_legacy_generated_key() {
  local user="$ADMIN_USER" home dir key pub legacy_key legacy_pub
  if [[ -n "${ADMIN_GENERATED_KEY:-}" && -f "$ADMIN_GENERATED_KEY" ]]; then return 0; fi
  home=$(admin_home_path "$user")
  dir="${home}/.ssh"
  key="${dir}/id_ed25519"
  pub="${key}.pub"
  legacy_key="${LEGACY_GENERATED_KEYS_DIR}/${user}_ed25519"
  legacy_pub="${legacy_key}.pub"
  [[ -f "$legacy_key" && ! -f "$key" ]] || return 0
  if ! mkdir -p "$dir"; then
    warn "Не удалось создать ${dir} для переноса ключа"
    return 1
  fi
  chmod 700 "$dir" 2>/dev/null || true
  if ! mv -f "$legacy_key" "$key"; then
    warn "Не удалось перенести старый ключ ${legacy_key} в ${key}"
    return 1
  fi
  if [[ -s "$legacy_pub" ]]; then mv -f "$legacy_pub" "$pub" 2>/dev/null || true; fi
  chmod 600 "$key" 2>/dev/null || true
  if [[ -f "$pub" ]]; then chmod 644 "$pub" 2>/dev/null || true; fi
  if id "$user" >/dev/null 2>&1; then
    chown "$user:" "$home" "$dir" "$key" 2>/dev/null || true
    if [[ -f "$pub" ]]; then chown "$user:" "$pub" 2>/dev/null || true; fi
  fi
  info "Ключ перенесён из ${legacy_key} в ${key}"
  return 0
}

has_local_private_key() {
  local key home_key
  home_key=$(generated_user_key_path "$ADMIN_USER")
  for key in "${ADMIN_GENERATED_KEY:-}" "$home_key" "${LEGACY_GENERATED_KEYS_DIR}/${ADMIN_USER}_ed25519" /root/.ssh/id_ed25519 /root/.ssh/id_rsa /root/.ssh/id_ecdsa; do
    if [[ -n "$key" && -f "$key" ]]; then return 0; fi
  done
  return 1
}

validate_generated_key_name() {
  local name="$1"
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || return 1
  [[ "$name" != *.pub ]] || return 1
  return 0
}

prompt_generated_key_name() {
  local home dir candidate name default_name="id_ed25519"
  if [[ -n "${ADMIN_GENERATED_KEY:-}" ]]; then default_name="${ADMIN_GENERATED_KEY##*/}"; fi
  home=$(admin_home_path "$ADMIN_USER")
  dir="${home}/.ssh"
  while true; do
    read -r -p "Название ключа (файл в ~/.ssh, например swapl-proxy) [${default_name}]: " name || true
    name="${name:-$default_name}"
    if ! validate_generated_key_name "$name"; then
      warn "Недопустимое имя. Разрешены латинские буквы, цифры, точка, '_' и '-', без пробелов и слэшей; имя не должно заканчиваться на .pub."
      continue
    fi
    candidate="${dir}/${name}"
    if [[ -f "${candidate}.pub" && ! -f "$candidate" ]]; then
      warn "Файл ${candidate}.pub уже существует без приватного ключа — выберите другое имя."
      continue
    fi
    GENERATED_SSH_KEY_NAME="$name"
    if [[ -f "$candidate" ]]; then
      info "Ключ ${candidate} уже существует — он будет проверен и использован."
    fi
    return 0
  done
}

generate_admin_ssh_key() {
  local user="$ADMIN_USER" home dir key pub tmpdir comment owner_ready=0
  local key_name="${GENERATED_SSH_KEY_NAME:-id_ed25519}"
  home=$(admin_home_path "$user")
  dir="${home}/.ssh"
  key="${dir}/${key_name}"
  pub="${key}.pub"

  if ! mkdir -p "$home" "$dir"; then
    warn "Не удалось создать ${dir}"
    return 1
  fi
  chmod 700 "$dir" 2>/dev/null || true
  if id "$user" >/dev/null 2>&1; then owner_ready=1; fi

  if [[ -f "$key" && ! -s "$pub" ]]; then
    if ssh-keygen -y -f "$key" > "$pub" 2>/dev/null; then
      chmod 644 "$pub" 2>/dev/null || true
    else
      warn "Файл ${key} существует, но не является корректным приватным ключом SSH — выберите другое имя."
      return 1
    fi
  fi
  if [[ -s "$pub" && ! -f "$key" ]]; then
    warn "Файл ${pub} уже существует без приватного ключа — выберите другое имя."
    return 1
  fi
  if [[ -f "$key" && -s "$pub" ]]; then
    chmod 600 "$key" 2>/dev/null || true
    chmod 644 "$pub" 2>/dev/null || true
    if [[ "$owner_ready" == "1" ]]; then
      chown "$user:" "$home" "$dir" "$key" "$pub" 2>/dev/null || true
    fi
    ADMIN_GENERATED_KEY="$key"
    ADMIN_PUBKEY=$(<"$pub")
    info "Используется ранее сгенерированный ключ: ${key}"
    return 0
  fi

  tmpdir=$(mktemp -d "${dir}/.keygen.XXXXXX") || { warn "Не удалось создать временный каталог для ssh-keygen"; return 1; }
  comment="${user}@$(hostname 2>/dev/null || echo debian)"
  if ! ssh-keygen -q -t ed25519 -N '' -C "$comment" -f "${tmpdir}/key"; then
    rm -rf "$tmpdir"
    warn "ssh-keygen не смог сгенерировать ключ"
    return 1
  fi
  if ! ( umask 077; cp "${tmpdir}/key" "$key" ) || ! cp "${tmpdir}/key.pub" "$pub"; then
    rm -rf "$tmpdir"
    warn "Не удалось сохранить сгенерированный ключ в ${dir}"
    return 1
  fi
  chmod 600 "$key" 2>/dev/null || true
  chmod 644 "$pub" 2>/dev/null || true
  if [[ "$owner_ready" == "1" ]]; then
    chown "$user:" "$home" "$dir" "$key" "$pub" 2>/dev/null || true
  fi
  rm -rf "$tmpdir"
  ADMIN_GENERATED_KEY="$key"
  ADMIN_PUBKEY=$(<"$pub")
  ok "Сгенерирована новая пара SSH-ключей ed25519"
  warn "Приватный ключ: ${key} (пользователь ${user}, режим 600)"
  warn "Публичный ключ: ${pub} (режим 644)"
  warn "Скопируйте приватный ключ на клиент до выхода с сервера и проверьте вход в новой SSH-сессии."
  return 0
}

prompt_ssh_public_key() {
  local key tmp
  while true; do
    read -r -p "Вставьте строку публичного SSH-ключа (Enter — отмена): " key || true
    if [[ -z "$key" ]]; then
      warn "Публичный ключ не добавлен."
      return 1
    fi
    if [[ "$key" != ssh-* && "$key" != ecdsa-* && "$key" != sk-* ]]; then
      warn "Ожидается одна строка публичного ключа (ssh-…, ecdsa-… или sk-…). Приватные ключи не вставляйте."
      continue
    fi
    tmp=$(mktemp /tmp/server-setup-pubkey.XXXXXX) || {
      warn "Не удалось создать временный файл для проверки ключа"
      return 1
    }
    printf '%s\n' "$key" > "$tmp" || { rm -f "$tmp"; return 1; }
    if ssh-keygen -l -f "$tmp" >/dev/null 2>&1; then
      rm -f "$tmp"
      ADMIN_PUBKEY="$key"
      ok "Публичный SSH-ключ проверен"
      return 0
    fi
    rm -f "$tmp"
    warn "Некорректный публичный SSH-ключ. Введите одну строку вида ssh-ed25519 AAAA... [комментарий]."
  done
}

prompt_ssh_key_auth() {
  [[ "$SSH_HARDENING" == "1" ]] || return 0
  [[ "$DRY_RUN" != "1" && "$ASSUME_YES" != "1" && -t 0 ]] || return 0
  # Явно заданные CLI-флаги имеют приоритет и отключают интерактивный вопрос.
  if [[ -n "$ADMIN_PUBKEY" || -n "$SSH_KEYS_ONLY_CLI" ]]; then return 0; fi
  migrate_legacy_generated_key || true

  local admin_home="" existing_keys="" have_existing=0 use_existing=0 default_answer="n" default_only="n" will_have_keys=0 new_key_chosen=0
  admin_home=$(getent passwd "$ADMIN_USER" 2>/dev/null | cut -d: -f6 || true)
  if [[ -z "$admin_home" ]]; then admin_home="/home/${ADMIN_USER}"; fi
  if [[ -s "${admin_home}/.ssh/authorized_keys" ]]; then
    have_existing=1
    existing_keys="${admin_home}/.ssh/authorized_keys"
  elif [[ -s /root/.ssh/authorized_keys ]]; then
    have_existing=1
    existing_keys="/root/.ssh/authorized_keys"
  fi

  if [[ "$SSH_KEYS_ONLY" == "1" ]]; then
    info "Текущий режим SSH: вход только по ключу."
  else
    info "Текущий режим SSH: вход по паролю разрешён."
  fi
  if [[ "$SSH_KEYS_ONLY" == "1" || "$have_existing" == "1" ]]; then default_answer="y"; fi

  if ! ask_yes_no "Настроить/подтвердить вход администратора ${ADMIN_USER} по SSH-ключу?" "$default_answer"; then
    return 0
  fi

  if [[ "$have_existing" == "1" ]]; then
    info "Найденные ключи: ${existing_keys}"
    if ask_yes_no "Использовать существующие ключи?" "y"; then
      use_existing=1
    else
      if [[ "$existing_keys" == "/root/.ssh/authorized_keys" ]]; then SKIP_ROOT_KEYS_COPY=1; fi
      new_key_chosen=1
    fi
  else
    warn "Готовых SSH-ключей для ${ADMIN_USER} или root не найдено."
    new_key_chosen=1
  fi

  if [[ "$new_key_chosen" == "1" ]]; then
    if ask_yes_no "Сгенерировать новую пару ключей SSH (ed25519)?" "y"; then
      if prompt_generated_key_name; then
        if ! generate_admin_ssh_key; then
          warn "Не удалось сгенерировать ключ — вставьте публичный ключ вручную."
          prompt_ssh_public_key || true
        fi
      else
        warn "Не удалось выбрать имя ключа — вставьте публичный ключ вручную."
        prompt_ssh_public_key || true
      fi
    else
      prompt_ssh_public_key || true
    fi
  fi

  if [[ -n "$ADMIN_PUBKEY" || "$use_existing" == "1" ]]; then will_have_keys=1; fi
  if [[ "$will_have_keys" != "1" ]]; then
    warn "Без публичного ключа вход по ключу не настроить; режим пароля не меняю."
    if [[ "$SSH_KEYS_ONLY" == "1" ]]; then
      warn "Режим «только ключ» без ключа невозможен — включаю вход по паролю, чтобы не потерять доступ."
      SSH_KEYS_ONLY=0
    fi
    return 0
  fi

  if [[ "$SSH_KEYS_ONLY" == "1" ]]; then default_only="y"; fi
  if [[ -n "$ADMIN_GENERATED_KEY" && -f "$ADMIN_GENERATED_KEY" ]]; then
    warn "Перед отключением пароля скопируйте приватный ключ ${ADMIN_GENERATED_KEY} на клиент — без него войти по SSH с клиента не получится."
    warn "Ключ находится в домашнем каталоге ${ADMIN_USER}; используйте текущую SSH-сессию, чтобы скопировать его на клиент."
  fi
  if ask_yes_no "Отключить вход по паролю и разрешить только SSH-ключ?" "$default_only"; then
    SSH_KEYS_ONLY=1
  else
    SSH_KEYS_ONLY=0
  fi

  if [[ "$SSH_KEYS_ONLY" == "1" ]] && ! has_local_private_key; then
    warn "На этом сервере нет приватного ключа root — автоматически проверить вход по ключу с localhost нельзя."
    warn "Чтобы не заблокировать сервер, оставляю вход по паролю включённым."
    SSH_KEYS_ONLY=0
    info "После проверки входа по ключу с клиента можно повторить запуск с --ssh-keys-only --allow-unverified-ssh или отключить пароль вручную."
  elif [[ "$SSH_KEYS_ONLY" == "1" ]]; then
    info "Режим только-ключ: вход по ключу будет проверен с localhost до отключения root; при ошибке изменения SSH будут откатаны."
  else
    info "Вход по ключу добавляется; вход по паролю остаётся включённым. Проверка входа выполнится по паролю."
  fi
  return 0
}

prompt_ssh_port_move() {
  [[ "$SSH_HARDENING" == "1" ]] || return 0
  [[ "$DRY_RUN" != "1" && -z "$SSH_PORTS_ARG" && "$ASSUME_YES" != "1" && -t 0 ]] || return 0
  local current_ports p
  current_ports=$(ssh_ports | tr '\n' ' ' | sed 's/ $//')
  [[ " $current_ports " == *" 22 "* ]] || return 0
  if [[ -n "$SSH_PORTS" && " ${SSH_PORTS} " != *" 22 "* ]]; then return 0; fi

  info "Текущие SSH-порты: ${current_ports}."
  if ! ask_yes_no "Перенести SSH на другой порт и отключить 22 после проверки входа?" "n"; then
    return 0
  fi
  while true; do
    read -r -p "Новый SSH-порт (1..65535, не 22) [2222]: " p || true
    p="${p:-2222}"
    [[ "$p" =~ ^[0-9]{1,5}$ ]] || { warn "Некорректный порт: ${p}"; continue; }
    p=$((10#$p))
    if (( p < 1 || p > 65535 || p == 22 )); then
      warn "Порт должен быть в диапазоне 1..65535 и не равен 22."
      continue
    fi
    if [[ " ${current_ports} " != *" ${p} "* ]] && tcp_or_udp_port_listening "$p"; then
      warn "TCP-порт ${p} уже занят другим сервисом. Укажите свободный порт."
      continue
    fi
    SSH_PORTS="$p"
    ok "После проверки входа SSH останется только на порту ${p}; порт 22 будет отключён."
    warn "Заранее откройте TCP ${p} в firewall/security group провайдера. nftables разрешит новый порт автоматически."
    return 0
  done
}

prompt_incus_install() {
  [[ "$BASE_SETUP" == "1" ]] || return 0
  [[ -n "$INCUS_ARG" ]] && return 0
  [[ "$DRY_RUN" != "1" && "$ASSUME_YES" != "1" && -t 0 ]] || return 0
  if ask_yes_no "Установить Incus LTS 7.0 (контейнеры и виртуальные машины)?" "n"; then
    INCUS_INSTALL=1
  else
    INCUS_INSTALL=0
  fi
}

check_root() {
  [[ "$EUID" -eq 0 ]] || die "Запустите скрипт от root (sudo bash $0)."
}

check_os() {
  [[ -r /etc/os-release ]] || die "Не удалось определить ОС."
  # shellcheck disable=SC1091
  . /etc/os-release
  if [[ "${ID:-}" != "debian" ]]; then
    warn "Скрипт рассчитан на Debian 13; обнаружено: ${PRETTY_NAME:-unknown}. Продолжаю."
  elif [[ "${VERSION_ID:-}" != "13" ]]; then
    warn "Обнаружен Debian ${VERSION_ID:-?}, скрипт проверялся на Debian 13. Продолжаю."
  fi
}

service_active() {
  [[ "$(systemctl is-active "$1" 2>/dev/null || true)" == "active" ]]
}

sshd_print_config() {
  local ssh_bin="${1:-sshd}"
  "$ssh_bin" -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null \
    || "$ssh_bin" -T 2>/dev/null
}

ssh_ports() {
  local p="" socket_listen=""
  p=$(sshd_print_config sshd | awk '$1=="port"{print $2}' || true)
  if command -v systemctl >/dev/null 2>&1; then
    socket_listen=$(systemctl show ssh.socket -p Listen --value 2>/dev/null || true)
  fi
  if [[ -n "$socket_listen" ]]; then
    p+=$'\n'
    p+=$(printf '%s\n' "$socket_listen" | grep -oE '\]:[0-9]+' | sed 's/^.*://' || true)
    p+=$'\n'
    p+=$(printf '%s\n' "$socket_listen" | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+' | sed 's/^.*://' || true)
    p+=$'\n'
    p+=$(printf '%s\n' "$socket_listen" | grep -oE '(^|[[:space:]])\*:[0-9]+' | sed 's/^.*://' || true)
  fi
  p=$(printf '%s\n' "$p" | awk '/^[0-9]+$/ {n=$1+0; if (n>=1 && n<=65535) print n}' | sort -nu)
  if [[ -n "$p" ]]; then
    printf '%s\n' "$p"
  else
    printf '22\n'
  fi
}

ssh_root_login_disabled() {
  local v
  v=$(sshd_print_config sshd | awk '$1=="permitrootlogin"{print $2; exit}' || true)
  case "$v" in
    no|prohibit-password|without-password) return 0 ;;
    *) return 1 ;;
  esac
}

load_state() {
  # Явно заданный пароль администратора подразумевает парольный вход, если в
  # этом же запуске не запрошен --ssh-keys-only. Это лечит «залипший» state
  # SSH_KEYS_ONLY=1 после предыдущего эксперимента с ключами.
  if [[ -n "$ADMIN_PASSWORD" && -z "$SSH_KEYS_ONLY_CLI" ]]; then
    SSH_KEYS_ONLY_CLI=0
  fi
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE"
  elif [[ "$DRY_RUN" == "1" && -f /etc/ssh-hardening/state.env ]]; then
    # В dry-run читаем реальный state (только на чтение) чтобы план соответствовал системе.
    # shellcheck disable=SC1091
    . /etc/ssh-hardening/state.env
  fi
  ADMIN_USER="${ADMIN_USER:-debianuser}"
  SSH_PORTS="${SSH_PORTS:-}"
  SSH_KEYS_ONLY="${SSH_KEYS_ONLY:-0}"
  if [[ -n "$ADMIN_USER_ARG" ]]; then ADMIN_USER="$ADMIN_USER_ARG"; fi
  if [[ -n "$SSH_KEYS_ONLY_CLI" ]]; then SSH_KEYS_ONLY="$SSH_KEYS_ONLY_CLI"; fi
  if [[ -n "${ADMIN_GENERATED_KEY:-}" ]]; then
    local state_admin_home
    state_admin_home=$(admin_home_path "$ADMIN_USER")
    case "$ADMIN_GENERATED_KEY" in
      "${state_admin_home}/.ssh/"*) ;;
      *) ADMIN_GENERATED_KEY="" ;;
    esac
    if [[ -n "$ADMIN_GENERATED_KEY" && ! -f "$ADMIN_GENERATED_KEY" ]]; then ADMIN_GENERATED_KEY=""; fi
  fi
  if [[ -n "$SSH_PORTS_ARG" ]]; then
    # Явный --ssh-ports полностью заменяет список портов.
    SSH_PORTS="$SSH_PORTS_ARG"
  else
    # Без --ssh-ports приоритет у сохранённого state. Текущие порты sshd
    # используются только на чистом сервере, где state ещё нет.
    local current_ports
    current_ports=$(ssh_ports | tr '\n' ' ' || true)
    if [[ -z "$SSH_PORTS" ]]; then
      SSH_PORTS="${current_ports:-22}"
    fi
  fi
  # Валидируем и убираем дубликаты до любых изменений конфигурации.
  SSH_PORTS=$(normalize_ssh_ports "$SSH_PORTS" | tr '\n' ' ' | sed 's/ $//')
}

save_state() {
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR" 2>/dev/null || true
  local tmp
  tmp=$(mktemp "${STATE_DIR}/.state.XXXXXX")
  {
    printf 'ADMIN_USER=%q\n' "$ADMIN_USER"
    printf 'SSH_PORTS=%q\n' "$SSH_PORTS"
    printf 'SSH_KEYS_ONLY=%q\n' "$SSH_KEYS_ONLY"
    printf 'ADMIN_GENERATED_KEY=%q\n' "${ADMIN_GENERATED_KEY:-}"
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

install_base_packages() {
  if [[ "$DRY_RUN" == "1" ]]; then return 0; fi
  export DEBIAN_FRONTEND=noninteractive
  local -a pkgs=(openssh-server openssh-client sudo iproute2 nftables ca-certificates openssl util-linux)
  if [[ "$BASE_SETUP" == "1" ]]; then
    info "Обновление списков и установленных пакетов (apt-get update && apt-get upgrade)..."
    apt-get update -y >/dev/null 2>&1 || die "apt-get update не удался"
    NEEDRESTART_MODE=l apt-get upgrade -y \
      -o Dpkg::Options::="--force-confdef" \
      -o Dpkg::Options::="--force-confold" >/dev/null 2>&1 \
      || die "apt-get upgrade завершился с ошибкой"
    ok "Установленные пакеты обновлены (apt-get upgrade)"

    info "Установка базовых пакетов и утилит..."
    pkgs+=(net-tools curl mc nano htop logrotate systemd-timesyncd locales tzdata)
    if [[ "$AUTO_UPDATES" == "1" ]]; then
      pkgs+=(unattended-upgrades)
    fi
  else
    info "Режим без базовой настройки: устанавливаю только минимальные пакеты для SSH/firewall (без apt-get upgrade)..."
    apt-get update -y >/dev/null 2>&1 || die "apt-get update не удался"
  fi
  if [[ "$FAIL2BAN" == "1" && "$SSH_HARDENING" == "1" ]]; then
    pkgs+=(fail2ban python3-systemd)
  fi
  apt-get install -y --no-install-recommends "${pkgs[@]}" >/dev/null 2>&1 \
    || die "Не удалось установить пакеты"
  ok "Пакеты установлены"
}

# ------------------------------ Incus (опционально) ---------------------------
install_incus() {
  [[ "$INCUS_INSTALL" == "1" ]] || return 0
  if [[ "$DRY_RUN" == "1" ]]; then
    ok "Incus dry-run: Debian backports (trixie-backports), пакеты incus и btrfs-progs, запуск incus.service"
    return 0
  fi

  info "Установка Incus LTS 7.0 из Debian backports..."
  export DEBIAN_FRONTEND=noninteractive
  local codename backports_suite backports_file backports_tmp
  local f backup_apt_dir="" have_backports=0
  local candidate="" installed_pkg_ver="" incus_ver ready=0 existing_ver="" api_info=""
  local incus_group group_ok=0

  # shellcheck disable=SC1091
  codename=$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}")
  if [[ ! "$codename" =~ ^[a-z0-9]+$ ]]; then
    warn "Incus: не удалось определить codename Debian (codename='${codename}')"
    return 1
  fi
  backports_suite="${codename}-backports"
  backports_file="/etc/apt/sources.list.d/debian13-server-setup-backports.sources"

  if command -v incus >/dev/null 2>&1; then
    existing_ver=$(timeout 5 incus --version 2>/dev/null | head -n1 || true)
    if [[ -n "$existing_ver" && ! "$existing_ver" =~ ^(6\.|7\.0(\.|$)) ]]; then
      warn "Incus: обнаружена версия ${existing_ver}. Автоматически переключать её на LTS 7.0 из backports не буду — обновите Incus вручную."
      return 1
    fi
  fi

  # Отключаем сторонние apt-источники Incus, оставшиеся от прежних запусков.
  for f in /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
    [[ -f "$f" && "$f" != "$backports_file" ]] || continue
    if grep -Eq 'https?://[^[:space:]]*/incus/(lts-|stable|daily)' "$f" 2>/dev/null; then
      if [[ -z "$backup_apt_dir" ]]; then
        if ! mkdir -p "$BACKUP_DIR" || ! backup_apt_dir=$(mktemp -d "${BACKUP_DIR}/incus-apt-XXXXXX"); then
          warn "Incus: не удалось создать каталог резервной копии для сторонних источников apt"
          return 1
        fi
      fi
      if ! mv -f "$f" "${backup_apt_dir}/$(basename "$f")"; then
        warn "Incus: не удалось отключить сторонний источник ${f}"
        return 1
      fi
      info "Incus: сторонний apt-источник $(basename "$f") отключён (резервная копия: ${backup_apt_dir})"
    fi
  done

  # Подключаем Debian backports, если он ещё не настроен в другом файле.
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [[ -f "$f" && "$f" != "$backports_file" ]] || continue
    if awk -v suite="$backports_suite" '!/^[[:space:]]*#/ && $0 ~ "(^|[[:space:]])" suite "([[:space:]]|$)" {found=1; exit} END {exit(found ? 0 : 1)}' "$f" 2>/dev/null; then
      have_backports=1
      break
    fi
  done
  if [[ -f "$backports_file" || "$have_backports" == "0" ]]; then
    backports_tmp=$(mktemp /etc/apt/sources.list.d/.debian-backports.XXXXXX) \
      || { warn "Incus: не удалось создать временный файл источника backports"; return 1; }
    if ! cat > "$backports_tmp" <<EOF
Types: deb
URIs: http://deb.debian.org/debian
Suites: ${backports_suite}
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
    then
      rm -f "$backports_tmp"
      warn "Incus: не удалось записать источник Debian backports"
      return 1
    fi
    chmod 644 "$backports_tmp"
    mv -f "$backports_tmp" "$backports_file" \
      || { rm -f "$backports_tmp"; warn "Incus: не удалось установить ${backports_file}"; return 1; }
    info "Incus: подключён Debian backports (${backports_suite})"
  else
    info "Incus: Debian backports уже настроен (${backports_suite})"
  fi

  if ! apt-get update -y >/dev/null 2>&1; then
    warn "Incus: apt-get update с Debian backports завершился с ошибкой"
    return 1
  fi
  # apt-cache policy без -t показывает кандидата из основного trixie (6.x),
  # поэтому ищем версию именно в trixie-backports через madison.
  candidate=$(apt-cache madison incus 2>/dev/null \
    | awk -v suite="$backports_suite" 'index($0, suite "/") {print $3; exit}' || true)
  if [[ -z "$candidate" ]]; then
    warn "Incus: пакет incus не найден в ${backports_suite}"
    return 1
  fi
  if [[ "$candidate" != *~bpo* ]]; then
    warn "Incus: кандидат '${candidate}' не является пакетом Debian backports (${backports_suite})"
    return 1
  fi
  if ! apt-get install -y -t "$backports_suite" incus btrfs-progs; then
    warn "Incus: apt-get install -t ${backports_suite} incus btrfs-progs завершился с ошибкой"
    return 1
  fi

  incus_ver=$(incus --version 2>/dev/null | head -n1 || true)
  if [[ ! "$incus_ver" =~ ^7\.0(\.|$) ]]; then
    warn "Incus: установленная версия '${incus_ver:-неизвестно}' не принадлежит ветке 7.0 LTS"
    return 1
  fi
  installed_pkg_ver=$(dpkg-query -W -f='${Version}' incus 2>/dev/null || true)
  if [[ "$installed_pkg_ver" != *~bpo* ]]; then
    warn "Incus: установленный пакет incus ${installed_pkg_ver:-?} не из backports — возможно, уже установлена более новая версия из другого источника; автоматический даунгрейд не выполняю."
    return 1
  fi
  if ! command -v btrfs >/dev/null 2>&1 || ! command -v mkfs.btrfs >/dev/null 2>&1; then
    warn "Incus: btrfs-progs установлен, но утилиты btrfs/mkfs.btrfs не найдены — btrfs storage pool может быть недоступен"
    return 1
  fi

  for incus_group in incus-admin incus; do
    if ! getent group "$incus_group" >/dev/null 2>&1; then
      groupadd --system "$incus_group" || { warn "Incus: не удалось создать группу ${incus_group}"; return 1; }
    fi
  done
  systemctl enable incus.socket incus.service >/dev/null 2>&1 \
    || warn "Incus: не удалось включить incus.socket/incus.service в автозагрузку"
  info "Incus: перезапуск incus.service для обновления списка storage-драйверов (btrfs-progs)..."
  if ! systemctl start incus.socket >/dev/null 2>&1 || ! systemctl restart incus.service; then
    warn "Incus: не удалось запустить/перезапустить incus.service"
    journalctl -u incus -n 30 --no-pager 2>/dev/null || true
    return 1
  fi
  systemctl enable --now incus-user.socket >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5; do
    if service_active incus && timeout 5 incus version >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 1
  done
  if [[ "$ready" != "1" ]]; then
    warn "Incus установлен, но демон пока не отвечает — проверьте: systemctl status incus; journalctl -u incus -n 50"
    return 1
  fi
  api_info=$(timeout 5 incus query /1.0 2>/dev/null || true)
  if [[ -n "$api_info" ]] && ! grep -Eq '"name"[[:space:]]*:[[:space:]]*"btrfs"' <<< "$api_info"; then
    warn "Incus: драйвер btrfs не отображается в списке доступных — проверьте: btrfs version; journalctl -u incus -n 50 --no-pager"
  fi

  if id "$ADMIN_USER" >/dev/null 2>&1; then
    group_ok=1
    if usermod -aG incus-admin "$ADMIN_USER"; then
      :
    else
      warn "Incus: не удалось добавить ${ADMIN_USER} в группу incus-admin"
      group_ok=0
    fi
    if usermod -aG incus "$ADMIN_USER"; then
      :
    else
      warn "Incus: не удалось добавить ${ADMIN_USER} в группу incus"
      group_ok=0
    fi
    if [[ "$group_ok" == "1" ]]; then
      ok "Incus: ${ADMIN_USER} добавлен в группы incus-admin и incus (нужен новый вход)"
    fi
  else
    info "Incus: пользователь ${ADMIN_USER} ещё не создан — добавьте его в группы incus-admin и incus вручную при необходимости"
  fi
  ok "Incus LTS ${incus_ver} установлен и запущен; btrfs-progs установлен (Debian backports)"
  return 0
}

# ------------------------------ базовая настройка ----------------------------
PS1_LINE='PS1="\[\033[1;33;1;32m\]\u@\h:\[\033[1;31m\]\w$ \[\033[0m\]\[\033[0m\]"'

add_ps1_to_bashrc() {
  local target_user="$1" home_dir rc
  home_dir=$(getent passwd "$target_user" | cut -d: -f6 || true)
  if [[ -z "$home_dir" || ! -d "$home_dir" ]]; then return 0; fi
  rc="${home_dir}/.bashrc"
  if [[ ! -f "$rc" ]]; then
    touch "$rc"
    chown "${target_user}:${target_user}" "$rc" 2>/dev/null || true
    chmod 644 "$rc" 2>/dev/null || true
  fi
  if grep -qxF "$PS1_LINE" "$rc" 2>/dev/null; then
    return 0
  fi
  printf '\n%s\n' "$PS1_LINE" >> "$rc"
  chown "${target_user}:${target_user}" "$rc" 2>/dev/null || true
}

ensure_login_sources_bashrc() {
  local target_user="$1" home_dir profile_file="" other_profile
  home_dir=$(getent passwd "$target_user" | cut -d: -f6 || true)
  if [[ -z "$home_dir" || ! -d "$home_dir" ]]; then return 0; fi
  for profile_file in "${home_dir}/.bash_profile" "${home_dir}/.bash_login" "${home_dir}/.profile"; do
    if [[ -f "$profile_file" ]]; then break; fi
  done
  if [[ ! -f "$profile_file" ]]; then
    profile_file="${home_dir}/.profile"
    touch "$profile_file" || return 0
  fi
  if grep -qE '(^|[[:space:]])(source|\.)[[:space:]]+.*\.bashrc' "$profile_file" 2>/dev/null; then
    return 0
  fi
  # .bash_profile может подключать .profile, который сам подключает .bashrc.
  if [[ "$profile_file" != "${home_dir}/.profile" ]]; then
    other_profile="${home_dir}/.profile"
    if grep -qE '(^|[[:space:]])(source|\.)[[:space:]]+.*\.profile' "$profile_file" 2>/dev/null \
       && grep -qE '\.bashrc' "$other_profile" 2>/dev/null; then
      return 0
    fi
  fi
  # shellcheck disable=SC2016
  {
    printf '\n# Managed by debian13-server-setup.sh: load .bashrc in login shells\n'
    printf 'if [ -n "$BASH_VERSION" ] && [ -f "$HOME/.bashrc" ]; then\n'
    printf '    . "$HOME/.bashrc"\n'
    printf 'fi\n'
  } >> "$profile_file"
  chown "${target_user}:${target_user}" "$profile_file" 2>/dev/null || true
}

configure_terminal_prompt() {
  if [[ "$BASE_SETUP" != "1" ]]; then return 0; fi
  if [[ "$DRY_RUN" == "1" ]]; then
    ok "Prompt dry-run: добавление цветного PS1 в .bashrc (root и ${ADMIN_USER})"
    return 0
  fi
  add_ps1_to_bashrc root
  ensure_login_sources_bashrc root
  if id "$ADMIN_USER" >/dev/null 2>&1; then
    add_ps1_to_bashrc "$ADMIN_USER"
    ensure_login_sources_bashrc "$ADMIN_USER"
  fi
  if [[ -f /etc/skel/.bashrc ]] && ! grep -qxF "$PS1_LINE" /etc/skel/.bashrc 2>/dev/null; then
    printf '\n%s\n' "$PS1_LINE" >> /etc/skel/.bashrc
  fi
  ok "Терминал раскрашен (PS1 добавлен в .bashrc)"
}

configure_swappiness() {
  if [[ "$BASE_SETUP" != "1" ]]; then return 0; fi
  local val="${SWAPPINESS}" answer=""
  if [[ -n "$SWAPPINESS_ARG" ]]; then
    val="$SWAPPINESS_ARG"
  elif [[ "$DRY_RUN" != "1" && "$ASSUME_YES" != "1" && -t 0 ]]; then
    while true; do
      read -r -p "vm.swappiness (0..100) [${SWAPPINESS}]: " answer || true
      answer="${answer:-$SWAPPINESS}"
      if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= 0 && answer <= 100 )); then
        val="$answer"
        break
      fi
      warn "Введите целое число от 0 до 100."
    done
  fi
  if [[ ! "$val" =~ ^[0-9]+$ ]] || (( val < 0 || val > 100 )); then
    die "Некорректное значение --swappiness: ${val} (ожидается 0..100)"
  fi
  SWAPPINESS="$val"
  if [[ "$DRY_RUN" == "1" ]]; then
    if [[ -n "$SWAPPINESS_ARG" ]]; then
      ok "Swappiness dry-run: vm.swappiness = ${SWAPPINESS} в /etc/sysctl.d/99-swappiness.conf"
    else
      ok "Swappiness dry-run: vm.swappiness = ${SWAPPINESS} (по умолчанию; интерактивный выбор или --swappiness)"
    fi
    return 0
  fi
  mkdir -p /etc/sysctl.d
  tee /etc/sysctl.d/99-swappiness.conf >/dev/null <<EOF
vm.swappiness = ${SWAPPINESS}
EOF
  chmod 644 /etc/sysctl.d/99-swappiness.conf
  if sysctl --system >/dev/null 2>&1; then
    ok "Swap: vm.swappiness = $(sysctl -n vm.swappiness 2>/dev/null || echo "$SWAPPINESS")"
  else
    sysctl -p /etc/sysctl.d/99-swappiness.conf >/dev/null 2>&1 \
      || warn "Не удалось применить sysctl (возможно, контейнер без прав на /proc/sys)"
  fi
  if ! any_swap_active; then
    info "Swap-раздел/файл сейчас не активен; vm.swappiness=${SWAPPINESS} начнёт действовать, если подключите swap."
  fi
}

swapfile_active() {
  swapon --show --noheadings 2>/dev/null | awk -v f="$SWAPFILE" '$1==f {found=1} END {exit(found ? 0 : 1)}'
}

any_swap_active() {
  [[ -n "$(swapon --show --noheadings 2>/dev/null || true)" ]]
}

ensure_swap_in_fstab() {
  if ! grep -qE '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab; then
    cp -a /etc/fstab "/etc/fstab.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
    printf '\n/swapfile   none    swap    sw    0   0\n' >> /etc/fstab \
      || warn "fstab: не удалось добавить запись /swapfile"
    ok "fstab: добавлена запись /swapfile"
  fi
}

configure_swap() {
  if [[ "$BASE_SETUP" != "1" ]]; then return 0; fi
  if [[ "$NO_SWAP" == "1" ]]; then
    info "Swap: создание swapfile отключено (--no-swap)"
    return 0
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    if swapfile_active; then
      if [[ -n "$SWAP_SIZE_ARG" ]]; then
        ok "Swap dry-run: ${SWAPFILE} уже активен; при --swap-size ${SWAP_SIZE_ARG}G будет пересоздан, если размер отличается"
      else
        ok "Swap dry-run: ${SWAPFILE} уже активен"
      fi
    elif [[ -n "$SWAP_SIZE_ARG" ]]; then
      ok "Swap dry-run: создать ${SWAPFILE} ${SWAP_SIZE_ARG}G, mkswap/swapon, запись в /etc/fstab"
    else
      ok "Swap dry-run: интерактивный выбор размера (или --swap-size <GB>); сейчас swap не активен"
    fi
    return 0
  fi

  local size="" answer="" recreate_active=0 current_bytes=""
  if swapfile_active; then
    current_bytes=$(stat -c %s "$SWAPFILE" 2>/dev/null || true)
    info "Swap: ${SWAPFILE} уже активен${current_bytes:+ (${current_bytes} байт)}"
    if [[ -n "$SWAP_SIZE_ARG" ]]; then
      size="$SWAP_SIZE_ARG"
      if [[ "$size" =~ ^[0-9]+$ && "$current_bytes" =~ ^[0-9]+$ ]] \
         && (( current_bytes == size * 1024 * 1024 * 1024 )); then
        info "Swap: ${SWAPFILE} уже имеет размер ${size}G — пересоздание не требуется"
        ensure_swap_in_fstab
        return 0
      fi
      info "Swap: ${SWAPFILE} будет пересоздан под размер ${size}G"
      recreate_active=1
    elif [[ ! -t 0 ]]; then
      info "Swap: ${SWAPFILE} уже активен; размер не изменяю (используйте --swap-size <GB>)"
      ensure_swap_in_fstab
      return 0
    elif ask_yes_no "Swap: ${SWAPFILE} уже активен. Пересоздать с другим размером?" "n"; then
      while true; do
        read -r -p "Новый размер swapfile в ГБ (1..128) [${SWAP_DEFAULT_GB}]: " answer || true
        answer="${answer:-$SWAP_DEFAULT_GB}"
        if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= 1 && answer <= 128 )); then
          size="$answer"
          break
        fi
        warn "Некорректный размер. Введите целое число от 1 до 128 ГБ."
      done
      if [[ "$current_bytes" =~ ^[0-9]+$ ]] \
         && (( current_bytes == size * 1024 * 1024 * 1024 )); then
        info "Swap: размер не изменился (${size}G) — оставляю текущий ${SWAPFILE}"
        ensure_swap_in_fstab
        return 0
      fi
      recreate_active=1
    else
      info "Swap: оставляю текущий ${SWAPFILE}"
      ensure_swap_in_fstab
      return 0
    fi
  else
    if [[ -n "$SWAP_SIZE_ARG" ]]; then
      size="$SWAP_SIZE_ARG"
    elif [[ "$ASSUME_YES" == "1" ]]; then
      if any_swap_active; then
        info "Swap уже активен; дополнительный ${SWAPFILE} не создаю (--yes, по умолчанию нет)."
        return 0
      fi
      size="$SWAP_DEFAULT_GB"
    else
      if [[ ! -t 0 ]]; then
        info "Swap: нет TTY для интерактивного выбора; используйте --swap-size <GB> (swapfile не создан)"
        return 0
      fi
      if any_swap_active; then
        if ! ask_yes_no "Swap уже активен. Создать дополнительный ${SWAPFILE}?" "n"; then
          info "Swap: оставляю как есть"
          return 0
        fi
      else
        if ! ask_yes_no "Создать swapfile ${SWAPFILE}?" "y"; then
          info "Swap: пропущено"
          return 0
        fi
      fi
      while true; do
        read -r -p "Размер swapfile в ГБ [${SWAP_DEFAULT_GB}]: " answer || true
        answer="${answer:-$SWAP_DEFAULT_GB}"
        if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= 1 && answer <= 128 )); then
          size="$answer"
          break
        fi
        warn "Некорректный размер. Введите целое число от 1 до 128 ГБ."
      done
    fi
  fi

  if [[ ! "$size" =~ ^[0-9]+$ ]] || (( size < 1 || size > 128 )); then
    die "Некорректный размер swap: ${size} (ожидается целое 1..128 ГБ)"
  fi

  local need_kb=$(( size * 1024 * 1024 )) avail_kb
  avail_kb=$(df -Pk / | awk 'NR==2 {print $4}' 2>/dev/null || echo 0)
  if [[ "$avail_kb" =~ ^[0-9]+$ ]] && (( avail_kb < need_kb )); then
    die "Недостаточно места для ${SWAPFILE} ${size}G (свободно ~$(( avail_kb / 1024 / 1024 ))G на /)"
  fi

  if [[ "$recreate_active" == "1" ]]; then
    info "Swap: отключаю текущий ${SWAPFILE} и пересоздаю (${size}G)..."
    if ! swapoff "$SWAPFILE"; then
      die "Не удалось отключить ${SWAPFILE} (возможно, не хватает свободной памяти). Текущий swap не изменён."
    fi
    if ! rm -f "$SWAPFILE"; then
      swapon "$SWAPFILE" 2>/dev/null || true
      die "Не удалось удалить старый ${SWAPFILE}; старый swap возвращён в работу."
    fi
  elif [[ -e "$SWAPFILE" ]]; then
    if [[ -t 0 && -z "$SWAP_SIZE_ARG" ]]; then
      if ! ask_yes_no "Файл ${SWAPFILE} уже существует и не активен. Пересоздать?" "n"; then
        info "Swap: оставляю существующий ${SWAPFILE}"
        return 0
      fi
    else
      warn "Файл ${SWAPFILE} существует и не активен — пересоздаю (${size}G)"
    fi
    rm -f "$SWAPFILE"
  fi

  info "Создание ${SWAPFILE} (${size}G)..."
  local create_ok=1
  if ! fallocate -l "${size}G" "$SWAPFILE" 2>/dev/null; then
    warn "fallocate не сработал — создаю файл через dd..."
    if ! dd if=/dev/zero of="$SWAPFILE" bs=1M count=$(( size * 1024 )) status=none; then
      create_ok=0
    fi
  fi
  if [[ "$create_ok" == "1" ]]; then
    if ! chmod 600 "$SWAPFILE" || ! mkswap "$SWAPFILE" >/dev/null || ! swapon "$SWAPFILE"; then
      create_ok=0
    fi
  fi
  if [[ "$create_ok" != "1" ]]; then
    rm -f "$SWAPFILE"
    die "Не удалось создать/включить ${SWAPFILE} (${size}G)"
  fi
  ls -lh "$SWAPFILE"

  if grep -qE '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab; then
    info "fstab: запись /swapfile уже есть"
  else
    ensure_swap_in_fstab
  fi

  swapon -s
  if [[ "$recreate_active" == "1" ]]; then
    ok "Swap пересоздан: ${SWAPFILE} (${size}G)"
  else
    ok "Swap активен: ${SWAPFILE} (${size}G)"
  fi
}

configure_sysctl_tuning() {
  if [[ "$BASE_SETUP" != "1" || "$TUNING" != "1" ]]; then return 0; fi
  local conf="/etc/sysctl.d/99-server-tuning.conf"
  if [[ "$DRY_RUN" == "1" ]]; then
    ok "Tuning dry-run: security/network sysctl + BBR (если доступен) в ${conf}"
    return 0
  fi

  modprobe tcp_bbr 2>/dev/null || true
  modprobe yama 2>/dev/null || true
  local bbr=0 avail_cc
  avail_cc=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)
  if grep -qw bbr <<< "$avail_cc"; then
    bbr=1
  fi

  mkdir -p /etc/sysctl.d
  {
    cat <<'EOF'
# Managed by debian13-server-setup.sh
# --- security ---
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
kernel.yama.ptrace_scope = 1
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.tcp_syncookies = 1
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
# --- network performance ---
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 4096
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
    # Не забираем в ephemeral-диапазон порты SSH/веб-сервисов (80, 443,
    # 2124, 8444-8452): иначе после перезагрузки возможен конфликт bind.
    net.ipv4.ip_local_port_range = 32768 60999
EOF
    if [[ "$bbr" == "1" ]]; then
      cat <<'EOF'
# --- BBR ---
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    fi
  } > "$conf"
  chmod 644 "$conf"

  if [[ "$bbr" == "1" ]]; then
    mkdir -p /etc/modules-load.d
    printf 'tcp_bbr\n' > /etc/modules-load.d/tcp_bbr.conf
    chmod 644 /etc/modules-load.d/tcp_bbr.conf
  fi

  if sysctl --system >/dev/null 2>&1; then
    local cc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    ok "Sysctl: security/network tuning применён (congestion: ${cc:-?}; BBR: $([[ "$bbr" == "1" ]] && echo yes || echo no))"
  else
    sysctl --system 2>&1 | tail -n 5 >&2 || true
    warn "sysctl --system завершился с ошибками — проверьте ${conf}"
  fi
}

configure_auto_updates() {
  if [[ "$BASE_SETUP" != "1" || "$AUTO_UPDATES" != "1" ]]; then return 0; fi
  if [[ "$DRY_RUN" == "1" ]]; then
    ok "Auto-updates dry-run: unattended-upgrades + /etc/apt/apt.conf.d/20auto-upgrades"
    return 0
  fi
  mkdir -p /etc/apt/apt.conf.d
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
EOF
  chmod 644 /etc/apt/apt.conf.d/20auto-upgrades
  systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
  local timers
  timers=$(systemctl list-timers --all --no-pager 2>/dev/null || true)
  if grep -q 'apt-daily-upgrade.timer' <<< "$timers"; then
    ok "Автообновления: unattended-upgrades включён (security-обновления)"
  else
    warn "Автообновления: unattended-upgrades установлен, но таймер apt-daily-upgrade.timer не найден"
  fi
}

configure_ntp() {
  if [[ "$BASE_SETUP" != "1" ]]; then return 0; fi
  if [[ "$DRY_RUN" == "1" ]]; then
    ok "NTP dry-run: systemd-timesyncd / timedatectl set-ntp true"
    return 0
  fi
  if command -v timedatectl >/dev/null 2>&1; then
    systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true
    timedatectl set-ntp true >/dev/null 2>&1 || true
    local ntp_sync
    ntp_sync=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
    if grep -qx yes <<< "$ntp_sync"; then
      ok "NTP: синхронизация активна (systemd-timesyncd)"
    else
      info "NTP: systemd-timesyncd включён; синхронизация может занять время"
    fi
  else
    warn "NTP: timedatectl не найден — пропускаю"
  fi
}

configure_logging() {
  if [[ "$BASE_SETUP" != "1" ]]; then return 0; fi
  local journald_dropin="/etc/systemd/journald.conf.d/99-debian13-server-setup.conf"
  local logrotate_conf="/etc/logrotate.conf"
  local logrotate_timer_dropin="/etc/systemd/system/logrotate.timer.d/10-debian13-server-setup.conf"

  if [[ -z "$LOG_LIMIT_MB" || -z "$LOG_ROTATE_MAXSIZE_MB" ]]; then
    if ! set_log_limits_from_gb "$LOG_LIMIT_GB"; then
      LOG_LIMIT_GB="0.5"
      set_log_limits_from_gb "$LOG_LIMIT_GB" || { warn "Логи: не удалось вычислить лимит"; return 1; }
    fi
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    ok "Логи dry-run: journald ≤${LOG_LIMIT_MB}M (файлы до ${LOG_ROTATE_MAXSIZE_MB}M/сутки, хранение 14 дней); logrotate — daily, maxsize ${LOG_ROTATE_MAXSIZE_MB}M, rotate 7, compress; таймер каждые 6 часов"
    return 0
  fi

  info "Настройка journald и logrotate (лимит журнала ${LOG_LIMIT_MB}M, частая ротация)..."
  local backup_dir
  backup_dir="${BACKUP_DIR}/logging-$(date +%Y%m%d-%H%M%S)"
  local f backup_needed=0
  for f in "$journald_dropin" "$logrotate_conf" "$logrotate_timer_dropin"; do
    [[ -f "$f" ]] || continue
    if ! grep -qF '# Managed by debian13-server-setup.sh' "$f" 2>/dev/null; then
      backup_needed=1
      break
    fi
  done
  if [[ "$backup_needed" == "1" ]]; then
    if ! mkdir -p "$backup_dir"; then
      warn "Логи: не удалось создать резервную копию ${backup_dir} — конфигурации не изменяю"
      return 1
    fi
    for f in "$journald_dropin" "$logrotate_conf" "$logrotate_timer_dropin"; do
      [[ -f "$f" ]] || continue
      if grep -qF '# Managed by debian13-server-setup.sh' "$f" 2>/dev/null; then continue; fi
      if ! cp -a "$f" "${backup_dir}/$(printf '%s' "$f" | tr '/' '_')"; then
        warn "Логи: не удалось сохранить ${f} в ${backup_dir} — конфигурации не изменяю"
        return 1
      fi
    done
    info "Логи: исходные конфигурации сохранены в ${backup_dir}"
  fi

  mkdir -p /etc/systemd/journald.conf.d
  local max_files
  max_files=$(( (LOG_LIMIT_MB + LOG_ROTATE_MAXSIZE_MB - 1) / LOG_ROTATE_MAXSIZE_MB + 10 ))
  (( max_files < 20 )) && max_files=20
  (( max_files > 1000 )) && max_files=1000
  cat > "$journald_dropin" <<EOF
# Managed by debian13-server-setup.sh
[Journal]
Storage=persistent
SystemMaxUse=${LOG_LIMIT_MB}M
SystemMaxFileSize=${LOG_ROTATE_MAXSIZE_MB}M
MaxFileSec=1day
SystemMaxFiles=${max_files}
MaxRetentionSec=14d
EOF
  chmod 644 "$journald_dropin"
  if getent group systemd-journal >/dev/null 2>&1; then
    install -d -m 2755 -g systemd-journal /var/log/journal 2>/dev/null || true
  fi

  mkdir -p /etc/logrotate.d
  cat > "$logrotate_conf" <<EOF
# Managed by debian13-server-setup.sh
# Общие ограничения: ротация раз в сутки, при превышении ${LOG_ROTATE_MAXSIZE_MB}M, 7 архивных копий.
daily
rotate 7
maxsize ${LOG_ROTATE_MAXSIZE_MB}M
compress
delaycompress
dateext
dateformat -%Y%m%d-%H%M%S
missingok
notifempty
su root adm

include /etc/logrotate.d

/var/log/wtmp /var/log/btmp {
    monthly
    rotate 2
    maxsize 10M
    nocompress
    nodateext
    missingok
    notifempty
    create 0660 root utmp
}
EOF
  chmod 644 "$logrotate_conf"

  mkdir -p /etc/systemd/system/logrotate.timer.d
  cat > "$logrotate_timer_dropin" <<'EOF'
# Managed by debian13-server-setup.sh
[Timer]
OnCalendar=
OnCalendar=*-*-* 00/6:00:00
AccuracySec=15m
Persistent=true
EOF
  chmod 644 "$logrotate_timer_dropin"

  if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload || true
    if ! systemctl restart systemd-journald >/dev/null 2>&1; then
      warn "Логи: не удалось перезапустить systemd-journald"
    fi
  fi
  if command -v journalctl >/dev/null 2>&1; then
    journalctl --vacuum-time=14d >/dev/null 2>&1 || true
    journalctl --vacuum-size="${LOG_LIMIT_MB}M" >/dev/null 2>&1 || true
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable logrotate.timer >/dev/null 2>&1 || true
    if ! systemctl restart logrotate.timer >/dev/null 2>&1; then
      warn "Логи: не удалось включить/перезапустить logrotate.timer"
    fi
  fi
  if command -v logrotate >/dev/null 2>&1; then
    if logrotate -d "$logrotate_conf" >/dev/null 2>&1; then
      ok "logrotate: конфигурация проверена (daily, maxsize ${LOG_ROTATE_MAXSIZE_MB}M, rotate 7, compress, каждые 6 часов)"
    else
      warn "logrotate: проверка logrotate -d завершилась с ошибкой — проверьте ${logrotate_conf}"
    fi
  fi
  ok "Логи: journald ≤${LOG_LIMIT_MB}M/14d; logrotate — daily/maxsize ${LOG_ROTATE_MAXSIZE_MB}M/rotate 7/compress; таймер каждые 6 часов"
  return 0
}

# ------------------------------ nftables ------------------------------------
normalize_port_list() {
  local input="${1//,/ }" p n
  local -a out=() items=()
  read -r -a items <<< "${input//$'\n'/ }"
  for p in "${items[@]}"; do
    if [[ ! "$p" =~ ^[0-9]{1,5}$ ]]; then
      die "Некорректный порт: ${p} (ожидается 1..65535)"
    fi
    n=$((10#$p))
    if (( n < 1 || n > 65535 )); then
      die "Некорректный порт: ${p} (ожидается 1..65535)"
    fi
    out+=("$n")
  done
  if (( ${#out[@]} > 0 )); then
    printf '%s\n' "${out[@]}" | sort -nu | tr '\n' ' ' | sed 's/ $//'
  fi
}

nft_table_present() {
  command -v nft >/dev/null 2>&1 \
    && nft list table "$NFT_TABLE_FAMILY" "$NFT_TABLE_NAME" >/dev/null 2>&1
}

load_firewall_state() {
  FIREWALL_STATE_LOADED=0
  if [[ -f "$FIREWALL_STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$FIREWALL_STATE_FILE"
    FIREWALL_STATE_LOADED=1
  elif [[ "$DRY_RUN" == "1" && -f /etc/ssh-hardening/firewall.env ]]; then
    # В dry-run читаем сохранённый список портов только на чтение.
    # shellcheck disable=SC1091
    . /etc/ssh-hardening/firewall.env
    FIREWALL_STATE_LOADED=1
  fi
  ALLOWED_TCP_PORTS="${ALLOWED_TCP_PORTS:-}"
  ALLOWED_UDP_PORTS="${ALLOWED_UDP_PORTS:-}"
}

save_firewall_state() {
  mkdir -p "$STATE_DIR" || return 1
  chmod 700 "$STATE_DIR" 2>/dev/null || true
  local tmp
  tmp=$(mktemp "${STATE_DIR}/.firewall.XXXXXX") || return 1
  {
    printf 'ALLOWED_TCP_PORTS=%q\n' "$ALLOWED_TCP_PORTS"
    printf 'ALLOWED_UDP_PORTS=%q\n' "$ALLOWED_UDP_PORTS"
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp"
  mv -f "$tmp" "$FIREWALL_STATE_FILE"
}

# Возвращает в INCUS_BRIDGE_NAMES имена мостов Incus, не подходящие под
# стандартную маску incusbr* (их нужно перечислить в правилах точно).
# INCUS_BRIDGES_PRESENT=1 означает, что на хосте есть хотя бы один мост Incus.
discover_incus_bridges() {
  INCUS_BRIDGE_NAMES=()
  INCUS_BRIDGES_PRESENT=0
  local name type managed b candidate

  if command -v incus >/dev/null 2>&1; then
    while IFS=, read -r name type managed; do
      [[ "$type" == "bridge" ]] || continue
      managed="${managed//[[:space:]]/}"
      case "$managed" in
        YES|yes|true|True|1) ;;
        *) continue ;;
      esac
      [[ "$name" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]] || continue
      INCUS_BRIDGES_PRESENT=1
      [[ "$name" == incusbr* ]] && continue
      candidate=1
      for b in "${INCUS_BRIDGE_NAMES[@]:-}"; do
        if [[ "$b" == "$name" ]]; then candidate=0; break; fi
      done
      if [[ "$candidate" == "1" ]]; then INCUS_BRIDGE_NAMES+=("$name"); fi
    done < <(timeout 5 incus network list --format csv -c n,t,m 2>/dev/null || true)
  fi

  if command -v ip >/dev/null 2>&1; then
    while IFS= read -r name; do
      [[ -n "$name" ]] || continue
      INCUS_BRIDGES_PRESENT=1
    done < <(ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | sed 's/@.*//' | grep -E '^incusbr' || true)
  fi
}

# При первом включении сохраняем уже работающие публичные сервисы, чтобы
# default deny не отключил их. Текущие SSH-порты сюда не входят: они
# разрешаются отдельно и не должны оставаться после переноса SSH.
snapshot_public_listeners() {
  command -v ss >/dev/null 2>&1 || {
    warn "nftables: утилита ss недоступна — существующие слушающие порты не сохранены."
    return 0
  }
  local listen_output rule port proto current_ssh
  current_ssh=" $(ssh_ports | tr '\n' ' ' || true) "
  if ! listen_output=$(ss -lntu 2>/dev/null); then
    warn "nftables: не удалось получить список слушающих портов — сохраните нужные вручную через --allow-tcp/--allow-udp."
    return 0
  fi
  while IFS= read -r rule; do
    [[ -n "$rule" ]] || continue
    port="${rule%/*}"
    proto="${rule#*/}"
    [[ "$port" =~ ^[0-9]+$ ]] || continue
    if [[ "$proto" == "tcp" && "$current_ssh" == *" $port "* ]]; then continue; fi
    if [[ "$proto" == "tcp" ]]; then
      ALLOWED_TCP_PORTS="${ALLOWED_TCP_PORTS:+${ALLOWED_TCP_PORTS} }${port}"
    elif [[ "$proto" == "udp" ]]; then
      ALLOWED_UDP_PORTS="${ALLOWED_UDP_PORTS:+${ALLOWED_UDP_PORTS} }${port}"
    fi
  done < <(printf '%s\n' "$listen_output" | awk '
    {
      loc=$5
      if (loc !~ /:[0-9]+$/) next
      pos=0
      for (i=length(loc); i>=1; i--) {
        if (substr(loc,i,1)==":") { pos=i; break }
      }
      if (pos==0) next
      addr=substr(loc,1,pos-1)
      port=substr(loc,pos+1)
      gsub(/^\[/,"",addr); gsub(/\]$/,"",addr)
      sub(/%.*$/,"",addr)
      if (addr ~ /^127\./ || addr=="::1" || addr ~ /^::ffff:127\./) next
      if (addr ~ /^fe80:/) next
      if ($1=="udp" && (port=="67" || port=="68" || port=="546" || port=="547")) next
      if (port+0 < 1 || port+0 > 65535) next
      if ($1 != "tcp" && $1 != "udp") next
      print port "/" $1
    }' | sort -u)
}

init_firewall_allowlist() {
  [[ "$MANAGE_FIREWALL" == "1" ]] || return 0
  load_firewall_state
  local arg_tcp="" arg_udp=""
  if [[ -n "$ALLOW_TCP_PORTS_ARG" ]]; then
    arg_tcp=$(normalize_port_list "$ALLOW_TCP_PORTS_ARG")
  fi
  if [[ -n "$ALLOW_UDP_PORTS_ARG" ]]; then
    arg_udp=$(normalize_port_list "$ALLOW_UDP_PORTS_ARG")
  fi
  ALLOWED_TCP_PORTS=$(normalize_port_list "${ALLOWED_TCP_PORTS:-} ${arg_tcp}")
  ALLOWED_UDP_PORTS=$(normalize_port_list "${ALLOWED_UDP_PORTS:-} ${arg_udp}")

  discover_incus_bridges
  if [[ "$MANAGE_FIREWALL" == "1" && "$INCUS_BRIDGES_PRESENT" != "1" ]]; then
    warn "nftables: мосты Incus не обнаружены — forward policy drop может нарушить маршрутизацию Docker/WireGuard/Tailscale. Скрипт рассчитан на Incus; проверьте правила после применения."
  fi
  if [[ "$FIREWALL_STATE_LOADED" != "1" ]] && ! nft_table_present; then
    if [[ "$INCUS_BRIDGES_PRESENT" == "1" ]]; then
      warn "nftables: обнаружены мосты Incus — автоматическое сохранение слушающих портов пропущено. Укажите нужные порты через --allow-tcp/--allow-udp."
    else
      snapshot_public_listeners
      ALLOWED_TCP_PORTS=$(normalize_port_list "$ALLOWED_TCP_PORTS")
      ALLOWED_UDP_PORTS=$(normalize_port_list "$ALLOWED_UDP_PORTS")
    fi
  fi
  if [[ -n "$ALLOWED_TCP_PORTS$ALLOWED_UDP_PORTS" ]]; then
    info "nftables: дополнительные разрешённые порты — TCP: ${ALLOWED_TCP_PORTS:-нет}, UDP: ${ALLOWED_UDP_PORTS:-нет}"
  fi
}

# Генерирует только собственную таблицу. Никакого "flush ruleset" здесь нет:
# Incus ведёт таблицу inet incus самостоятельно, и скрипт к ней не обращается.
write_nftables_config() {
  local path="$1" tcp_ports="$2" udp_ports="$3" bridge
  {
    printf '%s\n' '#!/usr/sbin/nft -f'
    printf '%s\n' '# Managed by debian13-server-setup.sh'
    printf '%s\n' '# Incus manages its own table inet incus. Do not add "flush ruleset":'
    printf '%s\n' '# this file atomically replaces only inet debian13_setup.'
    printf '\n'
    printf 'table %s %s\n' "$NFT_TABLE_FAMILY" "$NFT_TABLE_NAME"
    printf 'delete table %s %s\n' "$NFT_TABLE_FAMILY" "$NFT_TABLE_NAME"
    printf '\n'
    printf 'table %s %s {\n' "$NFT_TABLE_FAMILY" "$NFT_TABLE_NAME"
    if [[ -n "$tcp_ports" ]]; then
      printf '    set allowed_tcp_ports {\n'
      printf '        type inet_service\n'
      printf '        elements = { %s }\n' "${tcp_ports// /, }"
      printf '    }\n\n'
    fi
    if [[ -n "$udp_ports" ]]; then
      printf '    set allowed_udp_ports {\n'
      printf '        type inet_service\n'
      printf '        elements = { %s }\n' "${udp_ports// /, }"
      printf '    }\n\n'
    fi
    printf '    chain input {\n'
    printf '        type filter hook input priority 0; policy drop;\n\n'
    printf '        iifname "lo" accept\n'
    printf '        ct state established,related accept\n'
    printf '        ct state invalid drop\n\n'
    printf '        # Служебный ICMP/ICMPv6. Для IPv6 принимаем весь ICMPv6:\n'
    printf '        # ошибки, ping, NDP (включая RS/RA) и MLD нужны для SLAAC/адресов.\n'
    printf '        icmp type { destination-unreachable, time-exceeded, parameter-problem, echo-request } accept\n'
    printf '        meta l4proto ipv6-icmp accept\n\n'
    printf '        # DHCP-клиент на этом хосте (ответы сервера).\n'
    printf '        udp sport 67 udp dport 68 accept\n'
    printf '        udp sport 547 udp dport 546 accept\n\n'
    if [[ -n "$tcp_ports" ]]; then
      printf '        # SSH и явно разрешённые TCP-порты.\n'
      printf '        tcp dport @allowed_tcp_ports accept\n\n'
    fi
    if [[ -n "$udp_ports" ]]; then
      printf '        # Явно разрешённые UDP-порты.\n'
      printf '        udp dport @allowed_udp_ports accept\n\n'
    fi
    printf '        # Мосты Incus: только DHCP/DNS до хоста.\n'
    printf '        iifname "incusbr*" udp dport { 53, 67, 547 } accept\n'
    printf '        iifname "incusbr*" tcp dport 53 accept\n'
    for bridge in "${INCUS_BRIDGE_NAMES[@]:-}"; do
      [[ -n "$bridge" ]] || continue
      printf '        iifname "%s" udp dport { 53, 67, 547 } accept\n' "$bridge"
      printf '        iifname "%s" tcp dport 53 accept\n' "$bridge"
    done
    printf '    }\n'
    printf '\n'
    printf '    chain forward {\n'
    printf '        type filter hook forward priority 0; policy drop;\n\n'
    printf '        ct state invalid drop\n'
    printf '        ct state established,related accept\n'
    printf '        ct status dnat accept\n'
    printf '        # Разрешаем исходящий трафик контейнеров Incus; ответы и DNAT\n'
    printf '        # уже разрешены выше. Остальной transit отбрасывается.\n'
    printf '        iifname "incusbr*" accept\n'
    printf '        # Host-side интерфейсы Incus для routed NIC (veth) и ВМ (tap).\n'
    printf '        iifname "veth*" accept\n'
    printf '        iifname "tap*" accept\n'
    for bridge in "${INCUS_BRIDGE_NAMES[@]:-}"; do
      [[ -n "$bridge" ]] || continue
      printf '        iifname "%s" accept\n' "$bridge"
    done
    printf '    }\n'
    printf '}\n'
  } > "$path"
}

apply_firewall() {
  [[ "$MANAGE_FIREWALL" == "1" ]] || return 0
  local tcp_ports udp_ports tmp prev_file="" backup_file=""
  tcp_ports=$(normalize_port_list "${ALLOWED_TCP_PORTS:-} $*") || return 1
  udp_ports=$(normalize_port_list "${ALLOWED_UDP_PORTS:-}") || return 1

  if [[ "$DRY_RUN" == "1" ]]; then
    ok "nftables dry-run: ${NFT_TABLE}; default deny incoming; TCP: ${tcp_ports:-—}; UDP: ${udp_ports:-—}; таблица Incus inet incus не изменяется"
    return 0
  fi
  if ! command -v nft >/dev/null 2>&1; then
    warn "nft не найден — не могу применить firewall"
    return 1
  fi
  discover_incus_bridges
  tmp=$(mktemp /etc/.nftables.conf.XXXXXX) || { warn "nftables: не удалось создать временный файл"; return 1; }
  if ! write_nftables_config "$tmp" "$tcp_ports" "$udp_ports"; then
    rm -f "$tmp"
    warn "nftables: не удалось сформировать конфигурацию"
    return 1
  fi
  chmod 644 "$tmp"
  if ! nft -c -f "$tmp"; then
    rm -f "$tmp"
    warn "nftables: конфигурация не прошла nft -c — действующие правила не изменены"
    return 1
  fi

  if [[ -f "$NFT_CONFIG" ]]; then
    prev_file=$(mktemp /etc/.nftables.prev.XXXXXX) || { rm -f "$tmp"; return 1; }
    cp -p "$NFT_CONFIG" "$prev_file" || { rm -f "$tmp" "$prev_file"; return 1; }
    if ! grep -qF '# Managed by debian13-server-setup.sh' "$NFT_CONFIG" 2>/dev/null; then
      local bdir
      bdir="${BACKUP_DIR}/nftables-$(date +%Y%m%d-%H%M%S)"
      if mkdir -p "$bdir" && cp -a "$NFT_CONFIG" "${bdir}/nftables.conf"; then
        backup_file="${bdir}/nftables.conf"
        info "nftables: прежний ${NFT_CONFIG} сохранён в ${backup_file}"
      else
        warn "nftables: не удалось сохранить резервную копию ${NFT_CONFIG} — файл не заменяю"
        rm -f "$tmp" "$prev_file"
        return 1
      fi
    fi
  fi

  if ! mv -f "$tmp" "$NFT_CONFIG"; then
    rm -f "$tmp" "$prev_file"
    warn "nftables: не удалось записать ${NFT_CONFIG}"
    return 1
  fi
  if ! nft -f "$NFT_CONFIG"; then
    if [[ -n "$prev_file" ]]; then
      cp -p "$prev_file" "$NFT_CONFIG" 2>/dev/null || true
    else
      rm -f "$NFT_CONFIG"
    fi
    if [[ -n "$prev_file" ]]; then rm -f "$prev_file"; fi
    warn "nftables: nft -f завершился с ошибкой — прежние правила и файл сохранены"
    return 1
  fi
  if [[ -n "$prev_file" ]]; then rm -f "$prev_file"; fi
  if ! nft_table_present; then
    warn "nftables: после применения таблица ${NFT_TABLE} не найдена"
    return 1
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable nftables.service >/dev/null 2>&1 \
      || warn "nftables: не удалось включить nftables.service — проверьте автозагрузку правил"
  fi
  if ! save_firewall_state; then
    warn "nftables: правила применены, но не удалось сохранить список разрешённых портов в ${FIREWALL_STATE_FILE}"
  fi
  ok "nftables: ${NFT_TABLE} активна (TCP: ${tcp_ports:-—}; UDP: ${udp_ports:-—}); таблица Incus не изменяется"
  return 0
}

firewall_restore_ssh_ports() {
  [[ "$MANAGE_FIREWALL" == "1" ]] || return 0
  if ! apply_firewall "$@"; then
    warn "nftables: не удалось вернуть правила SSH после отката — проверьте таблицу ${NFT_TABLE} вручную"
    return 1
  fi
  return 0
}

firewall_status_summary() {
  if [[ "$MANAGE_FIREWALL" != "1" ]]; then
    printf '%s' "отключён (--no-firewall)"
  elif nft_table_present; then
    printf '%s' "active (${NFT_TABLE})"
  else
    printf '%s' "inactive/не настроен"
  fi
}

incus_status_summary() {
  if ! command -v incus >/dev/null 2>&1; then
    printf '%s' "не установлен"
    return 0
  fi
  local ver svc
  ver=$(timeout 5 incus --version 2>/dev/null | head -n1 || true)
  if service_active incus || service_active incus.socket; then
    svc="сервис активен"
  else
    svc="сервис не активен"
  fi
  printf '%s' "${ver:-установлен} (${svc})"
}

logging_status_summary() {
  local dropin="/etc/systemd/journald.conf.d/99-debian13-server-setup.conf"
  local maxuse="" maxsize=""
  if [[ -f "$dropin" ]] \
     && [[ -f /etc/logrotate.conf ]] \
     && grep -qF '# Managed by debian13-server-setup.sh' /etc/logrotate.conf 2>/dev/null; then
    maxuse=$(awk -F= '$1=="SystemMaxUse" {print $2; exit}' "$dropin" 2>/dev/null || true)
    maxsize=$(awk -F= '$1=="SystemMaxFileSize" {print $2; exit}' "$dropin" 2>/dev/null || true)
    printf '%s' "journald ≤${maxuse:-?}/14d; logrotate maxsize ${maxsize:-?}/rotate 7; timer 6ч"
  else
    printf '%s' "не настроены"
  fi
}

show_ssh_status() {
  local sshp rl f2b fw_state incus_state logs_state tcp_allowed udp_allowed cred
  local sw_val pkg_state="" p ps1_ok="no" swap_summary cc auto_state ntp_state
  cred="${STATE_DIR}/admin-credentials.txt"
  load_firewall_state
  fw_state=$(firewall_status_summary)
  incus_state=$(incus_status_summary)
  logs_state=$(logging_status_summary)
  tcp_allowed="${ALLOWED_TCP_PORTS:-нет}"
  udp_allowed="${ALLOWED_UDP_PORTS:-нет}"
  sshp=$(ssh_ports | tr '\n' ' ' | sed 's/ $//')
  rl=$(sshd_print_config sshd | awk '$1=="permitrootlogin"{print $2; exit}' || true)
  if service_active fail2ban && fail2ban-client status sshd >/dev/null 2>&1; then
    f2b="active (sshd jail)"
  else
    f2b="inactive/не настроен"
  fi
  sw_val=$(sysctl -n vm.swappiness 2>/dev/null || echo "?")
  swap_summary=$(swapon --show --noheadings 2>/dev/null | awk '{print $1" ("$3")"}' | tr '\n' ' ' | sed 's/ $//' || true)
  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
  auto_state="off"
  if [[ -f /etc/apt/apt.conf.d/20auto-upgrades ]] && grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades 2>/dev/null; then
    auto_state="on"
  fi
  ntp_state=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
  if grep -qxF "$PS1_LINE" /root/.bashrc 2>/dev/null; then ps1_ok="yes"; fi
  for p in mc nano htop netstat nft; do
    if command -v "$p" >/dev/null 2>&1; then pkg_state+="${p}:yes "; else pkg_state+="${p}:no "; fi
  done
  printf '\n%sСостояние сервера (debian13-server-setup)%s\n' "$C_BOLD" "$C_RESET"
  if id "$ADMIN_USER" >/dev/null 2>&1; then
    printf '  Пользователь: %s (sudo)\n' "$ADMIN_USER"
  else
    printf '  Пользователь: %s (не создан)\n' "$ADMIN_USER"
  fi
  printf '  SSH-порты:    %s\n' "${sshp:-?}"
  printf '  Root-логин:   %s\n' "${rl:-?}"
  printf '  fail2ban:     %s\n' "$f2b"
  printf '  nftables:     %s\n' "$fw_state"
  printf '  TCP allow:    %s (+ SSH-порты)\n' "$tcp_allowed"
  printf '  UDP allow:    %s\n' "$udp_allowed"
  printf '  Incus:        %s\n' "$incus_state"
  printf '  Утилиты:      %s\n' "${pkg_state% }"
  printf '  vm.swappiness:%s\n' " $sw_val"
  printf '  Swap:          %s\n' "${swap_summary:-не активен}"
  printf '  Prompt (PS1): %s\n' "$ps1_ok"
  printf '  Сеть/BBR:     %s\n' "${cc:-?}"
  printf '  Автообновления: %s\n' "$auto_state"
  printf '  NTP:          %s\n' "${ntp_state:-?}"
  printf '  Логи:         %s\n' "$logs_state"
  if [[ -f "$cred" ]]; then
    printf '  Пароль админа: %s (600)\n' "$cred"
  fi
  printf '  State:        %s\n' "$STATE_FILE"
}

# ------------------------------ SSH ------------------------------------------
install_ssh() {
  local ssh_bin
  ssh_bin=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
  if [[ "$DRY_RUN" != "1" ]]; then
    if [[ ! -x "$ssh_bin" ]]; then
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openssh-server >/dev/null 2>&1 \
        || die "Не удалось установить openssh-server (SSH обязателен)"
      ssh_bin=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
    fi
    systemctl enable ssh >/dev/null 2>&1 || systemctl enable sshd >/dev/null 2>&1 || true
    systemctl start ssh >/dev/null 2>&1 || systemctl start sshd >/dev/null 2>&1 || true
    if ! service_active ssh && ! service_active sshd; then
      journalctl -u ssh -n 10 --no-pager 2>/dev/null || journalctl -u sshd -n 10 --no-pager 2>/dev/null || true
      die "SSH (sshd) не активен, а SSH обязателен. Проверьте /etc/ssh/sshd_config и порт 22."
    fi
  fi
  if [[ "$SSH_HARDENING" == "1" ]]; then
    if ! harden_ssh; then
      warn "SSH hardening не применён — проверьте вывод выше. Состояние не сохранено."
      return 1
    fi
  fi
  local ports
  ports=$(ssh_ports | tr '\n' ' ' | sed 's/ $//')
  local ssh_user="root"
  if [[ "$DRY_RUN" == "1" && "$SSH_HARDENING" == "1" ]]; then
    ssh_user="$ADMIN_USER"
  elif ssh_root_login_disabled && id "$ADMIN_USER" >/dev/null 2>&1; then
    ssh_user="$ADMIN_USER"
  fi
  ok "SSH-туннель доступен (порт(ы): ${ports:-22}; пользователь: ${ssh_user})"
  return 0
}

# ------------------------------ SSH hardening --------------------------------
normalize_ssh_ports() {
  local input="${1//,/ }" p q dup
  local -a out=()
  for p in $input; do
    if [[ ! "$p" =~ ^[0-9]{1,5}$ ]]; then
      die "Некорректный SSH-порт: ${p}"
    fi
    p=$((10#$p))
    if (( p < 1 || p > 65535 )); then
      die "Некорректный SSH-порт: ${p}"
    fi
    dup=0
    for q in "${out[@]:-}"; do
      if [[ "$q" == "$p" ]]; then dup=1; break; fi
    done
    if [[ "$dup" == "0" ]]; then out+=("$p"); fi
  done
  if [[ ${#out[@]} -eq 0 ]]; then
    die "Не заданы SSH-порты (--ssh-ports)"
  fi
  printf '%s\n' "${out[@]}"
}

random_password() {
  openssl rand -hex 12
}

ssh_port_listening() {
  local port="$1"
  local out
  out=$(ss -lntH 2>/dev/null || true)
  printf '%s\n' "$out" | awk -v p="$port" '{ n=split($4,a,":"); if (a[n]==p) {found=1; exit} } END { exit (found ? 0 : 1) }'
}

tcp_or_udp_port_listening() {
  ssh_port_listening "$1"
}

backup_ssh_configs() {
  if [[ -n "$SSH_BACKUP_DIR" ]]; then return 0; fi
  local dir
  dir="${BACKUP_DIR}/ssh-$(date +%Y%m%d-%H%M%S)"
  if ! mkdir -p "$dir"; then
    warn "SSH: не удалось создать каталог резервной копии ${dir}"
    return 1
  fi
  if ! cp -a /etc/ssh/sshd_config "$dir/" 2>/dev/null; then
    warn "SSH: не удалось скопировать /etc/ssh/sshd_config в ${dir}"
    rm -rf "$dir" 2>/dev/null || true
    return 1
  fi
  if [[ -d /etc/ssh/sshd_config.d ]]; then
    if ! cp -a /etc/ssh/sshd_config.d "$dir/" 2>/dev/null; then
      warn "SSH: не удалось скопировать /etc/ssh/sshd_config.d в ${dir}"
      rm -rf "$dir" 2>/dev/null || true
      return 1
    fi
  fi
  if [[ -d /etc/systemd/system/ssh.socket.d ]]; then
    cp -a /etc/systemd/system/ssh.socket.d "$dir/" 2>/dev/null || true
  fi
  SSH_BACKUP_DIR="$dir"
  return 0
}

reload_ssh_service() {
  systemctl daemon-reload
  if service_active ssh.socket; then
    systemctl restart ssh.socket >/dev/null 2>&1 || return 1
    if service_active ssh.service; then
      systemctl restart ssh.service >/dev/null 2>&1 || return 1
    elif service_active sshd.service; then
      systemctl restart sshd.service >/dev/null 2>&1 || return 1
    fi
  else
    systemctl reload ssh >/dev/null 2>&1 \
      || systemctl restart ssh >/dev/null 2>&1 \
      || systemctl reload sshd >/dev/null 2>&1 \
      || systemctl restart sshd >/dev/null 2>&1 \
      || return 1
  fi
  return 0
}

sshd_config_test() {
  local ssh_bin="$1" log
  log=$(mktemp /tmp/server-setup-sshd-test.XXXXXX) \
    || { warn "Не удалось создать временный файл для sshd -t"; return 1; }
  if ! "$ssh_bin" -t >"$log" 2>&1; then
    cat "$log" >&2 || true
    rm -f "$log"
    return 1
  fi
  rm -f "$log"
  return 0
}

sshd_effective_value() {
  local ssh_bin="$1" key="$2"
  sshd_print_config "$ssh_bin" \
    | awk -v k="$key" 'tolower($1)==tolower(k) {print tolower($2); exit}'
}

verify_ssh_effective_config() {
  local ssh_bin="$1" phase="$2" expected_pwauth="$3"
  local out pwauth kbd fwd rootlogin rc=0
  if ! out=$(sshd_print_config "$ssh_bin" 2>&1); then
    warn "sshd -T завершился с ошибкой: $(printf '%s' "$out" | tr '\n' ' ' | tail -c 200)"
    return 1
  fi
  pwauth=$(awk 'tolower($1)=="passwordauthentication" {print tolower($2); exit}' <<< "$out")
  kbd=$(awk 'tolower($1)=="kbdinteractiveauthentication" {print tolower($2); exit}' <<< "$out")
  fwd=$(awk 'tolower($1)=="allowtcpforwarding" {print tolower($2); exit}' <<< "$out")
  rootlogin=$(awk 'tolower($1)=="permitrootlogin" {print tolower($2); exit}' <<< "$out")
  if [[ "$pwauth" != "$expected_pwauth" ]]; then
    warn "sshd -T: passwordauthentication=${pwauth:-?}, ожидалось ${expected_pwauth}"
    rc=1
  fi
  if [[ "$kbd" != "no" ]]; then
    warn "sshd -T: kbdinteractiveauthentication=${kbd:-?}, ожидалось no"
    rc=1
  fi
  if [[ "$fwd" != "yes" ]]; then
    warn "sshd -T: allowtcpforwarding=${fwd:-?}, ожидалось yes"
    rc=1
  fi
  if [[ "$phase" == "final" ]]; then
    if [[ "$rootlogin" != "no" ]]; then
      warn "sshd -T: permitrootlogin=${rootlogin:-?}, ожидалось no"
      rc=1
    fi
  elif [[ -z "$rootlogin" || "$rootlogin" == "no" ]]; then
    warn "sshd -T: permitrootlogin=${rootlogin:-?} до проверки входа администратора (ожидалось не no)"
    rc=1
  fi
  return "$rc"
}

restore_ssh_configs() {
  if [[ -z "$SSH_BACKUP_DIR" || ! -d "$SSH_BACKUP_DIR" ]]; then return 0; fi
  cp -a "${SSH_BACKUP_DIR}/sshd_config" /etc/ssh/sshd_config 2>/dev/null || true
  rm -rf /etc/ssh/sshd_config.d
  if [[ -d "${SSH_BACKUP_DIR}/sshd_config.d" ]]; then
    cp -a "${SSH_BACKUP_DIR}/sshd_config.d" /etc/ssh/ 2>/dev/null || true
  fi
  rm -rf /etc/systemd/system/ssh.socket.d
  if [[ -d "${SSH_BACKUP_DIR}/ssh.socket.d" ]]; then
    cp -a "${SSH_BACKUP_DIR}/ssh.socket.d" /etc/systemd/system/ 2>/dev/null || true
  fi
  systemctl daemon-reload
  reload_ssh_service >/dev/null 2>&1 || true
  SSH_BACKUP_DIR=""
}

configure_ssh_ports() {
  local -a desired=("$@")
  local sorted_desired current_str f p ssh_bin
  ssh_bin=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
  sorted_desired=$(printf '%s\n' "${desired[@]}" | sort -nu | tr '\n' ' ' | sed 's/ $//')
  current_str=$(ssh_ports | tr '\n' ' ' | sed 's/ $//')
  if [[ "$current_str" == "$sorted_desired" ]] && ssh_ports_file_matches "${desired[@]}"; then
    local all_listening=1
    for p in "${desired[@]}"; do
      if ! ssh_port_listening "$p"; then
        warn "SSH: порт ${p} указан в конфигурации, но не слушается — перенастраиваю"
        all_listening=0
        break
      fi
    done
    if [[ "$all_listening" == "1" ]]; then
      ok "SSH: порты уже настроены (${sorted_desired})"
      return 0
    fi
  fi
  if ! backup_ssh_configs; then
    warn "SSH: не удалось сохранить резервную копию конфигурации — порты не меняю"
    return 1
  fi
  for f in /etc/ssh/sshd_config "${SSH_CONFIG_DIR}"/*.conf; do
    if [[ ! -f "$f" ]]; then continue; fi
    if [[ "$f" == "$SSH_PORTS_CONF" ]]; then continue; fi
    sed -i -E 's/^([[:space:]]*Port[[:space:]]+)/# [debian13-server-setup] \1/' "$f" 2>/dev/null || true
  done
  mkdir -p "$SSH_CONFIG_DIR"
  {
    echo "# Managed by debian13-server-setup.sh"
    for p in "${desired[@]}"; do echo "Port ${p}"; done
  } > "$SSH_PORTS_CONF"
  chmod 600 "$SSH_PORTS_CONF"
  if [[ -f "$SSH_SOCKET_CONF" ]] && ! service_active ssh.socket; then
    rm -f "$SSH_SOCKET_CONF"
  fi
  if service_active ssh.socket; then
    mkdir -p "$(dirname "$SSH_SOCKET_CONF")"
    {
      echo "[Socket]"
      echo "ListenStream="
      for p in "${desired[@]}"; do echo "ListenStream=${p}"; done
    } > "$SSH_SOCKET_CONF"
  fi
  if ! sshd_config_test "$ssh_bin"; then
    restore_ssh_configs
    warn "sshd: конфигурация не прошла проверку; изменения SSH откатаны"
    return 1
  fi
  if ! reload_ssh_service; then
    restore_ssh_configs
    warn "sshd: не удалось перезапустить сервис; изменения SSH откатаны"
    return 1
  fi
  sleep 1
  for p in "${desired[@]}"; do
    if ! ssh_port_listening "$p"; then
      warn "SSH: порт ${p} не слушается после изменения — откатываю"
      restore_ssh_configs
      return 1
    fi
  done
  ok "SSH: порты ${desired[*]}"
  return 0
}

write_ssh_hardening_conf() {
  local mode="$1" pwauth="yes"
  if [[ "$SSH_KEYS_ONLY" == "1" ]]; then pwauth="no"; fi
  mkdir -p "$SSH_CONFIG_DIR" || return 1
  {
    echo "# Managed by debian13-server-setup.sh"
    echo "PubkeyAuthentication yes"
    echo "PasswordAuthentication ${pwauth}"
    echo "KbdInteractiveAuthentication no"
    echo "AllowTcpForwarding yes"
    echo "MaxAuthTries 4"
    echo "LoginGraceTime 30"
    echo "PermitEmptyPasswords no"
    echo "X11Forwarding no"
    echo "AllowAgentForwarding no"
    echo "PermitTunnel no"
    echo "ClientAliveInterval 300"
    echo "ClientAliveCountMax 2"
    echo "MaxSessions 10"
    echo "LogLevel VERBOSE"
    if [[ "$mode" == "final" ]]; then
      echo "PermitRootLogin no"
    fi
  } > "$SSH_HARDENING_CONF" || return 1
  chmod 600 "$SSH_HARDENING_CONF" || return 1
  return 0
}

ssh_ports_file_matches() {
  local -a desired=("$@")
  [[ -f "$SSH_PORTS_CONF" ]] || return 1
  local current_file sorted_desired
  current_file=$(awk '$1=="Port"{print $2}' "$SSH_PORTS_CONF" 2>/dev/null | sort -nu | tr '\n' ' ' | sed 's/ $//')
  sorted_desired=$(printf '%s\n' "${desired[@]}" | sort -nu | tr '\n' ' ' | sed 's/ $//')
  [[ "$current_file" == "$sorted_desired" ]]
}

write_ssh_forwarding_conf() {
  mkdir -p "$SSH_CONFIG_DIR" || return 1
  {
    echo "# Managed by debian13-server-setup.sh"
    echo "# AllowTcpForwarding нужен для ssh -D (SOCKS5)"
    echo "AllowTcpForwarding yes"
  } > "$SSH_FORWARDING_CONF" || return 1
  chmod 600 "$SSH_FORWARDING_CONF" || return 1
  return 0
}

remove_legacy_managed_ssh_conf() {
  local f socket_old managed
  local -a candidates=(
    "${SSH_CONFIG_DIR}"/00-*-hardening.conf
    "${SSH_CONFIG_DIR}"/00-*-forwarding.conf
    "${SSH_CONFIG_DIR}"/10-*-ports.conf
    "${SSH_CONFIG_DIR}"/50-*-hardening.conf
  )
  if [[ -z "$SSH_BACKUP_DIR" || ! -d "$SSH_BACKUP_DIR" ]]; then
    warn "SSH: резервная копия конфигурации отсутствует — устаревшие файлы не удаляю."
    return 0
  fi
  for f in "${candidates[@]}"; do
    [[ -f "$f" ]] || continue
    case "$f" in
      "$SSH_HARDENING_CONF"|"$SSH_FORWARDING_CONF"|"$SSH_PORTS_CONF") continue ;;
    esac
    managed=0
    case "$f" in
      *-hardening.conf)
        grep -qE '^[[:space:]]*ClientAliveInterval[[:space:]]+300([[:space:]]|$)' "$f" 2>/dev/null && managed=1 ;;
      *-forwarding.conf)
        grep -qE '^[[:space:]]*AllowTcpForwarding[[:space:]]+yes([[:space:]]|$)' "$f" 2>/dev/null && managed=1 ;;
      *-ports.conf)
        grep -qE '^[[:space:]]*Port[[:space:]]+[0-9]+' "$f" 2>/dev/null && managed=1 ;;
    esac
    if [[ "$managed" != "1" ]]; then
      warn "SSH: ${f} не похож на файл, созданный прежней версией скрипта — оставляю без изменений."
      continue
    fi
    if rm -f "$f"; then
      info "SSH: удалён устаревший файл ${f} (резервная копия сохранена)"
    else
      warn "SSH: не удалось удалить устаревший файл ${f}"
    fi
  done
  for socket_old in /etc/systemd/system/ssh.socket.d/10-*-installer*.conf; do
    [[ -f "$socket_old" && "$socket_old" != "$SSH_SOCKET_CONF" ]] || continue
    if grep -qE '^\[Socket\]' "$socket_old" 2>/dev/null \
       && grep -qE '^ListenStream=' "$socket_old" 2>/dev/null; then
      if rm -f "$socket_old"; then
        info "SSH: удалён устаревший socket drop-in ${socket_old} (резервная копия сохранена)"
      else
        warn "SSH: не удалось удалить устаревший socket drop-in ${socket_old}"
      fi
    fi
  done
  return 0
}

create_admin_user() {
  local user="$ADMIN_USER" home keys pass_state has_keys=0 p1 p2 generated_key_file
  local user_created=0 home_existed=0 skel_file dest_file
  if [[ ! "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    die "Некорректное имя администратора: ${user}"
  fi
  if [[ "$user" == "root" ]]; then die "ADMIN_USER не может быть root"; fi
  if [[ -n "$ADMIN_PASSWORD" ]]; then
    if [[ "$ADMIN_PASSWORD" == *:* || "$ADMIN_PASSWORD" == *$'\n'* ]]; then
      die "Пароль администратора не должен содержать ':' или перевод строки"
    fi
    if (( ${#ADMIN_PASSWORD} < 8 )); then
      warn "Пароль администратора короче 8 символов"
    fi
  fi
  if ! command -v sudo >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends sudo >/dev/null 2>&1 \
      || die "Не удалось установить sudo"
  fi
  if ! id "$user" >/dev/null 2>&1; then
    user_created=1
    if [[ -d "/home/${user}" ]]; then home_existed=1; fi
    useradd -m -s /bin/bash -G sudo "$user" || die "Не удалось создать пользователя ${user}"
  else
    usermod -aG sudo "$user" 2>/dev/null || true
  fi
  home=$(getent passwd "$user" | cut -d: -f6)
  if [[ -z "$home" || ! -d "$home" ]]; then
    home="/home/${user}"
    mkdir -p "$home"
  fi
  if [[ "$user_created" == "1" && "$home_existed" == "1" ]]; then
    for skel_file in /etc/skel/.bashrc /etc/skel/.profile /etc/skel/.bash_logout; do
      [[ -f "$skel_file" ]] || continue
      dest_file="${home}/$(basename "$skel_file")"
      if [[ ! -e "$dest_file" ]]; then
        if cp -a "$skel_file" "$dest_file"; then
          chown "$user:$user" "$dest_file" 2>/dev/null || true
        else
          warn "Не удалось скопировать ${skel_file} в ${dest_file}"
        fi
      fi
    done
  fi
  chown "$user:$user" "$home" 2>/dev/null || true
  mkdir -p "${home}/.ssh"
  chmod 700 "${home}/.ssh"
  chown "$user:$user" "${home}/.ssh"
  for generated_key_file in "${ADMIN_GENERATED_KEY:-}" "${home}/.ssh/id_ed25519"; do
    [[ -n "$generated_key_file" && -f "$generated_key_file" ]] || continue
    chown "$user:$user" "$generated_key_file" "${generated_key_file}.pub" 2>/dev/null || true
    chmod 600 "$generated_key_file" 2>/dev/null || true
    if [[ -f "${generated_key_file}.pub" ]]; then chmod 644 "${generated_key_file}.pub" 2>/dev/null || true; fi
  done
  keys="${home}/.ssh/authorized_keys"
  if [[ "$SKIP_ROOT_KEYS_COPY" != "1" && -s /root/.ssh/authorized_keys && ! -s "$keys" ]]; then
    ( umask 077; cp /root/.ssh/authorized_keys "$keys" ) || warn "Не удалось скопировать authorized_keys для ${user}"
  fi
  if [[ -n "$ADMIN_PUBKEY" ]]; then
    if [[ "$ADMIN_PUBKEY" != ssh-* && "$ADMIN_PUBKEY" != ecdsa-* && "$ADMIN_PUBKEY" != sk-* ]]; then
      die "--admin-pubkey: строка не похожа на публичный SSH-ключ"
    fi
    if ! grep -qxF "$ADMIN_PUBKEY" "$keys" 2>/dev/null; then
      ( umask 077; printf '%s\n' "$ADMIN_PUBKEY" >> "$keys" ) || warn "Не удалось добавить публичный ключ в ${keys}"
    fi
  fi
  if [[ -f "$keys" ]]; then
    chown "$user:$user" "$keys"
    chmod 600 "$keys"
    if [[ -s "$keys" ]]; then has_keys=1; fi
  fi

  pass_state=$(passwd -S "$user" 2>/dev/null | awk '{print $2}' || true)
  if [[ "$SSH_KEYS_ONLY" == "1" && "$has_keys" != "1" ]]; then
    die "SSH keys-only: у ${user} нет authorized_keys. Добавьте ключ (--admin-pubkey) или положите /root/.ssh/authorized_keys."
  fi
  if [[ -n "$ADMIN_PASSWORD" ]]; then
    printf '%s:%s\n' "$user" "$ADMIN_PASSWORD" | chpasswd || die "Не удалось задать пароль для ${user}"
    ADMIN_PASSWORD_SET=1
  elif [[ "$pass_state" != "P" ]]; then
    if [[ "$SSH_KEYS_ONLY" == "1" ]]; then
      info "SSH keys-only: пароль задаётся для sudo/консоли; вход по SSH по паролю будет отключён."
    fi
    if [[ -t 0 && "$ASSUME_YES" != "1" ]]; then
      while true; do
        read -r -s -p "Пароль для ${user}: " p1 || true; echo
        if [[ -z "$p1" ]]; then
          ADMIN_PASSWORD=$(random_password)
          ADMIN_PASSWORD_GENERATED=1
          break
        fi
        read -r -s -p "Повторите пароль: " p2 || true; echo
        if [[ "$p1" != "$p2" ]]; then
          warn "Пароли не совпадают. Введите пароль ещё раз."
          continue
        fi
        if [[ "$p1" == *:* || "$p1" == *$'\n'* ]]; then
          warn "Пароль не должен содержать ':' или перевод строки. Введите другой пароль."
          continue
        fi
        ADMIN_PASSWORD="$p1"
        break
      done
    else
      ADMIN_PASSWORD=$(random_password)
      ADMIN_PASSWORD_GENERATED=1
    fi
    printf '%s:%s\n' "$user" "$ADMIN_PASSWORD" | chpasswd || die "Не удалось задать пароль для ${user}"
    ADMIN_PASSWORD_SET=1
  fi

  # Если администратор уже существует и пароль у него установлен, но пароль не
  # задавался через --admin-password, скрипт в дальнейшем не сможет выполнить
  # test_admin_login без ключа; предупредим об этом заранее при создании/проверке.
  if [[ "$SSH_KEYS_ONLY" != "1" && -z "$ADMIN_PASSWORD" && "$pass_state" == "P" ]]; then
    if [[ -t 0 && "$ASSUME_YES" != "1" ]]; then
      read -r -s -p "Пароль существующего ${user} для проверки SSH (Enter — пропустить; нужен --allow-unverified-ssh или ключ): " p1 || true; echo
      if [[ -n "$p1" ]]; then
        ADMIN_PASSWORD="$p1"
      fi
    fi
  fi
  # Не оставляем администратора заблокированным после серии неудачных попыток
  # входа (pam_faillock) и не допускаем истечения срока действия учётной записи.
  if [[ "$SSH_KEYS_ONLY" != "1" ]]; then
    pass_state=$(passwd -S "$user" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$pass_state" == "L" ]]; then
      usermod -U "$user" >/dev/null 2>&1 || warn "Не удалось разблокировать пароль ${user}"
    fi
    if command -v faillock >/dev/null 2>&1; then
      faillock --user "$user" --reset >/dev/null 2>&1 || true
    fi
  fi
  if command -v chage >/dev/null 2>&1; then
    chage -E -1 -M 99999 "$user" >/dev/null 2>&1 || true
  fi

  if [[ "$ADMIN_PASSWORD_SET" == "1" && "$ADMIN_PASSWORD_GENERATED" == "1" && -n "$ADMIN_PASSWORD" ]]; then
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR" 2>/dev/null || true
    (
      umask 077
      {
      printf 'admin_user=%s\n' "$user"
      printf 'admin_password=%s\n' "$ADMIN_PASSWORD"
      printf 'ssh_ports=%s\n' "$SSH_PORTS"
      } > "${STATE_DIR}/admin-credentials.txt"
    )
    chmod 600 "${STATE_DIR}/admin-credentials.txt"
  fi

  if id -nG "$user" | grep -w sudo >/dev/null; then
    ok "Администратор ${user}: группа sudo"
  else
    warn "Пользователь ${user} не в группе sudo — проверьте /etc/group"
  fi
  if sudo -l -U "$user" >/dev/null 2>&1; then
    ok "sudo для ${user} доступен"
  else
    warn "sudo -l -U ${user} не сработал — проверьте sudoers"
  fi
}

test_admin_login() {
  local user="$1" pass="$2"
  shift 2
  local -a ports=("$@")
  command -v ssh >/dev/null 2>&1 || return 2
  local askpass log rc=0 p
  askpass=$(mktemp /tmp/server-setup-askpass.XXXXXX) \
    || { warn "Не удалось создать временный askpass-скрипт"; return 2; }
  log=$(mktemp /tmp/server-setup-ssh-test.XXXXXX) \
    || { rm -f "$askpass"; warn "Не удалось создать временный лог SSH-проверки"; return 2; }
  # Внутренний $SETUP_TEST_PASSWORD должен раскрываться уже в askpass-скрипте.
  # shellcheck disable=SC2016
  printf '#!/bin/sh\nprintf "%%s\\n" "$SETUP_TEST_PASSWORD"\n' > "$askpass"
  chmod 700 "$askpass"
  for p in "${ports[@]}"; do
    : > "$log"
    if SETUP_TEST_PASSWORD="$pass" SSH_ASKPASS="$askpass" SSH_ASKPASS_REQUIRE=force DISPLAY=:0 \
       timeout 15 setsid -w ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
       -o PreferredAuthentications=password -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1 \
       -o ConnectTimeout=5 -p "$p" "${user}@127.0.0.1" 'id -un' </dev/null >"$log" 2>&1; then
      ok "SSH: вход ${user}@127.0.0.1:${p} проверен"
    else
      warn "SSH: вход ${user}@127.0.0.1:${p} не удался: $(tr '\n' ' ' < "$log" 2>/dev/null | tail -c 180)"
      rc=1
    fi
  done
  rm -f "$askpass" "$log"
  return "$rc"
}

test_admin_key_login() {
  local user="$1"
  shift
  local -a ports=("$@")
  local generated_key legacy_generated_key
  local k key p key_ok
  local -a keys=()
  generated_key=$(generated_user_key_path "$user")
  legacy_generated_key="${LEGACY_GENERATED_KEYS_DIR}/${user}_ed25519"
  if [[ -n "${ADMIN_GENERATED_KEY:-}" && -f "$ADMIN_GENERATED_KEY" && "$ADMIN_GENERATED_KEY" != "$generated_key" ]]; then
    keys+=("$ADMIN_GENERATED_KEY")
  fi
  if [[ -f "$generated_key" ]]; then keys+=("$generated_key"); fi
  if [[ -f "$legacy_generated_key" ]]; then keys+=("$legacy_generated_key"); fi
  for k in /root/.ssh/id_ed25519 /root/.ssh/id_rsa /root/.ssh/id_ecdsa; do
    if [[ -f "$k" ]]; then keys+=("$k"); fi
  done
  if (( ${#keys[@]} == 0 )); then return 2; fi
  local log
  log=$(mktemp /tmp/server-setup-ssh-test.XXXXXX) \
    || { warn "Не удалось создать временный лог SSH-проверки"; return 2; }
  for key in "${keys[@]}"; do
    key_ok=1
    for p in "${ports[@]}"; do
      : > "$log"
      if timeout 15 ssh -i "$key" -o BatchMode=yes -o IdentitiesOnly=yes \
         -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
         -o ConnectTimeout=5 -p "$p" "${user}@127.0.0.1" 'id -un' </dev/null >"$log" 2>&1; then
        ok "SSH: вход по ключу ${user}@127.0.0.1:${p} проверен (${key##*/})"
      else
        warn "SSH: вход по ключу ${key##*/} на порт ${p} не удался: $(tr '\n' ' ' < "$log" 2>/dev/null | tail -c 180)"
        key_ok=0
      fi
    done
    if [[ "$key_ok" == "1" ]]; then
      rm -f "$log"
      return 0
    fi
  done
  rm -f "$log"
  return 1
}

configure_fail2ban() {
  local -a ports=("$@")
  local csv ssh_unit="ssh.service" legacy_jail backup_dir old_managed="/etc/fail2ban/jail.d/debian13-server-setup-ssh.conf"
  csv=$(printf '%s\n' "${ports[@]}" | tr '\n' ',' | sed 's/,$//')
  if service_active sshd && ! service_active ssh; then
    ssh_unit="sshd.service"
  fi
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends fail2ban python3-systemd nftables >/dev/null 2>&1 \
      || { warn "Не удалось установить fail2ban"; return 0; }
  fi
  mkdir -p /etc/fail2ban/jail.d
  for legacy_jail in /etc/fail2ban/jail.d/*-installer-ssh.conf; do
    [[ -f "$legacy_jail" && "$legacy_jail" != "$FAIL2BAN_JAIL" ]] || continue
    if grep -qE '^\[sshd\]' "$legacy_jail" 2>/dev/null; then
      backup_dir="${BACKUP_DIR}/fail2ban-$(date +%Y%m%d-%H%M%S)"
      if mkdir -p "$backup_dir" && cp -a "$legacy_jail" "$backup_dir/" && rm -f "$legacy_jail"; then
        info "fail2ban: устаревший jail-файл $(basename "$legacy_jail") перемещён в ${backup_dir}"
      else
        warn "fail2ban: не удалось убрать устаревший jail-файл ${legacy_jail}"
      fi
    fi
  done
  if [[ -f "$old_managed" ]]; then
    backup_dir="${BACKUP_DIR}/fail2ban-$(date +%Y%m%d-%H%M%S)"
    if mkdir -p "$backup_dir" && cp -a "$old_managed" "$backup_dir/" && rm -f "$old_managed"; then
      info "fail2ban: старый jail-файл $(basename "$old_managed") перемещён в ${backup_dir}"
    else
      warn "fail2ban: не удалось убрать старый jail-файл ${old_managed}"
    fi
  fi
  cat > "$FAIL2BAN_JAIL" <<EOF
[sshd]
enabled = true
port = ${csv}
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
ignoreip = 127.0.0.1/8 ::1
journalmatch = _SYSTEMD_UNIT=${ssh_unit}
EOF
  if [[ -n "${FAIL2BAN_BANACTION:-}" ]]; then
    printf 'banaction = %s\n' "$FAIL2BAN_BANACTION" >> "$FAIL2BAN_JAIL"
  else
    printf 'banaction = nftables\n' >> "$FAIL2BAN_JAIL"
  fi
  systemctl enable fail2ban >/dev/null 2>&1 || true
  if ! systemctl restart fail2ban; then
    warn "fail2ban не запустился"
    journalctl -u fail2ban -n 20 --no-pager 2>/dev/null || true
    return 0
  fi
  sleep 1
  if fail2ban-client status sshd >/dev/null 2>&1; then
    ok "fail2ban: sshd jail активен (порты ${csv})"
  else
    warn "fail2ban: sshd jail не активен"
    journalctl -u fail2ban -n 20 --no-pager 2>/dev/null || true
  fi
}

harden_ssh() {
  if [[ "$SSH_HARDENING" != "1" ]]; then return 0; fi
  if [[ "$DRY_RUN" == "1" ]]; then
    local dry_ports
    dry_ports=$(normalize_ssh_ports "${SSH_PORTS:-22}" | tr '\n' ' ' | sed 's/ $//')
    ok "SSH hardening dry-run: порты ${dry_ports}; админ ${ADMIN_USER}; root-логин off; fail2ban"
    return 0
  fi
  info "Настройка SSH: порты ${SSH_PORTS}, sudo-пользователь ${ADMIN_USER}, fail2ban..."
  local -a ports=() previous_ports=() fw_transition_ports=()
  local p test_rc=1 ssh_bin="" root_effective="" root_already_no=0 phase="pre" expected_pwauth="yes"
  while read -r p; do
    if [[ -n "$p" ]]; then ports+=("$p"); fi
  done < <(normalize_ssh_ports "$SSH_PORTS")
  if [[ ${#ports[@]} -eq 0 ]]; then die "Не заданы SSH-порты"; fi
  while read -r p; do
    if [[ -n "$p" ]]; then previous_ports+=("$p"); fi
  done < <(ssh_ports)

  if [[ "$MANAGE_FIREWALL" == "1" ]]; then
    # На время переноса разрешаем и старые, и новые SSH-порты. Старые будут
    # закрыты только после успешной проверки входа администратора.
    fw_transition_ports=("${ports[@]}")
    for p in "${previous_ports[@]}"; do
      if [[ " ${fw_transition_ports[*]} " != *" ${p} "* ]]; then
        fw_transition_ports+=("$p")
      fi
    done
    if ! apply_firewall "${fw_transition_ports[@]}"; then
      warn "SSH: не удалось применить nftables — изменения SSH не применяю."
      return 1
    fi
  else
    warn "nftables отключён (--no-firewall): убедитесь, что SSH-порты ${ports[*]} открыты на сервере и у провайдера."
  fi

  if ! backup_ssh_configs; then
    firewall_restore_ssh_ports "${previous_ports[@]}" || true
    warn "SSH: не удалось создать резервную копию конфигурации — изменения SSH не применяю."
    return 1
  fi
  create_admin_user

  if ! configure_ssh_ports "${ports[@]}"; then
    firewall_restore_ssh_ports "${previous_ports[@]}" || true
    warn "SSH: не удалось применить новые порты — root-логин не меняю."
    return 1
  fi

  ssh_bin=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
  if [[ "$SSH_KEYS_ONLY" == "1" ]]; then expected_pwauth="no"; fi
  # Эффективный PermitRootLogin определяем ДО удаления устаревших managed-файлов:
  # иначе старый managed-файл мог бы временно снять защиту при reload.
  root_effective=$(sshd_effective_value "$ssh_bin" permitrootlogin || true)
  if [[ "$root_effective" == "no" ]]; then root_already_no=1; fi
  if [[ "$root_already_no" == "1" ]]; then phase="final"; else phase="pre"; fi

  # Managed-файлы 00-debian13-server-setup-* сортируются раньше 00password.conf
  # и 50-cloud-init.conf, поэтому выигрывают при first-value-wins в OpenSSH.
  if ! write_ssh_forwarding_conf; then
    restore_ssh_configs
    firewall_restore_ssh_ports "${previous_ports[@]}" || true
    warn "sshd: не удалось записать конфигурацию forwarding — изменения SSH откатаны"
    return 1
  fi
  if ! write_ssh_hardening_conf "$phase"; then
    restore_ssh_configs
    firewall_restore_ssh_ports "${previous_ports[@]}" || true
    warn "sshd: не удалось записать hardening-конфиг — изменения SSH откатаны"
    return 1
  fi
  remove_legacy_managed_ssh_conf

  if ! sshd_config_test "$ssh_bin"; then
    restore_ssh_configs
    firewall_restore_ssh_ports "${previous_ports[@]}" || true
    warn "sshd: ${phase}-конфиг не прошёл проверку — изменения SSH откатаны"
    return 1
  fi
  if ! reload_ssh_service; then
    restore_ssh_configs
    firewall_restore_ssh_ports "${previous_ports[@]}" || true
    warn "sshd: не удалось перезагрузить сервис — изменения SSH откатаны"
    return 1
  fi
  sleep 1
  if ! verify_ssh_effective_config "$ssh_bin" "$phase" "$expected_pwauth"; then
    restore_ssh_configs
    firewall_restore_ssh_ports "${previous_ports[@]}" || true
    warn "sshd: эффективная конфигурация не соответствует ожидаемой (${phase}) — изменения SSH откатаны"
    return 1
  fi

  if [[ "$SSH_KEYS_ONLY" == "1" ]]; then
    if test_admin_key_login "$ADMIN_USER" "${ports[@]}"; then
      test_rc=0
    else
      test_rc=$?
    fi
    if [[ "$test_rc" == "2" ]]; then
      warn "Не могу проверить вход по ключу: на сервере нет подходящего локального приватного ключа (root или сгенерированного)."
      if [[ "$ALLOW_UNVERIFIED_SSH" == "1" ]]; then
        warn "--allow-unverified-ssh: продолжаю без проверки входа; root-логин будет отключён."
        test_rc=0
      fi
    fi
  else
    if [[ -n "$ADMIN_PASSWORD" ]]; then
      if test_admin_login "$ADMIN_USER" "$ADMIN_PASSWORD" "${ports[@]}"; then
        test_rc=0
      else
        test_rc=$?
      fi
    else
      warn "Пароль администратора неизвестен — проверить вход автоматически нельзя."
      test_rc=2
      if [[ "$ALLOW_UNVERIFIED_SSH" == "1" ]]; then
        warn "--allow-unverified-ssh: продолжаю без проверки входа; root-логин будет отключён."
        test_rc=0
      fi
    fi
  fi

  if [[ "$test_rc" != "0" ]]; then
    warn "SSH: проверка входа администратора не удалась — откатываю изменения SSH, root-логин оставляю."
    if [[ "$test_rc" == "2" ]]; then
      warn "Автоматическая проверка входа невозможна. Для явного продолжения используйте --allow-unverified-ssh (--yes не заменяет этот флаг)."
    fi
    restore_ssh_configs
    local -a cur_ports=()
    while read -r p; do
      if [[ -n "$p" ]]; then cur_ports+=("$p"); fi
    done < <(ssh_ports)
    firewall_restore_ssh_ports "${cur_ports[@]}" || true
    if [[ "$FAIL2BAN" == "1" ]]; then configure_fail2ban "${cur_ports[@]}"; fi
    return 1
  fi

  # Если root уже был отключён до запуска (phase=final), финальный конфиг уже
  # применён и проверен; повторно root-логин не включаем.
  if [[ "$root_already_no" != "1" ]]; then
    if ! write_ssh_hardening_conf "final"; then
      restore_ssh_configs
      firewall_restore_ssh_ports "${previous_ports[@]}" || true
      warn "sshd: не удалось записать финальный hardening-конфиг — изменения SSH откатаны"
      return 1
    fi
    if ! sshd_config_test "$ssh_bin"; then
      restore_ssh_configs
      firewall_restore_ssh_ports "${previous_ports[@]}" || true
      warn "sshd: финальный конфиг не прошёл проверку — изменения SSH откатаны"
      return 1
    fi
    if ! reload_ssh_service; then
      restore_ssh_configs
      firewall_restore_ssh_ports "${previous_ports[@]}" || true
      warn "sshd: не удалось перезагрузить сервис — изменения SSH откатаны"
      return 1
    fi
    sleep 1
    if ! verify_ssh_effective_config "$ssh_bin" "final" "$expected_pwauth"; then
      restore_ssh_configs
      firewall_restore_ssh_ports "${previous_ports[@]}" || true
      warn "sshd: финальная эффективная конфигурация не соответствует ожидаемой — изменения SSH откатаны"
      return 1
    fi
  fi

  # Если порт был заменён (например, 22 -> 2222), убеждаемся, что старый
  # слушатель действительно закрыт, и убираем его из nftables только после
  # успешного подтверждения входа на новом порту.
  local oldp
  for oldp in "${previous_ports[@]}"; do
    if [[ " ${ports[*]} " != *" ${oldp} "* ]] && ssh_port_listening "$oldp"; then
      warn "SSH: старый порт ${oldp} всё ещё слушается после переноса — откатываю изменения"
      restore_ssh_configs
      firewall_restore_ssh_ports "${previous_ports[@]}" || true
      if [[ "$FAIL2BAN" == "1" ]]; then configure_fail2ban "${previous_ports[@]}"; fi
      return 1
    fi
  done
  if [[ "$MANAGE_FIREWALL" == "1" ]]; then
    if ! apply_firewall "${ports[@]}"; then
      warn "SSH перенастроен, но nftables не удалось перевести на финальные порты; временно могут оставаться открыты ${previous_ports[*]}."
    fi
  fi

  if [[ "$FAIL2BAN" == "1" ]]; then configure_fail2ban "${ports[@]}"; fi
  if [[ "$ADMIN_PASSWORD_GENERATED" == "1" ]]; then
    warn "Пароль ${ADMIN_USER}: ${ADMIN_PASSWORD} (сохранён в ${STATE_DIR}/admin-credentials.txt)"
  fi
  ok "SSH: root-логин отключён; вход через ${ADMIN_USER} (sudo), порты ${ports[*]}"
  if [[ " ${ports[*]} " != *" 22 "* ]]; then
    warn "SSH: порт 22 отключён. Убедитесь, что порт(ы) ${ports[*]} открыты в firewall провайдера."
  else
    info "SSH: активный порт(ы) — ${ports[*]}."
  fi
  local generated_key_display
  generated_key_display=$(current_generated_key_path || true)
  if [[ -n "$generated_key_display" ]]; then
    warn "Приватный ключ администратора: ${generated_key_display}"
    warn "Скопируйте его на клиент до выхода с сервера и проверьте вход по ключу в новой SSH-сессии."
  fi
  return 0
}

print_setup_summary() {
  local sshp rl f2b fw_state incus_state logs_state cred shown_user="root" sw_val pkg_state="" p ps1_ok="no" swap_summary cc auto_state ntp_state
  cred="${STATE_DIR}/admin-credentials.txt"
  if [[ "$DRY_RUN" != "1" ]]; then load_firewall_state; fi
  fw_state=$(firewall_status_summary)
  incus_state=$(incus_status_summary)
  logs_state=$(logging_status_summary)
  sshp=$(ssh_ports | tr '\n' ' ' | sed 's/ $//')
  rl=$(sshd_print_config sshd | awk '$1=="permitrootlogin"{print $2; exit}' || true)
  if service_active fail2ban && fail2ban-client status sshd >/dev/null 2>&1; then
    f2b="active (sshd jail)"
  else
    f2b="inactive/не настроен"
  fi
  sw_val=$(sysctl -n vm.swappiness 2>/dev/null || echo "?")
  swap_summary=$(swapon --show --noheadings 2>/dev/null | awk '{print $1" ("$3")"}' | tr '\n' ' ' | sed 's/ $//' || true)
  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
  auto_state="off"
  if [[ -f /etc/apt/apt.conf.d/20auto-upgrades ]] && grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades 2>/dev/null; then
    auto_state="on"
  fi
  ntp_state=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
  for p in mc nano htop netstat nft; do
    if command -v "$p" >/dev/null 2>&1; then pkg_state+="${p}:yes "; else pkg_state+="${p}:no "; fi
  done
  if grep -qxF "$PS1_LINE" /root/.bashrc 2>/dev/null; then ps1_ok="yes"; fi

  printf '\n%s=== debian13-server-setup готово ===%s\n' "$C_BOLD" "$C_RESET"
  if [[ "$BASE_SETUP" == "1" ]]; then
    printf '  База:          утилиты %s\n' "${pkg_state% }"
    local hn_val
    hn_val=$(tr -d '[:space:]' < /etc/hostname 2>/dev/null || true)
    [[ -n "$hn_val" ]] || hn_val=$(hostname 2>/dev/null || echo '?')
    printf '  Hostname:      %s (/etc/hostname)\n' "$hn_val"
    printf '  Prompt (PS1):  %s (.bashrc)\n' "$ps1_ok"
    printf '  vm.swappiness: %s\n' "$sw_val"
    printf '  Swap:          %s\n' "${swap_summary:-не активен}"
    printf '  Сеть/BBR:      %s\n' "${cc:-?}"
    printf '  Автообновления: %s\n' "$auto_state"
    printf '  NTP:           %s\n' "${ntp_state:-?}"
    printf '  Логи:          %s\n' "$logs_state"
  fi
  if [[ "$SSH_HARDENING" == "1" ]]; then
    shown_user="$ADMIN_USER"
    if [[ "$shown_user" == "root" ]]; then
      printf '  Пользователь:  root\n'
    else
      printf '  Пользователь:  %s (sudo)\n' "$shown_user"
    fi
    printf '  SSH-порты:     %s\n' "${sshp:-?}"
    printf '  Root-логин:    %s\n' "${rl:-?}"
    printf '  fail2ban:      %s\n' "$f2b"
    local generated_key_display
    generated_key_display=$(current_generated_key_path || true)
    if [[ -n "$generated_key_display" ]]; then
      printf '  SSH-ключ:      %s (приватный, 600)\n' "$generated_key_display"
    fi
    if [[ -f "$cred" ]]; then
      printf '  Пароль админа: %s (600)\n' "$cred"
    fi
  else
    printf '  SSH-hardening: отключён (--base-only)\n'
  fi
  printf '  nftables:      %s\n' "$fw_state"
  printf '  TCP allow:     %s (+ SSH-порты)\n' "${ALLOWED_TCP_PORTS:-нет}"
  printf '  UDP allow:     %s\n' "${ALLOWED_UDP_PORTS:-нет}"
  printf '  Incus:         %s\n' "$incus_state"
  if [[ "$DRY_RUN" == "1" ]]; then
    local plan_ports plan_root plan_f2b
    plan_ports=$(normalize_ssh_ports "${SSH_PORTS:-22}" | tr '\n' ' ' | sed 's/ $//')
    if [[ "$SSH_HARDENING" == "1" ]]; then plan_root="off"; else plan_root="без изменений"; fi
    if [[ "$SSH_HARDENING" == "1" && "$FAIL2BAN" == "1" ]]; then plan_f2b="on"; else plan_f2b="off"; fi
    if [[ "$BASE_SETUP" == "1" ]]; then
      printf '  DRY-RUN:       изменения не применялись; план: apt update/upgrade, mc/nano/htop/net-tools, PS1 в .bashrc, vm.swappiness=%s\n' "$SWAPPINESS"
      if [[ "$NO_SWAP" == "1" ]]; then
        printf '  DRY-RUN:       swap: отключён (--no-swap)\n'
      elif [[ -n "$SWAP_SIZE_ARG" ]]; then
        if swapfile_active; then
          printf '  DRY-RUN:       swap: /swapfile уже активен; --swap-size %sG пересоздаст его при отличии размера\n' "$SWAP_SIZE_ARG"
        else
          printf '  DRY-RUN:       swap: создать /swapfile %sG + fstab\n' "$SWAP_SIZE_ARG"
        fi
      else
        printf '  DRY-RUN:       swap: интерактивный выбор размера (или --swap-size N)\n'
      fi
      printf '  DRY-RUN:       tuning: %s; auto-updates: %s; NTP: on\n' \
        "$([[ "$TUNING" == "1" ]] && echo 'security/network/BBR' || echo 'off')" \
        "$([[ "$AUTO_UPDATES" == "1" ]] && echo 'on' || echo 'off')"
      printf '  DRY-RUN:       логи: journald ≤%sM/14d; logrotate daily/maxsize %sM/rotate 7/compress, таймер каждые 6ч\n' "${LOG_LIMIT_MB:-500}" "${LOG_ROTATE_MAXSIZE_MB:-50}"
      if [[ "$INCUS_INSTALL" == "1" ]]; then
        printf '  DRY-RUN:       Incus: установить LTS 7.0 из Debian backports (trixie-backports)\n'
      else
        printf '  DRY-RUN:       Incus: не устанавливать\n'
      fi
    fi
    if [[ "$MANAGE_FIREWALL" == "1" ]]; then
      printf '  DRY-RUN:       nftables: %s, default deny incoming, таблица Incus не изменяется\n' "$NFT_TABLE"
    else
      printf '  DRY-RUN:       nftables: отключён (--no-firewall)\n'
    fi
    if [[ "$SSH_HARDENING" == "1" ]]; then
      printf '  DRY-RUN:       план SSH: порты %s, root-логин %s, fail2ban %s\n' "$plan_ports" "$plan_root" "$plan_f2b"
    fi
  fi
  if [[ "$ADMIN_PASSWORD_GENERATED" == "1" ]]; then
    warn "Пароль ${ADMIN_USER}: ${ADMIN_PASSWORD} (сохранён в ${cred})"
  fi
}

configure_locale_and_timezone() {
  if [[ "$BASE_SETUP" != "1" || "$SKIP_LOCALE_CONFIG" == "1" || "$DRY_RUN" == "1" || "$ASSUME_YES" == "1" || ! -t 0 || ! -t 1 ]]; then
    if [[ "$BASE_SETUP" == "1" && "$DRY_RUN" != "1" && "$ASSUME_YES" != "1" ]]; then
      if [[ "$SKIP_LOCALE_CONFIG" != "1" ]]; then
        info "locales/tzdata: нет интерактивного TTY — интерактивная настройка пропущена."
      fi
    fi
    return 0
  fi
  if ! command -v dpkg-reconfigure >/dev/null 2>&1; then
    warn "dpkg-reconfigure не найден — пропускаю настройку locales/tzdata"
    return 0
  fi
  info "Настройка локалей и часового пояса..."
  DEBIAN_FRONTEND=dialog dpkg-reconfigure locales || warn "dpkg-reconfigure locales завершился с ошибкой"
  DEBIAN_FRONTEND=dialog dpkg-reconfigure tzdata || warn "dpkg-reconfigure tzdata завершился с ошибкой"
}

check_firewall_owner() {
  [[ "$MANAGE_FIREWALL" == 1 && "$DRY_RUN" != 1 ]] || return 0
  command -v flock >/dev/null || die "Для настройки nftables нужен flock (util-linux)."
  exec 9>/run/debian13-nftables-settings.lock || die "Не удалось открыть блокировку nftables."
  flock -n 9 || die "Другой процесс уже настраивает nftables."
  if grep -qFx '# Managed by debian13-nftables-settings.sh' "$NFT_CONFIG" 2>/dev/null ||
     nft list table inet debian13_settings >/dev/null 2>&1; then
    die "Firewall уже управляется debian13-nftables-settings.sh. Заранее откройте нужные SSH-порты в нём и запустите настройку с --no-firewall."
  fi
}

ensure_action_packages() {
  [[ "$DRY_RUN" == "1" ]] && return 0
  local -a missing=()
  local pkg
  for pkg in "$@"; do
    if ! grep -q 'install ok installed' <<< "$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)"; then
      missing+=("$pkg")
    fi
  done
  (( ${#missing[@]} == 0 )) && return 0
  export DEBIAN_FRONTEND=noninteractive
  info "Установка пакетов для действия: ${missing[*]}..."
  apt-get update -y >/dev/null 2>&1 || { warn "apt-get update не удался"; return 1; }
  apt-get install -y --no-install-recommends "${missing[@]}" >/dev/null 2>&1 \
    || { warn "Не удалось установить пакеты: ${missing[*]}"; return 1; }
  ok "Пакеты установлены: ${missing[*]}"
  return 0
}

run_single_action() {
  local action="$1" fw_port f2b_port
  local -a fw_ports=() f2b_ports=()
  case "$action" in
    packages)
      BASE_SETUP=1
      SSH_HARDENING=0
      install_base_packages || return 1
      ;;
    swap)
      BASE_SETUP=1
      ensure_action_packages util-linux || return 1
      configure_swap || return 1
      ;;
    incus)
      load_state
      INCUS_INSTALL=1
      install_incus || return 1
      ;;
    hostname)
      BASE_SETUP=1
      prompt_hostname || return 1
      ;;
    prompt)
      BASE_SETUP=1
      configure_terminal_prompt || return 1
      ;;
    swappiness)
      BASE_SETUP=1
      configure_swappiness || return 1
      ;;
    tuning)
      BASE_SETUP=1
      TUNING=1
      configure_sysctl_tuning || return 1
      ;;
    auto-updates)
      BASE_SETUP=1
      AUTO_UPDATES=1
      ensure_action_packages unattended-upgrades || return 1
      configure_auto_updates || return 1
      ;;
    ntp)
      BASE_SETUP=1
      ensure_action_packages systemd-timesyncd || return 1
      configure_ntp || return 1
      ;;
    logging)
      BASE_SETUP=1
      ensure_action_packages logrotate || return 1
      prompt_log_size || return 1
      configure_logging || return 1
      ;;
    firewall)
      MANAGE_FIREWALL=1
      ensure_action_packages nftables iproute2 || return 1
      check_firewall_owner
      load_state
      init_firewall_allowlist
      while read -r fw_port; do
        if [[ -n "$fw_port" ]]; then fw_ports+=("$fw_port"); fi
      done < <(ssh_ports)
      apply_firewall "${fw_ports[@]}" || return 1
      ;;
    fail2ban)
      FAIL2BAN=1
      load_state
      while read -r f2b_port; do
        if [[ -n "$f2b_port" ]]; then f2b_ports+=("$f2b_port"); fi
      done < <(normalize_ssh_ports "$SSH_PORTS")
      configure_fail2ban "${f2b_ports[@]}" || return 1
      ;;
    locale)
      BASE_SETUP=1
      ensure_action_packages locales tzdata || return 1
      configure_locale_and_timezone || return 1
      ;;
    *)
      warn "Неизвестное действие: ${action}"
      return 1
      ;;
  esac
  return 0
}

print_action_summary() {
  printf '\n%s=== debian13-server-setup: %s ===%s\n' "$C_BOLD" "$(action_label "$ACTION")" "$C_RESET"
  case "$ACTION" in
    swap)
      printf '  Swap: %s\n' "$(swapon --show --noheadings 2>/dev/null | awk '{print $1" ("$3")"}' | tr '\n' ' ' | sed 's/ $//' || true)"
      ;;
    incus)
      printf '  Incus: %s\n' "$(incus_status_summary)"
      ;;
    logging)
      printf '  Логи: %s\n' "$(logging_status_summary)"
      ;;
    firewall)
      printf '  nftables: %s\n' "$(firewall_status_summary)"
      ;;
    hostname)
      printf '  Hostname: %s\n' "$(hostname 2>/dev/null || true)"
      ;;
  esac
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '  DRY-RUN: изменения не применялись\n'
  fi
}

run_full_setup() {
  check_firewall_owner
  install_base_packages
  init_firewall_allowlist
  load_state
  prompt_hostname || { warn "Имя хоста не изменено (ошибка ввода/применения) — продолжаю."; SETUP_ERRORS=1; }
  prompt_log_size || { warn "Лимит логов не изменён — продолжаю."; SETUP_ERRORS=1; }
  prompt_admin_username
  prompt_ssh_key_auth
  prompt_ssh_port_move
  prompt_incus_install

  if [[ "$SSH_HARDENING" == "1" ]]; then
    info "SSH hardening: порты ${SSH_PORTS}, администратор ${ADMIN_USER}, fail2ban ${FAIL2BAN}"
    if ! install_ssh; then
      warn "SSH hardening завершился с ошибкой — состояние не сохранено; продолжаю базовую часть."
      SETUP_ERRORS=1
    else
      save_state
      if [[ -n "${SSH_BACKUP_DIR:-}" && -d "${SSH_BACKUP_DIR:-}" ]]; then
        chmod -R u=rwX,go= "${SSH_BACKUP_DIR}" 2>/dev/null || true
      fi
    fi
  fi

  if [[ "$INCUS_INSTALL" == "1" ]]; then
    if ! install_incus; then
      warn "Установка Incus завершилась с ошибкой."
      SETUP_ERRORS=1
    fi
  fi

  if [[ "$SSH_HARDENING" != "1" && "$MANAGE_FIREWALL" == "1" ]]; then
    local -a base_fw_ssh_ports=()
    local base_fw_port
    while read -r base_fw_port; do
      if [[ -n "$base_fw_port" ]]; then base_fw_ssh_ports+=("$base_fw_port"); fi
    done < <(ssh_ports)
    if ! apply_firewall "${base_fw_ssh_ports[@]}"; then
      warn "Настройка nftables завершилась с ошибкой."
      SETUP_ERRORS=1
    fi
  fi

  configure_terminal_prompt
  configure_swap
  configure_swappiness
  configure_sysctl_tuning
  configure_auto_updates
  configure_logging || { warn "Настройка журналирования завершилась с ошибкой — продолжаю."; SETUP_ERRORS=1; }
  configure_ntp
  configure_locale_and_timezone
  print_setup_summary
  if [[ "$DRY_RUN" != "1" ]]; then
    printf '\n%sДля применения всех изменений необходима перезагрузка сервера:%s\n' "$C_BOLD" "$C_RESET"
    printf '  sudo reboot\n'
  fi
  if [[ "$SETUP_ERRORS" == "1" ]]; then
    warn "Скрипт завершился с ошибками — проверьте сообщения выше."
    exit 1
  fi
}

main() {
  parse_args "$@"
  validate_early_args
  validate_action
  apply_dry_run_paths
  if [[ "$BASE_ONLY" == "1" && "$SSH_ONLY" == "1" ]]; then
    die "--base-only и --ssh-only нельзя использовать вместе."
  fi

  check_root
  if [[ "$LIST_ONLY" == "1" ]]; then
    load_state
    show_ssh_status
    exit 0
  fi

  check_os
  choose_action
  case "$ACTION" in
    full)
      run_full_setup
      ;;
    base)
      BASE_SETUP=1
      SSH_HARDENING=0
      BASE_ONLY=1
      run_full_setup
      ;;
    ssh)
      BASE_SETUP=0
      SSH_ONLY=1
      run_full_setup
      ;;
    *)
      if ! run_single_action "$ACTION"; then
        warn "Действие '${ACTION}' завершилось с ошибкой."
        exit 1
      fi
      print_action_summary
      if [[ "$SETUP_ERRORS" == "1" ]]; then
        warn "Действие завершилось с ошибками — проверьте сообщения выше."
        exit 1
      fi
      ;;
  esac
}

main "$@"
