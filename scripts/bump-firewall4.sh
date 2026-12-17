#!/bin/bash
# ================================================================
# bump-firewall4.sh —— 把源码里的 firewall4 升到「WireGuard 流量可进软件流表」的版本
#
# 背景：
#   AN7581 的 NPU / PPE 不做 WireGuard 加解密，隧道流量只能由 CPU 转发。
#   旧版 firewall4 生成流表时只列区域所在的物理设备，wg0 这类三层设备
#   永远不在列表里，经 WireGuard 的流因此一直走传统转发路径。
#   openwrt/firewall4 在 2026-11-08 合入修复（PR #116）：区域网络的三层设备
#   也被列进流表，WireGuard 流从此走软件快速路径（加解密仍在 CPU）。
#
# 做法：
#   1) 改 package/network/config/firewall4/Makefile 的源码版本；
#   2) 修正 ponwrt 自带的全锥形 NAT 补丁：它改 /etc/config/firewall 时引用的
#      两行注释已被上游删掉，新版上第一个 hunk 会失败；
#   3) 下载新版源码，把 fw4 的全部补丁按编译顺序试打一遍，打不上就直接失败，
#      不让问题拖到几百分钟后的编译阶段才暴露。
#
# 用法（在 ponwrt 源码根目录）：
#   PONWRT_DIR=. bash bump-firewall4.sh
# ================================================================

set -euo pipefail

PONWRT_DIR="${PONWRT_DIR:-.}"
FW4_DIR="$PONWRT_DIR/package/network/config/firewall4"
FW4_MK="$FW4_DIR/Makefile"
FW4_PATCH_DIR="$FW4_DIR/patches"

# 目标版本：openwrt/firewall4 master，2026-11-08（含 WireGuard 流表修复）
FW4_DATE="2026-11-08"
FW4_COMMIT="3722eadc088c3ab81389596ca9796112b436583a"
FW4_SNAPSHOT="https://codeload.github.com/openwrt/firewall4/tar.gz/$FW4_COMMIT"
# 新版 fw4.uc 里才有的标识符，用来确认下载到的确实是修复后的版本
FW4_MARKER="related_l3devs"

err() { echo "::error::$*"; exit 1; }

[ -f "$FW4_MK" ] || err "未找到 $FW4_MK，源码结构与预期不符"
[ -d "$FW4_PATCH_DIR" ] || err "未找到 $FW4_PATCH_DIR"

# ---------------------------------------------------------------
# 0. 已经是修复版本（含更新的）就不动
#    日期都是 YYYY-MM-DD，按字符串比较即可
# ---------------------------------------------------------------
cur_date="$(sed -n 's/^PKG_SOURCE_DATE:=//p' "$FW4_MK" | head -1)"
cur_rev="$(sed -n 's/^PKG_SOURCE_VERSION:=//p' "$FW4_MK" | head -1)"
echo "当前 firewall4: $cur_date / $cur_rev"

if [ -z "$cur_date" ]; then
  err "无法从 Makefile 读出 PKG_SOURCE_DATE，拒绝盲目修改"
fi
if [ "$cur_rev" = "$FW4_COMMIT" ] || [[ "$cur_date" > "$FW4_DATE" ]]; then
  echo "✅ firewall4 已是 $FW4_DATE 之后的版本，无需升级"
  exit 0
fi

# ---------------------------------------------------------------
# 1. 改版本。镜像哈希置 skip：换 commit 后旧哈希必然不匹配
# ---------------------------------------------------------------
sed -i -E \
  -e "s|^PKG_SOURCE_DATE:=.*|PKG_SOURCE_DATE:=$FW4_DATE|" \
  -e "s|^PKG_SOURCE_VERSION:=.*|PKG_SOURCE_VERSION:=$FW4_COMMIT|" \
  -e "s|^PKG_MIRROR_HASH:=.*|PKG_MIRROR_HASH:=skip|" \
  "$FW4_MK"

echo "✅ firewall4 版本 -> $FW4_DATE / $FW4_COMMIT"
grep -nE "^PKG_(SOURCE_DATE|SOURCE_VERSION|MIRROR_HASH)" "$FW4_MK"

