#!/usr/bin/env bash
# scripts/check-atc-ab-layout.sh
#
# The A/B slot contract spans files that no compiler reads together:
#
#   wic/atc-ab.wks.in                               partition labels
#   recipes-bsp/atc-grub-env/files/atc-ab-grub.cfg  the slot decision
#   recipes-bsp/atc-grub-env/atc-grub-env_1.0.bb    the initial grubenv
#   recipes-bsp/grub/grub-efi-atc.inc               GRUB's built-ins
#   recipes-core/rauc/files/system.conf             RAUC's slots
#   recipes-core/rauc/files/atc-rauc.conf           the D-Bus policy
#   recipes-core/rauc/rauc_%.bbappend               the stock policy goes
#   recipes-core/rauc/rauc-version-atc.inc          one RAUC version builds
#   recipes-core/bundles/atc-bundle.bb              the bundle
#   recipes-core/images/atc-ab-runtime.inc          the runtime profile
#   recipes-core/images/atc-image-ab.bb             what reaches the ESP
#   recipes-core/images/atc-image-slot.bb           the slot image
#   classes/atc-rauc-child-slots.bbclass            the child-slot opt-in
#   recipes-core/atc-os/atc-os_1.0.bb               the slot delta default
#
# The opt-in ATC_RAUC_CHILD_SLOTS adds a second Tegra system.conf, an fstab
# variant, a RAUC drop-in and two bundle slots. The last section checks that
# they agree with each other, and that the opt-in stays off by default.
#
# Every failure this gate catches is SILENT at build time. A label renamed in
# the wks and not in grub.cfg still builds an image; it boots to a GRUB rescue
# prompt. A bootname that differs between system.conf and grub.cfg still
# installs; RAUC then marks a slot GRUB never boots. A save that the config
# skips still boots; it just never rolls back.
#
# It does NOT run the GRUB script. No offline tool can. The live proof is
# scripts/qemu-rauc-proof.sh, and scripts/qemu-rauc-faults.sh reaches
# every branch of the decision.
#
# Usage: check-atc-ab-layout.sh
#   META_ATC_ROOT   the layer to read. Defaults to this script's repository.
# shellcheck disable=SC2016  # every literal $NAME here is GRUB or bitbake text to match
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

L="$(cd "${META_ATC_ROOT:-$SCRIPT_DIR/..}" && pwd)"
WKS="$L/wic/atc-ab.wks.in"
GRUB_CFG="$L/recipes-bsp/atc-grub-env/files/atc-ab-grub.cfg"
RECIPE="$L/recipes-bsp/atc-grub-env/atc-grub-env_1.0.bb"
GRUB_APPEND="$L/recipes-bsp/grub/grub-efi-atc.inc"
SYSTEM_CONF="$L/recipes-core/rauc/files/system.conf"
TEGRA_CONF="$L/recipes-core/rauc/files/system-nvbootctrl.conf"
CHILD_CONF="$L/recipes-core/rauc/files/system-nvbootctrl-child-slots.conf"
CHILD_CLASS="$L/classes/atc-rauc-child-slots.bbclass"
UDA_RECIPE="$L/recipes-bsp/atc-tegra-uda/atc-tegra-uda_1.0.bb"
RAUC_CONF_APPEND="$L/recipes-core/rauc/rauc-conf-atc.inc"
OS_RECIPE="$L/recipes-core/atc-os/atc-os_1.0.bb"
SEAM="$L/classes/atc-slot-backend.bbclass"
SEAM_MAP="$L/classes/atc-slot-backend-map.bbclass"
RAUC_CONF_BBAPPEND="$L/recipes-core/rauc/rauc-conf.bbappend"
RAUC_BBAPPEND="$L/recipes-core/rauc/rauc_%.bbappend"
GRUB_BBAPPEND="$L/recipes-bsp/grub/grub-efi_%.bbappend"
POLICY="$L/recipes-core/rauc/files/atc-rauc.conf"
RAUC_APPEND="$L/recipes-core/rauc/rauc-atc.inc"
RAUC_VERSION_INC="$L/recipes-core/rauc/rauc-version-atc.inc"
RAUC_NATIVE_APPENDS=("$L/recipes-core/rauc/rauc-native_%.bbappend"
  "$L/recipes-core/rauc/nativesdk-rauc_%.bbappend")
BUNDLE="$L/recipes-core/bundles/atc-bundle.bb"
RUNTIME="$L/recipes-core/images/atc-ab-runtime.inc"
OS_DIR="$L/recipes-core/atc-os/files"
KERNEL_APPEND="$L/recipes-kernel/linux/linux-yocto-atc.inc"
WATCHDOG_CFG="$L/recipes-kernel/linux/files/atc-watchdog.cfg"
TEGRA_KERNEL_DIR="$L/dynamic-layers/tegra/recipes-kernel/linux"
TEGRA_KERNEL_APPEND="$TEGRA_KERNEL_DIR/linux-jammy-nvidia-tegra-atc.inc"
TEGRA_KERNEL_BBAPPEND="$TEGRA_KERNEL_DIR/linux-jammy-nvidia-tegra_%.bbappend"
STREAM_CFG="$TEGRA_KERNEL_DIR/files/atc-rauc-stream.cfg"
IMAGE="$L/recipes-core/images/atc-image-ab.bb"
SLOT_IMAGE="$L/recipes-core/images/atc-image-slot.bb"
ATC_CONF="$L/conf/distro/include/atc.inc"
HOOK="$L/recipes-core/bundles/files/atc-bundle-hook"
ATCD_RECIPE="$L/recipes-core/atc/atcd_0.1.0.bb"
ATCD_FILES="$L/recipes-core/atc/files"

# The seven variables grub.cfg reads, and their fail-closed defaults. The
# initial environment the recipe writes must hold exactly these values.
GRUB_VARS="ORDER A_OK A_TRY B_OK B_TRY ATC_STEADY ATC_TRIAL"
DEFAULTS=("ORDER=A B" "A_OK=1" "A_TRY=0" "B_OK=0" "B_TRY=0" "ATC_STEADY=A" "ATC_TRIAL=none")

failures=0

fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# The lines of a file, without comments and empty lines.
code() {
  grep -vE '^[[:space:]]*(#|$)' "$1"
}

# Succeed when a bitbake file has a top-level statement that does not carry
# the qemux86-64 machine override. Only the statement's left-hand side counts:
# a value or a trailing comment that holds ":qemux86-64" does not scope it.
# An assignment and a function header are checked by their name. Any other
# statement (inherit, require, export, addtask) cannot carry the override, so
# it reaches every machine. Function bodies and continuation lines are skipped.
unscoped_statement() {
  local line body name in_function=0 continued=0
  local assign='^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][][A-Za-z0-9_.:${}/-]*)[[:space:]]*(\?\?=|\?=|:=|\+=|\.=|=\+|=\.|=)'
  local function_header='^[[:space:]]*(python[[:space:]]+|fakeroot[[:space:]]+)*([A-Za-z_][A-Za-z0-9_.:${}-]*)[[:space:]]*\(\)[[:space:]]*\{'
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$in_function" = 1 ]; then
      [[ "$line" =~ ^\}[[:space:]]*$ ]] && in_function=0
      continue
    fi
    if [ "$continued" = 1 ]; then
      [[ "$line" =~ \\[[:space:]]*$ ]] || continued=0
      continue
    fi
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ \\[[:space:]]*$ ]] && continued=1
    body="${line%%#*}"
    if [[ "$body" =~ $function_header ]]; then
      name="${BASH_REMATCH[2]}"
      in_function=1
    elif [[ "$body" =~ $assign ]]; then
      name="${BASH_REMATCH[2]}"
    else
      return 0
    fi
    name="${name%%[*}"
    [[ "$name" =~ (^|:)qemux86-64(:|$) ]] || return 0
  done < "$1"
  return 1
}

# The body of one GRUB script function. GRUB declares them as
# `function name {` and closes them with a `}` at column 0.
grub_function_body() {
  awk -v fn="$1" '
    $0 ~ "^function " fn " \\{" { inside = 1; next }
    inside && /^\}/ { exit }
    inside { print }
  ' "$GRUB_CFG"
}

# The first line number of the line that is exactly $1 in file $2, or empty.
line_of() {
  grep -m1 -nxF -- "$1" "$2" | cut -d: -f1
}

# One `key=value` from an INI section of system.conf. $1 section, $2 key.
conf_value() {
  awk -v sec="[$1]" -v key="$2" '
    /^\[/ { inside = ($0 == sec); next }
    inside && index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }
  ' "$SYSTEM_CONF"
}

# The quoted value of `NAME = "value"` in a recipe. $1 name, $2 file.
bb_value() {
  sed -n "/^$1 = \"\\(.*\\)\"\$/{s//\\1/p;q;}" "$2"
}

for f in "$WKS" "$GRUB_CFG" "$RECIPE" "$GRUB_APPEND" "$SYSTEM_CONF" "$TEGRA_CONF" \
  "$RAUC_CONF_APPEND" "$OS_RECIPE" "$SEAM" "$OS_DIR/atc-slot-trial-grub" "$POLICY" \
  "$RAUC_APPEND" "$BUNDLE" "$RUNTIME" "$IMAGE" "$SLOT_IMAGE" \
  "$OS_DIR/atc-os-trial-deadline" "$OS_DIR/atc-os-trial-deadline.timer" \
  "$OS_DIR/atc-os-reboot.path" "$OS_DIR/atc-os-reboot.service" \
  "$OS_DIR/10-atc-store.conf" "$OS_DIR/10-atc-boot.conf" "$KERNEL_APPEND" "$WATCHDOG_CFG" "$ATC_CONF" "$HOOK" \
  "$ATCD_RECIPE" "$ATCD_FILES/atcd.service" "$ATCD_FILES/atcd-store-seed.service" \
  "$ATCD_FILES/atcd-store-seed" "$ATCD_FILES/atcd.conf" "$CHILD_CONF" "$CHILD_CLASS" \
  "$UDA_RECIPE" "$OS_DIR/10-atc-rauc-data.conf" "$OS_DIR/atc-rauc-data.conf" \
  "$TEGRA_KERNEL_APPEND" "$TEGRA_KERNEL_BBAPPEND" "$STREAM_CFG"; do
  if [ ! -f "$f" ]; then
    echo "FAIL: missing $f" >&2
    exit 1
  fi
