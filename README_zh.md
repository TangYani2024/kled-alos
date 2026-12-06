# kled-alos — Google Kled 移植 ALOS (Android 17 Desktop) 修补流水线

> **[English](README.md)** | **简体中文**

本仓库提供一套透明、模块化、无黑盒、无硬编码绝对路径的本地修补与构建脚本，用于将 Google 官方 **ALOS (Android 17 Desktop / Googlebook OS)** 恢复镜像转换为可在 **Google Kled（Acer Chromebook Spin 713，`MrChromebox` UEFI Full ROM）** 真机与 QEMU/KVM 上安全启动的 UEFI 磁盘镜像。

<p align="center">
  <img src="docs/assets/kled-alos-desktop.jpg" alt="Google Kled (Acer Chromebook Spin 713) 真机运行 ALOS Android 17 Desktop 2K 桌面截图" width="900">
  <br>
  <sub>Google Kled rev7 (i5-10210U / 16 GB RAM / 2256×1504 2K 屏) 真机实拍截图：GKI 6.18.21 (0/4503 kABI 差异)、Mesa 26.2.4 Intel iris、SELinux Enforcing、Wi-Fi、电池电量及可选 SukiSU Nova v3.0.0 LKM Root。</sub>
</p>

> **本仓库不包含任何闭源官方镜像、专有固件或系统二进制**。所有上游镜像、GKI 内核源码、NDK、模拟器通用库、Mesa 与 SOF 固件均由脚本在本地按需下载并校验。

---

## 强烈建议：请让你的 AI 编程助手帮你读仓库并适配本机！

> **重要提示：各个设备与构建环境互不相同，切勿盲目照搬直接刷盘！**
>
> 1. **同叫 `Kled` / `Hatch` 也有多个硬件子版本**：不同年份、不同批次（`rev`）、不同 OEM 衍生版在 CPU、Wi-Fi 网卡、声卡编解码器、触控板/触屏型号、屏幕分辨率与背光路径上都可能存在差异。
> 2. **宿主构建环境各不相同**：Arch Linux、Ubuntu、Debian、Fedora 的软件包名、`OVMF` 路径、`linux-firmware` 压缩格式（`.zst`/`.xz`/raw）、`LLVM`/`libclc` 版本及磁盘分区布局都不一样。
> 3. **安全第一**：Chromebook 刷入 MrChromebox Full ROM 后 SPI Flash 可写，内置 NVMe 通常还存有现有系统，操作磁盘分区与引导参数必须结合你的实际环境逐项核对。

**最佳实践**：直接克隆本仓库，然后把仓库交给你的 AI 助手（Claude Code / Antigravity CLI / Codex / Cursor 等），贴上下面这段提示词让 AI 先体检你的机器再按需修改脚本并分步跑完：

```text
请先阅读本仓库的 README.md 和 docs/AI_GUIDE.md。
然后帮我采集当前电脑的准确硬件信息（DMI、CPU、lspci、ACPI 音频/触控、屏幕分辨率、宿主机 Linux 发行版与工具链），
对比仓库中针对 Google Kled rev7 的默认配置，列出差异点并按需调整脚本（如固件、声卡拓扑、DPI、宿主依赖），
再从下载官方恢复镜像开始一步步帮我完成修补、先用 QEMU OVMF 验证，再指导我安全部署到 U 盘或空闲分区。
全程请严格遵守仓库的安全红线，不要触碰我的主板 SPI Flash 和现有系统分区。
```

AI 专属的深度跨机型/跨发行版适配与排雷文档见：[`docs/AI_GUIDE_zh.md`](docs/AI_GUIDE_zh.md)（英文版：[`docs/AI_GUIDE.md`](docs/AI_GUIDE.md)）。

---

## 已实测通过的测试设备与构建环境（精确规格）

下面列出本仓库 **100% 真机验证通过** 的具体硬件 SKU 与构建宿主机基线。如果你的 Kled 或其他 Hatch/Comet Lake Chromebook 存在任何一项不一致，请先让 AI 对照 [`docs/AI_GUIDE.md`](docs/AI_GUIDE.md) 调整。

