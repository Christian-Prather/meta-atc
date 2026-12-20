#!/usr/bin/env bash
# scripts/check-meta-atc-recipe.sh
#
# Repository-side gate for the meta-atc Yocto layer. Runs with no Yocto builder:
# it reads the recipes and fails on a shape that builds green and breaks a
# device. Among others:
#   2. a recipe path that differs from the on-device paths atcd uses (the
#      contract values below);
#   3. the image recipe losing its refusal to carry /var/atc in the rootfs.
#
# It does NOT prove anything about a built rootfs. That check needs a Yocto
# builder.
#
# Usage: scripts/check-meta-atc-recipe.sh
#   META_ATC_ROOT   the layer to check. Defaults to this script's repository.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAYER="$(cd "${META_ATC_ROOT:-$SCRIPT_DIR/..}" && pwd)"
RECIPE="$LAYER/recipes-core/atc/atcd_0.1.0.bb"
IMAGE="$LAYER/recipes-core/images/atc-image.bb"
LAYER_CONF="$LAYER/conf/layer.conf"
TEGRA_INC="$LAYER/recipes-core/images/atc-tegra.inc"
PIN_FILE="$LAYER/conf/layers.pin"

# The on-device paths the recipes hardcode. atcd owns them; the atc
# maintainers check these values against atcd's source.
WANT_STORE_ROOT="/var/atc"
WANT_LIBEXEC_DIR="/usr/local/libexec"
WANT_REMOTE_PATH="/usr/local/bin/atcd"

fail() {
  echo "check-meta-atc-recipe: $*" >&2
  exit 1
}

# rg exits 0 on match, 1 on no match, >=2 on an operational failure. A gate whose
# finding is "no match" must not read an unreadable file as a clean result, so
# >=2 aborts rather than returning empty.
#
# `search` prints matches and returns rg's 0/1. It must NOT swallow the status
# into a bare `return 0`: callers write `search ... || fail`, and a helper that
# always succeeds turns every one of those guards into a no-op that still reads
# like a check. Four guards here were dead exactly that way until the self-test
# mutated them and they stayed green.
search() {
  local pattern="$1" file="$2" out status
  set +e
  out="$(rg -n -e "$pattern" "$file" 2>&1)"
  status=$?
  set -e
  if [ "$status" -ge 2 ]; then
    fail "rg failed (exit $status) on '$file': $out"
  fi
  if [ "$status" -eq 0 ]; then
    printf '%s\n' "$out"
    return 0
  fi
  return 1
}

# `search` returns 1 on no-match, which `set -e` would abort on when the caller
# only wants the text. Use this where absence is not itself a failure.
search_optional() {
  search "$@" || true
}

for f in "$RECIPE" "$IMAGE" "$LAYER_CONF" "$PIN_FILE" "$TEGRA_INC"; do
  [ -f "$f" ] || fail "missing required file: $f"
done

# 2. Every path the recipe hardcodes must match the contract values above.
store_root="$WANT_STORE_ROOT"
recipe_libexec="$(search_optional '^ATCD_LIBEXEC = ' "$RECIPE" | sed -n 's/.*"\(.*\)".*/\1/p')"
[ "$recipe_libexec" = "$WANT_LIBEXEC_DIR" ] ||
  fail "ATCD_LIBEXEC='$recipe_libexec', but atcd's libexec directory is '$WANT_LIBEXEC_DIR'"

# The recipe writes the binary to ${bindir}/atcd. bindir is /usr/bin in a stock
# Yocto image, while atcd's default remote_path is /usr/local/bin/atcd. They
# differ ON PURPOSE: remote_path is a convenience symlink into the store that the recipe makes,
# not a second copy. A recipe "corrected" onto remote_path would put two real
# atcd binaries on the device.
recipe_remote_path="$(search_optional '^ATCD_REMOTE_PATH = ' "$RECIPE" |
  sed -n 's/.*"\(.*\)".*/\1/p')"
[ -n "$recipe_remote_path" ] ||
  fail "the recipe has no ATCD_REMOTE_PATH; it would install the binary nowhere"
if [ "$recipe_remote_path" = "$WANT_REMOTE_PATH" ]; then
  fail "the recipe installs to '$recipe_remote_path', the same path the recipe \
SYMLINKS. That makes a second real atcd on the device; install to \${bindir}/atcd"
fi

# 3. The rootfs must not carry the store root, which is a mount point.
search 'atc_refuse_prebuilt_store_root' "$IMAGE" > /dev/null ||
  fail "atc-image.bb lost atc_refuse_prebuilt_store_root; the rootfs could carry /var/atc"
if search "install -d .*${store_root}\b" "$IMAGE" > /dev/null; then
  fail "atc-image.bb creates $store_root; it is the data partition's mount point"
fi
if search "install -d .*${store_root}\b" "$RECIPE" > /dev/null; then
  fail "atcd recipe creates $store_root; it is the data partition's mount point"
fi

# 3b. A baked-in SSH key must be chowned to the deploy user. The step runs
#     under pseudo, so an unfixed owner leaves the key owned by root, and sshd's
#     StrictModes then refuses it. That silently blocks the bootstrap the key
#     exists to enable. No rootfs is needed to see the omission.
if search 'ATC_DEPLOY_SSH_KEY' "$IMAGE" > /dev/null; then
  search 'chown' "$IMAGE" > /dev/null ||
    fail "atc-image.bb installs an SSH key but never chowns it; \
sshd refuses a key owned by the build user"
fi

