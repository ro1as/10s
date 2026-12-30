#!/usr/bin/env bash
# ==========================================================================
#  小米10S（thyme）Linux 4.19 内核 + KernelSU 免交互编译脚本
#  可用于 GitHub Actions，也可在任意 Linux / WSL 机器上直接跑
#
#  最快上手：  ./scripts/build-kernel.sh          （KSU_MODE=auto，树里自带就用自带的）
#  强制注入官方版：KSU_MODE=kprobe ./scripts/build-kernel.sh
#  固定版本串：KERNEL_LOCALVERSION=-g4255a1a ./scripts/build-kernel.sh
# ==========================================================================
set -euo pipefail

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[1;32m✓ %s\033[0m\n' "$*"; }
warn() { printf '    \033[1;33m! %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31m==> 中止：%s\033[0m\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------ 配置项
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${WORKDIR:=$ROOT/work}"

: "${KERNEL_REPO:=https://github.com/MiCode/Xiaomi_Kernel_OpenSource}"
: "${KERNEL_BRANCH:=alioth-r-oss}"
: "${DEFCONFIG:=vendor/thyme_user_defconfig}"

: "${KSU_REPO:=https://github.com/tiann/KernelSU}"
: "${KSU_VERSION:=v0.9.5}"
# auto：树里自带 KernelSU 就用自带的，没有才注入官方的（默认，最不容易翻车）
# builtin：只用树里自带的那份，不注入
# kprobe：注入官方版 + kprobe 钩子（会先摘掉树里自带的，避免重复定义）
# manual：注入官方版 + 改源码插钩子（kprobe 卡开机时用）
# sukisu：注入 SukiSU-Nova 的内核代码（配 SukiSU-Nova 管理器，功能最全）
#         默认用它的 builtin-new 分支——这一支才是给非 GKI 老内核（3.x~4.19）准备的
# none：不启用 KernelSU，只编内核排查问题
: "${KSU_MODE:=auto}"
: "${KSU_VERSION_CODE:=}"      # 例：35000。固定内核上报的 KernelSU 版本号，浅克隆时必须显式指定
: "${KSU_SUKISU_REPO:=https://github.com/SukiSU-Nova/SukiSU-Nova}"
: "${KSU_SUKISU_TAG:=builtin-new}"   # builtin-new=非 GKI 兼容分支；填 v3.0.0 则用 main 分支（只适合 5.10+）
: "${KSU_SUKISU_HOOK:=branch_link}"  # branch_link（4.19+ ARM64 推荐）/ syscall_table（3.x~4.14 推荐）

: "${CLANG_BRANCH:=android11-release}"
: "${CLANG_VERSION:=r377782c}"
: "${GCC_BRANCH:=android10-release}"
: "${GCC_SUBDIR:=aarch64/aarch64-linux-android-4.9}"

: "${KERNEL_LOCALVERSION:=}"   # 例：-g4255a1a，用于让内核版本串与官方一致（决定 /vendor 模块能否加载）
: "${LOCALVERSION_PREFIX:=}"   # 例：-perf；把 defconfig 里的 CONFIG_LOCALVERSION 改成与手机一致的前缀
: "${JOBS:=$(nproc)}"
: "${OUT:=out}"

export ARCH=arm64 SUBARCH=arm64

KERNEL_NAME="${KERNEL_REPO##*/}"
KSRC="$WORKDIR/$KERNEL_NAME-$KERNEL_BRANCH"
TOOLCHAIN="$WORKDIR/toolchain"
LOGS="$WORKDIR/logs"
GSO="https://android.googlesource.com/platform/prebuilts"
mkdir -p "$TOOLCHAIN" "$LOGS"

# CSV 取一个可用的下载地址（curl 失败自动换下一个）
download() { # $1=保存路径  $2..=候选 URL
  local out=$1; shift
  [ -s "$out" ] && { ok "已缓存 $(basename "$out")"; return 0; }
  local url
  for url in "$@"; do
    echo "    下载 $url"
    if curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 1800 \
            -o "$out.part" "$url"; then
      mv -f "$out.part" "$out"; return 0
    fi
    rm -f "$out.part"
  done
  return 1
}

# ------------------------------------------------------------------ 前置检查
log "环境检查"
[ "$(uname -m)" = "x86_64" ] || die "只支持 x86_64 主机（当前 $(uname -m)）"
for c in git make gcc curl tar python3 bc; do command -v "$c" >/dev/null || die "缺少命令：$c"; done
AVAIL_G=$(df -Pk "$WORKDIR" | awk 'NR==2{print int($4/1048576)}')
echo "    可用磁盘 ${AVAIL_G}G，编译线程 $JOBS"
if [ "$AVAIL_G" -lt 18 ]; then warn "磁盘不足 18G，4.19 全量编译有可能中途写满"; fi
case "$KSU_MODE" in auto|builtin|kprobe|manual|sukisu|none) ;; *) die "KSU_MODE 只能是 auto / builtin / kprobe / manual / sukisu / none";; esac
if [ -n "$KERNEL_LOCALVERSION" ] && [ "${KERNEL_LOCALVERSION:0:1}" != "-" ]; then
  die "KERNEL_LOCALVERSION 要以 - 开头，例如 -g4255a1a"
fi

# ------------------------------------------------------------------ 工具链
log "准备 Clang $CLANG_VERSION"
CLANG_DIR="$TOOLCHAIN/clang-$CLANG_VERSION"
CLANG_TGZ="$TOOLCHAIN/clang-$CLANG_VERSION.tar.gz"
if [ ! -x "$CLANG_DIR/bin/clang" ]; then
  download "$CLANG_TGZ" \
    "$GSO/clang/host/linux-x86/+archive/refs/heads/$CLANG_BRANCH/clang-$CLANG_VERSION.tar.gz" \
    "$GSO/clang/host/linux-x86/+archive/refs/tags/$CLANG_BRANCH/clang-$CLANG_VERSION.tar.gz" \
    || die "Clang 下载失败：android.googlesource.com 不可达"
  mkdir -p "$CLANG_DIR"
  tar -C "$CLANG_DIR" -xzf "$CLANG_TGZ"
  rm -f "$CLANG_TGZ"
fi
ok "$("$CLANG_DIR/bin/clang" --version | head -1)"

log "准备 64 位 GCC 交叉编译器（供 ld/as 使用）"
GCC_DIR="$TOOLCHAIN/gcc-$GCC_BRANCH"
GCC_TGZ="$TOOLCHAIN/gcc-$GCC_BRANCH.tar.gz"
if [ ! -d "$GCC_DIR/bin" ]; then
  download "$GCC_TGZ" \
    "$GSO/gcc/linux-x86/$GCC_SUBDIR/+archive/refs/heads/$GCC_BRANCH.tar.gz" \
    "$GSO/gcc/linux-x86/$GCC_SUBDIR/+archive/refs/tags/$GCC_BRANCH.tar.gz" \
    || die "GCC 交叉编译器下载失败"
  mkdir -p "$GCC_DIR"
  tar -C "$GCC_DIR" -xzf "$GCC_TGZ"
  rm -f "$GCC_TGZ"
fi

# 交叉前缀在不同版本的 prebuilt 里名字不同，自动探一下
CROSS_COMPILE=""
for p in aarch64-linux-androidkernel- aarch64-linux-android-; do
  if [ -x "$GCC_DIR/bin/${p}gcc" ]; then CROSS_COMPILE=$p; break; fi
done
if [ -z "$CROSS_COMPILE" ]; then
  for p in aarch64-linux-androidkernel- aarch64-linux-android-; do
    if [ -x "$CLANG_DIR/bin/${p}gcc" ] || [ -x "$CLANG_DIR/bin/${p}ld" ]; then CROSS_COMPILE=$p; break; fi
  done
fi
if [ -z "$CROSS_COMPILE" ]; then die "找不到 aarch64 交叉工具前缀，请检查 GCC 包内容"; fi
ok "CROSS_COMPILE=$CROSS_COMPILE  CLANG_TRIPLE=aarch64-linux-gnu-"

# ------------------------------------------------------------------ 内核源码
log "获取内核源码 $KERNEL_BRANCH"
if [ ! -d "$KSRC/.git" ]; then
  git clone --depth=1 --single-branch -b "$KERNEL_BRANCH" "$KERNEL_REPO" "$KSRC" \
    || die "内核源码克隆失败"
fi
[ -f "$KSRC/arch/arm64/configs/$DEFCONFIG" ] || die "找不到 $DEFCONFIG"
KVER="$(sed -n 's/^VERSION = //p' "$KSRC/Makefile")$(sed -n 's/^PATCHLEVEL = /./p' "$KSRC/Makefile")$(sed -n 's/^SUBLEVEL = /./p' "$KSRC/Makefile")"
ok "内核版本 Linux $KVER"

# 第三方内核树经常已经把 KernelSU 塞进源码里（drivers/staging/ksu 之类）。
# 这种情况下再注入一份官方 KernelSU，会出现同名函数重复定义（multiple definition）导致链接失败，
# 所以先探测，auto 模式自动改用树内自带的。
KSU_BUNDLED=""
for p in drivers/staging/ksu drivers/kernelsu KernelSU kernel/KernelSU; do
  if [ -f "$KSRC/$p/Kconfig" ] || [ -f "$KSRC/$p/kernel/Makefile" ]; then KSU_BUNDLED="$p"; break; fi
done
if [ -n "$KSU_BUNDLED" ]; then ok "检测到源码树自带 KernelSU：$KSU_BUNDLED"; fi
if [ "$KSU_MODE" = auto ]; then
  if [ -n "$KSU_BUNDLED" ]; then KSU_MODE=builtin; else KSU_MODE=kprobe; fi
  ok "KSU_MODE=auto 自动判定为：$KSU_MODE"
fi

# 固定内核版本串（不加这一步，版本串会变成 $KVER-perf-gxxxxxxx-dirty，/vendor 里的闭源模块因为
# vermagic 不一致而拒绝加载，表现就是 WiFi / 相机 / 指纹不可用，但能开机）
if [ -n "$KERNEL_LOCALVERSION" ]; then
  printf '%s' "$KERNEL_LOCALVERSION" > "$KSRC/.scmversion"
  ok "内核版本串固定为 ${KVER}${LOCALVERSION_PREFIX}${KERNEL_LOCALVERSION}"
else
  rm -f "$KSRC/.scmversion"
  warn "未指定 KERNEL_LOCALVERSION，版本串将由 git 生成，可能多一个 -dirty 后缀"
fi

# ------------------------------------------------------------------ KernelSU
CONFIG_VALS=()

# 先把树里自带的 KernelSU 摘掉（只有 builtin 以外的模式才需要），否则两份代码同名函数会重复定义
if [ -n "$KSU_BUNDLED" ] && [ "$KSU_MODE" != builtin ] && [ "$KSU_MODE" != none ]; then
  log "摘掉源码树自带的 KernelSU（$KSU_BUNDLED），改用官方 $KSU_VERSION"
  rm -rf "$KSRC/$KSU_BUNDLED"
  grep -rn "CONFIG_KSU).*\+= *ksu/\|CONFIG_KSU).*staging/ksu" "$KSRC/drivers/Makefile" "$KSRC/drivers/staging/Makefile" 2>/dev/null \
    | cut -d: -f1 | sort -u | while read -r mf; do
      sed -i '/CONFIG_KSU.*+= *ksu\/$/d' "$mf"
      echo "    已清理 $mf 的 ksu 挂载行"
    done
  for kc in "$KSRC/drivers/Kconfig" "$KSRC/drivers/staging/Kconfig"; do
    if [ -f "$kc" ]; then sed -i '/source ".*ksu\/Kconfig"/d' "$kc"; fi
  done
  ok "已摘除树内 KernelSU 及其 Makefile/Kconfig 挂载"
fi

if [ "$KSU_MODE" = builtin ]; then
  log "使用源码树自带的 KernelSU（$KSU_BUNDLED）"
  CONFIG_VALS+=("KSU=y")
  # 树内 Kconfig 如果声明了 depends on KPROBES，就把它打开（kprobe 是这份代码的主钩子）
  if grep -q 'depends on KPROBES' "$KSRC/$KSU_BUNDLED/Kconfig" 2>/dev/null; then
    CONFIG_VALS+=("KPROBES=y")
  fi
  ok "不再注入官方 KernelSU，版本随源码树（内核侧已内置）"
fi

if [ "$KSU_MODE" = kprobe ] || [ "$KSU_MODE" = manual ] || [ "$KSU_MODE" = sukisu ]; then
  if [ "$KSU_MODE" = sukisu ]; then
    KSU_REPO_EFF="$KSU_SUKISU_REPO"; KSU_TAG_EFF="$KSU_SUKISU_TAG"; KSU_NAME_EFF="SukiSU-Nova"
  else
    KSU_REPO_EFF="$KSU_REPO"; KSU_TAG_EFF="$KSU_VERSION"; KSU_NAME_EFF="KernelSU"
  fi
  log "集成 $KSU_NAME_EFF $KSU_TAG_EFF（模式：$KSU_MODE）"
  KSU_DIR="$WORKDIR/KernelSU"
  if [ ! -d "$KSU_DIR/.git" ]; then
    # sukisu 走浅克隆即可：builtin-new 的版本号来自 GitHub API 的提交数，不依赖本地 git 历史
    if [ "$KSU_MODE" = sukisu ]; then
      git clone --depth=1 -b "$KSU_TAG_EFF" "$KSU_REPO_EFF" "$KSU_DIR" \
        || die "$KSU_NAME_EFF 源码克隆失败（分支 $KSU_TAG_EFF）"
    else
      # 官方 KernelSU 的版本号由 git 提交数算出，浅克隆会退化成 1，管理器会判定内核不可用
      git clone -b "$KSU_TAG_EFF" "$KSU_REPO_EFF" "$KSU_DIR" || die "$KSU_NAME_EFF 源码克隆失败"
    fi
  fi
  ok "$KSU_NAME_EFF $(git -C "$KSU_DIR" describe --tags --always 2>/dev/null || echo "$KSU_TAG_EFF")"

  DRV="$KSRC/drivers"
  rm -f "$DRV/kernelsu"
  ln -sfn "$(realpath --relative-to="$DRV" "$KSU_DIR/kernel")" "$DRV/kernelsu"
  grep -q 'kernelsu' "$DRV/Makefile" || printf '\nobj-$(CONFIG_KSU)\t+= kernelsu/\n' >> "$DRV/Makefile"
  if ! grep -q 'drivers/kernelsu/Kconfig' "$DRV/Kconfig"; then
    python3 - "$DRV/Kconfig" <<'PY'
import sys
p = sys.argv[1]
lines = open(p).read().splitlines(True)
idx = max(i for i, l in enumerate(lines) if l.strip() == 'endmenu')
lines.insert(idx, 'source "drivers/kernelsu/Kconfig"\n')
open(p, 'w').writelines(lines)
PY
  fi
  ok "已挂载 drivers/kernelsu 并改好 drivers/Makefile、drivers/Kconfig"

  CONFIG_VALS+=("KSU=y")
  if [ "$KSU_MODE" = sukisu ]; then
    # builtin-new：不用 kprobe，靠 ARM64 分支指令劫持（或 syscall 表替换）+ LSM 钩子
    case "$KSU_SUKISU_HOOK" in
      branch_link)   CONFIG_VALS+=("KSU_HACK_ARM64_BRANCH_LINK=y" "KSU_TAMPER_SYSCALL_TABLE=n") ;;
      syscall_table) CONFIG_VALS+=("KSU_TAMPER_SYSCALL_TABLE=y" "KSU_HACK_ARM64_BRANCH_LINK=n") ;;
      *) die "KSU_SUKISU_HOOK 只能是 branch_link 或 syscall_table";;
    esac
    CONFIG_VALS+=("KSU_LSM_SECURITY_HOOKS=y" "KSU_SUSFS=n" "KPM=n")
    # 这两个是 builtin-new 在非 GKI 上的硬要求（它靠 kallsyms 找符号）
    CONFIG_VALS+=("KALLSYMS=y" "KALLSYMS_ALL=y" "SECURITY_SELINUX=y")
  elif [ "$KSU_MODE" = kprobe ]; then
    CONFIG_VALS+=("KPROBES=y" "KPROBE_EVENTS=y")
  else
    # 手动集成模式必须关掉 kprobe：KernelSU 的 ksud.c 用 #ifdef CONFIG_KPROBES 二选一决定用哪套钩子
    CONFIG_VALS+=("KPROBES=n" "KPROBE_EVENTS=n")
  fi
