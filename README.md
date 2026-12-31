# debian13-server-setup.sh — базовая настройка Debian 13, nftables, SSH и Incus

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![Debian 13](https://img.shields.io/badge/Debian-13%20trixie-A81D33?logo=debian&logoColor=white)

`debian13-server-setup.sh` настраивает сервер Debian 13: обновляет уже
установленные пакеты через `apt-get upgrade`, ставит базовые пакеты и
утилиты (включая `net-tools` и `nftables`), терминал, swap, sysctl/BBR,
автообновления, NTP, ограничение и ротацию логов, имя хоста, локаль/часовой
пояс, SSH-доступ, fail2ban, входящий firewall на нативном nftables и по желанию
устанавливает Incus LTS 7.0.

Скрипт **не меняет клиентские файлы**.

## Содержание

- [Требования](#требования)
- [Быстрый старт](#быстрый-старт)
- [Выбор отдельного действия](#выбор-отдельного-действия)
- [Основные сценарии](#основные-сценарии)
- [Ключевые опции](#ключевые-опции)
- [Что делает базовая часть](#что-делает-базовая-часть)
- [Логи: journald и logrotate](#логи-journald-и-logrotate)
- [nftables](#nftables)
- [SSH-hardening](#ssh-hardening)
- [Incus LTS 7.0](#incus-lts-70)
- [fail2ban](#fail2ban)
- [Повторный запуск и состояние](#повторный-запуск-и-состояние)
- [Проверка](#проверка)
- [Файлы](#файлы)

## Требования

- Debian 13 (`trixie`), systemd, root.
- Для интерактивного выбора имени хоста, администратора, SSH-порта, Incus,
  swap, swappiness и `dpkg-reconfigure locales/tzdata` нужен TTY.
- Доступ к консоли VPS или панели провайдера — на случай ошибки при смене
  SSH-порта или firewall.
- Новый SSH-порт должен быть открыт в firewall/security group провайдера.
- Для установки Incus нужен доступ к `deb.debian.org` (Debian backports).

## Быстрый старт

```bash
chmod +x debian13-server-setup.sh
sudo bash debian13-server-setup.sh
```

В интерактивном терминале без аргументов скрипт сначала показывает меню:
можно выполнить полную настройку сервера по шагам или выбрать только одно
действие (swap, Incus, журналирование, nftables и т. д.). Для неинтерактивного
запуска и при указании других опций без `--action` поведение прежнее —
выполняется полная настройка. Подробнее см.
[Выбор отдельного действия](#выбор-отдельного-действия).

Перед интерактивными вопросами скрипт выполняет `apt-get update` и
`apt-get upgrade -y` для уже установленных пакетов в неинтерактивном режиме
(`NEEDRESTART_MODE=l`: needrestart только сообщает о сервисах, которые стоит
перезапустить после обновления, но не перезапускает их автоматически), и только
затем устанавливает новые пакеты. Это предотвращает обрыв текущей SSH-сессии
из-за рестарта sshd/сети во время установки; перезагрузка выполняется в конце.

В интерактивном режиме скрипт:

1. Предлагает изменить имя хоста в `/etc/hostname` (с обновлением
   `/etc/hosts`; пустой ввод оставляет текущее значение).
2. Спрашивает лимит логов в гигабайтах (`0.1–100`, по умолчанию `0.5` ГБ;
   пустой ввод оставляет предложенное значение).
3. Спрашивает имя администратора (по умолчанию `debianuser` или значение из
   состояния).
4. Предлагает настроить вход администратора по SSH-ключу: использовать уже
   найденные ключи или вставить публичный ключ, затем решает, отключать ли
   парольный вход. Подробности и защита от блокировки — в разделе
   [SSH-hardening](#ssh-hardening).
5. Предлагает перенести SSH на другой порт и запросить новый порт. Если
   согласиться, после успешной проверки входа старый порт закрывается, остаётся
   только новый.
6. Спрашивает, установить ли Incus LTS 7.0 (по умолчанию — **нет**).
7. Создаёт/проверяет администратора, проверяет вход на выбранном порту,
   отключает прямой root-логин, настраивает fail2ban и nftables.
8. Если выбран Incus — подключает Debian backports (`trixie-backports`),
   устанавливает и запускает Incus 7.0.x LTS, добавляет администратора в
   группы `incus-admin` и `incus`.
9. В конце запускает `dpkg-reconfigure locales` и `dpkg-reconfigure tzdata`
   и выводит напоминание перезагрузить сервер:

   ```text
   Для применения всех изменений необходима перезагрузка сервера:
     sudo reboot
   ```

`--yes` отключает обычные подтверждения, но **не заменяет проверку входа
администратора**: без известного пароля или рабочего локального ключа скрипт
остановится, если явно не указан `--allow-unverified-ssh`. `--yes` также не
устанавливает Incus: для этого нужен явный `--incus`. В режиме `--yes` лимит
логов берётся из текущей конфигурации, а при её отсутствии — `0.5` ГБ, если
не передан `--log-size`. В режиме `--yes` при отсутствии swap создаётся
`/swapfile` размером 2 ГБ, а при уже активном swap дополнительный файл не
создаётся.

## Выбор отдельного действия

При запуске без аргументов в интерактивном терминале открывается меню:

```text
 1) Полная настройка сервера
 2) Только базовая настройка
 3) Только SSH-hardening и nftables
 4) Создать или изменить swapfile
 5) Установить Incus LTS 7.0
 6) Установить или обновить базовые пакеты
 7) Изменить имя хоста
 8) Настроить цветной PS1
 9) Настроить vm.swappiness
10) Настроить sysctl/BBR-тюнинг
11) Настроить автообновления
12) Настроить NTP
13) Настроить журналирование (journald/logrotate)
14) Настроить nftables
15) Настроить fail2ban
16) Настроить locales и часовой пояс
```

То же действие можно выбрать из командной строки через
`--action <имя>` (синоним `--only <имя>`):

```bash
# Только swapfile 4 ГБ
sudo bash debian13-server-setup.sh --action swap --swap-size 4

# Только Incus LTS 7.0 (без SSH-hardening и firewall)
sudo bash debian13-server-setup.sh --action incus

# Только журналирование с лимитом 1 ГБ
sudo bash debian13-server-setup.sh --action logging --log-size 1

# Только nftables с дополнительным TCP-портом
sudo bash debian13-server-setup.sh --action firewall --allow-tcp 443

# Только fail2ban для текущего/сохранённого SSH-порта
sudo bash debian13-server-setup.sh --action fail2ban
```

Доступные имена: `full`, `base`, `ssh`, `packages`, `swap`, `incus`,
`hostname`, `prompt`, `swappiness`, `tuning`, `auto-updates`, `ntp`,
`logging`, `firewall`, `fail2ban`, `locale`. Для принудительного показа меню
есть `--menu`.

Отдельное действие выполняет **только выбранный шаг** и не запускает
остальные: не меняет SSH, firewall, swap, пакеты и т. д., если это не
требуется самому действию. Необходимые для шага пакеты устанавливаются
автоматически (`util-linux` для swap, `logrotate` для логов, `nftables` для
firewall и т. п.). Для действий `hostname`, `locale`, `swappiness` и `logging`
интерактивный вопрос возможен только в TTY; в неинтерактивном режиме
используйте параметры (`--log-size`, `--swappiness`) или запускайте
интерактивно. `--action incus` добавляет существующего администратора из
`state.env` (или `debianuser`) в группы Incus; `--action fail2ban` использует
сохранённый или текущий SSH-порт.

## Основные сценарии

```bash
# Только база: пакеты, PS1, swappiness, swap, tuning, NTP, locales/tzdata, nftables
sudo bash debian13-server-setup.sh --base-only

# Только SSH-hardening и nftables, без базовых изменений
sudo bash debian13-server-setup.sh --ssh-only

# Перенести SSH на один порт 2222; порт 22 будет закрыт после проверки входа
sudo bash debian13-server-setup.sh --ssh-ports "2222"

# Оставить единственный SSH-порт 22
sudo bash debian13-server-setup.sh --ssh-ports "22"

# Свой администратор и ключ, без парольного входа
sudo bash debian13-server-setup.sh --admin-user myadmin \
  --admin-pubkey "ssh-ed25519 AAAA..." --ssh-keys-only

# Если приватного ключа на сервере нет и вход нельзя проверить автоматически
sudo bash debian13-server-setup.sh --admin-user myadmin \
  --admin-pubkey "ssh-ed25519 AAAA..." --ssh-keys-only --allow-unverified-ssh

# Установить Incus LTS 7.0 без интерактивного вопроса
sudo bash debian13-server-setup.sh --incus

# Не устанавливать Incus и не задавать вопрос
sudo bash debian13-server-setup.sh --no-incus

# Дополнительно открыть TCP 443/8443 и UDP 443 в nftables
sudo bash debian13-server-setup.sh --allow-tcp "443,8443" --allow-udp "443"

# Задать лимит логов 1 ГБ без интерактивного вопроса
sudo bash debian13-server-setup.sh --log-size 1

# Без fail2ban
sudo bash debian13-server-setup.sh --no-fail2ban

# База без интерактивных locales/tzdata и без swap
sudo bash debian13-server-setup.sh --base-only --no-swap --no-locale-config --yes

# Статус / план
sudo bash debian13-server-setup.sh --list
sudo bash debian13-server-setup.sh --dry-run
```

## Ключевые опции

| Опция | Назначение |
|---|---|
| `--action <name>`, `--only <name>` | Выполнить только одно действие (`full`, `base`, `ssh`, `packages`, `swap`, `incus`, `hostname`, `prompt`, `swappiness`, `tuning`, `auto-updates`, `ntp`, `logging`, `firewall`, `fail2ban`, `locale`) |
| `--menu` | Принудительно показать интерактивное меню выбора действия |
| `--base-only`, `--no-ssh-hardening` | Только база: пакеты, PS1, swappiness, swap, sysctl, NTP; SSH/fail2ban не изменяет |
| `--ssh-only` | Только SSH-hardening и nftables, без apt upgrade, PS1, swap и tuning (ставит минимальные openssh/sudo/nftables/iproute2) |
| `--swappiness <0..100>` | Значение `vm.swappiness` (по умолчанию `1`) |
| `--swap-size <GB>` | Создать `/swapfile` указанного размера (1..128 ГБ) без вопросов |
| `--no-swap` | Не создавать swapfile |
| `--log-size <GB>` | Лимит журнала journald в ГБ (`0.1–100`, по умолчанию `0.5`); без флага — интерактивный вопрос |
| `--no-auto-updates` | Не включать `unattended-upgrades` |
| `--no-tuning` | Не применять sysctl/BBR-тюнинг |
| `--no-locale-config` | Не запускать интерактивные `dpkg-reconfigure locales/tzdata` |
| `--ssh-ports <list>` | SSH-порты через пробел/запятую; явное значение заменяет текущий/сохранённый список |
| `--admin-user <name>` | Имя sudo-пользователя (по умолчанию `debianuser`) |
| `--admin-password <pass>` | Пароль администратора (иначе спросит или сгенерирует) |
| `--admin-pubkey <key>` | Добавить публичный SSH-ключ администратору |
| `--ssh-keys-only` | Отключить SSH-вход по паролю (нужен рабочий ключ; пароль учётной записи для sudo/консоли задаётся) |
| `--ssh-password-auth` | Разрешить парольный вход (отменить `--ssh-keys-only`) |
| `--allow-unverified-ssh` | Явно разрешить отключение root, если вход администратора нельзя проверить автоматически |
| `--no-fail2ban` / `--fail2ban` | Управление fail2ban (по умолчанию включён) |
| `--incus` | Установить Incus LTS 7.0 из Debian backports, `btrfs-progs` и добавить администратора в `incus-admin`/`incus` без вопроса |
| `--no-incus` | Не устанавливать Incus и не задавать вопрос |
| `--allow-tcp <ports>` | Добавить входящие TCP-порты в сохраняемый список nftables |
| `--allow-udp <ports>` | Добавить входящие UDP-порты в сохраняемый список nftables |
| `--no-firewall` | Не настраивать nftables (не рекомендуется) |
| `--dry-run` | Показать план, ничего не меняя |
| `--list`, `--status` | Показать текущее состояние SSH, nftables, Incus, логов и сервера |
| `-y`, `--yes` | Отвечать «да» на подтверждения с ответом «да» по умолчанию |
| `-h`, `--help` | Справка |
| `--version` | Версия |

## Что делает базовая часть

1. Выполняет `apt-get update` и `apt-get upgrade -y` для уже установленных
   пакетов (неинтерактивно, с `NEEDRESTART_MODE=l`), чтобы обновить систему
   до установки новых пакетов; локальные изменённые conffile-конфигурации
   сохраняются (`--force-confold`). Сервисы автоматически не перезапускаются,
   чтобы не оборвать SSH-сессию; перезагрузка требуется в конце.
2. Устанавливает пакеты: `openssh-server`, `openssh-client`, `sudo`,
   `iproute2`, `net-tools`, `nftables`, `ca-certificates`, `curl`, `openssl`,
   `util-linux`, `mc`, `nano`, `htop`, `logrotate`, `systemd-timesyncd`,
   `locales`, `tzdata`, `unattended-upgrades`; для SSH-hardening — `fail2ban`,
   `python3-systemd`.
   Пакеты `incus` и `btrfs-progs` устанавливаются только при выборе Incus.
3. Добавляет цветной `PS1` в `.bashrc` пользователей `root`, администратора
   и `/etc/skel/.bashrc` без дублирования, а также гарантирует, что login-профиль
   (`.bash_profile`, `.bash_login` или `.profile`) подключает `.bashrc`.
4. Пишет `/etc/sysctl.d/99-swappiness.conf` со значением `vm.swappiness`.
   Если swap не активен, выводит предупреждение.
5. Интерактивно предлагает создать `/swapfile` (по умолчанию 2 ГБ) и
   добавляет запись в `/etc/fstab`. Если `/swapfile` уже активен, можно
   подтвердить его пересоздание с другим размером; с `--swap-size <GB>`
   активный `/swapfile` пересоздаётся автоматически, если размер отличается.
   При пересоздании старый `/swapfile` отключается и удаляется, затем создаётся
   новый; при ошибке старого файла уже не будет — swap нужно будет вернуть
   вручную. Другой активный swap (раздел/zram) скрипт не удаляет, а предлагает
   создать дополнительный `/swapfile`. Неинтерактивно swap создаётся только
   с `--swap-size`.
6. Включает `unattended-upgrades`, NTP (`systemd-timesyncd`), security/network
   sysctl и BBR + `fq`, если ядро поддерживает BBR.
7. Настраивает journald с выбранным лимитом (по умолчанию 500 МБ) и logrotate
   с ежедневной ротацией, `maxsize` 10% лимита (по умолчанию 50 МБ), семью
   архивными копиями и сжатием; таймер logrotate запускается каждые 6 часов.
8. В интерактивном режиме предлагает изменить `/etc/hostname`, обновляет
   запись `127.0.1.1` в `/etc/hosts` и сохраняет резервные копии в
   `/root/ssh-hardening-backups/hostname-*`.
9. Настраивает nftables (см. раздел ниже) и включает `nftables.service`.
10. В конце интерактивно запускает `dpkg-reconfigure locales` и
   `dpkg-reconfigure tzdata`. Пропускает их при `--yes`, отсутствии TTY
   или с флагом `--no-locale-config`.
11. Выводит напоминание о перезагрузке.

### Сетевые параметры sysctl

- TCP congestion control: `bbr` (если доступен), qdisc `fq`.
- `net.core.rmem_max` и `wmem_max`: 16 МБ; увеличенные `tcp_rmem`/`tcp_wmem`.
- `somaxconn = 4096`, `tcp_max_syn_backlog = 4096`.
- `tcp_fastopen = 3`, `tcp_slow_start_after_idle = 0`, `tcp_tw_reuse = 1`.
- Диапазон локальных портов `32768–60999` — не пересекается с портами
  SSH и веб-сервисов.
- Security sysctl: `dmesg_restrict`, `kptr_restrict`, Yama, protected
  hardlinks/symlinks/fifos/regular, `rp_filter`, запрет redirects/source route,
  `tcp_syncookies`.
- `tcp_bbr` добавляется в `/etc/modules-load.d/tcp_bbr.conf`, если BBR доступен.
- `net.ipv4.ip_forward` скрипт не включает и маршрутизацию не настраивает:
  forwarding для своих сетей включает и обслуживает Incus.

## Логи: journald и logrotate

При установке скрипт спрашивает **лимит логов в гигабайтах**:
`0.1–100`, по умолчанию `0.5` ГБ (500 МБ). В неинтерактивном режиме или с
`--yes` берётся лимит из уже записанной конфигурации journald, а при её
отсутствии — `0.5` ГБ, если не передан `--log-size <GB>`. При повторном
запуске этот же лимит предлагается по умолчанию.

Логи не отключаются: старые записи удаляются только при достижении лимита или
срока хранения. Для выбранного лимита `N` МБ скрипт вычисляет размер одного
файла `M` МБ: 10% от `N`, но не меньше 10 МБ и не больше 500 МБ. Для значения
по умолчанию это `N=500`, `M=50`.

### journald

Создаётся drop-in
`/etc/systemd/journald.conf.d/99-debian13-server-setup.conf`:

Пример для значения по умолчанию `0.5` ГБ:

```ini
[Journal]
Storage=persistent
SystemMaxUse=500M
SystemMaxFileSize=50M
MaxFileSec=1day
SystemMaxFiles=20  # рассчитывается; для 500M/50M получается 20
MaxRetentionSec=14d
```

- `Storage=persistent` — журнал хранится на диске в `/var/log/journal`.
- `SystemMaxUse=<N>M` — выбранный лимит журнала systemd (`500M` для 0.5 ГБ).
- `SystemMaxFileSize=<M>M` и `MaxFileSec=1day` — файл журнала ротируется при
  достижении `M` МБ (`50M` по умолчанию) или раз в сутки.
- `MaxRetentionSec=14d` — ограничивает срок хранения; `SystemMaxFiles`
  рассчитывается динамически из лимита и размера файла, чтобы лимит до 100 ГБ
  не упирался в 20 файлов.

После записи конфигурации `systemd-journald` перезапускается, а старые записи
сразу подрезаются через `journalctl --vacuum-time=14d` и
`journalctl --vacuum-size=<N>M`.

### logrotate

Скрипт устанавливает `logrotate` и управляет `/etc/logrotate.conf`:

- `daily` — проверка ротации раз в сутки, а не раз в неделю;
- `maxsize <M>M` — досрочная ротация при превышении `M` МБ (`50M` по умолчанию);
- `rotate 7` — хранить до семи архивных копий;
- `compress` + `delaycompress` — сжимать архивы;
- `dateext` + `dateformat -%Y%m%d-%H%M%S` — датировать архивы;
- `missingok`, `notifempty`, `su root adm`;
- `include /etc/logrotate.d` — подключать правила пакетов и сервисов.

Для `wtmp`/`btmp` задана отдельная политика: `monthly`, `rotate 2`,
`maxsize 10M`, без сжатия и dateext.

Файл пакета `/etc/logrotate.d/rsyslog` скрипт не перезаписывает: сохраняются
все его журналы (`daemon.log`, `debug`, `messages` и т. д.).

Таймер `logrotate.timer` переопределяется через
`/etc/systemd/system/logrotate.timer.d/10-debian13-server-setup.conf`:
проверка запускается каждые 6 часов (`00/6:00:00`, `AccuracySec=15m`,
`Persistent=true`), поэтому `maxsize` срабатывает чаще, чем раз в сутки.

Исходные чужие версии изменяемых файлов сохраняются в
`/root/ssh-hardening-backups/logging-*`. После записи конфигурация проверяется
командой `logrotate -d /etc/logrotate.conf`.

Выбранный лимит `N` МБ — лимит системного журнала journald, где собираются
логи системы. Текстовые файлы в `/var/log` дополнительно ограничиваются
правилами logrotate: размером одного лога, числом архивных копий и сжатием.

### Проверка логов

```bash
# Фактический размер журнала и его конфигурация
sudo journalctl --disk-usage
sudo systemd-analyze cat-config systemd/journald.conf

# Проверка конфигурации logrotate без реальной ротации
sudo logrotate -d /etc/logrotate.conf

# Активность и расписание таймера
systemctl list-timers logrotate.timer --no-pager
systemctl is-enabled logrotate.timer

# Файлы логов и их размеры
sudo ls -lh /var/log
sudo du -sh /var/log/journal
```

## nftables

Скрипт управляет **только собственной таблицей** `inet debian13_setup` в
`/etc/nftables.conf`. Он не выполняет `flush ruleset`, не удаляет и не
переписывает таблицу Incus `inet incus`, таблицу fail2ban или чужие таблицы.
Обновление собственной таблицы выполняется атомарно: `nft -c -f` проверяет
временный файл, затем `nft -f /etc/nftables.conf` заменяет только
`inet debian13_setup`.

Политика входящей цепочки:

- `policy drop` для нового входящего трафика;
- разрешены `loopback`, `established,related`, служебный ICMP (ошибки, ping,
  echo-request) и весь ICMPv6: ошибки, echo, NDP (включая Router Solicitation
  и Advertisement) и MLD — это нужно для SLAAC и получения IPv6-адресов;
  ответы DHCPv4/DHCPv6-клиенту;
- разрешены TCP-порты SSH и дополнительные TCP-порты из сохраняемого списка;
- разрешены дополнительные UDP-порты из сохраняемого списка;
- для мостов Incus (`incusbr*`, а также обнаруженных exact-имён) разрешены
  только DHCP/DNS до хоста: UDP 53/67/547 и TCP 53;
- остальное входящее отбрасывается.

Исходящий трафик не ограничивается: отдельной output-цепочки с drop нет.
Для forwarded-трафика создаётся цепочка `forward` с `policy drop`: чужой
transit-трафик через сервер не пропускается. Разрешён forwarding для
`established,related`, DNAT-соединений и исходящего из интерфейсов Incus
(`iifname incusbr*`/`veth*`/`tap*`). NAT, ACL и маршрутизацию сетей Incus ведёт
сам Incus в своей таблице; наши правила лишь не перекрывают его
forwarded-трафик и не дублируют его ACL.

### Совместимость с Incus

- Incus ведёт правила в отдельной таблице `inet incus`; скрипт к ней не
  обращается.
- В `/etc/nftables.conf` нет `flush ruleset`, поэтому загрузка файла через
  `nft -f` не стирает правила Incus. Штатный `systemctl stop/restart nftables`
  в Debian может выполнить `ExecStop=nft flush ruleset` и удалить `inet incus`;
  не используйте его для обновления правил.
- Для входящего трафика от мостов Incus к хосту скрипт разрешает DHCP/DNS по
  маске `incusbr*`. Если у существующей сети Incus имя моста не начинается с
  `incusbr`, скрипт получает точное имя через `incus network list` и добавляет
  его в правила.
- Forward-цепочка скрипта пропускает трафик через интерфейсы Incus
  (`incusbr*`/точные имена, `veth*`, `tap*`) к цепочкам Incus, а весь остальной
  forwarded-трафик отбрасывает.
- Если создать новую сеть Incus с нестандартным именем моста уже после запуска
  скрипта, перезапустите скрипт, чтобы добавить это имя в nftables. Сети с
  именами `incusbr*` (включая стандартную `incusbr0`) работают без повторного
  запуска.
- Скрипт не запускает `incus admin init`. После установки выполните инициализацию
  отдельно, например `sudo incus admin init`.

### Порты и перенос SSH

При первом включении nftables скрипт сохраняет уже слушающие публичные TCP/UDP
порты (кроме loopback, link-local, текущих SSH-портов и DHCP-портов 67/68/546/547),
чтобы не отключить работающие сервисы. Если на хосте уже есть мосты Incus, автоматическое сохранение
пропускается — перечислите нужные порты явно через `--allow-tcp`/`--allow-udp`.

Сохранённый список находится в `/etc/ssh-hardening/firewall.env`. Повторный
запуск не открывает новые слушающие порты автоматически: используются
сохранённый список, порты из `--allow-tcp`/`--allow-udp` и актуальные SSH-порты.
Чтобы закрыть дополнительный порт, удалите его из `firewall.env` и перезапустите
скрипт.

При переносе SSH (например, `22 -> 2222`) скрипт сначала разрешает в nftables и
старый, и новый порт. Старый порт удаляется из правил только после успешной
проверки входа на новом порту. При откате конфигурации SSH правила возвращаются
к прежним портам.

Существующий `/etc/nftables.conf`, не принадлежащий скрипту, сохраняется в
`/root/ssh-hardening-backups/nftables-*`, после чего заменяется управляемым
файлом. Другие firewall-менеджеры и их правила скрипт не удаляет; не используйте
их одновременно с `debian13-server-setup.sh`.

Если таблица `inet debian13_settings` активна или конфигурацией уже управляет
`debian13-nftables-settings.sh`, обычный запуск остановится до установки пакетов.
Перед сменой порта SSH откройте новый порт в отдельном менеджере, сохраните
действующий порт до проверки входа и запускайте установщик с `--no-firewall`.

`--no-firewall` полностью отключает применение правил и сохранение списка
портов. В этом режиме SSH-порты нужно открывать самостоятельно.

### Основные команды nftables

```bash
# Собственная таблица скрипта и таблица Incus
sudo nft list table inet debian13_setup
sudo nft list table inet incus

# Все правила (только просмотр, ничего не сбрасывает)
sudo nft list ruleset

# Проверить конфигурацию перед перезагрузкой
sudo nft -c -f /etc/nftables.conf

# Реально слушающие порты
sudo ss -lntup
```

Не используйте `nft flush ruleset` и не удаляйте таблицу `inet incus` вручную:
это удалит правила Incus.

## SSH-hardening

1. Создаёт sudo-пользователя. Имя можно ввести интерактивно или задать через
   `--admin-user`; по умолчанию `debianuser`.
2. Копирует `/root/.ssh/authorized_keys` новому пользователю, если у него ещё
   нет ключей, и/или добавляет ключ из `--admin-pubkey`.
3. Задаёт пароль: из `--admin-password`, интерактивно или генерирует случайный.
   Сгенерированный пароль сохраняется в
   `/etc/ssh-hardening/admin-credentials.txt` (0600) и печатается.
   `--admin-password` включает парольный вход, если в этом же запуске не
   указан `--ssh-keys-only`. При интерактивном вводе и несовпадении пароля
   скрипт выводит предупреждение и просит ввести пару заново, не завершая
   работу. Даже при `--ssh-keys-only` пароль учётной записи задаётся (или
   генерируется): он нужен для `sudo` и входа через консоль, хотя SSH-вход по
   паролю остаётся отключённым.
4. Оставляет один SSH-порт. На чистом сервере это текущий `22`; интерактивно
   можно перенести SSH на указанный порт (например, `2222`). Явный
   `--ssh-ports` заменяет порт. Старый порт закрывается в sshd и в nftables
   только после успешной проверки входа на новом порту.
5. До отключения root проверяет реальный вход администратора через локальный
   `ssh` на каждом выбранном порту. Если проверить вход нельзя (нет известного
   пароля или локального приватного ключа), скрипт останавливается и
   откатывает изменения. Для осознанного продолжения есть
   `--allow-unverified-ssh`; `--yes` его не заменяет.
6. Отключает прямой root-логин (`PermitRootLogin no`) и проверяет эффективные
   значения через `sshd -T`: `PasswordAuthentication`,
   `KbdInteractiveAuthentication`, `AllowTcpForwarding`,
   `PermitRootLogin`.
7. Управляемые drop-in-файлы имеют префикс `00-`:

   ```text
   /etc/ssh/sshd_config.d/00-debian13-server-setup-hardening.conf
   /etc/ssh/sshd_config.d/00-debian13-server-setup-forwarding.conf
   /etc/ssh/sshd_config.d/10-debian13-server-setup-ports.conf
   ```

   Они имеют приоритет над типовыми `00password.conf` и
   `50-cloud-init.conf` благодаря first-value-wins в OpenSSH.
8. Включает fail2ban для SSH-порта.

### Вход по SSH-ключу в интерактивном режиме

После имени администратора скрипт предлагает настроить вход по ключу:

- если у администратора или в `/root/.ssh/authorized_keys` уже есть ключи,
  можно использовать их, вставить новый публичный ключ или сгенерировать новую
  пару ключей `ed25519` прямо на сервере;
- вставленный ключ проверяется через `ssh-keygen` до добавления;
- при автогенерации скрипт спрашивает название ключа (по умолчанию
  `id_ed25519`) и сохраняет ключи в домашнем каталоге администратора:
  `/home/<admin>/.ssh/<название>` (режим `600`) и
  `/home/<admin>/.ssh/<название>.pub` (режим `644`), владелец — сам
  администратор, каталог `.ssh` — `700`. Ключ создаётся без парольной фразы и
  используется для локальной проверки входа в режиме «только ключ»; путь к
  выбранному ключу сохраняется в `/etc/ssh-hardening/state.env`;
- если ключ был сгенерирован прежней версией в
  `/etc/ssh-hardening/generated-keys/`, он автоматически переносится в
  `/home/<admin>/.ssh/id_ed25519` при следующем интерактивном запуске;
- затем скрипт спрашивает, отключать ли вход по паролю. По умолчанию пароль
  остаётся включённым, если прежний режим не был «только ключ».

Защита от блокировки:

- если выбран режим «только ключ», но на сервере нет локального приватного
  ключа (`~/.ssh/<название>` администратора, сгенерированного или
  `/root/.ssh/id_*`) для проверки входа через `127.0.0.1`, скрипт **не
  отключает пароль**: вход по ключу добавляется,
  а пароль остаётся резервным. После проверки входа по ключу с клиента можно
  повторить запуск с `--ssh-keys-only --allow-unverified-ssh` или отключить
  пароль вручную;
- если локальный приватный ключ есть, вход по ключу проверяется до отключения
  root-логина; при ошибке изменения SSH откатываются;
- после автогенерации обязательно скопируйте приватный ключ на клиент до
  выхода с сервера: без него вход в режиме «только ключ» с клиента невозможен.
  Путь к ключу выводится в конце работы скрипта;
- при явно заданных `--admin-pubkey` или `--ssh-keys-only` интерактивный вопрос
  не задаётся — используются параметры командной строки.

### Важно про SSH

- При смене порта **сначала откройте новый порт в firewall/security group
  провайдера**. nftables скрипт настроит сам, но внешний firewall он не меняет.
- Если вход перестал работать, используйте консоль VPS или панель
  провайдера. Не закрывайте текущую SSH-сессию, пока не проверите новую.
- `--admin-password` в командной строке виден в истории процессов; лучше
  использовать `--admin-pubkey` + `--ssh-keys-only` или вводить пароль
  интерактивно.
- После первого входа смените пароль администратора:
  `passwd debianuser` (или выбранное имя) и удалите
  `/etc/ssh-hardening/admin-credentials.txt`.
- Повторный запуск без `--admin-password` и без локального приватного ключа
  не сможет проверить вход и завершится ошибкой; это защита от случайного
  отключения root. Укажите пароль или `--allow-unverified-ssh`.
- Скрипт не меняет домен, сертификаты и пользовательские файлы.
- Если WinSCP/SFTP после входа под `debianuser` показывает
  `Error code: 3` / `Permission denied`, это не отказ SSH-аутентификации,
  а попытка открыть недоступный `/root`. Укажите в настройках сессии
  начальный каталог `/home/debianuser` или `/`.

## Incus LTS 7.0

В интерактивном режиме базовая установка спрашивает:
`Установить Incus LTS 7.0 (контейнеры и виртуальные машины)? [y/N]`.
По умолчанию ответ — нет. Для автоматической установки используйте `--incus`;
`--no-incus` отключает вопрос.

При согласии скрипт:

1. Определяет codename Debian. Для Debian 13 используется `trixie-backports`.
2. Отключает сторонние apt-источники Incus, оставшиеся от прежних запусков,
   перемещая их в `/root/ssh-hardening-backups/incus-apt-*`.
3. Если Debian backports ещё не подключён (или уже создан этим скриптом),
   записывает
   `/etc/apt/sources.list.d/debian13-server-setup-backports.sources` с
   `Types: deb`, `URIs: http://deb.debian.org/debian`,
   `Suites: trixie-backports`, `Components: main` и штатным ключом Debian
   `/usr/share/keyrings/debian-archive-keyring.gpg`.
4. Выполняет `apt-get update`, находит версию `incus` именно в
   `trixie-backports` через `apt-cache madison` (обычный `apt-cache policy`
   без `-t` показывает кандидата из основного `trixie`, например `6.0.4`) и
   устанавливает:

   ```bash
   apt-get install -y -t trixie-backports incus btrfs-progs
   ```

5. Проверяет, что установленный пакет `incus` действительно из backports,
   версия принадлежит ветке `7.0.x` LTS, а утилиты `btrfs`/`mkfs.btrfs`
   доступны.
6. Создаёт группы `incus-admin` и `incus`, если их ещё нет, включает
   `incus.socket`, `incus-user.socket` и `incus.service`, перезапускает
   `incus.service` (чтобы демон заново определил доступные storage-драйверы) и
   ждёт готовности.
7. Если пользователь-администратор уже создан, добавляет его в группы
   `incus-admin` и `incus` (`usermod -aG incus-admin,incus`). Для применения
   членства в группах нужен новый вход.

Если уже установлен Incus версии новее доступной в backports или из другого
источника, скрипт не выполняет рискованный автоматический даунгрейд и
завершается с предупреждением. Для чистой установки из backports достаточно
`--incus`.

Для storage pool `btrfs` Incus требует пакет `btrfs-progs`; скрипт ставит его
вместе с Incus. На Debian 13 поддержка файловой системы btrfs входит в
штатное ядро. Если Incus уже был установлен этим скриптом, повторный запуск с
`--incus` доустановит `btrfs-progs` и перезапустит `incus.service`, чтобы
работающий демон увидел новый драйвер. Проверить доступность можно так:

```bash
command -v mkfs.btrfs
command -v btrfs
sudo incus admin init   # выбрать драйвер btrfs для storage pool
sudo incus storage list
```

Для виртуальных машин драйвер `btrfs` в Incus считается менее эффективным
(образ VM хранится файлом на btrfs); для контейнеров он поддерживается.

### Если `btrfs` не появился в `incus admin init`

Incus проверяет наличие утилит драйверов при запуске демона. Если
`btrfs-progs` был установлен уже после старта `incusd`, в меню останется
старый список (`dir, truenas`). Перезапустите сервис и повторите инициализацию:

```bash
command -v btrfs
command -v mkfs.btrfs
btrfs version
sudo systemctl restart incus.service
sudo systemctl status incus --no-pager
sudo incus admin init
```

Для свежего запуска скрипта с `--incus` перезапуск выполняется автоматически.

Скрипт **не выполняет** `incus admin init` и не создаёт storage pool/сети
автоматически. После установки:

```bash
sudo incus admin init
# или минимальная инициализация:
# sudo incus admin init --minimal

sudo systemctl status incus --no-pager
sudo incus version
sudo incus network list
```

Если создаётся стандартная сеть `incusbr0`, её имя покрывается маской
`incusbr*` в nftables. Для нестандартных имён мостов перезапустите
`debian13-server-setup.sh`, чтобы они были добавлены в правила. Подробнее о
сетевой модели и firewall Incus:
<https://linuxcontainers.org/incus/docs/main/howto/network_bridge_firewalld/>.

## fail2ban

`debian13-server-setup.sh` создаёт `/etc/fail2ban/jail.d/99-debian13-server-setup-ssh.conf`:

- порт берётся из `sshd -T` (текущий SSH-порт);
- `backend = systemd`;
- `banaction = nftables` (можно переопределить через `FAIL2BAN_BANACTION`);
- `maxretry = 5`, `findtime = 10m`, `bantime = 1h`;
- `ignoreip = 127.0.0.1/8 ::1`;
- `journalmatch` привязан к systemd-юниту SSH.

Fail2ban создаёт собственные таблицы/цепочки nftables. Скрипт их не сбрасывает
и не перезаписывает: `banaction = nftables` работает независимо от
`inet debian13_setup`.

### Основные команды fail2ban

```bash
# Служба и список jail
sudo systemctl status fail2ban --no-pager
sudo fail2ban-client status

# Статус SSH-jail: счётчики и список забаненных IP
sudo fail2ban-client status sshd

# Действующие лимиты
sudo fail2ban-client get sshd bantime
sudo fail2ban-client get sshd findtime
sudo fail2ban-client get sshd maxretry

# Какой порт настроен и какой порт реально слушает sshd
sudo grep -E '^port[[:space:]]*=' /etc/fail2ban/jail.d/99-debian13-server-setup-ssh.conf
sudo sshd -T | awk '$1=="port"{print $2}'

# Проверить действующую конфигурацию jail (port, journalmatch и т. д.)
sudo fail2ban-client -d | grep sshd | grep -E 'port|journalmatch'

# Разбанить свой IP
sudo fail2ban-client set sshd unbanip 203.0.113.10
sudo fail2ban-client status sshd

# Безопасно проверить бан на тестовом IP из TEST-NET-3
sudo fail2ban-client set sshd banip 203.0.113.250
sudo nft list ruleset | grep -E '203\.0\.113\.250|2323'
sudo fail2ban-client set sshd unbanip 203.0.113.250

# Применить изменения после правки jail-файла
sudo systemctl restart fail2ban
sudo fail2ban-client status sshd
```

Если fail2ban заблокировал ваш IP, подождите окончания `bantime` или
разбаньте адрес из консоли VPS.

## Повторный запуск и состояние

- Состояние SSH: `/etc/ssh-hardening/state.env` (`ADMIN_USER`, `SSH_PORTS`,
  `SSH_KEYS_ONLY`).
- Состояние nftables: `/etc/ssh-hardening/firewall.env`
  (`ALLOWED_TCP_PORTS`, `ALLOWED_UDP_PORTS`).
- Бэкапы конфигурации SSH: `/root/ssh-hardening-backups/ssh-*`.
- Бэкапы hostname/hosts: `/root/ssh-hardening-backups/hostname-*`.
- Бэкап прежнего `/etc/nftables.conf`: `/root/ssh-hardening-backups/nftables-*`.
- Бэкапы исходных конфигураций journald/logrotate:
  `/root/ssh-hardening-backups/logging-*`.
- Бэкапы старых источников apt Incus: `/root/ssh-hardening-backups/incus-apt-*`.
- Бэкапы устаревших jail-файлов fail2ban:
  `/root/ssh-hardening-backups/fail2ban-*`.
- При обновлении с прежних версий скрипта его устаревшие SSH drop-in,
  socket-файл и jail-файл удаляются после резервного копирования; чужие
  конфигурации не затрагиваются.
- Повторный запуск не меняет пароль существующего администратора и
  перепроверяет порты/root/fail2ban.
- `PS1` и записи `/etc/fstab` не дублируются.
- Пакеты проверяются через `apt-get`, `vm.swappiness` обновляется.

## Проверка

```bash
sudo bash debian13-server-setup.sh --list
sudo bash debian13-server-setup.sh --dry-run
sudo nft list table inet debian13_setup
sudo nft list table inet incus
sudo sshd -T | grep -E '^(port|permitrootlogin|passwordauthentication|allowtcpforwarding) '
sudo fail2ban-client status sshd
systemctl is-active ssh fail2ban
systemctl is-enabled nftables
# если устанавливался Incus:
systemctl is-active incus
```

`--dry-run` создаёт временный каталог `/tmp/ssh-hardening-dryrun.XXXXXX`,
показывает план, не запускает `apt-get upgrade` и не применяет изменения.

## Файлы

- [`debian13-server-setup.sh`](./debian13-server-setup.sh) — этот скрипт.
- [`README.md`](./README.md) — эта документация.
- [`LICENSE`](./LICENSE) — лицензия MIT.

## Лицензия

Проект распространяется по лицензии [MIT](./LICENSE).