# 3c. atcd is verified by install-atcd.sh in local, download-only mode, pinned
#     to ATCD_VERSION. That script checks the release signature, the version
#     and the binary's sha256. Any other way skips those checks. Local mode
#     reads the files that do_fetch got, so do_compile needs no network.
#     The command spans continuation lines, so join them first (see 3d).
rg -q '^[^#]*ATC_VERSION="\$\{ATCD_VERSION\}".*ATC_LOCAL_DIR=.*ATC_DOWNLOAD_ONLY=.*\$\{WORKDIR\}/\$\{ATCD_INSTALLER_FILE\}' \
  < <(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$RECIPE") ||
  fail "the recipe does not verify atcd with install-atcd.sh in local, download-only \
mode, pinned to ATCD_VERSION"

# 3d. No backtick inside a bbnote/bbfatal message. Those run in a SHELL function,
#     so a backtick is command substitution, not quoting: a message reading
#     "`atc bootstrap atcd install` seeds the binary" makes the build try to RUN
#     that command. The habit comes from Markdown, the recipes are full of the
#     same phrases in comments where it is harmless, and no linter here parses
#     bitbake shell. Comments and DESCRIPTION/SUMMARY are not shell, so only the
#     message lines are checked.
# These messages routinely span backslash CONTINUATION lines, and the backtick
# usually lands on a later one. A line-anchored pattern matches the `bbfatal`
# line only and reads as a clean check while seeing nothing. This guard was
# DEAD that way until a mutation on the real recipe stayed green. So join the
# continuations first, then match each logical line.
for bb_file in "$RECIPE" "$IMAGE"; do
  # Process substitution, not a pipe: `rg -q` exits on the first match, which
  # would SIGPIPE the producer and hand 141 to the pipeline under pipefail,
  # reporting FAILURE on the input it MATCHED, at random.
  if rg -q '^[^#]*bb(note|warn|fatal|error).*`' \
    < <(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$bb_file"); then
    fail "$(basename "$bb_file") has a backtick in a bbnote/bbfatal message. \
That is command substitution in the build shell. Use single quotes"
  fi
done

# 3e. The atcd release is pinned, so it is part of the task signature. A
#     download of a moving "current release" is not: nostamp reruns atcd's own
#     tasks only, the image's do_rootfs stays cached with the old binary, a
#     shared sstate skips do_compile altogether, and an offline build cannot
#     run it. So the recipe pins the track, the version and the sha256 of each
#     target, and do_fetch gets the binary by that sha256. No task of the
#     recipe takes the network or nostamp flag.
if search '^[^#]*\[(network|nostamp)\]' "$RECIPE" > /dev/null; then
  fail "the atcd recipe sets a [network] or [nostamp] task flag. Pin the release \
in ATCD_VERSION and ATCD_SHA256 and let do_fetch download it"
fi
atcd_track="$(search_optional '^ATCD_TRACK = "[a-z0-9-]+"$' "$RECIPE" | sed -n 's/.*"\(.*\)".*/\1/p')"
[ -n "$atcd_track" ] ||
  fail "the atcd recipe does not pin ATCD_TRACK to a track name"
atcd_version="$(search_optional '^ATCD_VERSION = "[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?"$' "$RECIPE" |
  sed -n 's/.*"\(.*\)".*/\1/p')"
[ -n "$atcd_version" ] ||
  fail "the atcd recipe does not pin ATCD_VERSION to a release version such as 0.2.4"
search '^[^#]*https://[^;"]*/\$\{ATCD_SHA256\};([^ "]*;)?sha256sum=\$\{ATCD_SHA256\}' "$RECIPE" > /dev/null ||
  fail "the atcd recipe does not fetch the binary in SRC_URI by its address \
\${ATCD_SHA256} with sha256sum=\${ATCD_SHA256}"
search '^[^#]*;downloadfilename=[^; "]*\$\{ATCD_VERSION\}' "$RECIPE" > /dev/null ||
  fail "the atcd download file name does not hold \${ATCD_VERSION}; two pins \
would share one file in DL_DIR"
ATCD_RELEASE_DIR="$LAYER/recipes-core/atc/files/atcd-release"
for f in index.json index.json.sig; do
  [ -f "$ATCD_RELEASE_DIR/$f" ] || fail "missing the signed index of the pinned release: $ATCD_RELEASE_DIR/$f"
  search "file://atcd-release/${f//./\\.}([ \"\\\\]|\$)" "$RECIPE" > /dev/null ||
    fail "the atcd recipe does not put atcd-release/$f in SRC_URI"
done
# The pin must match the signed index. The build checks the signature and the
# exact fields; this catches a half-done bump before any build. The index is one
# line of compact JSON, and no atcd target object holds a brace.
index="$ATCD_RELEASE_DIR/index.json"
search "\"track\":\"$atcd_track\"" "$index" > /dev/null ||
  fail "ATCD_TRACK is '$atcd_track', but the index in atcd-release/ is for another track"
search "\"version\":\"${atcd_version//./\\.}\"" "$index" > /dev/null ||
  fail "ATCD_VERSION is '$atcd_version', but the index in atcd-release/ is for another version"
atcd_entry="$(rg -o -e '"agency/atcd":\{("[a-z0-9_-]+":\{[^{}]*\},?)+\}' "$index" || true)"
[ -n "$atcd_entry" ] || fail "the index in atcd-release/ has no agency/atcd entry"
for pair in x86-64:linux-x86_64-musl aarch64:linux-aarch64-musl; do
  arch="${pair%%:*}" target="${pair#*:}"
  sha="$(search_optional "^ATCD_SHA256:${arch} = \"[0-9a-f]{64}\"$" "$RECIPE" | sed -n 's/.*"\(.*\)".*/\1/p')"
  [ -n "$sha" ] || fail "the atcd recipe does not pin ATCD_SHA256:${arch} to a 64-hex sha256"
  rg -q -e "\"${target}\":\\{[^{}]*\"digest\":\"sha256:${sha}\"" <<< "$atcd_entry" ||
    fail "ATCD_SHA256:${arch} is not the digest of agency/atcd ${target} in the index in atcd-release/"
done

# 3j. The guard and install-atcd.sh come from the release by sha256. The
#     layer keeps no copy of either: a copy drifts from the release it runs
#     with. The guard sha256 must be the agency/atcd-boot-confirm digest in the
#     pinned index, and do_compile must check it against the verified index.
#     install-atcd.sh verifies the index, so its sha256 is pinned in the layer
#     and the follow mode never takes it from an index.
for copy in atcd-boot-confirm.sh install-atcd.sh; do
  [ ! -e "$LAYER/recipes-core/atc/files/$copy" ] ||
    fail "the layer keeps a copy of $copy in recipes-core/atc/files. Fetch it from the release by sha256"
done
for var in ATCD_GUARD_SHA256 ATCD_INSTALLER_SHA256; do
  search "^${var} = \"[0-9a-f]{64}\"$" "$RECIPE" > /dev/null ||
    fail "the atcd recipe does not pin ${var} to a 64-hex sha256"
  search "^[^#]*https://[^;\"]*/\\\$\\{${var}\\};([^ \"]*;)?sha256sum=\\\$\\{${var}\\}" "$RECIPE" > /dev/null ||
    fail "the atcd recipe does not fetch \${${var}} in SRC_URI by its address with sha256sum=\${${var}}"
done
# The guard digest is read at its JSON path, as atcd reads it, by the helper
# that do_compile runs too. A text search could match a nested object that
# atcd never reads.
DIGEST_HELPER="$LAYER/recipes-core/atc/files/atcd-index-digest.py"
[ -f "$DIGEST_HELPER" ] || fail "missing $DIGEST_HELPER, which reads a digest from the index"
search '^[^#]*file://atcd-index-digest\.py([ "\\]|$)' "$RECIPE" > /dev/null ||
  fail "the atcd recipe does not put atcd-index-digest.py in SRC_URI"
guard_sha="$(search_optional '^ATCD_GUARD_SHA256 = "[0-9a-f]{64}"$' "$RECIPE" | sed -n 's/.*"\(.*\)".*/\1/p')"
if [ -n "$guard_sha" ] && [ -f "$DIGEST_HELPER" ]; then
  index_guard="$(python3 "$DIGEST_HELPER" "$index" agency/atcd-boot-confirm any)" || index_guard=""
  [ "$index_guard" = "sha256:$guard_sha" ] ||
    fail "ATCD_GUARD_SHA256 is not the digest of agency/atcd-boot-confirm any in the index in atcd-release/"
fi
# do_compile runs the helper on the verified index and compares its answer,
# and each step stops the build with bbfatal. Only the do_compile body counts,
# with its continuation lines joined (see 3d) and its comments dropped. awk reads
# to the end: an early exit would SIGPIPE sed, as in 3d. The
# four lines must follow each other, and nothing else may set index_guard:
#   index_guard=$(python3 ${WORKDIR}/atcd-index-digest.py ... any) ||
#   bbfatal ...
#   [ "$index_guard" = "sha256:${ATCD_GUARD_SHA256}" ] ||
#   bbfatal ...
compile_body="$(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$RECIPE" |
  awk '/^do_compile\(\) \{/ { on = 1; next }
    /^\}/ { on = 0 }
    on && !/^[[:space:]]*(#|$)/ { sub(/^[[:space:]]+/, ""); print }')"
# shellcheck disable=SC2016 # bitbake text, not shell expansions
re_read='^index_guard=\$\(python3 \$\{WORKDIR\}/atcd-index-digest\.py \$local_dir/index\.json +agency/atcd-boot-confirm any\) \|\|$'
# shellcheck disable=SC2016
re_compare='^\[ "\$index_guard" = "sha256:\$\{ATCD_GUARD_SHA256\}" \] \|\|$'
mapfile -t compile_lines <<< "$compile_body"
# compile_checks <var> <read regex> <compare regex>: true when do_compile has
# the read, a bbfatal, the compare and a bbfatal on four lines in a row, and
# no other line assigns <var>. Gate 3m uses it too.
compile_checks() {
  local var="$1" read="$2" compare="$3" i checked=no assigns=0
  for i in "${!compile_lines[@]}"; do
    case "${compile_lines[i]}" in *"$var"=*) assigns=$((assigns + 1)) ;; esac
    if [[ ${compile_lines[i]} =~ $read ]] && [[ ${compile_lines[i + 1]:-} == "bbfatal "* ]] &&
      [[ ${compile_lines[i + 2]:-} =~ $compare ]] && [[ ${compile_lines[i + 3]:-} == "bbfatal "* ]]; then
      checked=yes
    fi
  done
  [ "$checked" = yes ] && [ "$assigns" -eq 1 ]
}
compile_checks index_guard "$re_read" "$re_compare" ||
  fail "do_compile does not check ATCD_GUARD_SHA256 against the guard entry of the verified index"
