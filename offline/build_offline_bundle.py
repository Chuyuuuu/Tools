#!/usr/bin/env python3
"""
Build a 100% self-contained offline bundle for leitbogioro/Tools (InstallNET.sh).

Downloads:
  - Alpine Linux netboot kernel, initramfs, and modloop (x86_64, virt flavor by default)
  - Complete signed local Alpine APK repository (main + community) with all
    transitive dependencies required for:
      * Booting Alpine RAM OS (alpine-base, openrc, alpine-conf, mkinitfs, linux-virt)
      * Full offline Alpine disk install (grub, grub-bios, grub-efi, efibootmgr,
        openssh, dhcpcd, chrony, tzdata, bash, coreutils, e2fsprogs, dosfstools,
        util-linux, lsblk, sfdisk, bind-tools, curl, wget, vim, net-tools, lsof,
        fail2ban, etc.)
      * Full offline DD engine for any OS image (hdparm, multipath-tools, kpartx,
        xz, gzip, zstd, ntfs-3g, fuse, parted, tar, openssl)
  - Static busybox binary (from Alpine busybox-static) as host fallback tool
"""

import argparse
import concurrent.futures
import hashlib
import io
import json
import os
import shutil
import stat
import sys
import tarfile
import urllib.request
import zlib
from datetime import datetime, timezone
from pathlib import Path

DEFAULT_MIRROR = "https://dl-cdn.alpinelinux.org/alpine"
DEFAULT_BRANCH = "v3.25"
DEFAULT_ARCH = "x86_64"
DEFAULT_FLAVOR = "virt"

PREFER_PROVIDERS = {
    "cmd:sh": "busybox-binsh",
    "/bin/sh": "busybox-binsh",
    "init": "openrc",
    "openssh-server": "openssh-server",
    "openssh-sftp-server": "openssh-sftp-server",
    "dns-client": "bind-tools",
    "ca-certificates-bundle": "ca-certificates-bundle",
    "so:libcrypto.so.3": "libcrypto3",
    "so:libssl.so.3": "libssl3",
    "linux-firmware-any": "linux-firmware-none",
    "mta": "busybox",
}

ROOT_PACKAGES_BASE = [
    # Core Alpine diskless & setup-disk
    "alpine-base",
    "alpine-conf",
    "alpine-baselayout",
    "openrc",
    "apk-tools",
    "busybox",
    "busybox-binsh",
    "busybox-openrc",
    "busybox-mdev-openrc",
    "busybox-suid",
    "musl-utils",
    "linux-firmware-none",
    "mkinitfs",
    "grub",
    "grub-bios",
    "grub-efi",
    "efibootmgr",
    "syslinux",
    # Networking, SSH, Time, Shell, Utilities (used by alpineInit.sh)
    "openssh",
    "openssh-server",
    "dhcpcd",
    "chrony",
    "tzdata",
    "kbd-bkeymaps",
    "bash",
    "coreutils",
    "grep",
    "sed",
    "gawk",
    "findutils",
    "iproute2",
    "ca-certificates",
    "bind-tools",
    "curl",
    "wget",
    "e2fsprogs",
    "e2fsprogs-extra",
    "dosfstools",
    "lsblk",
    "blkid",
    "sfdisk",
    "lsof",
    "net-tools",
    "util-linux",
    "util-linux-misc",
    "vim",
    # DD engine tools (ubuntuInit.sh, RHELinit.sh, windowsInit.sh, ddInit.sh)
    "hdparm",
    "multipath-tools",
    "kpartx",
    "xz",
    "gzip",
    "zstd",
    "ntfs-3g",
    "fuse",
    "parted",
    "tar",
    "openssl",
    "losetup",
    "mount",
    "umount",
    "file",
    "fail2ban",
]


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def download_file(url: str, dest: Path, retries: int = 3) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    for attempt in range(1, retries + 1):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "Tools-Offline-Builder/1.0"})
            with urllib.request.urlopen(req, timeout=60) as resp, open(tmp, "wb") as out:
                shutil.copyfileobj(resp, out)
            os.replace(tmp, dest)
            return
        except Exception as exc:
            if attempt == retries:
                raise RuntimeError(f"Failed to download {url}: {exc}") from exc


def strip_op(tok: str) -> str:
    for op in (">=", "<=", "=", ">", "<", "~"):
        if op in tok:
            tok = tok.split(op)[0]
    return tok


def parse_apkindex(idx_path: Path, repo: str, pkgs: dict, provides: dict) -> None:
    with tarfile.open(idx_path, "r:gz") as tf:
        data = tf.extractfile("APKINDEX").read().decode("utf-8", errors="replace")
    for block in data.strip().split("\n\n"):
        d = {"repo": repo, "D": [], "p": [], "i": ""}
        for line in block.splitlines():
            if ":" not in line:
                continue
            k, v = line.split(":", 1)
            if k in ("D", "p"):
                d[k] = v.split()
            else:
                d[k] = v
        name = d["P"]
        pkgs[name] = d
        provides.setdefault(name, []).append(name)
        for p in d["p"]:
            tok = strip_op(p)
            provides.setdefault(tok, []).append(name)


