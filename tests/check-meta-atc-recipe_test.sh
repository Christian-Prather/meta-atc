#!/usr/bin/env bash
# tests/check-meta-atc-recipe_test.sh
#
# Self-test for scripts/check-meta-atc-recipe.sh, the repository-side gate.
#
# The gate's PASSING result is "no drift found", which is also what a gate that
# never really ran produces. So every case here builds a fixture tree, mutates
# exactly one thing, and asserts the gate goes RED on that mutation and GREEN
# without it. A case that cannot go red is not coverage.
#
# The gate resolves the layer from $BASH_SOURCE, so each fixture holds a layer
# at <fixture>/meta-atc with the gate copied into its scripts/.
#
# Usage: check-meta-atc-recipe_test.sh <path-to-check-meta-atc-recipe.sh>
set -euo pipefail

GATE="${1:?usage: check-meta-atc-recipe_test.sh <path-to-check-meta-atc-recipe.sh>}"
GATE="$(cd "$(dirname "$GATE")" && pwd)/$(basename "$GATE")"
# The helper that reads a digest from the index, beside the gate's layer.
HELPER="$(dirname "$GATE")/../recipes-core/atc/files/atcd-index-digest.py"
[ -f "$HELPER" ] || {
  echo "FAIL: no digest helper at $HELPER" >&2
  exit 1
}
# The boot unit that writes the subordinate ids of atc-hooks, beside the gate's
# layer. The fixture uses the real unit, so gate 3l reads what ships.
SUBIDS_UNIT="$(dirname "$GATE")/../recipes-core/atc/files/atcd-hook-subids.service"
[ -f "$SUBIDS_UNIT" ] || {
  echo "FAIL: no subordinate-id unit at $SUBIDS_UNIT" >&2
  exit 1
}

failures=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

expect() {
  local want="$1" name="$2" root="$3" out status
  set +e
  out="$("$root/meta-atc/scripts/check-meta-atc-recipe.sh" 2> "$tmp/stderr")"
  status=$?
  set -e
  if [ "$want" = pass ] && [ "$status" -ne 0 ]; then
    echo "FAIL: $name: expected the gate to PASS, exit $status" >&2
    cat "$tmp/stderr" >&2
    failures=$((failures + 1))
    return
  fi
  if [ "$want" = fail ] && [ "$status" -eq 0 ]; then
    echo "FAIL: $name: expected the gate to FAIL, but it passed" >&2
    printf '%s\n' "$out" >&2
    failures=$((failures + 1))
    return
  fi
  echo "ok: $name"
}

# Build a fixture tree that the gate should accept.
make_fixture() {
  local root="$1"
  mkdir -p "$root/meta-atc/conf"
  mkdir -p "$root/meta-atc/recipes-core/atc/files"
  mkdir -p "$root/meta-atc/recipes-core/images"

  mkdir -p "$root/meta-atc/scripts"
  cp "$GATE" "$root/meta-atc/scripts/check-meta-atc-recipe.sh"
  chmod +x "$root/meta-atc/scripts/check-meta-atc-recipe.sh"
  cp "$HELPER" "$root/meta-atc/recipes-core/atc/files/atcd-index-digest.py"
  cp "$SUBIDS_UNIT" "$root/meta-atc/recipes-core/atc/files/atcd-hook-subids.service"

  # The signed index of the pinned release: one line of compact JSON, as the
  # origin serves it. The agency/atc entry holds digests that must not satisfy
  # the agency/atcd check.
  mkdir -p "$root/meta-atc/recipes-core/atc/files/atcd-release"
  printf '%s' '{"artifacts":{"agency/atc":{"linux-x86_64-musl":{"digest":"sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","url":"u"}},' \
    '"agency/atcd-boot-confirm":{"any":{"digest":"sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","size":1,"url":"u"}},' \
    '"agency/install-atcd":{"any":{"digest":"sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff","size":1,"url":"u"}},' \
    '"agency/podman":{"linux-aarch64-musl":{"digest":"sha256:4444444444444444444444444444444444444444444444444444444444444444","manifest":[],"url":"u"},' \
    '"linux-x86_64-musl":{"digest":"sha256:3333333333333333333333333333333333333333333333333333333333333333","manifest":[],"url":"u"}},' \
    '"agency/atcd":{"linux-aarch64-musl":{"digest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","size":1,"url":"u"},' \
    '"linux-x86_64-musl":{"digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size":1,"url":"u"}}},' \
    '"track":"stable","version":"0.2.4"}' > "$root/meta-atc/recipes-core/atc/files/atcd-release/index.json"
  printf '%s\n' '8f0661861de15f45 00' > "$root/meta-atc/recipes-core/atc/files/atcd-release/index.json.sig"

  cat > "$root/meta-atc/conf/layer.conf" << 'EOF'
LAYERSERIES_COMPAT_atc = "scarthgap"
LAYERDEPENDS_atc = "core rauc"
LAYERRECOMMENDS_atc = "tegra"
EOF
  cat > "$root/meta-atc/conf/layers.pin" << 'EOF'
# name url branch commit [machine-override]
meta-rauc https://example.invalid/meta-rauc scarthgap d63878f20eba7a85ecf53566e7a3377e78bb46ac
meta-tegra https://example.invalid/meta-tegra scarthgap e7d217e24ca9943e959e80da78a6025fe1373908 tegra234
EOF

  cat > "$root/meta-atc/recipes-core/atc/atcd_0.1.0.bb" << 'EOF'
LICENSE = "CLOSED & (MIT | Apache-2.0) & BSD-3-Clause"
LICENSE:${PN} = "CLOSED"
LICENSE:${PN}-podman-helpers = "BSD-3-Clause & MIT"
PACKAGES =+ "${PN}-boot-confirm ${PN}-service ${PN}-podman-helpers"
FILES:${PN}-podman-helpers = "${ATCD_LIBEXEC}/atc-podman"
RDEPENDS:${PN} += "${PN}-boot-confirm ${PN}-service ${PN}-podman-helpers"
LICENSE:${PN}-boot-confirm = "MIT | Apache-2.0"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
LICENSE_FLAGS = "commercial_atcd"
FILES:${PN}-boot-confirm = "${ATCD_GUARD_PATH}"
FILES:${PN} = "${ATCD_REMOTE_PATH}"
FILES:${PN}-service = "${ATCD_LINK_PATH} \
    ${sysconfdir}/sudoers.d/atc-shell ${localstatedir}/lib/systemd/linger"
SYSTEMD_SERVICE:${PN}-service = "atcd.service atcd-hook-subids.service"
# shadow owns ${sysconfdir}/subuid and ${sysconfdir}/subgid.
pkg_postinst:${PN}-service() {
    sh $D${libexecdir}/atcd/atcd-hook-subids "$D"
}
ATCD_LIBEXEC = "/usr/local/libexec"
ATCD_REMOTE_PATH = "${bindir}/atcd"
ATCD_EXPECTED_ELF_MACHINE:qemux86-64 = "Advanced Micro Devices X86-64"
ATCD_EXPECTED_ELF_MACHINE:qemuarm64 = "AArch64"
ATCD_EXPECTED_ELF_MACHINE:tegra234 = "AArch64"
ATCD_TRACK = "stable"
ATCD_VERSION = "0.2.4"
ATCD_SHA256 = ""
ATCD_SHA256:x86-64 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
ATCD_SHA256:aarch64 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
ATCD_GUARD_SHA256 = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
ATCD_INSTALLER_SHA256 = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
ATCD_GUARD_FILE = "atcd-boot-confirm-${ATCD_GUARD_SHA256}.sh"
ATCD_INSTALLER_FILE = "install-atcd-${ATCD_INSTALLER_SHA256}.sh"
ATCD_PODMAN_SHA256 = ""
ATCD_PODMAN_SHA256:x86-64 = "3333333333333333333333333333333333333333333333333333333333333333"
ATCD_PODMAN_SHA256:aarch64 = "4444444444444444444444444444444444444444444444444444444444444444"
ATCD_PODMAN_FILE = "podman-${ATCD_PODMAN_SHA256}.tar.zst"
ATCD_PODMAN_HELPERS = "${ATCD_LIBEXEC}/atc-podman/helpers/${ATCD_PODMAN_SHA256}"
SRC_URI = "file://atcd-release/index.json \
           file://atcd-release/index.json.sig \
           file://atcd-index-digest.py \
           https://atc.dev/agency/blobs/sha256/${ATCD_SHA256};downloadfilename=atcd-${ATCD_VERSION}-${ATCD_TARGET};sha256sum=${ATCD_SHA256} \
           https://atc.dev/agency/blobs/sha256/${ATCD_GUARD_SHA256};downloadfilename=${ATCD_GUARD_FILE};sha256sum=${ATCD_GUARD_SHA256} \
           https://atc.dev/agency/blobs/sha256/${ATCD_INSTALLER_SHA256};downloadfilename=${ATCD_INSTALLER_FILE};sha256sum=${ATCD_INSTALLER_SHA256} \
           https://atc.dev/agency/blobs/sha256/${ATCD_PODMAN_SHA256};downloadfilename=${ATCD_PODMAN_FILE};sha256sum=${ATCD_PODMAN_SHA256};unpack=0 \
           "
ATCD_NETRC_DIR ?= ""
do_fetch[vardepsexclude] += "ATCD_NETRC_DIR FETCHCMD_wget"
ATCD_FOLLOW_TRACK ?= ""
PSEUDO_IGNORE_PATHS .= ",${ATCD_FOLLOW_DIR}"
def atcd_follow_track(d):
    d.setVar('__BB_DONT_CACHE', '1')
    for override, digest in podman.items():
        d.setVar('ATCD_PODMAN_SHA256:' + override, digest)
    bb.fetch2.check_network_access(d, 'atcd', 'https://atc.dev/agency/nightly/index.json')
do_compile() {
    ATC_TRACK="${ATCD_TRACK}" ATC_VERSION="${ATCD_VERSION}" ATC_TARGET="${ATCD_TARGET}" \
        ATC_LOCAL_DIR="$local_dir" ATC_DOWNLOAD_ONLY="${B}/atcd" \
        sh ${WORKDIR}/${ATCD_INSTALLER_FILE}
    index_guard=$(python3 ${WORKDIR}/atcd-index-digest.py $local_dir/index.json \
        agency/atcd-boot-confirm any) ||
        bbfatal "cannot read the guard digest"
    [ "$index_guard" = "sha256:${ATCD_GUARD_SHA256}" ] ||
        bbfatal "the index does not name the guard"
    index_podman=$(python3 ${WORKDIR}/atcd-index-digest.py $local_dir/index.json \
        agency/podman ${ATCD_TARGET}) ||
        bbfatal "cannot read the podman digest"
    [ "$index_podman" = "sha256:${ATCD_PODMAN_SHA256}" ] ||
        bbfatal "the index does not name the podman bundle"
    python3 ${WORKDIR}/atcd-index-digest.py $local_dir/index.json agency/podman ${ATCD_TARGET} \
        --extract ${B}/podman.tar ${B}/podman-helpers bin/newuidmap bin/newgidmap > /dev/null ||
        bbfatal "no helpers that match the manifest"
}
do_install() {
    install -m 0755 ${WORKDIR}/${ATCD_GUARD_FILE} ${D}${ATCD_GUARD_PATH}
    actual_machine=$(readelf -h "${B}/atcd")
    install -d -m 0755 ${D}${ATCD_LIBEXEC}/atc-podman ${D}${ATCD_LIBEXEC}/atc-podman/helpers ${D}${ATCD_PODMAN_HELPERS}
    for h in newuidmap newgidmap; do
        install -o 0 -g ${ATC_GID} -m 04750 ${B}/podman-helpers/$h ${D}${ATCD_PODMAN_HELPERS}/$h
    done
}
EOF

  mkdir -p "$root/meta-atc/classes"
  cat > "$root/meta-atc/classes/atc-slot-backend.bbclass" << 'EOF'
ATC_SLOT_BACKEND ??= "grub"
OVERRIDES .= ":atc-slot-${ATC_SLOT_BACKEND}"
PACKAGE_ARCH = "${MACHINE_ARCH}"
EOF

  cat > "$root/meta-atc/recipes-core/images/atc-tegra.inc" << 'EOF'
# Tegra settings
IMAGE_FSTYPES:tegra234 = "tegraflash"
TEGRAFLASH_PACKAGE_FORMAT:tegra234 = "tar"
IMAGE_INSTALL:append:tegra234 = " \
    a \
    "
EOF

  cat > "$root/meta-atc/recipes-core/images/atc-image.bb" << 'EOF'
require recipes-core/images/atc-tegra.inc
EXTRA_USERS_PARAMS = "groupadd -f atc; useradd -m -G atc -s /bin/sh deploy;"
ATC_DEPLOY_SSH_KEY ?= ""
atc_install_deploy_ssh_key() {
    chown -R "$deploy_uid:$deploy_gid" "$ssh_dir"
}
atc_refuse_prebuilt_store_root() {
    if [ -e "${IMAGE_ROOTFS}/var/atc" ]; then
        bbfatal "no"
    fi
}
EOF
}

