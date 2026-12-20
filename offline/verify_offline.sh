#!/usr/bin/env bash
# End-to-end air-gapped verification suite (runs inside Docker with --network=none).
set -euo pipefail

BUNDLE_DIR="${1:?Usage: $0 <path-to-extracted-offline-bundle>}"
BUNDLE_DIR="$(cd "$BUNDLE_DIR" && pwd)"

echo "================================================================"
echo "  Verifying 100% Air-Gapped Offline Bundle: $BUNDLE_DIR"
echo "================================================================"

# 1. Verify bundle files & SHA256SUMS
echo "[1/4] Checking manifest and SHA256 checksums..."
test -f "$BUNDLE_DIR/offline/meta.env"
test -f "$BUNDLE_DIR/offline/manifest.json"
test -f "$BUNDLE_DIR/offline/SHA256SUMS"
(cd "$BUNDLE_DIR" && shasum -a 256 -c offline/SHA256SUMS)

# 2. Verify Alpine APK repository completeness with ZERO network (--network=none)
echo "[2/4] Testing offline APK repository inside Alpine x86_64 container (--network=none)..."
docker run --rm --platform linux/amd64 --network=none \
  -v "$BUNDLE_DIR/offline/alpine/repo:/offline/repo:ro" \
  -v "$BUNDLE_DIR/offline/alpine/netboot/x86_64/initramfs-virt:/tmp/initramfs-virt:ro" \
  alpine:3.21 sh -euxc '
    # Extract Alpine v3.25 signing keys from the bundled initramfs-virt itself
    mkdir -p /tmp/keys /tmp/sysroot/etc/apk/keys
    gzip -dc /tmp/initramfs-virt | (cd /tmp/keys && cpio -id "etc/apk/keys/*" 2>/dev/null || true)
    cp -a /tmp/keys/etc/apk/keys/* /tmp/sysroot/etc/apk/keys/

    REPO_BASE=$(ls -d /offline/repo/v* | head -n 1)
    echo "Testing offline apk add from $REPO_BASE ..."

    # Test 2a: Initramfs boot install of alpine-base (exactly what /init does)
    apk add --root /tmp/sysroot --initdb --no-network \
      --repository "$REPO_BASE/main" \
      --repository "$REPO_BASE/community" \
      alpine-base

    # Test 2b: Full offline Alpine install packages (alpineInit.sh + setup-disk + grub-bios + grub-efi + linux-virt)
    # Use --no-scripts because grub.trigger runs grub-probe against host /dev which does not exist in an isolated container tmpdir.
    apk add --root /tmp/sysroot --no-network --no-scripts \
      --repository "$REPO_BASE/main" \
      --repository "$REPO_BASE/community" \
      bash coreutils grep sed openssh dhcpcd chrony tzdata kbd-bkeymaps \
      bind-tools curl e2fsprogs dosfstools grub grub-bios grub-efi efibootmgr \
      lsblk lsof net-tools util-linux vim wget fail2ban linux-virt linux-firmware-none \
      mkinitfs sfdisk

    # Test 2c: Full offline DD engine packages (ddInit.sh + ubuntuInit.sh + RHELinit.sh + windowsInit.sh)
    apk add --root /tmp/sysroot --no-network --no-scripts \
      --repository "$REPO_BASE/main" \
      --repository "$REPO_BASE/community" \
      hdparm multipath-tools kpartx xz gzip zstd ntfs-3g fuse parted tar openssl

    # Verify kpartx, xzcat, zstdcat, ntfs-3g, grub-install, setup-disk all exist in sysroot
    test -x /tmp/sysroot/sbin/kpartx || test -x /tmp/sysroot/usr/sbin/kpartx
    test -x /tmp/sysroot/usr/bin/xzcat
    test -x /tmp/sysroot/usr/bin/zstdcat
    test -x /tmp/sysroot/usr/bin/ntfs-3g || test -x /tmp/sysroot/bin/ntfs-3g || test -x /tmp/sysroot/sbin/mount.ntfs-3g
    test -x /tmp/sysroot/usr/sbin/grub-install
    test -x /tmp/sysroot/sbin/setup-disk || test -x /tmp/sysroot/usr/sbin/setup-disk
    echo ">>> ALL OFFLINE APK INSTALLS SUCCEEDED WITH ZERO NETWORK!"
  '

# 3. Verify InstallNET.sh --offline -alpine --loader inside a completely air-gapped Debian container (--network=none)
echo "[3/4] Testing InstallNET.sh --offline -alpine --loader inside air-gapped container (--network=none)..."
docker run --rm --platform linux/amd64 --network=none \
  -v "$BUNDLE_DIR:/opt/tools-offline:ro" \
  debian:bookworm-slim bash -euxc '
    # Note: debian:bookworm-slim has NO curl, NO wget, NO cpio, NO lsblk -> exercises our static busybox fallback too!
    cd /opt/tools-offline
    bash InstallNET.sh --offline --loader --nomemcheck -alpine -pwd "TestPass123!" -port 2222 -hostname offline-alpine -timezone Asia/Shanghai -setdisk /dev/sda

    test -f /root/loader/vmlinuz
    test -f /root/loader/initrd.img
    ls -lh /root/loader/

    # Verify initrd.img contains patched /init (valid sh syntax, offlineMode=1, ZERO online URLs) + concatenated /offline cpio
    mkdir -p /tmp/verify_init
    gzip -dc /root/loader/initrd.img 2>/dev/null | (cd /tmp/verify_init && /opt/tools-offline/offline/bin/x86_64/busybox cpio -id init 2>/dev/null) || true
    test -f /tmp/verify_init/init
    sh -n /tmp/verify_init/init
    grep -q "offlineMode  1" /tmp/verify_init/init
    grep -q "alpineConf.start" /tmp/verify_init/init
    if grep -qE "raw\.githubusercontent\.com|gitee\.com" /tmp/verify_init/init; then
      echo "ERROR: Found online URL in patched /init!"
      exit 1
    fi
    # Verify concatenated cpio tail contains offline/modloop-virt and offline/scripts/alpineConf.start
    grep -a -q "offline/scripts/alpineConf.start" /root/loader/initrd.img
    grep -a -q "offline/modloop-virt" /root/loader/initrd.img
    grep -a -q "offline/repo/main/x86_64/APKINDEX.tar.gz" /root/loader/initrd.img
    echo ">>> OFFLINE ALPINE LOADER TEST PASSED!"
  '

# 4. Verify InstallNET.sh --offline -dd /local/dummy.img.xz --dd-ram --loader inside air-gapped container (--network=none)
echo "[4/4] Testing InstallNET.sh --offline -dd <local.img.xz> --dd-ram --loader (--network=none)..."
docker run --rm --platform linux/amd64 --network=none \
  -v "$BUNDLE_DIR:/opt/tools-offline:ro" \
  debian:bookworm-slim bash -euxc '
    # Create a tiny synthetic compressed disk image locally (using bundled busybox gzip)
    dd if=/dev/zero bs=1M count=2 2>/dev/null | gzip -c > /tmp/my-custom-os.img.gz

    cd /opt/tools-offline
    bash InstallNET.sh --offline --loader --nomemcheck --dd-ram -dd /tmp/my-custom-os.img.gz -setdisk /dev/sda

    test -f /root/loader/vmlinuz
    test -f /root/loader/initrd.img
    ls -lh /root/loader/

    mkdir -p /tmp/verify_dd
    gzip -dc /root/loader/initrd.img 2>/dev/null | (cd /tmp/verify_dd && /opt/tools-offline/offline/bin/x86_64/busybox cpio -id init 2>/dev/null) || true
    test -f /tmp/verify_dd/init
    sh -n /tmp/verify_dd/init
    grep -q "DD_SOURCE_MODE  ram" /tmp/verify_dd/init
    grep -q "DEC_CMD  gunzip -dc" /tmp/verify_dd/init
    grep -q "ddConf.start" /tmp/verify_dd/init
    grep -a -q "offline/scripts/ddConf.start" /root/loader/initrd.img
    grep -a -q "offline/dd-image" /root/loader/initrd.img
    echo ">>> OFFLINE UNIVERSAL DD LOADER TEST PASSED!"
  '

# 5. If bundled Debian image exists, verify InstallNET.sh --offline -debian --loader (--network=none)
if grep -q "^OFFLINE_DEBIAN_IMAGE=" "$BUNDLE_DIR/offline/meta.env"; then
  echo "[5/5] Testing InstallNET.sh --offline -debian --loader inside air-gapped container (--network=none)..."
  docker run --rm --platform linux/amd64 --network=none \
    -v "$BUNDLE_DIR:/opt/tools-offline:ro" \
    debian:bookworm-slim bash -euxc '
      cd /opt/tools-offline
      bash -n Linux_reinstall/Cleanup/remove_monitor_agent.sh
      sh -n Linux_reinstall/Debian/debianOfflineInit.sh
      bash InstallNET.sh --offline --loader --nomemcheck -debian -pwd "DebPass123!" -port 2222 -hostname offline-deb13 -timezone Asia/Shanghai --bbr --motd -setdisk /dev/sda

      test -f /root/loader/vmlinuz
      test -f /root/loader/initrd.img
      ls -lh /root/loader/

      mkdir -p /tmp/verify_deb
      gzip -dc /root/loader/initrd.img 2>/dev/null | (cd /tmp/verify_deb && /opt/tools-offline/offline/bin/x86_64/busybox cpio -id init 2>/dev/null) || true
      test -f /tmp/verify_deb/init
      sh -n /tmp/verify_deb/init
      grep -q "offlineMode  1" /tmp/verify_deb/init
      grep -q "debianConf.start" /tmp/verify_deb/init
      grep -q "DEC_CMD  xzcat" /tmp/verify_deb/init
      grep -q "enableBBR  1" /tmp/verify_deb/init
      if grep -qE "raw\.githubusercontent\.com|gitee\.com" /tmp/verify_deb/init; then
        echo "ERROR: Found online URL in patched Debian /init!"
        exit 1
      fi
      grep -a -q "offline/scripts/debianConf.start" /root/loader/initrd.img
      grep -a -q "offline/templates/debian/99-sysctl.conf" /root/loader/initrd.img
      grep -a -q "offline/dd-image" /root/loader/initrd.img
      echo ">>> OFFLINE DEBIAN 13 LOADER TEST PASSED!"
    '
fi

echo "================================================================"
echo "  ALL AIR-GAPPED OFFLINE VERIFICATION TESTS PASSED!"
echo "================================================================"
