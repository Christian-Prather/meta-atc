#!/usr/bin/env bash
# tests/atc-os-slot-delta_test.sh
#
# Behavioural test for atc-os-slot-delta, which turns on the OS slot delta
# before each start of atcd. It runs the real script against a fake atcd that
# keeps the setting in a file.
#
# Each case then runs again on a copy of the script with one planted fault, and
# must fail with its own text. A case that cannot fail is not coverage. All the
# runs are concurrent, because some of them wait for a real time limit.
#
# The answers of the fake are the answers of atcd 0.2.6 (it does not know the
# setting) and of nightly 0.2.7-rc.202612180801 (it knows the setting), with one
# exception. The text of get-error is not from atcd: that case needs an answer
# that the script does not know.
#
# Usage: atc-os-slot-delta_test.sh <path-to-atc-os-slot-delta>
# shellcheck disable=SC2016  # the sed expressions hold literal shell text
set -euo pipefail

SCRIPT="${1:?usage: atc-os-slot-delta_test.sh <script>}"
[ -f "$SCRIPT" ] || {
  echo "FAIL: no script at $SCRIPT" >&2
  exit 1
}
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# The store of the fake is a directory:
#   knows   exists when this atcd knows the setting
#   db      exists when the store has a settings database
#   row     the stored value
#   calls   each verb that ran
# and these files make one verb fail:
#   get-error    `get` fails with an answer that the script does not know
#   get-hangs    `get` gives no answer for 20 s
#   set-delay    seconds that `set` takes before it writes
#   set-killed   `set` dies from a signal before it writes
#   locked       another process holds the database: `get` works, `set` fails
cat > "$tmp/atcd" << 'EOF'
#!/bin/sh
key=os_update.slot_delta
unknown='ATC-E0532: unknown device setting \"os_update.slot_delta\". Run `atcd settings ls` for the keys'
case "$*" in
  "--json settings get $key --store-root "*) verb=get store="$6" ;;
  "settings set $key=true --store-root "*) verb=set store="$5" ;;
  "settings unset $key --store-root "*) verb=unset store="$5" ;;
  *)
    echo "fake atcd: unexpected arguments: $*" >&2
    exit 64
    ;;
esac
echo "$verb" >> "$store/calls"
case "$verb" in
  get)
    [ ! -e "$store/get-hangs" ] || exec sleep 20
    if [ -e "$store/get-error" ]; then
      echo '{"exit_code":1,"message":"an answer of another atcd","ok":false}'
      exit 1
    elif [ ! -e "$store/knows" ]; then
      printf '%s\n' "{\"exit_code\":1,\"message\":\"$unknown\",\"ok\":false}"
      exit 1
    elif [ ! -e "$store/db" ]; then
      printf '%s\n' "{\"exit_code\":1,\"message\":\"the store at $store has no settings yet: no atcd that keeps its settings in the store has started on it\",\"ok\":false}"
      exit 1
    elif [ -e "$store/row" ]; then
      echo "{\"channel\":null,\"key\":\"$key\",\"ok\":true,\"source\":\"stored\",\"value\":\"$(cat "$store/row")\"}"
    else
      echo "{\"channel\":null,\"key\":\"$key\",\"ok\":true,\"source\":\"default\",\"value\":\"false\"}"
    fi
    ;;
  set)
    [ ! -e "$store/set-killed" ] || kill -KILL $$
    [ ! -e "$store/set-delay" ] || sleep "$(cat "$store/set-delay")"
    if [ ! -e "$store/knows" ]; then
      echo 'error: ATC-E0532: unknown device setting "os_update.slot_delta". Run `atcd settings ls` for the keys' >&2
      exit 1
    fi
    if [ -e "$store/locked" ]; then
      echo "error: open store at $store: ATC-E0101: SQLite: database is locked: database is locked: Error code 5: database is locked" >&2
      exit 1
    fi
    : > "$store/db"
    echo true > "$store/row"
    echo "set $key for the device. It takes effect at atcd's next restart."
    ;;
  unset)
    : > "$store/db"
    rows=0
    [ ! -e "$store/row" ] || rows=1
    rm -f "$store/row"
    echo "removed $rows row(s) for the device."
    ;;
esac
EOF
chmod +x "$tmp/atcd"

# A `timeout` that writes "<verb> <limit>" to the store, and then runs the real
# one.
mkdir "$tmp/bin"
cat > "$tmp/bin/timeout" << 'EOF'
#!/bin/sh
case "$*" in
  *" settings get "*) verb=get ;;
  *" settings set "*) verb=set ;;
  *) verb=other ;;