done

# ── Labels: the wks, grub.cfg and system.conf name the same partitions ───────

for label in atcesp atcroota atcrootb atcdata; do
  if ! grep -qE -- "--label $label\\b" "$WKS"; then
    fail "the wks declares no partition labelled '$label'"
  fi
done

for label in atcesp atcroota atcrootb; do
  if ! grep -qE "^set atc_(esp|slot_a|slot_b)_label=$label\$" "$GRUB_CFG"; then
    fail "grub.cfg does not bind the label '$label', which the wks writes"
  fi
done

# grub.cfg finds a slot by its partition NUMBER, because a slot that RAUC
# wrote carries no filesystem label. So the order of the parts is the contract.
wks_order="$(sed -n 's/^part .*--label \([a-z]*\) .*/\1/p' "$WKS" | tr '\n' ' ')"
[ "$wks_order" = "atcesp atcroota atcrootb atcdata " ] ||
  fail "the wks parts are '$wks_order', not 'atcesp atcroota atcrootb atcdata'." \
    "grub.cfg boots slot A from gpt2 and slot B from gpt3"
grep -qx 'set atc_slot_a_part=gpt2' "$GRUB_CFG" ||
  fail "grub.cfg does not boot slot A from gpt2, the wks's second part"
grep -qx 'set atc_slot_b_part=gpt3' "$GRUB_CFG" ||
  fail "grub.cfg does not boot slot B from gpt3, the wks's third part"
grep -qx '    set root=($atc_disk,$atc_root_part)' "$GRUB_CFG" ||
  fail "grub.cfg does not set root from the ESP's disk and the slot's part." \
    "A filesystem label search finds no slot that RAUC wrote"

if grep -qE '^part +/[^ ]' "$WKS"; then
  fail "a wks part declares a mountpoint other than /, so wic writes an fstab" \
    "line naming /dev/sdaN on a virtio disk and the boot stalls 90 seconds"
fi

data_mib="$(sed -n 's/.*--label atcdata .*--fixed-size \([0-9][0-9]*\)M.*/\1/p' "$WKS")"
if [ -z "$data_mib" ] || [ "$data_mib" -lt 4096 ]; then
  fail "atcdata is '${data_mib:-unset}' MiB. The store holds the bundle plus a 1 GiB" \
    "margin, so it needs at least 4096 MiB"
fi

# ── system.conf against grub.cfg: the bootnames and the slot devices ────────

# Each RAUC slot's bootname must be the name grub.cfg puts in rauc.slot=, and
# its device must be the label grub.cfg boots for that name.
check_slot() {
  local section="$1" bootname="$2" label="$3" var="$4"
  [ "$(conf_value "$section" bootname)" = "$bootname" ] ||
    fail "system.conf [$section] does not have bootname=$bootname"
  [ "$(conf_value "$section" device)" = "/dev/disk/by-partlabel/$label" ] ||
    fail "system.conf [$section] does not name /dev/disk/by-partlabel/$label"
  [ "$(conf_value "$section" type)" = ext4 ] ||
    fail "system.conf [$section] is not type=ext4, the slot image type"
  grep -qE "^ *set atc_root_label=\\\$$var\$" "$GRUB_CFG" ||
    fail "grub.cfg never boots \$$var"
}
check_slot slot.rootfs.0 A atcroota atc_slot_a_label
check_slot slot.rootfs.1 B atcrootb atc_slot_b_label

b_branch="$(sed -n '/^if \[ "\$atc_boot" = "B" \]; then$/{n;N;p;q;}' "$GRUB_CFG" | tr -d ' ')"
if [ "$b_branch" != "$(printf '%s\n' 'setatc_root_label=$atc_slot_b_label' 'setatc_root_part=$atc_slot_b_part')" ]; then
  fail "grub.cfg does not map bootname B to atcrootb, so rauc.slot= and the" \
    "booted partition can disagree"
fi

[ "$(conf_value system bootloader)" = grub ] || fail "system.conf does not select the grub backend"
[ "$(conf_value system bundle-formats)" = verity ] ||
  fail "system.conf accepts plain bundles; a plain bundle over 2 GiB is CVE-2026-34155"

grubenv="$(conf_value system grubenv)"
grub_env="$(sed -n 's/^set atc_env=//p' "$GRUB_CFG")"
if [ "$grubenv" != "/boot$grub_env" ]; then
  fail "system.conf grubenv='$grubenv' is not the ESP file grub.cfg reads" \
    "('/boot$grub_env'). RAUC and GRUB would keep two environments"
fi
if ! grep -q "atc-grub-env/grubenv;${grub_env#/}" "$IMAGE"; then
  fail "the image does not place the grubenv at ${grub_env#/} on the ESP"
fi

# ── The bundle against system.conf ───────────────────────────────────────────

[ "$(bb_value RAUC_BUNDLE_COMPATIBLE "$BUNDLE")" = "$(conf_value system compatible)" ] ||
  fail "the bundle's RAUC_BUNDLE_COMPATIBLE is not system.conf's compatible; RAUC" \
    "refuses every bundle"
[ "$(bb_value RAUC_BUNDLE_FORMAT "$BUNDLE")" = verity ] ||
  fail "the bundle is not verity, and system.conf accepts verity only"
[ "$(bb_value RAUC_SLOT_rootfs "$BUNDLE")" = atc-image-slot ] ||
  fail "the bundle's rootfs is not atc-image-slot"
# The trial guard is a DEVICE handler. A bundle install-check would replace
# RAUC's own compatible check, and a bundle built without it would skip it.
[ "$(conf_value handlers pre-install)" = /usr/libexec/atc-os/atc-os-pre-install ] ||
  fail "system.conf names no atc pre-install handler, so an install during a" \
    "trial overwrites the revert slot"
if grep -q 'RAUC_BUNDLE_HOOKS\[hooks\]' "$BUNDLE"; then
  fail "the bundle declares hooks; an install-check turns off RAUC's compatible check"
fi
grep -qE '^RAUC_SLOT_rootfs\[hooks\] = "post-install"$' "$BUNDLE" ||
  fail "the bundle runs no post-install hook, so the new slot has no atcd unit"

# ── The D-Bus policy ─────────────────────────────────────────────────────────

policy_block() {
  awk -v open="$1" 'index($0, open) { inside = 1; next } inside && /<\/policy>/ { exit } inside { print }' "$POLICY"
}
grep -q '<allow send_destination="de.pengutronix.rauc"/>' < <(policy_block '<policy user="atc">') ||
  fail "the D-Bus policy does not let user atc call RAUC"
grep -q '<allow own="de.pengutronix.rauc"/>' < <(policy_block '<policy user="root">') ||
  fail "the D-Bus policy does not let root own the RAUC name"
grep -q '<deny send_destination="de.pengutronix.rauc"/>' < <(policy_block '<policy context="default">') ||
  fail "the D-Bus policy's default context does not deny RAUC"
if grep -q '<allow' < <(policy_block '<policy context="default">'); then
  fail "the D-Bus policy's default context allows something"
fi
grep -q 'rm -f .*de\.pengutronix\.rauc\.conf' "$RAUC_APPEND" ||
  fail "rauc_%.bbappend keeps the stock policy, which lets any user call RAUC"
grep -qx 'RRECOMMENDS:${PN}:remove = "${PN}-mark-good"' "$RAUC_APPEND" ||
  fail "rauc_%.bbappend keeps rauc-mark-good, which confirms every trial that" \
    "reaches userspace"

# ── The root-side units: the trial deadline and the reboot request ───────────

grep -qx 'OnBootSec=15min' "$OS_DIR/atc-os-trial-deadline.timer" ||
  fail "the trial deadline timer does not fire 15 minutes after boot"
grep -q 'rauc status --output-format=shell' "$OS_DIR/atc-os-trial-deadline" ||
  fail "the trial deadline does not read rauc status"
grep -qE '^ *exec systemctl --no-block reboot$' "$OS_DIR/atc-os-trial-deadline" ||
  fail "the trial deadline never reboots, so an unconfirmed trial stays up"
grep -qxF 'if [ "$trial" != "$slot" ]; then' "$OS_DIR/atc-os-trial-deadline" ||
  fail "the trial deadline reboots a slot that is not on trial, which loops" \
    "every 15 minutes on a lost boot environment"
for request in /var/atc/os/reboot-request /var/atc/state/os/reboot-request; do
  grep -qx "PathExists=$request" "$OS_DIR/atc-os-reboot.path" ||
    fail "the reboot path unit does not watch $request"
done
rm_at="$(line_of 'ExecStart=/bin/rm -f /var/atc/os/reboot-request /var/atc/state/os/reboot-request' "$OS_DIR/atc-os-reboot.service")"
reboot_at="$(line_of 'ExecStart=/bin/systemctl --no-block reboot' "$OS_DIR/atc-os-reboot.service")"
if [ -z "$rm_at" ] || [ -z "$reboot_at" ] || [ "$rm_at" -gt "$reboot_at" ]; then
  fail "the reboot service does not remove the request before it reboots, so" \
    "the next boot reboots again"
fi

# atcd's binary and its store are under /var/atc, the data partition. On both
# backends that mount is nofail, so a slow, missing or damaged store does not
# stop the boot. Without this drop-in, atcd.service then starts against an
# empty /var/atc on the rootfs and fails. The Rust bootstrap renders
# atcd.service, so the image orders it with a drop-in in /usr/lib, which the
# bundle hook never carries.
if ! grep -qx '\[Unit\]' "$OS_DIR/10-atc-store.conf" ||
  ! grep -qx 'RequiresMountsFor=/var/atc' "$OS_DIR/10-atc-store.conf"; then
  fail "the atcd drop-in does not require the /var/atc mount (RequiresMountsFor=/var/atc in [Unit])"
fi
grep -qF 'file://10-atc-store.conf' "$OS_RECIPE" ||
  fail "atc-os does not fetch the atcd store drop-in"
grep -qxF '    install -m 0644 ${WORKDIR}/10-atc-store.conf ${D}${systemd_system_unitdir}/atcd.service.d/' "$OS_RECIPE" ||
  fail "atc-os does not install the atcd store drop-in in atcd.service.d"

