#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURES="$ROOT/tests/fixtures"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local haystack="$1" needle="$2" label="$3"
  if ! grep -Fq -- "$needle" <<< "$haystack"; then
    fail "$label: expected output to contain '$needle'"
  fi
}

assert_not_contains() {
  local haystack="$1" needle="$2" label="$3"
  if grep -Fq -- "$needle" <<< "$haystack"; then
    fail "$label: expected output not to contain '$needle'"
  fi
}

assert_file_exists() {
  local path="$1" label="$2"
  [[ -e "$path" ]] || fail "$label: missing $path"
}

assert_file_missing() {
  local path="$1" label="$2"
  [[ ! -e "$path" ]] || fail "$label: unexpected $path"
}

create_stubs() {
  local bin_dir="$1"
  mkdir -p "$bin_dir"

  cat > "$bin_dir/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
while [[ $# -gt 0 && "$1" == -* ]]; do
  shift
done
if [[ $# -eq 0 ]]; then
  exit 0
fi
cmd="$1"
shift
args=()
for arg in "$@"; do
  case "$arg" in
    /etc/*|/etc|/var/lib/*|/var/lib)
      args+=("${SANDBOX_ROOT}${arg}")
      ;;
    *)
      args+=("$arg")
      ;;
  esac
done
case "$cmd" in
  /var/lib/steamos-cec-toolkit/*)
    printf 'sudo %s %s\n' "$cmd" "$*" >> "$SANDBOX_LOG"
    exit 0
    ;;
  install|sed|rm|cp|chmod|chown|mkdir|ln)
    printf 'sudo %s %s\n' "$cmd" "${args[*]:-}" >> "$SANDBOX_LOG"
    exec "$cmd" "${args[@]}"
    ;;
  systemctl|udevadm)
    printf 'sudo %s %s\n' "$cmd" "$*" >> "$SANDBOX_LOG"
    exec "$cmd" "$@"
    ;;
  *)
    printf 'sudo-other %s %s\n' "$cmd" "$*" >> "$SANDBOX_LOG"
    exit 0
    ;;
esac
EOF

  cat > "$bin_dir/id" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -u) echo "${STUB_UID:-1000}" ;;
  -un) echo "${STUB_USER:-deck}" ;;
  -gn) echo "${STUB_GROUP:-${STUB_USER:-deck}}" ;;
  *) echo "uid=${STUB_UID:-1000}(${STUB_USER:-deck}) gid=${STUB_UID:-1000}(${STUB_GROUP:-${STUB_USER:-deck}})" ;;
esac
EOF

  cat > "$bin_dir/getent" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "passwd" && "${2:-}" == "${STUB_USER:-deck}" ]]; then
  echo "${STUB_USER:-deck}:x:${STUB_UID:-1000}:${STUB_UID:-1000}:Test:${STUB_HOME:-/home/${STUB_USER:-deck}}:/bin/bash"
  exit 0
fi
exit 2
EOF

  cat > "$bin_dir/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$SANDBOX_LOG"
if [[ "${1:-}" == "--user" && "${2:-}" == "cat" ]]; then
  case "${3:-}" in
    cecd.service) exit "${STUB_HAS_CECD:-1}" ;;
    gamescope-session.target) exit "${STUB_HAS_GAMESCOPE_TARGET:-1}" ;;
    cec-audio-control.socket) exit "${STUB_HAS_STEAMOS_SOCKET:-1}" ;;
  esac
fi
exit 0
EOF

  cat > "$bin_dir/busctl" <<'EOF'
#!/usr/bin/env bash
printf 'busctl %s\n' "$*" >> "$SANDBOX_LOG"
if [[ "${1:-}" == "--user" && "${2:-}" == "status" && "${3:-}" == "com.steampowered.CecDaemon1" ]]; then
  exit "${STUB_HAS_CECD:-1}"
fi
exit 0
EOF

  cat > "$bin_dir/udevadm" <<'EOF'
#!/usr/bin/env bash
printf 'udevadm %s\n' "$*" >> "$SANDBOX_LOG"
exit 0
EOF

  cat > "$bin_dir/cec-ctl" <<'EOF'
#!/usr/bin/env bash
printf 'cec-ctl %s\n' "$*" >> "$SANDBOX_LOG"
if [[ " $* " == *" -l "* ]]; then
  echo "4"
elif [[ " $* " == *" --physical-address "* ]]; then
  echo "1.0.0.0"
fi
exit 0
EOF

  cat > "$bin_dir/varlinkctl" <<'EOF'
#!/usr/bin/env bash
echo '{}'
EOF

  cat > "$bin_dir/pw-dump" <<'EOF'
#!/usr/bin/env bash
echo '[]'
EOF

  cat > "$bin_dir/setfacl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

  cat > "$bin_dir/runuser" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--" ]]; then
    shift
    break
  fi
  shift
done
if [[ "${1:-}" == "env" ]]; then
  shift
  while [[ $# -gt 0 && "$1" == *=* ]]; do
    shift
  done
fi
exec "$@"
EOF

  chmod +x "$bin_dir"/*
}

manifest_for_sandbox() {
  local home_dir="$1" root_dir="$2"
  {
    (cd "$home_dir" && find . -type f -o -type l | sed 's|^\./|$HOME/|')
    (cd "$root_dir" && find . -type f -o -type l | sed 's|^\./|/|')
  } | LC_ALL=C sort
}

# Build a minimal system PATH so tests can selectively omit optional commands.
base_path_without_optional() {
  local target="$1"
  mkdir -p "$target"
  local cmd real
  for cmd in bash sh env dirname basename install mkdir mktemp rm cp mv ln chmod chown cat sed grep awk cut tr sort find id tee printf stat date sleep seq; do
    if real="$(command -v "$cmd" 2>/dev/null || true)" && [[ -n "$real" ]]; then
      ln -sf "$real" "$target/$cmd"
    fi
  done
}

# 1. SteamOS sandbox install + manifest comparison + WirePlumber byte equality + uninstall
steamos_dir="$TMP/steamos"
mkdir -p "$steamos_dir/root/etc/sudoers.d" "$steamos_dir/root/var/lib" "$steamos_dir/home"
create_stubs "$steamos_dir/bin"
: > "$steamos_dir/calls.log"

steamos_out="$(
  SANDBOX_ROOT="$steamos_dir/root" \
  SANDBOX_LOG="$steamos_dir/calls.log" \
  STUB_UID=1000 \
  STUB_USER=deck \
  STUB_GROUP=deck \
  STUB_HOME="$steamos_dir/home" \
  STUB_HAS_CECD=0 \
  STEAMOS_CEC_OS_RELEASE="$FIXTURES/os-release/steamos" \
  STEAMOS_CEC_CONFIG="$steamos_dir/root/etc/steamos-cec-toolkit.conf" \
  HOME="$steamos_dir/home" \
  PATH="$steamos_dir/bin:$PATH" \
  bash "$ROOT/install.sh"
)"

assert_contains "$steamos_out" "unix:/run/user/1000/cec-audio-control/org.pipewire.ExternalVolume" "steamos quick check"

expected_manifest="$steamos_dir/expected-manifest.txt"
{
  cat "$FIXTURES/upstream-steamos-manifest.txt"
  echo '$HOME/.local/share/steamos-cec-toolkit/steamos_cec_monitor.py'
} | LC_ALL=C sort > "$expected_manifest"

actual_manifest="$steamos_dir/actual-manifest.txt"
manifest_for_sandbox "$steamos_dir/home" "$steamos_dir/root" > "$actual_manifest"
diff -u "$expected_manifest" "$actual_manifest" || fail "SteamOS installed file set diverged from expected manifest"

cmp -s \
  "$FIXTURES/upstream-steamos-wireplumber-uid1000.conf" \
  "$steamos_dir/home/.config/wireplumber/wireplumber.conf.d/99-steamos-cec-external-volume.conf" \
  || fail "SteamOS uid 1000 WirePlumber config is not byte-identical to upstream"

steamos_calls="$(cat "$steamos_dir/calls.log")"
assert_contains "$steamos_calls" "systemctl --user stop cec-audio-control.service" "steamos stop service"
assert_contains "$steamos_calls" "systemctl --user start cec-audio-control.socket" "steamos start socket"
assert_not_contains "$steamos_calls" "steamos-cec-adapter-config" "steamos must not touch adapter-config"

SANDBOX_ROOT="$steamos_dir/root" \
SANDBOX_LOG="$steamos_dir/calls.log" \
STUB_UID=1000 \
STUB_USER=deck \
STUB_HOME="$steamos_dir/home" \
STEAMOS_CEC_OS_RELEASE="$FIXTURES/os-release/steamos" \
STEAMOS_CEC_CONFIG="$steamos_dir/root/etc/steamos-cec-toolkit.conf" \
HOME="$steamos_dir/home" \
PATH="$steamos_dir/bin:$PATH" \
bash "$ROOT/uninstall.sh" >/dev/null

assert_file_exists "$steamos_dir/root/etc/steamos-cec-toolkit.conf" "steamos uninstall keeps config"
assert_file_missing "$steamos_dir/root/etc/atomic-update.conf.d/steamos-cec-toolkit.conf" "steamos uninstall removes atomic-update"
assert_file_missing "$steamos_dir/home/.config/systemd/user/cec-audio-control.service.d/override.conf" "steamos uninstall removes override"
assert_file_missing "$steamos_dir/home/.local/share/steamos-cec-toolkit/steamos_cec_monitor.py" "steamos uninstall removes monitor module"

SANDBOX_ROOT="$steamos_dir/root" \
SANDBOX_LOG="$steamos_dir/calls.log" \
STUB_UID=1000 \
STUB_USER=deck \
STUB_HOME="$steamos_dir/home" \
STEAMOS_CEC_OS_RELEASE="$FIXTURES/os-release/steamos" \
STEAMOS_CEC_CONFIG="$steamos_dir/root/etc/steamos-cec-toolkit.conf" \
HOME="$steamos_dir/home" \
PATH="$steamos_dir/bin:$PATH" \
bash "$ROOT/uninstall.sh" --remove-config >/dev/null
assert_file_missing "$steamos_dir/root/etc/steamos-cec-toolkit.conf" "steamos uninstall --remove-config"

# 2. Missing cec-ctl fails with per-distro v4l-utils install hints
base_bin="$TMP/base-bin"
base_path_without_optional "$base_bin"
min_stub="$TMP/min-stub"
create_stubs "$min_stub"
rm -f "$min_stub/cec-ctl"
# Provide python3 stub or symlink in base_bin for install.sh
ln -sf "$(command -v python3)" "$base_bin/python3"

check_missing_cec_ctl() {
  local fixture="$1" expected_hint="$2"
  local case_dir="$TMP/missing-cec-$fixture"
  mkdir -p "$case_dir/home" "$case_dir/root/etc/sudoers.d"
  : > "$case_dir/calls.log"
  local output rc=0
  set +e
  output="$(
    SANDBOX_ROOT="$case_dir/root" \
    SANDBOX_LOG="$case_dir/calls.log" \
    STUB_UID=1042 \
    STUB_USER=gamer \
    STUB_HOME="$case_dir/home" \
    STEAMOS_CEC_OS_RELEASE="$FIXTURES/os-release/$fixture" \
    STEAMOS_CEC_CONFIG="$case_dir/root/etc/steamos-cec-toolkit.conf" \
    HOME="$case_dir/home" \
    PATH="$min_stub:$base_bin" \
    bash "$ROOT/install.sh" 2>&1
  )"
  rc=$?
  set -e
  [[ "$rc" -ne 0 ]] || fail "missing cec-ctl on $fixture should fail"
  assert_contains "$output" "$expected_hint" "missing cec-ctl hint for $fixture"
}

check_missing_cec_ctl fedora "dnf install v4l-utils"
check_missing_cec_ctl ubuntu "apt install v4l-utils"
check_missing_cec_ctl cachyos "pacman -S v4l-utils"
check_missing_cec_ctl bazzite "rpm-ostree install v4l-utils"

# 3. Generic sandbox (non-/home path, uid 1042, missing optional tools)
gen_dir="$TMP/generic"
gen_home="$gen_dir/srv/users/gamer"
mkdir -p "$gen_dir/root/etc/sudoers.d" "$gen_dir/root/var/lib" "$gen_home"
create_stubs "$gen_dir/bin"
rm -f "$gen_dir/bin/setfacl" "$gen_dir/bin/varlinkctl"
real_python3="$(command -v python3)"
cat > "$gen_dir/bin/python3" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "-c" && "\${2:-}" == "import dbus_next" ]]; then
  exit 1
fi
exec "$real_python3" "\$@"
EOF
chmod +x "$gen_dir/bin/python3"
ln -sf "$real_python3" "$base_bin/python3"
: > "$gen_dir/calls.log"

gen_out="$(
  SANDBOX_ROOT="$gen_dir/root" \
  SANDBOX_LOG="$gen_dir/calls.log" \
  STUB_UID=1042 \
  STUB_USER=gamer \
  STUB_GROUP=players \
  STUB_HOME="$gen_home" \
  STUB_HAS_CECD=1 \
  STUB_HAS_GAMESCOPE_TARGET=1 \
  STEAMOS_CEC_OS_RELEASE="$FIXTURES/os-release/fedora" \
  STEAMOS_CEC_CONFIG="$gen_dir/root/etc/steamos-cec-toolkit.conf" \
  HOME="$gen_home" \
  PATH="$gen_dir/bin:$base_bin" \
  bash "$ROOT/install.sh" --enable-gamescope-recovery 2>&1
)"

assert_contains "$gen_out" "Skipping SteamOS atomic-update configuration" "generic skips atomic-update"
assert_contains "$gen_out" "warning: varlinkctl is not installed" "generic warns missing varlinkctl"
assert_contains "$gen_out" "warning: setfacl is not installed" "generic warns missing setfacl"
assert_contains "$gen_out" "warning: python module dbus_next is missing" "generic warns missing dbus_next"
assert_contains "$gen_out" "warning: optional cecd.service is unavailable" "generic warns missing cecd"
assert_contains "$gen_out" "warning: gamescope was not detected" "generic warns missing gamescope"
assert_contains "$gen_out" "unix:/run/user/1042/steamos-cec-toolkit/org.pipewire.ExternalVolume" "generic quick check socket"

assert_file_exists "$gen_home/.config/systemd/user/steamos-cec-external-volume.socket" "generic extvol socket"
assert_file_exists "$gen_home/.config/systemd/user/steamos-cec-external-volume.service" "generic extvol service"
assert_file_exists "$gen_home/.local/share/steamos-cec-toolkit/steamos_cec_monitor.py" "generic monitor module"
assert_file_exists "$gen_dir/root/var/lib/steamos-cec-toolkit/steamos-cec-adapter-config" "generic adapter-config helper"
assert_file_exists "$gen_dir/root/etc/systemd/system/steamos-cec-adapter-config.service" "generic adapter-config unit"
assert_file_exists "$gen_dir/root/etc/udev/rules.d/99-steamos-cec-adapter-config.rules" "generic adapter-config udev rule"
assert_file_missing "$gen_home/.config/systemd/user/cec-audio-control.service.d/override.conf" "generic no steamos override"
assert_file_missing "$gen_dir/root/etc/atomic-update.conf.d/steamos-cec-toolkit.conf" "generic no atomic-update"

gen_wp="$(cat "$gen_home/.config/wireplumber/wireplumber.conf.d/99-steamos-cec-external-volume.conf")"
assert_contains "$gen_wp" "unix:/run/user/1042/steamos-cec-toolkit/org.pipewire.ExternalVolume" "generic wp socket path"

gen_calls="$(cat "$gen_dir/calls.log")"
assert_not_contains "$gen_calls" "systemctl --user start steamos-cec-external-volume.service" "generic must not start extvol service directly"
assert_contains "$gen_calls" "systemctl --user start steamos-cec-external-volume.socket" "generic starts extvol socket"
assert_contains "$gen_calls" "systemctl enable steamos-cec-adapter-config.service" "generic enables adapter-config"
assert_not_contains "$gen_calls" "enable --now steamos-cec-gamescope-recovery.service" "generic leaves gamescope recovery disabled without gamescope"

# Plant SteamOS-only sentinel files; generic uninstall must NOT remove them.
mkdir -p "$gen_dir/root/etc/atomic-update.conf.d" "$gen_home/.config/systemd/user/cec-audio-control.service.d"
echo "sentinel" > "$gen_dir/root/etc/atomic-update.conf.d/steamos-cec-toolkit.conf"
echo "sentinel" > "$gen_home/.config/systemd/user/cec-audio-control.service.d/override.conf"

SANDBOX_ROOT="$gen_dir/root" \
SANDBOX_LOG="$gen_dir/calls.log" \
STUB_UID=1042 \
STUB_USER=gamer \
STUB_HOME="$gen_home" \
STEAMOS_CEC_OS_RELEASE="$FIXTURES/os-release/fedora" \
STEAMOS_CEC_CONFIG="$gen_dir/root/etc/steamos-cec-toolkit.conf" \
HOME="$gen_home" \
PATH="$gen_dir/bin:$base_bin" \
bash "$ROOT/uninstall.sh" >/dev/null

assert_file_missing "$gen_home/.config/systemd/user/steamos-cec-external-volume.socket" "generic uninstall removes socket"
assert_file_missing "$gen_home/.config/systemd/user/steamos-cec-external-volume.service" "generic uninstall removes service"
assert_file_missing "$gen_dir/root/etc/systemd/system/steamos-cec-adapter-config.service" "generic uninstall removes adapter unit"
assert_file_missing "$gen_dir/root/etc/udev/rules.d/99-steamos-cec-adapter-config.rules" "generic uninstall removes adapter udev rule"
assert_file_exists "$gen_dir/root/etc/atomic-update.conf.d/steamos-cec-toolkit.conf" "generic uninstall leaves steamos atomic-update"
assert_file_exists "$gen_home/.config/systemd/user/cec-audio-control.service.d/override.conf" "generic uninstall leaves steamos override"

# 4. Pure helper tests for steamos-cec-adapter-config
bash -s -- "$ROOT/bin/steamos-cec-adapter-config" "$TMP" <<'EOF'
set -euo pipefail
script="$1"
tmp="$2"
# shellcheck disable=SC1090
source "$script"

[[ "$(sanitize_osd_name "")" == "Linux" ]] || exit 1
[[ "$(sanitize_osd_name "   ")" == "Linux" ]] || exit 1
[[ "$(sanitize_osd_name "MyVeryLongMediaBoxName")" == "MyVeryLongMedi" ]] || exit 1
[[ "$(sanitize_osd_name $'Bad\nName')" == "BadName" ]] || exit 1

drm_info='Driver Info:
	Driver Name                : drm_dp_cec
	Capabilities               : 0x0000003f
		Logical Addresses
		Transmit
	Physical Address           : 1.0.0.0
	Logical Address            : 4 (Playback Device 1)
	OSD Name                   : '\''Linux'\'''

if adapter_needs_edid "$drm_info"; then
  echo "FAIL: drm_dp_cec info falsely reported as needing EDID" >&2
  exit 1
fi
adapter_already_configured "$drm_info" "Linux" || { echo "FAIL: expected already configured" >&2; exit 1; }
if adapter_already_configured "$drm_info" "Other"; then
  echo "FAIL: wrong OSD matched" >&2
  exit 1
fi

usb_info='Driver Info:
	Driver Name                : pulse8-cec
	Capabilities               : 0x0000013f
		Physical Address
		Logical Addresses
		Transmit
	Physical Address           : f.f.f.f'

adapter_needs_edid "$usb_info" || { echo "FAIL: pulse8 info should need EDID" >&2; exit 1; }

drm="$tmp/drm"
export STEAMOS_CEC_DRM_DIR="$drm"
output() { mkdir -p "$drm/$1"; echo "$2" > "$drm/$1/status"; echo "edid" > "$drm/$1/edid"; }
expect() {
  local want_rc="$1" want="$2" name="$3" got rc=0
  got="$(find_edid_connector "$name" 2>/dev/null)" || rc=$?
  [[ "$rc" == "$want_rc" && "$got" == "$want" ]] || { echo "FAIL: connector '$name': rc=$rc '$got'" >&2; exit 1; }
}
output card0-DP-1 connected      # desktop monitor
output card1-HDMI-A-1 connected  # TV
output card1-eDP-1 connected
expect 0 "$drm/card1-HDMI-A-1" card1-HDMI-A-1
expect 0 "$drm/card1-HDMI-A-1" HDMI-A-1
# Never fall back to the monitor when the TV's output is off, gone, or misnamed.
output card1-HDMI-A-1 disconnected
expect 1 "" card1-HDMI-A-1
expect 1 "" HDMI-A-1
expect 1 "" card0-HDMI-A-1
expect 1 "" HDMI-A-9
# Same name on two GPUs is ambiguous unless the card is given.
output card1-DP-1 connected
expect 2 "" DP-1
expect 0 "$drm/card1-DP-1" card1-DP-1
expect 2 "" ../../etc
expect 2 "" ""
EOF

# adapter-config exits 0 when cecd is running without calling cec-ctl
ac_dir="$TMP/adapter-cecd"
mkdir -p "$ac_dir/bin" "$ac_dir/home"
create_stubs "$ac_dir/bin"
cat > "$ac_dir/bin/pgrep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$ac_dir/bin/pgrep"
: > "$ac_dir/calls.log"
cat > "$ac_dir/conf" <<'EOF'
STEAMOS_CEC_USER=gamer
CEC_DEVICE=/dev/cec0
EOF
ac_out="$(
  SANDBOX_LOG="$ac_dir/calls.log" \
  STUB_UID=1042 \
  STUB_USER=gamer \
  STUB_HOME="$ac_dir/home" \
  STEAMOS_CEC_CONFIG="$ac_dir/conf" \
  PATH="$ac_dir/bin:$PATH" \
  bash "$ROOT/bin/steamos-cec-adapter-config"
)"
assert_contains "$ac_out" "leaving CEC adapter configuration to cecd" "adapter-config defers to cecd"
assert_not_contains "$(cat "$ac_dir/calls.log")" "cec-ctl" "adapter-config must not call cec-ctl when cecd runs"

# 5. steamos-cec-debug-monitor argument validation & user config via getent
dm_dir="$TMP/debug-monitor"
dm_home="$dm_dir/srv/gamer"
mkdir -p "$dm_home/.config/steamos-cec-toolkit"
cat > "$dm_dir/system.conf" <<'EOF'
STEAMOS_CEC_USER=gamer
CEC_DEVICE=/dev/cec0
EOF
cat > "$dm_home/.config/steamos-cec-toolkit/config.conf" <<'EOF'
CEC_DEVICE=/dev/cec3
EOF
# Use a copy replacing /usr/bin/cec-ctl with stub for safe execution test
dm_stub="$dm_dir/cec-ctl-stub"
cat > "$dm_stub" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*"
EOF
chmod +x "$dm_stub"
dm_copy="$dm_dir/debug-monitor"
sed "s|/usr/bin/cec-ctl|$dm_stub|g" "$ROOT/bin/steamos-cec-debug-monitor" > "$dm_copy"
chmod +x "$dm_copy"
create_stubs "$dm_dir/bin"

dm_timed="$(
  STUB_UID=1042 STUB_USER=gamer STUB_HOME="$dm_home" \
  STEAMOS_CEC_CONFIG="$dm_dir/system.conf" PATH="$dm_dir/bin:$PATH" \
  bash "$dm_copy" 3
)"
assert_eq() { [[ "$1" == "$2" ]] || fail "$3: expected '$1', got '$2'"; }
assert_eq "-d /dev/cec3 -s --monitor-all --monitor-time 3 --show-raw --wall-clock" "$dm_timed" "debug-monitor timed mode"

# Continuous mode runs until the caller closes stdin.
cat > "$dm_stub" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*"
exec sleep 30
EOF
dm_started=$SECONDS
dm_cont="$(
  sleep 1 | STUB_UID=1042 STUB_USER=gamer STUB_HOME="$dm_home" \
  STEAMOS_CEC_CONFIG="$dm_dir/system.conf" PATH="$dm_dir/bin:$PATH" \
  bash "$dm_copy" continuous
)"
assert_eq "-d /dev/cec3 -s --monitor-all --show-raw --wall-clock" "$dm_cont" "debug-monitor continuous mode"
(( SECONDS - dm_started < 15 )) || fail "debug-monitor continuous mode must stop when stdin closes"

if STUB_UID=1042 STUB_USER=gamer STUB_HOME="$dm_home" \
  STEAMOS_CEC_CONFIG="$dm_dir/system.conf" PATH="$dm_dir/bin:$PATH" \
  bash "$dm_copy" 9 >/dev/null 2>&1; then
  fail "debug-monitor should reject invalid argument 9"
fi

# 6. steamos-cec-before-sleep keeps 'post' early-exit
bs_dir="$TMP/before-sleep"
mkdir -p "$bs_dir"
cat > "$bs_dir/conf" <<'EOF'
STEAMOS_CEC_USER=gamer
EOF
bash "$ROOT/bin/steamos-cec-before-sleep" post

# 7. steamos-cec-resume-wake: raw CEC works without cecd; Remote Play suppresses wake; getent home lookup
rw_dir="$TMP/resume-wake"
rw_home="$rw_dir/srv/gamer"
mkdir -p "$rw_home/.config/systemd/user/default.target.wants" "$rw_home/.config/steamos-cec-toolkit" "$rw_dir/bin"
ln -s /dev/null "$rw_home/.config/systemd/user/default.target.wants/steamos-cec-steam-button.service"
create_stubs "$rw_dir/bin"
cat > "$rw_dir/system.conf" <<'EOF'
STEAMOS_CEC_USER=gamer
CEC_DEVICE=/dev/null
CEC_RESUME_WAKE_DELAY_SECONDS=0
CEC_RESUME_WAKE_ATTEMPTS=1
CEC_DEVICE_WAIT_SECONDS=1
CEC_LOGICAL_ADDRESS_WAIT_SECONDS=1
EOF
cat > "$rw_home/.config/steamos-cec-toolkit/config.conf" <<'EOF'
CEC_PHYSICAL_ADDRESS=1.2.3.4
EOF
rw_copy="$rw_dir/resume-wake"
sed -e "s|/usr/bin/cec-ctl|$rw_dir/bin/cec-ctl|g" \
    -e "s|\[\[ -r \"\$CEC_DEVICE\" && -w \"\$CEC_DEVICE\" \]\]|[[ -e \"\$CEC_DEVICE\" ]]|g" \
    "$ROOT/bin/steamos-cec-resume-wake" > "$rw_copy"
chmod +x "$rw_copy"
: > "$rw_dir/calls.log"
rw_out="$(
  SANDBOX_LOG="$rw_dir/calls.log" \
  STUB_UID=1042 STUB_USER=gamer STUB_HOME="$rw_home" STUB_HAS_CECD=1 \
  STEAMOS_CEC_CONFIG="$rw_dir/system.conf" PATH="$rw_dir/bin:$PATH" \
  bash "$rw_copy"
)"
assert_contains "$rw_out" "cecd is unavailable; using raw CEC wake" "resume-wake raw path"
assert_contains "$rw_out" "sent resume wake/input activation attempt 1" "resume-wake raw succeeds"
assert_not_contains "$(cat "$rw_dir/calls.log")" "restart cecd.service" "resume-wake must not restart missing cecd"
assert_contains "$(cat "$rw_dir/calls.log")" "cmd=0x82,payload=0x12:0x34" "resume-wake reads user config via getent"

# Verify Remote Play suppression still works on resume-wake when marker is fresh
marker_dir="/run/user/1042"
if [[ -d "$marker_dir" && -w "$marker_dir" ]]; then
  echo "active" > "$marker_dir/steamos-cec-remote-play-active"
  trap 'rm -f "$marker_dir/steamos-cec-remote-play-active"; rm -rf "$TMP"' EXIT
  cat >> "$rw_home/.config/steamos-cec-toolkit/config.conf" <<'EOF'
REMOTE_PLAY_SUPPRESS_CEC=1
EOF
  rw_rp_out="$(
    SANDBOX_LOG="$rw_dir/calls.log" \
    STUB_UID=1042 STUB_USER=gamer STUB_HOME="$rw_home" STUB_HAS_CECD=1 \
    STEAMOS_CEC_CONFIG="$rw_dir/system.conf" PATH="$rw_dir/bin:$PATH" \
    bash "$rw_copy"
  )"
  assert_contains "$rw_rp_out" "Steam Remote Play is active; skipping resume wake" "resume-wake preserves Remote Play suppression"
fi

echo "install sandbox and shell helper tests passed"