# Baseline: an unmutated fixture must pass. Without this the red cases below
# could be red for an unrelated reason.
base="$tmp/base"
make_fixture "$base"
expect pass "clean fixture passes" "$base"

# More text after do_compile and do_install than a pipe holds. A reader that
# stops at the end of the function closes the pipe, and the gate then exits 141
# with no message. With a short recipe that depends on timing.
dpipe="$tmp/long-recipe"
make_fixture "$dpipe"
for _ in {1..4000}; do
  echo '# A comment line that makes the recipe longer than the buffer of a pipe.'
done >> "$dpipe/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
expect pass "a recipe longer than a pipe buffer passes" "$dpipe"

# 2. The recipe's libexec path diverges from atcd's libexec directory.
d2="$tmp/libexec-drift"
make_fixture "$d2"
sed -i 's|ATCD_LIBEXEC = "/usr/local/libexec"|ATCD_LIBEXEC = "/opt/libexec"|' \
  "$d2/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
expect fail "a recipe libexec path off the contract is caught" "$d2"

# 4. The image loses its refusal to pre-create the store root.
d4="$tmp/no-refusal"
make_fixture "$d4"
printf '%s\n' '# refusal removed' > "$d4/meta-atc/recipes-core/images/atc-image.bb"
expect fail "an image that dropped the /var/atc refusal is caught" "$d4"

# 5. The image pre-creates the store root outright.
d5="$tmp/creates-store-root"
make_fixture "$d5"
# shellcheck disable=SC2016  # a bitbake variable, expanded by bitbake, not here
printf '%s\n' 'install -d ${IMAGE_ROOTFS}/var/atc' \
  >> "$d5/meta-atc/recipes-core/images/atc-image.bb"
expect fail "an image that creates /var/atc is caught" "$d5"

# 6. The recipe loses its readelf architecture assertion. Without it a
#    wrong-architecture ELF installs and the build stays green.
d6="$tmp/no-readelf"
make_fixture "$d6"
sed -i 's|readelf -h|file|' "$d6/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
expect fail "a recipe without the readelf assertion is caught" "$d6"

# 7. A machine loses its expected ELF machine name, so nothing can be compared.
d7="$tmp/no-expected-machine"
make_fixture "$d7"
sed -i '/ATCD_EXPECTED_ELF_MACHINE:qemuarm64/d' \
  "$d7/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
expect fail "a machine with no expected ELF name is caught" "$d7"

# 8. LAYERSERIES_COMPAT stops naming a series. "The current LTS" is not a pin.
d8="$tmp/unpinned-series"
make_fixture "$d8"
# shellcheck disable=SC2016  # a bitbake variable: the point is that it is NOT a pin
printf '%s\n' 'LAYERSERIES_COMPAT_atc = "${CURRENT_LTS}"' > "$d8/meta-atc/conf/layer.conf"
expect fail "an unpinned LAYERSERIES_COMPAT is caught" "$d8"

# 9. A baked-in SSH key that is never chowned. ROOTFS_POSTPROCESS runs as the
#    build user, so sshd's StrictModes refuses the key and the bootstrap it
#    exists to enable silently cannot happen.
d10="$tmp/ssh-key-not-chowned"
make_fixture "$d10"
sed -i '/chown -R/d' "$d10/meta-atc/recipes-core/images/atc-image.bb"
expect fail "an SSH key that is never chowned is caught" "$d10"

