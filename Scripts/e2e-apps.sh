#!/bin/bash
# Usage: Scripts/e2e-apps.sh <phone-udid> <watch-udid> [bundle-a] [bundle-b]
set -u
cd "$(dirname "$0")/.."
PHONE=$1 WATCH=$2 A=${3:-dev.simrelay.demo} B=${4:-dev.simrelay.demo2}
RELAY=${RELAY:-.build/debug/sim-relay}
passed=0 failed=0

ok() { passed=$((passed + 1)); echo "  ok    $1"; }
bad() { failed=$((failed + 1)); echo "  FAIL  $1"; }
relay() { local app=$1; shift; "$RELAY" "$@" --device "$PHONE" --bundle-id "$app"; }
phone() { xcrun simctl spawn "$PHONE" notifyutil -p "$1.$2"; }
watch() { xcrun simctl spawn "$WATCH" notifyutil -p "$1.$2"; }
show_phone() { xcrun simctl launch "$PHONE" "$1" > /dev/null; }
show_watch() { xcrun simctl launch "$WATCH" "$1.watchkitapp" > /dev/null; }
quit_phone() { xcrun simctl terminate "$PHONE" "$1" 2> /dev/null; }
quit_watch() { xcrun simctl terminate "$WATCH" "$1.watchkitapp" 2> /dev/null; }
exits() { local want=$1 name=$2 out got; shift 2; out=$("$@" 2>&1); got=$?; [ $got = "$want" ] && ok "$name" || bad "$name (exit $got, want $want: $out)"; }
same() { [ -n "$2" ] && [ "$2" = "$3" ] && ok "$1" || bad "$1 (sent: $(echo $2); received: $(echo $3))"; }
file() { case $1 in pa) echo "$LPA" ;; wa) echo "$LWA" ;; pb) echo "$LPB" ;; wb) echo "$LWB" ;; esac; }
lines() { wc -l < "$1" 2> /dev/null || echo 0; }
start() { SPA=$(lines "$LPA") SWA=$(lines "$LWA") SPB=$(lines "$LPB") SWB=$(lines "$LWB"); }
log() { local from; case $1 in pa) from=$SPA ;; wa) from=$SWA ;; pb) from=$SPB ;; wb) from=$SWB ;; esac; tail -n +$((from + 1)) "$(file "$1")" 2> /dev/null; }
values() { log "$1" | sed -nE "s/^[0-9.]+ $2.*/\\1/p"; }
seen() { for _ in $(seq 1 "${4:-80}"); do log "$1" | grep -qE "$2" && { ok "$3"; return; }; sleep 0.1; done; bad "$3 (no '$2' in $1: $(log "$1" | cut -d' ' -f2- | tr '\n' '|'))"; }
unseen() { log "$1" | grep -qE "$2" && bad "$3 (got: $(log "$1" | grep -E "$2" | head -3 | tr '\n' '|'))" || ok "$3"; }
LPA="$(xcrun simctl get_app_container "$PHONE" "$A" data)/Documents/demo.log"
LWA="$(xcrun simctl get_app_container "$WATCH" "$A.watchkitapp" data)/Documents/demo.log"
LPB="$(xcrun simctl get_app_container "$PHONE" "$B" data)/Documents/demo.log"
LWB="$(xcrun simctl get_app_container "$WATCH" "$B.watchkitapp" data)/Documents/demo.log"
received='^[0-9.]+ (message|request|data|dataRequest|context|userInfo|file) '

for app in "$A" "$B"; do quit_phone "$app"; quit_watch "$app"; relay "$app" reset > /dev/null; relay "$app" simulate online > /dev/null; relay "$app" auto-wake on > /dev/null; done

