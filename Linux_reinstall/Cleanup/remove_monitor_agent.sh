#!/bin/bash
# Offline bundled AliYunDun / Aegis / Aliyun Assist removal script
# Based on Fuck_Aliyun.sh, hardened for 100% offline execution without external downloads.

[[ "$EUID" -ne '0' || $(id -u) != '0' ]] && {
	echo "Error: You must be root to run this script"
	exit 1
}

EXCLUDE_DIR="${OFFLINE_PROTECT_DIR:-}"

var=""
if command -v lsb_release >/dev/null 2>&1; then
	var=$(lsb_release -a 2>/dev/null | grep -i Gentoo || true)
fi
if [ -z "${var}" ] && [ -f /etc/issue ]; then
	var=$(grep -i Gentoo /etc/issue 2>/dev/null || true)
fi

if [ -d "/etc/runlevels/default" ] && [ -n "${var}" ]; then
	LINUX_RELEASE="GENTOO"
else
	LINUX_RELEASE="OTHER"
fi

stop_aegis() {
	if command -v killall >/dev/null 2>&1; then
		for proc in aegis_cli aegis_update AliYunDun AliYunDunMonitor AliHids AliYunDunUpdate assist_daemon assist-daemon; do
			killall -9 "$proc" >/dev/null 2>&1 || true
		done
	fi
	if command -v pkill >/dev/null 2>&1; then
		for pat in assist_daemon assist-daemon 'aliyun' 'AliYunDun' 'AliSecure' 'aegis'; do
			pkill -9 -f "$pat" >/dev/null 2>&1 || true
		done
	fi
	printf "%-40s %40s\n" "Stopping aegis" "[  OK  ]"
}

stop_quartz() {
	command -v killall >/dev/null 2>&1 && killall -9 aegis_quartz >/dev/null 2>&1 || true
	command -v pkill >/dev/null 2>&1 && pkill -9 -f aegis_quartz >/dev/null 2>&1 || true
	printf "%-40s %40s\n" "Stopping quartz" "[  OK  ]"
}