search '^[^#]*install -m 0755 \$\{WORKDIR\}/\$\{ATCD_GUARD_FILE\} ' "$RECIPE" > /dev/null ||
  fail "do_install does not install the guard that do_fetch got by ATCD_GUARD_SHA256"
if search "^[^#]*setVar\\('ATCD_INSTALLER" "$RECIPE" > /dev/null; then
  fail "the follow mode sets ATCD_INSTALLER_SHA256. The installer verifies the index, so it must not come from one"
fi

# 3g. The fetch credential stays out of the metadata. A user= or pswd= URL
#     parameter, or a user:password@ in the URL, puts the secret in SRC_URI,
#     and so in the task signature, sstate, the logs and bitbake -e. The
#     credential comes from a netrc file. The directory that holds it differs
#     between builders, so do_fetch must exclude ATCD_NETRC_DIR from its
#     signature, or two builders do not share sstate.
if search '^[^#]*(;(user|pswd)=|https?://[^/ "]*@)' "$RECIPE" > /dev/null; then
  fail "the atcd recipe puts a credential in a URL (user=, pswd= or user@host). \
That puts it in the task signature and the logs. Use a netrc file, see \
'Fetch credential' in README.md"
fi
if search '^[^#]*ATCD_NETRC_DIR' "$RECIPE" > /dev/null; then
  search '^do_fetch\[vardepsexclude\] \+?= "[^"]*\bATCD_NETRC_DIR\b' "$RECIPE" > /dev/null ||
    fail "the atcd recipe uses ATCD_NETRC_DIR but does not exclude it from the \
do_fetch signature; builders with different paths would not share sstate"
fi

