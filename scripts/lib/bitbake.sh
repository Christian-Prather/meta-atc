# shellcheck shell=bash
#
# scripts/lib/bitbake.sh
#
# The bitbake query of the build drivers. qemu-rauc-proof.sh,
# qemu-rauc-faults.sh and tegra-build.sh source it. The caller defines die().

# The value of a variable, from bitbake-getvar: of a recipe, or of the global
# configuration when the recipe is "". When bitbake starts or reconnects to its
# server, it writes NOTE lines to stdout before the value. The value is the
# last line that bitbake-getvar writes, so keep only that line. Each variable
# that the drivers read has a one-line value. A failed query returns bitbake's
# exit status, under the callers' pipefail.
bb_recipe_value() {
  local recipe=()
  [ -z "$1" ] || recipe=(-r "$1")
  bitbake-getvar --value "${recipe[@]}" "$2" | tail -n 1
}

bitbake_self_test() {
  local tmp="$1"
  # A stub bitbake-getvar that writes the NOTE lines of a server reconnect
  # before the value, as a real one does. The value is its arguments.
  mkdir -p "$tmp/bb-bin"
  # shellcheck disable=SC2016 # the stub expands these, not this shell
  printf '%s\n' '#!/bin/sh' 'echo "NOTE: Reconnecting to bitbake server..."' \
    'echo "NOTE: Retrying server connection (#1)... (01:57:53.726020)"' \
    'echo "$*"' '[ -z "$BB_STUB_FAIL" ]' > "$tmp/bb-bin/bitbake-getvar"
  chmod +x "$tmp/bb-bin/bitbake-getvar"
  [ "$(PATH="$tmp/bb-bin:$PATH" bb_recipe_value atc-image-ab DEPLOY_DIR_IMAGE)" = \
    "--value -r atc-image-ab DEPLOY_DIR_IMAGE" ] ||
    die "self-test: bb_recipe_value kept the bitbake NOTE lines of a recipe query"
  [ "$(PATH="$tmp/bb-bin:$PATH" bb_recipe_value "" MACHINE)" = "--value MACHINE" ] ||
    die "self-test: bb_recipe_value kept the bitbake NOTE lines of a global query"
  (PATH="$tmp/bb-bin:$PATH" BB_STUB_FAIL=1 bb_recipe_value "" MACHINE) > /dev/null 2>&1 &&
    die "self-test: a failed bitbake-getvar passed"
  return 0
}