echo "app A in front, app B suspended"
show_phone "$B" & show_watch "$B" & wait
exits 0 "B online" relay "$B" check --require phone,watch --timeout 15
show_phone "$A" & show_watch "$A" & wait
exits 0 "A online" relay "$A" check --require phone,watch --timeout 15
sleep 1; start
phone "$A" request; watch "$A" request; phone "$A" message; phone "$A" context; phone "$A" userInfo; phone "$A" file; watch "$A" file
seen wa 'file payload.bin ok=true' "A phone file reaches watch A" 150
seen pa 'file payload.bin ok=true' "A watch file reaches phone A" 150
seen wa 'userInfo 3' "A user info reaches watch A"
same "A phone request reaches watch A" "$(values pa 'reply echo ([0-9]+) ok=true')" "$(values wa 'request \/echo ([0-9]+)')"
same "A watch request reaches phone A" "$(values wa 'reply echo ([0-9]+) ok=true')" "$(values pa 'request \/echo ([0-9]+)')"
unseen wb "$received" "watch B receives nothing"; unseen pb "$received" "phone B receives nothing"

echo "phone shows A, watch shows B"
show_watch "$B"; exits 0 "watch B online" relay "$B" check --require watch --timeout 10
sleep 1; start; relay "$A" mark > /dev/null; relay "$B" mark > /dev/null
watch "$B" burst & phone "$A" message & wait
phone "$A" context; phone "$A" userInfo; phone "$A" file
seen wb 'burst done' "B wakes its own phone app and gets every reply"
same "B requests reach phone B" "5 4 3 2 1" "$(echo $(values pb 'request \/echo ([0-9]+)'))"
unseen pa "$received" "phone A receives nothing from watch B"
seen pa 'error message 7007' "A message fails while watch A is suspended"
sleep 1; unseen wb "$received" "A queue does not leak to watch B"
exits 0 "wait on B sees B" relay "$B" wait --path /echo --direction watch-to-phone --timeout 1
exits 1 "wait on A does not see B" relay "$A" wait --path /echo --timeout 0.5
exits 64 "ambiguous session needs --bundle-id" "$RELAY" mark --device "$PHONE"
sent=$(values pa 'sent context ([0-9]+)')
show_watch "$A"; seen wa 'file payload.bin ok=true' "A queue delivered when watch A returns" 150
same "A context reaches watch A" "$sent" "$(values wa 'context ([0-9]+)')"
same "A user info once and in order" "1 2 3" "$(echo $(values wa 'userInfo ([0-9])'))"

echo "scoped controls"
show_phone "$B"; show_watch "$B"; exits 0 "B online again" relay "$B" check --require phone,watch --timeout 10
sleep 0.5; start; relay "$A" simulate offline > /dev/null; relay "$A" auto-wake off > /dev/null
phone "$B" context; phone "$B" request; seen pb 'reply echo .* ok=true' "A offline does not affect B"
seen wb 'context [0-9]+' "B context delivered"; relay "$A" reset > /dev/null; relay "$A" simulate online > /dev/null
quit_watch "$B"; start; show_watch "$B"; seen wb 'activated 2 .*received=[0-9]+' "resetting A keeps B's context"
quit_watch "$A"; start; show_watch "$A"; seen wa 'activated 2 .*received=none' "A's context is cleared"

echo "wake"
relay "$A" auto-wake on > /dev/null
xcrun simctl launch "$PHONE" com.apple.Preferences > /dev/null; sleep 5; start
watch "$A" request; seen wa 'reply echo .* ok=true' "suspended phone A woken"; unseen pb . "phone B stays asleep"
show_watch "$B"; sleep 5; start
watch "$B" request; seen wb 'reply echo .* ok=true' "suspended phone B woken"; unseen pa . "phone A stays asleep"
sleep 5; quit_phone "$A"; quit_phone "$B"; sleep 0.5; start
watch "$B" request; seen wb 'reply echo .* ok=true' "terminated phone B launched"; seen pb launch "phone B process started"
unseen pa . "phone A is not launched"

echo "passed $passed, failed $failed"
[ $failed = 0 ]
