# Waterfox 153.9.0esr persistent backup (TeraBox)

Mounted locally with rclone at `/home/user/terabox`.

## Stored objects

- `Waterfox/153.9.0esr/waterfox-153.9.0esr-linux-x86_64-build.tar.gz`
  - Built Waterfox runtime from `obj-Linux-x86_64/dist/bin` with symlinks dereferenced, test binaries excluded.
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