fi

CONFIG_VALS+=("MODULES=y" "OVERLAY_FS=y")   # KPROBES 依赖 MODULES；KernelSU 的 Kconfig 依赖 OVERLAY_FS
if [ "$KSU_MODE" = none ]; then
  CONFIG_VALS+=("KSU=n")                    # 第三方树常预置 CONFIG_KSU=y，none 模式要显式关掉
fi

# 固定 KernelSU 的内部版本号。内核源码是用 --depth=1 浅克隆的，树里那句
# `git rev-list --count HEAD` 只会算出 1，管理器拿到版本号 1 会直接判定内核不可用（显示"未安装"）。
# 这里把钱里的 -DKSU_GIT_VERSION 注释掉，再追加一个显式值。
if [ -n "$KSU_VERSION_CODE" ]; then
  case "$KSU_VERSION_CODE" in
    ''|*[!0-9]*) die "KSU_VERSION_CODE 只能是数字，例如 35000";;
  esac
  case "$KSU_MODE" in
    builtin)                KSU_MK="$KSRC/$KSU_BUNDLED/Makefile" ;;
    kprobe|manual|sukisu)   KSU_MK="$KSU_DIR/kernel/Makefile" ;;
    *)             KSU_MK="" ;;
  esac
  if [ -n "$KSU_MK" ] && [ -f "$KSU_MK" ]; then
    log "固定 KernelSU 版本号 = $KSU_VERSION_CODE"
    if grep -qE '^KSU_VERSION[[:space:]]*:=' "$KSU_MK"; then
      # SukiSU-Nova（builtin-new / main）：直接把 Makefile 里的 KSU_VERSION 赋值改成固定值
      sed -i -E "s|^KSU_VERSION[[:space:]]*:=.*|KSU_VERSION     := ${KSU_VERSION_CODE}|" "$KSU_MK"
      ok "$(basename "$(dirname "$KSU_MK")")/Makefile 的 KSU_VERSION 已锁定"
    else
      sed -i '/-DKSU_GIT_VERSION/s|^|# 由 build-kernel.sh 注释 |' "$KSU_MK"
      printf '\n# build-kernel.sh: 显式指定 KernelSU 版本号（覆盖 git 计数）\nccflags-y += -DKSU_GIT_VERSION=%s\n' "$KSU_VERSION_CODE" >> "$KSU_MK"
      ok "$(basename "$(dirname "$KSU_MK")")/Makefile 已锁定版本号"
    fi
    # 双保险：把 ksu.h 里 "KSU_GIT_VERSION 未定义时退回 16" 的兜底值也改掉，
    # 免得 Makefile 的 -D 因路径判断没生效时又退回 16
    case "$KSU_MODE" in
      builtin) KSU_HDR="$KSRC/$KSU_BUNDLED/ksu.h" ;;
      *)       KSU_HDR="$KSU_DIR/kernel/ksu.h" ;;
    esac
    if [ -f "$KSU_HDR" ] && grep -q '#define KERNEL_SU_VERSION (16)' "$KSU_HDR"; then
      sed -i "s|#define KERNEL_SU_VERSION (16)|#define KERNEL_SU_VERSION ($KSU_VERSION_CODE)|" "$KSU_HDR"
      ok "ksu.h 兜底版本号也已改为 $KSU_VERSION_CODE"
    fi
  else
    warn "当前模式（$KSU_MODE）没有可改的 KernelSU Makefile，忽略 KSU_VERSION_CODE"
  fi
