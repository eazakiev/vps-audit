#!/usr/bin/env bash
# VPS Audit — локальный аудит Ubuntu/Debian. Не исправляет настройки.
# Все внешние команды запускаются с фиксированным PATH и английской локалью.
# Авторские комментарии и интерфейс — на русском.
set -u
set -o pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin
export LC_ALL=C
umask 077
VERSION=1.1.0
COLOR=auto REPORT=0 PROFILE=generic SSH_CONTEXT='' TCP_ALLOW='' UDP_ALLOW='' TCP_REQUIRED=''
CERT='' HTTP_URL='' BACKUP_DIR='' BACKUP_HOURS=30 NGINX_TEST=0 SUID_SCAN=0 VERIFY_PACKAGES=0
DISK_WARN=80 DISK_FAIL=95 MEM_WARN=85 MEM_FAIL=95 CPU_WARN=90
SERVICES=() TIMERS=()
JOURNAL_HOURS=24 SKIP_UPDATES=0 TLS_LIVE=0 TLS_HOST='' TLS_CONNECT='' BACKUP_TIMER='' BACKUP_SUCCESS_FILE=''
LOCAL_CERT_FP='' 
usage() {
cat <<'EOF'
VPS Audit 1.1.0 — локальный аудит Linux (Ubuntu/Debian)
Использование: sudo vps-audit [параметры]
  --help, -h              справка
  --version               версия
  --report                сохранить текстовый отчёт в /var/log/vps-audit (root)
  --no-color              отключить ANSI-цвета (также NO_COLOR=1)
  --color                 принудительно включить цвета
  --myphotos              профиль MyPhotos: TCP 80,443,1888; Docker и TLS
  --tcp-allow LIST        ожидаемые не-loopback TCP-порты, например 22,80,443
  --tcp-required LIST     обязательные не-loopback TCP-порты, например 80,443
  --udp-allow LIST        ожидаемые не-loopback UDP-порты; none = ни одного
  --ssh-context SPEC      дополнительный контекст sshd -T -C
  --service UNIT          обязательная активная служба (можно повторять)
  --timer UNIT            обязательный активный таймер (можно повторять)
  --nginx-test            выполнить nginx -t (может открыть/создать лог-файлы)
  --suid-scan             инвентаризация SUID/SGID в корневой ФС (до 45 с)
  --verify-packages       dpkg -V: проверка известных контрольных сумм (до 120 с)
  --journal-hours N       окно свежих ошибок журнала (24 часа; 1–168)
  --skip-updates          не проверять кандидатов обновления в APT-кэше
  --tls-live              проверить TLS по сети (MyPhotos: 127.0.0.1:443, SNI домена)
  --tls-host HOST         DNS-имя для SNI и проверки имени; включает --tls-live
  --tls-connect ENDPOINT  адрес подключения host:port или [IPv6]:port
  --backup-timer UNIT     таймер backup; проверить результат и возраст его service
  --backup-success-file PATH  необязательный маркер успешного backup (mtime)
  --cert PATH             локальный PEM-сертификат для проверки срока
  --http-url URL          явная HTTP(S)-проверка (GET, без редиректов)
  --backup-dir PATH       проверка свежести обычных файлов в каталоге (1 уровень)
  --backup-hours N        предельный возраст backup/маркера (30 часов)
  --disk-warn N           порог диска/inode WARN (80%)
  --disk-fail N           порог диска/inode FAIL (95%)
  --mem-warn N            порог памяти WARN (85%)
  --mem-fail N            порог памяти FAIL (95%)
  --cpu-warn N            порог моментальной загрузки CPU WARN (90%)
Коды: 0 — без WARN/FAIL/SKIP; 1 — WARN или SKIP; 2 — FAIL;
      3 — ошибка аргументов, запуска или записи отчёта.
По умолчанию сетевых запросов нет. Содержимое журналов и секреты намеренно не выводятся.
EOF
}
die() { printf 'ERROR: %s\n' "$*" >&2; exit 3; }
needarg() { [[ $# -ge 2 && -n ${2:-} && $2 != --* ]] || die "нет значения: $1"; }
while (($#)); do
    case $1 in
        -h|--help) usage; exit 0;;
        --version) printf '%s\n' "$VERSION"; exit 0;;
        --report) REPORT=1; shift;;
        --no-color) COLOR=never; shift;;
        --color) COLOR=always; shift;;
        --myphotos) PROFILE=myphotos; shift;;
        --nginx-test) NGINX_TEST=1; shift;;
        --suid-scan) SUID_SCAN=1; shift;;
        --verify-packages) VERIFY_PACKAGES=1; shift;;
        --skip-updates) SKIP_UPDATES=1; shift;;
        --tls-live) TLS_LIVE=1; shift;;
        --tcp-allow|--tcp-required|--udp-allow|--ssh-context|--service|--timer|--cert|--http-url|--backup-dir|--backup-hours|--disk-warn|--disk-fail|--mem-warn|--mem-fail|--cpu-warn|--journal-hours|--tls-host|--tls-connect|--backup-timer|--backup-success-file)
            needarg "$@"
            case $1 in
                --tcp-allow) TCP_ALLOW=$2;; --tcp-required) TCP_REQUIRED=$2;; --udp-allow) UDP_ALLOW=$2;;
                --ssh-context) SSH_CONTEXT=$2;; --service) SERVICES+=("$2");; --timer) TIMERS+=("$2");;
                --cert) CERT=$2;; --http-url) HTTP_URL=$2;; --backup-dir) BACKUP_DIR=$2;;
                --backup-hours) BACKUP_HOURS=$2;; --disk-warn) DISK_WARN=$2;; --disk-fail) DISK_FAIL=$2;;
                --mem-warn) MEM_WARN=$2;; --mem-fail) MEM_FAIL=$2;; --cpu-warn) CPU_WARN=$2;;
                --journal-hours) JOURNAL_HOURS=$2;;
                --tls-host) TLS_HOST=$2; TLS_LIVE=1;; --tls-connect) TLS_CONNECT=$2;;
                --backup-timer) BACKUP_TIMER=$2;; --backup-success-file) BACKUP_SUCCESS_FILE=$2;;
            esac; shift 2;;
        *) die "неизвестный параметр: $1";;
    esac
done
[[ $(uname -s) == Linux ]] || die 'требуется Linux'
[[ -n ${BASH_VERSION:-} && ${BASH_VERSINFO[0]} -ge 4 ]] || die 'требуется Bash 4+'
for c in awk sed grep stat date timeout df ss; do
    # ss может отсутствовать в минимальном образе; его проверка будет SKIP.
    [[ $c == ss ]] || command -v "$c" >/dev/null || die "нет обязательной команды: $c"
done
for n in "$DISK_WARN" "$DISK_FAIL" "$MEM_WARN" "$MEM_FAIL" "$CPU_WARN"; do
    [[ $n =~ ^([1-9][0-9]?|100)$ ]] || die 'пороги должны быть целыми числами 1–100'