# 3i. Following a track is opt-in. The default build uses the pin, so a layer
#     commit always builds the same atcd and a build with no network works.
#     The follow mode parses the recipe on every run, as AUTOREV does, or a
#     cached parse keeps the old release.
search '^ATCD_FOLLOW_TRACK \?= ""$' "$RECIPE" > /dev/null ||
  fail "the atcd recipe does not default ATCD_FOLLOW_TRACK to off (?= \"\")"
if search '^ATCD_FOLLOW_TRACK (=|:=|\?\?=|\?= "[^"])' "$RECIPE" > /dev/null; then
  fail "the atcd recipe turns ATCD_FOLLOW_TRACK on; a layer commit would no longer pin atcd"
fi
search "__BB_DONT_CACHE" "$RECIPE" > /dev/null ||
  fail "the atcd follow mode does not set __BB_DONT_CACHE; a cached parse would keep an old release"
search '^PSEUDO_IGNORE_PATHS \.= ",\$\{ATCD_FOLLOW_DIR\}"' "$RECIPE" > /dev/null ||
  fail "the atcd follow mode does not add ATCD_FOLLOW_DIR to PSEUDO_IGNORE_PATHS; \
pseudo aborts when a parse replaces a file it tracks"
search "check_network_access" "$RECIPE" > /dev/null ||
  fail "the atcd follow mode does not ask bitbake for network access; BB_NO_NETWORK would not stop it"

# 3h. The atcd binary is closed-source, and a product must accept its license.
#     The binary is in ${PN} under CLOSED, and the recipe carries
#     LICENSE_FLAGS, so bitbake skips it unless LICENSE_FLAGS_ACCEPTED names the
#     flag. The guard keeps its open license in its own package. CLOSED has no
#     license text, so none is required here. The layer's own configuration
#     must not accept the flag: that would accept the license for every product.
search '^LICENSE = "CLOSED & \(MIT \| Apache-2\.0\) & BSD-3-Clause"$' "$RECIPE" > /dev/null ||
  fail "the atcd recipe LICENSE is not \"CLOSED & (MIT | Apache-2.0) & BSD-3-Clause\""
search '^LICENSE:\$\{PN\} = "CLOSED"$' "$RECIPE" > /dev/null ||
  fail "the atcd package does not have the license CLOSED"
search '^LICENSE:\$\{PN\}-boot-confirm = "MIT \| Apache-2\.0"$' "$RECIPE" > /dev/null ||
  fail "the atcd-boot-confirm package does not have the license MIT | Apache-2.0"
search '^LICENSE_FLAGS = "commercial_atcd"$' "$RECIPE" > /dev/null ||
  fail "the atcd recipe has no LICENSE_FLAGS = \"commercial_atcd\"; a product \
gets the closed-source binary without accepting its license"
search '^FILES:\$\{PN\} = "\$\{ATCD_REMOTE_PATH\}"$' "$RECIPE" > /dev/null ||
  fail "the atcd package does not hold exactly the binary, \${ATCD_REMOTE_PATH}"
if search '^FILES:\$\{PN\}-[a-z-]+ .*ATCD_REMOTE_PATH' "$RECIPE" > /dev/null; then
  fail "another package of the atcd recipe holds the binary, so it is not under \
the CLOSED license"
fi
set +e
accepts="$(rg -n -L -e '^[^#]*LICENSE_FLAGS_ACCEPTED' "$LAYER/conf" 2>&1)"
status=$?
set -e
[ "$status" -le 1 ] || fail "rg failed (exit $status) on $LAYER/conf: $accepts"
[ -z "$accepts" ] || fail "the layer configuration sets LICENSE_FLAGS_ACCEPTED, so every \
product accepts the atcd license without a choice: $accepts"

# 3k. No package of the atcd recipe owns ${sysconfdir}/sudoers.d. sudo owns it
#     with mode 0750, and a product layer can own it too. With package_rpm, two
#     owners with different modes stop the rootfs transaction ("file
#     /etc/sudoers.d conflicts between attempted installs"). List the rule file.
if search '^[^#]*[" ]\$\{sysconfdir\}/sudoers\.d(["[:space:]\\]|$)' "$RECIPE" > /dev/null; then
  fail "a FILES list of the atcd recipe names \${sysconfdir}/sudoers.d, so the package \
owns the directory and an RPM image fails on the owner mode. List the rule file"
fi

# 3l. The subordinate ids of atc-hooks survive a read-only-rootfs image. The
#     image feature removes the shadow package after the postinsts ran, and
#     shadow owns /etc/subuid and /etc/subgid. So one script writes the ranges:
#     the postinst runs it at rootfs time, and an enabled unit runs it at each
#     boot. The unit has no condition, so a read-only /etc fails the unit and
#     does not skip it. The recipe names neither file outside a comment: a
#     FILES entry conflicts with shadow at rootfs time, and a write of its own
#     is a second writer that the boot unit does not repeat.
SUBIDS_UNIT="$LAYER/recipes-core/atc/files/atcd-hook-subids.service"
[ -f "$SUBIDS_UNIT" ] || fail "missing $SUBIDS_UNIT; a read-only-rootfs image \
loses the subordinate ids of atc-hooks"
search '^SYSTEMD_SERVICE:\$\{PN\}-service = "([^"]* )?atcd-hook-subids\.service[" ]' "$RECIPE" > /dev/null ||
  fail "atcd-hook-subids.service is not in SYSTEMD_SERVICE:\${PN}-service, so no boot \
writes the subordinate ids that a read-only-rootfs image lost"
search '^WantedBy=multi-user\.target$' "$SUBIDS_UNIT" > /dev/null ||
  fail "atcd-hook-subids.service has no WantedBy=multi-user.target, so enabling it starts nothing"