fi

# ------------------------------------------------------------------ 4.x 兼容补丁
# SukiSU-Nova 是按新内核写的，4.19 上有几处直接编译不过：
#   1) MODULE_IMPORT_NS() 是 5.4 才引入的宏
#   2) 一批头文件 4.19 里还不存在（linux/pgtable.h、minmax.h、hex.h、
#      static_key.h、unaligned.h、set_memory.h），要换成 4.19 里的等价头
if [ "$KSU_MODE" = sukisu ] && [ "${KSU_SUKISU_TAG#v}" != "$KSU_SUKISU_TAG" ] && [ -d "$KSU_DIR/kernel" ]; then
  python3 - "$KSU_DIR/kernel" "$KVER" <<'PY'
import sys, os, re

root, kver = sys.argv[1], sys.argv[2]
try:
    major, minor = (int(x) for x in kver.split('.')[:2])
except Exception:
    sys.exit(0)
if (major, minor) >= (5, 4):
    print('    内核 >= 5.4，跳过 4.x 兼容补丁')
    sys.exit(0)

# 4.19 里不存在的头文件 -> 等价头
HEADER_MAP = {
    'linux/pgtable.h':    'asm/pgtable.h',
    'linux/minmax.h':     'linux/kernel.h',
    'linux/hex.h':        'linux/kernel.h',
    'linux/static_key.h': 'linux/jump_label.h',
    'linux/unaligned.h':  'asm/unaligned.h',
    'linux/set_memory.h': 'asm/set_memory.h',
}

