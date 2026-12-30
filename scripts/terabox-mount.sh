#!/bin/bash
MOUNT_DIR="${TERABOX_MOUNT:-$HOME/terabox}"
RCLONE_BIN="${RCLONE_BIN:-/usr/local/bin/rclone}"
mkdir -p "$MOUNT_DIR"
if ! mountpoint -q "$MOUNT_DIR" 2>/dev/null; then
  "$RCLONE_BIN" mount terabox: "$MOUNT_DIR" --daemon \
    --vfs-cache-mode writes --vfs-cache-max-size 1G --vfs-cache-max-age 24h \
    --dir-cache-time 10s --log-file /tmp/opencode/rclone-mount.log --log-level INFO
  sleep 2
fi