search '^ExecStart=@LIBEXECDIR@/atcd/atcd-hook-subids$' "$SUBIDS_UNIT" > /dev/null ||
  fail "atcd-hook-subids.service does not run @LIBEXECDIR@/atcd/atcd-hook-subids"
if search '^Condition' "$SUBIDS_UNIT" > /dev/null; then
  fail "atcd-hook-subids.service has a condition, so it can skip with no error \
and leave atc-hooks with no subordinate ids"
fi
# shellcheck disable=SC2016 # bitbake text, not shell expansions
search '^[[:space:]]+sh \$D\$\{libexecdir\}/atcd/atcd-hook-subids "\$D"$' "$RECIPE" > /dev/null ||
  fail "the atcd-service postinst does not run atcd-hook-subids, the script that the boot unit runs"
if search '^[^#]*(\$\{sysconfdir\}|/etc)/sub[ug]id' "$RECIPE" > /dev/null; then
  fail "the atcd recipe names /etc/subuid or /etc/subgid outside a comment. A FILES \
entry conflicts with shadow, and a write of its own is not repeated at boot. Use atcd-hook-subids"
fi

# 3m. The image holds the setuid helpers of the pinned podman bundle, so
#     `atcd ctl setup-rootless --provision` finds them on a read-only rootfs
#     and does not install its own. atcd accepts this tree only:
#       ${ATCD_LIBEXEC}/atc-podman/helpers/<podman digest>/  root:root 0755
#       .../newuidmap and .../newgidmap  root:<ATC_GID> 04750
#     with the bytes of the signed manifest of that bundle, and nothing else
#     under atc-podman/. The tree is never on /var/atc: root must not run a
#     file that a non-root account can write.
# shellcheck disable=SC2016 # bitbake text, not shell expansions
{
  want_helpers='ATCD_PODMAN_HELPERS = "${ATCD_LIBEXEC}/atc-podman/helpers/${ATCD_PODMAN_SHA256}"'
  want_dirs='install -d -m 0755 ${D}${ATCD_LIBEXEC}/atc-podman ${D}${ATCD_LIBEXEC}/atc-podman/helpers ${D}${ATCD_PODMAN_HELPERS}'
  want_files='install -o 0 -g ${ATC_GID} -m 04750 ${B}/podman-helpers/$h ${D}${ATCD_PODMAN_HELPERS}/$h'
  want_pkg='FILES:${PN}-podman-helpers = "${ATCD_LIBEXEC}/atc-podman"'
  re_podman_read='^index_podman=\$\(python3 \$\{WORKDIR\}/atcd-index-digest\.py \$local_dir/index\.json +agency/podman \$\{ATCD_TARGET\}\) \|\|$'
  re_podman_compare='^\[ "\$index_podman" = "sha256:\$\{ATCD_PODMAN_SHA256\}" \] \|\|$'
  re_extract='^python3 \$\{WORKDIR\}/atcd-index-digest\.py \$local_dir/index\.json agency/podman \$\{ATCD_TARGET\} +--extract \$\{B\}/podman\.tar \$\{B\}/podman-helpers bin/newuidmap bin/newgidmap > /dev/null \|\|$'
}
# The recipe with its continuation lines joined and its comments dropped.
recipe_code="$(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$RECIPE" |
  awk '!/^[[:space:]]*(#|$)/ { sub(/^[[:space:]]+/, ""); print }')"
