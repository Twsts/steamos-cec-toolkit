#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${STEAMOS_CEC_CONFIG:-/etc/steamos-cec-toolkit.conf}"
# shellcheck source=lib/platform.sh
source "$PROJECT_DIR/lib/platform.sh"

remove_config=0

if [[ "${1:-}" == "--remove-config" ]]; then
  remove_config=1
elif [[ $# -gt 0 ]]; then
  echo "usage: ./uninstall.sh [--remove-config]" >&2
  exit 2
fi

systemctl --user disable --now steamos-cec-boot-wake.service 2>/dev/null || true
systemctl --user disable --now steamos-cec-steam-button.service 2>/dev/null || true
systemctl --user disable --now steamos-cec-remote-play-monitor.service 2>/dev/null || true
systemctl --user disable --now steamos-cec-tv-standby-suspend.service 2>/dev/null || true
systemctl --user disable --now steamos-cec-input-away-suspend.service 2>/dev/null || true
systemctl --user disable --now steamos-cec-gamescope-recovery.service 2>/dev/null || true

rm -f "$HOME/.config/systemd/user/steamos-cec-boot-wake.service"
rm -f "$HOME/.config/systemd/user/steamos-cec-steam-button.service"
rm -f "$HOME/.config/systemd/user/steamos-cec-remote-play-monitor.service"
rm -f "$HOME/.config/systemd/user/steamos-cec-tv-standby-suspend.service"
rm -f "$HOME/.config/systemd/user/steamos-cec-input-away-suspend.service"
rm -f "$HOME/.config/systemd/user/steamos-cec-gamescope-recovery.service"
if cec_is_steamos; then
  rm -f "$HOME/.config/systemd/user/cec-audio-control.service.d/override.conf"
else
  systemctl --user disable --now steamos-cec-external-volume.socket 2>/dev/null || true
  systemctl --user stop steamos-cec-external-volume.service 2>/dev/null || true
  rm -f "$HOME/.config/systemd/user/steamos-cec-external-volume.socket"
  rm -f "$HOME/.config/systemd/user/steamos-cec-external-volume.service"
fi
rm -f "$HOME/.config/wireplumber/wireplumber.conf.d/99-steamos-cec-external-volume.conf"
rm -f "$HOME/.local/bin/steamos-cec-volume"
rm -f "$HOME/.local/bin/steamos-cec-toolkitctl"
rm -f "$HOME/.local/bin/steamos-cec-external-volume"
rm -f "$HOME/.local/bin/steamos-cec-boot-wake"
rm -f "$HOME/.local/bin/steamos-cec-steam-button"
rm -f "$HOME/.local/bin/steamos-cec-remote-play-monitor"
rm -f "$HOME/.local/bin/steamos-cec-tv-standby-suspend"
rm -f "$HOME/.local/bin/steamos-cec-input-away-suspend"
rm -f "$HOME/.local/bin/steamos-cec-gamescope-recovery"
rm -f "$HOME/.local/share/steamos-cec-toolkit/steamos_cec_monitor.py"
rm -f "$HOME/.local/share/steamos-cec-toolkit/VERSION"
rmdir "$HOME/.local/share/steamos-cec-toolkit" 2>/dev/null || true

systemctl --user daemon-reload
if cec_is_steamos; then
  systemctl --user stop cec-audio-control.service 2>/dev/null || true
  systemctl --user start cec-audio-control.socket 2>/dev/null || true
fi
systemctl --user restart wireplumber.service 2>/dev/null || true

sudo systemctl disable --now steamos-cec-before-sleep.service 2>/dev/null || true
sudo systemctl disable --now steamos-cec-permissions.service 2>/dev/null || true
sudo systemctl disable --now steamos-cec-usb-wake.service 2>/dev/null || true
sudo systemctl disable --now steamos-cec-resume-wake.service 2>/dev/null || true
if ! cec_is_steamos; then
  sudo systemctl disable --now steamos-cec-adapter-config.service 2>/dev/null || true
  sudo rm -f /etc/systemd/system/steamos-cec-adapter-config.service
  sudo rm -f /etc/udev/rules.d/99-steamos-cec-adapter-config.rules
fi
sudo rm -f /etc/systemd/system/steamos-cec-before-sleep.service
sudo rm -f /etc/systemd/system/steamos-cec-permissions.service
sudo rm -f /etc/systemd/system/steamos-cec-usb-wake.service
sudo rm -f /etc/systemd/system/steamos-cec-resume-wake.service
sudo rm -f /etc/systemd/system-sleep/steamos-cec-before-sleep
sudo rm -f /etc/systemd/system-sleep/steamos-cec-system-sleep
sudo rm -f /etc/udev/rules.d/70-steamos-cec-toolkit.rules
if cec_is_steamos; then
  sudo rm -f /etc/atomic-update.conf.d/steamos-cec-toolkit.conf
fi
sudo rm -f /etc/sudoers.d/zz-steamos-cec-toolkit-volume
sudo rm -rf /var/lib/steamos-cec-toolkit
sudo systemctl daemon-reload
sudo udevadm control --reload-rules || true

if [[ "$remove_config" -eq 1 ]]; then
  sudo rm -f "$CONFIG_FILE"
fi

echo "Uninstalled SteamOS CEC Toolkit."
