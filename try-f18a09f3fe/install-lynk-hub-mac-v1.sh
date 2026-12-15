#!/bin/bash

set -o pipefail
umask 077

readonly PACKAGE=dev.varakin.lynkhub
readonly MIRROR=https://reports.lynkhub.ru:8443/dl
readonly RELEASES=https://api.github.com/repos/LynkhubApp/lynk-hub-releases/releases/latest
readonly TOOLS_VERSION=37.0.3
readonly TOOLS_SHA256=df21339b9371fef9b19264404338dc686f59a88a1dce634b963da344909001d6
readonly CACHE="$HOME/Library/Caches/LynkHubInstaller"

run_dir=
server_pid=
progress_pid=
adb_process=()
adb=
target=
bold=
heading=
success=
reset=
if [[ -t 1 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR+x}" ]]; then
    bold=$'\033[1m'
    heading=$'\033[1;34m'
    success=$'\033[1;32m'
    reset=$'\033[0m'
fi

stop_progress() {
    if [[ -n "$progress_pid" ]]; then
        kill "$progress_pid" 2>/dev/null || true
        wait "$progress_pid" 2>/dev/null || true
        progress_pid=
        printf '\r\033[K'
    fi
}

# Keep the operation in the foreground so its status and signal handling do not change.
with_progress() {
    local label="$1" status=0 started=$SECONDS
    shift
    if [[ -t 1 && "$TERM" != dumb ]]; then
        LC_ALL=C /usr/bin/perl -e '
            $| = 1;
            my ($label, $parent) = @ARGV;
            my $start = time;
            my @frames = ("|", "/", "-", "\\");
            my $frame = 0;
            while (getppid() == $parent) {
                printf "\r%s %s  %d с", $frames[$frame++ % 4], $label, time - $start;
                select undef, undef, undef, 0.2;
            }
        ' "$label" "$$" &
        progress_pid=$!
    else
        printf '%s…\n' "$label"
    fi
    "$@" || status=$?
    if [[ -n "$progress_pid" ]]; then
        stop_progress
        if (( status == 0 )); then
            printf '%s✓%s %s  %d с\n' "$success" "$reset" "$label" "$((SECONDS - started))"
        else
            printf '%s — не завершено\n' "$label"
        fi
    fi
    return "$status"
}

fail() {
    stop_progress
    printf '\nОшибка. %s\n' "$*" >&2
    exit 1
}

cleanup() {
    stop_progress
    if [[ -n "$server_pid" ]]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    if [[ -n "$run_dir" ]]; then
        /bin/rm -rf -- "$run_dir"
    fi
}

confirm() {
    local reply
    printf '\n%s%s%s [y/N] ' "$bold" "$1" "$reset"
    IFS= read -r reply || return 1
    case "$reply" in
        д|Д|да|Да|ДА|y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

valid_ip() {
    local ip="$1" a b c d
    [[ "$ip" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
    IFS=. read -r a b c d <<< "$ip"
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
    (( a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) ))
}

normalize_target() {
    local ip="${1%%:*}" port=5555
    [[ "$1" != *:* ]] || port="${1#*:}"
    valid_ip "$ip" || return 1
    [[ "$port" == 5555 || "$port" == 5556 ]] || return 1
    printf '%s:%s\n' "$ip" "$port"
}

download() {
    local -a options=(-q -fL --proto '=https' --proto-redir '=https'
        --connect-timeout 8 --max-time 120 --retry 1 --max-filesize "$3" --output "$2")
    if [[ -t 1 && "$TERM" != dumb && "$4" == progress ]]; then
        # curl measures the actual transfer. Keep diagnostics and redirect URLs out of the UI.
        /usr/bin/curl "${options[@]}" --progress-bar "$1" 2>&1 |
            LC_ALL=C /usr/bin/perl -e '
                $| = 1;
                local $/ = "\r";
                my $shown = 0;
                my $frames = 0;
                while (<STDIN>) {
                    if (/([0-9]+(?:\.[0-9]+)?)%\s*$/) {
                        my $pct = $1;
                        next if $pct > 100;
                        printf "\r[%-20s] %5.1f%%", "#" x int($pct / 5), $pct;
                        $shown = 1;
                    } elsif (/^[ #=O-]+\r$/ && /#/) {
                        printf "\r[%-20s]       ", (" " x ($frames++ % 18)) . "###";
                        $shown = 1;
                    }
                }
                print "\n" if $shown;
            '
    else
        /usr/bin/curl "${options[@]}" --silent "$1"
    fi
}

sha256() {
    LC_ALL=C /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{ print $1 }'
}

json() {
    /usr/bin/plutil -extract "$2" raw -o - -- "$1" 2>/dev/null
}

ensure_adb() {
    local installed_version
    adb="$(type -P adb)"
    if [[ -n "$adb" ]]; then
        installed_version="$("$adb" version 2>/dev/null |
            /usr/bin/awk '$1 == "Version" { sub(/-.*/, "", $2); print $2 }')"
        if [[ "$installed_version" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] &&
            (( 10#${BASH_REMATCH[1]} >= 37 )); then
            return
        fi
    fi
    adb="$CACHE/adb-$TOOLS_VERSION"
    if [[ -f "$adb" && ! -L "$adb" ]] && "$adb" version >/dev/null 2>&1; then
        return
    fi

    printf '\nСкачиваю необходимые инструменты Google…\n'
    local archive="$run_dir/platform-tools.zip" binary="$run_dir/adb"
    download "https://dl.google.com/android/repository/platform-tools_r${TOOLS_VERSION}-darwin.zip" \
        "$archive" 30000000 progress || fail 'Не удалось скачать инструменты Google. Проверьте подключение к интернету.'
    [[ "$(sha256 "$archive")" == "$TOOLS_SHA256" ]] || fail 'Не удалось проверить скачанные инструменты.'
    /usr/bin/unzip -p "$archive" platform-tools/adb > "$binary" ||
        fail 'Не удалось распаковать инструменты.'
    /bin/chmod 700 "$binary" && "$binary" version >/dev/null 2>&1 ||
        fail 'Скачанные инструменты не запускаются на этом Mac.'
    [[ ! -e "$adb" || ( -f "$adb" && ! -L "$adb" ) ]] || fail 'Не удалось сохранить инструменты.'
    /bin/mv -f -- "$binary" "$adb" || fail 'Не удалось сохранить инструменты.'
}

discover_targets() {
    local iface ip mask
    iface="$(LC_ALL=C /usr/sbin/networksetup -listallhardwareports |
        /usr/bin/awk '/^Hardware Port: (Wi-Fi|AirPort)$/ { getline; print $2; exit }')"
    if [[ -n "$iface" ]]; then ip="$(/usr/sbin/ipconfig getifaddr "$iface" 2>/dev/null)"; fi
    if ! valid_ip "$ip"; then
        iface="$(/sbin/route -n get default 2>/dev/null | /usr/bin/awk '/interface:/ { print $2; exit }')"
        [[ "$iface" =~ ^en[0-9]+$ ]] || return
        ip="$(/usr/sbin/ipconfig getifaddr "$iface" 2>/dev/null)"
        valid_ip "$ip" || return
    fi
    mask="$(/sbin/ifconfig "$iface" | /usr/bin/awk -v ip="$ip" '$1=="inet" && $2==ip {print $4; exit}')"
    [[ "$mask" =~ ^0x[0-9a-f]{8}$ ]] || return

    # Probe the directly attached private network, bounded to at most one /24.
    # An ADB greeting can be recognized without creating an authorization prompt.
    LC_ALL=C /usr/bin/perl - "$ip" "$mask" <<'PERL' | /usr/bin/sort -ut: -k1,1 -k2,2n
use strict;
use warnings;
use Socket qw(inet_aton inet_ntoa);
use IO::Socket::INET;

my ($address, $netmask) = @ARGV;
my $ip = unpack('N', inet_aton($address));
my $mask = hex($netmask) | 0xffffff00;
my $network = $ip & $mask;
my $broadcast = $network | (0xffffffff ^ $mask);
my $banner = "host::\0";
my $hello = pack('V6', 0x4e584e43, 0x01000000, 4096, length($banner),
    unpack('%32C*', $banner), 0x4e584e43 ^ 0xffffffff) . $banner;
my @workers;

for my $slot (0 .. 31) {
    my $pid = fork();
    next if !defined $pid;
    if ($pid) {
        push @workers, $pid;
        next;
    }
    for (my $candidate = $network + 1 + $slot; $candidate < $broadcast; $candidate += 32) {
        next if $candidate == $ip;
        my $host = inet_ntoa(pack('N', $candidate));
        for my $port (5555, 5556) {
            my $is_adb = eval {
                local $SIG{ALRM} = sub { die "timeout\n" };
                alarm 1;
                my $socket = IO::Socket::INET->new(PeerAddr => $host, PeerPort => $port,
                    Proto => 'tcp', Timeout => 1);
                my $header = '';
                $socket && syswrite($socket, $hello) == length($hello)
                    && read($socket, $header, 4) == 4 && $header =~ /^(?:CNXN|AUTH|STLS)$/;
            };
            alarm 0;
            if ($is_adb) {
                print "$host:$port\n";
                last;
            }
        }
    }
    exit 0;
}
waitpid($_, 0) for @workers;
PERL
}

prompt_for_target() {
    local input
    printf '\n%sВведите IP-адрес экрана машины%s\n' "$bold" "$reset"
    printf 'Порт подберётся автоматически. Enter без адреса — отмена.\n'
    while true; do
        printf '> '
        IFS=$' \t\r' read -r input || return 1
        [[ -n "$input" ]] || return 1
        if target="$(normalize_target "$input")"; then
            return 0
        fi
        printf 'Проверьте адрес и введите его ещё раз. Например, 192.168.1.25\n'
    done
}

collect_targets() {
    local candidate
    while IFS= read -r candidate; do
        [[ -n "$candidate" ]] && candidates+=("$candidate")
    done < <(discover_targets)
    return 0
}

choose_target() {
    local selection
    local -a candidates=()
    if [[ -n "$1" ]]; then
        if target="$(normalize_target "$1")"; then
            return 0
        fi
        printf '\nВ команде указан некорректный адрес.\n'
        prompt_for_target
        return
    fi
    with_progress 'Поиск экрана машины' collect_targets

    case "${#candidates[@]}" in
        0) printf 'Экран машины не найден. Проверьте, что Mac и экран подключены к одной сети.\n' ;;
        1) target="${candidates[0]}"; return ;;
        *)
            printf 'Найдено несколько экранов. Выберите водительский.\n'
            for selection in "${!candidates[@]}"; do
                printf '  %s. %s\n' "$((selection + 1))" "${candidates[$selection]}"
            done
            printf 'Номер нужного устройства или Enter для ввода IP. '
            IFS= read -r selection || return 1
            if [[ "$selection" =~ ^[1-9][0-9]{0,2}$ ]] && (( selection <= ${#candidates[@]} )); then
                target="${candidates[$((selection - 1))]}"
                return
            fi
            [[ -z "$selection" ]] || fail 'Нет устройства с таким номером. Запустите команду снова.'
            ;;
    esac
    prompt_for_target
}

adb_command() {
    local seconds="$1"
    shift
    kill -0 "$server_pid" 2>/dev/null || return 1
    LC_ALL=C /usr/bin/perl -e 'alarm shift; exec @ARGV or die "exec: $!"' \
        "$seconds" "${adb_process[@]}" "$@"
}

device() {
    local seconds="$1"
    shift
    adb_command "$seconds" -s "$target" "$@"
}

start_adb() {
    # Keep keys, transports and the server socket separate from the user's ADB.
    local socket="$run_dir/s" adb_state="$run_dir/adb-state" attempt
    /bin/mkdir -m 700 "$adb_state" ||
        fail 'Не удалось подготовить подключение к экрану машины.'
    # The child process gets its own home because ADB stores its key in .android there.
    adb_process=(/usr/bin/env -i "HOME=$adb_state" "TMPDIR=$run_dir"
        "ANDROID_ADB_LOG_PATH=$run_dir/adb-client.log" "ADB_SERVER_SOCKET=localfilesystem:$socket"
        ADB_USB=0 ADB_EMU=0 ADB_MDNS_AUTO_CONNECT=0 LC_ALL=C "$adb")
    "${adb_process[@]}" -L "localfilesystem:$socket" --one-device lynkhub-network-only server nodaemon \
        > "$run_dir/adb.log" 2>&1 &
    server_pid=$!
    for ((attempt=0; attempt<50; attempt++)); do
        [[ -S "$socket" ]] && return
        kill -0 "$server_pid" 2>/dev/null || break
        /bin/sleep 0.1
    done
    fail 'Не удалось запустить инструмент подключения.'
}

adb_connection_pending() {
    [[ "$1" == 'connected to '* || "$1" == 'already connected to '* ||
        "$1" == 'failed to authenticate to '* ]]
}

wait_for_screen() {
    adb_command 45 -s "$target" wait-for-device >/dev/null 2>&1
}

connect_target() {
    local result ip
    printf '\nПодключаюсь к экрану машины (%s).\n' "$target"
    printf 'Если появится запрос на экране машины, нажмите «Разрешить».\n'
    result="$(adb_command 12 connect "$target" 2>&1)"
    if ! adb_connection_pending "$result" && [[ "$target" == *:5555 ]]; then
        ip="${target%:*}"
        target="$ip:5556"
        result="$(adb_command 12 connect "$target" 2>&1)"
    fi
    if ! adb_connection_pending "$result"; then
        printf '\nНе удалось подключиться к экрану машины.\n'
        printf 'Проверьте, что Mac и экран в одной сети, а на экране включена отладка по сети.\n'
        return 1
    fi
    if ! with_progress 'Подключение к экрану' wait_for_screen; then
        adb_command 5 disconnect "$target" >/dev/null 2>&1 || true
        printf '\nЭкран машины не подтвердил подключение.\n'
        printf 'При повторной попытке нажмите «Разрешить», если экран покажет запрос.\n'
        return 1
    fi
}

connect_with_retry() {
    local requested="$target" choice
    until connect_target; do
        target="$requested"
        printf '\n%sЧто дальше?%s\n' "$bold" "$reset"
        printf '  1. Попробовать снова (%s)\n' "${requested%:*}"
        printf '  2. Ввести другой IP-адрес\n'
        printf '  0. Выйти\n'
        while true; do
            printf '> '
            IFS=$' \t\r' read -r choice || return 1
            case "$choice" in
                1) break ;;
                2)
                    prompt_for_target || return 1
                    requested="$target"
                    break
                    ;;
                0|'') return 1 ;;
                *) printf 'Введите 1, 2 или 0.\n' ;;
            esac
        done
    done
    return 0
}

validate_release() {
    [[ "$release_code" =~ ^[1-9][0-9]{0,8}$ && "$release_sha" =~ ^[a-f0-9]{64}$ &&
        "$release_name" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]]
}

load_release() {
    local meta="$run_dir/release.json" name index body
    if download "$MIRROR/latest.json" "$meta" 1048576 2>/dev/null; then
        release_name="$(json "$meta" hub.versionName)"
        release_code="$(json "$meta" hub.versionCode)"
        release_sha="$(json "$meta" hub.sha256)"
        release_url="$(json "$meta" hub.url)"
        if [[ "$release_url" == "$MIRROR/LynkHub.apk" ]] && validate_release; then
            return
        fi
    fi

    download "$RELEASES" "$meta" 2097152 2>/dev/null ||
        fail 'Не удалось получить сведения об официальном релизе Lynk Hub.'
    name="$(json "$meta" tag_name)"
    release_name="${name#v}"
    body="$(json "$meta" body)"
    release_code="$(printf '%s\n' "$body" | /usr/bin/awk 'NR==1 && $1=="versionCode:" { print $2 }')"
    for ((index=0; index<64; index++)); do
        name="$(json "$meta" "assets.$index.name")" || break
        [[ "$name" == LynkHub.apk ]] || continue
        release_url="$(json "$meta" "assets.$index.browser_download_url")"
        release_sha="$(json "$meta" "assets.$index.digest")"
        release_sha="${release_sha#sha256:}"
        [[ "$release_url" == "https://github.com/LynkhubApp/lynk-hub-releases/releases/download/v$release_name/LynkHub.apk" ]] &&
            validate_release || fail 'В официальном релизе нет корректной контрольной суммы APK.'
        return 0
    done
    fail 'В официальном релизе нет файла LynkHub.apk.'
}

prepare_files() {
    ensure_adb
    with_progress 'Поиск актуальной версии' load_release
    printf '\nСкачиваю Lynk Hub %s…\n' "$release_name"
    download "$release_url" "$run_dir/LynkHub.apk" 150000000 progress ||
        fail 'Не удалось скачать Lynk Hub. Подключите Mac к интернету и повторите запуск.'
    [[ "$(sha256 "$run_dir/LynkHub.apk")" == "$release_sha" ]] ||
        fail 'Файл Lynk Hub не прошёл проверку. Установка отменена.'
    printf '\n%sВсё скачано. Интернет больше не нужен.%s\n' "$success" "$reset"
}

wait_for_wifi() {
    local reply
    printf 'Подключите Mac и экран машины к одной сети Wi-Fi.\n'
    printf 'Если хотите использовать точку доступа машины, подключите Mac к ней сейчас.\n'
    printf '%sКогда оба устройства будут в одной сети, нажмите Enter.%s Для отмены введите 0.\n' "$bold" "$reset"
    IFS= read -r reply && [[ "$reply" != 0 ]]
}

active_user() {
    device 10 shell am get-current-user | /usr/bin/tr -d '\r'
}

select_profile() {
    local reply
    while true; do
        profile="$(active_user)" || fail 'Не удалось определить активный профиль на экране машины.'
        [[ "$profile" == 0 ]] || break
        printf '\nОткройте свой водительский профиль на экране машины и дождитесь загрузки.\n'
        printf '%sНажмите Enter, чтобы проверить снова.%s Для отмены введите 0.\n' "$bold" "$reset"
        IFS= read -r reply && [[ "$reply" != 0 ]] || return 1
    done
    [[ "$profile" =~ ^[1-9][0-9]{0,5}$ ]] || fail 'Не удалось определить активный профиль на экране машины.'
}

check_profile() {
    local active
    active="$(active_user)" && [[ "$active" == "$profile" && "$active" != 0 ]] ||
        fail 'Не удалось подтвердить прежний профиль. Откройте свой профиль на экране машины и повторите запуск.'
}

installed_path() {
    device 10 shell pm path --user "$profile" "$PACKAGE" |
        /usr/bin/tr -d '\r' | /usr/bin/sed -n 's/^package://p'
}

read_version() {
    local info
    info="$(device 15 shell dumpsys package "$PACKAGE" | /usr/bin/tr -d '\r')" ||
        fail 'Не удалось проверить установленную версию Lynk Hub.'
    current="$(/usr/bin/awk '/^[[:space:]]*versionCode=/ {split($1,v,"="); print v[2]; exit}' <<< "$info")"
    current_name="$(/usr/bin/awk '/^[[:space:]]*versionName=/ {sub(/^[[:space:]]*versionName=/,""); print; exit}' <<< "$info")"
    if [[ -z "$current" ]]; then
        [[ -z "$info" || "$info" == *'Unable to find package'* || "$info" == *'Unknown package'* ]] ||
            fail 'Не удалось прочитать номер установленной версии Lynk Hub.'
        return 0
    fi
    [[ "$current" =~ ^[1-9][0-9]{0,8}$ ]] || fail 'Не удалось прочитать номер установленной версии Lynk Hub.'
    [[ "$current_name" =~ ^[0-9][a-zA-Z0-9._+-]{0,63}$ ]] || current_name=
}

verify_installation() {
    local path
    read_version
    [[ "$current" == "$release_code" ]] || return 1
    path="$(installed_path)" || return 1
    [[ "$path" =~ ^/[A-Za-z0-9._/=~+-]+\.apk$ ]] || return 1
    device 90 pull "$path" "$run_dir/installed.apk" >/dev/null 2>&1 || return 1
    [[ "$(sha256 "$run_dir/installed.apk")" == "$release_sha" ]]
}

permission_allowed() {
    device 10 shell appops get --user "$profile" "$PACKAGE" "$1" 2>/dev/null |
        /usr/bin/grep -E "^[[:space:]]*$1:[[:space:]]*allow([;[:space:]]|$)" >/dev/null
}

configure_permissions() {
    local op label
    for op in SYSTEM_ALERT_WINDOW GET_USAGE_STATS; do
        permission_allowed "$op" && continue
        check_profile
        device 10 shell appops set --user "$profile" "$PACKAGE" "$op" allow >/dev/null 2>&1 || true
        if ! permission_allowed "$op"; then
            case "$op" in
                SYSTEM_ALERT_WINDOW) label='Отображение поверх других приложений' ;;
                GET_USAGE_STATS) label='Доступ к статистике использования' ;;
            esac
            missing_permissions+=("$label")
        fi
    done
    (( ${#missing_permissions[@]} == 0 ))
}

check_permissions() {
    local -a missing_permissions=()
    if ! with_progress "$1" configure_permissions; then
        printf 'Не удалось подтвердить разрешение «%s».\n' "${missing_permissions[@]}"
        printf 'Проверьте эти разрешения для Lynk Hub в настройках приложений на экране машины.\n'
    fi
}

install_failure() {
    case "$1" in
        *INSTALL_FAILED_UPDATE_INCOMPATIBLE*|*INSTALL_PARSE_FAILED_INCONSISTENT_CERTIFICATES*|*'signatures do not match'*)
            fail 'Подпись установленного Lynk Hub отличается от официальной. Обновить его поверх текущей версии нельзя. Приложение и его данные сохранены. Обратитесь в поддержку Lynk Hub.' ;;
        *) fail 'Экран машины не подтвердил установку Lynk Hub. Проверьте соединение и повторите попытку.' ;;
    esac
}

