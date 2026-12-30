#!/bin/bash
# Usage: Scripts/e2e.sh <phone-udid> <watch-udid> [basics|lifecycle|faults ...]
set -u
cd "$(dirname "$0")/.."
PHONE=$1 WATCH=$2; shift 2
SUITES=${*:-basics lifecycle faults}
RELAY=${RELAY:-.build/debug/sim-relay}
PHONE_APP=dev.simrelay.demo WATCH_APP=dev.simrelay.demo.watchkitapp
TARGET=(--device "$PHONE" --bundle-id "$PHONE_APP")
PHONE_LOG="$(xcrun simctl get_app_container "$PHONE" $PHONE_APP data)/Documents/demo.log"
WATCH_LOG="$(xcrun simctl get_app_container "$WATCH" $WATCH_APP data)/Documents/demo.log"
passed=0 failed=0
P0=0 W0=0

ok() { passed=$((passed + 1)); echo "  ok    $1"; }
bad() { failed=$((failed + 1)); echo "  FAIL  $1"; }
relay() { "$RELAY" "$@" "${TARGET[@]}"; }
do_phone() { xcrun simctl spawn "$PHONE" notifyutil -p "$PHONE_APP.$1"; }
do_watch() { xcrun simctl spawn "$WATCH" notifyutil -p "$PHONE_APP.$1"; }
lines() { wc -l < "$1" 2>/dev/null || echo 0; }
mark() { relay mark > /dev/null; P0=$(lines "$PHONE_LOG"); W0=$(lines "$WATCH_LOG"); }
exits() { local want=$1 name=$2; shift 2; "$@" > /tmp/simrelay-e2e.$$ 2>&1; local got=$?; [ $got = "$want" ] && ok "$name" || bad "$name (exit $got, want $want: $(cat /tmp/simrelay-e2e.$$))"; rm -f /tmp/simrelay-e2e.$$; }
seen() {
  local side=$1 pattern=$2 name=$3 file start
  if [ "$side" = phone ]; then file=$PHONE_LOG start=$P0; else file=$WATCH_LOG start=$W0; fi
  for _ in $(seq 1 "${4:-50}"); do
    tail -n +$((start + 1)) "$file" 2>/dev/null | grep -qE "$pattern" && { ok "$name"; return; }
    sleep 0.1
  done
  bad "$name (no '$pattern'; got: $(tail -n +$((start + 1)) "$file" | cut -d' ' -f2- | tr '\n' '|'))"
}
unseen() {
  local file=$PHONE_LOG start=$P0; [ "$1" = watch ] && file=$WATCH_LOG start=$W0
  tail -n +$((start + 1)) "$file" | grep -qE "$2" && bad "$3" || ok "$3"
}
front() { xcrun simctl launch "$1" "$2" > /dev/null; }
fresh() {
  xcrun simctl terminate "$PHONE" $PHONE_APP 2> /dev/null; xcrun simctl terminate "$WATCH" $WATCH_APP 2> /dev/null
  "$RELAY" reset "${TARGET[@]}" > /dev/null
  front "$PHONE" $PHONE_APP & front "$WATCH" $WATCH_APP & wait
  exits 0 "both apps online" relay check --require phone,watch --timeout 15
  mark
}

basics() {
  echo "basics"; fresh
  do_phone message; exits 0 "phone message delivered" relay wait --path /counter --direction phone-to-watch
  seen watch 'message /counter [0-9]+ main=false' "watch got message off the main thread"
  do_watch message; exits 0 "watch message delivered" relay wait --path /counter --direction watch-to-phone
  do_phone request; exits 0 "phone request replied" relay wait --path /echo --direction phone-to-watch
  do_watch request; exits 0 "watch request replied" relay wait --path /echo --direction watch-to-phone
  seen phone 'reply echo .* ok=true' "phone got its reply"; seen watch 'reply echo .* ok=true' "watch got its reply"
  do_watch dataRequest; seen watch 'reply data' "data request replied"
  do_phone data; seen watch 'data raw-' "data message received"
  do_phone context; seen watch 'context [0-9]+ date=true blob=3' "context keeps plist types"
  do_phone userInfo; seen watch 'userInfo 3' "user info received"; seen phone 'finished userInfo 3 error=0' "sender told user info finished"
  [ "$(tail -n +$((W0 + 1)) "$WATCH_LOG" | grep -oE 'userInfo [0-9]' | tr -d '\n')" = "userInfo 1userInfo 2userInfo 3" ] && ok "user info order" || bad "user info order"
  do_phone file; seen watch 'file payload.bin ok=true' "phone file intact on watch" 100; seen phone 'finished file error=0 progress=1' "file progress completed"
  do_watch file; seen phone 'file payload.bin ok=true' "watch file intact on phone" 100
  do_phone oversize; seen phone 'error oversize 7009' "oversize message rejected"
  do_phone limits; seen phone 'limits done' "limits checked"; sleep 1
  [ "$(tail -n +$((P0 + 1)) "$PHONE_LOG" | sed -n 's/.* limit //p' | sort | tr '\n' '|')" = "context noise 263000 7009|data noise 66000 7009|data zeros 65537 7009|message noise 66000 7009|" ] && ok "limits match WCSession" || bad "limits match WCSession"
  do_phone unsupported; seen phone 'error unsupported 7010' "unsupported type rejected"
  mark; exits 1 "wait times out with 1" relay wait --path /never --timeout 0.5
  relay simulate offline > /dev/null; sleep 0.3; mark; do_phone message
  seen phone 'error message 7007' "offline simulation fails with notReachable"
  exits 1 "wait fails fast" relay wait --path /counter --timeout 5
  relay simulate delay 700 > /dev/null; mark; do_phone request; exits 1 "delay holds the message" relay wait --path /echo --timeout 0.4
  exits 0 "delayed message arrives" relay wait --path /echo; relay simulate online > /dev/null
}