# 10. The recipe gets atcd some other way than install-atcd.sh, so neither
#     the release signature nor the sha256 is checked.
d11="$tmp/no-install-script"
make_fixture "$d11"
sed -i '/ATC_DOWNLOAD_ONLY/d' "$d11/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
expect fail "a recipe that does not fetch atcd with install-atcd.sh is caught" "$d11"

# 12. A backtick inside a bbfatal message. Those bodies are SHELL, so a backtick
#     is command substitution: the build would try to RUN the command named in
#     its own error message. Invisible without a Yocto build, and the same
#     phrases appear harmlessly in comments two lines away.
d13="$tmp/backtick-in-message"
make_fixture "$d13"
# shellcheck disable=SC2016  # the backtick is the defect under test
printf '%s\n' 'do_x() { bbfatal "run `atc bootstrap` first"; }' \
  >> "$d13/meta-atc/recipes-core/images/atc-image.bb"
expect fail "a backtick in a bbfatal message is caught" "$d13"

# 12b. The SAME defect on a backslash CONTINUATION line, which is how every real
#      message in these recipes is written. A line-anchored pattern matches the
#      bbfatal line only and misses this. The guard was DEAD exactly this way,
#      and the single-line case above stayed green while the real recipe was
#      broken. This case is what makes the guard's coverage real.
d13b="$tmp/backtick-in-continued-message"
make_fixture "$d13b"
# shellcheck disable=SC2016,SC1003  # the backtick is the defect under test, and
# the trailing backslash is a bitbake line continuation, not a quote escape
printf '%s\n%s\n' 'do_x() { bbfatal "first line \' \
  'and then `atc bootstrap` on the next"; }' \
  >> "$d13b/meta-atc/recipes-core/images/atc-image.bb"
expect fail "a backtick on a continuation line is caught" "$d13b"

# 13. A backtick in a plain COMMENT is fine and must NOT fail. Without this the
#     guard above could be a blanket backtick ban, which would be unusable.
d14="$tmp/backtick-in-comment"
make_fixture "$d14"
# shellcheck disable=SC2016  # a comment, deliberately containing a backtick
printf '%s\n' '# see `atc bootstrap atcd install` for the seeding path' \
  >> "$d14/meta-atc/recipes-core/images/atc-image.bb"
expect pass "a backtick in a comment is allowed" "$d14"

# 14. The recipe installs onto the path bootstrap SYMLINKS, making a second real
#     atcd on the device. The gate's comment claimed to check this while nothing
#     read the recipe at all, so the drift landed green.
d15="$tmp/recipe-installs-onto-symlink-path"
make_fixture "$d15"
sed -i 's|^ATCD_REMOTE_PATH = .*|ATCD_REMOTE_PATH = "/usr/local/bin/atcd"|' \
  "$d15/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
expect fail "a recipe installing onto the symlink path is caught" "$d15"

# 15. The atcd release must be pinned, so it is in the task signature. A
#     download of a moving release in do_compile is not: the image stays cached
#     with the old binary, a shared sstate skips the download, and an offline
#     build fails. Each mutation below breaks one part of the pin.
atcd_recipe_case() { # <name> <description> <sed expression>
  local d="$tmp/$1"
  make_fixture "$d"
  sed -i -e "$3" "$d/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
  expect fail "$2" "$d"
}
# The sed expressions name bitbake variables and sed commands, not shell ones.
# shellcheck disable=SC2016
{
  atcd_recipe_case nostamp "a do_compile[nostamp] flag is caught" '$a do_compile[nostamp] = "1"'
  atcd_recipe_case network "a do_compile[network] flag is caught" '$a do_compile[network] = "1"'
  atcd_recipe_case network-other-task "a [network] flag on another task is caught" \
    '$a do_install[network] = "1"'
  atcd_recipe_case no-version "a recipe with no ATCD_VERSION is caught" '/^ATCD_VERSION/d'
  atcd_recipe_case moving-version "an ATCD_VERSION that is not a version is caught" \
    's/^ATCD_VERSION = .*/ATCD_VERSION = "latest"/'
  atcd_recipe_case weak-version "an ATCD_VERSION set with ?= is caught" \
    's/^ATCD_VERSION = /ATCD_VERSION ?= /'
  atcd_recipe_case no-track "a recipe with no ATCD_TRACK is caught" '/^ATCD_TRACK/d'
  atcd_recipe_case no-sha-x86 "a recipe with no ATCD_SHA256:x86-64 is caught" '/^ATCD_SHA256:x86-64/d'
  atcd_recipe_case no-sha-arm "a recipe with no ATCD_SHA256:aarch64 is caught" '/^ATCD_SHA256:aarch64/d'
  atcd_recipe_case short-sha "a short ATCD_SHA256 is caught" 's/^\(ATCD_SHA256:aarch64 = "\)bb*"/\1bbbb"/'
  atcd_recipe_case no-sha256sum "a binary URL with no sha256sum is caught" 's/;sha256sum=${ATCD_SHA256}//'
  atcd_recipe_case url-by-version "a binary URL that is not addressed by the sha256 is caught" \
    's|blobs/sha256/${ATCD_SHA256};|releases/${ATCD_VERSION};|'
  atcd_recipe_case shared-dl-name "a download file name without the version is caught" \
    's/downloadfilename=atcd-${ATCD_VERSION}-/downloadfilename=atcd-/'
  atcd_recipe_case index-not-fetched "an index file missing from SRC_URI is caught" \
    '/file:\/\/atcd-release\/index.json \\$/d'
  atcd_recipe_case sig-not-fetched "an index signature missing from SRC_URI is caught" \
    '/file:\/\/atcd-release\/index.json.sig/d'
  atcd_recipe_case version-off-index "an ATCD_VERSION the index does not name is caught" \
    's/^ATCD_VERSION = .*/ATCD_VERSION = "0.2.5"/'
  atcd_recipe_case track-off-index "an ATCD_TRACK the index does not name is caught" \
    's/^ATCD_TRACK = .*/ATCD_TRACK = "nightly"/'
  atcd_recipe_case sha-off-index "an ATCD_SHA256 that is not the index digest is caught" \
    's/^ATCD_SHA256:x86-64 = .*/ATCD_SHA256:x86-64 = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"/'
  # The agency/atc binary's digest is in the index too, but it is not atcd.
  atcd_recipe_case sha-of-atc "an ATCD_SHA256 that is the digest of another artifact is caught" \
    's/^ATCD_SHA256:x86-64 = .*/ATCD_SHA256:x86-64 = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"/'
  atcd_recipe_case sha-swapped "per-target ATCD_SHA256 values that are swapped are caught" \
    's/^ATCD_SHA256:x86-64 = "a*"/ATCD_SHA256:x86-64 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"/'
  atcd_recipe_case no-local-mode "an install-atcd.sh run that is not in local mode is caught" \
    's/ATC_LOCAL_DIR="$local_dir" //'
  atcd_recipe_case no-version-pin "an install-atcd.sh run with no ATC_VERSION is caught" \
    's/ATC_VERSION="${ATCD_VERSION}" //'
}

