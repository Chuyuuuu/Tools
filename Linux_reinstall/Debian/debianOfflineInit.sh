#!/bin/ash
#
# 100% Offline Debian (12/13) Generic Cloud Image Installer running inside Alpine RAM OS.
# Writes local Debian raw.xz/gz/zst/raw image to target disk, expands GPT root partition,
# and configures root password, SSH, systemd-networkd, hostname, timezone, BBR, MOTD,
# and GRUB directly on the target rootfs without requiring internet or cloud-init.

exec >/dev/tty0 2>&1

# Delete startup script so it never re-runs.
rm -f /etc/local.d/debianConf.start
rm -f /etc/runlevels/default/local

confFile="/root/alpine.config"

get_cfg() {
	grep -E "^$1[[:space:]]+" "$confFile" 2>/dev/null | head -n 1 | sed -E "s/^$1[[:space:]]+//"
}

offlineMode=$(get_cfg "offlineMode")
IncDisk=$(get_cfg "IncDisk")
LinuxMirror=$(get_cfg "LinuxMirror")
alpineVer=$(get_cfg "alpineVer")
TimeZone=$(get_cfg "TimeZone")
tmpWORD=$(get_cfg "tmpWORD")
sshPORT=$(get_cfg "sshPORT")
HostName=$(get_cfg "HostName")
networkAdapter=$(get_cfg "networkAdapter")
Network4Config=$(get_cfg "Network4Config")
Network6Config=$(get_cfg "Network6Config")
IPv4=$(get_cfg "IPv4")
actualIp4Prefix=$(get_cfg "actualIp4Prefix")
GATE=$(get_cfg "GATE")
ipDNS1=$(get_cfg "ipDNS1")
ipDNS2=$(get_cfg "ipDNS2")
ip6Addr=$(get_cfg "ip6Addr")
actualIp6Prefix=$(get_cfg "actualIp6Prefix")
ip6Gate=$(get_cfg "ip6Gate")
ip6DNS1=$(get_cfg "ip6DNS1")
ip6DNS2=$(get_cfg "ip6DNS2")
setIPv6=$(get_cfg "setIPv6")
setInterfaceName=$(get_cfg "setInterfaceName")
enableBBR=$(get_cfg "enableBBR")
setMotd=$(get_cfg "setMotd")
DDURL=$(get_cfg "DDURL")
DEC_CMD=$(get_cfg "DEC_CMD")
DD_SOURCE_MODE=$(get_cfg "DD_SOURCE_MODE")
DD_LOCAL_PATH=$(get_cfg "DD_LOCAL_PATH")
DD_SOURCE_UUID=$(get_cfg "DD_SOURCE_UUID")
DD_SOURCE_DEV=$(get_cfg "DD_SOURCE_DEV")

# Configure local offline repositories
if [ "$offlineMode" = "1" ]; then
	cat >/etc/apk/repositories <<'REPOEOF'
/offline/repo/main
/offline/repo/community
REPOEOF
	APK_NET_FLAG="--no-network"
	apk add $APK_NET_FLAG coreutils grep sed util-linux hdparm multipath-tools kpartx parted e2fsprogs e2fsprogs-extra xz gzip zstd
else
	true >/etc/apk/repositories
	setup-apkrepos "$LinuxMirror/$alpineVer/main"
	setup-apkcache /var/cache/apk
	sed -i "\$a\\$LinuxMirror/$alpineVer/community" /etc/apk/repositories
	apk update
	apk add coreutils grep sed util-linux hdparm multipath-tools kpartx parted e2fsprogs e2fsprogs-extra wget xz gzip zstd
fi

hwclock -s 2>/dev/null || true

if [ -z "$IncDisk" ] || [ ! -b "$IncDisk" ]; then
	echo "[Error] Target disk '$IncDisk' not found! Dropping to emergency shell."
	exec /bin/ash
fi

[ -z "$DEC_CMD" ] && DEC_CMD="xzcat"
[ -z "$sshPORT" ] && sshPORT="22"
[ -z "$tmpWORD" ] && tmpWORD="LeitboGi0ro"
[ -z "$HostName" ] && HostName="debian-offline"
[ -z "$TimeZone" ] && TimeZone="UTC"