esac
echo "$verb $3" >> "$ATCD_STORE_ROOT/limits"
exec "$REAL_TIMEOUT" "$@"
EOF
chmod +x "$tmp/bin/timeout"
REAL_TIMEOUT="$(command -v timeout)"
export REAL_TIMEOUT

# Each case is a function with these two globals: $script, the script to run,
# and $store, the store of the fake, which is new and holds an empty database.
# `must` and `run_script` end the case at the first failure.
must() { # <failure text> <command...>
  local text="$1"
  shift
  "$@" || {
    echo "$text"
    exit 1
  }
}

# One start of atcd. atcd must start after each outcome, so each case needs
# exit 0. The text that the script logs goes to $store/log.
run_script() {
  local status=0
  PATH="$tmp/bin:$PATH" ATCD_BIN="$tmp/atcd" ATCD_STORE_ROOT="$store" sh "$script" > "$store/log" 2>&1 || status=$?
  must "the script exits $status, not 0" [ "$status" = 0 ]
}

row_is() { [ "$(cat "$store/row" 2> /dev/null || echo none)" = "$1" ]; }
logs() { grep -qE -- "$1" "$store/log"; }
limit_of() { sed -n "s/^$1 //p" "$store/limits"; }
never_called() { ! grep -qx -- "$1" "$store/calls"; }

case_no_row() {
  run_script
  must "a store with no row does not get true" row_is true
}
case_new_store() {
  rm "$store/db"
  run_script
  must "a new store does not get true" row_is true
}
case_explicit_false() {
  echo false > "$store/row"
  run_script
  run_script
  must "an explicit false does not stay false" row_is false
}
case_old_atcd() {
  rm "$store/knows"
  echo true > "$store/row"
  run_script
  must "an atcd that does not know the setting keeps the row" row_is none
}
case_old_then_new() {
  rm "$store/knows"
  run_script
  must "an atcd that does not know the setting got a row" row_is none
  : > "$store/knows"
  run_script
  must "an atcd update does not turn the setting on" row_is true
}
case_killed_set() {
  : > "$store/set-killed"
  run_script
  must "a killed set left a row" row_is none
  rm "$store/set-killed"
  run_script
  must "the start after a killed set does not write true" row_is true
}
case_other_error() {
  : > "$store/get-error"
  run_script
  must "an answer that the script does not know makes a change" never_called set
  must "an answer that the script does not know makes a change" never_called unset
  must "an answer that the script does not know is not in the log" \
    logs 'no change; get exited 1: .*an answer of another atcd'
}
# GNU and BusyBox timeout exit 137 after a KILL, and uutils exits 124. A `get`
# that runs to its end exits 0.
case_hung_get() {
  : > "$store/get-hangs"
  run_script
  must "a hung get does not end at its limit" logs 'no change; get exited [1-9][0-9]*:'
}
case_slow_set() {
  echo 15 > "$store/set-delay"
  run_script
  must "a set of 15 s does not write the row" row_is true
}
case_killed_set_log() {
  : > "$store/set-killed"
  run_script
  must "the log of a killed set has no exit code" logs 'set exited [1-9][0-9]*:'
}
case_locked_set() {
  : > "$store/locked"
  run_script
  must "a set on a locked store left a row" row_is none
  must "the log of a set on a locked store does not have the answer of atcd" \
    logs 'set exited 1: error: open store at .*database is locked'
  rm "$store/locked"
  run_script
  must "the start after a locked store does not write true" row_is true
}
# A slow device needs time for the read. 10 s is the limit that the README names.
case_get_limit() {
  run_script
  must "the limit of get is below 10 s" [ "$(limit_of get)" -ge 10 ]
}
# systemd stops an ExecStartPre after 90 s and then does not start atcd, also
# with the "-" prefix. One command runs both verbs.
case_total_limit() {
  run_script
  must "the limits of get and set are not below the 90 s of systemd" \
    [ "$(($(limit_of get) + $(limit_of set)))" -lt 90 ]
}

# $1 the script, $2 the case. Print the failure text, and exit 1 on a failure.
run_case() (
  script="$1"
  store="$(mktemp -d "$tmp/store.XXXXXX")"
  : > "$store/knows"
  : > "$store/db"
  : > "$store/calls"
  "case_$2"
)