### 1. 目标真机硬件（Google Kled 精确变体）

| 维度 | 实测机器精确参数 | 说明 / 适配要点 |
| :--- | :--- | :--- |
| **机型名称** | Acer Chromebook Spin 713 (`CP713-2W`) | `Google_Hatch` 平台 / `Kled` |
| **DMI 精确标识** | `sys_vendor=Google` / `product_name=Kled` / `product_family=Google_Hatch` / `board_name=Kindred` / `product_version=rev7` | 不同 `rev` 或其他 Hatch 子机型硬件可能不同 |
| **固件 / UEFI** | `coreboot` / `MrChromebox-2609.3` (x86_64 UEFI Full ROM) | 标准 UEFI 引导，**SPI Flash 可写，必须严格执行安全红线** |
| **CPU** | `Intel(R) Core(TM) i5-10210U` (Comet Lake-U, 4C8T) | 支持 AVX2 / x86-64-v3；**缺少 GFNI / AVX-VNNI / AVX-IFMA / SHA-NI / VAES / FRED / AVX-512** |
| **内存** | `16 GB` | — |
| **集成显卡** | `Intel CometLake-U GT2 [UHD Graphics]` (`PCI 00:02.0`, `[8086:9b41]`, rev 02) | 走 `i915.ko` + Mesa 26.2.4 `iris` GL + 原厂 ANV Vulkan |
| **内屏面板** | `2256x1504` (3:2 2K eDP) | 适配 `ro.sf.lcd_density=200` 与 `card1-eDP-1/intel_backlight` |
| **无线 / 蓝牙** | `Intel Wi-Fi 6 AX201 CNVi` (`PCI 00:14.3`, `[8086:02f0]`) | 固件 `iwlwifi-QuZ-a0-hr-b0-*` + `intel/ibt-19-0-4.{sfi,ddc}`；需 `iommu.passthrough=1` |
| **声卡与拓扑** | `Intel 400 Series HD Audio / cAVS` (`PCI 00:1f.3`, `[8086:02c8]`) + `Realtek RT5682` (`ACPI 10EC5682:00`) + `Maxim MAX98357A` (`ACPI MX98357A:00`) | 固件 `sof-cml.ri` + 拓扑 `sof-cml-rt5682-max98357a.tplg` |
| **触控板 / 触控屏** | `Elan Touchpad` (`I2C 04f3:00bf`, `ELAN0000:00`) + `ELAN9004` 触控屏/手写笔 (`I2C 04f3:2a49`, `ELAN9004:00`) | 原厂 `vendor_dlkm` 自带 `elan_i2c.ko` 与 `i2c-hid-acpi.ko` |
| **EC / 传感器** | `cros_ec` (`ACPI GOOG0002/0003/0004/0006/0007/000A`) | 合盖开关、平板模式、键盘背光等 |
| **内置 NVMe** | `Silicon Motion SM2263EN/SM2263XT` (`[126f:2263]`) | 与现有 Linux/Windows 多系统独立分区共存验证通过 |

### 2. 官方底包与宿主机编译环境

| 维度 | 实测基线 |
| :--- | :--- |
| **官方恢复镜像母版** | `lapis-user / 16833189` (`CL3B.260622.286.R2`，Android 17 Desktop，API 37 / 37.1) |
| **原厂 GKI 内核基线** | `6.18.21-android17-5-g0e2640c903c1-ab16560873`（同构重编后 4503 导出符号 **0 差异**） |
| **构建宿主机系统** | Arch Linux（内核 `7.2.14-arch1-1`） |
| **构建工具链参考** | `GCC 16.2.1`、`Clang/LLVM 23.1.5`、`libclc`、`spirv-llvm-translator`、`Python 3.14.9`、`Meson 1.12.1` (私有 venv)、`Ninja 1.13.2`、`Go`、`OpenJDK (keytool)`、`CMake`、`erofs-utils`、`sgdisk 1.0.10`、`dosfstools`、`e2fsprogs 1.47.4`、`grub`、`QEMU 11.1.3` + KVM + OVMF |