# Each line that names the tree must be one of the four lines above, and each
# of the four must be there. So no other file, directory, mode, group or
# package reaches the tree.
podman_lines="$(grep -E 'atc-podman|ATCD_PODMAN_HELPERS' <<< "$recipe_code" | LC_ALL=C sort -u || true)"
want_lines="$(printf '%s\n' "$want_helpers" "$want_dirs" "$want_files" "$want_pkg" | LC_ALL=C sort -u)"
[ "$podman_lines" = "$want_lines" ] ||
  fail "the atcd recipe does not install the podman helpers exactly as atcd expects: \
\${ATCD_LIBEXEC}/atc-podman/helpers/\${ATCD_PODMAN_SHA256}/ with dirs 0755, \
files root:\${ATC_GID} 04750, and one package that holds only that tree. Lines that \
name the tree: $podman_lines"
install_body="$(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$RECIPE" |
  awk '/^do_install\(\) \{/ { on = 1; next }
    /^\}/ { on = 0 }
    on && !/^[[:space:]]*(#|$)/ { sub(/^[[:space:]]+/, ""); print }')"
for line in "$want_dirs" "$want_files" 'for h in newuidmap newgidmap; do'; do
  grep -qxF -e "$line" <<< "$install_body" ||
    fail "do_install of the atcd recipe does not run: $line"
done
if grep -E '^FILES:' <<< "$recipe_code" | grep -qE "(${WANT_STORE_ROOT}|\\\$\\{localstatedir\\}/atc)([/ \"]|$)"; then
  fail "a FILES list of the atcd recipe names the store root ${WANT_STORE_ROOT}. atc can write \
there, so a package must not put a file under it"
fi
search '^PACKAGES =\+ "([^"]* )?\$\{PN\}-podman-helpers[ "]' "$RECIPE" > /dev/null ||
  fail "the atcd recipe does not list \${PN}-podman-helpers in PACKAGES"
search '^RDEPENDS:\$\{PN\} \+= "([^"]* )?\$\{PN\}-podman-helpers[ "]' "$RECIPE" > /dev/null ||
  fail "\${PN} does not RDEPEND on \${PN}-podman-helpers, so an image with atcd can lack the helpers"
search '^LICENSE:\$\{PN\}-podman-helpers = "[^"]+"$' "$RECIPE" > /dev/null ||
  fail "the \${PN}-podman-helpers package has no license of its own"
# The bundle comes from the release by its digest, and do_fetch checks it.
# unpack=0: do_compile takes two files from it, and nothing else.
search '^ATCD_PODMAN_FILE = "[^"/]*\$\{ATCD_PODMAN_SHA256\}[^"/]*"$' "$RECIPE" > /dev/null ||
  fail "the podman download file name does not hold \${ATCD_PODMAN_SHA256}; two pins would share one file in DL_DIR"
search '^[^#]*https://[^;"]*/\$\{ATCD_PODMAN_SHA256\};downloadfilename=\$\{ATCD_PODMAN_FILE\};sha256sum=\$\{ATCD_PODMAN_SHA256\};unpack=0([ "\\]|$)' "$RECIPE" > /dev/null ||
  fail "the atcd recipe does not fetch the podman bundle in SRC_URI by its address \
\${ATCD_PODMAN_SHA256} with sha256sum=\${ATCD_PODMAN_SHA256} and unpack=0"
# The pin of each target is the agency/podman digest of the pinned index, read
# at its JSON path as atcd reads it.
for pair in x86-64:linux-x86_64-musl aarch64:linux-aarch64-musl; do
  arch="${pair%%:*}" target="${pair#*:}"
  sha="$(search_optional "^ATCD_PODMAN_SHA256:${arch} = \"[0-9a-f]{64}\"$" "$RECIPE" | sed -n 's/.*"\(.*\)".*/\1/p')"
  [ -n "$sha" ] || fail "the atcd recipe does not pin ATCD_PODMAN_SHA256:${arch} to a 64-hex sha256"
  index_podman="$(python3 "$DIGEST_HELPER" "$index" agency/podman "$target")" || index_podman=""
  [ "$index_podman" = "sha256:$sha" ] ||
    fail "ATCD_PODMAN_SHA256:${arch} is not the digest of agency/podman ${target} in the index in atcd-release/"
done
search "^[^#]*d\\.setVar\\('ATCD_PODMAN_SHA256:' \\+ override, digest\\)" "$RECIPE" > /dev/null ||
  fail "the follow mode does not set ATCD_PODMAN_SHA256 from the index, so a followed release keeps the pinned bundle"
# do_compile checks the pin against the verified index, then takes the two
# helpers with the manifest check. Each step stops the build with bbfatal.
compile_checks index_podman "$re_podman_read" "$re_podman_compare" ||
  fail "do_compile does not check ATCD_PODMAN_SHA256 against the agency/podman entry of the verified index"
extracted=no
for i in "${!compile_lines[@]}"; do
  if [[ ${compile_lines[i]} =~ $re_extract ]] && [[ ${compile_lines[i + 1]:-} == "bbfatal "* ]]; then
    extracted=yes
  fi
done
[ "$extracted" = yes ] ||
  fail "do_compile does not take newuidmap and newgidmap from the bundle with the check \
against the signed manifest, or a failed check does not stop the build"

# 3f. No `sudo` group in EXTRA_USERS_PARAMS. That group is a Debian convention;
#     Yocto's sudo package does not create it, so `useradd -G atc,sudo` fails on
#     an unknown group and the deploy account never exists, and every
#     push depends on it. Sudo rights come from the sudoers drop-in, granted by
#     username, so the group buys nothing even where it happens to exist.
if search 'useradd .*-G [^ ]*\bsudo\b' "$IMAGE" > /dev/null; then
  fail "atc-image.bb puts the deploy user in a 'sudo' group. Yocto does not \
create one, so useradd fails and the account is never made; the sudoers drop-in \
already grants sudo by username"
fi

# 4. The recipe must keep an architecture assertion. Without it a
#    wrong-architecture ELF installs and the image still builds green.
search 'readelf -h' "$RECIPE" > /dev/null ||
  fail "the atcd recipe lost its readelf architecture assertion"
for machine in qemux86-64 qemuarm64 tegra234; do
  search "ATCD_EXPECTED_ELF_MACHINE:${machine}" "$RECIPE" > /dev/null ||
    fail "no expected ELF machine for $machine; a wrong-arch binary would install silently"
done

# 5. LAYERSERIES_COMPAT must name a series. "The current LTS" is not a pin.
search '^LAYERSERIES_COMPAT_atc = "[a-z]+"' "$LAYER_CONF" > /dev/null ||
  fail "layer.conf must pin LAYERSERIES_COMPAT_atc to a named series"

# 6. Every layer pin is `name url branch commit [machine-override]`, and the
#    commit is 40 hex characters. A branch or a short hash moves under a build,
#    so two builds of one tree would differ with nothing in the tree to say why.
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    '' | '#'*) continue ;;
  esac
  read -r -a fields <<< "$line"
  [ "${#fields[@]}" -eq 4 ] || [ "${#fields[@]}" -eq 5 ] ||
    fail "layers.pin line '$line' is not 'name url branch commit [machine-override]'"
  [[ "${fields[3]}" =~ ^[0-9a-f]{40}$ ]] ||
    fail "layers.pin pins ${fields[0]} to '${fields[3]}', which is not 40 hex characters"
  if [ "${#fields[@]}" -eq 5 ]; then
    [[ "${fields[4]}" =~ ^[a-z0-9][a-z0-9-]*$ ]] ||
      fail "layers.pin gives ${fields[0]} the machine override '${fields[4]}', \
which is not lowercase letters, digits and '-'"
  fi