done
((DISK_WARN < DISK_FAIL && MEM_WARN < MEM_FAIL)) || die 'порог WARN должен быть меньше FAIL'
[[ $BACKUP_HOURS =~ ^[1-9][0-9]{0,4}$ ]] || die 'некорректное число часов'
if [[ $PROFILE == myphotos ]]; then
    [[ -n $TCP_ALLOW ]] || TCP_ALLOW=80,443,1888
    [[ -n $TCP_REQUIRED ]] || TCP_REQUIRED=80,443,1888
    [[ -n $CERT ]] || CERT=/etc/letsencrypt/live/novorossphotos.ru/fullchain.pem
    SERVICES+=(nginx.service docker.service)
    [[ -n $BACKUP_TIMER ]] || BACKUP_TIMER=myphotos-yandex-backup.timer
    if ((TLS_LIVE)) && [[ -z $TLS_HOST ]]; then
        TLS_HOST=novorossphotos.ru
        [[ -n $TLS_CONNECT ]] || TLS_CONNECT=127.0.0.1:443
    fi
fi
[[ $JOURNAL_HOURS =~ ^[1-9][0-9]{0,2}$ ]] && ((JOURNAL_HOURS<=168)) || die '--journal-hours: 1–168'
[[ -z $BACKUP_TIMER || ( $BACKUP_TIMER =~ ^[a-zA-Z0-9_.@:-]+\.timer$ && $BACKUP_TIMER != -* ) ]] || die '--backup-timer требует имя .timer'
[[ -z $BACKUP_SUCCESS_FILE || $BACKUP_SUCCESS_FILE == /* ]] || die '--backup-success-file требует абсолютный путь'
if ((TLS_LIVE)); then
    [[ $TLS_HOST =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]] || die '--tls-live требует DNS-имя --tls-host (или профиль MyPhotos)'
    [[ -n $TLS_CONNECT ]] || TLS_CONNECT="$TLS_HOST:443"
    [[ $TLS_CONNECT =~ ^([a-zA-Z0-9][a-zA-Z0-9.-]*|\[[0-9a-fA-F:.]+\]):([1-9][0-9]{0,4})$ ]] || die '--tls-connect: host:port или [IPv6]:port'
    ((10#${BASH_REMATCH[2]}<=65535)) || die 'некорректный TLS-порт'
elif [[ -n $TLS_CONNECT ]]; then die '--tls-connect требует --tls-live или --tls-host'; fi
for ports in "$TCP_ALLOW" "$UDP_ALLOW" "$TCP_REQUIRED"; do
    [[ -z $ports || $ports == none ]] && continue
    [[ $ports =~ ^[0-9]{1,5}(,[0-9]{1,5})*$ ]] || die 'список портов: 22,80,443 или none'
    IFS=, read -ra pp <<< "$ports"
    for p in "${pp[@]}"; do ((10#$p >= 1 && 10#$p <= 65535)) && [[ $p != 0* ]] || die "неверный порт: $p"; done
done
for unit in "${SERVICES[@]}" "${TIMERS[@]}"; do
    [[ $unit =~ ^[a-zA-Z0-9_.@:-]+\.(service|timer)$ && $unit != -* ]] || die "неверное имя unit: $unit"
done
for unit in "${SERVICES[@]}"; do [[ $unit == *.service ]] || die '--service требует .service'; done
for unit in "${TIMERS[@]}"; do [[ $unit == *.timer ]] || die '--timer требует .timer'; done
[[ -z $CERT || $CERT == /* ]] || die "--cert требует абсолютный путь"
[[ -z $BACKUP_DIR || $BACKUP_DIR == /* ]] || die "--backup-dir требует абсолютный путь"
[[ -z $HTTP_URL || $HTTP_URL =~ ^https?://[^[:space:]]+$ ]] || die 'URL должен начинаться с http:// или https://'

# Отчёт создаётся только по запросу и только в защищённом каталоге.
REPORT_PATH='' REPORT_ERROR=0
if ((REPORT)); then
    ((EUID == 0)) || die '--report требует root; без root можно перенаправить stdout'
    d=/var/log/vps-audit
    if [[ ! -e $d && ! -L $d ]]; then mkdir -m 700 -- "$d" || die 'не удалось создать каталог отчётов'; fi
    [[ -d $d && ! -L $d && $(stat -c '%u:%a' -- "$d") == 0:700 ]] || die 'каталог отчётов должен быть root:0700, без symlink'
    REPORT_PATH=$(mktemp "$d/audit-$(date +%Y%m%d-%H%M%S)-XXXXXX.txt") || die 'не удалось создать отчёт'
    exec 3>>"$REPORT_PATH" || die 'не удалось открыть отчёт'
fi
USE_COLOR=0
if [[ $COLOR == always || ( $COLOR == auto && -t 1 && ${TERM:-dumb} != dumb && ! ${NO_COLOR+x} ) ]]; then USE_COLOR=1; fi
RESET=$'\e[0m'; BOLD=$'\e[1m'; CYAN=$'\e[36m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; RED=$'\e[31m'; GRAY=$'\e[90m'
PASS=0 WARN=0 FAIL=0 SKIP=0 INFO=0
# Не позволяем управляющим символам из имён служб/файлов влиять на терминал.
clean() { printf '%s' "$*" | tr '\n\r\t' '   ' | tr -d '\000-\037\177'; }
line() {
    local s=$1 color=${2:-}
    if ((USE_COLOR)) && [[ -n $color ]]; then printf '%s%s%s\n' "$color" "$s" "$RESET"; else printf '%s\n' "$s"; fi
    if ((REPORT)); then printf '%s\n' "$s" >&3 || REPORT_ERROR=1; fi
}
item() {
    local status=$1 label=$2 detail=${3:-} c
    case $status in
        PASS) ((PASS+=1)); c=$GREEN;; WARN) ((WARN+=1)); c=$YELLOW;; FAIL) ((FAIL+=1)); c=$RED;;
        SKIP) ((SKIP+=1)); c=$GRAY;; INFO) ((INFO+=1)); c=$CYAN;; *) die 'внутренняя ошибка статуса';;
    esac
    line "  $(printf '%-6s' "[$status]") $(clean "$label")" "$c"
    [[ -z $detail ]] || line "         $(clean "$detail")" "$GRAY"
}
section() { line ''; line "━━ $1 ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" "$BOLD$CYAN"; }
has() { command -v "$1" >/dev/null 2>&1; }
# Таймауты ограничивают зависание отдельной проверки. stderr не публикуем:
# ошибки могут включать чувствительные строки конфигурации.
run() { timeout -k 2s 15s "$@" 2>/dev/null; }
bar() { local i n=$(( $1 / 5 )); ((n>20)) && n=20; for ((i=0;i<20;i++)); do if ((i<n)); then printf '█'; else printf '░'; fi; done; }
metric() {
    local label=$1 val=$2 warn=$3 fail=$4 extra=${5:-} s=PASS
    if ((val>=fail)); then s=FAIL; elif ((val>=warn)); then s=WARN; fi
    item "$s" "$label: $val% $(bar "$val")" "$extra"
}
allowed() { [[ ,$1, == *",$2,"* ]]; }
SYSTEMD=0
if has systemctl && run systemctl list-units --type=service --no-legend --no-pager >/dev/null; then SYSTEMD=1; fi
line '╔══════════════════════════════════════════════════════╗' "$CYAN"
line '║                  V P S   A U D I T                   ║' "$BOLD$CYAN"
line '║           Linux • Security • Infrastructure         ║' "$CYAN"
line '╚══════════════════════════════════════════════════════╝' "$CYAN"
line "  Версия: $VERSION  |  Профиль: $PROFILE  |  $(date '+%F %T %z')"
line "  Хост: $(clean "$(hostname 2>/dev/null || printf unknown)")  |  UID: $EUID"

section '01 / Система и ресурсы'
# Не source /etc/os-release: только читаем метаданные.
os=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | head -n1); os=${os#\"}; os=${os%\"}
item INFO 'Операционная система' "${os:-unknown}; kernel $(uname -r); arch $(uname -m)"
if ((EUID)); then item SKIP 'Привилегии' 'Без root часть аудита недоступна; запустите sudo vps-audit.'; else item INFO 'Привилегии' 'root — расширенная видимость'; fi
if has systemd-detect-virt; then virt=$(run systemd-detect-virt || :); item INFO 'Виртуализация' "${virt:-не определена}"; fi
if [[ -r /proc/uptime ]]; then item INFO 'Uptime / load average' "$(uptime -p 2>/dev/null || :); $(cut -d ' ' -f 1-3 /proc/loadavg 2>/dev/null)"; fi
cpu_sample() { awk '/^cpu / {printf "%.0f %.0f\n", $2+$3+$4+$5+$6+$7+$8+$9, $5+$6; exit}' /proc/stat; }
if read -r t1 i1 < <(cpu_sample); then
    sleep 1
    if read -r t2 i2 < <(cpu_sample) && ((t2>t1 && i2>=i1 && t2-t1>=i2-i1)); then
        cpu=$((100*(t2-t1-i2+i1)/(t2-t1)))
        s=PASS; ((cpu>=CPU_WARN)) && s=WARN
        item "$s" "CPU: $cpu% $(bar "$cpu")" 'Снимок за 1 с; высокий CPU сам по себе не означает инцидент.'
    else item SKIP 'CPU' 'Не удалось получить корректную выборку'; fi
else item SKIP 'CPU' 'Нет /proc/stat'; fi
if read -r mt ma st sf < <(awk '/^MemTotal:/{t=$2}/^MemAvailable:/{a=$2}/^SwapTotal:/{s=$2}/^SwapFree:/{f=$2} END{if(t>0 && a!="")print t,a,s+0,f+0}' /proc/meminfo); then
    if ((mt>0 && ma>=0 && ma<=mt)); then metric 'RAM (по MemAvailable)' "$((100*(mt-ma)/mt))" "$MEM_WARN" "$MEM_FAIL" "Доступно $((ma/1024)) MiB из $((mt/1024)) MiB; порог — операционная политика."; else item SKIP RAM 'Некорректные значения'; fi
    if ((st>0)); then item INFO 'Swap' "$((100*(st-sf)/st))% занято; наличие swap не равно проблеме"; else item INFO 'Swap' 'Не настроен; допустимо, зависит от нагрузки'; fi
else item SKIP RAM 'MemAvailable недоступен'; fi
# Проверяем локальные ФС. Overlay контейнеров повторяет показатели backing FS.
# Корневой overlay сохраняем: он может быть единственной ФС в контейнере.
for mode in blocks inodes; do
    opts=(-l -x tmpfs -x devtmpfs -x squashfs -x efivarfs)
    if [[ $mode == inodes ]]; then opts+=(--output=fstype,ipcent,target); label=Inode; else opts+=(--output=fstype,pcent,target); label=Диск; fi
    if out=$(run df "${opts[@]}"); then
        count=0 overlays=0
        while read -r fstype pct mount; do
            [[ -n $mount ]] || continue
            if [[ $fstype == overlay && $mount != / ]]; then ((overlays+=1)); continue; fi
            [[ $pct =~ ^[0-9]+%$ ]] || continue
            ((count+=1)); metric "$label $mount" "${pct%%%}" "$DISK_WARN" "$DISK_FAIL"
        done <<< "$out"
        ((count)) || item SKIP "$mode" 'Нет подходящих файловых систем'
        if [[ $mode == blocks ]] && ((overlays)); then item INFO 'Overlay-файловые системы' "Пропущено не-корневых overlay: $overlays; проверяются локальные backing ФС без повторов."; fi
    else item SKIP "$mode" 'df завершился ошибкой или таймаутом'; fi
done
if has findmnt && opts=$(run findmnt -n -o OPTIONS /); then
    if [[ ,$opts, == *,ro,* ]]; then item FAIL 'Корневая ФС' 'Смонтирована read-only'; else item PASS 'Корневая ФС' 'Не обнаружен флаг ro'; fi
else item SKIP 'Корневая ФС' 'findmnt недоступен'; fi
if ((SYSTEMD)) && has timedatectl && ntp=$(run timedatectl show -p NTPSynchronized --value); then
    case $ntp in yes) item PASS 'Синхронизация часов' 'NTPSynchronized=yes';; no) item WARN 'Синхронизация часов' 'systemd сообщает NTPSynchronized=no';; *) item SKIP 'Синхронизация часов';; esac
else item SKIP 'Синхронизация часов' 'timedatectl/systemd недоступен'; fi

section '02 / Учётные записи и SSH'
if [[ -r /etc/passwd ]]; then
    uids=$(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd)
    if [[ -n $uids ]]; then item WARN 'Дополнительные локальные UID 0' "$uids"; else item PASS 'Локальные UID 0' 'Кроме root не обнаружены'; fi
else item SKIP 'UID 0'; fi
if ((EUID==0)) && [[ -r /etc/shadow ]]; then
    empty=$(awk -F: '$2==""{print $1}' /etc/shadow)
    if [[ -n $empty ]]; then item FAIL 'Пустые поля паролей в shadow' "$empty"; else item PASS 'Пустые поля паролей в shadow' 'Не обнаружены'; fi
else item SKIP 'Пустые пароли' 'Требуется доступ к shadow'; fi
for file in /etc/passwd /etc/shadow /etc/group /etc/sudoers; do
    [[ -e $file ]] || { item INFO "Файл $file" 'Отсутствует'; continue; }
    if m=$(run stat -Lc '%a %u' -- "$file"); then
        read -r mode owner <<< "$m"
        if [[ ! $mode =~ ^[0-7]{3,4}$ ]]; then item SKIP "Права $file"; continue; fi
        if ((owner!=0 || (8#$mode & 0022) != 0)) || [[ $file == /etc/shadow && $((8#$mode & 0007)) != 0 ]]; then
            item FAIL "Права $file" "mode=$mode uid=$owner; неожиданные права записи/доступа"
        else item PASS "Права $file" "mode=$mode uid=$owner"; fi
    else item SKIP "Права $file"; fi
done
if has visudo && ((EUID==0)); then
    if run visudo -c -q >/dev/null; then item PASS 'Синтаксис sudoers'; else item FAIL 'Проверка sudoers' 'visudo -c -q завершился ошибкой или таймаутом; проверьте вручную'; fi
else item SKIP 'Проверка sudoers' 'Нет visudo или root'; fi
ssh_eval() {
    local context=$1 cfg root pw kbd pk empty methods x
    shift
    if ! cfg=$(run sshd -T "$@"); then item SKIP "sshd -T ($context)" 'Нет доступа, конфигурация невалидна или таймаут; проверьте sshd -t вручную'; return; fi
    item PASS "sshd -T ($context)" 'Эффективная конфигурация на диске получена; работающий процесс может отличаться.'
    getssh() { awk -v k="$1" '$1==k{print $2; exit}' <<< "$cfg"; }
    root=$(getssh permitrootlogin); pw=$(getssh passwordauthentication); kbd=$(getssh kbdinteractiveauthentication); pk=$(getssh pubkeyauthentication); empty=$(getssh permitemptypasswords); methods=$(awk '$1=="authenticationmethods"{$1=""; sub(/^ /, ""); print; exit}' <<< "$cfg")
    for x in "PermitRootLogin:$root:no" "PasswordAuthentication:$pw:no" "KbdInteractiveAuthentication:$kbd:no" "PubkeyAuthentication:$pk:yes" "PermitEmptyPasswords:$empty:no"; do
        IFS=: read -r key val expected <<< "$x"
        if [[ -z $val ]]; then item SKIP "$key ($context)"; elif [[ $val == "$expected" ]]; then item PASS "$key ($context)" "$val"; elif [[ $key == PermitEmptyPasswords && $val == yes ]]; then item FAIL "$key ($context)" 'yes — разрешён пустой пароль, если остальные условия это допускают'; else item WARN "$key ($context)" "$val; базовый профиль ключевого SSH ожидает $expected; учитывайте MFA и AuthenticationMethods"; fi
    done
    item INFO "SSH Port / AuthenticationMethods ($context)" "$(awk '$1=="port"{printf "%s ",$2}' <<< "$cfg"); ${methods:-unknown}; реальный порт см. ss"
}
if has sshd; then
    ssh_eval global
    if [[ -n $SSH_CONTEXT ]]; then ssh_eval 'заданный Match-контекст' -C "$SSH_CONTEXT"; else item INFO 'SSH Match' 'Глобальный вывод не покрывает все Match; используйте --ssh-context.'; fi
    found=0
    for file in /etc/ssh/ssh_host_*_key; do
        [[ -e $file ]] || continue; ((found+=1))
        if m=$(run stat -Lc '%a %u' -- "$file"); then
            read -r mode owner <<< "$m"
            if [[ $mode =~ ^[0-7]{3,4}$ ]] && ((owner==0 && (8#$mode & 0077)==0)); then item PASS "SSH host key ${file##*/}" "mode=$mode uid=$owner"; else item FAIL "SSH host key ${file##*/}" "mode=$mode uid=$owner"; fi
        else item SKIP "SSH host key ${file##*/}"; fi
    done
    ((found)) || item SKIP 'SSH host keys' 'Стандартные пути не найдены; возможна нестандартная конфигурация'
else if [[ $PROFILE == myphotos ]]; then item FAIL 'OpenSSH server' 'sshd не найден; ожидается в профиле MyPhotos'; else item INFO 'OpenSSH server' 'sshd не установлен или не найден'; fi; fi

if ((SUID_SCAN)); then
    # Ограничиваем объём вывода: полный счётчик и первые 40 путей.
    if out=$(timeout -k 2s 45s find / -xdev -type f \( -perm -4000 -o -perm -2000 \) -printf '%m %u:%g %p\n' 2>/dev/null | awk 'NR<=40 {print} END{print "TOTAL=" NR}'); then
        while IFS= read -r entry; do
            [[ -n $entry ]] || continue
            if [[ $entry == TOTAL=* ]]; then
                item INFO 'SUID/SGID inventory' "${entry#TOTAL=} файлов; показано до 40 путей. Без доверенного baseline нельзя оценить безопасность."
            else item INFO 'SUID/SGID' "$entry"; fi
        done <<< "$out"
    else item SKIP 'SUID/SGID inventory' 'Ошибка/таймаут; неполный список не оценивается'; fi
else item INFO 'SUID/SGID inventory' 'Дополнительная проверка: --suid-scan'; fi

section '03 / Firewall и сетевые сокеты' 
fw=0
if has ufw; then
    if out=$(run ufw status verbose); then
        if grep -q '^Status: active' <<< "$out"; then
            fw=1; item PASS 'UFW' 'Активен (не доказательство внешней недоступности портов)'
            def=$(grep '^Default:' <<< "$out" || :)
            if [[ $def == *'deny (incoming)'* || $def == *'reject (incoming)'* ]]; then item PASS 'UFW default inbound' "$def"; elif [[ -n $def ]]; then item WARN 'UFW default inbound' "$def"; else item SKIP 'UFW default inbound'; fi
        else item INFO 'UFW' 'Не активен; возможен другой firewall'; fi
    else item SKIP 'UFW' 'Нет доступа или ошибка'; fi
fi
if has firewall-cmd; then
    if [[ $(run firewall-cmd --state || :) == running ]]; then fw=1; item INFO 'firewalld' 'Демон работает; правила зон требуют отдельной проверки'; fi
fi
if has nft; then
    if rules=$(run nft list ruleset); then
        hooks=$(grep -Ec 'hook input([ ;]|$)' <<< "$rules" || :)
        if ((hooks>0)); then fw=1; item INFO 'nftables' "Входных base chains: $hooks; их наличие не гарантирует фильтрацию"; else item INFO 'nftables' 'Входные base chains не обнаружены'; fi
    else item SKIP 'nftables' 'Нет доступа или ошибка'; fi
fi
for cmd in iptables ip6tables; do
    has "$cmd" || continue
    if rules=$(run "$cmd" -S INPUT); then
        pol=$(awk '$1=="-P"&&$2=="INPUT"{print $3}' <<< "$rules"); nr=$(grep -c '^-A INPUT ' <<< "$rules" || :)
        if [[ $pol == DROP || $pol == REJECT || $nr -gt 0 ]]; then fw=1; fi
        item INFO "$cmd INPUT" "policy=${pol:-unknown}; rules=$nr; без анализа цепочек вывод о защите невозможен"
    else item SKIP "$cmd INPUT" 'Нет доступа или ошибка'; fi
done
if ((fw==0)); then item WARN 'Фильтрация входящих' 'Локальный firewall не подтверждён. Возможен firewall провайдера; внешняя проверка нужна отдельно.'; fi
if has ss && out=$(run ss -H -lntu); then
    seen_tcp=, unexpected_tcp=0 unexpected_udp=0
    # TCP LISTEN и UDP UNCONN. Не считаем количество портов признаком угрозы.
    while read -r proto state recv send local peer rest; do
        [[ $proto == tcp || $proto == udp ]] || continue
        port=${local##*:}; addr=${local%:*}; addr=${addr#[}; addr=${addr%]}; addr=${addr%%%*}
        [[ $port =~ ^[0-9]+$ ]] || { item INFO 'Сокет' "$proto $local"; continue; }
        if [[ $addr == 127.* || $addr == ::1 || $addr == ::ffff:127.* ]]; then
            item INFO 'Loopback socket' "$proto $local"
            continue
        fi
        policy=$TCP_ALLOW; [[ $proto == udp ]] && policy=$UDP_ALLOW
        [[ $proto == tcp ]] && seen_tcp+="$port,"
        if [[ -n $policy ]] && ! allowed "$policy" "$port"; then
            if [[ $proto == tcp ]]; then ((unexpected_tcp+=1)); else ((unexpected_udp+=1)); fi
            item WARN 'Сокет вне списка ожидаемых' "$proto $local — не обязательно доступен из интернета"; else item INFO 'Не-loopback socket' "$proto $local"; fi
    done <<< "$out"
    if [[ -n $TCP_ALLOW ]] && ((unexpected_tcp==0)); then item PASS 'TCP allowlist' 'Не-loopback слушатели вне списка не найдены'; fi
    if [[ -n $UDP_ALLOW ]] && ((unexpected_udp==0)); then item PASS 'UDP allowlist' 'Не-loopback слушатели вне списка не найдены'; fi
    if [[ -n $TCP_REQUIRED && $TCP_REQUIRED != none ]]; then
        IFS=, read -ra required <<< "$TCP_REQUIRED"
        for port in "${required[@]}"; do
            if [[ $seen_tcp == *",$port,"* ]]; then item PASS "Ожидаемый TCP $port" 'Есть не-loopback слушатель'; else item FAIL "Ожидаемый TCP $port" 'Нет не-loopback слушателя в текущем сетевом namespace'; fi
        done
    fi
    item INFO 'Сокеты'  'Для привязки процессов: sudo ss -tulpen; доступность извне этим не проверяется.'
else item SKIP 'Сокеты' 'ss недоступен или ошибка'; fi

section '04 / Обновления и целостность пакетов'
# Только существующий APT-кэш. Не вызываем apt update, upgrade или установку.
if has apt-config; then
    cfg=$(run apt-config dump || :)
    per=$(awk '$1=="APT::Periodic::Unattended-Upgrade"{gsub(/[";]/,"",$2);v=$2}END{print v}' <<< "$cfg")
    upd=$(awk '$1=="APT::Periodic::Update-Package-Lists"{gsub(/[";]/,"",$2);v=$2}END{print v}' <<< "$cfg")
    if [[ $per =~ ^[1-9][0-9]*$ && $upd =~ ^[1-9][0-9]*$ ]]; then item INFO 'APT periodic' "Update-Package-Lists=$upd; Unattended-Upgrade=$per; проверяйте разрешённые origins и журнал"; else item WARN 'APT periodic' "Update-Package-Lists=${upd:-unset}; Unattended-Upgrade=${per:-unset}; автообновление не подтверждено"; fi
    if [[ -f /var/lib/apt/periodic/update-success-stamp ]] && stamp=$(run stat -c %Y /var/lib/apt/periodic/update-success-stamp); then
        age=$(( ($(date +%s)-stamp)/3600 )); if ((age>72 || age<0)); then item WARN 'Возраст APT update-success-stamp' "$age ч; данные о пакетах могут быть устаревшими"; else item INFO 'Возраст APT update-success-stamp' "$age ч; не гарантия успешности всех репозиториев"; fi
    else item INFO 'Свежесть APT-кэша' 'Нет update-success-stamp; возраст не подтверждён'; fi
    if ((SKIP_UPDATES)); then item INFO 'Обновляемые пакеты' 'Проверка кандидатов отключена (--skip-updates); состояние обновлений не оценено.'
    elif has python3 && counts=$(run /usr/bin/python3 -c 'import apt
c=apt.Cache(memonly=True); u=[p for p in c if p.is_upgradable]; s=[p for p in u if p.candidate and any((o.archive or "").endswith("-security") or (o.label or "")=="Debian-Security" for o in p.candidate.origins)]; print(len(u),len(s))'); then
        read -r n sec <<< "$counts"
        if [[ $n =~ ^[0-9]+$ && $sec =~ ^[0-9]+$ ]]; then
            if ((n)); then item WARN 'Обновляемые пакеты (локальный APT-кэш)' "$n; кандидатов из security-репозиториев: $sec"; else item INFO 'Обновляемые пакеты (локальный APT-кэш)' '0; свежесть кэша не гарантирована'; fi
            item INFO 'Security origins' 'Классификация кандидата по происхождению; не полный CVE-аудит и не учитывает все backports.'
        else item SKIP 'APT-кандидаты'; fi
    elif has apt && out=$(run apt list --upgradable); then
        n=$(grep -Ec '^[^[:space:]]+/[^[:space:]]+ ' <<< "$out" || :)
        if ((n)); then item WARN 'Обновляемые пакеты (APT-кэш)' "$n; security отдельно не классифицированы"; else item INFO 'Обновляемые пакеты (APT-кэш)' '0 по локальному кэшу'; fi
    else item SKIP 'APT-кандидаты' 'Не удалось прочитать кэш'; fi
else item SKIP 'APT' 'Система без apt-config'; fi
if has dpkg; then
    if out=$(run dpkg --audit); then if [[ -n $out ]]; then item WARN 'dpkg --audit' 'Обнаружены проблемы состояния пакетов; выполните dpkg --audit'; else item PASS 'dpkg --audit' 'Проблем состояния не обнаружено'; fi; else item SKIP 'dpkg --audit' 'Ошибка или таймаут'; fi
fi
if ((VERIFY_PACKAGES)); then
    if has dpkg && out=$(timeout -k 2s 120s dpkg -V 2>/dev/null); then
        if [[ -n $out ]]; then item WARN 'dpkg -V' "Строк с отличиями: $(printf '%s\n' "$out" | wc -l); изменения конфигов могут быть штатными; выполните dpkg -V вручную"; else item INFO 'dpkg -V' 'Отличий по известным контрольным суммам не найдено; не полная проверка целостности'; fi
    else item SKIP 'dpkg -V' 'Ошибка/таймаут'; fi
fi
if [[ -e /run/reboot-required ]]; then item WARN 'Перезагрузка' 'Обнаружен /run/reboot-required'; else item INFO 'Перезагрузка' 'Маркер /run/reboot-required отсутствует; это не гарантия отсутствия необходимости reboot'; fi

section '05 / systemd, защита и журналы'
if ((SYSTEMD)); then
    if out=$(run systemctl --failed --no-legend --plain --no-pager); then
        if [[ -n $out ]]; then item WARN 'Failed units' "$(awk '{print $1}' <<< "$out" | paste -sd, -)"; else item PASS 'Failed units' 'Не обнаружены'; fi
    else item SKIP 'Failed units'; fi
    for unit in "${SERVICES[@]}" "${TIMERS[@]}"; do
        state=$(run systemctl is-active "$unit" || :)
        if [[ $state == active ]]; then item PASS "$unit" 'active'; elif [[ -n $state ]]; then item FAIL "$unit" "${state}; обязательный unit по выбранному профилю"; else item SKIP "$unit" 'Статус не получен'; fi
        if [[ $unit == *.timer && $state == active && $unit != "$BACKUP_TIMER" ]]; then
            next=$(run systemctl show "$unit" -p NextElapseUSecRealtime -p NextElapseUSecMonotonic --value || :)
            item INFO "Следующий запуск $unit" "${next:-не определён}; проверьте systemctl list-timers --all"
            service=$(run systemctl show "$unit" -p Unit --value || :)
            if [[ $service == *.service ]]; then
                result=$(run systemctl show "$service" -p Result --value || :)
                last=$(run systemctl show "$service" -p ExecMainExitTimestamp --value || :)
                if [[ -z $last || $last == n/a ]]; then item INFO "$service" 'Завершённый запуск не подтверждён'; elif [[ $result == success ]]; then item INFO "$service" "Последнее завершение: $last; Result=success (не доказательство целостности backup)"; elif [[ -n $result ]]; then item WARN "$service" "Result=$result; $last"; else item SKIP "$service" 'Result недоступен'; fi
            fi
        fi
    done
    if [[ ${per:-} =~ ^[1-9][0-9]*$ ]]; then
        for unit in apt-daily.timer apt-daily-upgrade.timer; do
            if [[ $(run systemctl is-active "$unit" || :) == active ]]; then item INFO "$unit" 'active'; else item WARN "$unit" 'Не active; возможен альтернативный планировщик'; fi
        done
    fi
    for unit in fail2ban.service crowdsec.service; do
        if [[ $(run systemctl is-active "$unit" || :) == active ]]; then item INFO "$unit" 'active; конфигурация jail/ban отдельно'; else item INFO "$unit" 'Не active; может быть не установлен, это не уязвимость само по себе'; fi
    done
    if has fail2ban-client && [[ $(run systemctl is-active fail2ban.service || :) == active ]]; then
        if out=$(run fail2ban-client status); then item INFO 'Fail2ban jails' "$(grep 'Jail list:' <<< "$out" || printf 'Список не определён')"; else item SKIP 'Fail2ban jails'; fi
    fi
else item SKIP 'systemd' 'Менеджер systemd недоступен (например, контейнер)'; fi
# JSON: одна строка на запись, даже если MESSAGE многострочный.
# Ограничиваем выборку, не выводим сообщения журнала и не скрываем ошибки VPN.
if has journalctl; then
    audit_now=$(date +%s); cutoff=$((audit_now-JOURNAL_HOURS*3600))
    if ((EUID)); then item SKIP 'Журнал ошибок' 'Без root полнота системного журнала не гарантируется'; fi
    if out=$(run journalctl -q -p err --since "@$cutoff" -n 1001 --no-pager -o json); then
        n=$(awk 'NF{n++} END{print n+0}' <<< "$out")
        if ((n>1000)); then item WARN "Свежие ошибки журнала ($JOURNAL_HOURS ч)" 'Не менее 1001 записи; выборка ограничена.'
        elif ((n)); then item WARN "Свежие ошибки журнала ($JOURNAL_HOURS ч)" "$n записей всех загрузок за период; это не число инцидентов."
        else item INFO "Свежие ошибки журнала ($JOURNAL_HOURS ч)" 'В доступном журнале записей priority err и выше нет; полнота хранения не проверяется.'; fi
    else item SKIP 'Свежие ошибки журнала' 'journalctl завершился ошибкой или таймаутом'; fi
    # История только текущей загрузки, до начала свежего окна. Граница включительна.
    if out=$(run journalctl -q -b -p err --until "@$cutoff" -n 1001 --no-pager -o json); then
        n=$(awk 'NF{n++} END{print n+0}' <<< "$out")
        if ((n>1000)); then item INFO 'Исторические ошибки текущей загрузки' 'Не менее 1001 записи до начала свежего окна; выборка ограничена.'
        else item INFO 'Исторические ошибки текущей загрузки' "$n записей до начала свежего окна; сами по себе не повышают статус аудита."; fi
    else item SKIP 'Исторические ошибки журнала' 'journalctl завершился ошибкой или таймаутом'; fi
    if out=$(run journalctl -q --since '24 hours ago' -n 10000 -u ssh.service -u sshd.service --no-pager -o cat) && [[ -n $out ]]; then
        n=$(grep -Eic 'Failed (password|publickey)|Invalid user|authentication failure' <<< "$out" || :)
        item INFO 'SSH authentication, 24 ч' "Совпавших строк: $n среди последних 10000 записей за сутки (не уникальные атаки)"
    else item INFO 'SSH authentication, 24 ч' 'Нет видимых записей; отсутствие атак не доказано'; fi
else item SKIP 'journalctl'; fi
if [[ -r /sys/module/apparmor/parameters/enabled ]]; then
    item INFO 'AppArmor' "enabled=$(cat /sys/module/apparmor/parameters/enabled); профили проверяются отдельно"
elif has getenforce; then item INFO 'SELinux' "$(run getenforce || printf unknown)"; else item INFO 'MAC (AppArmor/SELinux)' 'Не определён'; fi
if has sysctl; then
    for key in kernel.kptr_restrict kernel.dmesg_restrict fs.protected_symlinks fs.protected_hardlinks net.ipv4.ip_forward net.ipv6.conf.all.forwarding; do
        val=$(run sysctl -n "$key" || :); [[ -n $val ]] && item INFO "$key" "$val; оценка зависит от назначения сервера"
    done
fi

section '06 / Docker и контейнеры'
# Только локальный Unix-сокет; игнорируем удалённые Docker contexts.
docker_local() { (unset DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH; run docker --host unix:///var/run/docker.sock "$@"); }
if has docker; then
    if ids=$(docker_local ps -q); then
        item INFO 'Docker daemon' 'Локальный API доступен; опубликованные порты проверяются отдельно от UFW.'
        if [[ -z $ids ]]; then item INFO 'Контейнеры' 'Нет запущенных'; fi
        web=0 ng=0 ngloop=0
        while read -r id; do
            [[ $id =~ ^[a-f0-9]+$ ]] || continue
            if ! meta=$(docker_local inspect --type container --format '{{.Name}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.HostConfig.NetworkMode}}|{{.HostConfig.Privileged}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{.RestartCount}}' "$id"); then item SKIP 'Docker inspect' "ID $id"; continue; fi
            IFS='|' read -r name state health net privileged project service restarts <<< "$meta"
            if [[ $state != running ]]; then item WARN "Docker $name" "state=$state; health=$health"; else
            case $health in healthy) item PASS "Docker $name" "state=$state health=$health restarts=$restarts";; unhealthy) item FAIL "Docker $name" "health=$health; требуется диагностика";; starting) item WARN "Docker $name" 'health=starting';; *) item INFO "Docker $name" "state=$state; healthcheck=$health; restarts=$restarts";; esac
            fi
            [[ $privileged == true ]] && item WARN "Docker $name" 'Privileged=true; проверьте необходимость'
            [[ $net == host ]] && item WARN "Docker $name" 'network_mode=host; отдельного списка port mappings может не быть'
            if [[ $PROFILE == myphotos && $project == myphotos && $state == running ]]; then
                [[ $service == web ]] && ((web+=1)); [[ $service == nginx ]] && ((ng+=1))
                [[ $health == none ]] && item WARN "MyPhotos $service" 'Healthcheck отсутствует'
            fi
            if bindings=$(docker_local inspect --type container --format '{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{printf "%s|%s|%s\n" .HostIp .HostPort $p}}{{end}}{{end}}' "$id"); then
                while IFS='|' read -r ip hp cp; do
                    [[ -n $hp ]] || continue
                    if [[ $ip == 127.* || $ip == ::1 || $ip == ::ffff:127.* ]]; then
                        item INFO "Docker bind $name" "$ip:$hp -> $cp (loopback)"
                        if [[ $PROFILE == myphotos && $project == myphotos && $service == nginx && $ip == 127.0.0.1 && $hp == 8081 && $cp == 80/tcp ]]; then ((ngloop+=1)); fi
                    else
                        item WARN "Docker bind $name" "${ip:-*}:$hp -> $cp; проверьте внешнюю доступность и Docker firewall"
                        if [[ $PROFILE == myphotos && $project == myphotos && $hp == 8081 ]]; then item FAIL 'MyPhotos 8081' 'Публикация не ограничена loopback; нарушена ожидаемая архитектура'; fi
                    fi
                done <<< "$bindings"
            else item SKIP "Docker port bindings $name"; fi
        done <<< "$ids"
        if [[ $PROFILE == myphotos ]]; then
            if ((web>0 && ng>0)); then item PASS 'MyPhotos compose' 'Найдены работающие сервисы web и nginx (project=myphotos)'; else item FAIL 'MyPhotos compose' "Ожидались web и nginx, найдено web=$web nginx=$ng; проверьте имя проекта"; fi
            if ((ngloop>0)); then item PASS 'MyPhotos Nginx bind' '127.0.0.1:8081 → 80/tcp'; else item FAIL 'MyPhotos Nginx bind' 'Ожидаемое перенаправление не найдено'; fi
        fi
        if stopped=$(docker_local ps -a --filter status=exited --format '{{.Names}}'); then [[ -z $stopped ]] || item INFO 'Exited containers' "$stopped; остановка может быть штатной"; else item SKIP 'Exited containers'; fi
    else item SKIP 'Docker' 'Локальный Unix-сокет недоступен или демон не работает'; fi
else if [[ $PROFILE == myphotos ]]; then item FAIL 'Docker' 'Обязательный Docker CLI не найден'; else item INFO 'Docker' 'Не установлен'; fi; fi

section '07 / TLS, HTTP и резервное копирование'
if has nginx; then
    # nginx -t может открывать/создавать файлы логов. Только по явному запросу.
    if ((NGINX_TEST)); then
        if run nginx -t >/dev/null; then item PASS 'nginx -t' 'Конфигурация на диске проходит проверку'; else item WARN 'nginx -t' 'Проверка не прошла или таймаут; запустите вручную для подробностей'; fi
    else item INFO 'Nginx' 'Проверка синтаксиса: --nginx-test (может открыть/создать лог-файлы).'; fi
elif ((NGINX_TEST)); then item SKIP 'nginx -t' 'nginx не установлен или не найден'; fi
# Одинаковая политика срока для локального PEM и сертификата из TLS-сессии.
cert_expiry() {
    local label=$1 end=$2 epoch remain days
    if [[ $end != notAfter=* ]] || ! epoch=$(date -d "${end#notAfter=}" +%s 2>/dev/null); then item SKIP "$label" 'Не удалось прочитать дату окончания'; return; fi
    remain=$((epoch-$(date +%s))); days=$((remain/86400))
    if ((remain<=0)); then item FAIL "$label" "Истёк; ${end#notAfter=}"
    elif ((remain<=7*86400)); then item FAIL "$label" "Осталось $days полных дней; ${end#notAfter=}"
    elif ((remain<=30*86400)); then item WARN "$label" "Осталось $days полных дней; ${end#notAfter=}"
    else item PASS "$label" "Осталось $days полных дней; ${end#notAfter=}"; fi
}
if [[ -n $CERT ]]; then
    if has openssl && [[ -r $CERT ]] && end=$(run openssl x509 -in "$CERT" -noout -enddate); then
        cert_expiry 'Локальный TLS-сертификат' "$end"
        LOCAL_CERT_FP=$(run openssl x509 -in "$CERT" -noout -fingerprint -sha256 || :)
        item INFO 'TLS scope' 'Локальный PEM сам по себе не подтверждает сертификат по сети или цепочку доверия.'
    else item SKIP 'Локальный TLS-сертификат' 'Файл/openssl недоступен или сертификат не читается'; fi
else item INFO 'TLS' 'Не задан --cert'; fi
if ((TLS_LIVE)); then
    if ! has openssl; then item SKIP 'TLS по сети' 'openssl не найден'
    else
        # Проверяем цепочку доверия, DNS-имя и SNI. Не используем -k и не посылаем HTTP.
        # Без -showcerts OpenSSL всё равно выводит leaf в PEM; с -showcerts первый PEM — leaf.
        if tls_out=$(run openssl s_client -connect "$TLS_CONNECT" -servername "$TLS_HOST" -verify_hostname "$TLS_HOST" -verify_return_error -showcerts </dev/null); then
            if leaf=$(awk '/^-----BEGIN CERTIFICATE-----$/{p=1} p{print} /^-----END CERTIFICATE-----$/{exit}' <<< "$tls_out") && [[ -n $leaf ]]; then
                item PASS 'TLS по сети' "$TLS_CONNECT; SNI=$TLS_HOST; проверены доверие и DNS-имя"
                if end=$(run openssl x509 -noout -enddate <<< "$leaf"); then cert_expiry 'TLS-сертификат по сети' "$end"; else item SKIP 'TLS-сертификат по сети'; fi
                if [[ -n $CERT ]]; then
                    if [[ -n $LOCAL_CERT_FP ]] && live_fp=$(run openssl x509 -noout -fingerprint -sha256 <<< "$leaf") && [[ -n $live_fp ]]; then
                        if [[ $live_fp == "$LOCAL_CERT_FP" ]]; then item PASS 'TLS: локальный и сетевой PEM' 'SHA-256 отпечатки leaf совпадают'
                        else item WARN 'TLS: локальный и сетевой PEM' 'Отпечатки различаются; проверьте reload Nginx или иной TLS-терминатор.'; fi
                    else item SKIP 'TLS: сравнение отпечатков' 'Не удалось получить оба отпечатка'; fi
                fi
            else item SKIP 'TLS по сети' 'Сессия завершилась без читаемого leaf PEM'; fi
        else item WARN 'TLS по сети' "$TLS_CONNECT; SNI=$TLS_HOST; ошибка соединения, таймаут или невалидный сертификат"; fi
    fi
else item INFO 'TLS по сети' 'Не запрошен --tls-live / --tls-host; TLS-соединение не выполнялось'; fi
if [[ -n $HTTP_URL ]]; then
    if has curl && code=$(run curl -q --noproxy '*' --proto '=http,https' --connect-timeout 4 --max-time 10 -sS -o /dev/null -w '%{http_code}' -- "$HTTP_URL"); then
        case $code in 2??) item PASS 'HTTP probe' "HTTP $code";; 3??) item INFO 'HTTP probe' "HTTP $code (редирект не выполнялся)";; *) item WARN 'HTTP probe' "HTTP $code; проверьте ожидаемый ответ";; esac
    else item WARN 'HTTP probe' 'Запрос не выполнен или TLS-проверка не прошла'; fi
