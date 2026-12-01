#!/bin/bash
# Helpers for the on-device scenarios in matrix.sh. Everything goes through
# adb against one explicit device, so a connected phone is never touched by
# accident. Needs a debug build (run-as, files/debug_request.txt).
#
# Nothing waits longer than it has to: what can be asked is asked until it is true, and on
# an emulator the clock moves instead of a test waiting for the time to pass.

export MSYS_NO_PATHCONV=1
ADB="${ADB:-$LOCALAPPDATA/Android/Sdk/platform-tools/adb.exe}"
SERIAL="${SERIAL:-emulator-5554}"
PKG="${PKG:-com.fidderr.alarmfree}"
# The Play app. A run on a test id (the build with APP_ID_SUFFIX, see build.sh) has it on the same device, and no command may name it.
REAL_PKG=com.fidderr.alarmfree # lint-ok: the one place the real id is spelled out, to refuse it
# What the app calls the files it saves to Downloads: alarmfree-rings.txt, or alarmfree.dev-rings.txt in the test build.
FILE_PREFIX="alarmfree${PKG#"$REAL_PKG"}"
ACTIVITY=android.app.NativeActivity
OUT="${OUT:-devtest-out}"
mkdir -p "$OUT"
# Sabotage mode (CHAOS=1): touches dropped and steps delayed on purpose. Nothing happens without it.
_here=${BASH_SOURCE[0]%/*}
[ "$_here" != "${BASH_SOURCE[0]}" ] || _here=.
# shellcheck disable=SC1091
. "$_here/chaos.sh"
# The request and answer files of the debug channel (ui, action).
# shellcheck disable=SC1091
. "$_here/channel.sh"
# The state of the device before each scenario, and the watchdog around it (run_unit in the runner of matrix.sh).
# shellcheck disable=SC1091
. "$_here/baseline.sh"
# Android's own screens: the reads of the device, and the rule for acting there (a wait on a named state, act once, confirm).
# shellcheck disable=SC1091
. "$_here/system.sh"
# The snapshot of the screen and the device at the first FAIL of a scenario (and at an INFRA).
# shellcheck disable=SC1091
. "$_here/evidence.sh"

# Seconds from setting up an alarm until it rings: long enough to arm it and kill the app.
LEAD="${LEAD:-6}"

# One run per device. A run that was stopped can live on, as Windows does not show bash's
# children, and it then drives the device next to the new run, which looks like the app
# failing. The newest run owns the device, and an older one ends at its next step.
OWNER_FILE="${TMPDIR:-/tmp}/af_devtest_owner_$SERIAL"
claim_device() {
    RUN_ID="$$.$RANDOM$RANDOM"
    export RUN_ID
    echo "$RUN_ID" > "$OWNER_FILE"
    rm -f "$DEAD_FILE"
}
still_ours() {
    local owner=""
    [ -n "${RUN_ID:-}" ] || return 0
    read -r owner < "$OWNER_FILE" 2> /dev/null
    [ "$owner" = "$RUN_ID" ]
}
# From a subshell too: `$$` is the script itself.
give_way() {
    echo "STOP  another run took over $SERIAL: this one ends" >&2
    kill "$$" 2> /dev/null
    exit 3
}

# A command that names the real app while the run is on another id: refused before it reaches the device (exit 126).
real_app_named() {
    local re=${REAL_PKG//./\.}'($|[^.[:alnum:]_])'
    [ "$PKG" != "$REAL_PKG" ] && [[ $* =~ $re ]]
}
refuse_real_app() {
    echo "STOP  refused, it names the real app $REAL_PKG while the run is on $PKG: $*" >&2
    return 126
}
# Who installed $1 according to the package manager: nothing for an app that is not there or has no installer. Exact package, not a prefix.
installer_of() { # package
    local line
    line=$(adb_ shell pm list packages -i "$1" | tr -d '' | grep -E "^package:${1//./\.}[[:space:]]") || return 0
    line=${line##*installer=}
    echo "${line%%[[:space:]]*}"
}
# A run on the real id while the device has the Google Play install: the suite clears and force-stops its app, so it ends here.
refuse_play_install() {
    [ "$PKG" = "$REAL_PKG" ] || return 0
    local by
    by=$(installer_of "$PKG")
    [ "$by" = com.android.vending ] || return 0
    echo "STOP  $PKG on this device comes from Google Play: the suite clears it and force-stops it. Install the test build (APP_ID_SUFFIX=.dev ./build.sh) and run with PKG=$PKG.dev"
    return 1
}
# The package name inside an APK (nothing when it cannot be read: aapt2 of the newest build-tools).
apk_package() { # apk
    local aapt
    aapt=$(ls "${ANDROID_HOME:-$LOCALAPPDATA/Android/Sdk}"/build-tools/*/aapt2* 2> /dev/null | sort -V | tail -1)
    [ -n "$aapt" ] || return 0
    "$aapt" dump packagename "$1" 2> /dev/null | tr -d ''
}
# Nothing may hang a run: an unresponsive device fails instead of waiting forever.
adb_() {
    still_ours || give_way
    [ -z "${COMMAND_LOG:-}" ] || printf '%s adb %s\n' "$(date +%T)" "$*" >> "$COMMAND_LOG"
    ! real_app_named "$@" || { refuse_real_app "$@"; return 126; }
    device_is_dead && return 124
    # While a unit runs on a GitHub machine, what adb says about a lost connection is kept (link_stderr, baseline.sh).
    if [ -n "${LINK_PID:-}" ]; then
        timeout 120 "$ADB" -s "$SERIAL" "$@" 2> >(link_stderr)
    else
        timeout 120 "$ADB" -s "$SERIAL" "$@"
    fi
}
device_ok() { [ "$(timeout 20 "$ADB" -s "$SERIAL" shell echo ok | tr -d '\r')" = ok ]; }
# The app's files are device-encrypted (direct_boot in sentinel.toml), and run-as
# starts in the credential-encrypted directory.
DATA="/data/user_de/0/$PKG"

# A device that does not answer at all (run 45231328491, msd29, s26: the guest stopped answering adb after the screen was off and the clock
# jumped; every call then took its whole timeout, 90 to 120 s, and the scenario's loops went on for 90 minutes until the job was cancelled).
# When the shell of the device does not answer within ASK_TIMEOUT and a plain `adb shell echo ok` does not either, the flag file says so:
# every call after it fails at once (124, no output) until the shells are opened again (open_shells: after a restart, after the link is
# back), so the scenario ends in seconds and the watchdog turns the unit into INFRA and a rerun on a restarted device.
DEAD_FILE="${DEAD_FILE:-${TMPDIR:-/tmp}/af_devtest_dead_$SERIAL}"
device_is_dead() { [ -e "$DEAD_FILE" ]; }
device_dead_check() { # after a shell that did not answer
    device_is_dead && return 0
    [ "$(timeout "${DEAD_PROBE_S:-20}" "$ADB" -s "$SERIAL" shell echo ok 2> /dev/null | tr -d '')" = ok ] && return 1
    : > "$DEAD_FILE"
    echo "NOTE  ${CURRENT:-?}  the device does not answer (the shell did not in ${ASK_TIMEOUT:-90} s and neither does adb): every call fails at once from here" >&2
    return 0
}

# Two shells on the device that stay open, one as adb and one as the app. Starting adb for
# every call took 110 ms, a call in an open shell takes 30, and a scenario makes hundreds. Open
# them from the script itself, not from a subshell: what a subshell opens goes with it.
open_shells() {
    rm -f "$DEAD_FILE"
    { coproc DEV_SH { "$ADB" -s "$SERIAL" shell -T sh 2>&1; }; } 2> /dev/null
    exec 5>&"${DEV_SH[1]}" 6<&"${DEV_SH[0]}"
    DEV_PID=$DEV_SH_PID
    open_app_shell
}
# The one as the app. It does not start on a phone that restarted and is still locked: once
# more after the unlock, or everything that asks the app or its page goes the slow way, which
# cannot carry a script.
open_app_shell() {
    { coproc APP_SH { "$ADB" -s "$SERIAL" shell -T "run-as $PKG sh" 2>&1; }; } 2> /dev/null
    exec 7>&"${APP_SH[1]}" 8<&"${APP_SH[0]}"
    APP_PID=$APP_SH_PID
}
DEV_PID=""
APP_PID=""
shells_open() { kill -0 "$DEV_PID" 2> /dev/null && kill -0 "$APP_PID" 2> /dev/null; }

# A command in an open shell. Its output whole, and only then: a reader that stops early must
# not leave the rest in the way of the next answer. Returns what the command returned.
ask() { # pid in out command
    local pid=$1 line text="" rest
    still_ours || give_way
    [ -z "${COMMAND_LOG:-}" ] || printf '%s ask %s\n' "$(date +%T)" "$4" >> "$COMMAND_LOG"
    ! real_app_named "$4" || { refuse_real_app "$4"; return 126; }
    device_is_dead && return 124
    printf '{ %s\n} < /dev/null 2>&1; echo "__DONE__$?"\n' "$4" >&"$2"
    while :; do
        if ! IFS= read -r -t "${ASK_TIMEOUT:-90}" line <&"$3"; then
            echo "NOTE  no answer from the device shell to: ${4:0:160}" >&2
            kill "$pid" 2> /dev/null
            device_dead_check
            return 124
        fi
        line=${line%$'\r'}
        case "$line" in
            *__DONE__*)
                rest=${line%__DONE__*}
                [ -z "$rest" ] || text="$text$rest"$'\n'
                printf '%s' "$text"
                return "${line##*__DONE__}"
                ;;
        esac
        text="$text$line"$'\n'
    done
}

# As adb. What gives pages of output goes the old way: reading it line by line is slow. Filter
# it on the device to have it both ways, like sound_on.
# On a real phone an `input` command goes only to AlarmFree, its keyboard or its permission dialogs: when anything else
# (the launcher, the shade, a picker) has the focus the command is refused and logged, so a touch never lands on the
# owner's own screens. Not on an emulator.
GUARD_LOG="${GUARD_LOG:-/tmp/af_guard.log}"
guard_input() {
    local f="" k=0
    while [ -z "$f" ] && [ $k -lt 6 ]; do
        f=$(timeout 8 "$ADB" -s "$SERIAL" shell dumpsys window 2> /dev/null | grep mCurrentFocus | grep -v '=null' | head -1)
        [ -n "$f" ] || sleep 0.2
        k=$((k + 1))
    done
    guard_allows "$f" "$@" && return 0
    echo "$(date +%T) REFUSED [$f] $*" >> "$GUARD_LOG"
    return 1
}
# The decision: $1 is the focus line, the rest the command. Only a Back key goes to a page of Settings that the app opened
# (App info of the app, a permission page): it cannot move anything on the owner's screens, and without it the app's
# window never gets the keys back (s53 on the OnePlus, Android 17).
guard_allows() {
    local f=$1
    shift
    echo "$f" | grep -Eq "${PKG//./\.}([/} ]|\$)|nputMethod|inputmethod|permissioncontroller|packageinstaller|RequestIgnoreBatteryOptimizations" && return 0
    [ "$*" = "input keyevent KEYCODE_BACK" ] && echo "$f" | grep -Eq 'u0 com\.android\.settings/' && return 0 # lint-ok: the text of the command compared with, not an input
    return 1
}
# Every BACK the script sends, with who sent it: the app's trace has a "back key" line for each one that reached it, so a BACK
# without that line went to something else (the keyboard), and a "back key" line without a BACK here came from elsewhere.
key_record() {
    [ -n "${CURRENT:-}" ] || return 0
    echo "+$((SECONDS - ${SCENARIO_START:-0}))s $(date +%T.%N | cut -c1-12) BACK from ${FUNCNAME[2]:-?} <- ${FUNCNAME[3]:-?} (line ${BASH_LINENO[3]:-?})" >> "$OUT/$CURRENT.keys.txt"
}
dev() {
    ! real_app_named "$@" || { refuse_real_app "$@"; return 126; }
    case "$*" in "input keyevent KEYCODE_BACK"*) key_record ;; esac # lint-ok: the text of the command compared with, not an input
    [ -z "$CHAOS_ON" ] || chaos_touch "$@" || return 0
    case "$SERIAL:$*" in emulator-*) ;; *"input "*) guard_input "$@" || return 1 ;; esac
    case "$1" in
        dumpsys | cat | uiautomator) adb_ shell "$@" | tr -d '\r' ;;
        *)
            if kill -0 "$DEV_PID" 2> /dev/null; then
                ask "$DEV_PID" 5 6 "$*"
            else
                adb_ shell "$@" | tr -d '\r'
                return "${PIPESTATUS[0]}"
            fi
            ;;
    esac
}
# As the app, in its files.
as_app() {
    if kill -0 "$APP_PID" 2> /dev/null; then
        ask "$APP_PID" 7 8 "( cd $DATA && $* )"
    else
        adb_ shell "run-as $PKG sh -c 'cd $DATA && $*'" | tr -d '\r'
        return "${PIPESTATUS[0]}"
    fi
}
# A phone has no sqlite3: PHONE_SQLITE names a tool pushed to it for this. It has to run
# from the app's own files, and clearing the app takes it along.
sql() {
    local tool=sqlite3 query
    if [ -n "${PHONE_SQLITE:-}" ]; then
        tool=$DATA/af_sqlite3
        as_app "test -x $tool || { cp $PHONE_SQLITE $tool; chmod 700 $tool; }" > /dev/null
    fi
    query=$(cat)
    as_app "print -r -- '${query//\'/\'\\\'\'}' | $tool $DATA/files/alarmfree.db"
}

