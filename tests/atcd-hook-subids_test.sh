#!/usr/bin/env bash
# tests/atcd-hook-subids_test.sh
#
# Test of recipes-core/atc/files/atcd-hook-subids, the script that gives
# atc-hooks its subordinate ids at rootfs time and at each boot. Each case runs
# the script against a temporary root, with the values that do_install sets.
# The cases cover a read-only-rootfs image, where the image has neither file, a
# normal image, where the postinst already wrote them, and a read-only /etc.
# The last part covers the group atc-slots, with a mutation for each rule.
#
# Usage: atcd-hook-subids_test.sh <path-to-atcd-hook-subids>
set -euo pipefail

SRC="${1:?usage: atcd-hook-subids_test.sh <path-to-atcd-hook-subids>}"

failures=0
tmp="$(mktemp -d)"
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT

line="atc-hooks:1879048192:65536"
# The script as do_install installs it.
script="$tmp/atcd-hook-subids"
sed -e 's#@ATC_HOOKS_SUBID_BASE@#1879048192#' -e 's#@ATC_HOOKS_SUBID_COUNT@#65536#' \
  "$SRC" > "$script"

ok() { echo "ok: $1"; }
bad() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

# new_root <name>: a root with an /etc directory and the group of the image.
new_root() {
  mkdir -p "$tmp/$1/etc"
  printf 'root:x:0:\natc-slots:x:321:\n' > "$tmp/$1/etc/group"
  printf '%s' "$tmp/$1"
}

# run_script <root>: run the script, keep its exit status, stdout and stderr.
run_script() {
  set +e
  sh "$script" "$1" > "$tmp/out" 2> "$tmp/err"
  status=$?
  set -e
}

# 1. A read-only-rootfs image: shadow left with both files.
r="$(new_root missing)"
run_script "$r"
for f in subuid subgid; do
  if [ "$status" -eq 0 ] && [ "$(cat "$r/etc/$f")" = "$line" ] &&
    [ "$(stat -c %a "$r/etc/$f")" = 644 ]; then
    ok "a missing /etc/$f is made with the range, mode 0644"
  else
    bad "missing /etc/$f: exit $status, content [$(cat "$r/etc/$f" 2> /dev/null)], $(cat "$tmp/err")"
  fi
done

# 2. A second boot changes nothing.
cp "$r/etc/subuid" "$tmp/subuid.before"
run_script "$r"
if [ "$status" -eq 0 ] && cmp -s "$tmp/subuid.before" "$r/etc/subuid" && [ ! -s "$tmp/out" ]; then
  ok "a second run leaves the files as they are"
else
  bad "second run: exit $status, out [$(cat "$tmp/out")]"
fi

# 3. A normal image: the files have an atc-hooks line, also with other values.
r="$(new_root present)"
printf 'root:100000:65536\natc-hooks:200000:1000\n' > "$r/etc/subuid"
printf 'atc-hooks:200000:1000\n' > "$r/etc/subgid"
cp "$r/etc/subuid" "$tmp/present.subuid"
run_script "$r"
if [ "$status" -eq 0 ] && cmp -s "$tmp/present.subuid" "$r/etc/subuid"; then
  ok "an atc-hooks line that is there stays as it is"
else
  bad "present line: exit $status, content [$(cat "$r/etc/subuid")]"
fi

# 4. Other users' lines stay, and the range goes after them.
r="$(new_root others)"
printf 'root:100000:65536\n' > "$r/etc/subuid"
printf 'root:100000:65536' > "$r/etc/subgid"
run_script "$r"
want="$(printf 'root:100000:65536\n%s' "$line")"
if [ "$status" -eq 0 ] && [ "$(cat "$r/etc/subuid")" = "$want" ]; then
  ok "other lines stay, and the range is added after them"
else
  bad "other lines: exit $status, content [$(cat "$r/etc/subuid")]"
fi
if [ "$(cat "$r/etc/subgid")" = "$want" ]; then
  ok "a last line with no newline does not join the range"
else
  bad "no newline: content [$(cat "$r/etc/subgid")]"
fi

