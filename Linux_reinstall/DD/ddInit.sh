#!/bin/ash
#
# Universal offline/online DD image installer running inside Alpine Linux RAM OS.
# Supports streaming a local image from RAM (/offline/dd-image), from a separate
# block device/partition (by UUID/PARTUUID), or from a URL (online fallback).

exec >/dev/tty0 2>&1

# Delete the initial script itself to prevent re-execution.
rm -f /etc/local.d/ddConf.start
rm -f /etc/runlevels/default/local

confFile="/root/alpine.config"

get_cfg() {
	grep -E "^$1[[:space:]]+" "$confFile" 2>/dev/null | head -n 1 | sed -E "s/^$1[[:space:]]+//"
}

offlineMode=$(get_cfg "offlineMode")
IncDisk=$(get_cfg "IncDisk")
LinuxMirror=$(get_cfg "LinuxMirror")
alpineVer=$(get_cfg "alpineVer")
DDURL=$(get_cfg "DDURL")
DEC_CMD=$(get_cfg "DEC_CMD")
DD_SOURCE_MODE=$(get_cfg "DD_SOURCE_MODE")
DD_LOCAL_PATH=$(get_cfg "DD_LOCAL_PATH")
DD_SOURCE_UUID=$(get_cfg "DD_SOURCE_UUID")
DD_SOURCE_DEV=$(get_cfg "DD_SOURCE_DEV")

# Configure repositories
if [ "$offlineMode" = "1" ]; then
	cat >/etc/apk/repositories <<'REPOEOF'
/offline/repo/main
/offline/repo/community
REPOEOF
	APK_NET_FLAG="--no-network"
	apk add $APK_NET_FLAG coreutils grep sed util-linux xz gzip zstd hdparm >/dev/null 2>&1 || \
		apk add $APK_NET_FLAG coreutils grep sed util-linux xz gzip hdparm
else
	true >/etc/apk/repositories
	setup-apkrepos "$LinuxMirror/$alpineVer/main"
	setup-apkcache /var/cache/apk
	sed -i "\$a\\$LinuxMirror/$alpineVer/community" /etc/apk/repositories
	APK_NET_FLAG=""
	apk update
	apk add coreutils grep sed util-linux wget xz gzip zstd hdparm
fi

hwclock -s 2>/dev/null || true

if [ -z "$IncDisk" ] || [ ! -b "$IncDisk" ]; then
	echo "[Error] Target disk '$IncDisk' not found! Dropping to emergency shell."
	exec /bin/ash
fi

# Resolve decompression command
[ -z "$DEC_CMD" ] && DEC_CMD="cat"

echo "============================================================"
echo "  Offline Universal DD Installer"
echo "  Target Disk : $IncDisk"
echo "  Source Mode : ${DD_SOURCE_MODE:-url}"
echo "  Decompress  : $DEC_CMD"
echo "============================================================"

SRC_MNT=""
SRC_FILE=""
RC=0

if [ "$DD_SOURCE_MODE" = "ram" ]; then
	SRC_FILE="${DD_LOCAL_PATH:-/offline/dd-image}"
	if [ ! -f "$SRC_FILE" ]; then
		echo "[Error] Local RAM image '$SRC_FILE' not found! Dropping to shell."
		exec /bin/ash
	fi
	echo "[Info] Writing RAM image $SRC_FILE -> $IncDisk ..."
	$DEC_CMD "$SRC_FILE" | dd of="$IncDisk" bs=4M status=progress conv=fsync
	RC=$?
elif [ "$DD_SOURCE_MODE" = "device" ]; then
	SRC_MNT="/mnt-dd-src"
	mkdir -p "$SRC_MNT"
	RESOLVED_DEV=""
	if [ -n "$DD_SOURCE_UUID" ]; then
		RESOLVED_DEV=$(blkid -U "$DD_SOURCE_UUID" 2>/dev/null || findfs "UUID=$DD_SOURCE_UUID" 2>/dev/null || true)
		[ -z "$RESOLVED_DEV" ] && RESOLVED_DEV=$(findfs "PARTUUID=$DD_SOURCE_UUID" 2>/dev/null || true)
	fi
	[ -z "$RESOLVED_DEV" ] && [ -n "$DD_SOURCE_DEV" ] && [ -b "$DD_SOURCE_DEV" ] && RESOLVED_DEV="$DD_SOURCE_DEV"
	if [ -z "$RESOLVED_DEV" ]; then
		echo "[Error] Cannot locate source partition (UUID=$DD_SOURCE_UUID DEV=$DD_SOURCE_DEV)! Dropping to shell."
		exec /bin/ash
	fi
	if ! mount -o ro "$RESOLVED_DEV" "$SRC_MNT"; then
		echo "[Error] Failed to mount source partition $RESOLVED_DEV! Dropping to shell."
		exec /bin/ash
	fi
	SRC_FILE="$SRC_MNT/${DD_LOCAL_PATH#/}"
	if [ ! -f "$SRC_FILE" ]; then
		echo "[Error] Image file '$SRC_FILE' not found on $RESOLVED_DEV! Dropping to shell."
		umount "$SRC_MNT" 2>/dev/null || true
		exec /bin/ash
	fi
	echo "[Info] Writing device image $SRC_FILE ($RESOLVED_DEV) -> $IncDisk ..."
	$DEC_CMD "$SRC_FILE" | dd of="$IncDisk" bs=4M status=progress conv=fsync
	RC=$?
	umount "$SRC_MNT" 2>/dev/null || true
else
	echo "[Info] Streaming URL $DDURL -> $IncDisk ..."
	wget --no-check-certificate --report-speed=bits --tries=0 --timeout=10 --wait=5 -O- "$DDURL" | $DEC_CMD | dd of="$IncDisk" bs=4M status=progress conv=fsync
	RC=$?
fi

if [ "$RC" -ne 0 ]; then
	echo "[Error] DD failed with exit code $RC! Dropping to emergency shell."
	exec /bin/ash
fi

sync
blockdev --rereadpt "$IncDisk" 2>/dev/null || true
echo "[Success] Image written cleanly to $IncDisk. Rebooting..."
sleep 2
exec reboot