### 3. 真机实测状态

- **已验证通过**：MrChromebox UEFI 启动、100% kABI 同构 GKI 6.18.21 内核加载原厂全部 `vendor_dlkm`、SELinux `Enforcing`、`fscrypt` 加密 `userdata`、Intel UHD 核显 2K 屏 Mesa `iris` 3D 硬件加速、Elan 触控板、AX201 Wi-Fi 6、跳过开机 121 MB 强制 OTA 进入完整桌面、独立 U 盘与内置 NVMe 多系统共存启动、可选 SukiSU Nova v3.0.0 内核级 Root。
- **已知特性与限制**：
  - **内置声卡、摄像头与系统内置端侧 AI（Google AICore / Gemini Nano 等）目前存在问题或不可用**（已移除 Panther Lake NPU/AICore 依赖）。
  - 硬件安全芯片（Trusty / StrongBox / GSC）已解耦并替换为官方 AOSP 软件 `KeyMint` + 软件 `Gatekeeper`（无硬件级 Play Integrity）。
  - Android 17 Desktop 启用了 **HSUM（无头系统用户模式）**，桌面登录账户为 `User 10`（数据目录 `/data/user/10/`），依赖硬编码 `User 0` 路径的旧版应用可能不兼容。
  - 官方系统级在线 OTA 已禁用；更新底包时请下载新版 clean recovery 重新跑修补流水线。
  - 低速 U 盘在首次冷启动 `dexopt` 阶段非常缓慢，强烈建议使用高速 USB 3.0+ 盘或内置 NVMe 独立空闲区。

---

## 安全红线设计（Chromebook UEFI 必读）

针对刷了 MrChromebox UEFI 的 Chromebook，本仓库的修补脚本强制执行以下防护：

1. **只读保护母版**：`android-desktop_signed_recovery_image.bin` 解压后自动设为只读 (`a-w`)，绝不原地篡改。
2. **彻底清除固件/EC/BIOS 刷写能力**：
   - 剥离内核参数 `spi-intel.writeable=1`、`spi-intel.ignore_protection_status=1`、`fred=on`；
   - 强制注入 `efi_pstore.pstore_disable=1` 与 `module_blacklist=cros_ec_debugfs,spi_intel,spi_intel_pci,spi_nor,mtd,tpm,tpm_tis,tpm_tis_core,tpm_tis_spi,tpm_tis_i2c_cr50,tpm_crb`；
   - 物理删除第一阶段 ramdisk 与 `/vendor` 里的 `spi-*`/`mtd`/`tpm*` 模块和 `flashrom`/`futility`/`vpd`/`fwtool`/`elogtool`/`fwupd*`/`ota_recovery_updater`/`ec-executor`/`ap-ec-fw.zip`；
   - 用静态安全空桩 (`src/crossystem-stub.c`) 替换 `/vendor/bin/crossystem`，保留无牙空壳 `vpd-executor` 防止 `DesktopRepairModeService` 触发 watchdog 死循环。
3. **移除 Lapis 功耗墙硬写**：删除 `vendor/etc/init/*.rc` 中对 `intel-rapl` (PL1=25W/PL2=55W) 和 `tcc_offset` 的强写，保护 15W TDP 处理器。
4. **锁死内置盘自动挂载**：移除 `fstab.android-desktop` 中非 USB 的 `voldmanaged=` 条目，防止系统弹窗误格式化宿主硬盘。

---

## 仓库目录结构

