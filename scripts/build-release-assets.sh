#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-}"
RELEASE_DIR="${PROJECT_DIR}/release"
PLUGIN_PACKAGE_DIR="${RELEASE_DIR}/plugin-package/steamos-cec-toolkit"

if [[ -z "$VERSION" ]]; then
  VERSION="$(git -C "$PROJECT_DIR" describe --tags --always --dirty 2>/dev/null || echo dev)"
fi

case "$VERSION" in
  v*) ;;
  *) VERSION="v$VERSION" ;;
esac

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "missing required command: $1" >&2
    exit 1
  fi
}

require_command npm
require_command tar
require_command zip
require_command node

bash -n "$PROJECT_DIR/lib/platform.sh"
bash -n "$PROJECT_DIR/bin/steamos-cec-adapter-config"
bash -n "$PROJECT_DIR/install.sh"
bash -n "$PROJECT_DIR/uninstall.sh"
bash -n "$PROJECT_DIR/scripts/easy-install.sh"
bash -n "$PROJECT_DIR/config/steamos-cec-toolkit.conf.example"

node - "$PROJECT_DIR" "${VERSION#v}" <<'NODE'
const fs = require('fs');
const path = require('path');
const [root, version] = process.argv.slice(2);
const read = name => JSON.parse(fs.readFileSync(path.join(root, 'decky', name), 'utf8'));
const plugin = read('plugin.json');
const pkg = read('package.json');
const lock = read('package-lock.json');
const versions = {
  'VERSION': fs.readFileSync(path.join(root, 'VERSION'), 'utf8').trim().replace(/^v/, ''),
  'plugin.json': plugin.version,
  'package.json': pkg.version,
  'package-lock.json': lock.version,
  'package-lock.json root': lock.packages?.['']?.version,
};
for (const [name, found] of Object.entries(versions)) {
  if (found !== version) {
    console.error(`${name} version ${found ?? '(missing)'} does not match ${version}`);
    process.exitCode = 1;
  }
}
NODE

echo "Building SteamOS CEC Toolkit release assets for $VERSION"

rm -rf "$RELEASE_DIR"
install -d "$PLUGIN_PACKAGE_DIR"

restore_version() {
  if [[ -f "$RELEASE_DIR/VERSION.original" ]]; then
    cp "$RELEASE_DIR/VERSION.original" "$PROJECT_DIR/VERSION"
  fi
}
trap restore_version EXIT
cp "$PROJECT_DIR/VERSION" "$RELEASE_DIR/VERSION.original"
printf '%s\n' "$VERSION" > "$PROJECT_DIR/VERSION"

(
  cd "$PROJECT_DIR/decky"
  npm run build
  rm -f dist/index.js.map
)

cp -a \
  "$PROJECT_DIR/VERSION" \
  "$PROJECT_DIR/decky/plugin.json" \
  "$PROJECT_DIR/decky/package.json" \
  "$PROJECT_DIR/decky/main.py" \
  "$PROJECT_DIR/decky/dist" \
  "$PLUGIN_PACKAGE_DIR/"

(
  cd "$RELEASE_DIR/plugin-package"
  zip -qr "$RELEASE_DIR/steamos-cec-toolkit-decky.zip" steamos-cec-toolkit
)

tar \
  --exclude='.git' \
  --exclude='decky/node_modules' \
  --exclude='release' \
  --exclude='assets/screenshots/candidates' \
  --exclude='*.pyc' \
  --exclude='__pycache__' \
  -C "$PROJECT_DIR/.." \
  -czf "$RELEASE_DIR/steamos-cec-toolkit.tar.gz" \
  steamos-cec-toolkit

tar_contents="$(tar -tzf "$RELEASE_DIR/steamos-cec-toolkit.tar.gz")"
for required in \
  steamos-cec-toolkit/lib/platform.sh \
  steamos-cec-toolkit/lib/steamos_cec_monitor.py \
  steamos-cec-toolkit/bin/steamos-cec-adapter-config \
  steamos-cec-toolkit/systemd/system/steamos-cec-adapter-config.service \
  steamos-cec-toolkit/systemd/user/steamos-cec-external-volume.socket \
  steamos-cec-toolkit/systemd/user/steamos-cec-external-volume.service \
  steamos-cec-toolkit/udev/99-steamos-cec-adapter-config.rules
do
  if ! grep -qx "$required" <<< "$tar_contents"; then
    echo "release tarball is missing required file: $required" >&2
    exit 1
  fi
done

sed \
  -e "s|^RELEASE_BASE_URL=.*|RELEASE_BASE_URL=\"\${RELEASE_BASE_URL:-https://github.com/Twsts/steamos-cec-toolkit/releases/download/$VERSION}\"|" \
  "$PROJECT_DIR/scripts/easy-install.sh" \
  > "$RELEASE_DIR/steamos-cec-toolkit-installer.sh"
chmod 0755 "$RELEASE_DIR/steamos-cec-toolkit-installer.sh"

cat > "$RELEASE_DIR/SHA256SUMS" <<EOF
$(cd "$RELEASE_DIR" && sha256sum steamos-cec-toolkit-installer.sh steamos-cec-toolkit-decky.zip steamos-cec-toolkit.tar.gz)
EOF

rm -rf "$RELEASE_DIR/plugin-package"

cat <<EOF

Release assets written to:
  $RELEASE_DIR/steamos-cec-toolkit-installer.sh
  $RELEASE_DIR/steamos-cec-toolkit-decky.zip
  $RELEASE_DIR/steamos-cec-toolkit.tar.gz
  $RELEASE_DIR/SHA256SUMS

Recommended GitHub release upload:
  gh release create $VERSION release/steamos-cec-toolkit-installer.sh release/steamos-cec-toolkit-decky.zip release/steamos-cec-toolkit.tar.gz release/SHA256SUMS --title "$VERSION"
EOF
