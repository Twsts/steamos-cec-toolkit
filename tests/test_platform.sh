#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURES="$ROOT/tests/fixtures/os-release"
# shellcheck source=lib/platform.sh
source "$ROOT/lib/platform.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local expected="$1" actual="$2" label="$3"
  if [[ "$expected" != "$actual" ]]; then
    fail "$label: expected '$expected', got '$actual'"
  fi
}

assert_true() {
  local label="$1"
  shift
  if ! "$@"; then
    fail "$label: expected success"
  fi
}

assert_false() {
  local label="$1"
  shift
  if "$@"; then
    fail "$label: expected failure"
  fi
}

# steamos (must stay SteamOS even though ID_LIKE=arch)
export STEAMOS_CEC_OS_RELEASE="$FIXTURES/steamos"
assert_eq "steamos" "$(cec_platform_id)" "steamos id"
assert_eq "arch" "$(cec_platform_id_like)" "steamos id_like"
assert_true "steamos is_steamos" cec_is_steamos
assert_false "steamos has no v4l-utils hint" cec_v4l_utils_install_hint

# cachyos
export STEAMOS_CEC_OS_RELEASE="$FIXTURES/cachyos"
assert_eq "cachyos" "$(cec_platform_id)" "cachyos id"
assert_false "cachyos is_steamos" cec_is_steamos
assert_eq "pacman -S v4l-utils" "$(cec_v4l_utils_install_hint)" "cachyos hint"

# arch
export STEAMOS_CEC_OS_RELEASE="$FIXTURES/arch"
assert_eq "arch" "$(cec_platform_id)" "arch id"
assert_false "arch is_steamos" cec_is_steamos
assert_eq "pacman -S v4l-utils" "$(cec_v4l_utils_install_hint)" "arch hint"

# bazzite (ID_LIKE=fedora + OSTREE_VERSION)
export STEAMOS_CEC_OS_RELEASE="$FIXTURES/bazzite"
assert_eq "bazzite" "$(cec_platform_id)" "bazzite id"
assert_false "bazzite is_steamos" cec_is_steamos
assert_eq "rpm-ostree install v4l-utils" "$(cec_v4l_utils_install_hint)" "bazzite hint"

# fedora
export STEAMOS_CEC_OS_RELEASE="$FIXTURES/fedora"
assert_eq "fedora" "$(cec_platform_id)" "fedora id"
assert_false "fedora is_steamos" cec_is_steamos
assert_eq "dnf install v4l-utils" "$(cec_v4l_utils_install_hint)" "fedora hint"

# ubuntu (ID_LIKE=debian)
export STEAMOS_CEC_OS_RELEASE="$FIXTURES/ubuntu"
assert_eq "ubuntu" "$(cec_platform_id)" "ubuntu id"
assert_false "ubuntu is_steamos" cec_is_steamos
assert_eq "apt install v4l-utils" "$(cec_v4l_utils_install_hint)" "ubuntu hint"

# missing os-release takes generic path with no hint
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
export STEAMOS_CEC_OS_RELEASE="$tmp_dir/does-not-exist"
assert_eq "unknown" "$(cec_platform_id)" "missing id"
assert_false "missing is_steamos" cec_is_steamos
assert_false "missing has no hint" cec_v4l_utils_install_hint

# unknown distro takes generic path with no hint
printf 'ID=void\nPRETTY_NAME="Void Linux"\n' > "$tmp_dir/void"
export STEAMOS_CEC_OS_RELEASE="$tmp_dir/void"
assert_eq "void" "$(cec_platform_id)" "void id"
assert_false "void is_steamos" cec_is_steamos
assert_false "void has no hint" cec_v4l_utils_install_hint

echo "platform tests passed"