transfer_and_install() {
    output="$(device 180 install --user "$profile" -r "$run_dir/LynkHub.apk" 2>&1)" || return 1
    [[ "$output" == *Success* ]]
}

launch_hub() {
    device 15 shell am start --user "$profile" -n "$PACKAGE/.MainActivity" > "$run_dir/launch.log" 2>&1 &&
        /usr/bin/grep -q '^Starting: Intent' "$run_dir/launch.log" &&
        ! /usr/bin/grep -q '^Error' "$run_dir/launch.log"
}

install_release() {
    local model role current current_name output question packages
    model="$(device 10 shell getprop ro.product.model | /usr/bin/tr -d '\r')" || fail 'Не удалось определить модель экрана машины.'
    role="$(device 10 shell getprop ro.vendor.dhu | /usr/bin/tr -d '\r')" || fail 'Не удалось определить роль экрана.'
    [[ "$model" == L946 && "$role" == 1 ]] || fail 'Выберите водительский экран L946.'
    select_profile || { printf 'Установка отменена.\n'; return; }
    read_version
    printf '\n%sПроверьте экран перед установкой%s\n' "$heading" "$reset"
    printf 'Экран машины    %s (%s)\n' "$model" "$target"
    # Package versions are device-wide, but each driver has a separate installation state.
    packages="$(device 10 shell pm list packages --user "$profile" "$PACKAGE" | /usr/bin/tr -d '\r')" ||
        fail 'Не удалось проверить наличие Lynk Hub на экране машины.'
    if /usr/bin/grep -Fxq "package:$PACKAGE" <<< "$packages"; then
        [[ -n "$current" ]] || fail 'Не удалось определить версию Lynk Hub на экране машины.'
        if [[ -n "$current_name" ]]; then
            printf 'Установлено     Lynk Hub %s (%s)\n' "$current_name" "$current"
        else
            printf 'Установлено     Lynk Hub, сборка %s\n' "$current"
        fi
        question='Обновить Lynk Hub на этом экране?'
    else
        printf 'На этом экране Lynk Hub пока не установлен.\n'
        question='Установить Lynk Hub на этот экран?'
    fi
    printf 'Доступно        Lynk Hub %s (%s)\n' "$release_name" "$release_code"
    if [[ -n "$current" ]] && (( current > release_code )); then
        printf '\nНа экране машины уже есть более новая версия Lynk Hub. Она сохранена.\n'
        return
    fi
    if [[ "$current" == "$release_code" ]] && with_progress 'Проверка установленного приложения' verify_installation; then
        printf '\n%sLynk Hub %s (%s) уже установлен.%s\n' "$success" "$release_name" "$release_code" "$reset"
        if ! permission_allowed SYSTEM_ALERT_WINDOW || ! permission_allowed GET_USAGE_STATS; then
            confirm 'Разрешить Lynk Hub показ поверх окон и доступ к статистике использования?' ||
                { printf 'Разрешения не изменены.\n'; return; }
            check_permissions 'Настройка разрешений'
        fi
        return
    fi
    printf '\nПосле установки попробую разрешить Lynk Hub показ поверх окон и доступ к статистике использования.\n'
    confirm "$question" || { printf 'Установка отменена.\n'; return; }
    check_profile
    [[ "$(sha256 "$run_dir/LynkHub.apk")" == "$release_sha" ]] || fail 'Файл Lynk Hub изменился. Установка отменена.'
    printf '\n%sУстановка Lynk Hub%s\n' "$heading" "$reset"
    with_progress '1/4  Передача и установка' transfer_and_install || install_failure "$output"
    check_profile
    with_progress '2/4  Проверка версии и файла' verify_installation ||
        fail 'Не удалось подтвердить версию или контрольную сумму Lynk Hub на экране машины.'
    check_permissions '3/4  Настройка разрешений'
    check_profile
    if with_progress '4/4  Запуск Lynk Hub' launch_hub; then
        printf '\n%sLynk Hub %s (%s) установлен и запущен.%s\n' "$success" "$release_name" "$release_code" "$reset"
    else
        printf '\n%sLynk Hub %s (%s) установлен.%s\nОткройте его на экране машины.\n' "$success" "$release_name" "$release_code" "$reset"
    fi
}