# Run a check again until it holds, for at most `$1` seconds.
wait_for() {
    local secs=$1 end now
    shift
    # N seconds really pass: SECONDS counts whole seconds, so a limit made from it ends up to a second early.
    if [ -n "${EPOCHREALTIME:-}" ]; then
        now=${EPOCHREALTIME/[.,]/}
        end=$((now + secs * 1000000))
        until "$@"; do
            now=${EPOCHREALTIME/[.,]/}
            [ "$now" -ge "$end" ] && return 1
            sleep 0.1
        done
    else
        end=$((SECONDS + secs + 1))
        until "$@"; do
            [ "$SECONDS" -ge "$end" ] && return 1
            sleep 0.1
        done
    fi
}

main_pid() { dev pidof "$PKG"; }
sentinel_pid() { dev pidof "$PKG:sentinel"; }
# Android 12 does not let run-as kill the app, and says so only in the log. An emulator can do
# it as root.
#
# Robustness: both the kill and the "is it gone yet?" poll use their own short, timeout-bounded
# adb shells, never the long-lived DEV coprocess. A loaded emulator can stall that coprocess for
# up to ASK_TIMEOUT (90 s); when that happened mid-kill the old code dropped the signal and then
# misread the stalled shell as "process still alive", failing the scenario inside a 6 s budget it
# could not even reach ("could not kill process N"). A fresh shell per attempt cannot be poisoned
# that way, and the kill is re-sent every poll so a single dropped signal is simply resent.
kill_pids() {
    local budget=$((SECONDS + ${KILL_BUDGET:-25})) p
    for p in $*; do
        [ -n "$p" ] || continue
        while :; do
            kill_pid_once "$p"
            pid_gone "$p" && break
            [ "$SECONDS" -ge "$budget" ] && { fail "could not kill process $p"; return 1; }
            sleep 0.3
        done
    done
    true
}
# One kill signal through a fresh, timeout-bounded shell: root on an emulator, run-as on a phone.
# Idempotent, so it is safe to re-send while polling (harmless once the process is already gone).
kill_pid_once() {
    if on_emulator; then
        timeout 12 "$ADB" -s "$SERIAL" shell "su 0 kill -9 $1" > /dev/null 2>&1
    else
        timeout 12 "$ADB" -s "$SERIAL" shell "run-as $PKG kill -9 $1" > /dev/null 2>&1
    fi
    return 0
}
# True once PID is gone. A fresh short shell prints a definite token either way; an empty or
# garbled answer (device momentarily unresponsive) counts as "not gone" so we keep trying rather
# than declare a live process dead.
pid_gone() {
    local out
    out=$(timeout 10 "$ADB" -s "$SERIAL" shell "[ -e /proc/$1 ] && echo __LIVE__ || echo __GONE__" 2> /dev/null | tr -d '\r')
    case "$out" in
        *__GONE__*) return 0 ;;
        *) return 1 ;;
    esac
}
kill_main() { local p; p=$(main_pid); [ -n "$p" ] && kill_pids "$p"; true; }
kill_sentinel() { local p; p=$(sentinel_pid); [ -n "$p" ] && kill_pids "$p"; true; }
# In one go: with a moment in between, what survives can bring back what did not.
kill_all() { kill_pids "$(main_pid) $(sentinel_pid)"; }
no_process() { [ -z "$(main_pid)$(sentinel_pid)" ]; }
sentinel_up() { [ -n "$(sentinel_pid)" ]; }

now_s() { dev date +%s; }
# Awake, Asleep or Dozing. A picture of an asleep screen is black and says nothing.
wakefulness() { dev dumpsys power | grep -m1 -E 'mWakefulness=' | sed 's/.*=//'; }
wake() {
    dev input keyevent KEYCODE_WAKEUP
    dev wm dismiss-keyguard
    # Right after waking up that can go unheard, and the lock screen then takes every key.
    on_emulator && wait_for 3 no_keyguard
    true
}
no_keyguard() {
    dev "dumpsys window displays | grep -q 'isKeyguardShowing=false'" > /dev/null && return 0
    dev wm dismiss-keyguard
    return 1
}
# NO_LOCK: a phone with a PIN cannot be unlocked by a script, and nothing here sets or asks
# for one. It stays awake then, and being locked is tested by hand.
SCREEN_WENT_OFF=""
screen_off() {
    [ -n "${NO_LOCK:-}" ] && return 0
    dev input keyevent KEYCODE_SLEEP
    SCREEN_WENT_OFF=1
}
go_home() { dev input keyevent KEYCODE_HOME; }
# On a phone a picture is taken only while AlarmFree has the focus: never the owner's file picker,
# notification shade or another app.
screen_may_be_taken() { on_emulator || focus_in_app; }
screenshot() {
    screen_may_be_taken || { note "no picture $1: AlarmFree is not in front"; return 0; }
    adb_ exec-out screencap -p > "$OUT/$1${VARIANT:-}.png"
}

# ---- The clock ----
# The device's API level, read once: `sdk_level > /dev/null` in the main shell (the runner does) keeps it; inside `$( )` it is asked again.
sdk_level() {
    [ -n "${SDK_LEVEL:-}" ] || SDK_LEVEL=$(dev getprop ro.build.version.sdk | tr -d '\r')
    echo "$SDK_LEVEL"
}
on_emulator() { case "$SERIAL" in emulator-*) return 0 ;; *) return 1 ;; esac; }
set_clock() { dev cmd alarm set-time $(($1 * 1000)) > /dev/null; }

# As if the time had passed, on an emulator. A phone's clock is left alone: there the time has
# to pass by itself, which what comes next waits for. A running app gets told, and a killed one
# wakes up for it, so a scenario that wants it dead kills it after this. An emulator's restart
# puts its clock back on the true time, which a ring before the restart has to lie before.
jump_to() {
    on_emulator && set_clock "$1"
    true
}

