#!/bin/bash
# Usage: Scripts/e2e-pairs.sh <phone-a> <watch-a> <phone-b> <watch-b>
set -u
cd "$(dirname "$0")/.."
PA=$1 WA=$2 PB=$3 WB=$4
RELAY=${RELAY:-.build/debug/sim-relay}
APP=dev.simrelay.demo WAPP=dev.simrelay.demo.watchkitapp
passed=0 failed=0

ok() { passed=$((passed + 1)); echo "  ok    $1"; }
bad() { failed=$((failed + 1)); echo "  FAIL  $1"; }
relay() { local device=$1; shift; "$RELAY" "$@" --device "$device" --bundle-id $APP; }
post() { xcrun simctl spawn "$1" notifyutil -p "$APP.$2"; }
exits() { local want=$1 name=$2 out got; shift 2; out=$("$@" 2>&1); got=$?; [ $got = "$want" ] && ok "$name" || bad "$name (exit $got, want $want: $out)"; }
same() { [ -n "$2" ] && [ "$2" = "$3" ] && ok "$1" || bad "$1 (sent: $(echo $2); received: $(echo $3))"; }
launch() { xcrun simctl launch "$1" "$2" > /dev/null; }
quit() { xcrun simctl terminate "$1" "$2" 2> /dev/null; }
LPA="$(xcrun simctl get_app_container "$PA" $APP data)/Documents/demo.log"
LWA="$(xcrun simctl get_app_container "$WA" $WAPP data)/Documents/demo.log"
LPB="$(xcrun simctl get_app_container "$PB" $APP data)/Documents/demo.log"
LWB="$(xcrun simctl get_app_container "$WB" $WAPP data)/Documents/demo.log"
lines() { wc -l < "$1" 2> /dev/null || echo 0; }
start() { SPA=$(lines "$LPA") SWA=$(lines "$LWA") SPB=$(lines "$LPB") SWB=$(lines "$LWB"); }
log() { case $1 in pa) tail -n +$((SPA + 1)) "$LPA" ;; wa) tail -n +$((SWA + 1)) "$LWA" ;; pb) tail -n +$((SPB + 1)) "$LPB" ;; wb) tail -n +$((SWB + 1)) "$LWB" ;; esac; }
values() { log "$1" | sed -nE "s/^[0-9.]+ $2.*/\\1/p" | sort; }
seen() { for _ in $(seq 1 "${4:-80}"); do log "$1" | grep -qE "$2" && { ok "$3"; return; }; sleep 0.1; done; bad "$3 (no '$2' in $1)"; }
unseen() { log "$1" | grep -qE "$2" && bad "$3" || ok "$3"; }

for pair in "$PA $WA" "$PB $WB"; do set -- $pair; quit "$1" $APP; quit "$2" $WAPP; relay "$1" reset > /dev/null; done
launch "$PA" $APP & launch "$WA" $WAPP & launch "$PB" $APP & launch "$WB" $WAPP & wait
exits 0 "pair A online" relay "$PA" check --require phone,watch --timeout 15
exits 0 "pair B online" relay "$PB" check --require phone,watch --timeout 15

echo "concurrent traffic"; start
for _ in 1 2 3 4 5; do
  post "$PA" request & post "$PB" request & post "$WA" request & post "$WB" request & wait
  post "$PA" context & post "$PB" context & wait
done
post "$PA" file & post "$PB" file & post "$WA" file & post "$WB" file & post "$PA" userInfo & post "$PB" userInfo & wait
for side in pa wa pb wb; do seen $side 'file payload.bin ok=true' "file intact on $side" 150; done
sleep 1
same "A phone requests reach only watch A" "$(values pa 'reply echo ([0-9]+) ok=true')" "$(values wa 'request \/echo ([0-9]+)')"
same "B phone requests reach only watch B" "$(values pb 'reply echo ([0-9]+) ok=true')" "$(values wb 'request \/echo ([0-9]+)')"
same "A watch requests reach only phone A" "$(values wa 'reply echo ([0-9]+) ok=true')" "$(values pa 'request \/echo ([0-9]+)')"
same "B watch requests reach only phone B" "$(values wb 'reply echo ([0-9]+) ok=true')" "$(values pb 'request \/echo ([0-9]+)')"
same "latest context A" "$(log pa | sed -nE 's/.* sent context ([0-9]+)/\1/p' | tail -1)" "$(log wa | sed -nE 's/^[0-9.]+ context ([0-9]+).*/\1/p' | tail -1)"
same "latest context B" "$(log pb | sed -nE 's/.* sent context ([0-9]+)/\1/p' | tail -1)" "$(log wb | sed -nE 's/^[0-9.]+ context ([0-9]+).*/\1/p' | tail -1)"
for side in wa wb; do same "user info once and in order on $side" "1 2 3" "$(log $side | sed -nE 's/^[0-9.]+ userInfo ([0-9])/\1/p' | tr '\n' ' ' | sed 's/ $//')"; done
for side in pa wa pb wb; do unseen $side ' error ' "no errors on $side"; done

echo "scoped controls"; start
relay "$PA" simulate offline > /dev/null; relay "$PB" mark > /dev/null; sleep 0.3
post "$PA" message & post "$PB" message & wait
seen pa 'error message 7007' "offline simulation affects A"
relay "$PA" mark > /dev/null
exits 0 "B still delivers, and marking A keeps B's cursor" relay "$PB" wait --path /counter --direction phone-to-watch --timeout 3
relay "$PA" simulate online > /dev/null
relay "$PB" reset > /dev/null; quit "$WA" $WAPP; quit "$WB" $WAPP; start
launch "$WA" $WAPP & launch "$WB" $WAPP & wait
seen wa 'activated 2 .*received=[0-9]+' "resetting B keeps A's context"
seen wb 'activated 2 .*received=none' "B's context is cleared"

echo "wake"
launch "$PA" com.apple.Preferences & launch "$PB" com.apple.Preferences & wait
sleep 5; start
post "$WA" request; seen wa 'reply echo .* ok=true' "A phone woken"
unseen pb '.' "B phone stays asleep"
sleep 5; start
post "$WA" request & post "$WB" request & wait
seen wa 'reply echo .* ok=true' "A phone woken together with B"
seen wb 'reply echo .* ok=true' "B phone woken together with A"

echo "passed $passed, failed $failed"
[ $failed = 0 ]