done < "$PIN_FILE"
search '^meta-rauc [^ ]+ [^ ]+ [0-9a-f]{40}$' "$PIN_FILE" > /dev/null ||
  fail "layers.pin does not pin meta-rauc for every build, and LAYERDEPENDS_atc needs it"

# 6b. meta-tegra is pinned for the tegra234 builds ONLY. A pin without the
#     override puts meta-tegra into the qemu builds, and its bbappends then
#     change their recipe set.
search '^meta-tegra [^ ]+ [^ ]+ [0-9a-f]{40} tegra234$' "$PIN_FILE" > /dev/null ||
  fail "layers.pin does not pin meta-tegra with the tegra234 override; a qemu \
build would then parse meta-tegra"

# 7. The layer depends on meta-rauc, so a build without it fails at parse time
#    and names the missing layer.
search '^LAYERDEPENDS_atc = ".*\brauc\b' "$LAYER_CONF" > /dev/null ||
  fail "layer.conf does not list rauc in LAYERDEPENDS_atc"

# 7b. meta-tegra is optional. LAYERDEPENDS would make every qemu build fail
#     without it, so it is named in LAYERRECOMMENDS only.
if search '^LAYERDEPENDS_atc = ".*\btegra\b' "$LAYER_CONF" > /dev/null; then
  fail "layer.conf lists tegra in LAYERDEPENDS_atc; a qemu build would then need meta-tegra"
fi
search '^LAYERRECOMMENDS_atc = ".*\btegra\b' "$LAYER_CONF" > /dev/null ||
  fail "layer.conf does not list tegra in LAYERRECOMMENDS_atc"

# 8. No key material in the layer. The test keys live on the builder's /cache,
#    and the production PKI is an open question. A key committed here is a key
#    every clone of the repository can sign with. `find -L` so the check also
#    sees through a layer of symbolic links.
keys="$(find -L "$LAYER" -type f \( -name '*.pem' -o -name '*.key' -o -name '*.crt' \) -print)"
[ -z "$keys" ] || fail "key material in the layer: $keys"

# 9. No `name;` entry in a *_COMMAND list. bitbake reads each word of the list
#    as a variable to hash, so `atc_install_os_version;` names an empty
#    variable and the real function drops out of the task signature. Then an
#    edit to the function, or a new ATC_OS_VERSION, reuses the old image from
#    the stamps. Measured: four bundles built with four versions all carried one
#    slot image, whose /etc/atc-os-version named the first. Scarthgap separates
#    the names with spaces, as poky's own entries do.
#
#    Parsed, not grepped: each *_COMMAND assignment (=, +=, ?=, :append,
#    :prepend) is joined across its `\` continuation lines, and its quoted value
#    must hold no ';'. A `fi;` in a shell function is not a list, and passes.
# shellcheck disable=SC2016  # the $ fields belong to awk
semis="$(find -L "$LAYER" -type f \( -name '*.bb' -o -name '*.inc' -o -name '*.bbappend' \
  -o -name '*.bbclass' -o -name '*.conf' \) -print0 | xargs -0 -r awk '
  FNR == 1 { inside = 0 }
  !inside && /^[ \t]*[A-Z_]+_COMMANDS?(:[A-Za-z0-9_-]+)*[ \t]*(\+|\?\??|:|\.)?=[+.]?[ \t]*["\047]/ {
    inside = 1; value = ""; start = FILENAME ":" FNR
  }
  inside {
    line = $0
    cont = sub(/\\[ \t]*$/, "", line)
    value = value " " line
    if (!cont) {
      v = value
      sub(/^[^"\047]*["\047]/, "", v)
      sub(/["\047][^"\047]*$/, "", v)
      if (index(v, ";")) print start ": " v
      inside = 0
    }
  }
')"
[ -z "$semis" ] || fail "a *_COMMAND list entry ends in ';', which drops it from the task hash: $semis"

# 10. atc-tegra.inc holds the Tegra image settings, and atc-image.bb requires
#     it, so every image of the layer reads it, the qemu images included. Each
#     line must therefore carry the `:tegra234` override. A plain line would
#     change a qemu image, and `:atc-slot-nvbootctrl` never applies here,
#     because atc-image.bb does not inherit atc-slot-backend. Lines are joined
#     across their `\` continuations first, so a continuation cannot hide a
#     plain assignment.
search '^require recipes-core/images/atc-tegra\.inc$' "$IMAGE" > /dev/null ||
  fail "atc-image.bb does not require atc-tegra.inc, so a Tegra image gets no tegraflash archive"
plain="$(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$TEGRA_INC" |
  awk '/^[ \t]*(#|$)/ { next }
    $1 !~ /^[A-Za-z0-9_]+(:[A-Za-z0-9_-]+)*:tegra234(:[A-Za-z0-9_-]+)*$/ { print }')"
[ -z "$plain" ] || fail "atc-tegra.inc has a line without the :tegra234 override, which \
reaches the qemu images or never applies: $plain"

# 11. Every bbappend outside dynamic-layers/ is on this list. Each one appends
#     an oe-core or meta-rauc recipe, which every build has. A bbappend for a
#     meta-tegra recipe lives under dynamic-layers/tegra/, which BBFILES_DYNAMIC
#     adds only when the `tegra` collection is in the build. In the plain
#     BBFILES it would be an append with no recipe in a qemu build, and the
#     qemu parse fails. A list and not a name pattern: meta-tegra's recipe
#     names (edk2-firmware-tegra, linux-jammy-nvidia-tegra, cuda-toolkit) have
#     no common prefix. Add a line here only for a recipe that every build has.
ALLOWED_APPENDS="recipes-bsp/grub/grub-efi_%.bbappend
recipes-core/rauc/nativesdk-rauc_%.bbappend
recipes-core/rauc/rauc-conf.bbappend
recipes-core/rauc/rauc-native_%.bbappend
recipes-core/rauc/rauc_%.bbappend
recipes-kernel/linux/linux-yocto_%.bbappend"
appends="$(cd "$LAYER" && find -L . -path ./dynamic-layers -prune -o -type f -name '*.bbappend' -print |
  sed 's|^\./||' | LC_ALL=C sort)"
