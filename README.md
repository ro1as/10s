# 小米10S（thyme）+ KernelSU 内核编译（GitHub Actions 云端版）

用一台 4 核 16G 的 GitHub Actions 机器编 Linux 4.19 内核，产出 `Image.gz`，再和你手机原包的 `boot.img` 重打包成可刷入的 `boot.img`。不需要本地有强机，也不受本地网络限制。

## 为什么不用原来的 build.sh 直接在这台机器上跑

原脚本逻辑没问题，但它要跑满一个完整内核编译：源码 1.3G + clang 1.5G + `out/` 10G+，内存要 14G 以上。这台云主机只有 2 核 / 3.9G 内存 / 9.7G 磁盘，而且 `android.googlesource.com` 从这里访问是 503，工具链根本下不来。所以改成"云端编译 + 本地打包"。

## 目录结构

```
.github/workflows/build-thyme-kernelsu.yml   # GitHub Actions 流水线
scripts/build-kernel.sh                      # 免交互编译脚本（CI 里跑，本地也能跑）
scripts/repack-boot.sh                       # 换内核重打包 boot.img
```

## 一、准备仓库（只做一次）

1. GitHub 新建一个仓库（Private 也行），把本压缩包里的文件按原目录结构上传，注意 `.github/workflows/` 这层目录不能丢。
2. 进仓库 `Settings → Actions → General`，确认允许运行 workflow。

## 二、先确认两件事：内核版本 + 系统来源

`设置 → 我的设备 → 全部参数 → 内核版本`，或者是 `adb shell uname -r`，会看到类似：

```
4.19.157-perf-g92c089fc2d37
```

1. **前段 `4.19.157`**：决定用哪个源码仓库（见下表）。
2. **中段 `-perf`**：小米官方命名，对应 `CONFIG_LOCALVERSION`；第三方内核可能是 `-Margatroid` 之类，必须改成和手机一致。
3. **后段 `-g92c089fc2d37`**：git 后缀，填到 `kernel_localversion`，会写进 `.scmversion`。

**这一段是决定刷完后 WiFi、相机、指纹能不能用的关键**：`/vendor/lib/modules` 里是闭源预编译模块，内核版本串和符号 CRC 对不上就拒绝加载。

已知的两套源码 profile：

| 手机内核 | 用哪个源 | `kernel_branch` | `defconfig` | 说明 |
|---|---|---|---|---|
| `4.19.157-*` | `https://github.com/Rinko-Studio/android_kernel_xiaomi_thyme` | `thirteen` | `thyme_defconfig` | 第三方 Margatroid 树，SUBLEVEL 确认是 157，自带 thyme 配置；`CONFIG_LOCALVERSION` 原本是 `-Margatroid`，要用 `localversion_prefix` 改成 `-perf` |
| `4.19.113-*` | `https://github.com/MiCode/Xiaomi_Kernel_OpenSource` | `alioth-r-oss` | `vendor/thyme_user_defconfig` | 小米官方 Android R 开源（Mi 10S / Redmi K40 共用） |

> 注意：小米官方只为这台机器公开了 Android R（4.19.113）源码，`4.19.157` 的官方源码没有公开。跑移植版 ROM（例如 12X 移植的 HyperOS）时，因为 vendor 模块来自别的机型，自己编译内核的成功率很低——这种情况建议先刷回官方原机型系统再用上表的 157 源码树。

## 三、运行流水线

`Actions → Build KernelSU kernel (Mi 10S / thyme) → Run workflow`，参数：

| 参数 | 填什么 |
|---|---|
| `kernel_repo` | 按上表的 profile 填 |
| `kernel_branch` | 同上，如 `thirteen` |
| `defconfig` | 同上，如 `thyme_defconfig` |
| `localversion_prefix` | `-perf`（官方系统）；第三方内核按手机实际前缀填 |
| `kernel_localversion` | 手机内核版本的后半段，如 `-g92c089fc2d37` |
| `ksu_version` | `v0.9.5`。**别改**：KernelSU 从 v1.0 起已放弃非 GKI 内核（4.19 就是非 GKI），v0.9.5 是最后支持版本，填最新版会拉到 v3.x 直接编不过 |
| `ksu_mode` | `kprobe`（官方推荐，只改配置不动源码）。刷完卡开机动画，再用 `manual` 重跑 |
| `clang_branch` / `clang_version` | 默认 `android12-release` / `r416183b`；报工具链错误可换 `android11-release` / `r377782c` 或 `android12-release` / `r450784d` |
| `jobs` | `4` |

一次运行约 40–90 分钟。结束后在本次运行的 `Artifacts` 里下载 `kernel-thyme-kprobe-v0.9.5.zip`，里面是 `Image.gz`（可能还有 `Image` / `Image.gz-dtb`）。