remove_aegis_quartz() {
	if [ -d /usr/local/aegis ]; then
		if command -v systemctl >/dev/null 2>&1; then
			systemctl stop aegis.service >/dev/null 2>&1 || true
			systemctl disable aegis.service >/dev/null 2>&1 || true
		fi
		umount /usr/local/aegis/aegis_debug >/dev/null 2>&1 || true
		rm -rf /usr/local/aegis/*
		rm -rf /usr/local/share/assist-daemon/*
		rm -rf /usr/local/share/aliyun*
		rm -rf /sys/fs/cgroup/devices/system.slice/aegis.service 2>/dev/null || true
	fi
}

uninstall_service() {
	if [ -f "/etc/init.d/aegis" ]; then
		/etc/init.d/aegis stop >/dev/null 2>&1 || true
		/etc/init.d/aegis uninstall >/dev/null 2>&1 || true
		rm -f /etc/init.d/aegis
	fi
	if [ "$LINUX_RELEASE" = "GENTOO" ]; then
		command -v rc-update >/dev/null 2>&1 && rc-update del aegis default >/dev/null 2>&1 || true
		rm -f "/etc/runlevels/default/aegis" >/dev/null 2>&1 || true
	else
		for ((n = 2; n <= 5; n++)); do
			rm -f "/etc/rc${n}.d/S80aegis" "/etc/rc.d/rc${n}.d/S80aegis" 2>/dev/null || true
		done
	fi
}

safe_find_rm() {
	local pattern="$1"
	local extra_prune=()
	if [ -n "$EXCLUDE_DIR" ]; then
		extra_prune=(-path "$EXCLUDE_DIR" -prune -o)
	fi
	find / \
		\( -path /proc -o -path /sys -o -path /dev -o -path /run -o -path /tmp \) -prune -o \
		"${extra_prune[@]}" \
		-iname "$pattern" -print -exec rm -rf {} + 2>/dev/null || true
}

remove_agentwatch() {
	if ps aux 2>/dev/null | grep -v grep | grep -q 'agentwatch'; then
		if command -v systemctl >/dev/null 2>&1; then
			systemctl stop agentwatch.service >/dev/null 2>&1 || true
			systemctl disable agentwatch.service >/dev/null 2>&1 || true
		fi
		safe_find_rm 'agentwatch*'
	fi
}

remove_all_aliyunfiles() {
	if ps aux 2>/dev/null | grep -v grep | grep -qiE 'aliyun|aegis|assist-daemon' || [ -d /usr/local/aegis ] || [ -f /usr/sbin/aliyun-service ]; then
		if command -v systemctl >/dev/null 2>&1; then
			for svc in aliyun-util.service aliyun.service AssistDaemon.service assist-daemon.service ecs_mq.service; do
				systemctl stop "$svc" >/dev/null 2>&1 || true
				systemctl disable "$svc" >/dev/null 2>&1 || true
			done
		fi
		rm -rf /usr/sbin/aliyun-service /usr/sbin/aliyun_installer
		rm -rf /etc/systemd/system/aliyun-util.service /etc/aliyun-util
		rm -rf /etc/systemd/system/multi-user.target.wants/ecs_mq.service
		rm -rf /etc/systemd/system/multi-user.target.wants/aliyun.service
		rm -rf /usr/local/share/assist-daemon /usr/local/aegis

		safe_find_rm '*aliyu*'
		safe_find_rm '*aegis*'
		safe_find_rm '*AliVulfix*'
	fi
}

remove_cloud_monitor() {
	if ps aux 2>/dev/null | grep -v grep | grep -qi 'cloudmonitor' || [ -d /usr/local/cloudmonitor ]; then
		rm -rf /usr/local/cloudmonitor
	fi
}

ban_server_guard() {
	command -v iptables >/dev/null 2>&1 || return 0
	local query_ban
	query_ban=$(iptables -L 2>/dev/null | grep -E '140.205|106.11' || true)
	if [ -z "$query_ban" ]; then
		for net in \
			182.92.157.118 182.92.69.212 182.92.148.207 182.92.1.233 \
			139.129.192.134 139.129.192.106 139.129.192.102 139.129.99.92 \
			140.205.201.0/24 140.205.225.0/24 \
			123.57.10.133 123.56.138.37 \
			121.43.107.176 121.43.107.174 121.42.196.232 121.42.0.0/24 121.41.117.242 121.41.112.148 121.40.130.38 121.0.30.0/24 121.0.19.0/24 \
			120.27.163.18 120.27.162.219 120.27.162.171 120.27.162.151 120.27.47.144 120.27.47.33 120.27.40.113 120.26.216.168 120.26.64.126 120.26.55.211/32 \
			115.29.113.101 115.29.112.222 115.28.203.70 115.28.189.208 115.28.171.22 115.28.26.13 \
			112.126.75.221 112.126.75.174 112.126.74.55 112.126.73.56 112.125.32.0/24 112.124.127.224 112.124.127.64 112.124.127.53 112.124.127.44 112.124.36.187/32 \
			110.75.0.0/16 \
			106.11.228.0/22 106.11.224.0/24 106.11.222.0/23 \
			101.201.220.123 101.201.220.13 101.201.220.98 101.201.220.74 \
			42.156.250.0/24 42.120.0.0/16 42.96.189.63 \
			10.153.174.11 10.153.175.147 10.153.175.146; do
			iptables -I INPUT -s "$net" -j DROP 2>/dev/null || true
		done
	fi
}

rescue_localhost_name() {
	if [ -f /etc/hostname ]; then
		local cur_host
		cur_host=$(cat /etc/hostname 2>/dev/null || true)
		echo "localhost" >/etc/hostname
		if [ -n "$cur_host" ] && [ -f /etc/hosts ]; then
			sed -i "s/${cur_host}/localhost/g" /etc/hosts 2>/dev/null || true
		fi
	fi
}

rm -rf /etc/motd
touch /etc/motd

stop_aegis
umount /usr/local/aegis/aegis_debug >/dev/null 2>&1 || true
stop_quartz
uninstall_service
remove_aegis_quartz
remove_agentwatch
remove_all_aliyunfiles
ban_server_guard
remove_cloud_monitor
rescue_localhost_name

printf "%-40s %40s\n" "Remove AliYunDun/Aegis (offline)" "[  OK  ]"