mac_pat = re.compile(r'(?m)^(\s*)MODULE_IMPORT_NS\([^)]*\);\s*$')
hdr_pat = re.compile(r'#include\s+<([a-z0-9_/]+\.h)>')

fixed_files, fixed_mac, fixed_hdr = set(), 0, 0
for dirpath, _, files in os.walk(root):
    if 'nolibc' in dirpath:      # preinit 的 libc 不参与内核编译
        continue
    for fn in files:
        if not fn.endswith(('.c', '.h')):
            continue
        p = os.path.join(dirpath, fn)
        try:
            s = open(p, errors='ignore').read()
        except OSError:
            continue
        orig = s

        new, cnt = mac_pat.subn(r'\1/* MODULE_IMPORT_NS 需要 5.4+，4.x 上注释掉 */', s)
        if cnt:
            s = new
            fixed_mac += cnt

        def repl(m):
            global fixed_hdr
            name = m.group(1)
            if name in HEADER_MAP:
                fixed_hdr += 1
                return '#include <%s>  /* 4.x 兼容：原为 %s */' % (HEADER_MAP[name], name)
            return m.group(0)

        s = hdr_pat.sub(repl, s)
        if s != orig:
            open(p, 'w').write(s)
            fixed_files.add(os.path.relpath(p, root))

