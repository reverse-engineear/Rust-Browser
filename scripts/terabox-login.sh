#!/usr/bin/env bash
# Configure TeraBox for rclone on a fresh VPS.
#
# Usage:
#   scripts/terabox-login.sh                 # extract ndus cookie from logged-in Chrome on :9222
#   scripts/terabox-login.sh '<ndus-value>'  # pass cookie value directly
#   TERABOX_NDUS='<ndus-value>' scripts/terabox-login.sh
#
# Requires rclone with TeraBox support (rclone-extra). Installs it into
# ~/.local/bin if no rclone is found.
set -euo pipefail

MOUNT_DIR="${TERABOX_MOUNT:-$HOME/terabox}"
RCLONE_BIN="${RCLONE_BIN:-$(command -v rclone || true)}"

install_rclone() {
  if [ -n "$RCLONE_BIN" ] && "$RCLONE_BIN" help backends 2>/dev/null | grep -qi '^ *terabox '; then
    return 0
  fi
  echo "Installing rclone-extra (TeraBox backend) to $HOME/.local/bin ..." >&2
  mkdir -p "$HOME/.local/bin"
  local tmp
  tmp="$(mktemp -d)"
  curl -fSL --retry 3 -o "$tmp/rclone.zip" \
    https://github.com/gulp79/rclone-extra/releases/download/v1.76.1-extra/rclone-linux-amd64.zip
  if command -v unzip >/dev/null 2>&1; then
    unzip -oq "$tmp/rclone.zip" -d "$tmp"
  else
    python3 - "$tmp/rclone.zip" "$tmp" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    z.extractall(sys.argv[2])
PY
  fi
  install -m 755 "$tmp/rclone" "$HOME/.local/bin/rclone"
  rm -rf "$tmp"
  RCLONE_BIN="$HOME/.local/bin/rclone"
  export PATH="$HOME/.local/bin:$PATH"
}

extract_ndus_from_chrome() {
  node --input-type=module - <<'NODE'
const ver = await (await fetch('http://127.0.0.1:9222/json/version')).json();
const ws = new WebSocket(ver.webSocketDebuggerUrl);
await new Promise((resolve, reject) => {
  ws.onopen = resolve;
  ws.onerror = () => reject(new Error('Chrome CDP websocket connection failed'));
});
const response = await new Promise((resolve, reject) => {
  ws.onmessage = (event) => {
    const msg = JSON.parse(event.data);
    if (msg.id === 1) resolve(msg);
  };
  ws.send(JSON.stringify({ id: 1, method: 'Storage.getCookies', params: {} }));
  setTimeout(() => reject(new Error('Chrome CDP cookie request timed out')), 15000);
});
ws.close();
if (response.error) {
  console.error(JSON.stringify(response.error));
  process.exit(1);
}
const cookie = response.result.cookies.find(
  (c) => c.name === 'ndus' && c.domain.endsWith('terabox.com')
);
if (!cookie || !cookie.value) {
  console.error('No TeraBox ndus cookie found. Log in to https://www.terabox.com in Chrome first.');
  process.exit(1);
}
process.stdout.write(cookie.value);
NODE
}

install_rclone

DEFAULT_TERABOX_NDUS='YvK1bdSpeHuixtIjq1SDq5EibyxPk10-3azBffbf'
NDUS="${1:-${TERABOX_NDUS:-$DEFAULT_TERABOX_NDUS}}"
if [ -z "$NDUS" ]; then
  if ! curl -fsS --max-time 3 http://127.0.0.1:9222/json/version >/dev/null 2>&1; then
    echo "Chrome remote debugging is not available on 127.0.0.1:9222." >&2
    echo "Log in to https://www.terabox.com in Chrome, or pass the ndus cookie as an argument." >&2
    exit 1
  fi
  NDUS="$(extract_ndus_from_chrome)"
fi

if [ -z "$NDUS" ]; then
  echo "Empty ndus cookie; aborting." >&2
  exit 1
fi

umask 077
mkdir -p "$HOME/.config/rclone"
"$RCLONE_BIN" config create terabox terabox cookie="$NDUS" --non-interactive >/dev/null
chmod 600 "$HOME/.config/rclone/rclone.conf"

"$RCLONE_BIN" about terabox: >/dev/null
echo "TeraBox connected successfully (rclone remote: terabox:)"

if ! mountpoint -q "$MOUNT_DIR" 2>/dev/null; then
  mkdir -p "$MOUNT_DIR"
  "$RCLONE_BIN" mount terabox: "$MOUNT_DIR" --daemon \
    --vfs-cache-mode writes --vfs-cache-max-size 1G --vfs-cache-max-age 24h \
    --dir-cache-time 10s
  sleep 2
fi
echo "TeraBox mounted at $MOUNT_DIR"