# The slot delta default: a script that a drop-in runs before each start of
# atcd. The recipe installs both in one block, with ATC_OS_SLOT_DELTA = "1"
# alone.
delta_block="$(sed -n '/^    if \[ "${ATC_OS_SLOT_DELTA}" = "1" \]; then$/,/^    fi$/p' "$OS_RECIPE")"
delta_conf="$(sed -n 's|^        install -m 0644 ${WORKDIR}/\([^ /]*\) ${D}${systemd_system_unitdir}/atcd.service.d/$|\1|p' <<< "$delta_block")"
grep -qxF '        install -m 0755 ${WORKDIR}/atc-os-slot-delta ${D}${libexecdir}/atc-os/' <<< "$delta_block" ||
  fail "atc-os does not install atc-os-slot-delta with ATC_OS_SLOT_DELTA = \"1\""
[ "$(grep -c 'install .*slot-delta' "$OS_RECIPE")" = 2 ] ||
  fail "atc-os installs a slot delta file outside the ATC_OS_SLOT_DELTA block"
if [ -z "$delta_conf" ]; then
  fail "atc-os does not install the slot delta drop-in in atcd.service.d with ATC_OS_SLOT_DELTA = \"1\""
elif [ ! -f "$OS_DIR/$delta_conf" ]; then
  fail "atc-os installs the slot delta drop-in $delta_conf, which does not exist"
