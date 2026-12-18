#!/usr/bin/env bash
# tests/atc-slots-udev_test.sh
#
# Checks that atcd can read the RAUC slot partitions and cannot write them:
#   1. the udev rule names every device= partlabel of every system*.conf;
#   2. the rule gives group atc-slots mode 0640 (read, no write);
#   3. the drop-in 10-atc-slots.conf adds atc-slots, keeps the groups of the
#      unit, and does not add disk (disk can write every disk);
#   4. the recipe adds group atc-slots, and installs the rule and the drop-in.
#
# A check that cannot go red is not coverage, so each check also runs on a
# copy with one thing changed, and must fail there.
#
# Usage: tests/atc-slots-udev_test.sh <layer-root>
set -euo pipefail

ROOT="$(cd "${1:?usage: atc-slots-udev_test.sh <layer-root>}" && pwd)"
REL_RULE="recipes-core/atc/files/61-atc-slots.rules"
REL_UNIT="recipes-core/atc/files/atcd.service"
REL_DROPIN="recipes-core/atc/files/10-atc-slots.conf"
REL_RECIPE="recipes-core/atc/atcd_0.1.0.bb"
REL_CONFS="recipes-core/rauc/files"

# check <layer>: prints the first problem and returns 1, or returns 0.
check() {
  local layer="$1" rule unit dropin recipe labels label rule_line
  rule="$layer/$REL_RULE"
  unit="$layer/$REL_UNIT"
  dropin="$layer/$REL_DROPIN"
  recipe="$layer/$REL_RECIPE"
  rule_line="$(grep -E '^SUBSYSTEM==' "$rule" || true)"
  [ -n "$rule_line" ] || {
    echo "no rule line in $REL_RULE"
    return 1
  }

  labels="$(sed -n 's#^device=/dev/disk/by-partlabel/##p' "$layer/$REL_CONFS"/system*.conf | sort -u)"
  [ -n "$labels" ] || {
    echo "no device= partlabel in $REL_CONFS/system*.conf"
    return 1
  }
  local names
  names="$(sed -n 's/.*ENV{ID_PART_ENTRY_NAME}=="\([^"]*\)".*/\1/p' <<<"$rule_line")"
  for label in $labels; do
    case "|$names|" in
      *"|$label|"*) ;;
      *)
        echo "the rule does not name slot partlabel $label"
        return 1
        ;;
    esac
  done

  grep -qF 'GROUP="atc-slots"' <<<"$rule_line" || {
    echo "the rule does not set GROUP=\"atc-slots\""
    return 1
  }
  grep -qF 'MODE="0640"' <<<"$rule_line" || {
    echo "the rule does not set MODE=\"0640\""
    return 1
  }

  # The drop-in, not the unit: a bootstrap writes its own atcd.service in /etc,
  # which hides the unit of the image and not its drop-ins.
  [ -f "$dropin" ] || {
    echo "no $REL_DROPIN"
    return 1
  }
  local dropin_groups groups
  dropin_groups="$(sed -n '/^\[Service\]$/,/^\[/s/^SupplementaryGroups=//p' "$dropin")"
  groups=" $(sed -n 's/^SupplementaryGroups=//p' "$unit" "$dropin" | tr '\n' ' ') "
  case " $(tr '\n' ' ' <<<"$dropin_groups") " in
    *" atc-slots "*) ;;
    *)
      echo "10-atc-slots.conf does not add group atc-slots in [Service]"
      return 1
      ;;
  esac
  # An empty value clears the list, and the groups of the unit with it.
  if grep -qE '^SupplementaryGroups=[[:space:]]*$' "$dropin"; then
    echo "10-atc-slots.conf clears the groups of atcd.service"
    return 1
  fi
  case "$groups" in
    *" disk "*)
      echo "atcd gets group disk, which can write every disk"
      return 1
      ;;
  esac

  grep -qE '^GROUPADD_PARAM:\$\{PN\}-service = ".*--system atc-slots' "$recipe" ||
    {
      echo "the recipe does not add group atc-slots"
      return 1
    }
  grep -qE 'install -m 0644 \$\{WORKDIR\}/61-atc-slots\.rules ' "$recipe" ||
    {
      echo "the recipe does not install 61-atc-slots.rules"
      return 1
    }
  grep -qF 'file://10-atc-slots.conf' "$recipe" || {
    echo "the recipe does not fetch 10-atc-slots.conf"
    return 1
  }
  # shellcheck disable=SC2016 # bitbake text to match
  grep -qxF '    install -m 0644 ${WORKDIR}/10-atc-slots.conf ${D}${systemd_system_unitdir}/atcd.service.d/' "$recipe" || {
    echo "the recipe does not install 10-atc-slots.conf in the atcd.service.d of systemd_system_unitdir"
    return 1
  }
  return 0
}