def resolve_closure(roots: list, pkgs: dict, provides: dict) -> tuple:
    selected = set()
    selected_provides = set()
    queue = list(roots)
    missing = []

    def add_selected(name: str):
        selected.add(name)
        selected_provides.add(name)
        for p in pkgs[name]["p"]:
            selected_provides.add(strip_op(p))

    def pick(tok: str):
        # Always prefer highest provider_priority (k:) across all providers (matching apk-tools)
        if tok in PREFER_PROVIDERS and PREFER_PROVIDERS[tok] in pkgs:
            return PREFER_PROVIDERS[tok]
        if tok in provides:
            cands = sorted(
                provides[tok],
                key=lambda n: (
                    -int(pkgs[n].get("k", "0") or "0"),
                    0 if n == tok else 1,
                    0 if pkgs[n]["repo"] == "main" else 1,
                    len(n),
                    n,
                ),
            )
            return cands[0]
        if tok in pkgs:
            return tok
        return None

    def drain_queue():
        added_any = False
        while queue:
            req = queue.pop(0)
            if req.startswith("!"):
                continue
            tok = strip_op(req)
            chosen = pick(tok)
            if not chosen:
                missing.append(tok)
                continue
            if chosen in selected:
                continue
            add_selected(chosen)
            added_any = True
            for dep in pkgs[chosen]["D"]:
                queue.append(dep)
        return added_any

    drain_queue()
    # Iteratively include install_if packages (matching both package names and virtual provides)
    changed = True
    while changed:
        changed = False
        for name, d in pkgs.items():
            if name in selected or not d.get("i"):
                continue
            if any(
                name.endswith(sfx)
                for sfx in ("-doc", "-lang", "-bash-completion", "-zsh-completion", "-fish-completion")
            ):
                continue
            conds = d["i"].split()
            pos = [strip_op(c) for c in conds if not c.startswith("!")]
            neg = [strip_op(c[1:]) for c in conds if c.startswith("!")]
            if pos and all(c in selected_provides for c in pos) and not any(c in selected_provides for c in neg):
                add_selected(name)
                changed = True
                for dep in d["D"]:
                    queue.append(dep)
        if drain_queue():
            changed = True

    return selected, sorted(set(missing))