lifecycle() {
  echo "lifecycle"; fresh
  sleep 0.5; mark; front "$WATCH" com.apple.NanoSettings; seen phone 'reachable false' "phone sees suspended watch as unreachable"
  sleep 3; unseen phone 'reachable true' "suspended watch does not flicker back online"; mark; do_phone message; seen phone 'error message 7007' "message to suspended watch fails"
  do_phone context; do_phone userInfo; sleep 1
  front "$WATCH" $WATCH_APP; seen watch 'context [0-9]+' "context delivered on return"; seen watch 'userInfo 3' "queued user info delivered on return"
  unseen watch 'message /counter' "failed message is not delivered late"

  mark; front "$PHONE" com.apple.Preferences; sleep 5; mark
  do_watch request; exits 0 "suspended phone woken for a request" relay wait --path /echo --direction watch-to-phone
  do_watch burst; seen watch 'burst done' "several round trips in one wake" 80
  sleep 5; mark; xcrun simctl terminate "$PHONE" $PHONE_APP; sleep 0.5
  do_watch request; exits 0 "terminated phone woken for a request" relay wait --path /echo --direction watch-to-phone
  seen phone 'launch' "phone process was started by the wake"
  relay auto-wake off > /dev/null; sleep 5; mark
  do_watch request; seen watch 'error request 7007' "auto-wake off makes phone unreachable"; relay auto-wake on > /dev/null

  xcrun simctl terminate "$PHONE" $PHONE_APP; xcrun simctl terminate "$WATCH" $WATCH_APP; relay reset > /dev/null
  front "$PHONE" $PHONE_APP; exits 0 "phone online alone" relay check --require phone --timeout 10; mark
  do_phone context; sleep 0.5; front "$WATCH" $WATCH_APP
  seen watch 'activated 2 .*received=[0-9]+' "context readable when activation completes"
  xcrun simctl terminate "$WATCH" $WATCH_APP; relay reset > /dev/null; mark; front "$WATCH" $WATCH_APP
  seen watch 'activated 2 .*received=none' "reset clears the received context"
}

faults() {
  echo "faults"; fresh
  do_phone silent; exits 0 "delivered stage without reply" relay wait --path /silent --stage delivered
  xcrun simctl terminate "$WATCH" $WATCH_APP; seen phone 'error silent 7011' "pending reply fails when watch dies"
  exits 2 "check --require reports missing watch with 2" relay check --require watch --timeout 0
  front "$WATCH" $WATCH_APP; exits 0 "watch reconnects" relay check --require watch --timeout 10
  mark; front "$WATCH" $WATCH_APP; xcrun simctl launch --terminate-running-process "$WATCH" $WATCH_APP > /dev/null
  exits 0 "relaunched watch online" relay check --require phone,watch --timeout 10; mark
  do_phone message; exits 0 "new process gets the message" relay wait --path /counter
  xcrun simctl terminate "$WATCH" $WATCH_APP
  SIMCTL_CHILD_SIM_RELAY_DISABLE=1 xcrun simctl launch "$WATCH" $WATCH_APP > /dev/null; sleep 1; mark
  do_watch fallbackStatus; seen watch 'session=SystemWatchSession' "disable switch uses WCSession"
  exits 2 "one-sided setup reported" relay check
  xcrun simctl terminate "$WATCH" $WATCH_APP
}

for suite in $SUITES; do $suite; done
echo "passed $passed, failed $failed"
[ $failed = 0 ]