# 15b. The guard and install-atcd.sh come from the release by sha256, and the
#      layer keeps no copy. Each mutation below breaks one part.
# shellcheck disable=SC2016
{
  atcd_recipe_case no-guard-pin "a recipe with no ATCD_GUARD_SHA256 is caught" '/^ATCD_GUARD_SHA256 = /d'
  atcd_recipe_case short-guard-pin "a short ATCD_GUARD_SHA256 is caught" \
    's/^ATCD_GUARD_SHA256 = .*/ATCD_GUARD_SHA256 = "eeee"/'
  atcd_recipe_case guard-off-index "an ATCD_GUARD_SHA256 that is not the guard digest is caught" \
    's/^ATCD_GUARD_SHA256 = .*/ATCD_GUARD_SHA256 = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"/'
  atcd_recipe_case guard-not-fetched "a guard missing from SRC_URI is caught" \
    '/${ATCD_GUARD_SHA256};downloadfilename/d'
  atcd_recipe_case guard-no-sha256sum "a guard URL with no sha256sum is caught" \
    's/;sha256sum=${ATCD_GUARD_SHA256}//'
  atcd_recipe_case no-installer-pin "a recipe with no ATCD_INSTALLER_SHA256 is caught" \
    '/^ATCD_INSTALLER_SHA256 = /d'
  atcd_recipe_case installer-not-fetched "an installer missing from SRC_URI is caught" \
    '/${ATCD_INSTALLER_SHA256};downloadfilename/d'
  atcd_recipe_case installer-other-file "an install-atcd.sh run of another file is caught" \
    's|sh ${WORKDIR}/${ATCD_INSTALLER_FILE}|sh ${WORKDIR}/install-atcd.sh|'
  atcd_recipe_case no-guard-read "a do_compile that does not read the guard digest is caught" \
    '/index_guard=$(python3/,/bbfatal "cannot read the guard digest"/d'
  atcd_recipe_case no-guard-compare "a do_compile that does not compare the guard digest is caught" \
    '/\[ "$index_guard" = /,/bbfatal "the index does not name the guard"/d'
  atcd_recipe_case guard-compare-other "a guard digest compared with another value is caught" \
    's/"sha256:${ATCD_GUARD_SHA256}" \]/"sha256:${ATCD_SHA256}" ]/'
  atcd_recipe_case guard-read-not-fatal "a guard read that does not stop the build is caught" \
    's/        bbfatal "cannot read the guard digest"/        true/'
  atcd_recipe_case guard-compare-not-fatal "a guard compare that does not stop the build is caught" \
    's/        bbfatal "the index does not name the guard"/        true/'
  atcd_recipe_case guard-overwritten "a second index_guard assignment before the compare is caught" \
    '/\[ "$index_guard" = /i\    index_guard="sha256:${ATCD_GUARD_SHA256}"'
  atcd_recipe_case guard-check-outside-compile "a guard check outside do_compile is caught" \
    's/^do_compile() {/do_unused() {/'
  atcd_recipe_case helper-not-fetched "a digest helper missing from SRC_URI is caught" \
    '/file:\/\/atcd-index-digest.py/d'
  atcd_recipe_case guard-other-file "a do_install of another guard file is caught" \
    's|${WORKDIR}/${ATCD_GUARD_FILE}|${WORKDIR}/atcd-boot-confirm.sh|'
  atcd_recipe_case installer-from-index "a follow mode that sets the installer digest is caught" \
    "\$a \\    d.setVar('ATCD_INSTALLER_SHA256', digest)"
}
for copy in atcd-boot-confirm.sh install-atcd.sh; do
  dcopy="$tmp/copy-$copy"
  make_fixture "$dcopy"
  printf '%s\n' '#!/bin/sh' > "$dcopy/meta-atc/recipes-core/atc/files/$copy"
  expect fail "a layer copy of $copy is caught" "$dcopy"
done
# The gate reads the guard digest at its JSON path. A nested object that holds
# the pinned guard text, before a guard entry with another digest, must not
# pass. A text search finds the nested copy and passes it.
dnest="$tmp/nested-guard"
make_fixture "$dnest"
pinned_guard='"agency/atcd-boot-confirm":{"any":{"digest":"sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"'
other_guard='"agency/atcd-boot-confirm":{"any":{"digest":"sha256:1111111111111111111111111111111111111111111111111111111111111111"'
sed -i "s|$pinned_guard|\"aaa\":{$pinned_guard}}},$other_guard|" \
  "$dnest/meta-atc/recipes-core/atc/files/atcd-release/index.json"
grep -qF "\"aaa\":{$pinned_guard" "$dnest/meta-atc/recipes-core/atc/files/atcd-release/index.json" || {
  echo "FAIL: the nested-guard fixture did not apply" >&2
  failures=$((failures + 1))
}
expect fail "a nested copy of the guard entry does not pass for the real one" "$dnest"
dhelper="$tmp/no-helper"
make_fixture "$dhelper"
rm "$dhelper/meta-atc/recipes-core/atc/files/atcd-index-digest.py"
expect fail "a layer with no digest helper is caught" "$dhelper"

# 15c. The atcd binary is closed-source, and a product must accept its license.
#      Each mutation below breaks one part: the license names, the flag, or the
#      package that holds the binary.
# shellcheck disable=SC2016
{
  atcd_recipe_case old-license "the old LICENSE = \"MIT | Apache-2.0\" is caught" \
    's/^LICENSE = .*/LICENSE = "MIT | Apache-2.0"/'
  atcd_recipe_case open-pkg-license "an atcd package under an open license is caught" \
    's/^LICENSE:${PN} = .*/LICENSE:${PN} = "MIT | Apache-2.0"/'
  atcd_recipe_case no-pkg-license "an atcd package with no license of its own is caught" \
    '/^LICENSE:${PN} = /d'
  atcd_recipe_case closed-guard "a guard package under CLOSED is caught" \
    's/^LICENSE:${PN}-boot-confirm = .*/LICENSE:${PN}-boot-confirm = "CLOSED"/'
  atcd_recipe_case no-license-flags "a recipe with no LICENSE_FLAGS is caught" '/^LICENSE_FLAGS = /d'
  atcd_recipe_case other-license-flag "a LICENSE_FLAGS of plain commercial is caught" \
    's/^LICENSE_FLAGS = .*/LICENSE_FLAGS = "commercial"/'
  atcd_recipe_case binary-in-guard-pkg "the binary in the open guard package is caught" \
    's/^FILES:${PN}-boot-confirm = .*/FILES:${PN}-boot-confirm = "${ATCD_GUARD_PATH} ${ATCD_REMOTE_PATH}"/'
  atcd_recipe_case binary-not-in-pn "an atcd package without the binary is caught" \
    's/^FILES:${PN} = .*/FILES:${PN} = "${ATCD_GUARD_PATH}"/'
  atcd_recipe_case owns-sudoers-dir "a package that owns the sudoers.d directory is caught" \
    's#${sysconfdir}/sudoers.d/atc-shell#${sysconfdir}/sudoers.d#'
  atcd_recipe_case owns-sudoers-dir-eol "the sudoers.d directory at a line end is caught" \
    's#${sysconfdir}/sudoers.d/atc-shell ${localstatedir}/lib/systemd/linger"#${localstatedir}/lib/systemd/linger \\\n    ${sysconfdir}/sudoers.d"#'
  atcd_recipe_case subids-unit-not-enabled "a subordinate-id unit that is not enabled is caught" \
    's/^SYSTEMD_SERVICE:${PN}-service = .*/SYSTEMD_SERVICE:${PN}-service = "atcd.service"/'
  atcd_recipe_case subids-unit-name-prefix "an enabled unit that only starts with the name is caught" \
    's/atcd-hook-subids\.service"/atcd-hook-subids.service-old"/'
  atcd_recipe_case subids-postinst-other-script "a postinst that does not run the boot unit's script is caught" \
    's#atcd/atcd-hook-subids "$D"#atcd/atcd-store-seed "$D"#'
  atcd_recipe_case subids-postinst-own-write "a postinst that writes /etc/subuid itself is caught" \
    's#^    sh $D${libexecdir}/atcd/atcd-hook-subids "$D"#    echo atc-hooks:1:1 >> $D${sysconfdir}/subuid#'
  atcd_recipe_case subids-owned "a package that owns /etc/subgid is caught" \
    's#${localstatedir}/lib/systemd/linger"#${localstatedir}/lib/systemd/linger /etc/subgid"#'
}

# 3l. The boot unit of the subordinate ids: missing, not installed, not run,
#     skipped by a condition.
subids_unit_case() { # <name> <description> <sed expression | "rm">
  local d="$tmp/$1" unit
  make_fixture "$d"
  unit="$d/meta-atc/recipes-core/atc/files/atcd-hook-subids.service"
  if [ "$3" = rm ]; then
    rm "$unit"
  else
    sed -i -e "$3" "$unit"
  fi
  expect fail "$2" "$d"
}
subids_unit_case subids-unit-missing "a layer with no subordinate-id unit is caught" rm
subids_unit_case subids-unit-no-install "a subordinate-id unit with no WantedBy is caught" '/^WantedBy=/d'
subids_unit_case subids-unit-other-exec "a subordinate-id unit that runs another script is caught" \
  's#^ExecStart=.*#ExecStart=/bin/true#'
subids_unit_case subids-unit-condition "a subordinate-id unit with a condition is caught" \
  's#^\[Unit\]$#[Unit]\nConditionPathIsReadWrite=/etc#'

