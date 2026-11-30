#!/bin/sh
# Runs the script and healthcheck from the compose file against a fake `ip`.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
COMPOSE="$ROOT/garroch-cf-edge-bypass/docker-compose.yml"
T=$(mktemp -d "${TMPDIR:-/tmp}/cf-edge-bypass.XXXXXX") || exit 1
PID=
trap '[ -n "$PID" ] && kill -9 "$PID" 2>/dev/null' EXIT
echo "work files: $T"
A=198.41.192.0/24; B=198.41.200.0/24
export STATE="$T/rules" CALLS="$T/calls"

# $$ in the compose file is a literal $ at run time.
extract() { ruby -ryaml -e 's = YAML.load_file(ARGV[0])["services"]["bypass"]; print eval(ARGV[1]).gsub("$$", "$")' "$COMPOSE" "$1"; }
extract 's["command"][2]' > "$T/run.sh" || exit 1
extract 's["healthcheck"]["test"][3]' > "$T/health.sh" || exit 1

# Fake busybox ip. STATE holds one "priority cidr" line per rule.
# Output format as printed by busybox 1.37: tab after the priority, trailing space.
mkdir "$T/bin"
cat > "$T/bin/ip" <<'FAKE'
#!/bin/sh
echo "$*" >> "$CALLS"
case "$1 $2" in
  "rule show")
    printf '0:\tfrom all lookup local \n'
    [ -n "${BLIND:-}" ] || while read -r p c; do printf '%s:\tfrom all to %s lookup main \n' "$p" "$c"; done < "$STATE" ;;
  "rule add")
    [ -z "${ADD_FAILS:-}" ] || exit 2
    echo "$8 $4" >> "$STATE" ;;
  "rule del")
    grep -qx "$8 $4" "$STATE" || exit 2
    awk -v l="$8 $4" '$0==l && !d {d=1; next} {print}' "$STATE" > "$STATE.n"; mv "$STATE.n" "$STATE" ;;
  *) exit 64 ;;
esac
FAKE
chmod +x "$T/bin/ip"; PATH="$T/bin:$PATH"; export PATH

FAILED=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want '$3', got '$2'"; FAILED=1; fi; }
count() { grep -cx "$1" "$STATE"; }
total() { wc -l < "$STATE" | tr -d ' '; }
adds()  { grep -c '^rule add' "$CALLS"; }
reset() { : > "$STATE"; : > "$CALLS"; }
start() { INTERVAL=$1 sh "$T/run.sh" > "$T/log" 2>&1 & PID=$!; }
# Sets RC to the exit code, or "hung" after about 5 seconds.
finish() {
  n=0
  while kill -0 "$PID" 2>/dev/null; do
    n=$((n+1)); [ $n -gt 50 ] && { kill -9 "$PID"; wait "$PID" 2>/dev/null; RC=hung; PID=; return; }
    sleep 0.1
  done
  wait "$PID"; RC=$?; PID=
}
stop() { kill -"${1:-TERM}" "$PID"; finish; }
failed_cleanly() { [ "$RC" != 0 ] && [ "$RC" != hung ] && echo yes || echo "no ($RC)"; }

reset; start 1; sleep 3.5
check "adds first range once"   "$(count "5000 $A")" 1
check "adds second range once"  "$(count "5000 $B")" 1
check "no repeat adds"          "$(adds)" 2
check "logs both adds"          "$(grep -c '^added ' "$T/log")" 2
awk -v l="5000 $A" '$0!=l' "$STATE" > "$STATE.n"; mv "$STATE.n" "$STATE"; sleep 2
check "restores a deleted rule" "$(count "5000 $A")" 1
stop
check "TERM exits 0"            "$RC" 0
check "TERM removes rules"      "$(total)" 0
check "logs both deletes"       "$(grep -c '^deleted ' "$T/log")" 2

reset; printf '5000 %s\n5000 %s\n' $A $B > "$STATE"; start 30; sleep 1
check "existing rules: no add"      "$(adds)" 0
printf '5000 %s\n' $A >> "$STATE"; stop
check "TERM is prompt during sleep" "$RC" 0
check "TERM removes duplicates"     "$(total)" 0

# A background job ignores INT in a non-interactive shell, so INT is checked in the source.
check "traps TERM and INT" "$(grep -c '^trap cleanup TERM INT$' "$T/run.sh")" 1

reset; BLIND=1; export BLIND; start 1; finish; unset BLIND
check "unseen rule: exits non-zero"   "$(failed_cleanly)" yes
check "unseen rule: nothing piles up" "$(total)" 0

reset; ADD_FAILS=1; export ADD_FAILS; start 1; finish; unset ADD_FAILS
check "failed add: exits non-zero"    "$(failed_cleanly)" yes

# Rules exist but the match misses them: the kernel refuses the add ("File exists").
reset; printf '5000 %s\n5000 %s\n' $A $B > "$STATE"
BLIND=1; ADD_FAILS=1; export BLIND ADD_FAILS; start 1; finish; unset BLIND ADD_FAILS
check "refused add: points at the listing" "$(grep -c "check 'ip rule show'" "$T/log")" 1
check "refused add: old rules left alone"  "$(total)" 2

health() { reset; printf "$1" > "$STATE"; sh "$T/health.sh" >/dev/null 2>&1 && echo healthy || echo unhealthy; }
check "health: both"           "$(health "5000 $A\n5000 $B\n")" healthy
check "health: first only"     "$(health "5000 $A\n")" unhealthy
check "health: second only"    "$(health "5000 $B\n")" unhealthy
check "health: none"           "$(health "")" unhealthy
check "health: wrong priority" "$(health "5000 $A\n5001 $B\n")" unhealthy

exit $FAILED