# The moment `lead` seconds from now, rounded up to a whole minute, as alarms have minute
# resolution. Sets T (unix s), T_H, T_M, T_DATE. An emulator's clock is put so that the whole
# minute is that near, and stays within half a minute of the true time, or of `$2` seconds
# before it. Only with the app stopped, as `fresh` leaves it: a stopped app gets no signal of
# the change.
next_minute() {
    local lead=${1:-$LEAD} n off local_s try=0 host
    while :; do
        if on_emulator && [ "$lead" -lt 600 ]; then
            host=$(($(date +%s) - ${2:-0}))
            set_clock $((host + ((-lead - 1 - host) % 60 + 90) % 60 - 30))
        fi
        n=$(now_s)
        T=$(((n + lead + 59) / 60 * 60))
        # A slow device can miss the minute it was aiming at.
        on_emulator && [ "$lead" -lt 600 ] && [ $((T - n)) -gt $((lead + 5)) ] && [ "$try" -lt 3 ] || break
        try=$((try + 1))
    done
    off=$(dev date +%z | tr -d '\r')
    # A device that does not answer must not end the run on a number that is not there.
    case "$off" in [+-][0-9][0-9][0-9][0-9]) ;; *) off=+0000 ;; esac
    ZONE_S=$((${off:0:1}(10#${off:1:2} * 3600 + 10#${off:3:2} * 60)))
    local_s=$((T + ZONE_S))
    T_H=$(date -u -d "@$local_s" +%-H)
    T_M=$(date -u -d "@$local_s" +%-M)
    T_DATE=$(date -u -d "@$local_s" +%Y-%m-%d)
    # For `arm`: the alarm seeded next is for this moment.
    ARM_AT=$T
}
ARM_AT=""

# The device's own date `$1` days from now, as the app writes it: around midnight it is not the
# host's, and not UTC's.
local_date_in() {
    local off
    off=$(dev date +%z | tr -d '\r')
    case "$off" in [+-][0-9][0-9][0-9][0-9]) ;; *) off=+0000 ;; esac
    date -u -d "@$(($(now_s) + $1 * 86400 + ${off:0:1}(10#${off:1:2} * 3600 + 10#${off:3:2} * 60)))" +%Y-%m-%d
}
# Scenarios seed alarms at a fixed hour (7:00, 8:00, 9:00, 14:05). A clock just below one of them lets the alarm ring in the middle
# of the scenario (run 45343422666, afg12: s38 began at 06:59:54, the 7:00 alarm rang and the suite's taps turned it off). From
# 06:30 to 14:30 local time the clock goes to 20:00 the same day, which is hours from all of them. The new time (unix s) from the
# time now and the zone's offset in seconds, or nothing when the clock is fine.
clock_clear_of_fixed_alarms() { # now zone_s
    local tod=$((($1 + $2) % 86400))
    [ "$tod" -ge 23400 ] && [ "$tod" -lt 52200 ] || return 0
    echo $(($1 - tod + 72000))
}
fresh_clock() {
    local n off new
    on_emulator || return 0
    n=$(now_s)
    off=$(dev date +%z | tr -d '\r')
    case "$n:$off" in [0-9]*:[+-][0-9][0-9][0-9][0-9]) ;; *) return 0 ;; esac
    new=$(clock_clear_of_fixed_alarms "$n" $((${off:0:1}(10#${off:1:2} * 3600 + 10#${off:3:2} * 60))))
    [ -z "$new" ] || set_clock "$new"
}
# Percent of the time two readings of /proc/stat's first line (all cores) were idle (idle and iowait). Empty when a line is not one.
cpu_idle_pct() { # line_before line_after
    local -a x y
    read -ra x <<< "$1"
    read -ra y <<< "$2"
    [ "${x[0]}" = cpu ] && [ "${y[0]}" = cpu ] && [ "${#x[@]}" -ge 9 ] && [ "${#y[@]}" -ge 9 ] || return 0
    local i tx=0 ty=0
    for i in 1 2 3 4 5 6 7 8; do
        tx=$((tx + x[i]))
        ty=$((ty + y[i]))
    done
    [ "$ty" -gt "$tx" ] || return 0
    echo $((100 * ((y[4] + y[5]) - (x[4] + x[5])) / (ty - tx)))
}
# For a minute or two after a boot Android keeps the cores busy (the first scenarios of a leg on a GitHub machine met a load of 5.5 on
# 4 cores, and s21 and s03 each failed once there: asleep screen, an alarm that never came). Waits until three readings of two
# seconds in a row are 85% idle, at most 120 s; a NOTE says what it found.
settle_device() {
    on_emulator || return 0
    local start=$SECONDS quiet=0 a b idle=""
    while [ $((SECONDS - start)) -lt 120 ]; do
        a=$(dev cat /proc/stat | head -1)
        sleep 2 # lint-ok: the window of one reading of the CPU
        b=$(dev cat /proc/stat | head -1)
        idle=$(cpu_idle_pct "$a" "$b")
        if [ -n "$idle" ] && [ "$idle" -ge 85 ]; then
            quiet=$((quiet + 1))
            [ "$quiet" -lt 3 ] || break
        else
            quiet=0
        fi
    done
    note "settled after $((SECONDS - start)) s (last reading ${idle:-none}% idle, $quiet of 3 quiet)"
}
# Hour and minute of a moment, on the device's clock. After next_minute.
at_hm() { date -u -d "@$(($1 + ZONE_S))" "+%-H %-M"; }

until_past() { # wait until device time is past unix second $1
    while [ "$(now_s)" -lt "$1" ]; do sleep 0.2; done
}

# ---- The device itself ----
# Restart the device and wait until it is back. A device that does not come back
# fails the scenario instead of hanging the run.
#
# An emulator gets a cold start. `adb reboot` itself is unreliable on them: with no
# app running at all, the emulator can freeze for good or exit (emulator 37.2.13,
# Windows). For the app it is the same restart: every process and OS alarm is gone,
# and BOOT_COMPLETED comes. A clean shutdown is what only a real phone tests.
AVD="${AVD:-afg16}"
EMULATOR="${EMULATOR:-$LOCALAPPDATA/Android/Sdk/emulator/emulator.exe}"

[ "$(uname -s)" = Linux ] && . "$(dirname "${BASH_SOURCE[0]}")/linux.sh"

emulator_start() {
    still_ours || return 0
    [ "$(uname -s)" = Linux ] && { linux_emulator_start; return; }
    powershell.exe -NoProfile -Command "Start-Process -WindowStyle Hidden -FilePath '$(cygpath -w "$EMULATOR")' -ArgumentList '-avd $AVD -no-window -no-audio -no-boot-anim -no-snapshot -gpu ${EMULATOR_GPU:-host} -port ${SERIAL#emulator-}'"
}

# This emulator, and not another one running next to it.
emulator_stop() {
    still_ours || return 0
    [ "$(uname -s)" = Linux ] && { linux_emulator_stop; return; }
    powershell.exe -NoProfile -Command "Get-CimInstance Win32_Process | Where-Object { \$_.Name -match 'emulator|qemu' -and \$_.CommandLine -match '-port ${SERIAL#emulator-}' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force -ErrorAction SilentlyContinue }"
    sleep 1
}

reboot_and_wait() {
    reboot_only || return 1
    open_shells
}
# Android writes "stopped" and "no longer stopped" to disk up to 10 s after the fact, measured.
# A phone saves it when shutting down, but a restart here kills the emulator: with "stopped" on
# disk the app counts as force-stopped after the boot, and gets no boot signal. For an app that
# has started since: asked from the saved file itself, which an emulator's root can read, and
# which often never said "stopped" at all.
# Android resizes a new window about a second after its first frame, and a key or touch in that moment is lost: wait
# until 3 s have passed since the app was started, and the layout holds still.
window_past_late_resize() {
    local since=$((SECONDS - ${STARTED_AT:-0}))
    [ "$since" -ge 3 ] || sleep $((3 - since))
    UI_QUIET=1 await_settled 5
}
saved_as_running() {
    # Android 12 and up write the file as binary XML (abx2xml reads it); Android 10 and 11 write plain XML.
    dev "{ su 0 abx2xml /data/system/users/0/package-restrictions.xml - 2> /dev/null || su 0 cat /data/system/users/0/package-restrictions.xml; } | tr '>' '\n' | grep 'name=\"$PKG\"'" | grep -v -q 'stopped="true"'
}
stopped_state_saved() {
    # No device, as before an emulator's first start: nothing to save.
    [ "$(timeout 5 "$ADB" -s "$SERIAL" get-state 2> /dev/null | tr -d '\r')" = device ] || return 0
    local from=$SECONDS
    if wait_for 14 saved_as_running; then
        [ $((SECONDS - from)) -lt 2 ] || note "waited $((SECONDS - from))s for Android to save that the app is not stopped"
        return 0
    fi
    local since=$((SECONDS - ${STARTED_AT:-0}))
    [ "$since" -ge 12 ] || sleep $((12 - since))
}
reboot_only() {
    # A restart that is meant is no finding of the watchdog.
    watchdog_announce_restart
    rm -f "$DEAD_FILE"
    case "$SERIAL" in
        emulator-*)
            stopped_state_saved
            adb_ shell sync
            emulator_stop
            emulator_start
            ;;
        *)
            timeout 60 "$ADB" -s "$SERIAL" reboot || { note "adb reboot did not return in 60s"; return 1; }
            ;;
    esac
    timeout 240 "$ADB" -s "$SERIAL" wait-for-device || { note "device did not come back"; return 1; }
    # Asked again when the connection drops: adbd restarts early in a boot ("error: closed").
    local boot_deadline=$((SECONDS + 240))
    until [ "$(timeout 20 "$ADB" -s "$SERIAL" shell getprop sys.boot_completed 2> /dev/null | tr -d '\r')" = 1 ]; do
        [ "$SECONDS" -lt "$boot_deadline" ] || { note "boot did not complete"; return 1; }
        sleep 1
    done
    # A tap from the page is no activity to Android: left to itself, an emulator's screen went
    # dark ten minutes into a run, and every picture after that was black. A phone keeps its own.
    case "$SERIAL" in
        emulator-*)
            note "screen_off_timeout was $(timeout 20 "$ADB" -s "$SERIAL" shell settings get system screen_off_timeout | tr -d '
')"
            timeout 20 "$ADB" -s "$SERIAL" shell settings put system screen_off_timeout 86400000
            # It boots to its lock screen. The app shows over it, so a run can go a long way
            # before a system page, which does not, stays hidden behind it.
            timeout 20 "$ADB" -s "$SERIAL" shell input keyevent KEYCODE_WAKEUP
            timeout 20 "$ADB" -s "$SERIAL" shell wm dismiss-keyguard
            # A user has no accessibility service: the suite runs without one (A11Y=on keeps what the emulator has,
            # for a run with a screen reader's tree being built).
            if [ "${A11Y:-off}" = off ]; then
                timeout 20 "$ADB" -s "$SERIAL" shell settings put secure enabled_accessibility_services null
                timeout 20 "$ADB" -s "$SERIAL" shell settings put secure accessibility_enabled 0
            fi
            ;;
    esac
    # The new processes are the ones the watchdog holds the rest of the scenario to.
    watchdog_rebase
}

# ---- A clean app ----
# No alarms, normal permissions, an empty database. The first time the real way, with the app
# making its database; after that from a copy of what it made, in a second instead of ten.
CLEAN_COPY="${CLEAN_COPY:-}"
PERMISSIONS_TOUCHED=""
fresh() {
    shells_open || open_shells
    dev am force-stop "$PKG"
    # A soft keyboard that the last scenario's field left up outlives the app on Android 12, and
    # covers the lower half of the next one.
    on_emulator && hide_keyboard
    [ -z "$SCREEN_WENT_OFF" ] || { wake; SCREEN_WENT_OFF=""; }
    # The Android 9 image has deep idle switched off. It is switched on here, with the screen on: switched on with the screen off
    # (what force_idle used to do) it moves the state machine on by itself and force-idle then stops at INACTIVE.
    if on_emulator && [ "$(sdk_level)" = 28 ]; then dev "dumpsys deviceidle | grep -q 'mDeepEnabled=false' && dumpsys deviceidle enable deep" > /dev/null; fi
    [ -z "$PERMISSIONS_TOUCHED" ] || grant_all
    if [ -z "$CLEAN_COPY" ]; then
        # ColorOS does not let the shell clear an app: then only what the app itself owns.
        case "$(dev pm clear "$PKG" 2>&1)" in
            *Success*) ;;
            *) as_app "rm -rf ./*" ;;
        esac
        grant_all
        start_app
        wait_file files/alarmfree.db 60
        wait_for 20 on_home_or_setup
        dev am force-stop "$PKG"
        printf 'PRAGMA wal_checkpoint(TRUNCATE);\n' | sql > /dev/null
        as_app "cp files/alarmfree.db clean.db"
        CLEAN_COPY=1
    fi
    as_app 'cd files && for f in *; do [ "$f" = sounds ] || rm -rf "$f"; done; rm -rf sounds/custom ../shared_prefs; cp ../clean.db alarmfree.db'
    use_settings '"Dark"' '"English"' '"setup_done":true,"language_follows_phone":false'
    fresh_clock
}
on_home_or_setup() { page_is_up; }

# The app's settings: theme, language, and more preferences as JSON fields. Past the
# first-run screen and in one language, unless a scenario wants otherwise.
# MIN_VOLUME: not to have a phone ring out loud for an hour.
use_settings() {
    printf "INSERT OR REPLACE INTO settings (id, theme, locale, min_volume_percent, prefs) VALUES (1, '%s', '%s', ${MIN_VOLUME:-50}, '{%s}');\n" "$1" "$2" "$3" | sql
}

# In one go: each of these starts a program on the device. The storage permission is the one of Android 9 and below (the app
# declares it up to API 28, for saving to Downloads); `pm clear` takes it away, and the system dialog that asks again is not
# something a scenario can answer on the Android 9 emulator image (it draws empty). Both of the group are granted: the system adds
# READ_EXTERNAL_STORAGE to an app that asks for WRITE, `pm clear` takes it away too, and with only WRITE granted the app is
# mounted without storage (/proc/PID/mountinfo says /runtime/default) and its write to Download fails with EACCES.
grant_all() {
    local storage=""
    # Only where the app can ask for it (it declares both up to API 28): from Android 10 the grant is an error that nobody reads.
    if [ "$(sdk_level)" -lt 29 ]; then storage="pm grant $PKG android.permission.WRITE_EXTERNAL_STORAGE; pm grant $PKG android.permission.READ_EXTERNAL_STORAGE;"; fi
    adb_ shell "pm grant $PKG android.permission.POST_NOTIFICATIONS; pm grant $PKG android.permission.ACTIVITY_RECOGNITION; pm grant $PKG android.permission.CAMERA; $storage appops set $PKG SYSTEM_ALERT_WINDOW allow; appops set $PKG POST_NOTIFICATION allow; appops set $PKG RUN_ANY_IN_BACKGROUND allow" > /dev/null 2>&1
    PERMISSIONS_TOUCHED=""
}
# A widget of ours on the launcher can bring the app up right after a force-stop. A clock change
# then has it read the alarms before a scenario seeded one, and opening it reads them no more.
remove_widgets() {
    # It clears the launcher: never on someone's phone.
    on_emulator || return 0
    local host
    for host in $(dev dumpsys appwidget | grep -B1 "provider=.*$PKG/" | sed -nE 's/.*host=.*pkg:([^}]+)}.*/\1/p' | sort -u); do
        dev pm clear "$host" > /dev/null
    done
}

# A phone can refuse these to the shell. Then what comes next is not about what was asked for, and
# that has to show.
deny_overlay() {
    PERMISSIONS_TOUCHED=1
    dev appops set "$PKG" SYSTEM_ALERT_WINDOW deny > /dev/null && return 0
    echo "NOTE  $CURRENT  this device does not let the overlay be denied, it stays allowed" | tee -a "$RESULTS"
    return 1
}
# Turned off by a person, in the phone's settings: a phone's shell may not do it itself.
notifications_off() {
    dev dumpsys package "$PKG" | grep -q 'POST_NOTIFICATIONS: granted=false' && return 0
    dev dumpsys notification | grep -q "AppSettings: $PKG .*importance=NONE"
}
deny_notifications() {
    PERMISSIONS_TOUCHED=1
    local denied=""
    dev pm revoke "$PKG" android.permission.POST_NOTIFICATIONS > /dev/null && denied=1
    # Android 12 has no such permission, and this is what its switch comes down to.
    dev appops set "$PKG" POST_NOTIFICATION ignore > /dev/null && denied=1
    [ -n "$denied" ]
}
# Doze, as deep as it goes. Android refuses with an alarm less than an hour away, and only what
# the command prints says so.
force_idle() {
    local said
    said=$(dev dumpsys deviceidle force-idle)
    # Android 9 only: no other version asks again here, a Doze that does not come is a FAIL there.
    if [ "$(sdk_level)" -lt 29 ]; then
        # The Android 9 image has deep idle switched off (mDeepEnabled=false) and says "not enabled"; the later images have it on.
        case "$said" in
            *"not enabled"*)
                dev dumpsys deviceidle enable deep > /dev/null
                dev dumpsys deviceidle unforce > /dev/null
                said=$(dev dumpsys deviceidle force-idle) ;;
        esac
        # Android 9 steps through SENSING and LOCATING, which wait for the motion sensor and a location fix and answer a moment later:
        # "stopped at INACTIVE" is the state it was in, and the same command goes on from there once that state has changed (seen on
        # a GitHub machine, msd28; locally it never stops). It is stepped on while the state moves, a few times at most.
        local was="" steps=0
        deep_state_moved() { [ "$(dev dumpsys deviceidle get deep | tr -d '\r')" != "$was" ]; }
        while [ "$steps" -lt 6 ]; do
            case "$said" in *"stopped at"*) ;; *) break ;; esac
            was=$(dev dumpsys deviceidle get deep | tr -d '\r')
            wait_for 10 deep_state_moved
            said=$(dev dumpsys deviceidle force-idle)
            steps=$((steps + 1))
        done
    fi
    case "$said" in
        *"Now forced"*) ;;
        *) fail "the device does not go into Doze: $said" ;;
    esac
}

