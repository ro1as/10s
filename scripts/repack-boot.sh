#!/usr/bin/env bash
# ==========================================================================
#  用法：
#    ./scripts/repack-boot.sh boot-source.img Image.gz boot.img
#    ./scripts/repack-boot.sh                     # 全自动：自动找原始 boot.img 和编译产物
#
#  做三件事：解包原始 boot.img → 换上刚编出来的内核 → 原参数重新打包
# ==========================================================================
set -euo pipefail

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[1;32m✓ %s\033[0m\n' "$*"; }
warn() { printf '    \033[1;33m! %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31m==> 中止：%s\033[0m\n' "$*" >&2; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${WORKDIR:=$ROOT/work}"
TOOLS="$WORKDIR/img_repack_tools"

# ---------------------------------------------------------------- 参数
BOOT_SRC="${1:-}"
if [ -z "$BOOT_SRC" ]; then
  for c in "$ROOT/boot-source.img" "$WORKDIR/boot-source.img" "$ROOT/boot.img"; do
    if [ -f "$c" ]; then BOOT_SRC=$c; break; fi
  done
fi
[ -n "$BOOT_SRC" ] && [ -f "$BOOT_SRC" ] || die "找不到原始 boot.img，请把手机原包里的 boot.img 重命名为 boot-source.img 放到项目根目录"

KERNEL_IMG="${2:-}"
if [ -z "$KERNEL_IMG" ]; then
  BOOTDIR="$(ls -d "$WORKDIR"/*/out/arch/arm64/boot 2>/dev/null | head -1 || true)"
  [ -n "$BOOTDIR" ] || die "找不到编译产物目录，请先编译或手动传入内核镜像路径"
  # 优先 Image.gz-dtb（如果原始镜像的内核段带 dtb），否则 Image.gz，最后 Image
  for f in Image.gz-dtb Image.gz Image; do
    if [ -f "$BOOTDIR/$f" ]; then KERNEL_IMG="$BOOTDIR/$f"; break; fi
  done
fi
[ -f "$KERNEL_IMG" ] || die "找不到内核镜像：$KERNEL_IMG"

OUTPUT="${3:-$ROOT/boot.img}"

# ---------------------------------------------------------------- 工具
log "准备 IMG 解包/打包工具"
if [ ! -f "$TOOLS/unpack_bootimg.py" ]; then
  mkdir -p "$WORKDIR"
  rm -rf "$TOOLS"
  if ! git clone --depth=1 -b master-kernel-build-2022 \
        https://android.googlesource.com/platform/system/tools/mkbootimg "$TOOLS" >/dev/null 2>&1; then
    warn "google 源不可用，改用 GitHub 镜像"
    git clone --depth=1 https://github.com/LineageOS/android_system_tools_mkbootimg "$TOOLS" >/dev/null 2>&1 \
      || die "解包工具下载失败"
  fi
fi
ok "$TOOLS"

# ---------------------------------------------------------------- 解包
log "解包 $BOOT_SRC"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
if ! python3 "$TOOLS/unpack_bootimg.py" --boot_img "$BOOT_SRC" --format mkbootimg --out "$TMP" > "$TMP/args.txt"; then
  die "解包失败：$BOOT_SRC 可能不是完整的 boot.img（下载不完整？）"
fi
ok "原始镜像参数：$(tr '\n' ' ' < "$TMP/args.txt" | cut -c1-140)…"

# ---------------------------------------------------------------- 判定内核段格式
log "判断原始 boot.img 的内核段格式"
SRC_KERNEL="$TMP/kernel"
ORIG_VER="$(strings -a "$SRC_KERNEL" | grep -m1 -oE 'Linux version [^ ]+' | sed 's/Linux version //' || true)"
[ -n "$ORIG_VER" ] || ORIG_VER="$(python3 - "$SRC_KERNEL" <<'PY'
import sys, gzip, io
data = open(sys.argv[1], 'rb').read()
if data[:2] == b'\x1f\x8b':
    d = gzip.GzipFile(fileobj=io.BytesIO(data)).read()
    for tok in d.split(b'\x00'):
        if b'Linux version ' in tok:
            print(tok.split(b'Linux version ')[1].split(b' ')[0].decode()); break
PY
)"

NEED_KERNEL_FORMAT="$(python3 - "$SRC_KERNEL" <<'PY'
import sys, zlib
data = open(sys.argv[1], 'rb').read()
if data[:2] == b'\x1f\x8b':
    obj = zlib.decompressobj(16 + zlib.MAX_WBITS)   # 16 = 自动识别 gzip 头
    obj.decompress(data)
    print('Image.gz-dtb' if obj.unused_data else 'Image.gz')
else:
    print('Image')
PY
)"
ok "原始内核段：$NEED_KERNEL_FORMAT，版本串：${ORIG_VER:-未知}"

BASE_KERNEL="$(basename "$KERNEL_IMG")"
if [ "$NEED_KERNEL_FORMAT" != "$BASE_KERNEL" ]; then
  warn "原始镜像内核段是 $NEED_KERNEL_FORMAT，现在要写入的是 $BASE_KERNEL"
  warn "两者结构不同可能导致无法开机；确认编译产物里有 $NEED_KERNEL_FORMAT 就手动指定它"
fi

# ---------------------------------------------------------------- 替换内核并重打包
log "写入新内核并重打包"
cp -f "$KERNEL_IMG" "$SRC_KERNEL"
# 参数里 cmdline 带空格，必须走 shlex 解析，不能直接 $(cat args.txt) 展开
python3 - "$TOOLS" "$TMP/args.txt" "$OUTPUT" <<'PY'
import sys, shlex, subprocess
tools, args_file, out = sys.argv[1], sys.argv[2], sys.argv[3]
args = shlex.split(open(args_file).read())
cmd = [sys.executable, tools + '/mkbootimg.py'] + args + ['-o', out]
sys.exit(subprocess.run(cmd).returncode)
PY
[ -f "$OUTPUT" ] || die "重打包失败，没有生成 $OUTPUT"

NEW_VER="$(ls "$WORKDIR"/*/out/include/config/kernel.release 2>/dev/null | head -1 || true)"
NEW_VER="$(cat "$NEW_VER" 2>/dev/null || echo 未知)"

log "完成"
ok "输出文件：$OUTPUT（$(du -h "$OUTPUT" | cut -f1)）"
echo "    原始内核版本：${ORIG_VER:-未知}"
echo "    新内核版本：  $NEW_VER"
if [ -n "$ORIG_VER" ] && [ "$ORIG_VER" != "$NEW_VER" ] && [ "$NEW_VER" != "未知" ]; then
  warn "两者版本串不一致，/vendor 下的闭源模块可能加载失败（WiFi/相机/指纹异常）"
  warn "解决：用 KERNEL_LOCALVERSION=${ORIG_VER#4.19.113-perf} 重编一次，再重新打包"
fi
echo
echo "    刷入（先只试 boot，别急着刷别的分区）："
echo "      adb reboot bootloader"
echo "      fastboot boot boot.img        # 先内存启动验证，能开机再往下走"
echo "      fastboot flash boot boot.img"