# 3m. The setuid helpers of the pinned podman bundle in the image: the path,
#     the mode, the group, the package, the pin and the do_compile checks.
#     Each mutation below breaks one part.
# shellcheck disable=SC2016
{
  # The path.
  atcd_recipe_case helpers-no-helpers-dir "a helper tree without helpers/ is caught" \
    's#^ATCD_PODMAN_HELPERS = .*#ATCD_PODMAN_HELPERS = "${ATCD_LIBEXEC}/atc-podman/${ATCD_PODMAN_SHA256}"#'
  atcd_recipe_case helpers-in-store "a helper tree on the store root is caught" \
    's#^ATCD_PODMAN_HELPERS = .*#ATCD_PODMAN_HELPERS = "/var/atc/atc-podman/helpers/${ATCD_PODMAN_SHA256}"#'
  atcd_recipe_case helpers-libdir "a helper tree under libexecdir, not ATCD_LIBEXEC, is caught" \
    's#^ATCD_PODMAN_HELPERS = "${ATCD_LIBEXEC}#ATCD_PODMAN_HELPERS = "${libexecdir}#'
  atcd_recipe_case helpers-by-version "a helper tree named by the version, not the digest, is caught" \
    's#helpers/${ATCD_PODMAN_SHA256}"#helpers/${ATCD_VERSION}"#'
  # The mode and the group.
  atcd_recipe_case helpers-mode-world "helpers with mode 04755 are caught" 's/-m 04750 /-m 04755 /'
  atcd_recipe_case helpers-mode-no-setuid "helpers with no setuid bit are caught" 's/-m 04750 /-m 0750 /'
  atcd_recipe_case helpers-group-root "helpers with group root are caught" 's/-g ${ATC_GID} -m 04750/-g 0 -m 04750/'
  atcd_recipe_case helpers-group-name "helpers with a group name, not ATC_GID, are caught" \
    's/-g ${ATC_GID} -m 04750/-g atc -m 04750/'
  atcd_recipe_case helpers-owner-atc "helpers owned by atc are caught" 's/install -o 0 -g/install -o ${ATC_UID} -g/'
  atcd_recipe_case helpers-dir-mode "a helper directory with mode 0775 is caught" \
    's/install -d -m 0755 ${D}${ATCD_LIBEXEC}\/atc-podman /install -d -m 0775 ${D}${ATCD_LIBEXEC}\/atc-podman /'
  atcd_recipe_case helpers-one-only "a do_install of newuidmap only is caught" \
    's/for h in newuidmap newgidmap; do/for h in newuidmap; do/'
  atcd_recipe_case helpers-not-installed "a do_install without the helpers is caught" \
    '/install -o 0 -g ${ATC_GID} -m 04750/d'
  atcd_recipe_case helpers-pin-file "a provisioned.json pin in the tree is caught" \
    '/^    done$/a\    touch ${D}${ATCD_LIBEXEC}/atc-podman/provisioned.json'
  atcd_recipe_case helpers-shim-dir "a shim directory in the tree is caught" \
    '/^    done$/a\    install -d ${D}/usr/local/libexec/atc-podman/shim'
  atcd_recipe_case helpers-outside-install "helpers installed outside do_install are caught" \
    's/^do_install() {/do_unused() {/'
  # The package.
  atcd_recipe_case helpers-files-parent "a helper package that holds all of ATCD_LIBEXEC is caught" \
    's#^FILES:${PN}-podman-helpers = .*#FILES:${PN}-podman-helpers = "${ATCD_LIBEXEC}"#'
  atcd_recipe_case helpers-files-store "a helper package that also holds a file on /var/atc is caught" \
    's#^FILES:${PN}-podman-helpers = .*#FILES:${PN}-podman-helpers = "${ATCD_LIBEXEC}/atc-podman /var/atc/podman"#'
  atcd_recipe_case helpers-files-localstatedir "a package that holds the store root by localstatedir is caught" \
    's#^FILES:${PN} = .*#FILES:${PN} = "${ATCD_REMOTE_PATH}"\nFILES:${PN}-store = "${localstatedir}/atc"#'
  atcd_recipe_case helpers-files-var-atc "a package that holds a file under /var/atc is caught" \
    's#^FILES:${PN} = .*#FILES:${PN} = "${ATCD_REMOTE_PATH}"\nFILES:${PN}-store = "/var/atc/podman"#'
  atcd_recipe_case helpers-in-service-pkg "the helper tree in another package is caught" \
    's#${localstatedir}/lib/systemd/linger"#${localstatedir}/lib/systemd/linger ${ATCD_LIBEXEC}/atc-podman"#'
  atcd_recipe_case helpers-not-packaged "a helper package missing from PACKAGES is caught" \
    's/^PACKAGES =+ .*/PACKAGES =+ "${PN}-boot-confirm ${PN}-service"/'
  atcd_recipe_case helpers-not-rdepended "an atcd package that does not RDEPEND on the helpers is caught" \
    's/^RDEPENDS:${PN} += .*/RDEPENDS:${PN} += "${PN}-boot-confirm ${PN}-service"/'
  atcd_recipe_case helpers-no-license "a helper package with no license of its own is caught" \
    '/^LICENSE:${PN}-podman-helpers = /d'
  # The pin and the fetch.
  atcd_recipe_case podman-no-pin-x86 "a recipe with no ATCD_PODMAN_SHA256:x86-64 is caught" \
    '/^ATCD_PODMAN_SHA256:x86-64/d'
  atcd_recipe_case podman-no-pin-arm "a recipe with no ATCD_PODMAN_SHA256:aarch64 is caught" \
    '/^ATCD_PODMAN_SHA256:aarch64/d'
  atcd_recipe_case podman-pin-off-index "an ATCD_PODMAN_SHA256 that is not the index digest is caught" \
    's/^ATCD_PODMAN_SHA256:x86-64 = .*/ATCD_PODMAN_SHA256:x86-64 = "5555555555555555555555555555555555555555555555555555555555555555"/'
  atcd_recipe_case podman-pin-swapped "per-target ATCD_PODMAN_SHA256 values that are swapped are caught" \
    's/^ATCD_PODMAN_SHA256:x86-64 = .*/ATCD_PODMAN_SHA256:x86-64 = "4444444444444444444444444444444444444444444444444444444444444444"/'
  atcd_recipe_case podman-pin-is-atcd "an ATCD_PODMAN_SHA256 that is the atcd digest is caught" \
    's/^ATCD_PODMAN_SHA256:x86-64 = .*/ATCD_PODMAN_SHA256:x86-64 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"/'
  atcd_recipe_case podman-not-fetched "a podman bundle missing from SRC_URI is caught" \
    '/${ATCD_PODMAN_SHA256};downloadfilename/d'
  atcd_recipe_case podman-no-sha256sum "a podman bundle URL with no sha256sum is caught" \
    's/;sha256sum=${ATCD_PODMAN_SHA256}//'
  atcd_recipe_case podman-unpacked "a podman bundle that do_unpack unpacks is caught" 's/;unpack=0//'
  atcd_recipe_case podman-shared-dl-name "a podman download file name without the digest is caught" \
    's/^ATCD_PODMAN_FILE = .*/ATCD_PODMAN_FILE = "podman.tar.zst"/'
  atcd_recipe_case podman-not-followed "a follow mode that does not set the podman pin is caught" \
    "/d.setVar('ATCD_PODMAN_SHA256:' + override, digest)/d"
  # The do_compile checks.
  atcd_recipe_case podman-no-read "a do_compile that does not read the podman digest is caught" \
    '/index_podman=$(python3/,/bbfatal "cannot read the podman digest"/d'
  atcd_recipe_case podman-no-compare "a do_compile that does not compare the podman digest is caught" \
    '/\[ "$index_podman" = /,/bbfatal "the index does not name the podman bundle"/d'
  atcd_recipe_case podman-compare-other "a podman digest compared with another value is caught" \
    's/"sha256:${ATCD_PODMAN_SHA256}" \]/"sha256:${ATCD_SHA256}" ]/'
  atcd_recipe_case podman-read-other-target "a podman digest read for another target is caught" \
    's/        agency\/podman ${ATCD_TARGET})/        agency\/podman linux-x86_64-musl)/'
  atcd_recipe_case podman-compare-not-fatal "a podman compare that does not stop the build is caught" \
    's/        bbfatal "the index does not name the podman bundle"/        true/'
  atcd_recipe_case podman-overwritten "a second index_podman assignment before the compare is caught" \
    '/\[ "$index_podman" = /i\    index_podman="sha256:${ATCD_PODMAN_SHA256}"'
  atcd_recipe_case podman-no-extract "a do_compile that does not take the helpers with the manifest check is caught" \
    '/--extract/,/bbfatal "no helpers that match the manifest"/d'
  atcd_recipe_case podman-extract-not-fatal "a manifest check that does not stop the build is caught" \
    's/        bbfatal "no helpers that match the manifest"/        true/'
  atcd_recipe_case podman-extract-one "a manifest check of newuidmap only is caught" \
    's/bin\/newuidmap bin\/newgidmap > /bin\/newuidmap > /'
}
# The gate reads the podman digest at its JSON path. A nested object that
# holds the pinned podman text, before an entry with another digest, must not
# pass.
dpnest="$tmp/nested-podman"
make_fixture "$dpnest"
pinned_podman='"agency/podman":{"linux-aarch64-musl":{"digest":"sha256:4444444444444444444444444444444444444444444444444444444444444444"'
other_podman='"agency/podman":{"linux-aarch64-musl":{"digest":"sha256:1111111111111111111111111111111111111111111111111111111111111111"'
sed -i "s|$pinned_podman|\"aaa\":{$pinned_podman}}},$other_podman|" \
  "$dpnest/meta-atc/recipes-core/atc/files/atcd-release/index.json"