# Android 13 tells even a stopped app of a clock change (TIME_SET), and the process that starts for it can read
# the database before a row is seeded: the app started afterwards keeps what that process read (nothing armed,
# "state=none"). So an app that is up while rows were seeded is stopped before it starts.
start_app() {
    if [ -n "${SEEDED:-}" ]; then
        SEEDED=""
        no_process || dev am force-stop "$PKG"
    fi
    dev am start -n "$PKG/$ACTIVITY" > /dev/null
    STARTED_AT=$SECONDS
}

wait_file() {
    local f=$1 t=${2:-30}
    [ "$(as_app "i=0; while [ ! -e $f ] && [ \$i -lt $((t * 20)) ]; do sleep 0.05; i=\$((i + 1)); done; test -e $f && echo y")" = y ]
}

# A number instead of a wait that takes too long for a test: see platform::shortened.
shorten() { as_app "echo $2 > files/debug_$1.txt"; }

# alarm_json id hour minute days date [sound] [sound_mode] [fade] [snooze_n] [snooze_min] [challenges] [ring_limit_secs]
# ALARM_EXTRA adds JSON fields to it.
alarm_json() {
    local id=$1 h=$2 m=$3 days=$4 date=$5 sound=${6:-air} mode=${7:-0} fade=${8:-0}
    local sn=${9:-3} si=${10:-1} ch=${11:-[]} limit=${12:-1800}
    printf '{"id":"%s","time_hour":%s,"time_minute":%s,"label":"%s","days":%s,"date":%s,"skip_until_ms":null,"fade_in_secs":%s,"ring_limit_secs":%s,"order":0,"enabled":true,"sound":"%s","sound_mode":%s,"challenges":%s,"snooze_count":%s,"snooze_interval":%s%s}' \
        "$id" "$h" "$m" "$id" "$days" "$date" "$fade" "$limit" "$sound" "$mode" "$ch" "$sn" "$si" "${ALARM_EXTRA:-}"
}
EVERY_DAY='[true,true,true,true,true,true,true]'
NO_DAYS='[false,false,false,false,false,false,false]'

seed() { # seed id json (app must be stopped)
    SEEDED=1
    printf "INSERT OR REPLACE INTO alarms (id, data) VALUES ('%s', '%s');\n" "$1" "$2" | sql
}

db_enabled() { # true / false / missing
    local v
    v=$(printf "SELECT data FROM alarms WHERE id='%s';\n" "$1" | sql)
    [ -z "$v" ] && { echo missing; return; }
    echo "$v" | grep -q '"enabled":true' && echo true || echo false
}

# Start the app so it arms the seeded alarms, then wait until `id` is armed.
arm() {
    # On a starved emulator Android can kill the starting app ("start timeout") before it arms
    # anything: start it again rather than wait for a ring that was never set.
    local try
    for try in 1 2 3; do
        start_app
        wait_file "files/sentinel/armed/$1.armed" 30 && break
        note "alarm $1 not armed 30s after start $try (main=$(main_pid))"
    done
    # Whatever else was seeded comes right after.
    sleep 0.3
    # A slow start (Android optimising the app after an install, a starved emulator) can take
    # the whole lead: the minute is past by then, and the alarm armed for tomorrow. The clock
    # goes back under it, and the app, told of the change, arms it for today again.
    # Armed for the same minute tomorrow is the sign of it; anything else is another alarm.
    if on_emulator && [ -n "$ARM_AT" ] && [ "$(armed_at_ms "$1")" = "$((ARM_AT * 1000 + 86400000))" ]; then
        note "armed late, for tomorrow instead of $((ARM_AT * 1000)): the clock goes back"
        set_clock $((ARM_AT - LEAD))
        armed_for() { [ "$(armed_at_ms "$1")" = "$((ARM_AT * 1000))" ]; }
        wait_for 15 armed_for "$1" || note "still armed for $(armed_at_ms "$1")"
    fi
    arm_trace "$1"
    ARM_AT=""
}
# What the device holds for the alarm right after it was armed (clock, armed file, the system's alarm entry): a ring that never comes
# is then told apart from an alarm that was never set. Kept in ARM_TRACE for the story of a failed scenario.
ARM_TRACE=""
arm_trace() {
    ARM_TRACE=$({
        echo "device clock $(now_s) host clock $(date +%s) T=${ARM_AT:-?} armed file: $(as_app "cat files/sentinel/armed/$1.armed 2>/dev/null | head -c 300 | tr -s '[:space:]' ' '")"
        dev "dumpsys alarm | grep -E -A4 'Alarm\{.*$PKG'" | head -30
    } 2> /dev/null)
}

# Leave no app process running, the way the system leaves it overnight.
dead() {
    go_home
    kill_all
    wait_for 2 no_process && return 0
    # What a clock change left in the queue can bring a process back.
    kill_all
    wait_for 2 no_process && return 0
    # Then whatever comes next says nothing about an app that is gone.
    fail "the app survived being killed: main=$(main_pid) sentinel=$(sentinel_pid)"
    return 1
}

state() { # idle / scheduled / firing / snoozed / dismissed / none
    local s
    s=$(as_app "grep \"\\\"state\\\": \\\"\" files/sentinel/context/$1.json 2>/dev/null" | sed -E 's/.*"state": "([a-z]+)".*/\1/')
    echo "${s:-none}"
}
state_is() { [ "$(state "$1")" = "$2" ]; }
await_state() { wait_for "${3:-10}" state_is "$1" "$2"; } # id state seconds
next_fire_ms() { as_app "grep next_fire_unix_ms files/sentinel/context/$1.json 2>/dev/null" | sed -E 's/[^0-9]//g'; }
job_status() { # active / pending / none
    if [ "$(as_app "test -e files/sentinel/jobs/$1.active && echo y")" = y ]; then
        echo active
    elif [ "$(as_app "test -e files/sentinel/jobs/$1.json && echo y")" = y ]; then
        echo pending
    else
        echo none
    fi
}
# snooze:<id>, dismiss:<id>, hang_ui, squat_record:start|stop. Waits for the app's OK (channel.sh). No
# answer: the command may still run, so it returns 2 and the channel stays closed until the app is started again.
action() {
    channel "$1" && [ "$CHANNEL_OUT" = OK ] && return 0
    echo "action $1: $CHANNEL_OUT" >&2
    return 2
}

# ---- The window (Slint) ----
# The app answers commands written to files/debug_request.txt (src/debug_hooks.rs, src/ui/debug*.rs; a debug
# build made by ./build.sh), each with an id, in a file with that id (channel.sh). One program on the device
# writes the request and waits for the answer: under a tenth of a second.
# No answer in STEP_DEADLINE seconds: the answer is a line "no answer from the app (request <id>: <command>)", the
# status is 2, and nothing more is sent until the app process was started again.
# UI_EXTRA: seconds on top of the deadline, for a command that waits by itself (await).
ui() { # command: its answer, or "no answer from the app ..."
    [ -z "$CHAOS_ON" ] || chaos_step
    channel "ui:$1" "${UI_EXTRA:-}"
    local rc=$?
    echo "$CHANNEL_OUT"
    return $rc
}

# ---- Readiness signals ----
# The app tells when it is ready (src/ui/ready.rs), so a scenario waits for that and not for a
# guess. `ui:await` runs inside the app: it answers when every condition holds and the layout has
# stood still for a moment (no panel sliding, nothing fading), or when the time is up.
# Conditions: key=value or key!=value of `ui ready` (screen, home_sheet, panel, editor_sheet,
# theme_sheet, ringing, toast, first_frame, keyboard=up|down, win=<w>x<h>, resizes, input_seen), key>N, text=,
# textc=, gone=, moved, stable (first frame drawn and no window resize for 1.2 s). A key the app does not know is
# an error at once. UI_QUIET=1: no message. While another screen is in front the app answers at once: `ERR the app has
# no window in front` to a command, `TIMEOUT after <n>ms, the app had no window in front` to an await (which is run
# when the window comes back in time); neither closes the channel.
await_ms() { # milliseconds condition...
    local ms=$1 out
    shift
    out=$(UI_EXTRA=$(((ms + 999) / 1000)) ui "await:$ms:$(IFS=';'; echo "$*")")
    case "$out" in OK*) return 0 ;; esac
    # Another screen was in front for the whole wait (the unlock screen, say): the app answered at once and the channel
    # is fine, so this is no hang. The caller still sees the status 1.
    case "$out" in
        *"the app had no window in front"*)
            [ -n "${UI_QUIET:-}" ] || echo "NOWIN  $CURRENT  the app had no window in front while waiting ${ms}ms for [$*]" >&2
            return 1
            ;;
    esac
    [ -n "${UI_QUIET:-}" ] || echo "WAIT  $CURRENT  gave up after ${ms}ms waiting for [$*]: $out" >&2
    return 1
}
await_ui() { local s=$1; shift; await_ms $((s * 1000)) "$@"; }
await_settled() { await_ui "${1:-3}"; }
await_first_frame() { await_ui "${1:-30}" 'first_frame=1'; }
await_screen() { await_ui "${2:-6}" "screen=$1"; }
await_sheet_open() { await_ui "${1:-6}" 'home_sheet!=None'; }
await_sheet_closed() { await_ui "${1:-6}" 'home_sheet=None'; }
await_panel_open() { await_ui "${1:-6}" 'panel=true'; }
await_panel_closed() { await_ui "${1:-6}" 'panel=false'; }
await_text() { await_ui "${2:-6}" "text=$1"; }
await_text_has() { await_ui "${2:-6}" "textc=$1"; }
await_gone() { await_ui "${2:-6}" "gone=$1"; }
ui_frames() { ui ready | sed -nE 's/.*frames=([0-9]+).*/\1/p'; }
# After a touch or key: the app has drawn something new (a touch that changes nothing draws
# nothing: then the short wait ends quietly) and the layout stands still.
# SETTLED_AT: the second in which the window was last seen at rest, so the next touch need not
# ask again.
SETTLED_AT=""
after_input() {
    await_ms 5000 '~moved'
    SETTLED_AT=$SECONDS
}
# Type into text field n and check what the field holds, again (up to 3 times) when it does not
# hold the text: the keys go through the window's own events (settext), and the check is the
# element channel's reading of the field, not a hope.
# The middle of the n-th text field, in device pixels from the top ("" when there is none), and whether it is above the keyboard.
field_y() { ui inputs | python -I -c '
import json, sys
rows = json.loads(sys.stdin.read())
n = int(sys.argv[1])
print(rows[n]["y"] if n < len(rows) else "")
' "$1" 2> /dev/null; }
field_above_keyboard() { # n
    local y kb h
    y=$(field_y "$1")
    # No such field: the typing says so. No reading of the keyboard: no reason to wait.
    [ -n "$y" ] || return 0
    kb=$(sn insets_bottom_px | cut -d. -f1)
    case "$kb" in '' | *[!0-9]*) return 0 ;; esac
    h=$(window_size | cut -d' ' -f2)
    case "$h" in '' | *[!0-9]*) return 0 ;; esac
    [ "$y" -lt $((h - kb)) ]
}
field_value() { ui inputs | python -I -c '
import json, sys
rows = json.loads(sys.stdin.read())
n = int(sys.argv[1])
print(rows[n]["t"] if n < len(rows) else "")
' "$1" 2> /dev/null; }

# Type text with the phone's own keyboard (`adb input text` drops characters on some Androids:
# "aMoring"). The text goes in short pieces, then the field is read back through the element
# channel; when it does not hold the text it is emptied and typed again in shorter pieces.
type_real() { # field text
    local n=$1 text=$2 try=0 chunk=4 i got dels="67 67 67 67 67 67 67 67 67 67 67 67 67 67 67 67 67 67 67 67"
    while [ "$try" -lt 3 ]; do
        i=0
        while [ "$i" -lt "${#text}" ]; do
            dev input text "${text:i:chunk}"
            i=$((i + chunk))
        done
        UI_QUIET=1 await_settled 3
        got=$(field_value "$n")
        case "${got,,}" in *"${text,,}"*) return 0 ;; esac
        note "typed [$text] but the field holds [$got]: emptied, typed again in pieces of $((chunk > 1 ? chunk / 2 : 1))"
        dev input keyevent KEYCODE_MOVE_END
        # shellcheck disable=SC2086
        dev input keyevent $dels
        dev input keyevent $dels
        chunk=$((chunk > 1 ? chunk / 2 : 1))
        try=$((try + 1))
    done
    echo "the field does not take [$text]: it holds [$(field_value "$n")]" >&2
    return 1
}