```text
.
├── README.md                              # 本说明文档
├── docs/AI_GUIDE.md                       # 面向 AI 编程助手的跨机型/跨发行版详细改造与排雷指南
├── src/crossystem-stub.c                  # 替代 /vendor/bin/crossystem 的安全空桩源码
├── patches/
│   ├── kernel/                            # GKI 6.18.21 精选 4 补丁 (#UD 模拟 / fb 交接 / 禁 Ctrl+Alt+Del)
│   └── mesa/                              # Mesa Android 长属性名截断修复补丁
└── scripts/
    ├── lib/
    │   ├── common.sh                      # 100% 相对仓库根目录的路径解析（零绝对路径）
    │   ├── lp_super.py                    # 极简透明的 Android super (liblp) 稀疏重建工具
    │   ├── mk_boot_bundle.py              # 可选最小 UEFI 串口启动原型脚本
    │   └── ota_helper.py                  # 零依赖 Google Checkin OTA 查询、CrAU 解析与 Range 抽工具
    ├── 00_download_and_unpack.sh          # 下载/解包官方 Lapis Recovery + 切 raw/unpacked + 编 secilc
    ├── 01_build_kernel.sh                 # 同构重编 GKI 6.18.21 内核 + 4503 符号 kABI 0 差异校验
    ├── 02_build_boringssl.sh              # 下载 NDK r28c + 编 -march=x86-64-v3 FIPS BoringSSL + crossystem-stub
    ├── 03_extract_emu_assets.py           # 下载 API 37 x86_64 模拟器镜像 + 提取通用基础库与软 KeyMint/Gatekeeper
    ├── 04_prepare_firmware.sh             # 提取并解压 i915 / AX201 / BT / SOF RT5682+MAX98357A 未压缩固件
    ├── 05_build_setup_no_ota.sh           # 生成跳过开机 121 MB 强制更新的静态 RRO (KledSetupNoOta.apk)
    ├── 06_build_audio_pack.sh             # 生成 Kled 声卡路由配置 + NDK 编译 0 非法指令 kled-mixer
    ├── 07_build_mesa_iris.sh              # 自包含交叉编译 Mesa 26.2.4 (Intel iris + QEMU virgl + softpipe)
    ├── 08_build_uefi_disk.sh              # [需 sudo] 汇总封盘 + secilc Enforcing 门禁 -> out/kled-alos-uefi.img
    ├── 09_build_sukisu_initrd.sh          # [可选] 注入 SukiSU Nova v3.0.0 LKM 内核级 Root
    ├── 10_ota_update_raw.sh               # [可选] 宿主机离线拉取官方 delta/full OTA 对 raw/ 打补丁并体检
    ├── test_qemu_disk.sh                  # QEMU + OVMF UEFI + KVM + VirGL 3D 验证
    ├── deploy_flash_usb.sh                # [需 sudo] 独立 U 盘安全写入（三重防误刷）
    ├── deploy_install_nvme_free.sh        # [需 sudo] 通用内置磁盘未分配空闲区安装（全参数化）
    ├── deploy_enable_nvme_sukisu.sh       # [需 sudo][可选] 为内置 NVMe 独立引导分区启用 SukiSU Nova Root
    └── deploy_upgrade_nvme_keepdata.sh    # [需 sudo][可选] 内置磁盘 100% 保数据原地无损热升级（不动 metadata/userdata）
```

---

## 从下载开始的完整构建流水线

### 前置宿主依赖（请让 AI 按你的发行版自动安装对应包）

以 **Arch Linux** 为例：

```bash
sudo pacman -S --needed \
  base-devel git curl unzip zip pigz zstd lz4 xz cpio \
  python cmake ninja go jdk-openjdk pkgconf openssl \
  llvm clang libclc spirv-llvm-translator \
  erofs-utils gptfdisk dosfstools e2fsprogs attr grub \
  linux-firmware qemu-full edk2-ovmf
```

> Ubuntu / Debian / Fedora 的包名略有差异（例如 `libclc-dev`、`libllvmspirvlib-dev`、`erofs-utils`、`gdisk`、`grub-efi-amd64-bin`、`ovmf`），请让 AI 根据你的发行版自动映射并安装。

### 分步运行（除 Step 8 和真机写盘外全程免 root）