else
  # systemd sorts drop-ins by name. Bootstrap can write atc-boot-guard.conf, and
  # its empty ExecStartPre= clears each command before it.
  [ "$(printf '%s\n' atc-boot-guard.conf "$delta_conf" | LC_ALL=C sort | tail -n 1)" = "$delta_conf" ] ||
    fail "the slot delta drop-in $delta_conf sorts before atc-boot-guard.conf, which clears it"
  delta_pre="$(SYSTEM_CONF="$OS_DIR/$delta_conf" conf_value Service ExecStartPre)"
  [ "${delta_pre#-}" = /usr/libexec/atc-os/atc-os-slot-delta ] ||
    fail "the slot delta drop-in does not run /usr/libexec/atc-os/atc-os-slot-delta in [Service]"
  [ "${delta_pre#-}" != "$delta_pre" ] ||
    fail "the slot delta drop-in has no '-' prefix, so a failed script stops atcd"
  # An empty ExecStartPre=, a User= or a TimeoutStartSec= would break the unit.
  [ "$(code "$OS_DIR/$delta_conf")" = "[Service]
ExecStartPre=$delta_pre" ] ||
    fail "the slot delta drop-in holds more than its one ExecStartPre line in [Service]"
fi
# The test of the script sets both paths, so it cannot see a wrong default. With
# one, the script changes nothing and exits 0.
grep -qF '"${ATCD_BIN:-/usr/local/bin/atcd}"' "$OS_DIR/atc-os-slot-delta" ||
  fail "atc-os-slot-delta does not run /usr/local/bin/atcd by default"
grep -qF '"${ATCD_STORE_ROOT:-/var/atc}"' "$OS_DIR/atc-os-slot-delta" ||
  fail "atc-os-slot-delta does not use the store /var/atc by default"
for f in atc-os-slot-delta zz-atc-slot-delta.conf; do
  grep -qxF "    file://$f \\" "$OS_RECIPE" || fail "atc-os does not fetch $f"
done
grep -qx 'RDEPENDS:${PN} = "rauc coreutils"' "$OS_RECIPE" ||
  fail "atc-os does not require coreutils, which has the timeout that atc-os-slot-delta runs"

# RAUC's GRUB backend reads and writes the grubenv on the ESP, and the ESP
# mount is nofail on that backend. Without this drop-in, rauc.service starts
# against the empty /boot on the rootfs. It installs on atc-slot-grub only:
# the nvbootctrl backend mounts no /boot.
if ! grep -qx '\[Unit\]' "$OS_DIR/10-atc-boot.conf" ||
  ! grep -qx 'RequiresMountsFor=/boot' "$OS_DIR/10-atc-boot.conf"; then
  fail "the RAUC drop-in does not require the /boot mount (RequiresMountsFor=/boot in [Unit])"
fi
grep -qx 'SRC_URI:append:atc-slot-grub = " file://10-atc-boot.conf"' "$OS_RECIPE" ||
  fail "atc-os does not fetch the RAUC boot drop-in on atc-slot-grub"
grep -qxF '    install -m 0644 ${WORKDIR}/10-atc-boot.conf ${D}${systemd_system_unitdir}/rauc.service.d/' \
  < <(sed -n '/^do_install:append:atc-slot-grub() {$/,/^}$/p' "$OS_RECIPE") ||
  fail "atc-os does not install the RAUC boot drop-in in rauc.service.d on atc-slot-grub"

# The watchdog the drop-in feeds. poky's qemux86-64 kernel does not build the
# i6300esb driver, so without the fragment RuntimeWatchdogSec arms nothing.
grep -qx 'RuntimeWatchdogSec=30s' "$OS_DIR/10-atc-watchdog.conf" ||
  fail "the watchdog drop-in does not set RuntimeWatchdogSec=30s"
grep -qx 'CONFIG_I6300ESB_WDT=y' "$WATCHDOG_CFG" ||
  fail "the kernel fragment does not build the i6300esb driver in"
grep -qx 'SRC_URI:append:qemux86-64 = " file://atc-watchdog.cfg"' "$KERNEL_APPEND" ||
  fail "the kernel bbappend does not apply the watchdog fragment on qemux86-64"

# RAUC streaming. RAUC reads a bundle URL through an NBD device. Without one of
# these parts the image still builds, and every OS update is a full download.
# meta-rauc builds NBD into the qemu kernel. The Jetson kernel needs the
# fragment of this layer. A second line can cancel the first one, so the three
# kernel files hold exactly these lines, and one line names PACKAGECONFIG.
[ "$(code "$RAUC_APPEND" | grep PACKAGECONFIG)" = 'PACKAGECONFIG:append = " network streaming"' ] ||
  fail "rauc-atc.inc does not build RAUC with network and streaming"
[ "$(code "$STREAM_CFG")" = 'CONFIG_BLK_DEV_NBD=y' ] ||
  fail "atc-rauc-stream.cfg is not CONFIG_BLK_DEV_NBD=y alone"
[ "$(code "$TEGRA_KERNEL_APPEND")" = 'FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI:append = " file://atc-rauc-stream.cfg"' ] ||
  fail "linux-jammy-nvidia-tegra-atc.inc is not the two lines that apply files/atc-rauc-stream.cfg"
[ "$(code "$TEGRA_KERNEL_BBAPPEND")" = "require \${@bb.utils.contains('DISTRO_FEATURES', 'atc', 'linux-jammy-nvidia-tegra-atc.inc', '', d)}" ] ||
  fail "$(basename "$TEGRA_KERNEL_BBAPPEND") is not the one line that requires linux-jammy-nvidia-tegra-atc.inc with the atc feature"

# The layer owns the RAUC version: atcd drives RAUC, and rauc-native signs
# the bundles that the device's RAUC reads.
# Each name must be assigned exactly once: bitbake uses the last assignment,
# so a second line below the pin replaces it. `export NAME = ` assigns too, and
# `unset NAME` removes the pin.
assigned='^[[:space:]]*((export|unset)[[:space:]]+)?'
[ "$(grep -cE "${assigned}ATC_RAUC_VERSION([[:space:]:?+.=]|$)" "$ATC_CONF")" = 1 ] ||
  fail "atc.inc does not assign ATC_RAUC_VERSION exactly once"
rauc_version="$(sed -n 's/^ATC_RAUC_VERSION = "\(.*\)"$/\1/p' "$ATC_CONF")"
[[ "$rauc_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  fail "atc.inc does not pin ATC_RAUC_VERSION to a release version, it is '$rauc_version'"
for pkg in rauc rauc-native nativesdk-rauc; do
  grep -qxF "PREFERRED_VERSION_$pkg = \"\${ATC_RAUC_VERSION}\"" "$ATC_CONF" ||
    fail "atc.inc does not pin PREFERRED_VERSION_$pkg to ATC_RAUC_VERSION"
  n="$(grep -cE "${assigned}PREFERRED_VERSION_${pkg}([[:space:]:?+.=]|$)" "$ATC_CONF")"
  [ "$n" = 1 ] ||
    fail "atc.inc assigns PREFERRED_VERSION_$pkg $n times, and bitbake uses the last one"
done
# ATC_OS_SLOT_DELTA has one assignment in the whole layer, and it is weak, so a
# build can set it. The recipes only read it.
delta_set="$(cd "$L" && grep -rE "${assigned}ATC_OS_SLOT_DELTA([[:space:]:?+.=]|\$)" \
  --include='*.bb' --include='*.bbappend' --include='*.inc' --include='*.bbclass' --include='*.conf' .)"
[ "$delta_set" = './conf/distro/include/atc.inc:ATC_OS_SLOT_DELTA ??= "1"' ] ||
  fail "the one assignment of ATC_OS_SLOT_DELTA in the layer is not '??= \"1\"' in atc.inc: $delta_set"
# One line names BUNDLE_ARGS. A build configuration can still change it, so
# scripts/qemu-rauc-proof.sh reads the result from a built bundle.
[ "$(code "$BUNDLE" | grep BUNDLE_ARGS)" = "BUNDLE_ARGS:prepend = \"\${@'--mksquashfs-args=\\\"-noI -noD -noF -noX\\\" ' if d.getVar('ATC_OS_SLOT_DELTA') == '1' else ''}\"" ] ||
  fail "atc-bundle.bb does not build an uncompressed bundle with ATC_OS_SLOT_DELTA = \"1\" alone"
# PREFERRED_VERSION falls back to another recipe when no recipe has that
# version. The version guard skips every other version, so the build stops.
if ! grep -qxF '        raise bb.parse.SkipRecipe("%s is version %s, and the atc distro pins "' "$RAUC_VERSION_INC" ||
  ! grep -qxF "    pv = d.getVar('PV')" "$RAUC_VERSION_INC" ||
  ! grep -qxF "    if pv != want:" "$RAUC_VERSION_INC" ||
  ! grep -qxF "    want = d.getVar('ATC_RAUC_VERSION')" "$RAUC_VERSION_INC"; then
  fail "rauc-version-atc.inc does not skip a RAUC recipe whose PV is not ATC_RAUC_VERSION"
fi
grep -qx 'require rauc-version-atc.inc' "$RAUC_APPEND" ||
  fail "rauc-atc.inc does not require rauc-version-atc.inc, so the device's RAUC can fall back to git"
for f in "${RAUC_NATIVE_APPENDS[@]}"; do
  grep -qxF "require \${@bb.utils.contains('DISTRO_FEATURES', 'atc', 'rauc-version-atc.inc', '', d)}" "$f" ||
    fail "$(basename "$f") does not require rauc-version-atc.inc with the atc feature"
done

# ── atcd's service and store ────────────────────────────────────────────────
#
# The image carries the end state of a device-side `atcd install`. The unit
# runs the store's atcd, and atcd-store-seed fills an empty store from the
# image's copy. Both must name the same link, or a seeded store never starts.
store_link="$(sed -n 's/^ATCD_STORE_LINK = "\(.*\)"$/\1/p' "$ATCD_RECIPE")"
guard="$(sed -n 's/^ATCD_LIBEXEC = "\(.*\)"$/\1/p' "$ATCD_RECIPE")/atcd-boot-confirm.sh"
[ "$store_link" = /var/atc/channel/agency/atcd/delivery/current/atcd/atcd ] ||
  fail "ATCD_STORE_LINK is '$store_link', not the store's current atcd"
grep -qE "^ExecStart=$store_link run .*--store-root /var/atc( |\$)" "$ATCD_FILES/atcd.service" ||
  fail "atcd.service does not run $store_link on the store /var/atc"
grep -qx "ExecStartPre=$guard" "$ATCD_FILES/atcd.service" ||
  fail "atcd.service does not run the boot-confirm guard $guard before atcd"
# Two lines after the guard remove the enrollment token that the device used.
# The first runs as user atc and compares the token with the record in the
# store. The second runs as root ("+") and opens no file of user atc. "-" lets
# atcd start when a line fails.
mapfile -t pre < <(grep '^ExecStartPre=' "$ATCD_FILES/atcd.service")
if [ "${#pre[@]}" != 3 ] || [ "${pre[0]}" != "ExecStartPre=$guard" ] ||
  [[ "${pre[1]}" != "ExecStartPre=-/bin/sh -c '"*'touch "$$m"'* ]] ||
  [[ "${pre[2]}" != "ExecStartPre=-+/bin/sh -c '"*'rm -f "$$t"'* ]]; then
  fail "atcd.service does not remove the spent enrollment token after the guard"
fi
if [[ "${pre[2]:-}" == *"/var/atc"* ]]; then
  fail "the root line of atcd.service names a path in the store of user atc"
fi
grep -qE '^RDEPENDS:\$\{PN\}-service \+= ".*\bcoreutils\b' "$ATCD_RECIPE" ||
  fail "atcd-service does not need coreutils, so the token lines have no head -c"
grep -qE '^RDEPENDS:\$\{PN\}-service \+= ".*\bfindutils\b' "$ATCD_RECIPE" ||
  fail "atcd-service does not need findutils, which the install of atcd uses"
grep -qx 'Requires=atcd-store-seed.service' "$ATCD_FILES/atcd.service" ||
  fail "atcd.service does not require atcd-store-seed.service, so a fresh store never starts"
grep -qE '^After=.*\batcd-store-seed\.service\b' "$ATCD_FILES/atcd.service" ||
  fail "atcd.service can start before atcd-store-seed.service fills the store"
# No start limit, as in the unit that `atc bootstrap` writes. With a limit, a
# few failed starts stop atcd until a reboot, and server delivery of atcd
# refuses the unit. A drop-in can set one too. systemd allows spaces around a
# key.
if ! grep -qx 'StartLimitIntervalSec=0' < <(sed -n '/^\[Unit\]$/,/^\[Service\]$/p' "$ATCD_FILES/atcd.service") ||
  [ "$(cat "$ATCD_FILES/atcd.service" "$ATCD_FILES"/*.conf "$OS_DIR"/*.conf | grep -cE '^[[:space:]]*StartLimit')" != 1 ]; then
  fail "atcd.service or a drop-in has a start limit, so a few failed starts stop atcd until a reboot"
fi
# The seed is complete only when user atc can run the store's atcd. The unit
# keys on the done marker. The script writes it last, once, and only after
# that check. A key on the atcd link would skip a store that a power cut
# stopped between install-self and the grants.
grep -qx 'ConditionPathExists=!/var/atc/.atcd-seed-done' "$ATCD_FILES/atcd-store-seed.service" ||
  fail "atcd-store-seed.service does not key on the done marker, so an incomplete seed is never repeated"
grep -qx 'DONE="$STORE/.atcd-seed-done"' "$ATCD_FILES/atcd-store-seed" ||
  fail "atcd-store-seed writes another done marker than the unit reads"
# The last steps, without comments and syncs: the runnable check, its exit
# lines, then the one write of the done marker.
seed_tail="$(grep -vE '^[[:space:]]*(#|$)' "$ATCD_FILES/atcd-store-seed" | grep -vx 'sync' | tail -n 5)"
seed_tail_want='runnable || {
  echo "atcd-store-seed: user atc cannot run $LINK; the next boot tries again" >&2
  exit 1
}
touch "$DONE"'
if [ "$seed_tail" != "$seed_tail_want" ] ||
  [ "$(grep -c 'DONE' "$ATCD_FILES/atcd-store-seed")" != 2 ] ||
  [ "$(grep -c 'atcd-seed-done' "$ATCD_FILES/atcd-store-seed")" != 1 ]; then
  fail "atcd-store-seed does not write the done marker once, last, after it checks that atc can run atcd"
fi
grep -qxF "  su -s /bin/sh -c \"test -s '\$LINK' && test -x '\$LINK'\" atc" "$ATCD_FILES/atcd-store-seed" ||
  fail "atcd-store-seed does not check, as user atc, that the store's atcd can run"
grep -qx 'if \[ ! -s "$LINK" \]; then' "$ATCD_FILES/atcd-store-seed" ||
  fail "atcd-store-seed does not keep a store that already has an atcd binary"
# The grants run on every run, after install-self and before the check. A
# power cut can stop them part way, so no branch may skip them. The span is
# from the `fi` that closes the install-self branch to the check. It holds no
# conditional, and it holds the four grant lines in order.
seed_file="$ATCD_FILES/atcd-store-seed"
install_if="$(grep -nxF 'if [ ! -s "$LINK" ]; then' "$seed_file" | head -n 1 | cut -d: -f1)"
check_line="$(grep -nxF 'runnable || {' "$seed_file" | head -n 1 | cut -d: -f1)"
install_fi=""
if [ -n "$install_if" ]; then
  install_fi="$(awk -v from="$install_if" 'NR > from && /^fi$/ { print NR; exit }' "$seed_file")"
fi
grant_span=""
if [ -n "$install_fi" ] && [ -n "$check_line" ] && [ "$install_fi" -lt "$check_line" ]; then
  grant_span="$(sed -n "$((install_fi + 1)),$((check_line - 1))p" "$seed_file" | grep -vE '^[[:space:]]*(#|$)')"
fi
grant_order=""
for step in 'chown -R atc:atc "$STORE"' 'for p in "$target" "$LINK"; do' \
  '    [ -L "$d" ] || chmod g+x "$d"' 'chmod g+x "$STORE"'; do
  grant_order="$grant_order $(grep -nxF -- "$step" <<< "$grant_span" | head -n 1 | cut -d: -f1)"
done
# shellcheck disable=SC2086  # word splitting of the line numbers is the point
if [ -z "$grant_span" ] ||
  grep -qE '^[[:space:]]*(if|elif|else|fi|case|esac|until)([[:space:]]|;|$)' <<< "$grant_span" ||
  [ "$(printf '%s\n' $grant_order | wc -l)" != 4 ] ||
  [ "$(printf '%s\n' $grant_order)" != "$(printf '%s\n' $grant_order | sort -n)" ]; then
  fail "atcd-store-seed does not repeat the grants on every run, before it checks that atc can run atcd"
fi
# The unit names the script by the path the recipe installs it to.
grep -qx 'ExecStart=@LIBEXECDIR@/atcd/atcd-store-seed' "$ATCD_FILES/atcd-store-seed.service" ||
  fail "atcd-store-seed.service does not run @LIBEXECDIR@/atcd/atcd-store-seed"
grep -qxF "    sed -i 's#@LIBEXECDIR@#\${libexecdir}#' \${D}\${systemd_system_unitdir}/atcd-store-seed.service" "$ATCD_RECIPE" ||
  fail "the atcd recipe does not write libexecdir into atcd-store-seed.service"
grep -qxF '    install -m 0755 ${WORKDIR}/atcd-store-seed ${D}${libexecdir}/atcd/' "$ATCD_RECIPE" ||
  fail "the atcd recipe does not install atcd-store-seed in libexecdir/atcd"
grep -qx 'RequiresMountsFor=/var/atc' "$ATCD_FILES/atcd-store-seed.service" ||
  fail "atcd-store-seed.service can seed the slot's empty mount point"
grep -qx "LINK=\"\$STORE/${store_link#/var/atc/}\"" "$ATCD_FILES/atcd-store-seed" ||
  fail "atcd-store-seed checks another link than atcd.service runs"
grep -qx 'd /var/atc 0750 atc atc -' "$ATCD_FILES/atcd.conf" ||
  fail "atcd.conf does not make /var/atc 0750 atc:atc; atc-hooks cannot traverse the store"
# Fixed ids, from the atcd-service package, so both slots agree on the store's
# owners. Other groups may come before atc; atc is the last entry.
grep -qE '^GROUPADD_PARAM:\$\{PN\}-service = "([^"]*; )?--system -g \$\{ATC_GID\} atc"$' "$ATCD_RECIPE" ||
  fail "the atcd recipe does not create group atc with the fixed ATC_GID"
grep -qE -- '--system -u \$\{ATC_UID\} -g atc .* atc; ' "$ATCD_RECIPE" ||
  fail "the atcd recipe does not create user atc with the fixed ATC_UID"
grep -qE -- '--system -u \$\{ATC_HOOKS_UID\} -g atc -G atc ' "$ATCD_RECIPE" ||
  fail "the atcd recipe does not create user atc-hooks with the fixed ATC_HOOKS_UID"
if grep -qE '(useradd|groupadd)[^;]* atc(-hooks)?;' "$RUNTIME"; then
  fail "the runtime profile creates atc or atc-hooks; the atcd package owns them"
fi
if grep -E '^FILES' "$ATCD_RECIPE" | grep -q '/var/atc'; then
  fail "the atcd package ships a path under /var/atc, the data partition's mount point"
fi

# ── The runtime profile ──────────────────────────────────────────────────────

for img in "$IMAGE" "$SLOT_IMAGE"; do
  grep -qE '^require (recipes-core/images/)?atc-ab-runtime\.inc$' "$img" ||
    fail "$(basename "$img") does not require atc-ab-runtime.inc"
done
# The GRUB mounts are the body of that backend's variant of the fstab
# function. A line outside it would reach a Tegra slot, whose flash layout has
# no atcesp and no atcdata, and the boot would wait on a missing partition.
grub_fstab="$(sed -n '/^atc_install_fstab_entries:atc-slot-grub() {$/,/^}$/p' "$RUNTIME")"
grep -q '^PARTLABEL=atcdata  */var/atc ' <<< "$grub_fstab" ||
  fail "the runtime profile mounts no PARTLABEL=atcdata on /var/atc on atc-slot-grub," \
    "so the store would live inside the slot being replaced"
grep -q '^PARTLABEL=atcesp  */boot ' <<< "$grub_fstab" ||
  fail "the runtime profile mounts no PARTLABEL=atcesp on /boot on atc-slot-grub, so" \
    "RAUC cannot reach the boot environment"
# The nvbootctrl mounts are the body of that backend's variant. NVIDIA's
# redundant NVMe layout has UDA outside APP and APP_b, and the store goes there.
nv_fstab="$(sed -n '/^atc_install_fstab_entries:atc-slot-nvbootctrl() {$/,/^}$/p' "$RUNTIME")"
grep -q '^PARTLABEL=UDA  */var/atc  *ext4  *[^ ]*x-systemd\.growfs' <<< "$nv_fstab" ||
  fail "the runtime profile mounts no PARTLABEL=UDA on /var/atc with x-systemd.growfs on" \
    "atc-slot-nvbootctrl, so the Tegra store lives inside the slot being replaced"
if grep -q 'PARTLABEL=' < <(sed -e '/^atc_install_fstab_entries:atc-slot-grub() {$/,/^}$/d' \
  -e '/^atc_install_fstab_entries:atc-slot-nvbootctrl() {$/,/^}$/d' \
  -e '/^atc_install_fstab_entries:atc-rauc-child-slots() {$/,/^}$/d' "$RUNTIME" | grep -v '^#'); then
  fail "the runtime profile mounts a PARTLABEL outside a backend variant," \
    "so one backend's slot waits on a partition its layout does not have"
fi
grep -q '^PARTLABEL=UDA  */var/atc  *ext4  *[^ ]*\bnofail\b' <<< "$nv_fstab" ||
  fail "the Tegra UDA mount has no nofail, so a UDA that cannot mount drops both" \
    "slots into emergency mode, with no network"
# The GRUB mounts are nofail for the same reason: both slots share the ESP and
# the store, so one that cannot mount must not stop the boot in emergency mode.
for label in atcesp atcdata; do
  opts="$(awk -v l="PARTLABEL=$label" '$1 == l { print $4 }' <<< "$grub_fstab")"
  case ",$opts," in
    *,nofail,*) ;;
    *) fail "the GRUB $label mount has no nofail, so a $label that cannot mount" \
      "drops both slots into emergency mode, with no network" ;;
  esac
  case ",$opts," in
    *,x-systemd.device-timeout=*) ;;
    *) fail "the GRUB $label mount has no x-systemd.device-timeout, so a missing" \
      "$label holds the boot for the 90 s default" ;;
  esac