failures=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if out="$(check "$ROOT")"; then
  echo "ok: the layer passes"
else
  echo "FAIL: the layer: $out" >&2
  failures=$((failures + 1))
fi

# mutate <name> <relative file> <sed expression> [<text>]: the check must fail,
# and with <text> when the case names it.
mutate() {
  local name="$1" rel="$2" expr="$3" want_text="${4:-}" copy="$tmp/layer" out
  rm -rf "$copy"
  mkdir -p "$copy"
  cp -r "$ROOT/recipes-core" "$copy/"
  sed -i -e "$expr" "$copy/$rel"
  if cmp -s "$ROOT/$rel" "$copy/$rel"; then
    echo "FAIL: $name: the mutation changed nothing" >&2
    failures=$((failures + 1))
  elif out="$(check "$copy")"; then
    echo "FAIL: $name: the check passed on the mutated layer" >&2
    failures=$((failures + 1))
  elif [[ "$out" != *"$want_text"* ]]; then
    echo "FAIL: $name: the check failed with '$out', not with '$want_text'" >&2
    failures=$((failures + 1))
  else
    echo "ok: $name"
  fi
}

mutate "a slot label missing from the rule is caught" "$REL_RULE" 's/|APP_b|/|/'
mutate "a new slot label in a system.conf is caught" "$REL_CONFS/system.conf" \
  's#^device=/dev/disk/by-partlabel/atcrootb$#device=/dev/disk/by-partlabel/atcrootc#'
mutate "a writable mode is caught" "$REL_RULE" 's/MODE="0640"/MODE="0660"/'
mutate "another group is caught" "$REL_RULE" 's/GROUP="atc-slots"/GROUP="disk"/'
mutate "the disk group in the unit is caught" "$REL_UNIT" \
  's/^SupplementaryGroups=.*/& disk/' "atcd gets group disk"
mutate "the disk group in the drop-in is caught" "$REL_DROPIN" \
  's/^SupplementaryGroups=.*/& disk/' "atcd gets group disk"
mutate "a drop-in without atc-slots is caught" "$REL_DROPIN" \
  '/^SupplementaryGroups=/d' "does not add group atc-slots"
mutate "a group outside [Service] is caught" "$REL_DROPIN" \
  's/^\[Service\]$/[Unit]/' "does not add group atc-slots"
# shellcheck disable=SC2016 # $a is a sed command
mutate "a drop-in that clears the groups is caught" "$REL_DROPIN" \
  '$a SupplementaryGroups=' "clears the groups"
mutate "a recipe without the group is caught" "$REL_RECIPE" 's/--system atc-slots; //'
# shellcheck disable=SC2016 # a literal ${WORKDIR} in a sed address
mutate "a recipe without the rule install is caught" "$REL_RECIPE" '/install -m 0644 ${WORKDIR}\/61-atc-slots.rules/d'
mutate "a recipe that never fetches the drop-in is caught" "$REL_RECIPE" \
  's# file://10-atc-slots\.conf##' "does not fetch 10-atc-slots.conf"
# shellcheck disable=SC2016 # literal bitbake variables in a sed expression
mutate "a drop-in in /etc is caught" "$REL_RECIPE" \
  '/10-atc-slots\.conf ${D}/s#${systemd_system_unitdir}#${sysconfdir}/systemd/system#' \
  "does not install 10-atc-slots.conf"

if [ "$failures" -gt 0 ]; then
  echo "atc-slots-udev_test: $failures failure(s)" >&2
  exit 1
fi
echo "atc-slots-udev_test: OK"
