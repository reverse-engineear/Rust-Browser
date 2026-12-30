# Waterfox 153.9.0esr persistent backup (TeraBox)

Mounted locally with rclone at `/home/user/terabox`.

## Stored objects

- `Waterfox/153.9.0esr/waterfox-153.9.0esr-linux-x86_64-build.tar.gz`
  - Built Waterfox runtime from `obj-Linux-x86_64/dist/bin` with symlinks dereferenced, test binaries excluded.
- `Waterfox/153.9.0esr/waterfox-153.9.0esr.en-US.linux-x86_64.tar.xz`
  - Official `mach package` Linux archive.
- `Waterfox/153.9.0esr/waterfox-custom-player-source.tar.gz`
  - Full `/home/user/waterfox` source tree including `.git` and the applied `waterfox-custom-player` branch, excluding `obj-Linux-x86_64`.
- `Waterfox/153.9.0esr/browser-data/waterfox-profile.tar.gz`
  - Waterfox test profile, custom-player test script, test page/video, and screenshot.
- `Waterfox/153.9.0esr/waterfox-custom-player.patch`
  - Combined Waterfox custom-player patch.

## Restore and run

```bash
# Mount TeraBox
mkdir -p ~/terabox
rclone mount terabox: ~/terabox --daemon --vfs-cache-mode writes

# Restore built browser
mkdir -p ~/waterfox-restored
tar -xzf ~/terabox/Waterfox/153.9.0esr/waterfox-153.9.0esr-linux-x86_64-build.tar.gz -C ~/waterfox-restored
~/waterfox-restored/bin/waterfox --version

# Restore source
tar -xzf ~/terabox/Waterfox/153.9.0esr/waterfox-custom-player-source.tar.gz -C ~
```

## Rebuild source

```bash
cd ~/waterfox
export PATH=$HOME/.cargo/bin:$PATH
./mach bootstrap
./mach configure
./mach build
./mach package
```

Note: building directly on an rclone FUSE mount is much slower than a local SSD and would need a large local VFS cache, so the mount is used as durable storage while compilation runs in a local build cache.

## New VPS / reconnect TeraBox

After logging in to `https://www.terabox.com` in Chrome:

```bash
bash scripts/terabox-login.sh
```

The script installs `rclone-extra` if needed, extracts the TeraBox `ndus` cookie from Chrome on `127.0.0.1:9222`, configures the `terabox:` remote, tests it, and mounts it at `~/terabox`.

Or pass the cookie value directly:

```bash
bash scripts/terabox-login.sh '<ndus-cookie-value>'
```

A backup of the current rclone config and cookie JSON is stored at:

`Waterfox/credentials/rclone.conf`
`Waterfox/credentials/terabox-cookies.json`

These files contain account credentials; do not commit them to GitHub.
