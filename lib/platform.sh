#!/usr/bin/env bash
# Platform detection and package install hints.

_cec_read_os_release_field() {
  local field="$1"
  local os_release="${STEAMOS_CEC_OS_RELEASE:-/etc/os-release}"
  [[ -r "$os_release" ]] || return 0
  (
    # shellcheck disable=SC1090
    . "$os_release" 2>/dev/null || true
    printf '%s\n' "${!field:-}"
  )
}

cec_platform_id() {
  local id
  id="$(_cec_read_os_release_field ID)"
  id="${id,,}"
  printf '%s\n' "${id:-unknown}"
}

cec_platform_id_like() {
  local id_like
  id_like="$(_cec_read_os_release_field ID_LIKE)"
  printf '%s\n' "${id_like,,}"
}

# SteamOS also sets ID_LIKE=arch, so never infer "not SteamOS" from ID_LIKE.
cec_is_steamos() {
  [[ "$(cec_platform_id)" == "steamos" ]]
}

cec_v4l_utils_install_hint() {
  local id id_like ostree_version tokens
  id="$(cec_platform_id)"
  if [[ "$id" == "steamos" ]]; then
    return 1
  fi

  ostree_version="$(_cec_read_os_release_field OSTREE_VERSION)"
  case "$id" in
    bazzite|bazzite-*|silverblue|kinoite|aurora|bluefin)
      printf 'rpm-ostree install v4l-utils\n'
      return 0
      ;;
  esac
  if [[ -n "$ostree_version" ]]; then
    printf 'rpm-ostree install v4l-utils\n'
    return 0
  fi
  if [[ -z "${STEAMOS_CEC_OS_RELEASE:-}" ]] && command -v rpm-ostree >/dev/null 2>&1; then
    printf 'rpm-ostree install v4l-utils\n'
    return 0
  fi

  id_like="$(cec_platform_id_like)"
  tokens=" $id $id_like "
  case "$tokens" in
    *" arch "*|*" archlinux "*|*" cachyos "*|*" manjaro "*|*" endeavouros "*)
      printf 'pacman -S v4l-utils\n'
      return 0
      ;;
    *" fedora "*|*" rhel "*|*" centos "*|*" rocky "*|*" alma "*)
      printf 'dnf install v4l-utils\n'
      return 0
      ;;
    *" debian "*|*" ubuntu "*)
      printf 'apt install v4l-utils\n'
      return 0
      ;;
  esac
  return 1
}

cec_optional_user_service_available() {
  systemctl --user cat "$1" >/dev/null 2>&1
}