else item INFO 'HTTP probe' 'Не задан --http-url; запросов к сайту нет'; fi
if [[ -n $BACKUP_DIR ]]; then
    if [[ -d $BACKUP_DIR ]] && latest=$(run find "$BACKUP_DIR" -maxdepth 1 -type f -printf '%T@\n'); then
        newest=$(awk 'BEGIN{m=0} $1>m{m=$1} END{printf "%.0f",m}' <<< "$latest")
        if ((newest==0)); then item FAIL 'Свежесть backup' 'В указанном каталоге нет обычных файлов'; else
            age=$(( ($(date +%s)-newest)/3600 )); if ((age<0)); then item WARN 'Свежесть backup' 'Время файла в будущем'; elif ((age>=BACKUP_HOURS)); then item WARN 'Свежесть backup' "Новейший обычный файл: $age ч; порог $BACKUP_HOURS ч"; else item INFO 'Свежесть backup' "Новейший обычный файл: $age ч; это не подтверждает содержимое или возможность восстановления"; fi
        fi
    else item SKIP 'Свежесть backup' 'Каталог недоступен или ошибка find'; fi
else item INFO 'Backup' 'Не задан --backup-dir; для удалённых копий нужны собственные проверки и тест восстановления'; fi
# Проверка результата последнего запуска backup, а не только активности таймера.
# systemd хранит состояние последнего запуска, а не долговечную историю успехов.
backup_age() {
    local label=$1 epoch=$2 scope=$3 age now
    now=$(date +%s); age=$((now-epoch))
    if ((age<0)); then item WARN "$label" 'Время успеха в будущем; проверьте часы'
    elif ((age>=BACKUP_HOURS*3600)); then item WARN "$label" "$((age/3600)) ч $((age%3600/60)) мин назад; порог $BACKUP_HOURS ч; $scope"
    else item PASS "$label" "$((age/3600)) ч $((age%3600/60)) мин назад; порог $BACKUP_HOURS ч; $scope"; fi
}
if [[ -n $BACKUP_TIMER ]]; then
    if ((!SYSTEMD)); then item SKIP 'Backup timer/service' 'Менеджер systemd недоступен'
    else
        state=$(run systemctl is-active "$BACKUP_TIMER" || :)
        if [[ $state == active ]]; then item PASS "Backup timer $BACKUP_TIMER" 'active'
        elif [[ -n $state ]]; then item FAIL "Backup timer $BACKUP_TIMER" "$state; ожидается active"
        else item SKIP "Backup timer $BACKUP_TIMER" 'Статус не получен'; fi
        if service=$(run systemctl show "$BACKUP_TIMER" -p Unit --value) && [[ $service =~ ^[a-zA-Z0-9_.@:-]+\.service$ && $service != -* ]]; then
            # Один запрос для согласованного снимка всех свойств.
            if meta=$(run env TZ=UTC systemctl show "$service" -p LoadState -p ActiveState -p Type -p Result -p ExecMainCode -p ExecMainStatus -p ExecMainStartTimestamp -p ExecMainExitTimestamp); then
                prop() { awk -v k="$1" 'index($0,k "=")==1{print substr($0,length(k)+2); exit}' <<< "$meta"; }
                load=$(prop LoadState); active=$(prop ActiveState); type=$(prop Type); result=$(prop Result)
                code=$(prop ExecMainCode); status=$(prop ExecMainStatus); started=$(prop ExecMainStartTimestamp); last=$(prop ExecMainExitTimestamp)
                if [[ $load != loaded ]]; then item SKIP "Backup service $service" "LoadState=${load:-unknown}"
                elif [[ $active == activating || $active == deactivating || ( $active == active && $type != oneshot ) ]]; then item WARN "Backup service $service" 'Запуск/остановка в процессе; последний успех этим снимком не подтверждён'
                elif [[ $active == failed || ( -n $result && $result != success ) ]]; then item FAIL "Backup service $service" "ActiveState=$active; Result=${result:-unknown}; ExecMainStatus=${status:-unknown}"
                elif [[ $result == success && $code == 1 && $status == 0 ]] && [[ -n $last && $last != n/a && -n $started && $started != n/a ]] && epoch=$(date -d "$last" +%s 2>/dev/null) && start_epoch=$(date -d "$started" +%s 2>/dev/null) && ((epoch>0 && start_epoch>0 && epoch>=start_epoch)); then
                    item PASS "Backup service $service" "Result=success; exit=0; завершение $last"
                    backup_age 'Последнее успешное завершение backup' "$epoch" 'Успех по systemd, не доказательство выгрузки/восстановимости копии.'
                else item SKIP "Backup service $service" 'Завершённый успешный запуск не подтверждён (возможны reboot, сброс состояния или отсутствие запуска).'; fi
            else item SKIP "Backup service $service" 'Не удалось получить свойства systemd'; fi
        else item SKIP 'Backup service' 'Таймер не сообщил корректный Unit=.service'; fi
    fi