# 5. "atc-hooks-old" is another user. Its line does not count.
r="$(new_root prefix)"
printf 'atc-hooks-old:300000:65536\n' > "$r/etc/subuid"
run_script "$r"
if [ "$status" -eq 0 ] && grep -qx "$line" "$r/etc/subuid"; then
  ok "a user whose name starts with atc-hooks does not count"
else
  bad "prefix user: exit $status, content [$(cat "$r/etc/subuid")]"
fi

# 6. A read-only /etc with no range: the script fails and names the file. Root
#    can write a 0555 directory, so the case runs only as another user.
if [ "$(id -u)" -ne 0 ]; then
  r="$(new_root readonly)"
  chmod 0555 "$r/etc"
  run_script "$r"
  if [ "$status" -eq 1 ] && grep -q "cannot write $r/etc/subuid" "$tmp/err" &&
    grep -q "cannot write $r/etc/subgid" "$tmp/err"; then
    ok "a read-only /etc fails the script and names each file"
  else
    bad "read-only /etc: exit $status, err [$(cat "$tmp/err")]"
  fi

  # 7. A read-only /etc that has the ranges is not an error.
  r="$(new_root readonly-present)"
  printf '%s\n' "$line" > "$r/etc/subuid"
  printf '%s\n' "$line" > "$r/etc/subgid"
  chmod 0555 "$r/etc"
  chmod 0444 "$r/etc/subuid" "$r/etc/subgid"
  run_script "$r"
  if [ "$status" -eq 0 ]; then
    ok "a read-only /etc that has the ranges passes"
  else
    bad "read-only /etc with ranges: exit $status, err [$(cat "$tmp/err")]"
  fi
else
  echo "skip: the read-only /etc cases need a user other than root"
fi

# 8. A script that do_install did not fill in refuses to write a placeholder.
r="$(new_root placeholder)"
set +e
sh "$SRC" "$r" > /dev/null 2> "$tmp/err"
status=$?
set -e
if [ "$status" -eq 1 ] && [ ! -e "$r/etc/subuid" ] && grep -q placeholder "$tmp/err"; then
  ok "a script with no values from do_install writes nothing"
else
  bad "placeholder: exit $status, err [$(cat "$tmp/err")]"
fi

# 9. The group atc-slots. check_group <script> prints the first problem and
#    returns 1, or returns 0. Stubs for udevadm, sync and mv log their calls.
#    The udevadm stub reloads as udevd does: only when the path, inode, time or
#    size of a rule file that is not empty changed. The first directory that has
#    a file name hides that name in the others.
mkdir "$tmp/stub"
cat > "$tmp/stub/udevadm" << 'EOF'
#!/bin/sh
echo "udevadm $*" >> "$STUB_LOG"
if [ "$1" = control ]; then
  seen=" "
  for f in "$STUB_ROOT"/etc/udev/rules.d/*.rules "$STUB_ROOT"/run/udev/rules.d/*.rules \
    "$STUB_ROOT"/usr/lib/udev/rules.d/*.rules; do
    case "$seen" in *" ${f##*/} "*) continue ;; esac
    seen="$seen${f##*/} "
    [ ! -s "$f" ] || stat -c '%n %i %y %s' "$f"
  done > "$STUB_LOG.rules"
  if cmp -s "$STUB_LOG.rules" "$STUB_LOG.loaded"; then
    echo "reload: nothing changed" >> "$STUB_LOG"
  else
    mv "$STUB_LOG.rules" "$STUB_LOG.loaded"
  fi