names=()
pids=()
# $1 the case, $2 its description. Run the case on the real script.
check() {
  names+=("$2")
  run_case "$SCRIPT" "$1" > "$tmp/out.${#pids[@]}" 2>&1 &
  pids+=("$!")
}
# $1 the case, $2 the fault, $3 the text the case must fail with, $4 the sed
# expression that plants the fault.
mutate() {
  local n="${#pids[@]}"
  names+=("$2 is caught")
  sed "$4" "$SCRIPT" > "$tmp/script.$n"
  (
    if cmp -s "$SCRIPT" "$tmp/script.$n"; then
      echo "the mutation matched nothing, so this case tests nothing"
      exit 1
    fi
    if got="$(run_case "$tmp/script.$n" "$1" 2>&1)"; then
      echo "the case passed on the faulty script"
      exit 1
    fi
    echo "$got"
    [ "$got" = "$3" ] || {
      echo "expected: $3"
      exit 1
    }
  ) > "$tmp/out.$n" 2>&1 &
  pids+=("$!")
}

check no_row "a store with no row gets true"
mutate no_row "a script without the default branch" \
  "a store with no row does not get true" \
  '/"default"/d'

check new_store "a new store gets true"
mutate new_store "a script without the branch for a new store" \
  "a new store does not get true" \
  '/has no settings yet/d'

check explicit_false "an explicit false stays false over two runs"
mutate explicit_false "a script that writes over a stored value" \
  "an explicit false does not stay false" \
  '/"stored"/s/exit 0 ;;/verb=set arg="$KEY=true" ;;/'

check old_atcd "an atcd that does not know the setting loses the row"
mutate old_atcd "a script without the unset branch" \
  "an atcd that does not know the setting keeps the row" \
  '/unknown device setting/d'

check old_then_new "the old atcd and then the new one gives true"
mutate old_then_new "a marker at the first run" \
  "an atcd update does not turn the setting on" \
  's|^set -u$|&\n[ ! -e "$ATCD_STORE_ROOT/marker" ] \|\| exit 0\n: > "$ATCD_STORE_ROOT/marker"|'

check killed_set "a killed set leaves no row, and the next start writes true"
mutate killed_set "a marker before set" \
  "the start after a killed set does not write true" \
  's|^out="$(atcd 60 .*$|[ ! -e "$ATCD_STORE_ROOT/marker" ] \|\| exit 0\n: > "$ATCD_STORE_ROOT/marker"\n&|'

check other_error "an answer that the script does not know changes nothing"
mutate other_error "a script that writes after any other answer" \
  "an answer that the script does not know makes a change" \
  '/no change; get exited/,/exit 0/s/exit 0/verb=set arg="$KEY=true"/'

check hung_get "a hung get ends at its limit"
mutate hung_get "a script without a time limit" \
  "a hung get does not end at its limit" \
  's/timeout -s KILL "$limit" //'

check slow_set "a set of 15 s still writes the row"
mutate slow_set "a limit of 10 s on set" \
  "a set of 15 s does not write the row" \
  's/atcd 60 settings/atcd 10 settings/'

check killed_set_log "the log of a killed set has its exit code"
mutate killed_set_log "a log line without the exit code" \
  "the log of a killed set has no exit code" \
  's/\$verb exited \$?:/$verb exited:/'

check locked_set "a locked store gets no row, and the next start writes true"
mutate locked_set "a script that does not log the answer of atcd" \
  "the log of a set on a locked store does not have the answer of atcd" \
  's/ 2>&1$//'

check get_limit "get has at least 10 s"
mutate get_limit "a limit of 1 s on get" \
  "the limit of get is below 10 s" \
  's/atcd 10 --json/atcd 1 --json/'

check total_limit "get and set end before the 90 s of systemd"
mutate total_limit "a limit of 80 s on set" \
  "the limits of get and set are not below the 90 s of systemd" \
  's/atcd 60 settings/atcd 80 settings/'

failures=0
for n in "${!pids[@]}"; do
  if wait "${pids[$n]}"; then
    echo "ok: ${names[$n]}"
    sed 's/^/    it fails with: /' "$tmp/out.$n"
  else
    echo "FAIL: ${names[$n]}" >&2
    sed 's/^/    /' "$tmp/out.$n" >&2
    failures=$((failures + 1))
  fi
done

if [ "$failures" -gt 0 ]; then
  echo "atc-os-slot-delta_test: $failures case(s) failed" >&2
  exit 1
fi
echo "atc-os-slot-delta_test: all cases passed"