done
for want in 'DATAFILE:atc-slot-nvbootctrl = "atc-uda.img"' \
  'IMAGE_TEGRAFLASH_DATA:atc-slot-nvbootctrl = "${DEPLOY_DIR_IMAGE}/atc-uda.ext4"'; do
  grep -qxF -- "$want" "$RUNTIME" ||
    fail "the Tegra image does not flash atc-uda.ext4 to UDA, so a reflash keeps the old store"
done
if grep -qE 'PARTLABEL=(atcesp|atcdata)' <<< "$nv_fstab"; then
  fail "the nvbootctrl mounts name a GRUB partition"
fi
for pkg in rauc rauc-conf atc-os; do
  grep -qE "^IMAGE_INSTALL \\+= \"([^\"]* )?$pkg( [^\"]*)?\"" "$RUNTIME" ||
    fail "the runtime profile does not install $pkg"
done
# Each backend brings its own writer of the boot state, keyed on the seam.
grep -qx 'inherit atc-slot-backend' "$RUNTIME" ||
  fail "the runtime profile does not inherit atc-slot-backend, so its backend lines never apply"
grep -qE '^IMAGE_INSTALL:append:atc-slot-grub = " grub-editenv"$' "$RUNTIME" ||
  fail "the runtime profile does not install grub-editenv on atc-slot-grub alone"
for pkg in atc-nvbootctrl atc-tegra-capsule; do
  grep -qE "^IMAGE_INSTALL:append:atc-slot-nvbootctrl = \" ([^\"]* )?$pkg( [^\"]*)?\"\$" "$RUNTIME" ||
    fail "the runtime profile does not install $pkg on atc-slot-nvbootctrl"
done
if grep -q 'atc_install_fstab_entries' "$IMAGE" "$SLOT_IMAGE"; then
  fail "an image recipe writes fstab lines itself; the runtime profile owns them"
fi

# ── grub.cfg: the defaults and the read ──────────────────────────────────────

defaults_body="$(grub_function_body atc_set_defaults)"
for entry in "${DEFAULTS[@]}"; do
  name="${entry%%=*}" value="${entry#*=}"
  case "$value" in *" "*) value="\"$value\"" ;; esac
  grep -qx " *set $name=$value" <<< "$defaults_body" ||
    fail "grub.cfg's fail-closed defaults do not set $name=$value"
done

defaults_line="$(grep -m1 -n '^atc_set_defaults$' "$GRUB_CFG" | cut -d: -f1)"
load_line="$(grep -m1 -n '^atc_load_env$' "$GRUB_CFG" | cut -d: -f1)"
if [ -z "$defaults_line" ] || [ -z "$load_line" ] || [ "$defaults_line" -gt "$load_line" ]; then
  fail "grub.cfg does not set its defaults before it reads the environment"
fi

valid_body="$(grub_function_body atc_env_valid)"
for var in $GRUB_VARS; do
  grep -qE "^ +if \\[ \"\\\$$var\" != " <<< "$valid_body" ||
    fail "grub.cfg's validity check does not constrain \$$var"
done

load_body="$(grub_function_body atc_load_env)"
clear_at="$(grep -m1 -n 'atc_clear_env' <<< "$load_body" | cut -d: -f1)"
read_at="$(grep -m1 -n 'load_env --file' <<< "$load_body" | cut -d: -f1)"
if [ -z "$read_at" ]; then
  fail "grub.cfg's atc_load_env reads no environment"
elif [ -z "$clear_at" ] || [ "$clear_at" -gt "$read_at" ]; then
  fail "grub.cfg reads the environment without clearing the variables first," \
    "so a partial block inherits the defaults"
fi
grep -q 'atc_set_defaults' <<< "$load_body" ||
  fail "grub.cfg's atc_load_env does not restore the defaults on a bad read"

for var in $GRUB_VARS; do
  grep -qx " *set $var=invalid" < <(grub_function_body atc_clear_env) ||
    fail "grub.cfg's atc_clear_env does not clear $var to a value no domain accepts"
done

for verb in load_env save_env; do
  listed="$(grep -m1 -oE "$verb --file \(\\\$atc_esp\)\\\$atc_env .*" "$GRUB_CFG" |
    sed -E 's/;? *then$//' | cut -d' ' -f4-)"
  [ "$listed" = "$GRUB_VARS" ] ||
    fail "grub.cfg's $verb names '$listed', not the seven variables '$GRUB_VARS'"
done

# ── grub.cfg: the five branches ──────────────────────────────────────────────

# The confirm runs BEFORE the head is chosen, so an install into the other
# slot after a mark-good still starts a trial of that slot.
EXPECT_SEQUENCE=(
  'atc_load_env'
  'if [ "$ATC_TRIAL" = "A" -a "$A_OK" = "1" -a "$A_TRY" = "0" ]; then'
  '    set atc_confirmed=1'
  'if [ "$ATC_TRIAL" = "B" -a "$B_OK" = "1" -a "$B_TRY" = "0" ]; then'
  '    set atc_confirmed=1'
  'if [ "$atc_confirmed" = "1" ]; then'
  '    set ATC_STEADY=$ATC_TRIAL'
  '    set ATC_TRIAL=none'
  '    if ! atc_save_env; then'
  '        if [ "$atc_slot" = "A" -a "$A_OK" = "1" ]; then'
  '            set atc_head=A'
  '        if [ "$atc_slot" = "B" -a "$B_OK" = "1" ]; then'
  '            set atc_head=B'
  'if [ -z "$atc_head" ]; then'
  'elif [ "$atc_head" = "$ATC_STEADY" ]; then'
  '    set atc_boot=$atc_head'
  'elif [ "$atc_head" = "$ATC_TRIAL" ]; then'
)
previous=0
for line in "${EXPECT_SEQUENCE[@]}"; do
  at="$(awk -v after="$previous" -v want="$line" 'NR > after && $0 == want { print NR; exit }' "$GRUB_CFG")"
  if [ -z "$at" ]; then
    fail "grub.cfg lacks '$line' after line $previous. The decision is: load," \
      "confirm a marked trial, choose the head, then both-bad, steady, spent"
    break
  fi
  previous="$at"
done

grep -qx "    if atc_env_valid; then" < <(grub_function_body atc_load_env) ||
  fail "grub.cfg's atc_load_env does not act on atc_env_valid"
