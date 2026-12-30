#!/bin/bash
# Usage: Scripts/e2e-system.sh <phone-udid> <watch-udid>
# The simulator's WCSession never delivers user info or files, so only the sender side is checked for them.
set -u
PHONE=$1 WATCH=$2 APP=dev.simrelay.demo WAPP=dev.simrelay.demo.watchkitapp
passed=0 failed=0
LP="$(xcrun simctl get_app_container "$PHONE" $APP data)/Documents/demo.log"
LW="$(xcrun simctl get_app_container "$WATCH" $WAPP data)/Documents/demo.log"
ok() { passed=$((passed + 1)); echo "  ok    $1"; }
bad() { failed=$((failed + 1)); echo "  FAIL  $1"; }
phone() { xcrun simctl spawn "$PHONE" notifyutil -p "$APP.$1"; }
watch() { xcrun simctl spawn "$WATCH" notifyutil -p "$APP.$1"; }
lines() { wc -l < "$1" 2> /dev/null || echo 0; }
start() { SP=$(lines "$LP") SW=$(lines "$LW"); }
log() { if [ "$1" = p ]; then tail -n +$((SP + 1)) "$LP"; else tail -n +$((SW + 1)) "$LW"; fi; }
seen() { for _ in $(seq 1 "${4:-100}"); do log "$1" | grep -qE "$2" && { ok "$3"; return; }; sleep 0.1; done; bad "$3 (no '$2' in $1: $(log "$1" | cut -d' ' -f2- | tr '\n' '|'))"; }

xcrun simctl terminate "$PHONE" $APP 2> /dev/null; xcrun simctl terminate "$WATCH" $WAPP 2> /dev/null
start
export SIMCTL_CHILD_SIM_RELAY_DISABLE=1
xcrun simctl launch "$PHONE" $APP > /dev/null & xcrun simctl launch "$WATCH" $WAPP > /dev/null & wait
seen p 'activated 2 SystemWatchSession' "phone uses WCSession"
seen w 'activated 2 SystemWatchSession' "watch uses WCSession"
sleep 3
phone fallbackStatus; watch fallbackStatus
seen p 'status .*reachable=true .*paired=true installed=true' "phone sees the watch app"
seen w 'status .*reachable=true' "watch sees the phone"
start
phone message; seen w 'message /counter' "phone message"
watch message; seen p 'message /counter' "watch message"
phone request; seen p 'reply echo .* ok=true' "phone request replied"
watch request; seen w 'reply echo .* ok=true' "watch request replied"
phone data; seen w 'data raw-' "phone data"
watch dataRequest; seen w 'reply data' "data request replied"
phone context; seen w 'context [0-9]+ date=true blob=3' "context"
phone userInfo; seen p 'finished userInfo 3 error=0' "user info finished" 200
phone file; seen p 'finished file error=0' "phone file finished" 100
watch file; seen w 'finished file error=0' "watch file finished" 100
phone limits; seen p 'limits done' "limits checked"; sleep 1
for item in 'message noise 66000' 'data noise 66000' 'data zeros 65537' 'context noise 263000'; do seen p "limit $item 7009" "limit: $item rejected"; done
[ "$(log p | grep -c ' limit ')" = 4 ] && ok "nothing else rejected" || bad "nothing else rejected"
phone oversize; seen p 'error oversize 7009' "oversize rejected"
phone unsupported; seen p 'error unsupported 7010' "unsupported type rejected"
echo "passed $passed, failed $failed"
[ $failed = 0 ]