grep -qF "\"aaa\":{$pinned_podman" "$dpnest/meta-atc/recipes-core/atc/files/atcd-release/index.json" || {
  echo "FAIL: the nested-podman fixture did not apply" >&2
  failures=$((failures + 1))
}
expect fail "a nested copy of the podman entry does not pass for the real one" "$dpnest"

for conf in layer.conf distro/include/atc.inc; do
  case_n_accept=$((${case_n_accept:-0} + 1))
  dacc="$tmp/layer-accepts-$case_n_accept"
  make_fixture "$dacc"
  mkdir -p "$(dirname "$dacc/meta-atc/conf/$conf")"
  printf '%s\n' 'LICENSE_FLAGS_ACCEPTED += "commercial_atcd"' >> "$dacc/meta-atc/conf/$conf"
  expect fail "a layer $conf that accepts the atcd license is caught" "$dacc"
done

d16e="$tmp/accept-in-comment"
make_fixture "$d16e"
printf '%s\n' '# a product sets LICENSE_FLAGS_ACCEPTED += "commercial_atcd"' >> "$d16e/meta-atc/conf/layer.conf"
expect pass "a LICENSE_FLAGS_ACCEPTED name in a layer comment passes" "$d16e"

for f in index.json index.json.sig; do
  d="$tmp/missing-$f"
  make_fixture "$d"
  rm "$d/meta-atc/recipes-core/atc/files/atcd-release/$f"
  expect fail "a missing atcd-release/$f is caught" "$d"
done

d16="$tmp/index-without-atcd"
make_fixture "$d16"
sed -i 's|"agency/atcd"|"agency/other"|' "$d16/meta-atc/recipes-core/atc/files/atcd-release/index.json"
expect fail "an index with no agency/atcd entry is caught" "$d16"

# 15b. A flag name in a comment is not a flag.
d16b="$tmp/nostamp-in-comment"
make_fixture "$d16b"
printf '%s\n' '# no do_compile[nostamp] here: the pin is in the signature' \
  >> "$d16b/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
expect pass "a [nostamp] name in a comment passes" "$d16b"

# 15c. The fetch credential must stay out of the metadata, and the netrc
#      directory out of the do_fetch signature.
# The sed expressions name bitbake variables and sed commands, not shell ones.
# shellcheck disable=SC2016
{
  atcd_recipe_case user-param "a user= parameter in SRC_URI is caught" \
    's/;sha256sum=${ATCD_SHA256} /;user=org;sha256sum=${ATCD_SHA256} /'
  atcd_recipe_case pswd-param "a pswd= parameter in SRC_URI is caught" \
    's/;sha256sum=${ATCD_SHA256} /;pswd=secret;sha256sum=${ATCD_SHA256} /'
  atcd_recipe_case userinfo "a user:password@ in the URL is caught" \
    's|https://atc.dev/|https://org:secret@atc.dev/|'
  atcd_recipe_case netrc-in-signature "an ATCD_NETRC_DIR not excluded from do_fetch is caught" \
    '/^do_fetch\[vardepsexclude\]/d'
  atcd_recipe_case netrc-excluded-elsewhere "an ATCD_NETRC_DIR excluded from another task only is caught" \
    's/^do_fetch\[vardepsexclude\]/do_unpack[vardepsexclude]/'
  atcd_recipe_case follow-on "a recipe that follows a track by default is caught" \
    's/^ATCD_FOLLOW_TRACK ?= ""/ATCD_FOLLOW_TRACK = "nightly"/'
  atcd_recipe_case follow-weak-on "a recipe that follows a track with ?= is caught" \
    's/^ATCD_FOLLOW_TRACK ?= ""/ATCD_FOLLOW_TRACK ?= "nightly"/'
  atcd_recipe_case follow-no-default "a recipe with no ATCD_FOLLOW_TRACK default is caught" \
    '/^ATCD_FOLLOW_TRACK/d'
  atcd_recipe_case follow-also-on "a second ATCD_FOLLOW_TRACK that turns it on is caught" \
    '$a ATCD_FOLLOW_TRACK = "nightly"'
  atcd_recipe_case follow-cached "a follow mode with a cached parse is caught" \
    '/__BB_DONT_CACHE/d'
  atcd_recipe_case follow-no-network-check "a follow mode that skips the network check is caught" \
    '/check_network_access/d'
  atcd_recipe_case follow-pseudo-tracked "a follow dir that pseudo tracks is caught" \
    '/^PSEUDO_IGNORE_PATHS/d'
}
d16c="$tmp/no-netrc"
make_fixture "$d16c"
sed -i -e '/ATCD_NETRC_DIR/d' "$d16c/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
expect pass "a recipe with no fetch credential passes" "$d16c"

# 16. The deploy user is put in a `sudo` group. Yocto does not create one, so
#     useradd fails on an unknown group and the account every push depends on is
#     never made. The image still "builds"; the failure shows up as a bootstrap
#     that cannot log in.
d17="$tmp/sudo-group"
make_fixture "$d17"
sed -i 's|useradd -m -G atc |useradd -m -G atc,sudo |' \
  "$d17/meta-atc/recipes-core/images/atc-image.bb"
expect fail "a deploy user in a sudo group is caught" "$d17"

# 17. A layer pin that is a short hash, and one with a missing field.
d18="$tmp/short-pin"
make_fixture "$d18"
sed -i 's/d63878f20eba7a85ecf53566e7a3377e78bb46ac/d63878f/' "$d18/meta-atc/conf/layers.pin"
expect fail "a short-hash layer pin is caught" "$d18"

d19="$tmp/three-field-pin"
make_fixture "$d19"
sed -i 's/ scarthgap / /' "$d19/meta-atc/conf/layers.pin"
expect fail "a layer pin with no branch is caught" "$d19"

d20="$tmp/no-rauc-pin"
make_fixture "$d20"
sed -i '/^meta-rauc /d' "$d20/meta-atc/conf/layers.pin"
expect fail "a pin file without meta-rauc is caught" "$d20"

d21="$tmp/no-rauc-dependency"
make_fixture "$d21"
sed -i 's/^LAYERDEPENDS_atc = .*/LAYERDEPENDS_atc = "core"/' "$d21/meta-atc/conf/layer.conf"
expect fail "a layer that does not depend on rauc is caught" "$d21"

# 17b. meta-tegra is optional: pinned for tegra234 only, recommended, never a
#      dependency. Each shape below would put it into, or require it for, a
#      qemu build.
d28="$tmp/tegra-pin-for-every-build"
make_fixture "$d28"
sed -i 's/ tegra234$//' "$d28/meta-atc/conf/layers.pin"
expect fail "a meta-tegra pin without the tegra234 override is caught" "$d28"