fi
# Не создаём маркер: только backup-процесс должен обновлять его после полного успеха.
if [[ -n $BACKUP_SUCCESS_FILE ]]; then
    if [[ -L $BACKUP_SUCCESS_FILE || ! -f $BACKUP_SUCCESS_FILE ]]; then item WARN 'Маркер успешного backup' 'Не найден обычный файл (symlink не допускается)'
    elif meta=$(run stat -c '%u %a %Y' -- "$BACKUP_SUCCESS_FILE"); then
        read -r owner mode epoch <<< "$meta"
        if [[ $owner != 0 || ! $mode =~ ^[0-7]{3,4}$ || ! $epoch =~ ^[0-9]+$ ]] || (( (8#$mode & 0022) != 0 || epoch<=0 )); then item WARN 'Маркер успешного backup' 'Ожидается root-owned файл без записи для группы/остальных и корректный mtime'
        else backup_age 'Маркер успешного backup' "$epoch" 'Доверие зависит от скрипта backup; маркер не доказывает восстановимость.'; fi
    else item SKIP 'Маркер успешного backup' 'Ошибка stat'; fi
fi

if [[ $PROFILE == myphotos && $SYSTEMD == 1 ]]; then
    if out=$(run systemctl list-unit-files 'myphotos*.timer' --no-legend --no-pager); then
        while read -r u rest; do [[ $u == *.timer && $u != "$BACKUP_TIMER" ]] || continue; item INFO 'Дополнительный MyPhotos timer' "$u: $(run systemctl is-active "$u" || :)"; done <<< "$out"
    else item SKIP 'Дополнительные MyPhotos timers'; fi
fi

section '08 / Итог аудита' 
line "  PASS: $PASS" "$GREEN"; line "  WARN: $WARN" "$YELLOW"; line "  FAIL: $FAIL" "$RED"; line "  SKIP: $SKIP" "$GRAY"; line "  INFO: $INFO" "$CYAN"
rc=0
if ((FAIL>0)); then rc=2; line '  Итог: выявлены нарушения выбранной политики или критические пороги.' "$RED"
elif ((WARN>0 || SKIP>0)); then rc=1; line '  Итог: требуется внимание или дополнительная проверка.' "$YELLOW"
else line '  Итог: выполненные проверки не обнаружили отклонений.' "$GREEN"; fi
line '  Не является гарантией безопасности, CVE-сканером или внешним порт-сканером.'
line "  Код завершения: $rc"
if ((REPORT)); then line "  Отчёт: $REPORT_PATH"; exec 3>&-; fi
((REPORT_ERROR==0)) || die 'ошибка записи отчёта; отчёт может быть неполным'
exit "$rc"