def extract_busybox_static(apk_path: Path, dest_bin: Path) -> bool:
    raw = apk_path.read_bytes()
    off = 0
    while off < len(raw):
        dec = zlib.decompressobj(16 + zlib.MAX_WBITS)
        out = dec.decompress(raw[off:])
        consumed = len(raw[off:]) - len(dec.unused_data)
        if consumed <= 0:
            break
        off += consumed
        try:
            with tarfile.open(fileobj=io.BytesIO(out), mode="r:") as tf:
                for m in tf.getmembers():
                    if m.name in ("bin/busybox.static", "./bin/busybox.static"):
                        dest_bin.parent.mkdir(parents=True, exist_ok=True)
                        with tf.extractfile(m) as src, open(dest_bin, "wb") as dst:
                            shutil.copyfileobj(src, dst)
                        dest_bin.chmod(dest_bin.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
                        return True
        except Exception:
            pass
    return False


def main() -> int:
    ap = argparse.ArgumentParser(description="Build 100% offline bundle for Tools/InstallNET.sh")
    ap.add_argument("--repo-root", default=str(Path(__file__).resolve().parent.parent), help="Path to Tools git repo")
    ap.add_argument("--out-dir", required=True, help="Output directory for assembled offline bundle")
    ap.add_argument("--tarball", default="", help="Optional path to write compressed .tar.gz release archive")
    ap.add_argument("--mirror", default=DEFAULT_MIRROR, help="Alpine Linux mirror URL")
    ap.add_argument("--branch", default=DEFAULT_BRANCH, help="Alpine branch (e.g. v3.25)")
    ap.add_argument("--arch", default=DEFAULT_ARCH, help="CPU architecture (x86_64 or aarch64)")
    ap.add_argument("--flavor", default=DEFAULT_FLAVOR, choices=("virt", "lts"), help="Alpine kernel flavor")
    ap.add_argument("--debian-image", default="", help="Optional path to local Debian raw.xz image to bundle")
    ap.add_argument("--debian-version", default="13", help="Debian major version label (default: 13)")
    ap.add_argument("--workers", type=int, default=8, help="Parallel download threads")
    args = ap.parse_args()

    repo_root = Path(args.repo_root).resolve()
    out_dir = Path(args.out_dir).resolve()
    offline_dir = out_dir / "offline"
    alpine_dir = offline_dir / "alpine"
    netboot_dir = alpine_dir / "netboot" / args.arch
    apk_repo_dir = alpine_dir / "repo" / args.branch

    out_dir.mkdir(parents=True, exist_ok=True)
    netboot_dir.mkdir(parents=True, exist_ok=True)

    print(f"==> Building offline bundle: Alpine {args.branch} ({args.arch}, {args.flavor})")

    # 1. Download Alpine netboot files
    netboot_base = f"{args.mirror}/{args.branch}/releases/{args.arch}/netboot"
    netboot_files = [
        f"vmlinuz-{args.flavor}",
        f"initramfs-{args.flavor}",
        f"modloop-{args.flavor}",
    ]
    for fn in netboot_files:
        dest = netboot_dir / fn
        if dest.exists() and dest.stat().st_size > 0:
            print(f"  [cached] {fn} ({dest.stat().st_size / 1024 / 1024:.2f} MB)")
        else:
            print(f"  [fetch]  {netboot_base}/{fn}")
            download_file(f"{netboot_base}/{fn}", dest)
            print(f"           -> {dest.stat().st_size / 1024 / 1024:.2f} MB")

    # 2. Download signed APKINDEX.tar.gz for main & community
    pkgs = {}
    provides = {}
    for comp in ("main", "community"):
        idx_dest = apk_repo_dir / comp / args.arch / "APKINDEX.tar.gz"
        idx_url = f"{args.mirror}/{args.branch}/{comp}/{args.arch}/APKINDEX.tar.gz"
        print(f"  [fetch]  {idx_url}")
        download_file(idx_url, idx_dest)
        parse_apkindex(idx_dest, comp, pkgs, provides)

    # 3. Resolve full transitive dependency closure
    roots = list(ROOT_PACKAGES_BASE) + [f"linux-{args.flavor}", "busybox-static"]
    existing_roots = [r for r in roots if r in pkgs or r in provides]
    skipped_roots = [r for r in roots if r not in pkgs and r not in provides]
    if skipped_roots:
        print(f"  [note]   Skipped unavailable root names: {skipped_roots}")

    selected, missing = resolve_closure(existing_roots, pkgs, provides)
    if missing:
        print(f"  [WARN]   Unresolved tokens: {missing}", file=sys.stderr)

    # 4. Download all selected .apk packages in parallel
    download_jobs = []
    for name in sorted(selected):
        d = pkgs[name]
        comp = d["repo"]
        fname = f"{name}-{d['V']}.apk"
        dest = apk_repo_dir / comp / args.arch / fname
        url = f"{args.mirror}/{args.branch}/{comp}/{args.arch}/{fname}"
        if not (dest.exists() and dest.stat().st_size == int(d["S"])):
            download_jobs.append((url, dest, name))

    print(f"==> Downloading {len(download_jobs)}/{len(selected)} APK packages...")
    if download_jobs:
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as ex:
            futs = {ex.submit(download_file, url, dest): name for url, dest, name in download_jobs}
            done = 0
            for fut in concurrent.futures.as_completed(futs):
                fut.result()
                done += 1
                if done % 25 == 0 or done == len(download_jobs):
                    print(f"  progress: {done}/{len(download_jobs)}")

    # 5. Extract static busybox into offline/bin/busybox for minimal hosts
    if "busybox-static" in pkgs:
        bb_d = pkgs["busybox-static"]
        bb_apk = apk_repo_dir / bb_d["repo"] / args.arch / f"busybox-static-{bb_d['V']}.apk"
        bb_out = offline_dir / "bin" / args.arch / "busybox"
        if extract_busybox_static(bb_apk, bb_out):
            print(f"  [bin]    Extracted static busybox -> {bb_out} ({bb_out.stat().st_size / 1024:.1f} KB)")

    # 6. Copy repo scripts & templates into output root (preserving full Tools layout)
    print("==> Copying repository scripts and templates...")
    for item in ("Linux_reinstall", "Force_Modified_BBR", "README.md", "README_OFFLINE.md", "lib.sh"):
        src = repo_root / item
        dst = out_dir / item
        if not src.exists():
            continue
        if src.is_dir():
            if dst.exists():
                shutil.rmtree(dst)
            shutil.copytree(src, dst)
        else:
            shutil.copy2(src, dst)
    # Copy top-level InstallNET.sh convenience symlink/copy and helper
    shutil.copy2(repo_root / "Linux_reinstall" / "InstallNET.sh", out_dir / "InstallNET.sh")
    (out_dir / "InstallNET.sh").chmod(0o755)
    (out_dir / "Linux_reinstall" / "InstallNET.sh").chmod(0o755)

    # 6b. Optionally bundle Debian generic raw.xz disk image
    debian_rel = ""
    if args.debian_image:
        deb_src = Path(args.debian_image).resolve()
        if not deb_src.is_file():
            raise FileNotFoundError(f"Debian image not found: {deb_src}")
        deb_name = deb_src.name
        deb_dst = offline_dir / "images" / deb_name
        deb_dst.parent.mkdir(parents=True, exist_ok=True)
        if not (deb_dst.exists() and deb_dst.stat().st_size == deb_src.stat().st_size):
            print(f"==> Copying Debian {args.debian_version} offline image ({deb_src.stat().st_size / 1024 / 1024:.2f} MB)...")
            shutil.copy2(deb_src, deb_dst)
        else:
            print(f"  [cached] Debian image {deb_name} ({deb_dst.stat().st_size / 1024 / 1024:.2f} MB)")
        debian_rel = f"images/{deb_name}"

    # 7. Write offline/manifest.json & offline/meta.env
    default_os = "debian" if debian_rel else "alpine"
    manifest = {
        "schema_version": 1,
        "built_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "default_os": default_os,
        "alpine_branch": args.branch,
        "arch": args.arch,
        "kernel_flavor": args.flavor,
        "netboot": {
            "vmlinuz": f"alpine/netboot/{args.arch}/vmlinuz-{args.flavor}",
            "initramfs": f"alpine/netboot/{args.arch}/initramfs-{args.flavor}",
            "modloop": f"alpine/netboot/{args.arch}/modloop-{args.flavor}",
        },
        "apk_repo": f"alpine/repo/{args.branch}",
        "apk_package_count": len(selected),
        "static_busybox": f"bin/{args.arch}/busybox",
    }
    if debian_rel:
        manifest["debian"] = {
            "version": args.debian_version,
            "image": debian_rel,
        }
    (offline_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    meta_lines = [
        f"OFFLINE_DEFAULT_OS={default_os}",
        f"OFFLINE_ALPINE_BRANCH={args.branch}",
        f"OFFLINE_ARCH={args.arch}",
        f"OFFLINE_KERNEL_FLAVOR={args.flavor}",
        f"OFFLINE_VMLINUZ=alpine/netboot/{args.arch}/vmlinuz-{args.flavor}",
        f"OFFLINE_INITRAMFS=alpine/netboot/{args.arch}/initramfs-{args.flavor}",
        f"OFFLINE_MODLOOP=alpine/netboot/{args.arch}/modloop-{args.flavor}",
        f"OFFLINE_APK_REPO=alpine/repo/{args.branch}",
        f"OFFLINE_STATIC_BUSYBOX=bin/{args.arch}/busybox",
    ]
    if debian_rel:
        meta_lines.append(f"OFFLINE_DEBIAN_VERSION={args.debian_version}")
        meta_lines.append(f"OFFLINE_DEBIAN_IMAGE={debian_rel}")
    (offline_dir / "meta.env").write_text("\n".join(meta_lines) + "\n", encoding="utf-8")

    # 8. Generate SHA256SUMS for netboot, scripts & optional Debian image
    sums = []
    sum_targets = [
        f"offline/alpine/netboot/{args.arch}/vmlinuz-{args.flavor}",
        f"offline/alpine/netboot/{args.arch}/initramfs-{args.flavor}",
        f"offline/alpine/netboot/{args.arch}/modloop-{args.flavor}",
        "InstallNET.sh",
    ]
    if debian_rel:
        sum_targets.append(f"offline/{debian_rel}")
    for rel in sum_targets:
        p = out_dir / rel
        if p.exists():
            sums.append(f"{sha256_file(p)}  {rel}")
    (offline_dir / "SHA256SUMS").write_text("\n".join(sums) + "\n", encoding="utf-8")

    # Compute total uncompressed size
    total_size = sum(f.stat().st_size for f in out_dir.rglob("*") if f.is_file())
    print(f"==> Bundle ready at {out_dir} ({total_size / 1024 / 1024:.2f} MB uncompressed)")

    if args.tarball:
        tb_path = Path(args.tarball).resolve()
        tb_path.parent.mkdir(parents=True, exist_ok=True)
        top_name = tb_path.name
        for sfx in (".tar.gz", ".tgz"):
            if top_name.endswith(sfx):
                top_name = top_name[: -len(sfx)]
                break
        print(f"==> Packing release archive {tb_path} ...")
        with tarfile.open(tb_path, "w:gz", compresslevel=6) as tf:
            tf.add(out_dir, arcname=top_name)
        print(
            f"==> Archive created: {tb_path} ({tb_path.stat().st_size / 1024 / 1024:.2f} MB, "
            f"sha256={sha256_file(tb_path)})"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