# A property of the window from the snapshot: numbers, booleans and strings (not the lists).
sn() {
    ui snapshot | sed -nE 's/.*"'"$1"'":("([^"]*)"|([^,}]*)).*/\2\3/p' | head -1
}
# Which screen: 0 alarms, 1 editor, 2 history, 3 settings, 4 reliability, 5 theme.
screen_no() { ui screen | sed -nE 's/^screen=([0-9]+).*/\1/p'; }
on_screen_no() { [ "$(screen_no)" = "$1" ]; }
# A button of the window by its callback name (see src/ui/debug.rs): the callback is called, nothing is touched. It says the
# handler works, not that a person can reach the button: a sheet in front, a place off screen or under the keyboard do not stop it.
# For a button with no text and for what a scenario only passes through; what a scenario shows is a tap.
press() { # callback [argument]
    local said
    said=$(ui "press:$1:${2:-}")
    # The callback has run when the app says OK; what it moved is still settling.
    UI_QUIET=1 await_settled 3
    SETTLED_AT=$SECONDS
    [ "$said" = OK ] || step_failed "press $1: $said"
}
# The middle of the first text on screen that says this, in device pixels ("x y"), or "none".
where() { ui "find${2:+@$2}:$1"; }
where_has() { ui "findc${2:+@$2}:$1"; }
is_there() {
    case "$(where "$1" "${2:-}")" in
        [0-9]*) return 0 ;;
    esac
    return 1
}
is_not_there() { [ "$(where "$1")" = none ]; }
has_there() {
    case "$(where_has "$1")" in
        [0-9]*) return 0 ;;
    esac
    return 1
}
page_is_up() { case "$(ui window)" in "no answer from the app"* | "ERR the app has no window in front"*) return 1 ;; esac; }
# Right now, and until it shows or is gone: a screen takes a moment to change. A window that is not
# up yet does not count, once per scenario: a first start can take most of a minute when Android is
# busy with something else, which the results then say.
PAGE_WAITED=""
on_screen() { # text [seconds]
    UI_QUIET=1 await_text "$1" "${2:-6}" && return 0
    [ -z "$PAGE_WAITED" ] || return 1
    PAGE_WAITED=1
    page_is_up && return 1
    local t0=$SECONDS
    UI_QUIET=1 await_first_frame 60 || return 1
    echo "NOTE  $CURRENT  the window was not up for another $((SECONDS - t0))s" | tee -a "$RESULTS"
    UI_QUIET=1 await_text "$1" "${2:-6}"
}
on_screen_has() { wait_for "${2:-6}" has_there "$1"; }
gone() { UI_QUIET=1 await_gone "$1" "${2:-6}"; }
# Every text on screen, one per line, top to bottom.
all_texts() { ui texts | grep -oE '"t":"([^"\]|\.)*"' | sed -E 's/^"t":"//; s/"$//; s/\\"/"/g'; }
texts_of() { all_texts | tr '\n' '|' | sed 's/|$//'; }
# A touch where the text is: the middle of the first text that says this (the n-th, counting
# from 0), as a finger does it. With `c` in front of the pause, the text only has to have this in it.
# Where the text is once it holds still: a panel slides in, and a touch on the way would miss.
still_where() { # command text [which]
    [ "$SETTLED_AT" = "$SECONDS" ] || UI_QUIET=1 await_settled 2
    "$1" "$2" "${3:-}"
}
# A touch through the app: the app finds the element and delivers the press through its own window
# events, and answers after it ran. Nothing is sent from outside, so no touch is lost on the way and no
# position can be out of date. It fails when the app says the element is not there, is outside the window or under the
# keyboard (the places a finger cannot reach), and not when something else covers it or it is disabled: the window's own
# hit test decides who gets the touch, as with a finger. A real touch is
# `finger`: for where the touch itself is the subject, and for a text field that has to bring up the
# keyboard (only a real touch does).
#
# A step that failed (the app says the element is not there, a touch that never arrived, a tab that did not open) is
# written to step_failed.txt; a scenario that goes on after it cannot end with PASS (see `pass`). A place that tries and
# falls back on purpose says so with TAP_MAY_FAIL=1 in front of the step; those are written to tolerated_steps.txt of the
# results (scenario | step | line), which the CI summary lists, so a step that fails often on purpose does not go unseen.
STEP_FAILED_FILE="$OUT/step_failed.txt"
step_failed() { # what: says it, keeps it for pass(), returns 1
    # The first line outside this file that asked for the step: "matrix.sh:2675".
    local site="" i
    for ((i = 1; i < ${#BASH_SOURCE[@]}; i++)); do
        case "${BASH_SOURCE[i]}" in
            */lib.sh | lib.sh) ;;
            *)
                site="${BASH_SOURCE[i]##*/}:${BASH_LINENO[i - 1]}"
                break
                ;;
        esac
    done
    echo "$1${site:+ [$site]}" >&2
    if [ -n "${TAP_MAY_FAIL:-}" ]; then
        echo "$CURRENT | $1 | ${site:-?}" >> "$OUT/tolerated_steps.txt"
    else
        echo "$1${site:+ [$site]}" >> "$STEP_FAILED_FILE"
    fi
    return 1
}
# A tap waits for its element in the app, in one request (`tapwait`, src/ui/debug_elements.rs): TAP_WAIT seconds, 5 when
# not set, `TAP_WAIT=20 tap X` for a slow screen. `TAP_WAIT=0 tap X` is for a tap that must not wait: its element is
# expected to be there now, or its absence is the fallback. A touch at a place has no element to wait for. When the wait
# took more than a second the app says so and the results get a NOTE, so slow screens stay visible.
tap_through() { # command, what to say when it fails
    local said cmd=$1 wait=${TAP_WAIT:-5} waited="" extra=""
    case "$1" in
        tapxy:*) wait=0 ;;
    esac
    [ "$wait" -le 0 ] || { cmd="tapwait:$((wait * 1000)):$1"; extra=$wait; }
    # Settled and not being resized (the window is resized by Android a moment after a keyboard goes away or a window
    # comes up): the answer comes at once when it is.
    UI_QUIET=1 await_ui 5 stable
    said=$(UI_EXTRA=$extra ui "$cmd")
    # The keyboard that was put away is still in the app's insets for a moment: the element is asked for again once it is down.
    case "$said" in
        "ERR under the keyboard"*) UI_QUIET=1 await_ui 2 'keyboard=down' && said=$(UI_EXTRA=$extra ui "$cmd") ;;
    esac
    UI_QUIET=1 await_settled 3
    SETTLED_AT=$SECONDS
    case "$said" in
        "OK waited "*)
            echo "NOTE  $CURRENT  the tap ($1) waited ${said#OK waited } for its element" | tee -a "$RESULTS" >&2
            return 0
            ;;
    esac
    [ "$said" = OK ] && return 0
    [ "$wait" -le 0 ] || waited=", waited ${wait}s"
    step_failed "$2 (the app said: $said$waited)"
}
tap() { tap_through "tap${2:+@$2}:$1" "nothing says $1"; } # text [which of them] [seconds, not read]
# The time of the editor, which a touch there opens the time sheet.
tap_time() { tap_has "Time:" 0 "${1:-0.6}"; }
tap_has() { tap_through "tapc${2:+@$2}:$1" "nothing has $1"; } # text [which] [seconds, not read]
tap_in() { tap "$@"; }
# A touch at a place, in device pixels.
tap_xy() { tap_through "tapxy:$1 $2" "no touch at $1 $2"; } # x y
# The real touch, from outside the app, for what the touch itself is the subject of and for a text field that
# has to bring up the keyboard. Acknowledged: the app counts the input Android hands it (`input_seen`, real touches and
# keys, never the taps made inside the app). One touch, then wait for the count to rise (FINGER_ACK_MS, 8000: a
# touch that has to land inside a short time says less). It did not rise and the screen is as it was: the touch never
# arrived, so it is sent again (at most 5 times again, each one a NOTE line in the results). It did not rise but the
# screen changed, or the app is no longer in front: the touch is not sent again. Where the app cannot say (another
# screen in front, no count), one touch as before.
input_seen() { ui ready | sed -nE 's/.* input_seen=([0-9]+).*/\1/p'; }
# What a touch can change on the screen: not the frame count, a toast or a preview that ends by itself.
ready_shape() { ui ready | tr ' ' '\n' | grep -E '^(screen|home_sheet|panel|editor_sheet|theme_sheet|ringing|scan_state|run_active|keyboard|win)=' | tr '\n' ' '; }
finger_do() { # what it is, then the device command (input tap x y, input swipe ...)
    local what=$1 before now shape out try=1 ack=${FINGER_ACK_MS:-8000}
    shift
    before=$(input_seen)
    case "$before" in
        '' | *[!0-9]*)
            dev "$@"
            after_input
            return 0
            ;;
    esac
    shape=$(ready_shape)
    while :; do
        dev "$@"
        out=$(UI_EXTRA=$(((ack + 999) / 1000)) ui "await:$ack:input_seen>$before")
        case "$out" in
            OK*)
                SETTLED_AT=$SECONDS
                return 0
                ;;
            *"no window in front"*) return 0 ;;
            TIMEOUT*) ;;
            *)
                step_failed "$what: $out"
                return 1
                ;;
        esac
        # Counted after the wait ran out (a busy app works off its input late): that is an arrived touch, not one to send again.
        now=$(input_seen)
        case "$now" in
            '' | *[!0-9]*) ;;
            *)
                if [ "$now" -gt "$before" ]; then
                    SETTLED_AT=$SECONDS
                    return 0
                fi
                ;;
        esac
        if [ "$(ready_shape)" != "$shape" ]; then
            echo "NOTE  $CURRENT  $what: the app counted no input but its screen changed, not sent again" | tee -a "$RESULTS" >&2
            return 0
        fi
        if [ "$try" -ge 6 ]; then
            step_failed "$what: no input reached the app in 6 touches"
            return 1
        fi
        try=$((try + 1))
        echo "NOTE  $CURRENT  touch lost by Android: $what, sent again (touch $try of 4)" | tee -a "$RESULTS" >&2
    done
}
finger() { # text [which of them] [seconds, not read]
    local xy
    xy=$(still_where where "$1" "${2:-}")
    case "$xy" in
        [0-9]*) ;;
        *)
            step_failed "nothing says $1"
            return 1
            ;;
    esac
    # shellcheck disable=SC2086
    finger_do "touch on $1" input tap $xy
}
finger_has() { # text [which] [seconds, not read]
    local xy
    xy=$(still_where where_has "$1" "${2:-}")
    case "$xy" in
        [0-9]*) ;;
        *)
            step_failed "nothing has $1"
            return 1
            ;;
    esac
    # shellcheck disable=SC2086
    finger_do "touch on $1" input tap $xy
}
finger_xy() { finger_do "touch at $1 $2" input tap "$1" "$2"; } # x y
finger_swipe() { finger_do "swipe $1 $2 to $3 $4" input swipe "$@"; } # x1 y1 x2 y2 milliseconds
click_text() { tap "$@"; }
# The n-th text field on screen takes this text.
set_field() { type_field "$@"; }
# The same through the keys, which runs the field's own handler for what is typed.
type_field() { # n text
    local said held place
    # The keyboard moves the sheet: tap a field only once the layout stands still, or the tap
    # lands where the field was (the second text went into the first field).
    await_settled 6 || return 1
    # A field below the top of the keyboard cannot be touched: wait until the sheet has scrolled it up (the keyboard rises a moment after
    # the field gets the focus). What closed the sheet in s50 and s38 (2026-11-26) is not known (fixround.md, Round 3): this wait, the
    # typing without a touch and the wait for the keyboard below are precautions that waited on a state, none of them shown to be the cure.
    wait_for 8 field_above_keyboard "$1" || {
        echo "field $1 stays under the keyboard (its middle at $(field_y "$1"), the keyboard from $(($(window_size | cut -d' ' -f2) - $(sn insets_bottom_px | cut -d. -f1))))" >&2
        return 1
    }
    # One typing. The app tells where the field was; the read-back asks for the field that has the focus, or else the
    # one at that place, and not for a number in the list of fields: the keyboard pushes the sheet up and the
    # number moves (GONE: the last key of a challenge's text takes the field away, the scenario checks the result).
    said=$(ui "settext:$1:$2")
    case "$said" in
        "OK "*) ;;
        *)
            echo "no field $1 (the app said [$said]; fields: $(ui inputs | cut -c1-500))" >&2
            return 1
            ;;
    esac
    # A precaution, not a known cure: the first time after an emulator started the keyboard app starts late and takes seconds, and the
    # sheet moves up when the keyboard is there; this waits for the app's own keyboard=up, so what the scenario does next starts from a
    # keyboard that is up (s50 and s38 failed at the first typing of a part on four versions, 2026-11-26; the cause is open, fixround.md,
    # Round 3). Not after Tab (`next`) and not when the typing takes its own field away
    # (FIELD_MAY_GO): the keyboard was not up there in the full run 45768125951 (keyboard=down), so the wait was a fixed 10 s.
    if [ "$1" != next ] && [ -z "${FIELD_MAY_GO:-}" ]; then
        UI_QUIET=1 await_ui 10 'keyboard=up' || echo "NOTE  ${CURRENT:-?}  type_field $1: the keyboard was not up 10 s after the typing (the app says: $(ui ready | grep -oE 'editor_sheet=[A-Za-z]+|keyboard=[a-z]+' | tr -s '\n' ' '); the field's middle: $(field_y "$1"))" | tee -a "$RESULTS" >&2
    fi
    await_settled 3
    place=${said#OK }
    held=$(ui "heldat:${place// /:}")
    # What the app answered, for a scenario that wants to record it (this runs in the scenario's shell, not in $( )).
    TYPE_SAID=$said TYPE_HELD=$held
    case "$held" in
        "TEXT:$2") return 0 ;;
        # The field is gone: only the one text whose last key takes its field away says so (FIELD_MAY_GO=1 in front of the call).
        # Anywhere else it means the typing went nowhere (a touch that hit no field), which passed as typed until 2026-11-26.
        GONE) [ -z "${FIELD_MAY_GO:-}" ] || return 0 ;;
    esac
    echo "field $1 does not take [$2]: it holds [$held]; fields: $(ui inputs | cut -c1-500)" >&2
    return 1
}
fields() { ui inputs; }
# Slider n (from the top) to this fraction (0 to 1) of its track, by a touch there (through the app).
set_slider() { # n fraction
    local row x y w scale
    row=$(ui boxes:AppSlider | grep -oE '\{[^{}]*\}' | sed -n "$(($1 + 1))p")
    [ -n "$row" ] || { echo "no slider $1" >&2; return 1; }
    x=$(echo "$row" | sed -E 's/.*"x":([0-9]+).*/\1/')
    y=$(echo "$row" | sed -E 's/.*"y":([0-9]+).*/\1/')
    w=$(echo "$row" | sed -E 's/.*"w":([0-9]+).*/\1/')
    scale=$(window_size | cut -d' ' -f3)
    tap_xy "$(awk -v x="$x" -v w="$w" -v s="$scale" -v f="$2" 'BEGIN { printf "%d", x - w / 2 + 12 * s + (w - 24 * s) * f }')" "$y"
}
# The number of a choice in a list of radio rows (from the top), by its text.
radio_index() {
    ui texts | python -I -c '
import json, sys
want = sys.argv[1]
rows = [e for e in json.loads(sys.stdin.read()) if e["r"] == "RadioButton"]
print(next((i for i, e in enumerate(rows) if e["t"] == want), -1))
' "$1"
}
# Is a choice, chip or switch with this label on (checked or selected)?
is_on() { ui texts | grep -oE '\{[^{}]*"t":"'"$1"'"[^{}]*\}' | grep -q '"on":true'; }
has_role() { ui texts | grep -oE '\{[^{}]*"t":"'"$1"'"[^{}]*\}' | grep -q "\"r\":\"$2\""; }
# Device pixels of the window: "width height scale".
window_size() { ui window; }