fi
exit "${UDEVADM_EXIT:-0}"
EOF
cat > "$tmp/stub/sync" << 'EOF'
#!/bin/sh
echo "sync $(tail -n 1 "$1")" >> "$STUB_LOG"
EOF
cat > "$tmp/stub/mv" << 'EOF'
#!/bin/sh
case "$*" in *"$STUB_LOG"*) exec /bin/mv "$@" ;; esac
echo "mv" >> "$STUB_LOG"
[ -z "${MV_FAILS:-}" ] || exit 1
exec /bin/mv "$@"
EOF
chmod +x "$tmp"/stub/*

# group_root: a new root whose /etc/group is from before the group.
group_root() {
  r="$tmp/group"
  rm -rf "$r"
  mkdir -p "$r/etc" "$r/run/udev" "$r/usr/lib/udev/rules.d"
  echo 'the rule of the image' > "$r/usr/lib/udev/rules.d/61-atc-slots.rules"
  stat -c '%n %i %y %s' "$r/usr/lib/udev/rules.d/61-atc-slots.rules" > "$tmp/stub.log.loaded"
  printf '%s\n' "$line" > "$r/etc/subuid"
  printf '%s\n' "$line" > "$r/etc/subgid"
  printf 'root:x:0:\natc-slots-old:x:999:\nlast:x:5:atc' > "$r/etc/group"
  printf 'root:x:0:0::/:/bin/sh\nuser:x:700:998::/:/bin/sh\n' > "$r/etc/passwd"
  chmod 0640 "$r/etc/group"
  cp "$r/etc/group" "$tmp/group.before"
  : > "$tmp/stub.log"
}

# run_group <script> [<argument>]: run it as the boot unit does, with no
# argument, or as the postinst does.
run_group() {
  local s="$1"
  shift
  set +e
  STUB_LOG="$tmp/stub.log" STUB_ROOT="$tmp/group" PATH="$tmp/stub:$PATH" sh "$s" "$@" > "$tmp/out" 2> "$tmp/err"
  status=$?
  set -e
}

# shellcheck disable=SC2015 # the part after each || ends in return 1
check_group() {
  local src="$1" boot="$tmp/boot-script" want="$tmp/group.want" gid
  # With no argument the root is /, so this copy has the test root in its place.
  sed "s#^root=.*#root=\"$tmp/group\"#" "$src" > "$boot"
  printf 'root:x:0:\natc-slots-old:x:999:\nlast:x:5:atc\natc-slots:x:997:\n' > "$want"

  group_root
  # What a power cut in an earlier run left.
  printf 'root:x' > "$r/etc/group.atc-slots"
  run_group "$boot"
  [ "$status" -eq 0 ] || {
    echo "a missing group: exit $status, $(cat "$tmp/err")"
    return 1
  }
  cmp -s "$r/etc/group" "$want" || {
    echo "wrong group file: $(cat "$r/etc/group")"
    return 1
  }
  [ "$(stat -c %a "$r/etc/group")" = 640 ] || {
    echo "the mode of /etc/group changed"
    return 1
  }
  [ "$(cd "$r/etc" && echo *)" = "group passwd subgid subuid" ] || {
    echo "a file stays in /etc"
    return 1
  }
  [ "$(cat "$tmp/stub.log")" = "sync atc-slots:x:997:
mv
udevadm control --reload --timeout=10
udevadm trigger --action=change --subsystem-match=block --property-match=DEVTYPE=partition" ] || {
    echo "wrong order of the steps: $(tr '\n' ';' < "$tmp/stub.log")"
    return 1
  }
  # A rule file in /run hides a file of the same name in /usr/lib.
  [ ! -e "$r/run/udev/rules.d/61-atc-slots.rules" ] || {
    echo "a file in /run hides the rule of the image"
    return 1
  }

  : > "$tmp/stub.log"
  run_group "$boot"
  [ "$status" -eq 0 ] && cmp -s "$r/etc/group" "$want" && [ ! -s "$tmp/stub.log" ] || {
    echo "a second run changes something"
    return 1
  }

  group_root
  UDEVADM_EXIT=1 run_group "$boot"
  [ "$status" -eq 0 ] && grep -q 'until the next boot' "$tmp/err" || {
    echo "a failed udevadm: exit $status, $(cat "$tmp/err")"
    return 1
  }

  group_root
  rmdir "$r/run/udev"
  : > "$r/run/udev"
  run_group "$boot"
  [ "$status" -eq 0 ] && grep -q 'until the next boot' "$tmp/err" && grep -q '^atc-slots:' "$r/etc/group" || {
    echo "a /run that takes no rule file: exit $status, $(cat "$tmp/err")"
    return 1
  }

  group_root
  run_group "$src" "$r"
  [ "$status" -eq 0 ] && ! grep -q udevadm "$tmp/stub.log" && [ ! -e "$r/run/udev/rules.d" ] || {
    echo "the postinst calls udevadm"
    return 1
  }

  # A cut or an error before the rename.
  group_root
  MV_FAILS=1 run_group "$boot"
  [ "$status" -eq 1 ] && cmp -s "$tmp/group.before" "$r/etc/group" &&
    [ ! -e "$r/etc/group.atc-slots" ] && grep -q "cannot write $r/etc/group" "$tmp/err" || {
    echo "a failed rename: exit $status, group [$(cat "$r/etc/group")]"
    return 1
  }

  group_root
  for gid in {101..999}; do echo "g$gid:x:$gid:"; done > "$r/etc/group"
  cp "$r/etc/group" "$tmp/group.before"
  run_group "$boot"
  [ "$status" -eq 1 ] && cmp -s "$tmp/group.before" "$r/etc/group" && grep -q 'no free system gid' "$tmp/err" || {
    echo "no free gid: exit $status"
    return 1
  }

  group_root
  rm "$r/etc/group"
  run_group "$boot"
  [ "$status" -eq 1 ] && [ ! -e "$r/etc/group" ] || {
    echo "no /etc/group: exit $status"
    return 1
  }
}

if out="$(check_group "$script")"; then
  ok "a missing atc-slots group is added"
else
  bad "the atc-slots group: $out"
fi

# mutant <name> <sed expression> <text>: check_group must fail with the text.
mutant() {
  sed "$2" "$script" > "$tmp/mutant"
  if cmp -s "$script" "$tmp/mutant"; then
    bad "$1: the mutation changed nothing"
  elif out="$(check_group "$tmp/mutant")"; then
    bad "$1: not caught"
  elif [[ "$out" != *"$3"* ]]; then
    bad "$1: failed with '$out', not with '$3'"
  else
    ok "$1 is caught"
  fi
}
mutant "a script that does not add the group" '/^add_slot_group /d' "wrong group file"
mutant "a name that only starts with atc-slots" "s/'^atc-slots:'/'^atc-slots'/" "wrong group file"
mutant "a gid of another group" '/cut -d: -f3 /d' "wrong group file"
mutant "a primary gid of a user" '/cut -d: -f4 /d' "wrong group file"
# shellcheck disable=SC2016 # the script expands these variables
{
  mutant "a lost newline" 's/%satc-slots:x/%.0satc-slots:x/' "wrong group file"
  mutant "a write in place" 's/printf \(.*\) >> "$new" &&/printf \1 >> "$group" \&\&/' "wrong group file"
  mutant "a rename before the sync" '/^      sync "$new" &&$/d' "wrong order of the steps"
  mutant "a partial file that stays" '/^    rm -f "$new"/d' "a failed rename"
  mutant "a new file with another mode" 's/cp -p "$group" "$new"/cat "$group" > "$new"/' "the mode of /etc/group changed"
  mutant "a postinst that calls udevadm" 's/if \[ "$#" -eq 0 \]/if true/' "the postinst calls udevadm"
  mutant "a group line with no newline" "s/%s:\\\\n' \"\$sep\"/%s:' \"\$sep\"/" "wrong group file"
  mutant "a reload with the same rule files" '/> "$rules\/61-atc-slots-reload.rules" &&$/d' "reload: nothing changed"
  mutant "an empty new rule file" 's/^      echo "# atcd-hook-subids added .*" >/      : >/' "reload: nothing changed"
  mutant "a file that hides the rule of the image" 's/61-atc-slots-reload\.rules/61-atc-slots.rules/' \
    "hides the rule of the image"
  mutant "a gid outside the system range" 's/"$gid" -lt 101/"$gid" -lt 1/' "no free gid"
}
mutant "no new udev rules" '/udevadm control/s/udevadm control.*&&/true \&\&/' "wrong order of the steps"
mutant "a failed udevadm that fails the unit" 's/^      echo "atcd-hook-subids: atcd cannot read.*/      return 1/' \
  "a failed udevadm"

if [ "$failures" -gt 0 ]; then
  echo "atcd-hook-subids_test: $failures case(s) failed" >&2
  exit 1
fi
echo "atcd-hook-subids_test: all cases passed"