echo "============================================================"
echo "  100% Offline Debian Installer"
echo "  Target Disk : $IncDisk"
echo "  Source Mode : ${DD_SOURCE_MODE:-ram}"
echo "  Decompress  : $DEC_CMD"
echo "  Hostname    : $HostName"
echo "  SSH Port    : $sshPORT"
echo "============================================================"

# 1. Stream Debian raw disk image onto target disk
RC=0
if [ "$DD_SOURCE_MODE" = "ram" ]; then
	SRC_FILE="${DD_LOCAL_PATH:-/offline/dd-image}"
	if [ ! -f "$SRC_FILE" ]; then
		echo "[Error] Bundled Debian image '$SRC_FILE' not found! Dropping to shell."
		exec /bin/ash
	fi
	echo "[1/4] Writing Debian image from RAM -> $IncDisk ..."
	$DEC_CMD "$SRC_FILE" | dd of="$IncDisk" bs=4M status=progress conv=fsync
	RC=$?
elif [ "$DD_SOURCE_MODE" = "device" ]; then
	mkdir -p /mnt-dd-src
	RESOLVED_DEV=""
	if [ -n "$DD_SOURCE_UUID" ]; then
		RESOLVED_DEV=$(blkid -U "$DD_SOURCE_UUID" 2>/dev/null || findfs "UUID=$DD_SOURCE_UUID" 2>/dev/null || findfs "PARTUUID=$DD_SOURCE_UUID" 2>/dev/null || true)
	fi
	[ -z "$RESOLVED_DEV" ] && [ -n "$DD_SOURCE_DEV" ] && [ -b "$DD_SOURCE_DEV" ] && RESOLVED_DEV="$DD_SOURCE_DEV"
	if [ -z "$RESOLVED_DEV" ]; then
		echo "[Error] Cannot locate source partition (UUID=$DD_SOURCE_UUID DEV=$DD_SOURCE_DEV)! Dropping to shell."
		exec /bin/ash
	fi
	mount -o ro "$RESOLVED_DEV" /mnt-dd-src || exec /bin/ash
	SRC_FILE="/mnt-dd-src/${DD_LOCAL_PATH#/}"
	echo "[1/4] Writing Debian image from $SRC_FILE -> $IncDisk ..."
	$DEC_CMD "$SRC_FILE" | dd of="$IncDisk" bs=4M status=progress conv=fsync
	RC=$?
	umount /mnt-dd-src 2>/dev/null || true
else
	wget --no-check-certificate --report-speed=bits --tries=0 --timeout=10 --wait=5 -O- "$DDURL" | $DEC_CMD | dd of="$IncDisk" bs=4M status=progress conv=fsync
	RC=$?
fi

if [ "$RC" -ne 0 ]; then
	echo "[Error] Writing Debian image failed (rc=$RC)! Dropping to shell."
	exec /bin/ash
fi
sync

# 2. Repair GPT backup header & expand root partition (partition 1 on official Debian generic cloud images)
echo "[2/4] Expanding GPT table and Debian root partition on $IncDisk ..."
printf 'Fix\n' | parted ---pretend-input-tty "$IncDisk" print >/dev/null 2>&1 || true
parted -s "$IncDisk" resizepart 1 100% >/dev/null 2>&1 || true
blockdev --rereadpt "$IncDisk" 2>/dev/null || true
sleep 1

# 3. Map partitions via loop + kpartx and locate Debian rootfs (/etc/debian_version)
echo "[3/4] Mounting Debian root partition..."
loopDevice=$(losetup -f)
losetup "$loopDevice" "$IncDisk"
kpartx -av "$loopDevice" >/dev/null 2>&1 || true
sleep 1

loopBase=$(basename "$loopDevice")
ROOT_MAPPER=""
mkdir -p /mnt
for dev in /dev/mapper/"${loopBase}"p*; do
	[ -b "$dev" ] || continue
	if mount "$dev" /mnt 2>/dev/null; then
		if [ -f /mnt/etc/debian_version ]; then
			ROOT_MAPPER="$dev"
			break
		fi
		umount /mnt 2>/dev/null || true
	fi
done

if [ -z "$ROOT_MAPPER" ]; then
	echo "[Error] Could not locate Debian root partition on $IncDisk! Dropping to shell."
	kpartx -dv "$loopDevice" 2>/dev/null || true
	losetup -d "$loopDevice" 2>/dev/null || true
	exec /bin/ash