d29="$tmp/rauc-pin-scoped"
make_fixture "$d29"
sed -i '/^meta-rauc /s/$/ tegra234/' "$d29/meta-atc/conf/layers.pin"
expect fail "a meta-rauc pin scoped to one machine is caught" "$d29"

d30="$tmp/bad-override"
make_fixture "$d30"
sed -i 's/ tegra234$/ Tegra_234/' "$d30/meta-atc/conf/layers.pin"
expect fail "a pin with a malformed machine override is caught" "$d30"

d31="$tmp/six-field-pin"
make_fixture "$d31"
sed -i 's/ tegra234$/ tegra234 extra/' "$d31/meta-atc/conf/layers.pin"
expect fail "a pin with six fields is caught" "$d31"

d32="$tmp/tegra-dependency"
make_fixture "$d32"
sed -i 's/^LAYERDEPENDS_atc = .*/LAYERDEPENDS_atc = "core rauc tegra"/' "$d32/meta-atc/conf/layer.conf"
expect fail "a layer that depends on tegra is caught" "$d32"

d33="$tmp/no-tegra-recommend"
make_fixture "$d33"
sed -i '/^LAYERRECOMMENDS_atc/d' "$d33/meta-atc/conf/layer.conf"
expect fail "a layer that does not recommend tegra is caught" "$d33"

d34="$tmp/no-tegra-elf"
make_fixture "$d34"
sed -i '/^ATCD_EXPECTED_ELF_MACHINE:tegra234/d' "$d34/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
expect fail "no expected ELF machine for tegra234 is caught" "$d34"

# 17c. atc-tegra.inc reaches every image, so each line needs a Tegra override.
d35="$tmp/tegra-inc-plain-line"
make_fixture "$d35"
printf '%s\n' 'IMAGE_FSTYPES = "tegraflash"' >> "$d35/meta-atc/recipes-core/images/atc-tegra.inc"
expect fail "a plain line in atc-tegra.inc is caught" "$d35"

d36="$tmp/tegra-inc-other-override"
make_fixture "$d36"
printf '%s\n' 'IMAGE_FSTYPES:qemux86-64 = "wic"' >> "$d36/meta-atc/recipes-core/images/atc-tegra.inc"
expect fail "a non-Tegra override in atc-tegra.inc is caught" "$d36"

d37="$tmp/tegra-inc-inherit"
make_fixture "$d37"
printf '%s\n' 'inherit atc-slot-backend' >> "$d37/meta-atc/recipes-core/images/atc-tegra.inc"
expect fail "an inherit in atc-tegra.inc is caught" "$d37"

d38="$tmp/tegra-inc-not-required"
make_fixture "$d38"
sed -i '/^require recipes-core\/images\/atc-tegra.inc$/d' "$d38/meta-atc/recipes-core/images/atc-image.bb"
expect fail "an atc-image.bb that does not require atc-tegra.inc is caught" "$d38"

d39="$tmp/tegra-inc-missing"
make_fixture "$d39"
mv "$d39/meta-atc/recipes-core/images/atc-tegra.inc" "$d39/atc-tegra.inc.moved"
expect fail "a missing atc-tegra.inc is caught" "$d39"

# 17c-2. :atc-slot-nvbootctrl never applies in atc-tegra.inc, so it is refused.
d43="$tmp/tegra-inc-seam-override"
make_fixture "$d43"
printf '%s\n' 'IMAGE_INSTALL:append:atc-slot-nvbootctrl = " x"' >> "$d43/meta-atc/recipes-core/images/atc-tegra.inc"
expect fail "an :atc-slot-nvbootctrl line in atc-tegra.inc is caught" "$d43"

# 17c-3. An allowed plain bbappend passes.
d44="$tmp/allowed-append"
make_fixture "$d44"
mkdir -p "$d44/meta-atc/recipes-core/rauc"
: > "$d44/meta-atc/recipes-core/rauc/rauc_%.bbappend"
expect pass "an allowed plain bbappend passes" "$d44"

# 17d. A meta-tegra bbappend outside dynamic-layers/ breaks the qemu parse. The
#      gate allows a list, so every name not on it goes red, whatever its prefix.
for name in tegra-redundant-boot_%.bbappend l4t-launcher-extlinux.bbappend nvidia-kernel-oot_%.bbappend \
  edk2-firmware-tegra_%.bbappend linux-jammy-nvidia-tegra_%.bbappend cuda-toolkit_%.bbappend; do
  case_n_append=$((${case_n_append:-0} + 1))
  dapp="$tmp/stray-append-$case_n_append"
  make_fixture "$dapp"
  mkdir -p "$dapp/meta-atc/recipes-bsp/x"
  : > "$dapp/meta-atc/recipes-bsp/x/$name"
  expect fail "a stray $name is caught" "$dapp"
done

d41="$tmp/dynamic-append"
make_fixture "$d41"
mkdir -p "$d41/meta-atc/dynamic-layers/tegra/recipes-bsp/uefi"
: > "$d41/meta-atc/dynamic-layers/tegra/recipes-bsp/uefi/l4t-launcher-extlinux.bbappend"
# shellcheck disable=SC2016  # a bitbake variable, written as text
printf '%s\n' 'BBFILES_DYNAMIC += "tegra:${LAYERDIR}/dynamic-layers/tegra/recipes-*/*/*.bbappend"' \
  >> "$d41/meta-atc/conf/layer.conf"
expect pass "a meta-tegra bbappend under dynamic-layers/tegra/ passes" "$d41"

d42="$tmp/dynamic-append-no-entry"
make_fixture "$d42"
mkdir -p "$d42/meta-atc/dynamic-layers/tegra/recipes-bsp/uefi"
: > "$d42/meta-atc/dynamic-layers/tegra/recipes-bsp/uefi/l4t-launcher-extlinux.bbappend"
expect fail "dynamic-layers/tegra/ without a BBFILES_DYNAMIC entry is caught" "$d42"

# 17e. A line keyed on an atc-slot-* override needs the class: it defines the
#      override and makes the package machine-specific.
d45="$tmp/seam-user-without-class"
make_fixture "$d45"
mkdir -p "$d45/meta-atc/recipes-core/rauc"
printf '%s\n' 'SRC_URI:atc-slot-nvbootctrl = "file://x.conf"' > "$d45/meta-atc/recipes-core/rauc/rauc-conf.bbappend"
expect fail "an atc-slot-* line without inherit atc-slot-backend is caught" "$d45"

d46="$tmp/seam-user-with-class"
make_fixture "$d46"
mkdir -p "$d46/meta-atc/recipes-core/rauc"
printf '%s\n' 'inherit atc-slot-backend' 'SRC_URI:atc-slot-nvbootctrl = "file://x.conf"' \
  > "$d46/meta-atc/recipes-core/rauc/rauc-conf.bbappend"
expect pass "an atc-slot-* line with inherit atc-slot-backend passes" "$d46"

d47="$tmp/seam-user-in-comment"
make_fixture "$d47"
mkdir -p "$d47/meta-atc/recipes-core/rauc"
printf '%s\n' '# keyed on :atc-slot-grub elsewhere' > "$d47/meta-atc/recipes-core/rauc/rauc-conf.bbappend"
expect pass "an atc-slot-* name in a comment passes" "$d47"

d48="$tmp/seam-class-per-tune"
make_fixture "$d48"
sed -i '/^PACKAGE_ARCH = /d' "$d48/meta-atc/classes/atc-slot-backend.bbclass"
expect fail "a seam class that leaves packages per tune is caught" "$d48"

# 18. Key material in the layer, in each of the three shapes.
for ext in pem key crt; do
  dk="$tmp/key-$ext"
  make_fixture "$dk"
  mkdir -p "$dk/meta-atc/recipes-core/rauc/files"
  printf 'secret\n' > "$dk/meta-atc/recipes-core/rauc/files/ca.$ext"
  expect fail "a .$ext file under meta-atc/ is caught" "$dk"
done

# 19. A required file is missing entirely. The gate must fail, not skip.
d9="$tmp/missing-recipe"
make_fixture "$d9"
rm "$d9/meta-atc/recipes-core/atc/atcd_0.1.0.bb"
expect fail "a missing recipe is caught, not skipped" "$d9"