for f in sorted(fixed_files):
    print('    已打补丁', f)
print('    共修 %d 个文件（MODULE_IMPORT_NS %d 处，头文件替换 %d 处）'
      % (len(fixed_files), fixed_mac, fixed_hdr))
PY
fi

log "改写 defconfig"
SETDEF="$KSRC/arch/arm64/configs/$DEFCONFIG"
for kv in "${CONFIG_VALS[@]}"; do
  sym=${kv%%=*}; val=${kv#*=}
  if [ "$val" = n ]; then
    if grep -qE "^CONFIG_${sym}=" "$SETDEF"; then
      sed -i "s|^CONFIG_${sym}=.*|# CONFIG_${sym} is not set|" "$SETDEF"
    elif ! grep -qE "^# CONFIG_${sym} is not set" "$SETDEF"; then
      printf '# CONFIG_%s is not set\n' "$sym" >> "$SETDEF"
    fi
  else
    if grep -qE "^CONFIG_${sym}=" "$SETDEF"; then
      sed -i "s|^CONFIG_${sym}=.*|CONFIG_${sym}=${val}|" "$SETDEF"
    elif grep -qE "^# CONFIG_${sym} is not set" "$SETDEF"; then
      sed -i "s|^# CONFIG_${sym} is not set|CONFIG_${sym}=${val}|" "$SETDEF"
    else
      printf 'CONFIG_%s=%s\n' "$sym" "$val" >> "$SETDEF"
    fi
  fi
  ok "CONFIG_$sym=$val"
done

# 把 defconfig 里的 CONFIG_LOCALVERSION 改成与手机一致的前缀（如官方 HyperOS 的 -perf）
if [ -n "$LOCALVERSION_PREFIX" ]; then
  if grep -qE '^CONFIG_LOCALVERSION=' "$SETDEF"; then
    sed -i "s|^CONFIG_LOCALVERSION=.*|CONFIG_LOCALVERSION=\"${LOCALVERSION_PREFIX}\"|" "$SETDEF"
  else
    printf 'CONFIG_LOCALVERSION="%s"\n' "$LOCALVERSION_PREFIX" >> "$SETDEF"
  fi
  ok "CONFIG_LOCALVERSION=\"$LOCALVERSION_PREFIX\""
fi

# 手动集成模式：往内核源码里插 KernelSU 钩子（kprobe 模式不需要改任何源码）
if [ "$KSU_MODE" = manual ]; then
  log "打内核源码补丁（manual 模式）"
  python3 - "$KSRC" <<'PY'
import sys, os
src = sys.argv[1]

def patch(rel, extern, anchor_decl, call, anchor_call):
    path = os.path.join(src, rel)
    text = open(path).read()
    if 'ksu_' in text:
        print('    跳过 %s（已打过补丁）' % rel); return
    lines = text.splitlines(True)

    def find(snippet, what):
        for i, l in enumerate(lines):
            if snippet in l:
                return i
        raise SystemExit('找不到锚点（%s）：%s' % (what, rel))

    i = find(anchor_decl, 'extern')
    lines.insert(i, extern)
    j = find(anchor_call, 'call')
    lines.insert(j, call)
    open(path, 'w').writelines(lines)
    print('    已插入 %s' % rel)

patch('fs/exec.c',
'''#ifdef CONFIG_KSU
extern bool ksu_execveat_hook __read_mostly;
extern int ksu_handle_execveat(int *fd, struct filename **filename_ptr, void *argv,
			       void *envp, int *flags);
extern int ksu_handle_execveat_sucompat(int *fd, struct filename **filename_ptr,
					void *argv, void *envp, int *flags);
#endif
''',
'static int do_execveat_common(int fd, struct filename *filename,',
'''#ifdef CONFIG_KSU
	if (unlikely(ksu_execveat_hook))
		ksu_handle_execveat(&fd, &filename, &argv, &envp, &flags);
	else
		ksu_handle_execveat_sucompat(&fd, &filename, &argv, &envp, &flags);
#endif
''',
'return __do_execve_file(fd, filename, argv, envp, flags, NULL);')

patch('fs/open.c',
'''#ifdef CONFIG_KSU
extern int ksu_handle_faccessat(int *dfd, const char __user **filename_user, int *mode,
				int *flags);
#endif
''',
'long do_faccessat(int dfd, const char __user *filename, int mode)',
'''#ifdef CONFIG_KSU
	ksu_handle_faccessat(&dfd, &filename, &mode, NULL);
#endif
''',
"if (mode & ~S_IRWXO)")

patch('fs/read_write.c',
'''#ifdef CONFIG_KSU
extern bool ksu_vfs_read_hook __read_mostly;
extern int ksu_handle_vfs_read(struct file **file_ptr, char __user **buf_ptr,
			       size_t *count_ptr, loff_t **pos);
#endif
''',
'ssize_t vfs_read(struct file *file, char __user *buf, size_t count, loff_t *pos)',
'''#ifdef CONFIG_KSU
	if (unlikely(ksu_vfs_read_hook))
		ksu_handle_vfs_read(&file, &buf, &count, &pos);
#endif
''',
'if (!(file->f_mode & FMODE_READ))')

patch('fs/stat.c',
'''#ifdef CONFIG_KSU
extern int ksu_handle_stat(int *dfd, const char __user **filename_user, int *flags);
#endif
''',
'EXPORT_SYMBOL(vfs_statx_fd);',
'''#ifdef CONFIG_KSU
	ksu_handle_stat(&dfd, &filename, &flags);
#endif
''',
'if ((flags & ~(AT_SYMLINK_NOFOLLOW | AT_NO_AUTOMOUNT |')

patch('drivers/input/input.c',
'''#ifdef CONFIG_KSU
extern bool ksu_input_hook __read_mostly;
extern int ksu_handle_input_handle_event(unsigned int *type, unsigned int *code, int *value);
#endif
''',
'static void input_handle_event(struct input_dev *dev,',
'''#ifdef CONFIG_KSU
	if (unlikely(ksu_input_hook))
		ksu_handle_input_handle_event(&type, &code, &value);
#endif
''',
'if (disposition != INPUT_IGNORE_EVENT && type != EV_SYN)')
PY
fi

# ------------------------------------------------------------------ 编译
log "生成 .config"
cd "$KSRC"
export PATH="$CLANG_DIR/bin:$GCC_DIR/bin:$PATH"
MAKE_BASE=(make -j"$JOBS" O="$OUT" ARCH=arm64 SUBARCH=arm64
           CC=clang CLANG_TRIPLE=aarch64-linux-gnu- CROSS_COMPILE="$CROSS_COMPILE")

"${MAKE_BASE[@]}" "$DEFCONFIG" 2>&1 | tee "$LOGS/defconfig.log" | tail -5

log "检查关键配置项是否真的生效"
CFG="$OUT/.config"
for kv in "${CONFIG_VALS[@]}"; do
  sym=${kv%%=*}; val=${kv#*=}
  if [ "$val" = n ]; then
    grep -qE "^# CONFIG_${sym} is not set" "$CFG" || warn "CONFIG_$sym 期望为 n 但不是"
  else
    grep -qE "^CONFIG_${sym}=${val}" "$CFG" || die "CONFIG_$sym 没有生效（当前：$(grep -E "CONFIG_${sym}" "$CFG" || echo 未定义)）"
  fi
done
if [ "$KSU_MODE" != none ]; then
  grep -qE '^CONFIG_KSU=[ym]' "$CFG" || die "CONFIG_KSU 没有生效"
fi
ok "配置检查通过"

# 快速检查：先单独把 drivers/kernelsu 编一遍（1~3 分钟），
# 这样 KSU 源码编译不过时能立刻失败，不用等整颗内核跑十几分钟
if [ "$KSU_MODE" = sukisu ] || [ "$KSU_MODE" = kprobe ] || [ "$KSU_MODE" = manual ]; then
  # SukiSU 的源码会直接 #include 内核 security/selinux 的头，而 flask.h / av_permissions.h
  # 不是源码里现成的，是编译 security/selinux 时由 scripts/selinux/genheaders 现场生成的。
  # 全量编译时 security/ 排在 drivers/ 前面，天然没问题；单编 drivers/kernelsu 得先补上这一步。
  if [ "$KSU_MODE" = sukisu ]; then
    FLASK="$KSRC/$OUT/security/selinux/flask.h"
    if [ ! -f "$FLASK" ]; then
      log "预生成 security/selinux/flask.h（SukiSU 直接引用内核 selinux 头）"
      "${MAKE_BASE[@]}" scripts >/dev/null 2>&1 || true
      if ! "${MAKE_BASE[@]}" security/selinux/flask.h >>"$LOGS/ksu.log" 2>&1; then
        "${MAKE_BASE[@]}" security/selinux/ >>"$LOGS/ksu.log" 2>&1 || true
      fi
      if [ -f "$FLASK" ]; then ok "flask.h 已生成"; else warn "flask.h 未生成，快速检查可能因缺头文件失败"; fi
    fi
  fi

  log "快速检查：单独编译 drivers/kernelsu"
  set +e
  "${MAKE_BASE[@]}" drivers/kernelsu/ >"$LOGS/ksu.log" 2>&1
  krc=$?
  set -e
  if [ "$krc" != 0 ]; then
    echo
    grep -nE "error:|fatal error|Error [0-9]+" "$LOGS/ksu.log" | head -30 || tail -30 "$LOGS/ksu.log"
    die "KernelSU 源码编译失败（日志 $LOGS/ksu.log）——这是全量编译前的快速检查，省下一次十几分钟的空跑"
  fi
  ok "drivers/kernelsu 编译通过"
fi

log "编译 Image.gz（$JOBS 线程，4.19 首次编译约 40–90 分钟）"
set +e
"${MAKE_BASE[@]}" Image.gz 2>&1 | tee "$LOGS/build.log"
rc=${PIPESTATUS[0]}
set -e
if [ "$rc" != 0 ]; then
  echo
  grep -nE "error:|Error [0-9]+|\*\*\*" "$LOGS/build.log" | tail -20 || true
  die "编译失败，完整日志见 $LOGS/build.log"
fi

log "附带产物：dtb 与 Image.gz-dtb（可选，失败不影响 Image.gz）"
"${MAKE_BASE[@]}" dtbs >"$LOGS/dtbs.log" 2>&1 || warn "dtbs 编译失败（见 dtbs.log），跳过"
"${MAKE_BASE[@]}" Image.gz-dtb >"$LOGS/imgdtb.log" 2>&1 || warn "Image.gz-dtb 未生成（本内核树可能不需要，跳过）"

log "编译完成"
BOOTDIR="$KSRC/$OUT/arch/arm64/boot"
for f in Image Image.gz Image.gz-dtb; do
  [ -f "$BOOTDIR/$f" ] && printf '    %-14s %8s  %s\n' "$f" \
    "$(du -h "$BOOTDIR/$f" | cut -f1)" "$(sha256sum "$BOOTDIR/$f" | cut -c1-16)" || :
done
if [ -f "$BOOTDIR/Image.gz-dtb" ]; then
  ok "Image.gz-dtb 已生成，重打包时优先用它"
else
  warn "没有 Image.gz-dtb，重打包时用 Image.gz 配原始 boot.img 里的 dtb"
fi
echo
KSUVER_LINE="$(grep -oE 'KernelSU version: [0-9]+' "$LOGS/build.log" | tail -1 || true)"
if [ -n "$KSUVER_LINE" ]; then echo "    $KSUVER_LINE（KernelSU 内部版本号）"; fi
case "$KSU_MODE" in
  builtin)        echo "    KernelSU：使用源码树自带（$KSU_BUNDLED）" ;;
  kprobe|manual)  echo "    KernelSU：官方 $KSU_VERSION（$KSU_MODE 模式）" ;;
  sukisu)         echo "    KernelSU：SukiSU-Nova $KSU_SUKISU_TAG（钩子：$KSU_SUKISU_HOOK）" ;;
  none)           echo "    KernelSU：未启用（纯内核）" ;;
esac
echo "    内核版本串： $(cat "$OUT/include/config/kernel.release" 2>/dev/null || echo 未知)"
echo "    产物目录：   $BOOTDIR"