fi

# Resize ext4 filesystem offline before configuring
umount /mnt
e2fsck -fy "$ROOT_MAPPER" >/dev/null 2>&1 || true
resize2fs "$ROOT_MAPPER" >/dev/null 2>&1 || true
mount "$ROOT_MAPPER" /mnt

# 4. Configure Debian system 100% offline
echo "[4/4] Configuring Debian (root password, SSH, systemd-networkd, hostname, timezone)..."

# Disable cloud-init so air-gapped boot is fast and never overwrites our offline configuration
mkdir -p /mnt/etc/cloud
touch /mnt/etc/cloud/cloud-init.disabled
touch /mnt/etc/offline-installed

# Set root password natively using target Debian's chpasswd
chroot /mnt /bin/sh -c "echo 'root:${tmpWORD}' | /usr/sbin/chpasswd"
chroot /mnt /usr/sbin/usermod -U root 2>/dev/null || true

# Configure OpenSSH (root login + password auth + custom port)
mkdir -p /mnt/etc/ssh/sshd_config.d
rm -f /mnt/etc/ssh/sshd_config.d/*cloud*.conf
cat >/mnt/etc/ssh/sshd_config.d/99-offline-root.conf <<EOF
Port ${sshPORT}
PermitRootLogin yes
PasswordAuthentication yes
KbdInteractiveAuthentication yes
EOF
sed -ri "s/^#?Port[[:space:]].*/Port ${sshPORT}/g" /mnt/etc/ssh/sshd_config
sed -ri "s/^#?PermitRootLogin[[:space:]].*/PermitRootLogin yes/g" /mnt/etc/ssh/sshd_config
sed -ri "s/^#?PasswordAuthentication[[:space:]].*/PasswordAuthentication yes/g" /mnt/etc/ssh/sshd_config

# Hostname & /etc/hosts
echo "$HostName" >/mnt/etc/hostname
cat >/mnt/etc/hosts <<EOF
127.0.0.1       localhost
127.0.1.1       ${HostName}
::1             localhost ip6-localhost ip6-loopback
ff02::1         ip6-allnodes
ff02::2         ip6-allrouters
EOF

# Timezone
if [ -f "/mnt/usr/share/zoneinfo/${TimeZone}" ]; then
	echo "$TimeZone" >/mnt/etc/timezone
	ln -sf "/usr/share/zoneinfo/${TimeZone}" /mnt/etc/localtime
fi

# Network configuration via systemd-networkd (native in Debian 12/13 generic images)
mkdir -p /mnt/etc/systemd/network
rm -f /mnt/etc/systemd/network/10-offline-net.network

if [ "$Network4Config" = "isStatic" ] && [ -n "$IPv4" ] && [ -n "$actualIp4Prefix" ]; then
	NET_MATCH="${networkAdapter:-en*}"
	{
		echo "[Match]"
		echo "Name=${NET_MATCH} en* eth*"
		echo ""
		echo "[Link]"
		echo "RequiredForOnline=no"
		echo ""
		echo "[Network]"
		echo "Address=${IPv4}/${actualIp4Prefix}"
		[ -n "$GATE" ] && echo "Gateway=${GATE}"
		[ -n "$ipDNS1" ] && echo "DNS=${ipDNS1}"
		[ -n "$ipDNS2" ] && echo "DNS=${ipDNS2}"
		if [ "$Network6Config" = "isStatic" ] && [ -n "$ip6Addr" ] && [ -n "$actualIp6Prefix" ]; then
			echo "Address=${ip6Addr}/${actualIp6Prefix}"
			[ -n "$ip6Gate" ] && echo "Gateway=${ip6Gate}"
			[ -n "$ip6DNS1" ] && echo "DNS=${ip6DNS1}"
			[ -n "$ip6DNS2" ] && echo "DNS=${ip6DNS2}"
		elif [ "$Network6Config" = "isDHCP" ]; then
			echo "DHCP=ipv6"
		fi
	} >/mnt/etc/systemd/network/10-offline-net.network