# 20. A *_COMMAND entry that ends in ';' drops out of the task hash. Both
#     shapes: one entry on the assignment line, and a continuation line.
d22="$tmp/semicolon-one-line"
make_fixture "$d22"
printf '%s\n' 'ROOTFS_POSTPROCESS_COMMAND += "atc_stamp;"' >> "$d22/meta-atc/recipes-core/images/atc-image.bb"
expect fail "a one-line *_COMMAND entry ending in ';' is caught" "$d22"
d23="$tmp/semicolon-continuation"
make_fixture "$d23"
printf 'IMAGE_POSTPROCESS_COMMAND += " \\\n    atc_stamp; \\\n    "\n' \
  >> "$d23/meta-atc/recipes-core/images/atc-image.bb"
expect fail "a continuation *_COMMAND entry ending in ';' is caught" "$d23"
d24="$tmp/semicolon-two-per-line"
make_fixture "$d24"
printf 'ROOTFS_POSTPROCESS_COMMAND += " \\\n    atc_a; atc_b \\\n    "\n' \
  >> "$d24/meta-atc/recipes-core/images/atc-image.bb"
expect fail "two entries on one continuation line are caught" "$d24"
d25="$tmp/semicolon-column-zero"
make_fixture "$d25"
printf 'ROOTFS_POSTPROCESS_COMMAND += " \\\natc_a; \\\n    "\n' \
  >> "$d25/meta-atc/recipes-core/images/atc-image.bb"
expect fail "an entry at column 0 on a continuation line is caught" "$d25"
d26="$tmp/semicolon-in-conf"
make_fixture "$d26"
printf '%s\n' 'ROOTFS_POSTPROCESS_COMMAND:append = " atc_a;"' >> "$d26/meta-atc/conf/layer.conf"
expect fail "an entry in a .conf is caught" "$d26"
for form in 'ROOTFS_POSTPROCESS_COMMAND:append:qemux86-64 = " atc_a;"' \
  'ROOTFS_POSTPROCESS_COMMAND:append:class-target = " atc_a;"' \
  'ROOTFS_POSTPROCESS_COMMAND .= " atc_a;"' 'ROOTFS_POSTPROCESS_COMMAND ??= "atc_a;"' \
  "ROOTFS_POSTPROCESS_COMMAND += 'atc_a;'" 'OPKG_POSTPROCESS_COMMANDS += "atc_a;"' \
  'ROOTFS_POSTPROCESS_COMMAND =+ "atc_a;"' 'ROOTFS_POSTPROCESS_COMMAND =. "atc_a;"'; do
  case_n_semi=$((${case_n_semi:-0} + 1))
  dform="$tmp/semicolon-form-$case_n_semi"
  make_fixture "$dform"
  printf '%s\n' "$form" >> "$dform/meta-atc/recipes-core/images/atc-image.bb"
  expect fail "the form '$form' is caught" "$dform"
done
d27="$tmp/fi-semicolon"
make_fixture "$d27"
printf 'atc_f() {\n    if true; then\n        :\n    fi;\n}\n' >> "$d27/meta-atc/recipes-core/images/atc-image.bb"
expect pass "a fi; in a shell function passes" "$d27"

# 21. The fault recipes under recipes-test/ are opt-in. A fixture with the
#     shared skip and one recipe that requires it passes. Each case removes one
#     part of that.
make_test_recipes() {
  local root="$1"
  mkdir -p "$root/meta-atc/recipes-test/bundles"
  cat > "$root/meta-atc/recipes-test/atc-test-recipe.inc" << 'EOF'
ATC_TEST_RECIPES ??= ""
python () {
    if d.getVar('ATC_TEST_RECIPES') != '1':
        raise bb.parse.SkipRecipe("a fault-injection test recipe")
}
EOF
  printf '%s\n' '# A FAULT BUNDLE.' 'require recipes-test/atc-test-recipe.inc' \
    'require recipes-core/bundles/atc-bundle.bb' > "$root/meta-atc/recipes-test/bundles/atc-bundle-panic.bb"
}
d50="$tmp/test-recipes-opt-in"
make_fixture "$d50"
make_test_recipes "$d50"
expect pass "test recipes that require the opt-in skip pass" "$d50"

d51="$tmp/test-recipe-without-require"
make_fixture "$d51"
make_test_recipes "$d51"
printf '%s\n' 'require recipes-core/bundles/atc-bundle.bb' > "$d51/meta-atc/recipes-test/bundles/atc-bundle-hang.bb"
expect fail "a test recipe without the opt-in require is caught" "$d51"

d52="$tmp/test-recipe-require-in-comment"
make_fixture "$d52"
make_test_recipes "$d52"
sed -i 's|^require recipes-test/|# require recipes-test/|' "$d52/meta-atc/recipes-test/bundles/atc-bundle-panic.bb"
expect fail "an opt-in require in a comment is caught" "$d52"

d53="$tmp/test-inc-without-skip"
make_fixture "$d53"
make_test_recipes "$d53"
sed -i '/SkipRecipe/d' "$d53/meta-atc/recipes-test/atc-test-recipe.inc"
expect fail "an opt-in file that does not skip is caught" "$d53"

d54="$tmp/test-inc-missing"
make_fixture "$d54"
make_test_recipes "$d54"
rm "$d54/meta-atc/recipes-test/atc-test-recipe.inc"
expect fail "recipes-test/ without the opt-in file is caught" "$d54"

d55="$tmp/test-inc-wrong-test"
make_fixture "$d55"
make_test_recipes "$d55"
sed -i "s/!= '1'/== '0'/" "$d55/meta-atc/recipes-test/atc-test-recipe.inc"
expect fail "an opt-in file that skips only on '0' is caught" "$d55"

# 22. The openssh recipe skips without the atc distro feature, installs
#     atc-kex.conf, and atc-kex.conf puts ML-KEM first.
make_openssh() {
  local dir="$1/meta-atc/recipes-connectivity/openssh"
  mkdir -p "$dir/openssh"
  echo 'KexAlgorithms mlkem768x25519-sha256,curve25519-sha256' > "$dir/openssh/atc-kex.conf"
  cat > "$dir/openssh_10.3p1.bb" << 'EOF'
do_install:append () {
	install -D -m 0600 ${WORKDIR}/atc-kex.conf ${D}${sysconfdir}/ssh/sshd_config.d/atc-kex.conf
}
python () {
    if not bb.utils.contains('DISTRO_FEATURES', 'atc', True, False, d):
        raise bb.parse.SkipRecipe("needs atc")
}
EOF
}

d60="$tmp/openssh-good"
make_fixture "$d60"
make_openssh "$d60"
expect pass "the openssh recipe with the skip and ML-KEM first passes" "$d60"

d61="$tmp/openssh-kex-order"
make_fixture "$d61"
make_openssh "$d61"
echo 'KexAlgorithms curve25519-sha256,mlkem768x25519-sha256' > "$d61/meta-atc/recipes-connectivity/openssh/openssh/atc-kex.conf"
expect fail "a key exchange order without ML-KEM first is caught" "$d61"

d62="$tmp/openssh-no-kex-conf"
make_fixture "$d62"
make_openssh "$d62"
rm "$d62/meta-atc/recipes-connectivity/openssh/openssh/atc-kex.conf"
expect fail "an openssh recipe without atc-kex.conf is caught" "$d62"

d63="$tmp/openssh-no-skip"
make_fixture "$d63"
make_openssh "$d63"
sed -i '/SkipRecipe/d' "$d63/meta-atc/recipes-connectivity/openssh/openssh_10.3p1.bb"
expect fail "an openssh recipe that does not skip is caught" "$d63"

d64="$tmp/openssh-no-feature-test"
make_fixture "$d64"
make_openssh "$d64"
sed -i "s/'atc', True/'rauc', True/" "$d64/meta-atc/recipes-connectivity/openssh/openssh_10.3p1.bb"
expect fail "an openssh recipe that tests another feature is caught" "$d64"

d65="$tmp/openssh-no-install"
make_fixture "$d65"
make_openssh "$d65"
sed -i '/atc-kex.conf/d' "$d65/meta-atc/recipes-connectivity/openssh/openssh_10.3p1.bb"
expect fail "an openssh recipe that does not install atc-kex.conf is caught" "$d65"

if [ "$failures" -gt 0 ]; then
  echo "check-meta-atc-recipe_test: $failures case(s) failed" >&2
  exit 1
fi

echo "check-meta-atc-recipe_test: all cases passed"