main() {
    local mac ip="${1:-}"
    local release_name release_code release_sha release_url profile
    if [[ "$ip" == --help || "$ip" == -h ]]; then
        printf 'Использование: %s [IPv4[:порт]]\n' "${0##*/}"
        return
    fi
    (( $# <= 1 )) || fail 'Допустим один аргумент: локальный IP-адрес экрана машины.'
    mac="$(/usr/bin/sw_vers -productVersion 2>/dev/null)" || fail 'Нужен Mac с macOS 14 или новее.'
    [[ "${mac%%.*}" =~ ^[0-9]+$ ]] && (( ${mac%%.*} >= 14 )) || fail 'Нужна macOS 14 Sonoma или новее.'
    [[ "$EUID" != 0 ]] || fail 'Запустите команду из обычного Терминала без sudo.'
    [[ -t 0 ]] || fail 'Запустите команду в Терминале, где можно ответить на вопросы.'
    printf '\n%sУстановка Lynk Hub с Mac%s\n\n' "$heading" "$reset"
    printf '• Сначала скачаю Lynk Hub и при необходимости инструменты Google.\n'
    printf '  Не отключайте Mac от интернета до окончания загрузки.\n'
    printf '  Папка для файлов — ~/%s\n' "${CACHE#"$HOME"/}"
    if [[ -n "$ip" ]]; then
        printf '• Подключусь к экрану машины по указанному адресу.\n'
    else
        printf '• Поищу экран машины в локальной сети.\n'
    fi
    printf '• Покажу экран и версии Lynk Hub. Перед установкой спрошу разрешение.\n'
    confirm 'Продолжить?' || { printf 'Запуск отменен.\n'; return; }

    [[ ! -L "$CACHE" ]] && /bin/mkdir -p -- "$CACHE" || fail 'Не удалось создать папку установщика.'
    run_dir="$(/usr/bin/mktemp -d "$CACHE/run.XXXXXXXX")" || fail 'Не удалось создать рабочую папку.'
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    prepare_files
    wait_for_wifi || { printf 'Запуск отменён.\n'; return; }
    choose_target "$ip" || { printf 'Запуск отменен.\n'; return; }
    start_adb
    connect_with_retry || { printf '\nПодключение отменено.\n'; return; }
    install_release
}

main "$@"