失败的话下载 `build-logs-*`，里面有 `build.log`、`defconfig.log`、`dtbs.log`。

## 四、重打包 boot.img

`boot-source.img` 必须是**和你手机当前 ROM 同一个版本**的 boot.img，从官方卡刷包/线刷包里解出来（`payload.bin` 用 payload_dumper 提，或者官方 fastboot 包直接有 `boot.img`）。

```bash
# 全自动：把 boot-source.img 放到项目根目录，产物已解压到 work/ 下
./scripts/repack-boot.sh

# 或者手动指定
./scripts/repack-boot.sh boot-source.img work/.../out/arch/arm64/boot/Image.gz boot.img
```

脚本会做三件事：解包原镜像拿到 kernel_offset / cmdline / header_version 等参数 → 只替换内核段 → 用原参数重新打包。同时比对原始内核和新内核的版本串，不一致会直接提示。

## 五、刷回官方澎湃（可选，但强烈建议在移植版上遇到问题后先做这一步）

移植版 ROM（比如 12X 移植的 HyperOS）能用，但它的内核源码不公开、vendor 模块来自别的机型，自己编内核基本对不上。刷回官方原机型固件后，157 源码树才对得上，成功率完全不是一个量级。

1. 用 MiFlash 刷 **thyme（Mi 10S）官方线刷包**，右下角务必选 **`clean all`（全部清除）**，**不要选 `clean all and lock`** —— 那会重新上锁 Bootloader，前面所有准备都白费。
2. 刷完正常开机，跑一次 `adb shell uname -r`，拿到新的内核版本串（大概率是 `4.19.157-perf-gxxxx`）。
3. 把这串的 `-gxxxx` 填进 workflow 的 `kernel_localversion`，`localversion_prefix` 保持 `-perf`。
4. 官方包里的 `boot.img` 留着，它既是重打包的原料，也是刷坏后的恢复盘。

跨大版本刷机时如果 MiFlash 报 anti-rollback 之类错误，立刻停手，别强行继续。

## 六、刷入

```bash
adb reboot bootloader
fastboot boot boot.img        # 先内存启动，验证能开机、KernelSU 能用
fastboot flash boot boot.img  # 确认没问题再真正刷
```

- 第一次开机慢是正常的，等 1–2 分钟。
- 装 KernelSU 管理器要用 **v0.9.5 的 APK**，版本对不上管理器会提示"内核版本不匹配"。
- 刷坏了用原版 `boot.img` 相同命令刷回去即可救机。

## 常见问题

| 现象 | 原因 / 处理 |
|---|---|
| 编译报错 `KPROBES` 相关 | 一般不会，脚本已强制 `CONFIG_KPROBES=y` + `CONFIG_MODULES=y`（4.19 里 KPROBES 依赖 MODULES），并在生成 `.config` 后做了校验，校验不过会直接中止 |
| 报工具链 / clang 相关错误 | 换 `clang_version`：`r416183b` → `r377782c` → `r450784d`，三个轮着试 |
| 刷完卡开机动画 / 开机循环 | 这台机器的 kprobe 可能有问题，用 `ksu_mode=manual` 重跑（会关闭 CONFIG_KPROBES 并给 `fs/exec.c`、`fs/open.c`、`fs/read_write.c`、`fs/stat.c`、`drivers/input/input.c` 插 KernelSU 钩子，锚点已核对过 4.19 源码） |
| 能开机但 WiFi/相机/指纹挂了 | 内核版本串不一致 → 确认 `localversion_prefix` 和 `kernel_localversion` 都填对后重编重打包；仍不行说明源码和 ROM 不是一条线 |
| 授权列表重启后丢失 | v0.9.5 之前的老问题，0.9.x 已基本修复；仍出现可换 `manual` 模式再试 |
| 想换源码 / KernelSU 分支 | workflow 里 `kernel_repo`、`kernel_branch`、`defconfig` 都是参数；KernelSU 仓库改脚本里的 `KSU_REPO` |

## 和原 build.sh 的差别

- 去掉全部交互式选择，参数改成环境变量 / workflow inputs
- 工具链自动探测交叉前缀（`aarch64-linux-androidkernel-` 或 `aarch64-linux-android-`），不会因为 prebuilt 版本不同而编不过
- KernelSU 用官方的 symlink + `drivers/Kconfig` 注入方式，替代原脚本手写的 `cp` 逻辑（那里 `drivers/common` 分支的备份路径是错的）
- 加了 `.scmversion` 固定内核版本串这一步，解决 /vendor 模块 vermagic 不匹配
- 编译只针对 `Image.gz` + `dtbs`，不编模块，减少失败点
