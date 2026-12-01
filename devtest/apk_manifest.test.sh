#!/bin/bash
# The foreground service the built APK declares, read from the APK itself: the ring service is a system exempted (alarm) service,
# and nothing in the manifest says media playback (Google Play rejected that for an alarm that rings by itself).
# PASS or FAIL per case. Usage: bash devtest/apk_manifest.test.sh [apk]    (default build/alarmfree-slint-debug.apk; no APK is a SKIP, a FAIL with REQUIRE=1, which the CI build job sets)
here=$(cd "${BASH_SOURCE[0]%/*}" && pwd)
apk=${1:-$here/../build/alarmfree-slint-debug.apk}
bad=0
verdict() { # name ok detail
    if [ "$2" = 1 ]; then echo "PASS  $1"; else echo "FAIL  $1  $3"; bad=1; fi
}
aapt=$(ls "${ANDROID_HOME:-$LOCALAPPDATA/Android/Sdk}"/build-tools/*/aapt2* 2> /dev/null | sort -V | tail -1)
if [ ! -f "$apk" ] || [ -z "$aapt" ]; then
    if [ -n "${REQUIRE:-}" ]; then echo "FAIL  no APK ($apk) or no aapt2"; exit 1; fi
    echo "SKIP  no APK ($apk) or no aapt2: build it with ./build.sh first"
    exit 0
fi
perms=$("$aapt" dump permissions "$apk" 2> /dev/null | tr -d '\r')
tree=$("$aapt" dump xmltree --file AndroidManifest.xml "$apk" 2> /dev/null | tr -d '\r')
SERVICE=com.mobilesentinel.SentinelForegroundService

# The attribute of the element named $1 (an android:name) in the manifest tree: the text after the "=" of the line.
service_attr() { # class attribute
    printf '%s\n' "$tree" | awk -v cls="$1" -v attr="$2" '
        /^ *E: / { in_el = 0; indent = match($0, /E:/) }
        index($0, "android:name") && index($0, "\"" cls "\"") { in_el = 1 }
        in_el && index($0, "android:" attr "(") { sub(/^[^=]*=/, ""); print; exit }'
}

verdict "the permission list is read" "$([ -n "$perms" ] && echo 1)" "aapt2 gave no permissions for $apk"
verdict "FOREGROUND_SERVICE_SYSTEM_EXEMPTED is declared" "$(printf '%s\n' "$perms" | grep -q "name='android.permission.FOREGROUND_SERVICE_SYSTEM_EXEMPTED'" && echo 1)" "not in the manifest"
verdict "FOREGROUND_SERVICE_MEDIA_PLAYBACK is not declared" "$(printf '%s\n' "$perms" | grep -q "MEDIA_PLAYBACK" || echo 1)" "still in the manifest"
# aapt2 prints the value as 0x00000400 (a flag set); older ones as (type 0x11)0x400 or in decimal.
number() { local v=${1##*)}; [ -n "$v" ] && echo $((v)) 2> /dev/null; }
types=$(printf '%s\n' "$tree" | grep -o 'foregroundServiceType([^=]*)=.*' | sed 's/^[^=]*=//')
others=""
for t in $types; do [ "$(number "$t")" = 1024 ] || others="$others $t"; done
verdict "every foreground service type in the manifest is system exempted (0x400), none is media playback" "$([ -n "$types" ] && [ -z "$others" ] && echo 1)" "types: $types"
type=$(service_attr "$SERVICE" foregroundServiceType)
verdict "the ring service is declared with type 0x400 (systemExempted)" "$([ "$(number "$type")" = 1024 ] && echo 1)" "got '$type'"
exit $bad