press_back() {
    dev input keyevent KEYCODE_BACK
    after_input
}
db_count() { printf "SELECT count(*) FROM alarms WHERE data LIKE '%%%s%%';\n" "$1" | sql; }
alarm_count() { printf 'SELECT count(*) FROM alarms;\n' | sql; }

# Pretend the alarm was due `$2` minutes ago.
make_overdue() {
    local due=$(($(now_s) * 1000 - $2 * 60000))
    as_app "sed -i -E \"s/(next_fire_unix_ms\\\": )[0-9]+/\\1$due/\" files/sentinel/context/$1.json"
    as_app "sed -i -E \"1s/.*/$due/\" files/sentinel/armed/$1.armed"
}

outcomes() { # how many history rows have this outcome
    printf "SELECT count(*) FROM alarm_events WHERE outcome='%s';\n" "$1" | sql
}
unseen() { # how many history rows the user has not been told about
    printf "SELECT count(*) FROM alarm_events WHERE seen=0;\n" | sql
}

# Is the app's alarm sound playing right now?
APP_UID=""
sound_on() {
    local uid=$APP_UID
    [ -n "$uid" ] || uid=$(dev cmd package list packages -U "$PKG" | sed -E 's/.*uid:([0-9]+).*/\1/')
    dev "dumpsys audio | grep -E 'u/pid:$uid/[0-9]+ .*state:started.*(USAGE_ALARM|usage=4 )' > /dev/null"
}
sound_off() { ! sound_on; }

# ---- What Android says of the ring service: its foreground type, the audio focus, the services it refused ----
RING_SERVICE=com.mobilesentinel.SentinelForegroundService
# The system's record of the running ring service (Android 14 and up list its foreground service type in it).
ring_service_dump() { dev "dumpsys activity services $PKG/$RING_SERVICE" | tr -d '\r'; }
# The foreground service type of the ring service as a number, read from the `isForeground=true ... types=0x...` line of its record;
# empty when it is not in the foreground (Android 14 prints it as types=00000400, later versions as types=0x00000400). 1024 (0x400) is system exempted.
ring_service_type() {
    local hex
    hex=$(ring_service_dump | sed -nE 's/.*isForeground=true .*types=(0x)?([0-9a-fA-F]+).*/\2/p' | head -n 1)
    [ -z "$hex" ] || echo $((16#$hex))
}
# Whether this app holds audio focus now (the focus stack of the audio service lists the holder's package).
holds_audio_focus() { dev dumpsys audio | tr -d '\r' | sed -n '/Audio Focus stack/,/^$/p' | grep -q "pack: $PKG"; }
# The app's alarm player is started but muted (Android 17's background audio hardening, or a call).
alarm_player_muted() { dev dumpsys audio | tr -d '\r' | grep -E "u/pid:$APP_UID/[0-9]+ .*state:started.*(USAGE_ALARM|usage=4 )" | grep 'mutedState:' | grep -q -v 'mutedState:none'; }
# The lines of the log (stdin) that say Android refused the ring service its foreground type or its start.
FGS_REFUSED='ForegroundServiceTypeNotAllowedException|MissingForegroundServiceTypeException|ForegroundServiceStartNotAllowedException|SecurityException|startForeground failed'
fgs_refused_lines() { grep -E "$FGS_REFUSED" | grep -E "$PKG|startForeground failed|SentinelForegroundService"; }
# What is wrong with the ring service while it rings, as "; reason" parts (empty when nothing): the system lists it as a foreground service (on every version), from Android 14 with the
# system exempted type, and on no version did the log say Android refused it its type or its start.
ring_service_problems() {
    local type refused out=""
    ring_service_dump | grep -q 'isForeground=true' || out="$out; the system does not list the ring service as a foreground service"
    if [ "$(sdk_level)" -ge 34 ]; then
        type=$(ring_service_type)
        [ "$type" = 1024 ] || out="$out; the ring service's foreground type is '${type:-none}', not 1024 (0x400, system exempted)"
    fi
    refused=$(adb_ logcat -d -b all 2> /dev/null | tr -d '\r' | fgs_refused_lines | head -n 3)
    [ -z "$refused" ] || out="$out; Android refused the service: $refused"
    echo "$out"
}

# Milliseconds from the alarm being delivered until the sound plays, from the
# log (needs the log since the alarm). Empty when either line is missing.
ring_ms() {
    adb_ logcat -d -v epoch 2> /dev/null | tr -d '\r' | awk '
        /MobileSentinel.AlarmRx/ && /onReceive: instance=/ && !/#watchdog/ && !rx { rx = $1 }
        /MobileSentinel.FiringAudio/ && /playing / && !play { play = $1 }
        END { if (rx && play) printf "%d", (play - rx) * 1000 }'
}

# Milliseconds from the alarm's time T until the sound plays.
sound_after_t_ms() {
    adb_ logcat -d -v epoch 2> /dev/null | tr -d '\r' | awk -v t="$T" '
        /MobileSentinel.FiringAudio/ && /playing / && !play { play = $1 }
        END { if (play) printf "%d", (play - t) * 1000 }'
}

# Wait for the sound to stop; sets STOPPED_AT to seconds past T. Fails after `limit` seconds past T.
await_silence() {
    local limit=$1 n gone=0
    while :; do
        n=$(now_s)
        case "$n" in
            '' | *[!0-9]*)
                gone=$((gone + 1))
                [ "$gone" -lt 3 ] || { step_failed "await_silence: the device gave no time (date +%s) three times in a row"; return 1; }
                sleep 0.5 # lint-ok: a device that does not answer, bounded by the three tries
                continue
                ;;
        esac
        gone=0
        [ "$n" -gt $((T + limit)) ] && return 1
        if sound_off; then
            # Silent for good: the player that stalls hands over to the next sound, with a gap.
            sleep 1.5
            if sound_off; then
                STOPPED_AT=$((n - T))
                return 0
            fi
        fi
        sleep 0.1
    done
}

# Seconds from T until the sound starts, or empty after `limit` seconds past T.
await_sound() {
    local limit=${1:-30} n gone=0
    while :; do
        n=$(now_s)
        # No clock from the device three times in a row: it is not there, and the number below would be an error forever.
        case "$n" in
            '' | *[!0-9]*)
                gone=$((gone + 1))
                [ "$gone" -lt 3 ] || { step_failed "await_sound: the device gave no time (date +%s) three times in a row"; return 1; }
                sleep 0.5 # lint-ok: a device that does not answer, bounded by the three tries
                continue
                ;;
        esac
        gone=0
        [ "$n" -gt $((T + limit)) ] && return 1
        if sound_on; then
            SOUND_AT=$((n - T))
            return 0
        fi
        sleep 0.1
    done
}

# The sound is on and the app has taken it up. The app hears of the ring by a broadcast, which
# a starved emulator can hold for a while: the sound does not wait for it.
await_ring() { # id [seconds past T for the sound] [seconds from the sound for the app to take the ring up, 30]
    local takeup=${3:-30}
    RING_WHY=""
    if ! await_sound "${2:-30}"; then
        RING_WHY="did not ring: no sound within ${2:-30}s past T"
        return 1
    fi
    await_state "$1" firing "$takeup" && return 0
    # It rang. What did not happen is the app taking the ring up (its own state, then its screen): the main process says why.
    RING_WHY="rang (sound at +${SOUND_AT}s) but the app did not take the ring up in ${takeup}s: state=$(state "$1"), main process: $(main_process_state)"
    return 1
}
RING_WHY=""
# The main process as the system lists it (importance and process state), or gone, and whether it is frozen: a cached app
# is frozen 10 s after it went cached (Android 14 and up) and a broadcast that is queued for it is not delivered.
main_process_state() {
    local s
    s=$(dev "dumpsys activity lru | grep '$PKG/u'" | sed -nE "s/^ *#[0-9]+: *(.*) [0-9]+:${PKG//./\.}\/u.*/\1/p" | head -1)
    echo "${s:-gone}"
}

top_is_backup() { dev "dumpsys activity activities | grep -E 'topResumedActivity|ResumedActivity:' | head -1 | grep -q SentinelBackupActivity" > /dev/null; }
# The screen that asks for the unlock, on a phone that restarted and was not unlocked yet.
top_is_unlock() { dev "dumpsys activity activities | grep -E 'topResumedActivity|ResumedActivity:' | head -1 | grep -q SentinelUnlockActivity" > /dev/null; }
# The app's own screen, and not one of the SDK's, which are in the same package.
top_is_main() { dev "dumpsys activity activities | grep -E 'topResumedActivity|ResumedActivity:' | head -1 | grep -q '$PKG/$ACTIVITY'" > /dev/null; }
# What is on top, for a message.
top_activity() { dev "dumpsys activity activities | grep -E 'topResumedActivity|ResumedActivity:' | head -1 | sed -E 's/.* u0 ([^ ]+) .*/\\1/'"; }
user_unlocked() { dev "dumpsys user | grep -q RUNNING_UNLOCKED" > /dev/null; }