```bash
# 0. 下载官方 Lapis 16833189 恢复镜像（~7.3 GiB）并解压、切分区、编译离线 secilc
#    如果已手动下载 recovery.zip 或 .bin，可将其路径作为参数传入
./scripts/00_download_and_unpack.sh

# 1. 同构重编 GKI 6.18.21 内核（含 4503 符号 kABI 0 差异强门禁）
#    中国大陆用户可设置环境变量加速 Clang 检出：
#    AOSP_CLANG_GIT_URL=https://mirrors.tuna.tsinghua.edu.cn/git/AOSP/platform/prebuilts/clang/host/linux-x86.git ./scripts/01_build_kernel.sh
./scripts/01_build_kernel.sh

# 2. 自动下载 Android NDK r28c，编译 -march=x86-64-v3 FIPS BoringSSL 与 crossystem-stub
./scripts/02_build_boringssl.sh

# 3. 自动下载 Android 17 x86_64 模拟器镜像，校验并提取通用 bionic/libz 与软 KeyMint/Gatekeeper
./scripts/03_extract_emu_assets.py

# 4. 提取并解压 Kled 真机固件（i915 / AX201 / Intel BT / sof-bin RT5682+MAX98357A）
./scripts/04_prepare_firmware.sh

# 5. 自动下载 build-tools r37，生成跳过开机强制 OTA 的静态 RRO 覆盖包
./scripts/05_build_setup_no_ota.sh

# 6. 生成 Kled 声卡配置包与 0 非法指令 kled-mixer
./scripts/06_build_audio_pack.sh

# 7. 自包含交叉编译 Mesa 26.2.4 (Intel iris + QEMU virgl + softpipe)
./scripts/07_build_mesa_iris.sh

# 8. 汇总改造 EROFS（保留全部 SELinux xattr）、通过 secilc Enforcing 门禁并产出 UEFI 磁盘镜像
sudo ./scripts/08_build_uefi_disk.sh
```

完成后将产出稀疏磁盘镜像 `out/kled-alos-uefi.img`（逻辑 25 GiB，实际约 3.6 GiB）。

### QEMU OVMF (UEFI) 桌面回归验证（强烈建议先于真机执行！）

```bash
./scripts/test_qemu_disk.sh          # 自动选择 SDL / GTK VirGL 3D 窗口
# 或无头测试：
./scripts/test_qemu_disk.sh headless
```

### 真机部署（二选一）

1. **安全写入独立 USB 3.0+ 盘（推荐首次真机试跑）**：
   ```bash
   sudo ./scripts/deploy_flash_usb.sh /dev/sdX
   ```
   重启在 MrChromebox 画面按 `Esc` -> `Boot Menu` 选择该 USB 设备启动。

2. **安装到内置 NVMe 预留的未分配空闲区（多系统共存，请先用 `sudo parted /dev/nvme0n1 unit s print free` 核对精确空闲扇区！）**：
   ```bash
   sudo ./scripts/deploy_install_nvme_free.sh \
     --disk /dev/nvme0n1 \
     --start-sector <起始扇区> \
     --end-sector <结束扇区> \
     --first-part-num <新分区起始编号>
   ```

3. **（可选）启用内核级 Root（SukiSU Nova v3.0.0 LKM 模式，保留原版无 Root 启动项）**：
   ```bash
   sudo ./scripts/deploy_enable_nvme_sukisu.sh --efi-part /dev/nvme0n1pX
   ```

### 后续系统升级（宿主机离线增量 OTA + 100% 保数据原地热升级）

由于我们主动删除了系统内置的 `update_engine` 以保护主板固件与 EROFS 定制补丁，后续 Google 发布月度增量/全量 OTA（例如 `CL3B.260622.286.R2 -> CL3B.260622.301.R2`，安全补丁 `2026-12-01`）时，可在 Linux 宿主机上**离线完成增量打补丁与原地无损保数据升级**（完全保留 `metadata` 加密密钥与 `userdata` 中的全部应用、登录态与设置）：