grep -qE '^regexp --set=1:atc_disk .* "\$atc_esp"$' "$GRUB_CFG" ||
  fail "grub.cfg does not take the slots' disk from the ESP's device name"

# The region of one branch: from its line to the next branch keyword.
branch_body() {
  awk -v start="$1" 'NR == start { inside = 1; next } inside && /^(elif|else|fi)/ { exit } inside { print }' "$GRUB_CFG"
}
spent_at="$(line_of 'elif [ "$atc_head" = "$ATC_TRIAL" ]; then' "$GRUB_CFG")"
new_at="$(awk -v after="${spent_at:-0}" 'NR > after && /^else$/ { print NR; exit }' "$GRUB_CFG")"
if [ -n "$spent_at" ]; then
  spent="$(branch_body "$spent_at")"
  for want in 'set A_OK=0' 'set B_OK=0' 'set ORDER="$ATC_STEADY $atc_head"' 'set ATC_TRIAL=none' 'set atc_boot=$ATC_STEADY' 'if ! atc_save_env; then'; do
    grep -qF -- "$want" <<< "$spent" ||
      fail "grub.cfg's spent branch does not '$want', so a failed trial is retried"
  done
fi
# A stale ATC_TRIAL is the hazard the confirm-first order exists for: a later
# install into that slot would read as a mark-good. So every branch that ends a
# trial clears it and acts on the save.
for branch in 'if [ -z "$atc_head" ]; then' 'elif [ "$atc_head" = "$ATC_STEADY" ]; then'; do
  at="$(line_of "$branch" "$GRUB_CFG")"
  [ -n "$at" ] || continue
  body="$(branch_body "$at")"
  for want in 'set ATC_TRIAL=none' 'if ! atc_save_env; then'; do
    grep -qF -- "$want" <<< "$body" ||
      fail "grub.cfg's branch '$branch' does not '$want', so a stale trial stays"
  done
done

if [ -z "$new_at" ]; then
  fail "grub.cfg has no new-trial branch"
else
  new="$(branch_body "$new_at")"
  for want in 'set ATC_TRIAL=$atc_head' 'set A_TRY=1' 'set B_TRY=1' 'if ! atc_save_env; then' 'set atc_boot=$ATC_STEADY'; do
    grep -qF -- "$want" <<< "$new" ||
      fail "grub.cfg's new-trial branch does not '$want'. A trial must record TRY=1" \
        "before the boot, and boot the steady slot when the record fails"
  done
fi

if grep -qE '^ +atc_save_env$' "$GRUB_CFG"; then
  fail "grub.cfg calls atc_save_env and discards its status, so a trial can" \
    "start without its count reaching the disk"
fi

# ── grub.cfg: the console and the boot ───────────────────────────────────────

term_line="$(grep -m1 -n '^ *terminal_output ' "$GRUB_CFG" | cut -d: -f1)"
first_echo_line="$(grep -m1 -n '^ *echo ' "$GRUB_CFG" | cut -d: -f1)"
if [ -z "$term_line" ]; then
  fail "grub.cfg never selects an output terminal, so a -nographic boot is silent"
elif [ -n "$first_echo_line" ] && [ "$term_line" -gt "$first_echo_line" ]; then
  fail "grub.cfg selects its output terminal after its first echo"
fi
grep -qE '^if \[ "\$grub_platform" = "efi" \]; then$' "$GRUB_CFG" ||
  fail "grub.cfg does not branch on grub_platform, so EFI or BIOS prints nothing"
grep -qE '^ +serial --unit=0 --speed=115200$' "$GRUB_CFG" ||
  fail "grub.cfg's non-EFI branch does not open serial unit 0 at 115200"
console_args="$(grep -m1 -oE '^set atc_console="[^"]*"' "$GRUB_CFG")"
grep -qE 'console=ttyS0[^ ]*"$' <<< "$console_args" ||
  fail "ttyS0 is not the LAST console, so a headless boot goes silent and has" \
    "no serial login"

linux_line="$(grep -m1 -n '^if ! linux /boot/bzImage ' "$GRUB_CFG" | cut -d: -f1)"
if [ -z "$linux_line" ]; then
  fail "grub.cfg does not test the result of 'linux', so an empty rootfs stops" \
    "at a GRUB prompt and nothing reverts"
else
  grep -qE '^ +reboot$' < <(sed -n "$linux_line,\$p" "$GRUB_CFG") ||
    fail "grub.cfg does not reboot after a failed 'linux'"
  for arg in 'root=PARTLABEL=$atc_root_label' 'rauc.slot=$atc_boot' 'panic=5'; do
    grep -qF -- "$arg" < <(sed -n "${linux_line}p" "$GRUB_CFG") ||
      fail "the kernel command line lacks '$arg'"
  done
  last_save="$(grep -n 'atc_save_env; then$' "$GRUB_CFG" | tail -1 | cut -d: -f1)"
  if [ -n "$last_save" ] && [ "$last_save" -gt "$linux_line" ]; then
    fail "grub.cfg saves the environment after 'linux', too late to count a boot"
  fi
fi
if grep -q 'atc\.slot=' "$GRUB_CFG"; then
  fail "grub.cfg still writes the old atc.slot=; RAUC reads rauc.slot="
fi
boot_line="$(grep -m1 -n '^boot$' "$GRUB_CFG" | cut -d: -f1)"
if [ -z "$boot_line" ]; then
  fail "grub.cfg never calls 'boot'"
elif ! grep -qx 'reboot' < <(sed -n "$boot_line,\$p" "$GRUB_CFG"); then
  fail "grub.cfg does not reboot after a failed 'boot'"
fi

for module in echo reboot regexp; do
  grep -qE "^GRUB_BUILDIN:append:qemux86-64 = \".*\\b$module\\b" "$GRUB_APPEND" ||
    fail "GRUB_BUILDIN does not add '$module' on qemux86-64, which grub.cfg runs"
done
# Only the GRUB backend's machine gets a changed GRUB or kernel. A line
# without the machine override changes the recipe for every machine.
for f in "$GRUB_APPEND" "$KERNEL_APPEND"; do
  if unscoped_statement "$f"; then
    fail "$(basename "$f") has a statement without the :qemux86-64 override"
  fi
done

# ── The image recipe and the initial environment ─────────────────────────────

grep -qx 'inherit atc-slot-backend' "$IMAGE" ||
  fail "atc-image-ab does not inherit atc-slot-backend, so its GRUB lines never apply"
grep -qE '^QB_DEFAULT_KERNEL:atc-slot-grub = "none"$' "$IMAGE" ||
  fail "the image does not set QB_DEFAULT_KERNEL = \"none\", so runqemu boots -kernel"
grep -qE '^QB_FSINFO:atc-slot-grub = "wic:no-kernel-in-fs"$' "$IMAGE" || fail "the image does not set QB_FSINFO"
grep -qE '^EFI_PROVIDER:atc-slot-grub = "grub-efi"$' "$IMAGE" || fail "the image does not select grub-efi"
grep -qE '^IMAGE_FSTYPES:append:atc-slot-grub = " wic"$' "$IMAGE" ||
  fail "the image builds no wic on atc-slot-grub, or builds one on every backend"
grep -qE '^WKS_FILE:atc-slot-grub = "atc-ab.wks.in"$' "$IMAGE" ||
  fail "the image does not name atc-ab.wks.in on atc-slot-grub alone"
# A plain GRUB line would reach a Tegra image: EFI_PROVIDER would replace
# meta-tegra's L4TLauncher with GRUB, and the wks would find no ESP layout.
if grep -qE '^(EFI_PROVIDER|WKS_FILE|IMAGE_EFI_BOOT_FILES|QB_[A-Z_]+)( |:append )' "$IMAGE"; then
  fail "atc-image-ab sets a GRUB, wic or qemu variable without :atc-slot-grub"
fi
grep -q 'atc-grub-env/grub.cfg;EFI/BOOT/grub.cfg' "$IMAGE" ||
  fail "the image does not overwrite the generated EFI/BOOT/grub.cfg"

[ "$(bb_value GRUB_ENVBLK_SIZE "$RECIPE")" = 1024 ] ||
  fail "the recipe does not write a 1024-byte environment block"
[ "$(bb_value GRUB_ENVBLK_HEADER "$RECIPE")" = "# GRUB Environment Block" ] ||
  fail "the recipe writes the wrong environment block header"
grep -q 'bbfatal' "$RECIPE" || fail "the recipe cannot fail on an oversized block"
if grep -q '\$((' < <(grep -v '^[[:space:]]*#' "$RECIPE"); then
  fail "the recipe uses arithmetic expansion, which bitbake's shell parser refuses"
fi

# The initial grubenv must be the defaults, so a first boot that reads it and
# one that cannot read it reach the same slot.
initial="$(sed -n '/atc_write_envblk \${DEPLOYDIR}\/atc-grub-env\/grubenv/,/^$/p' "$RECIPE" |
  grep -oE '"[^"]*"' | tr -d '"')"
expected="$(printf '%s\n' "${DEFAULTS[@]}")"
[ "$initial" = "$expected" ] ||
  fail "the initial grubenv is not the fail-closed defaults:" \
    "$(tr '\n' ',' <<< "$initial")"

kernel_path="$(grep -m1 -oE 'linux +/boot/[^ ]+' "$GRUB_CFG" | awk '{print $2}')"
machines="$(bb_value COMPATIBLE_MACHINE "$RECIPE")"
if [ "$kernel_path" = "/boot/bzImage" ] && [ "$machines" != "qemux86-64" ]; then
  fail "grub.cfg loads $kernel_path, the x86 kernel name, but COMPATIBLE_MACHINE" \
    "is '$machines'"
fi

# ── The slot backend seam ────────────────────────────────────────────────────
#
# The seam is one variable and one derived override. The map names the
# machines with a backend. Every other machine gets `none`: no A/B update
# path, and no change to the RAUC recipes a product BSP brings.

grep -qx 'ATC_SLOT_BACKEND ??= "none"' "$SEAM_MAP" ||
  fail "atc-slot-backend-map.bbclass does not default ATC_SLOT_BACKEND to none," \
    "so a machine without a backend gets the qemux86-64 RAUC configuration"
grep -qx 'ATC_SLOT_BACKEND:qemux86-64 ??= "grub"' "$SEAM_MAP" ||
  fail "atc-slot-backend-map.bbclass does not select grub on qemux86-64"