# The SDK's unlock screen is pressed with sdk_unlock_press, the PIN is typed with unlock_pin (system.sh).
# Android shows its unlock in the window of the notification shade.
unlock_has_focus() { focused_window | grep -q -E 'NotificationShade|Bouncer'; }
# The alarm's own unlock screen, once Android's unlock has given the focus back: a tap before that goes nowhere.
unlock_screen_has_focus() { focused_window | grep -q SentinelUnlockActivity; }
app_shell_answers() {
    kill -0 "$APP_PID" 2> /dev/null || open_app_shell
    sleep 0.3
    kill -0 "$APP_PID" 2> /dev/null && [ "$(as_app 'echo ok' 2> /dev/null)" = ok ]
}

# The backup screen's challenge (long presses) is done with backup_hold (system.sh).

top_is_app() { dev "dumpsys activity activities | grep -E 'topResumedActivity|ResumedActivity:' | head -1 | grep -q $PKG" > /dev/null; }
# The window that has the keys. `dumpsys window` opens with the report of the last ANR, which has
# a line like it from back then: only the displays part says what is so now.
focused_window() {
    local f
    # `2> /dev/null` on the device: dumpsys writes "Failed to write while dumping service" to its stderr when grep ends the pipe
    # early, and the device shell here joins stderr into the answer.
    f=$(dev "dumpsys window displays 2> /dev/null | grep -m1 mCurrentFocus")
    # Android 9 has no mCurrentFocus in the displays part: the one of the whole dump (the last, the ANR report has older ones).
    [ -n "$f" ] || f=$(dev "dumpsys window 2> /dev/null | grep mCurrentFocus | tail -n 1")
    echo "$f"
}
# The lines of a log (stdin) that say the app broke: a crash, or a class that cannot be found. On Android 9 three lines that the
# runtime and an app of the image write at info level every time are left out, and nothing else: the Slint helper's anonymous
# class for the Android 11 inset animation is resolved by name and not found (the pair of lines that ends in
# WindowInsetsAnimation$Callback; the helper only uses it from Android 11), and the image's Messages app, started in the
# background, does not find its own AppCompatViewInflater. A ClassNotFoundException for the helper itself, a crash, or the same
# lines on any other version stay.
BROKE_LINES='FATAL EXCEPTION|ClassNotFoundException|NoClassDefFoundError|Resources\$NotFoundException|InflateException'
BENIGN_ON_ANDROID_9='Rejecting re-init on previously-failed class java\.lang\.Class<dev\.slint\.android\.SlintAndroidJavaHelper\$1>: java\.lang\.NoClassDefFoundError: Failed resolution of: Landroid/view/WindowInsetsAnimation\$Callback;|Caused by: java\.lang\.ClassNotFoundException: Didn.t find class "android\.view\.WindowInsetsAnimation\$Callback" on path|I AppCompatDelegate: java\.lang\.ClassNotFoundException: androidx\.appcompat\.app\.AppCompatViewInflater'
broke_lines() {
    if [ "$(sdk_level)" -lt 29 ]; then
        grep -E "$BROKE_LINES" | grep -v -E "$BENIGN_ON_ANDROID_9"
    else
        grep -E "$BROKE_LINES"
    fi
}
# What the window toolkit says about a frame that failed (Android 9 takes the surface of a stopped activity away without telling the app, and the
# toolkit waits for the new window): one line in the results when the scenario saw it, with the time until the new window came, to read the gap
# off a run without its files.
surface_note() {
    local log failed came swaps
    log=$(adb_ logcat -d -s RustStdoutStderr:I 2> /dev/null | tr -d '\r')
    failed=$(printf '%s\n' "$log" | grep -c 'Drawing failed, waiting')
    [ "$failed" -gt 0 ] || return 0
    came=$(printf '%s\n' "$log" | grep -o 'A new window came [0-9]* ms after' | grep -o '[0-9][0-9]*' | tr '\n' ' ')
    swaps=$(adb_ logcat -d 2> /dev/null | grep -c 'Error swapping buffers')
    echo "NOTE  $CURRENT  SURFACE GAP failed frames: $failed, new window after (ms): [${came}], swap error lines in the log: $swaps" | tee -a "$RESULTS"
}
focus_in_app() { focused_window | grep -q "$PKG/"; }
armed_at_ms() { as_app "head -n 1 files/sentinel/armed/$1.armed 2>/dev/null"; }
os_has_alarm() { dev "dumpsys alarm | grep -qE '$PKG.*ALARM_DISPATCH|ALARM_DISPATCH.*$PKG|walarm\\*:com.mobilesentinel.ALARM_DISPATCH'" > /dev/null; }
# Android 10 has the old `media volume` command, Android 12 `cmd media_session volume`.
alarm_volume() {
    local v
    v=$({ dev cmd media_session volume --stream 4 --get 2> /dev/null
      dev media volume --stream 4 --get 2> /dev/null; } |
        grep -oE 'volume is [0-9]+' | grep -oE '[0-9]+' | sed -n 1p)
    # Android 11 has neither command printing it: the audio service's own report does.
    [ -n "$v" ] || v=$(dev dumpsys audio | sed -n '/- STREAM_ALARM:/,/streamVolume/p' | grep -oE 'streamVolume:[0-9]+' | grep -oE '[0-9]+' | sed -n 1p)
    echo "$v"
}
# Android 16 only listens to the first of these, Android 12 to the second, Android 10 to the third.
set_alarm_volume() {
    dev cmd audio set-volume 4 "$1" > /dev/null 2>&1
    dev cmd media_session volume --stream 4 --set "$1" > /dev/null 2>&1
    dev media volume --stream 4 --set "$1" > /dev/null 2>&1
    # Android 14 refuses those for the alarm stream (AppOps: "com.android.server.media" is no package of the shell's
    # uid): the audio service's own call, as the shell's package, works (setStreamVolume is transaction 12 there).
    if [ "$(alarm_volume)" != "$1" ] && [ "$(dev getprop ro.build.version.sdk | tr -d '
')" = 34 ]; then
        dev service call audio 12 i32 4 i32 "$1" i32 0 s16 com.android.shell > /dev/null 2>&1
    fi
}

# What the app saved in Downloads has a row in MediaStore. Removing only the file leaves it, and
# Android 10 then saves the next one of that name as "name (1).txt".
rm_download() {
    local name
    for name in "$@"; do
        dev rm -f "/sdcard/Download/$name"
        dev "content delete --uri content://media/external/downloads --where \"_display_name like '${name//\*/%}'\"" > /dev/null 2>&1
    done
}

set_zone() { dev cmd alarm set-timezone "$1" > /dev/null 2>&1; }

# The log is cleared as root as well on an emulator: the logd of Android 9 lets the shell clear only its own entries, so a plain
# `logcat -c` left every earlier scenario's lines in the log (msd28, 2026-11-25: s26 run 2 read the sound of run 1 and passed).
log_clear() {
    adb_ logcat -c "$@"
    if on_emulator; then adb_ shell "su 0 logcat -c $*" > /dev/null 2>&1; fi
    true
}

# ---- results ----
RESULTS="$OUT/results.txt"
CURRENT=""
SCENARIO_START=$SECONDS
scenario() {
    PAGE_WAITED=""
    ARM_AT="" ARM_TRACE=""
    CURRENT=$1${VARIANT:-}
    RETRY_NOTE=$RETRY_CARRY RETRY_CARRY=""
    SCENARIO_START=$SECONDS
    : > "$STEP_FAILED_FILE"
    echo
    echo "=== $CURRENT"
    still_ours || give_way
    if ! device_ok; then
        echo "device not responding, stopping the run"
        echo "STOP  $CURRENT  device not responding" >> "$RESULTS"
        exit 2
    fi
    chaos_hog_ensure
    # A dark screen fails everything after it, and says nothing about the app.
    if on_emulator && shells_open && [ "$(wakefulness)" != Awake ]; then
        note "the screen was off between scenarios: woken"
        wake
    fi
    # A phone's own app that stopped answering leaves its dialog over everything, and no touch gets through.
    if on_emulator && shells_open && focused_window | grep -q "Not Responding"; then
        note "a system app did not respond: its dialog is closed"
        dev am force-stop com.android.settings
        dev input keyevent KEYCODE_BACK
    fi
    log_clear
}
took() { echo "$((SECONDS - SCENARIO_START))s"; }
# No PASS after a step of the scenario failed (a tap that found no element, a touch that never arrived): the scenario goes on
# after a failed step, so the failure is kept (step_failed) and ends it here.
pass() {
    local failed=""
    [ ! -s "$STEP_FAILED_FILE" ] || failed=$(< "$STEP_FAILED_FILE")
    if [ -n "$failed" ]; then
        fail "a step failed, so this is no PASS (${1:-no text}): ${failed//$'
'/; }"
        return
    fi
    echo "PASS  $CURRENT  [$(took)] $1${RETRY_NOTE:+  (ASKED AGAIN: $RETRY_NOTE)}" | tee -a "$RESULTS"
}
# A scenario that asks again (a lost touch, a machine that used the limit up) says so in its result line, and a retry on a
# machine that was not starved is a finding: the host's load against its cores is read at that moment (a runner; a PC says
# "load unknown"). One line per use in retries.txt of the results, which the CI table lists.
RETRY_NOTE="" RETRY_CARRY=""
retry_used() { # what was asked again, and why
    local load cores verdict=unknown
    load=$(cut -d' ' -f1 /proc/loadavg 2> /dev/null)
    cores=$(nproc 2> /dev/null)
    if [ -n "$load" ] && [ -n "$cores" ]; then
        if awk -v l="$load" -v c="$cores" 'BEGIN { exit !(l >= c) }'; then verdict=starved; else verdict=NOT-STARVED; fi
    fi
    RETRY_NOTE="${RETRY_NOTE:+$RETRY_NOTE, }$1 [host load ${load:-?}/${cores:-?}: $verdict]"
    echo "$CURRENT | $1 | host load ${load:-?} of ${cores:-?} cores: $verdict" >> "$OUT/retries.txt"
    note "ASKED AGAIN: $1 (host load ${load:-?}/${cores:-?}: $verdict)"
}
# The log of what went wrong, right when it did. It takes a moment, so only then.
skip() {
    echo "SKIP  $CURRENT  [$(took)] $1" | tee -a "$RESULTS"
}
fail() {
    echo "FAIL  $CURRENT  [$(took)] $1${RETRY_NOTE:+  (ASKED AGAIN: $RETRY_NOTE)}" | tee -a "$RESULTS"
    evidence_snapshot fail "$CURRENT" "$1"
    write_log
}
note() { echo "      $1"; }
write_log() { adb_ logcat -d -t 30000 -b all -v time 2> /dev/null | grep -E "AlarmFree|MobileSentinel|Sentinel|AlarmKit|AlarmClass|alarmfree|ActivityTaskManager.*(fidderr|Background)|BackgroundActivity|AndroidRuntime|FATAL|am_anr|ANR in|WATCHDOG|Watchdog|system_server|audioserver|AudioFlinger|AudioService|Fatal signal" > "$OUT/$CURRENT.log"; anr_traces; app_story; }
# What the app itself says happened to its rings: its diagnostic log (ring started / stopped and how) and the outcomes it
# wrote to the history (times and outcomes only, no labels). Decides whether a ring that ended by itself was dismissed,
# missed, ended by the ring limit or by a restart.
app_story() {
    {
        echo "--- files/sentinel/diag.log"
        as_app "cat files/sentinel/diag.1.log files/sentinel/diag.log 2>/dev/null | tail -n 60"
        echo "--- right after arm"
        echo "$ARM_TRACE"
        echo "--- now: device clock $(now_s) host clock $(date +%s) T=${T:-?}; the system's alarms of the app"
        dev "dumpsys alarm | grep -E -A4 'Alarm\{.*$PKG'" | head -40
        echo "--- armed files"
        as_app 'for f in files/sentinel/armed/*; do echo "$f: $(head -c 300 "$f" | tr -s "[:space:]" " ")"; done'
        echo "--- alarm_events (alarm_id fire dismiss outcome)"
        printf 'SELECT alarm_id, fire_timestamp, dismiss_timestamp, outcome FROM alarm_events ORDER BY fire_timestamp DESC LIMIT 10;
' | sql
    } 2> /dev/null > "$OUT/$CURRENT.story.txt"
}
# What the system wrote about a not-responding app (stacks of its threads), kept with the log of a failed scenario.
anr_traces() {
    timeout 60 "$ADB" -s "$SERIAL" shell "su 0 sh -c 'tail -n +1 /data/anr/* 2>/dev/null'" 2> /dev/null | head -c 400000 > "$OUT/$CURRENT.anr.txt"
    [ -s "$OUT/$CURRENT.anr.txt" ] || rm -f "$OUT/$CURRENT.anr.txt"
    # Is the audio server alive, and has anything crashed (Android 11 on a runner: the audio policy service did not answer)?
    timeout 60 "$ADB" -s "$SERIAL" shell "getprop init.svc.audioserver; ps -A | grep -i -E 'audioserver|media'; logcat -d -b crash | tail -40; logcat -d -b all -s audioserver:* AudioFlinger:* AudioPolicyService:* | tail -40" 2> /dev/null > "$OUT/$CURRENT.audio.txt"
}

# One row of history, `$2` days ago.
history_row() { # id days_ago
    local at now at_s
    now=$(now_s)
    # 07:00 UTC of that day, but never in the future (today before 07:00 UTC): a period lists only what has happened.
    at_s=$(date -u -d "$(date -u -d "@$((now - $2 * 86400))" +%Y-%m-%d)T07:00:00Z" +%s)
    [ "$at_s" -le $((now - 600)) ] || at_s=$((now - 600))
    at=$(date -u -d "@$at_s" +%Y-%m-%dT%H:%M:%S+00:00)
    printf "INSERT INTO alarm_events (id, alarm_id, alarm_label, fire_timestamp, dismiss_timestamp, total_dismissal_time_ms, outcome, seen) VALUES ('%s', 'a', 'a', '%s', '%s', 0, 'solved', 1);\n" "$1" "$at" "$at" | sql
}
history_count() { printf "SELECT count(*) FROM alarm_events;\n" | sql; }

# The bottom bar: Alarms, History or Settings.
go_tab() { # Alarms / History / Settings: ends on that screen, or returns 1 and says which screen the app shows
    local want
    case "$1" in
        Alarms | Wekkers) want=0 ;; # Wekkers: the Dutch name of the tab, as s51 asks for it with the language on Dutch
        History) want=2 ;;
        *) want=3 ;;
    esac
    tap "$1" L 0.3 || return 1
    await_ui 8 "screen=$want" && return 0
    step_failed "go_tab $1: the app shows screen $(screen_no), not $want"
}

