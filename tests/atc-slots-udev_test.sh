#!/usr/bin/env bash
# tests/atc-slots-udev_test.sh
#
# Checks that atcd can read the RAUC slot partitions and cannot write them:
#   1. the udev rule names every device= partlabel of every system*.conf;
#   2. the rule gives group atc-slots mode 0640 (read, no write);
#   3. atcd gets systemd-journal from its unit and atc-slots from the drop-in
#      10-atc-slots.conf, and no other line of the layer changes its groups;
#   4. the recipe adds group atc-slots, and installs and packages the rule and
#      the drop-in.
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
REL_SUBIDS_UNIT="recipes-core/atc/files/atcd-hook-subids.service"
REL_STORE_DROPIN="recipes-core/atc-os/files/10-atc-store.conf"
REL_RECIPE="recipes-core/atc/atcd_0.1.0.bb"
REL_CONFS="recipes-core/rauc/files"

# check <layer>: prints the first problem and returns 1, or returns 0.
check() {
  local layer="$1" rule recipe labels label rule_line
  rule="$layer/$REL_RULE"
  # The recipe with its continuation lines joined, and without comments.
  recipe="$(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$layer/$REL_RECIPE" | grep -vE '^[[:space:]]*(#|$)')"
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
  # which hides the unit of the image and not its drop-ins. An empty value
  # clears the groups, and group disk can write every disk. So the drop-in is
  # these two lines, and each other line in a unit or drop-in is refused.
  [ "$(grep -vE '^[[:space:]]*(#|$)' "$layer/$REL_DROPIN")" = "[Service]
SupplementaryGroups=atc-slots" ] || {
    echo "10-atc-slots.conf is not [Service] with group atc-slots alone"
    return 1
  }
  local groups
  groups="$(cd "$layer" && grep -rE '^[[:space:]]*SupplementaryGroups' recipes-core \
    --include='*.conf' --include='*.service' | LC_ALL=C sort)"
  [ "$groups" = "$REL_DROPIN:SupplementaryGroups=atc-slots
$REL_UNIT:SupplementaryGroups=systemd-journal" ] || {
    echo "another line changes the groups of atcd: $groups"
    return 1
  }

  grep -qE '^GROUPADD_PARAM:\$\{PN\}-service = ".*--system atc-slots' <<<"$recipe" || {
    echo "the recipe does not add group atc-slots"
    return 1
  }
  # bitbake uses the last assignment.
  [ "$(grep -c GROUPADD_PARAM <<<"$recipe")" = 1 ] || {
    echo "the recipe has more than one GROUPADD_PARAM line"
    return 1
  }
  grep -qE 'install -m 0644 \$\{WORKDIR\}/61-atc-slots\.rules ' <<<"$recipe" || {
    echo "the recipe does not install 61-atc-slots.rules"
    return 1
  }
  grep -qF 'file://10-atc-slots.conf' <<<"$recipe" || {
    echo "the recipe does not fetch 10-atc-slots.conf"
    return 1
  }
  # shellcheck disable=SC2016 # bitbake text to match
  [ "$(grep -F 'atcd.service.d' <<<"$recipe")" = '    install -d ${D}${systemd_system_unitdir}/atcd.service.d
    install -m 0644 ${WORKDIR}/10-atc-slots.conf ${D}${systemd_system_unitdir}/atcd.service.d/' ] || {
    echo "the recipe does more or less than install 10-atc-slots.conf in the atcd.service.d of systemd_system_unitdir"
    return 1
  }
  # atcd-hook-subids adds a group that /etc/group lacks, before atcd starts.
  grep -qE '^Before=(.* )?atcd\.service( |$)' "$layer/$REL_SUBIDS_UNIT" || {
    echo "atcd-hook-subids.service does not run before atcd.service"
    return 1
  }
  # The package that adds the group holds the drop-in: a unit that names a
  # missing group does not start.
  local unit_files
  unit_files="$(grep -E '^FILES.*systemd_system_unitdir' <<<"$recipe" || true)"
  # shellcheck disable=SC2016 # bitbake text to match
  case "$unit_files" in
    *$'\n'*) unit_files="" ;;
    'FILES:${PN}-service = "'*' ${systemd_system_unitdir} '*) ;;
    *) unit_files="" ;;
  esac
  [ -n "$unit_files" ] || {
    echo "the package atcd-service does not hold systemd_system_unitdir, or another package names it"
    return 1
  }
  # shellcheck disable=SC2016 # bitbake text to match
  [[ "$(grep -E '^FILES.*61-atc-slots\.rules' <<<"$recipe" || true)" == 'FILES:${PN}-service = "'*' ${nonarch_base_libdir}/udev/rules.d/61-atc-slots.rules"' ]] || {
    echo "the package atcd-service does not hold 61-atc-slots.rules"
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
  's/^SupplementaryGroups=.*/& disk/' "another line changes the groups"
mutate "the disk group in the drop-in is caught" "$REL_DROPIN" \
  's/^SupplementaryGroups=.*/& disk/' "is not [Service] with group atc-slots alone"
mutate "a drop-in without atc-slots is caught" "$REL_DROPIN" \
  '/^SupplementaryGroups=/d' "is not [Service] with group atc-slots alone"
mutate "a group outside [Service] is caught" "$REL_DROPIN" \
  's/^\[Service\]$/[Unit]/' "is not [Service] with group atc-slots alone"
# shellcheck disable=SC2016 # $a is a sed command
mutate "a drop-in that clears the groups is caught" "$REL_DROPIN" \
  '$a SupplementaryGroups =' "is not [Service] with group atc-slots alone"
# shellcheck disable=SC2016 # $a is a sed command
mutate "another drop-in that clears the groups is caught" "$REL_STORE_DROPIN" \
  '$a [Service]\n SupplementaryGroups =' "another line changes the groups"
mutate "a group added after atcd starts is caught" "$REL_SUBIDS_UNIT" \
  's/^Before=atcd\.service /Before=/' "does not run before atcd.service"
mutate "a recipe without the group is caught" "$REL_RECIPE" 's/--system atc-slots; //'
# shellcheck disable=SC2016 # a literal ${WORKDIR} in a sed address
mutate "a recipe without the rule install is caught" "$REL_RECIPE" '/install -m 0644 ${WORKDIR}\/61-atc-slots.rules/d'
# shellcheck disable=SC2016 # a literal ${WORKDIR} in a sed address
mutate "a rule install in a comment is caught" "$REL_RECIPE" \
  's/^    install -m 0644 ${WORKDIR}\/61-atc-slots.rules/    # &/' "does not install 61-atc-slots.rules"
mutate "a drop-in that only a comment names is caught" "$REL_RECIPE" \
  's# file://10-atc-slots\.conf##; 1i # file://10-atc-slots.conf' "does not fetch 10-atc-slots.conf"
# shellcheck disable=SC2016 # literal bitbake variables in a sed expression
mutate "a drop-in in /etc is caught" "$REL_RECIPE" \
  '/10-atc-slots\.conf ${D}/s#${systemd_system_unitdir}#${sysconfdir}/systemd/system#' \
  "more or less than install 10-atc-slots.conf"
# shellcheck disable=SC2016 # literal bitbake variables in a sed expression
mutate "a recipe that removes the drop-in again is caught" "$REL_RECIPE" \
  '/10-atc-slots\.conf ${D}/a \    rm -rf ${D}${systemd_system_unitdir}/atcd.service.d' \
  "more or less than install 10-atc-slots.conf"
# shellcheck disable=SC2016 # literal bitbake variables in a sed expression
mutate "a package that ships only the units is caught" "$REL_RECIPE" \
  's#^    ${systemd_system_unitdir} ${libexecdir}/atcd #    ${systemd_system_unitdir}/*.service ${libexecdir}/atcd #' \
  "the package atcd-service does not hold"
# shellcheck disable=SC2016 # literal bitbake variables in a sed expression
mutate "a drop-in in another package is caught" "$REL_RECIPE" \
  's#^FILES:${PN}-boot-confirm = "#&${systemd_system_unitdir}/*.d #' "or another package names it"
# shellcheck disable=SC2016 # literal bitbake variables in a sed expression
mutate "a package without the rule is caught" "$REL_RECIPE" \
  's#^    ${nonarch_base_libdir}/udev/rules.d/61-atc-slots.rules"$#    "#' "does not hold 61-atc-slots.rules"
# shellcheck disable=SC2016 # literal bitbake variables in a sed expression
mutate "a second GROUPADD_PARAM is caught" "$REL_RECIPE" \
  '$a GROUPADD_PARAM:${PN}-service = "--system -g ${ATC_GID} atc"' "more than one GROUPADD_PARAM"

if [ "$failures" -gt 0 ]; then
  echo "atc-slots-udev_test: $failures failure(s)" >&2
  exit 1
fi
echo "atc-slots-udev_test: OK"
