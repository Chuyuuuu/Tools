# Tools 离线版（100% 完全离线重装 / 本地镜像 DD）

本项目基于 [leitbogioro/Tools](https://github.com/leitbogioro/Tools) 修改与打包，制作成**完全断网可运行、不需要下载任何外部文件**的离线版本。

## 离线版特性

- **零网络依赖（宿主机阶段）**：不执行 `apt/yum/dnf/apk` 联网安装，不请求 GitHub / Gitee / GeoIP / DNS / 外部镜像源；无网口或完全断网环境也可直接运行。
- **零网络依赖（重启后内存引导阶段）**：内置完整 Alpine Linux `v3.25`（`x86_64` / `virt` 内核）引导内核、`initramfs`、`modloop` 及**完整官方签名本地 APK 仓库**（含 `alpine-base`、`linux-virt`、`grub-bios`/`grub-efi`、`openssh`、`dhcpcd`、`chrony`、`tzdata`、`bash`、`kpartx`、`multipath-tools`、`xz`、`gzip`、`zstd`、`ntfs-3g`、`fail2ban` 等全部传递依赖），通过 `apk --no-network` 安装。
- **内置静态 BusyBox 兜底**：自带静态编译的 `x86_64` `busybox`，即使极简宿主机缺少 `cpio`/`gzip`/`xz`/`awk`/`sed` 等工具也可正常打包 `initrd.img`。
- **内置离线云盾 / AliYunDun 清理脚本**：检测到阿里云 `AliYunDun`/`aegis`/`assist-daemon` 时自动离线停止并卸载，不再尝试联网下载 `Fuck_Aliyun.sh`，且自动保护离线包所在目录避免误删。
- **支持完全离线重装 Debian 13 (Trixie)**（`Tools-offline-debian13-x86_64.tar.gz`）：内置官方 Debian 13 `generic-amd64` 镜像（同时支持 BIOS 与 UEFI），重启后在内存环境中写入硬盘、自动扩展根分区，并直接离线配置 root 密码、SSH 端口、静态/DHCP IPv4/IPv6（`systemd-networkd`）、主机名、时区、`--bbr` 与 `--motd`。
- **支持完全离线重装 Alpine Linux**：无需任何额外镜像，解压 Release 包即可一键离线重装全新 Alpine 系统（支持自定义密码、SSH 端口、静态/DHCP IPv4/IPv6、时区、主机名、`--motd`、`--fail2ban`）。
- **支持完全离线本地镜像 DD（任意操作系统）**：支持 `.xz` / `.gz` / `.zst` / `.img` / `.raw` 本地镜像，自动识别压缩格式；支持：
  - **内存模式（`--dd-ram`）**：将本地镜像打包进 `initrd.img` 内存盘，覆盖主系统盘（`/dev/sda` 等）时无需第二块硬盘；
  - **第二块盘 / U盘直读模式（`--dd-device`）**：直接从非目标磁盘/U盘流式写入，不受内存容量限制（适合大体积镜像如 Windows）。
- **内置所有辅助脚本与模板**：`alpineInit.sh`、`ubuntuInit.sh`、`RHELinit.sh`、`windowsInit.sh`、`ddInit.sh`、网络模板、Cloud-Init 配置、`SetupComplete.bat`、MOTD 等全部本地加载。

---

## 快速使用（Release 离线包）

从本仓库的 [Releases](../../releases) 下载 `Tools-offline-x86_64.tar.gz`，拷入目标 Linux 服务器（`x86_64` / `amd64`，需 `root` 权限且存在 GRUB），解压后即可完全断网使用：

```bash
tar -xzf Tools-offline-x86_64.tar.gz
cd Tools-offline-x86_64
```

> 当脚本同级目录存在 `offline/meta.env` 时，**自动启用离线模式**（也可显式指定 `--offline`；如需临时使用原版联网模式，可传 `--online`）。

### 0. 完全离线重装 Debian 13（使用 Debian 离线版包）

下载 Release 中的 `Tools-offline-debian13-x86_64.tar.gz`（约 459 MB，内含 Debian 13 官方 `generic-amd64` 镜像 + 完整离线引导环境），解压后直接运行：

```bash
tar -xzf Tools-offline-debian13-x86_64.tar.gz
cd Tools-offline-debian13-x86_64

bash InstallNET.sh --offline -debian -pwd 'YourStrongPassword' -port 22 -timezone 'Asia/Shanghai' --bbr --motd
reboot
```

> - 默认支持 BIOS 与 UEFI 双启动，自动扩展 GPT 根分区占满整块目标硬盘；
> - 也可手动指定静态 IP：`--ip-addr 192.168.1.10 --ip-mask 24 --ip-gate 192.168.1.1`（通过原生 `systemd-networkd` 生效）；
> - 建议内存 >= 1 GB 且 `/boot` 剩余空间 >= 500 MB（如 `/boot` 较小，可将镜像放第二块盘使用 `--dd-device`）。

### 1. 完全离线重装 Alpine Linux

```bash
bash InstallNET.sh --offline -alpine -pwd 'YourStrongPassword' -port 22 -timezone 'Asia/Shanghai'
reboot
```

常用可选参数：
- `-pwd '密码'`：设置 root 密码（默认 `LeitboGi0ro`）
- `-port 22`：设置 SSH 端口（默认沿用当前系统 SSH 端口）
- `-hostname 'my-server'`：设置主机名
- `-timezone 'Asia/Shanghai'`：设置时区（默认读取本机时区或 `UTC`）
- `--motd`：启用系统状态 MOTD（离线模式下自动读取本机网卡 IP，不请求公网）
- `--ip-addr 192.168.1.10 --ip-mask 24 --ip-gate 192.168.1.1`：手动指定静态 IPv4

### 2. 完全离线 DD 任意本地镜像（Debian / Ubuntu / Rocky / OpenWrt / 自定义镜像等）

#### 方式 A：镜像在当前系统盘上（自动 / 强制使用内存模式 `--dd-ram`）

```bash
# 支持 .xz / .gz / .zst / .raw / .img，自动识别格式
bash InstallNET.sh --offline -dd /root/debian-12-amd64.img.xz --dd-ram
reboot
```

> 内存模式需要物理内存大于 `镜像大小 + 384 MB`，且 `/boot` 分区剩余空间足以容纳 `vmlinuz + initrd.img`。

#### 方式 B：镜像在第二块硬盘 / 数据盘 / U 盘上（不占内存，适合大镜像）

```bash
bash InstallNET.sh --offline --dd-device /dev/sdb1:/images/windows11.xz
reboot
```

> 若 `-dd /mnt/data/os.img.xz` 所在分区位于非目标系统盘，脚本也会自动识别为 `device` 直读模式。

### 3. 结合本地 Cloud 镜像离线重装 Ubuntu / Rocky / AlmaLinux / Windows

同时注入本地 Cloud-Init / Windows 静态网络及 SSH/密码配置：

```bash
# Ubuntu 本地云镜像（离线自动跳过首次启动 apt 联网安装）
bash InstallNET.sh --offline -ubuntu 24.04 -dd /root/noble-server-cloudimg-amd64.xz -pwd 'YourPassword' -port 22

# Rocky / AlmaLinux 本地云镜像
bash InstallNET.sh --offline -rocky 9 --cloudimage -dd /root/Rocky-9-GenericCloud.latest.x86_64.xz -pwd 'YourPassword'

# Windows 本地 DD 镜像（推荐放在第二块盘使用 --dd-device）
bash InstallNET.sh --offline -windows 11 --dd-device /dev/sdb1:/images/win11.xz
```

### 4. 仅生成离线引导文件（不修改本机 GRUB）

```bash
bash InstallNET.sh --offline --loader -alpine
# 生成文件位于 /root/loader/vmlinuz 与 /root/loader/initrd.img
```

---

## 自行重新构建离线包与验证

本仓库源码不包含大体积二进制文件，随时可用内置构建脚本重新构建最新版本：

```bash
# 构建离线包与发布压缩包
python3 offline/build_offline_bundle.py \
  --out-dir ./dist/Tools-offline-x86_64 \
  --tarball ./dist/Tools-offline-x86_64.tar.gz

# 在 Docker (--network=none) 完全断网环境中端到端验证
bash offline/verify_offline.sh ./dist/Tools-offline-x86_64
```

## 校验完整性

```bash
sha256sum -c offline/SHA256SUMS
```
