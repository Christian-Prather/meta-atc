#!/usr/bin/env bash
# tests/atc-slots-udev_test.sh
#
# Checks that atcd can read the RAUC slot partitions and cannot write them:
#   1. the udev rule names every device= partlabel of every system*.conf;
#   2. the rule gives group atc-slots mode 0640 (read, no write);
#   3. atcd.service adds atc-slots and not disk (disk can write every disk);
#   4. the recipe adds group atc-slots and installs the rule.
#
# A check that cannot go red is not coverage, so each check also runs on a
# copy with one thing changed, and must fail there.
#
# Usage: tests/atc-slots-udev_test.sh <layer-root>
set -euo pipefail

ROOT="$(cd "${1:?usage: atc-slots-udev_test.sh <layer-root>}" && pwd)"
REL_RULE="recipes-core/atc/files/61-atc-slots.rules"
REL_UNIT="recipes-core/atc/files/atcd.service"
REL_RECIPE="recipes-core/atc/atcd_0.1.0.bb"
REL_CONFS="recipes-core/rauc/files"

# check <layer>: prints the first problem and returns 1, or returns 0.
check() {
  local layer="$1" rule unit recipe labels label rule_line
  rule="$layer/$REL_RULE"
  unit="$layer/$REL_UNIT"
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

  local groups
  groups="$(sed -n 's/^SupplementaryGroups=//p' "$unit")"
  case " $groups " in
    *" atc-slots "*) ;;
    *)
      echo "atcd.service does not add group atc-slots"
      return 1
      ;;
  esac
  case " $groups " in
    *" disk "*)
      echo "atcd.service adds group disk, which can write every disk"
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

# mutate <name> <relative file> <sed expression>: the check must fail.
mutate() {
  local name="$1" rel="$2" expr="$3" copy="$tmp/layer"
  rm -rf "$copy"
  mkdir -p "$copy"
  cp -r "$ROOT/recipes-core" "$copy/"
  sed -i -e "$expr" "$copy/$rel"
  if cmp -s "$ROOT/$rel" "$copy/$rel"; then
    echo "FAIL: $name: the mutation changed nothing" >&2
    failures=$((failures + 1))
  elif check "$copy" >/dev/null; then
    echo "FAIL: $name: the check passed on the mutated layer" >&2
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
mutate "the disk group in the unit is caught" "$REL_UNIT" 's/^SupplementaryGroups=.*/& disk/'
mutate "a unit without atc-slots is caught" "$REL_UNIT" 's/ atc-slots//'
mutate "a recipe without the group is caught" "$REL_RECIPE" 's/--system atc-slots; //'
# shellcheck disable=SC2016 # a literal ${WORKDIR} in a sed address
mutate "a recipe without the rule install is caught" "$REL_RECIPE" '/install -m 0644 ${WORKDIR}\/61-atc-slots.rules/d'

if [ "$failures" -gt 0 ]; then
  echo "atc-slots-udev_test: $failures failure(s)" >&2
  exit 1
fi
echo "atc-slots-udev_test: OK"