# ---------------------------------------------------------------
# 2. 修正全锥形 NAT 补丁
#    补丁里针对 root/etc/config/firewall 的 hunk 引用了两行上下文：
#        # Uncomment this line to disable ipv6 rules
#        #	option disable_ipv6	1
#    上游在 2026-11-02 的提交里删掉了这两行，hunk 因此打不上。
#    这里把这两行上下文从补丁里去掉，并把 hunk 头的新旧行数各减 2。
#    只改 diff 目标文件是 root/etc/config/firewall 的那一段，别的文件不碰。
# ---------------------------------------------------------------
fixed=0
for p in "$FW4_PATCH_DIR"/*.patch; do
  [ -f "$p" ] || continue
  grep -q "^ # Uncomment this line to disable ipv6 rules" "$p" || continue
  grep -q "^--- a/root/etc/config/firewall$" "$p" || continue

  tmp="$(mktemp)"
  awk '
    BEGIN { target = 0; hdr = ""; removed = 0; nbody = 0 }
    # 一个 hunk 的正文先缓存，等数完被删掉的上下文行后，连同修正过的头一起输出
    function flush_hunk(    pos, seg, o, n, i) {
      if (hdr != "") {
        if (removed > 0 && (pos = match(hdr, /-[0-9]+,[0-9]+ \+[0-9]+,[0-9]+/)) > 0) {
          seg = substr(hdr, pos, RLENGTH)
          split(seg, o, " ")
          split(o[1], n, ",");  n[2] -= removed;  o[1] = n[1] "," n[2]
          split(o[2], n, ",");  n[2] -= removed;  o[2] = n[1] "," n[2]
          hdr = substr(hdr, 1, pos - 1) o[1] " " o[2] substr(hdr, pos + RLENGTH)
        }
        print hdr
        for (i = 1; i <= nbody; i++) print body[i]
      }
      hdr = ""; removed = 0; nbody = 0
    }
    /^--- / { flush_hunk(); target = ($0 == "--- a/root/etc/config/firewall"); print; next }
    /^@@ /  { flush_hunk(); hdr = $0; next }
    {
      # hunk 之外的行（邮件头、+++ b/ 行、空行、diffstat）原样输出
      if (hdr == "") { print; next }
      if (target && \
          ($0 ~ /^ # Uncomment this line to disable ipv6 rules[ \t]*$/ || \
           $0 ~ /^ #[ \t]*option[ \t]+disable_ipv6[ \t]+1[ \t]*$/)) {
        removed++
        next
      }
      body[++nbody] = $0
    }
    END { flush_hunk() }
  ' "$p" > "$tmp"

  if [ ! -s "$tmp" ]; then
    rm -f "$tmp"
    err "修正补丁失败，输出为空: $p"
  fi
  mv "$tmp" "$p"
  fixed=$((fixed + 1))
  echo "✅ 已修正补丁中 /etc/config/firewall 的 hunk: $(basename "$p")"
done
if [ "$fixed" -eq 0 ]; then
  echo "ℹ 没有补丁需要修正（源码里的全锥形补丁结构可能与 pbs05/ponwrt 不同），由下面的试打校验把关"
fi

# ---------------------------------------------------------------
# 3. 试打校验：下载目标版本源码，按编译顺序打全部补丁
#    OpenWrt 编译时打补丁用的是 patch -p1 -N -F3，这里保持一致
# ---------------------------------------------------------------
echo "下载 firewall4 源码用于试打: $FW4_SNAPSHOT"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

curl -fsSL --retry 3 --connect-timeout 20 -o "$work/fw4.tar.gz" "$FW4_SNAPSHOT" \
  || err "下载 firewall4 源码失败（网络问题或 $FW4_COMMIT 不存在）"
# 用相对路径解压：绝对路径里若带盘符（C:），GNU tar 会把它当成远程主机
( cd "$work" && tar -xzf fw4.tar.gz ) || err "解压 firewall4 源码失败"
src="$(find "$work" -mindepth 1 -maxdepth 1 -type d | head -1)"
[ -d "$src/root" ] || err "解压后未找到 root/ 目录，源码包结构异常"

# 确认拿到的是修复后的版本
if ! grep -rq "$FW4_MARKER" "$src/root/usr/share/ucode/fw4.uc" 2>/dev/null; then
  err "下载到的 fw4.uc 里没有 WireGuard 流表修复标识（$FW4_MARKER），目标 commit 不对"
fi
echo "✅ 目标版本包含 WireGuard 流表修复（fw4.uc: $FW4_MARKER）"

failed=0
for p in $(ls "$FW4_PATCH_DIR"/*.patch 2>/dev/null | sort); do
  if patch -d "$src" -p1 -N -F3 --no-backup-if-mismatch --dry-run < "$p" > "$work/patch.log" 2>&1; then
    echo "  ✅ 可应用: $(basename "$p")"
  else
    echo "  ❌ 打不上: $(basename "$p")"
    sed -n '1,12p' "$work/patch.log" | sed 's/^/       /'
    failed=1
  fi
  # 真打一次，后面的补丁才能在前面的结果上继续试
  patch -d "$src" -p1 -N -F3 --no-backup-if-mismatch < "$p" > /dev/null 2>&1 || true
done

if [ "$failed" -ne 0 ]; then
  err "firewall4 升级后有补丁无法应用，继续编译必然失败。可在 workflow 里把 wg_fw4_bump 设为 false 回到源码自带版本"
fi

echo "🎉 firewall4 已升级到 $FW4_DATE / $FW4_COMMIT，全部补丁试打通过"