```bash
# 1. 向 Google Checkin 查询最新官方 delta/full OTA，自动下载并调用 AOSP ota_extractor 对纯净 raw/ 打补丁 + 体检
#    产出 raw-ota/<BUILD_ID>/ 与 unpacked-ota/<BUILD_ID>/（若同属 6.18.21-android17-5 KMI 且 0 CRC 冲突可免重编内核）
./scripts/10_ota_update_raw.sh

# 2. 为新版本生成防强制更新 RRO（将 <BUILD_ID> 替换为实际版本号，例如 CL3B.260622.301.R2）
UNPACKED_DIR=unpacked-ota/<BUILD_ID> OUT_DIR_SETUP=build/setup-no-ota-<BUILD_ID> \
  ./scripts/05_build_setup_no_ota.sh

# 3. 打包新版完整 UEFI 磁盘镜像（自动隔离缓存，必须通过离线 secilc 3.11 Enforcing 门禁）
#    注意：若免重编复用原 KMI 内核，必须加 SYSTEM_DLKM_IMG=raw/system_dlkm_a.img 以配对原内核 X.509 GKI 签名，
#    否则 ptp.ko / iwlmvm.ko (Wi-Fi) 与 btbcm.ko (蓝牙) 会因受保护符号验签失败而无法加载！
sudo RAW_DIR=raw-ota/<BUILD_ID> UNPACKED_DIR=unpacked-ota/<BUILD_ID> \
  SYSTEM_DLKM_IMG=raw/system_dlkm_a.img \
  PATCHED_DIR=build/erofs-patched-<BUILD_ID> \
  NOOTA_APK=build/setup-no-ota-<BUILD_ID>/KledSetupNoOta.apk \
  OUT_IMG=out/kled-alos-uefi-<BUILD_ID>.img \
  ./scripts/08_build_uefi_disk.sh --clean

# 4. （可选 Root）同步生成新版 SukiSU Nova initrd
RAW_DIR=raw-ota/<BUILD_ID> ./scripts/09_build_sukisu_initrd.sh \
  "$(sudo blkid -s PARTUUID -o value /dev/nvme0n1p<N>)" \
  build/sukisu/initrd-ksu-<BUILD_ID>.img internal

# 5. 先用 QEMU (-snapshot) 回归验收新镜像，再执行内置磁盘 100% 保数据原地升级（严禁触碰 metadata 与 userdata！）
sudo ./scripts/deploy_upgrade_nvme_keepdata.sh \
  --disk /dev/nvme0n1 \
  --first-part-num <KLED-EFI_分区号> \
  --img out/kled-alos-uefi-<BUILD_ID>.img \
  --initrd-ksu build/sukisu/initrd-ksu-<BUILD_ID>.img   # 未用 Root 可省略本行
```

> **升级重要注意事项**：请勿在 Root 下的 `/data/adb/service.d/` 或 `/data/adb/post-fs-data.d/` 保留修改系统/硬件的开机启动脚本（例如 `mount --bind` 覆盖旧版 `/vendor` 配置或强行重启 HAL 服务），跨版本升级后极易导致一屏结束黑屏卡死。如需持久化系统定制，请直接改入 `scripts/08_build_uefi_disk.sh` 打包进只读分区并通过 `secilc` 校验。

---

## 致谢与免责声明

- **致谢**：
  - [Project Churro (`alesimula/project-churro`)](https://github.com/alesimula/project-churro) 与 `google-ota-prober`：内核 `#UD` 指令模拟补丁（`vex-emulate.patch`）、固件帧缓冲交接补丁、Google Checkin OTA 协议与多项 Android 17 Desktop 移植原理参考。
  - [MrChromebox](https://mrchromebox.tech/)：为 Chromebook 提供出色的开源 UEFI Full ROM 固件。
  - Google AOSP / GKI、Mesa 3D、Sound Open Firmware (`sof-bin`)、SELinux Userspace、BoringSSL 与 SukiSU Nova 上游社区。
- **免责声明**：刷写磁盘分区、修改引导菜单与在非官方硬件上运行系统存在数据丢失与变砖风险。请务必提前备份重要数据，先在 QEMU 与独立 U 盘中验证，并在充分理解每一步操作（或由 AI 结合你的真实硬件核查）后再部署到主力设备。