stray="$(LC_ALL=C comm -23 <(printf '%s\n' "$appends") \
  <(printf '%s\n' "$ALLOWED_APPENDS" | LC_ALL=C sort) | sed '/^$/d')"
[ -z "$stray" ] || fail "a bbappend outside dynamic-layers/ that is not on the list in \
check 11. An append for a meta-tegra recipe breaks the qemu parse; put it under \
dynamic-layers/tegra/: $stray"
if [ -d "$LAYER/dynamic-layers/tegra" ]; then
  search '^BBFILES_DYNAMIC \+= "tegra:\$\{LAYERDIR\}/dynamic-layers/tegra/' "$LAYER_CONF" > /dev/null ||
    fail "layer.conf has no BBFILES_DYNAMIC entry for dynamic-layers/tegra/, so its appends never apply"
fi

# 12. A file that keys a line on an atc-slot-* override inherits
#     atc-slot-backend. The class is what defines the override, and it also
#     makes the recipe's package machine-specific. Without it, the line never
#     applies, and a package whose content differs by backend is shared between
#     two machines of one tune. A .inc qualifies when it inherits the class
#     itself. Comment lines do not count.
set +e
seam_users="$(rg -l -L -g '*.bb' -g '*.bbappend' -g '*.inc' -e '^[^#]*:atc-slot-' "$LAYER" 2>&1)"
status=$?
set -e
[ "$status" -le 1 ] || fail "rg failed (exit $status) on $LAYER: $seam_users"
for f in $seam_users; do
  search '^inherit (.* )?atc-slot-backend( .*)?$' "$f" > /dev/null ||
    fail "${f#"$LAYER"/} keys a line on an atc-slot-* override but does not inherit atc-slot-backend. \
The override never applies there, and its package is not machine-specific"
done
search '^PACKAGE_ARCH = "\$\{MACHINE_ARCH\}"$' "$LAYER/classes/atc-slot-backend.bbclass" > /dev/null ||
  fail "atc-slot-backend.bbclass does not set PACKAGE_ARCH to MACHINE_ARCH, so a package \
that differs by backend is shared between two machines of one tune"

# 13. Every recipe under recipes-test/ requires atc-test-recipe.inc, and that
#     file skips the recipe unless ATC_TEST_RECIPES is "1". The fault bundles
#     are signed with the build's RAUC_KEY_FILE and carry its compatible string,
#     and BBFILES matches recipes-test/. Without the skip, a product build dir
#     (`bitbake world`) makes bundles that RAUC accepts and that do not boot.
TEST_DIR="$LAYER/recipes-test"
TEST_INC="$TEST_DIR/atc-test-recipe.inc"
if [ -d "$TEST_DIR" ]; then
  [ -f "$TEST_INC" ] || fail "recipes-test/ has no atc-test-recipe.inc, so its fault recipes build in every build dir"
  search "^[^#]*d\.getVar\('ATC_TEST_RECIPES'\) != '1':\$" "$TEST_INC" > /dev/null ||
    fail "atc-test-recipe.inc does not test ATC_TEST_RECIPES against '1'"
  search '^[^#]*raise bb\.parse\.SkipRecipe\(' "$TEST_INC" > /dev/null ||
    fail "atc-test-recipe.inc does not raise SkipRecipe, so the fault recipes build without the opt-in"
  while IFS= read -r -d '' f; do
    search '^require recipes-test/atc-test-recipe\.inc$' "$f" > /dev/null ||
      fail "${f#"$LAYER"/} does not require recipes-test/atc-test-recipe.inc, so it builds without ATC_TEST_RECIPES"
  done < <(find -L "$TEST_DIR" -type f \( -name '*.bb' -o -name '*.bbappend' \) -print0)
fi

# 14. The openssh recipe under recipes-connectivity/openssh/ skips itself
#     without the atc distro feature, and the image's sshd offers ML-KEM first.
#     The layer's priority is higher than oe-core's, so without the skip, adding
#     the layer replaces poky's openssh in every build. atc-kex.conf sets the
#     key exchange order, and the recipe installs it into sshd_config.d/.
SSH_DIR="$LAYER/recipes-connectivity/openssh"
if [ -d "$SSH_DIR" ]; then
  KEX_CONF="$SSH_DIR/openssh/atc-kex.conf"
  [ -f "$KEX_CONF" ] || fail "recipes-connectivity/openssh/ has no openssh/atc-kex.conf, so sshd keeps its default key exchange order"
  search '^KexAlgorithms mlkem768x25519-sha256,' "$KEX_CONF" > /dev/null ||
    fail "atc-kex.conf does not put mlkem768x25519-sha256 first in KexAlgorithms"
  while IFS= read -r -d '' f; do
    search "^[^#]*bb\.utils\.contains\('DISTRO_FEATURES', 'atc', True, False, d\)" "$f" > /dev/null ||
      fail "${f#"$LAYER"/} does not test the atc distro feature, so it replaces poky's openssh in every build"
    search '^[^#]*raise bb\.parse\.SkipRecipe\(' "$f" > /dev/null ||
      fail "${f#"$LAYER"/} does not raise SkipRecipe, so it replaces poky's openssh in every build"
    search '^[^#]*install .*atc-kex\.conf \$\{D\}\$\{sysconfdir\}/ssh/sshd_config\.d/atc-kex\.conf$' "$f" > /dev/null ||
      fail "${f#"$LAYER"/} does not install atc-kex.conf into sshd_config.d/"
  done < <(find -L "$SSH_DIR" -maxdepth 1 -type f -name 'openssh_*.bb' -print0)
fi

echo "check-meta-atc-recipe: OK"