grep -qx 'ATC_SLOT_BACKEND:tegra234 ??= "nvbootctrl"' "$SEAM_MAP" ||
  fail "atc-slot-backend-map.bbclass does not select nvbootctrl on tegra234"
# The map is the one place a machine gets its backend. A value set in a recipe
# would key that recipe on a machine name, and the others would disagree.
stray_map="$(grep -rlE '^[[:space:]]*ATC_SLOT_BACKEND(:[A-Za-z0-9_-]+)*[[:space:]]*(\?\?=|\?=|:=|\+=|=)' \
  --include='*.bb' --include='*.bbappend' --include='*.inc' --include='*.bbclass' --include='*.conf' \
  "$L" | grep -vxF "$SEAM_MAP")"
[ -z "$stray_map" ] ||
  fail "ATC_SLOT_BACKEND is set outside atc-slot-backend-map.bbclass:" "$stray_map"
grep -qx 'inherit atc-slot-backend-map' "$SEAM" ||
  fail "atc-slot-backend.bbclass does not inherit atc-slot-backend-map, so no recipe has a backend"
grep -qxF 'OVERRIDES .= ":atc-slot-${ATC_SLOT_BACKEND}"' "$SEAM" ||
  fail "atc-slot-backend.bbclass does not derive the atc-slot-<backend> override"
# Every recipe that inherits the class differs by backend, so on `none` the
# class skips it. Without the skip, atc-image-ab fails on "nothing provides
# atc-grub-env" instead of naming the missing backend.
if ! grep -qF "if d.getVar('ATC_SLOT_BACKEND') == 'none':" "$SEAM" ||
  ! grep -qF 'raise bb.parse.SkipRecipe(' "$SEAM"; then
  fail "atc-slot-backend.bbclass does not skip its recipes on ATC_SLOT_BACKEND none"
fi

# The bbappends to other layers' RAUC and GRUB apply only with a backend. On
# `none` a product's own rauc-conf must build untouched. They read the map
# only: the full class would make the product's package machine-specific.
map_inherit="inherit \${@bb.utils.contains('DISTRO_FEATURES', 'atc', 'atc-slot-backend-map', '', d)}"
for f in "$RAUC_CONF_BBAPPEND" "$RAUC_BBAPPEND" "$GRUB_BBAPPEND"; do
  grep -qxF "$map_inherit" "$f" ||
    fail "$(basename "$f") does not read the backend map with the atc distro feature"
  if grep -qxE 'inherit (.* )?atc-slot-backend( .*)?' "$f"; then
    fail "$(basename "$f") inherits atc-slot-backend, which skips or re-arches another layer's recipe"
  fi
done
for pair in "$RAUC_CONF_BBAPPEND:rauc-conf-atc.inc" "$RAUC_BBAPPEND:rauc-atc.inc"; do
  f="${pair%:*}" inc="${pair##*:}"
  grep -qxF "require \${@'$inc' if (d.getVar('ATC_SLOT_BACKEND') or 'none') != 'none' else ''}" "$f" ||
    fail "$(basename "$f") applies $inc on ATC_SLOT_BACKEND none, so a product BSP" \
      "loses its own RAUC configuration"
done
grep -qxF "require \${@'grub-efi-atc.inc' if d.getVar('ATC_SLOT_BACKEND') == 'grub' else ''}" "$GRUB_BBAPPEND" ||
  fail "grub-efi_%.bbappend applies grub-efi-atc.inc off the GRUB backend"
for f in "$RAUC_CONF_APPEND" "$OS_RECIPE"; do
  grep -qxE 'inherit (.* )?atc-slot-backend( .*)?' "$f" ||
    fail "$(basename "$f") does not inherit atc-slot-backend, so its backend lines never apply"
done
grep -qE '^inherit (.* )?atc-slot-backend( .*)?$' "$BUNDLE" ||
  fail "atc-bundle.bb does not inherit atc-slot-backend, so its backend lines never apply"

# ── The trial predicate: the one backend call atc-os makes ───────────────────

for f in atc-os-pre-install atc-os-trial-deadline; do
  grep -qF 'SLOT_TRIAL="${ATC_SLOT_TRIAL:-/usr/libexec/atc-os/atc-slot-trial}"' "$OS_DIR/$f" ||
    fail "$f does not ask /usr/libexec/atc-os/atc-slot-trial"
  if grep -qE 'grub-editenv|grubenv|GRUBENV' < <(grep -v '^#' "$OS_DIR/$f"); then
    fail "$f reads the GRUB environment itself; only atc-slot-trial-grub may"
  fi
done
grep -qxF '    install -m 0755 ${WORKDIR}/atc-slot-trial-grub ${D}${libexecdir}/atc-os/atc-slot-trial' "$OS_RECIPE" ||
  fail "atc-os does not install atc-slot-trial-grub at /usr/libexec/atc-os/atc-slot-trial"
grep -qx 'do_install:append:atc-slot-grub() {' "$OS_RECIPE" ||
  fail "atc-os installs atc-slot-trial-grub on every backend; atc-nvbootctrl owns that path on Tegra"
grep -qx 'SRC_URI:append:atc-slot-grub = " file://atc-slot-trial-grub"' "$OS_RECIPE" ||
  fail "atc-os fetches atc-slot-trial-grub on every backend"
grep -qx 'PACKAGE_ARCH = "${MACHINE_ARCH}"' "$SEAM" ||
  fail "atc-slot-backend.bbclass does not make its recipes machine-specific, and two" \
    "machines of one tune can have two backends"

# ── The nvbootctrl system.conf ───────────────────────────────────────────────
#
# NVIDIA's boot chain selects the slot, so RAUC uses the custom backend that
# wraps nvbootctrl. Nothing of the GRUB contract may remain: a grubenv key would
# point RAUC at a file that does not exist on the board.

nv() { SYSTEM_CONF="$TEGRA_CONF" conf_value "$@"; }
[ "$(nv system bootloader)" = custom ] ||
  fail "system-nvbootctrl.conf does not select bootloader=custom"
[ "$(nv handlers bootloader-custom-backend)" = /usr/lib/rauc/atc-nvbootctrl-backend ] ||
  fail "system-nvbootctrl.conf does not name /usr/lib/rauc/atc-nvbootctrl-backend"
[ "$(nv handlers pre-install)" = /usr/libexec/atc-os/atc-os-pre-install ] ||
  fail "system-nvbootctrl.conf names no atc pre-install handler, so an install" \
    "during a trial overwrites the revert slot"
[ "$(nv system bundle-formats)" = verity ] ||
  fail "system-nvbootctrl.conf accepts plain bundles; a plain bundle over 2 GiB" \
    "is CVE-2026-34155"
[ "$(nv system compatible)" = 'atc-@MACHINE@' ] ||
  fail "the nvbootctrl compatible is not atc-@MACHINE@, so one bundle fits every Orin board"
grep -qF 'RAUC_BUNDLE_COMPATIBLE:atc-slot-nvbootctrl = "atc-${MACHINE}"' "$BUNDLE" ||
  fail "the bundle's nvbootctrl compatible is not atc-\${MACHINE}; RAUC refuses every bundle"
grep -qF 'sed -i '"'"'s/@MACHINE@/${MACHINE}/'"'"'' "$RAUC_CONF_APPEND" ||
  fail "rauc-conf-atc.inc does not substitute @MACHINE@ into system-nvbootctrl.conf"
grep -qx 'ATC_RAUC_SYSTEM_CONF:atc-slot-nvbootctrl = "system-nvbootctrl.conf"' "$RAUC_CONF_APPEND" ||
  fail "rauc-conf-atc.inc does not install system-nvbootctrl.conf on atc-slot-nvbootctrl"
if grep -qE '^grubenv=' "$TEGRA_CONF"; then
  fail "system-nvbootctrl.conf keeps the GRUB key grubenv"
fi
# ── The redundant Tegra layout and the capsule ───────────────────────────────
#
# system-nvbootctrl.conf names APP_b, which exists only in the redundant layout.
# The layout is machine-wide BSP config, so the UEFI firmware and the capsule
# read the same value as the image. It is redundant unless a build opts out.
grep -qx 'ATC_TEGRA_REDUNDANT ??= "1"' "$ATC_CONF" ||
  fail "atc.inc does not default ATC_TEGRA_REDUNDANT to 1, so a Tegra build" \
    "has no APP_b for system-nvbootctrl.conf to name"
grep -qx 'USE_REDUNDANT_FLASH_LAYOUT_DEFAULT:tegra234 = "${ATC_TEGRA_REDUNDANT}"' "$ATC_CONF" ||
  fail "atc.inc does not set USE_REDUNDANT_FLASH_LAYOUT_DEFAULT on tegra234;" \
    "an image-level value builds a non-redundant capsule"
grep -qE '^TEGRA_BOOTCONTROL_OVERLAYS:append:tegra234 = .*L4TConfiguration-AtcRootfsRetryCountMax\.dtbo' "$ATC_CONF" ||
  fail "atc.inc does not add the RootfsRetryCountMax overlay, so a trial gets three boots"
# The bundle carries the capsule under the name the hook stages.
grep -qx 'RAUC_BUNDLE_EXTRA_FILES:append:atc-slot-nvbootctrl = " tegra-bl.cap"' "$BUNDLE" ||
  fail "the bundle does not carry tegra-bl.cap on atc-slot-nvbootctrl, so firmware and" \
    "rootfs do not switch together"
# The opt-out: a single-APP layout skips the A/B image and the bundle, which
# need APP_b, with the reason. Without the guard they build and fail on the board.
for f in "$RUNTIME" "$BUNDLE"; do
  grep -qF "d.getVar('USE_REDUNDANT_FLASH_LAYOUT') != '1'" "$f" ||
    fail "$(basename "$f") does not refuse the single-APP layout on atc-slot-nvbootctrl"
done
grep -qx 'RAUC_BUNDLE_EXTRA_DEPENDS:append:atc-slot-nvbootctrl = " tegra-uefi-capsules"' "$BUNDLE" ||
  fail "the bundle does not depend on tegra-uefi-capsules on atc-slot-nvbootctrl"