# Scroll the panel on top (or the screen) up by about a screen, as a finger does: 1100 px, from
# 1800 px as before, but from no lower than 80% of the window. On a window of 1920 px 1800 is in the
# gesture area at the bottom, where an upward swipe is the Home gesture and takes the app away; and
# a shorter swipe than 1100 px leaves rows of the editor below the window.
swipe_ys() { # scroll | back -> x y x y in device pixels
    local size w h from to
    size=$(window_size)
    w=$(echo "$size" | cut -d' ' -f1)
    h=$(echo "$size" | cut -d' ' -f2)
    case "$w$h" in *[!0-9]* | "") w=1080 h=1920 ;; esac
    from=$((h * 80 / 100))
    [ "$from" -le 1800 ] || from=1800
    to=$((from - 1100))
    [ "$to" -ge $((h * 4 / 100)) ] || to=$((h * 4 / 100))
    if [ "$1" = back ]; then
        echo "$((w / 2)) $to $((w / 2)) $from"
    else
        echo "$((w / 2)) $from $((w / 2)) $to"
    fi
}
sheet_scroll() {
    # shellcheck disable=SC2046
    finger_swipe $(swipe_ys scroll) 400
}
# A tap on what the text names, once it is clear of the bottom of the window: on a window with a
# navigation bar (3-button navigation) or a Done button that stays at the bottom of a panel, what is
# there takes the touch and the control does nothing. With "has" the text only has to be in it.
# The margin (default 100 px) is how far above the bottom edge it has to be.
tap_clear() { # text [has] [margin]
    local i y h find=where tapper=tap margin=${3:-100}
    [ "${2:-}" != has ] || { find=where_has; tapper=tap_has; }
    h=$(window_size | cut -d' ' -f2)
    case "$h" in '' | *[!0-9]*) h=1920 ;; esac
    for i in 1 2 3; do
        y=$($find "$1" | cut -d' ' -f2)
        case "$y" in '' | *[!0-9]*) ;; *) [ "$y" -lt $((h - margin)) ] && break ;; esac
        sheet_scroll
    done
    $tapper "$1" 0 0.5
}
# set_field for a field that may lie under the panel's pinned Done button (3-button navigation and a
# panel that is longer than the window): the panel is scrolled up first, from the gutter at its left
# edge, where no slider or field takes the swipe.
set_field_clear() { # n text
    local i f d h x1 y1 x2 y2
    h=$(window_size | cut -d' ' -f2)
    case "$h" in '' | *[!0-9]*) h=1920 ;; esac
    for i in 1 2 3; do
        f=$(ui inputs | grep -oE '"y":[0-9]+' | sed -n "$(($1 + 1))p" | tr -dc 0-9)
        d=$(where Done | cut -d' ' -f2)
        case "$d" in '' | *[!0-9]*) d=$((h - 200)) ;; esac
        case "$f" in '' | *[!0-9]*) break ;; esac
        [ "$f" -lt $((d - 80)) ] && break
        read -r x1 y1 x2 y2 <<< "$(swipe_ys scroll)"
        finger_swipe 26 "$y1" 26 "$y2" 400
    done
    set_field "$1" "$2"
}
# A short scroll: about a quarter of the window, where sheet_scroll's fling may take a screen and a half.
sheet_nudge() {
    local h
    h=$(window_size | cut -d' ' -f2)
    case "$h" in '' | *[!0-9]*) h=1920 ;; esac
    finger_swipe 540 $((h * 70 / 100)) 540 $((h * 45 / 100)) 700
}
# A row of a long list into the middle of the window, by short swipes (a fling carries a long one
# past it, by a different distance each time): there it is neither under the title nor under the
# bottom bar. With "has" the text only has to be in it.
centre_row() { # text [has]
    local i y h w find=where
    [ "${2:-}" != has ] || find=where_has
    h=$(window_size | cut -d' ' -f2)
    case "$h" in '' | *[!0-9]*) h=1920 ;; esac
    w=540
    for i in 1 2 3 4 5 6 7 8; do
        y=$($find "$1" | cut -d' ' -f2)
        case "$y" in
            '' | *[!0-9]*)
                # Not in the window: below it first, then above.
                if [ "$i" -le 4 ]; then
                    finger_swipe "$w" $((h * 70 / 100)) "$w" $((h * 45 / 100)) 700
                else
                    finger_swipe "$w" $((h * 45 / 100)) "$w" $((h * 70 / 100)) 700
                fi
                ;;
            *)
                if [ "$y" -gt $((h * 75 / 100)) ]; then
                    finger_swipe "$w" $((h * 70 / 100)) "$w" $((h * 50 / 100)) 700
                elif [ "$y" -lt $((h * 20 / 100)) ]; then
                    finger_swipe "$w" $((h * 45 / 100)) "$w" $((h * 65 / 100)) 700
                else
                    return 0
                fi
                ;;
        esac
        after_input
    done
    return 1
}
# Scroll the panel until this exact text (the n-th, or L for the last) is on screen.
scroll_to() { # text [which]
    local i
    for i in 1 2 3 4; do
        is_there "$1" "${2:-}" && return 0
        sheet_scroll
    done
    return 1
}
# Tap what the text names, scrolling the panel up first when it is not on screen yet.
# Up to four screens down: the settings list is longer than one (Help and feedback sits above Data).
tap_scrolling() { # text
    local i
    for i in 1 2 3 4; do
        wait_for 2 has_there "$1" && break
        sheet_scroll
    done
    tap_has "$1" 0 0.3
}
# Where a row ends and where the bar under its page starts ("row_bottom bar_top", device pixels), from the app's tree: the
# row is the element that says exactly the first text, the bar's top is the highest of the others that are on screen. "none"
# when the row or every bar text is missing.
row_and_bar() { # row-text bar-text...
    ui texts | python -I -c '
import json, sys
row, bars = sys.argv[1], sys.argv[2:]
items = json.loads(sys.stdin.read() or "[]")
def find(t):
    return next((e for e in items if e["t"] == t), None)
r = find(row)
tops = [e["y"] - e["h"] / 2 for e in map(find, bars) if e]
print("%d %d" % (r["y"] + r["h"] / 2, min(tops)) if r and tops else "none")
' "$@"
}
# Turn off a ring that has no challenge, through the app, and wait for the sound to end (TURN_OFF_WHY says what was seen when it did not).
# A tap that answered OK while the app still says it rings and still shows the button did not take (run 45218660851, Android 12, s63b:
# the keyboard of Android was up over the ring screen): the app is read first, and the tap is made once more with a NOTE that keeps
# what the app traced; a ring that goes on after that is the failure.
tap_turn_off() {
    TURN_OFF_WHY=""
    tap "Turn off" 0 0.3
    wait_for 8 sound_off && return 0
    if [ "$(sn ringing)" = true ] && is_there "Turn off"; then
        echo "NOTE  $CURRENT  the tap on Turn off did not end the ring (ringing=true, $(ui ready | grep -oE 'keyboard=[a-z]+')): tapped once more; the app traced: $(ui trace | tail -c 300)" | tee -a "$RESULTS" >&2
        tap "Turn off" 0 0.3
        wait_for 8 sound_off && return 0
        TURN_OFF_WHY="still ringing after turning it off twice"
    else
        TURN_OFF_WHY="still ringing after turning it off"
    fi
    return 1
}
# Tap a row of a page that scrolls under a bar of its own (the reliability screen: "Test alarm" or "Cancel the test alarm" stays at
# the bottom). The tree lists a row that is under the bar as well, with its middle behind the bar's button, and a tap there is the
# button's: the whole row has to be above the bar first. The bar's top is the highest of the bar texts (the arguments after the
# row's text) less 12 dp, the bar's own padding. The page is scrolled until the row is clear, six times at most, and no tap is
# made when it never is. The keyboard is put away first: a swipe that starts on it moves nothing.
tap_above_bar() { # row-text bar-text...
    local row=$1 i seen r_bottom="" top="" pad milli
    hide_keyboard
    milli=$(printf '%.0f' "$(window_size | cut -d' ' -f3)e3")
    pad=$((12 * ${milli:-2625} / 1000))
    for i in 1 2 3 4 5 6; do
        seen=$(row_and_bar "$@")
        case "$seen" in
            [0-9]*)
                r_bottom=${seen% *}
                top=${seen#* }
                [ "$r_bottom" -le $((top - pad)) ] && { tap_has "$row" 0 0.3; return; }
                ;;
        esac
        sheet_scroll
    done
    step_failed "no clear place to tap '$row': its bottom ${r_bottom:-none}, the bar's top ${top:-none} less $pad px, after six scrolls"
}
# A phone's keyboard stays up over a sheet's Done button: Back puts it away (an emulator has none).
# Asked twice: the input method's own dump can say it is hidden while it still covers the window (the Done button
# under it then takes a tap as a key: "#c0y6020", seen on Android 15), and the app's insets say how far it reaches.
keyboard_up() {
    dev dumpsys input_method | grep -q 'mInputShown=true' && return 0
    local px
    px=$(sn insets_bottom_px | cut -d. -f1)
    case "$px" in '' | *[!0-9]*) return 1 ;; esac
    [ "$px" -gt 400 ]
}
keyboard_down() { ! keyboard_up; }
# One BACK for each look that says keyboard=up. The keyboard can take seconds to go on a busy device, and a BACK sent while the
# first is still on its way, or after the keyboard went, reaches the app and closes the sheet it shows (editor::back): so the next
# BACK waits until the keyboard has had 8 s and is read as up again.
hide_keyboard() {
    local try
    for try in 1 2 3; do
        keyboard_up || return 0
        dev input keyevent KEYCODE_BACK
        after_input
        wait_for 8 keyboard_down && return 0
    done
    echo "NOTE  ${CURRENT:-?}  hide_keyboard: the keyboard was still up after three BACKs" | tee -a "$RESULTS" >&2
}
sheet_scroll_up() {
    # shellcheck disable=SC2046
    finger_swipe $(swipe_ys back) 400
}