elif [ "$Network6Config" = "isStatic" ] && [ -n "$ip6Addr" ] && [ -n "$actualIp6Prefix" ]; then
	NET_MATCH="${networkAdapter:-en*}"
	{
		echo "[Match]"
		echo "Name=${NET_MATCH} en* eth*"
		echo ""
		echo "[Link]"
		echo "RequiredForOnline=no"
		echo ""
		echo "[Network]"
		[ "$Network4Config" = "isDHCP" ] && echo "DHCP=ipv4"
		echo "Address=${ip6Addr}/${actualIp6Prefix}"
		[ -n "$ip6Gate" ] && echo "Gateway=${ip6Gate}"
		[ -n "$ip6DNS1" ] && echo "DNS=${ip6DNS1}"
		[ -n "$ip6DNS2" ] && echo "DNS=${ip6DNS2}"
	} >/mnt/etc/systemd/network/10-offline-net.network
else
	cat >/mnt/etc/systemd/network/10-offline-net.network <<'EOF'
[Match]
Name=en* eth* ens* enp* eno*

[Link]
RequiredForOnline=no

[Network]
DHCP=yes
EOF
fi

# Static resolv.conf fallback (if static DNS provided)
if [ -n "$ipDNS1" ] || [ -n "$ip6DNS1" ]; then
	if [ ! -L /mnt/etc/resolv.conf ]; then
		true >/mnt/etc/resolv.conf
		[ -n "$ipDNS1" ] && echo "nameserver ${ipDNS1}" >>/mnt/etc/resolv.conf
		[ -n "$ipDNS2" ] && echo "nameserver ${ipDNS2}" >>/mnt/etc/resolv.conf
		[ -n "$ip6DNS1" ] && echo "nameserver ${ip6DNS1}" >>/mnt/etc/resolv.conf
		[ -n "$ip6DNS2" ] && echo "nameserver ${ip6DNS2}" >>/mnt/etc/resolv.conf
	fi
fi

# Disable unattended-upgrades online check on air-gapped install
rm -f /mnt/etc/systemd/system/multi-user.target.wants/unattended-upgrades.service

# Optional: Custom .bashrc from offline bundle
if [ -f /offline/templates/debian/.bashrc ]; then
	cp -f /offline/templates/debian/.bashrc /mnt/root/.bashrc
fi

# Optional: BBR optimization (--bbr)
if [ "$enableBBR" = "1" ]; then
	mkdir -p /mnt/etc/sysctl.d
	[ -f /offline/templates/debian/99-sysctl.conf ] && cp -f /offline/templates/debian/99-sysctl.conf /mnt/etc/sysctl.d/99-sysctl.conf
	cat >>/mnt/etc/sysctl.d/99-sysctl.conf <<'BBREOF'

# --- Core: BBR + fq ---
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
BBREOF
fi

# Optional: Dynamic MOTD (--motd)
if [ "$setMotd" = "1" ] && [ -d /offline/templates/debian/updatemotd ]; then
	rm -rf /mnt/etc/update-motd.d /mnt/etc/motd
	mkdir -p /mnt/etc/update-motd.d
	cp -f /offline/templates/debian/updatemotd/* /mnt/etc/update-motd.d/
	chmod a+x /mnt/etc/update-motd.d/*
fi

# Optional: Kernel boot parameters (--setipv6 0 / --netdevice-unite)
EXTRA_KARGS=""
[ "$setInterfaceName" = "1" ] && EXTRA_KARGS="$EXTRA_KARGS net.ifnames=0 biosdevname=0"
[ "$setIPv6" = "0" ] && EXTRA_KARGS="$EXTRA_KARGS ipv6.disable=1"
if [ -n "$EXTRA_KARGS" ]; then
	sed -ri "s|(GRUB_CMDLINE_LINUX=\"[^\"]*)\"|\1${EXTRA_KARGS}\"|" /mnt/etc/default/grub
	if [ -f /mnt/boot/grub/grub.cfg ]; then
		sed -ri "s|(linux[[:space:]]+/boot/vmlinuz[^\n]*)|\1${EXTRA_KARGS}|g" /mnt/boot/grub/grub.cfg
	fi
fi

# Cleanly unmount and reboot into freshly installed Debian!
sync
umount /mnt
kpartx -dv "$loopDevice" >/dev/null 2>&1 || true
losetup -d "$loopDevice" >/dev/null 2>&1 || true

echo "[Success] Offline Debian installation complete on $IncDisk. Rebooting..."
sleep 2
exec reboot