grep -qF 'capsule="${RAUC_BUNDLE_MOUNT_POINT:-}/tegra-bl.cap"' "$HOOK" ||
  fail "the bundle hook does not stage \$RAUC_BUNDLE_MOUNT_POINT/tegra-bl.cap"
# The hook stages. Only the backend's set-primary arms, as its last step.
if grep -qE '"\$tool" arm|oe4t-set-uefi-OSIndications|OsIndications-' < <(grep -v '^ *#' "$HOOK"); then
  fail "the bundle hook arms the capsule; a failed install would leave it armed"
fi

for pair in 'slot.rootfs.0 A APP' 'slot.rootfs.1 B APP_b'; do
  read -r section bootname label <<< "$pair"
  [ "$(nv "$section" bootname)" = "$bootname" ] ||
    fail "system-nvbootctrl.conf [$section] does not have bootname=$bootname"
  [ "$(nv "$section" device)" = "/dev/disk/by-partlabel/$label" ] ||
    fail "system-nvbootctrl.conf [$section] does not name /dev/disk/by-partlabel/$label"
done

# ── The child-slot opt-in (ATC_RAUC_CHILD_SLOTS) ─────────────────────────────
#
# A lab layout on the nvbootctrl backend: kernel and dtb child slots under
# each rootfs, and RAUC's status on UDA. Off by default, and off it must change
# nothing: every line it adds is keyed on the atc-rauc-child-slots override.

# Off by default. The class defaults it to empty, and no layer file turns it on.
grep -qx 'ATC_RAUC_CHILD_SLOTS ??= ""' "$CHILD_CLASS" ||
  fail "atc-rauc-child-slots.bbclass does not default ATC_RAUC_CHILD_SLOTS to empty"
opt_in_dirs=()
for d in conf classes recipes-core recipes-bsp recipes-test dynamic-layers; do
  [ -d "$L/$d" ] && opt_in_dirs+=("$L/$d")
done
if grep -rqE '^[[:space:]]*ATC_RAUC_CHILD_SLOTS[[:space:]]*(\?\?=|\?=|:=|=)[[:space:]]*"1"' \
  "${opt_in_dirs[@]}"; then
  fail "a layer file sets ATC_RAUC_CHILD_SLOTS = \"1\"; the opt-in must stay off by default"
fi
grep -qxF "OVERRIDES .= \"\${@':atc-rauc-child-slots' if d.getVar('ATC_RAUC_CHILD_SLOTS') == '1' else ''}\"" "$CHILD_CLASS" ||
  fail "atc-rauc-child-slots.bbclass does not add the override for ATC_RAUC_CHILD_SLOTS = \"1\" alone"
grep -qF "d.getVar('ATC_SLOT_BACKEND') != 'nvbootctrl'" "$CHILD_CLASS" ||
  fail "atc-rauc-child-slots.bbclass does not refuse the opt-in on a backend other than nvbootctrl"
# The override must come after the backend's, or the backend's value wins.
seam_override="$(line_of 'OVERRIDES .= ":atc-slot-${ATC_SLOT_BACKEND}"' "$SEAM")"
seam_inherit="$(line_of 'inherit atc-rauc-child-slots' "$SEAM")"
if [ -z "$seam_override" ] || [ -z "$seam_inherit" ] || [ "$seam_inherit" -lt "$seam_override" ]; then
  fail "atc-slot-backend.bbclass does not inherit atc-rauc-child-slots after its OVERRIDES line," \
    "so the backend's values win over the opt-in's"
fi
grep -qx 'inherit atc-rauc-child-slots' "$UDA_RECIPE" ||
  fail "atc-tegra-uda does not inherit atc-rauc-child-slots, so its UDA has no atc/ for the bind"

# The child system.conf is system-nvbootctrl.conf with two changes: the data
# directory, and the child slots. Anything else is drift between the two.
child_base="$(awk '
  /^\[/ { skip = ($0 ~ /^\[slot\.(kernel|dtb)\.[01]\]$/) }
  !skip { print }
' "$CHILD_CONF" | sed 's|^data-directory=/data/rauc$|data-directory=/var/lib/rauc|' | cat -s)"
if [ "$child_base" != "$(cat -s "$TEGRA_CONF")" ]; then
  fail "system-nvbootctrl-child-slots.conf differs from system-nvbootctrl.conf in more" \
    "than its data directory and its child slots"
fi
child() { SYSTEM_CONF="$CHILD_CONF" conf_value "$@"; }
child_data_dir="$(child system data-directory)"
[ "$child_data_dir" = /data/rauc ] ||
  fail "system-nvbootctrl-child-slots.conf has data-directory=$child_data_dir, not /data/rauc on UDA"
case "$child_data_dir/" in
  /var/atc/*) fail "the RAUC data directory is in the atcd store, whose root names atcd owns" ;;
esac
for quad in 'kernel.0 A_kernel rootfs.0' 'dtb.0 A_kernel-dtb rootfs.0' \
  'kernel.1 B_kernel rootfs.1' 'dtb.1 B_kernel-dtb rootfs.1'; do
  read -r section label parent <<< "$quad"
  [ "$(child "slot.$section" device)" = "/dev/disk/by-partlabel/$label" ] ||
    fail "system-nvbootctrl-child-slots.conf [slot.$section] does not name /dev/disk/by-partlabel/$label"
  [ "$(child "slot.$section" type)" = raw ] ||
    fail "system-nvbootctrl-child-slots.conf [slot.$section] is not type=raw"
  [ "$(child "slot.$section" parent)" = "$parent" ] ||
    fail "system-nvbootctrl-child-slots.conf [slot.$section] does not have parent=$parent"
  [ -z "$(child "slot.$section" bootname)" ] ||
    fail "system-nvbootctrl-child-slots.conf [slot.$section] has a bootname; only a rootfs slot has one"
done
grep -qx 'ATC_RAUC_SYSTEM_CONF:atc-rauc-child-slots = "system-nvbootctrl-child-slots.conf"' "$RAUC_CONF_APPEND" ||
  fail "rauc-conf-atc.inc does not install system-nvbootctrl-child-slots.conf on atc-rauc-child-slots"

# The mounts: UDA on /data, and its atc/ bound onto /var/atc.
child_fstab="$(sed -n '/^atc_install_fstab_entries:atc-rauc-child-slots() {$/,/^}$/p' "$RUNTIME")"
grep -q '^PARTLABEL=UDA  */data  *ext4  *[^ ]*\bnofail\b[^ ]*x-systemd\.growfs' <<< "$child_fstab" ||
  fail "the child-slot fstab does not mount PARTLABEL=UDA on /data, nofail, with x-systemd.growfs"
grep -q '^/data/atc  */var/atc  *none  *bind,nofail\b' <<< "$child_fstab" ||
  fail "the child-slot fstab does not bind /data/atc onto /var/atc, nofail"
if grep -q 'PARTLABEL=UDA  */var/atc ' <<< "$child_fstab"; then
  fail "the child-slot fstab mounts UDA on /var/atc too"
fi
grep -qF 'debugfs -w -R "mkdir atc" ${B}/atc-uda.ext4' \
  < <(sed -n '/^do_compile:append:atc-rauc-child-slots() {$/,/^}$/p' "$UDA_RECIPE") ||
  fail "atc-tegra-uda does not make atc/ on atc-rauc-child-slots, so the /var/atc bind has no source"

# RAUC's data directory: tmpfiles makes it, and rauc.service waits for its mount.
grep -qx "d $child_data_dir 0700 root root -" "$OS_DIR/atc-rauc-data.conf" ||
  fail "atc-rauc-data.conf does not make $child_data_dir as root, mode 0700"
if ! grep -qx '\[Unit\]' "$OS_DIR/10-atc-rauc-data.conf" ||
  ! grep -qx "RequiresMountsFor=$child_data_dir" "$OS_DIR/10-atc-rauc-data.conf"; then
  fail "the RAUC data drop-in does not require the mount of $child_data_dir"
fi
grep -qx 'SRC_URI:append:atc-rauc-child-slots = " file://10-atc-rauc-data.conf file://atc-rauc-data.conf"' "$OS_RECIPE" ||
  fail "atc-os does not fetch the RAUC data files on atc-rauc-child-slots alone"
os_child="$(sed -n '/^do_install:append:atc-rauc-child-slots() {$/,/^}$/p' "$OS_RECIPE")"
grep -qxF '    install -m 0644 ${WORKDIR}/10-atc-rauc-data.conf ${D}${systemd_system_unitdir}/rauc.service.d/' <<< "$os_child" ||
  fail "atc-os does not install the RAUC data drop-in in rauc.service.d on atc-rauc-child-slots"
grep -qxF '    install -m 0644 ${WORKDIR}/atc-rauc-data.conf ${D}${nonarch_libdir}/tmpfiles.d/' <<< "$os_child" ||
  fail "atc-os does not install atc-rauc-data.conf in tmpfiles.d on atc-rauc-child-slots"

# The bundle writes both child slots, with the files tegraflash writes there.
grep -qx 'RAUC_BUNDLE_SLOTS:append:atc-rauc-child-slots = " kernel dtb"' "$BUNDLE" ||
  fail "the bundle does not add the kernel and dtb slots on atc-rauc-child-slots alone"
for want in 'RAUC_SLOT_kernel[type] = "file"' \
  'RAUC_SLOT_kernel[file] = "${INITRAMFS_IMAGE}-${MACHINE}.cboot"' \
  'RAUC_SLOT_kernel[depends] = "${INITRAMFS_IMAGE}:do_image_complete"' \
  'RAUC_SLOT_dtb = "${PREFERRED_PROVIDER_virtual/dtb}"' \
  'RAUC_SLOT_dtb[type] = "file"' \
  'RAUC_SLOT_dtb[file] = "devicetree/${ATC_KERNEL_DTB}"'; do
  grep -qxF -- "$want" "$BUNDLE" ||
    fail "the bundle does not have '$want', so a child slot gets a file tegraflash does not write"
done
if grep -qE '^RAUC_BUNDLE_SLOTS *(=|\+=|\?=).*\b(kernel|dtb)\b' "$BUNDLE"; then
  fail "the bundle adds a child slot without the atc-rauc-child-slots override"
fi

if [ "$failures" -gt 0 ]; then
  echo "check-atc-ab-layout: $failures failure(s)" >&2
  exit 1
fi
echo "check-atc-ab-layout: OK"
