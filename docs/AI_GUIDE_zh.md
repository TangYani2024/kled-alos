# AI Agent 端到端移植与跨环境适配手册

> **[English](AI_GUIDE.md)** | **简体中文**

本文档专为 AI 编程助手（Claude Code / Antigravity CLI / Codex / Cursor 等）编写，旨在帮助你**先探测用户当前设备的精确硬件与宿主系统环境，再对仓库中的修补脚本做出针对性调整，安全高效地跑完从下载原镜像到真机点亮的全流程**。

---

## 1. 第一步：永远先采集用户真实环境（不要盲跑默认脚本）

在运行任何脚本之前，请先用只读命令采集目标机器与宿主构建环境信息（注意不要把磁盘序列号、UUID、MAC 等隐私写入仓库或公开日志）：

```bash
# 1. DMI / 机型与 BIOS 版本
for f in sys_vendor product_name product_family product_version board_name bios_vendor bios_version; do
  printf "%-18s: %s\n" "$f" "$(cat /sys/class/dmi/id/$f 2>/dev/null || echo N/A)"
done

# 2. CPU 型号与指令集（重点看是否支持 avx2 / gfni / avx_vnni / sha_ni / vaes / avx512）
grep -m1 'model name' /proc/cpuinfo
grep -m1 '^flags' /proc/cpuinfo | tr ' ' '\n' | grep -E '^(avx2|gfni|avx_vnni|sha_ni|vaes|vpclmulqdq|avx512f)$' | sort -u

# 3. PCI 外设（重点看 00:02.0 核显、Wi-Fi、Audio/cAVS、NVMe）
lspci -nn | grep -iE 'VGA|3D|Display|Network|Audio|Multimedia|NVMe|I2C'

# 4. 音频编解码器与触控设备 ACPI ID
ls /sys/bus/acpi/devices/ 2>/dev/null | grep -iE '10EC|RT56|MX98|MAX9|DA72|CS42|ELAN|SYNA|ATML|GOOG'

# 5. 内屏分辨率与背光 sysfs 路径
cat /sys/class/drm/card*-eDP-*/modes 2>/dev/null | head -n 3
ls -d /sys/devices/pci0000:00/*/drm/card*/card*-eDP-*/intel_backlight 2>/dev/null || true

# 6. 宿主机发行版、工具链与固件目录
cat /etc/os-release | grep -E '^(ID|PRETTY_NAME)='
ls -d /usr/lib/firmware /lib/firmware 2>/dev/null
```

---

## 2. 按硬件差异定制脚本的精准对照表

| 差异维度 | 默认（Google Kled rev7） | 如果用户设备不同，应修改的位置 |
| :--- | :--- | :--- |
| **CPU 指令集** | Comet Lake-U (`-march=x86-64-v3`) | 最低要求支持 AVX2 (Haswell+)。通过 `TARGET_MARCH=x86-64-v3` 编译 BoringSSL/Mesa/工具；`patches/kernel/vex-emulate.patch` 负责兜底少量剩余的新指令。 |
| **核显驱动** | Intel Gen9.5 (`8086:9b41` -> `i915` + Mesa `iris`) | `01_build_kernel.sh` 中核显模块 (`DRM_I915` / `DRM_AMDGPU`) 与 `07_build_mesa_iris.sh` 的 `-Dgallium-drivers=`（如 Intel 用 `iris`，AMD 用 `radeonsi`，老 Intel Gen8 用 `crocus`）；同时在 `04_prepare_firmware.sh` 提取匹配 GPU 的未压缩固件。 |
| **Wi-Fi / 蓝牙** | Intel AX201 CNVi (`iwlwifi-QuZ-a0-hr-b0-*` + `ibt-19-0-4.*`) | 查看用户 `dmesg | grep -iE 'iwlwifi|Bluetooth: hci|Direct firmware'` 确定实际加载的固件文件名，修改 `04_prepare_firmware.sh`。注意保留 `iommu.passthrough=1` 可避免多款 Intel Wi-Fi 在 Android 内核下触发 IOMMU unmap 崩溃。 |
| **声卡与拓扑** | `sof-cml.ri` + `sof-cml-rt5682-max98357a.tplg` | 检查用户 Linux 下 `aplay -l`、`cat /proc/asound/cards` 与 `dmesg | grep -i sof`：不同 Hatch 子机型可能用 `da7219` / `cs42l42` / `max98373` / `rt1011`。同步更新 `04_prepare_firmware.sh` 的 `.tplg` 文件和 `06_build_audio_pack.sh` 的 PCM 编号及 `mixer_paths.xml`。 |
| **屏幕 DPI 与背光** | `2256x1504` -> `KLED_LCD_DENSITY=200`；背光 `card1-eDP-1` | 1080p 笔记本建议 `KLED_LCD_DENSITY=160`（直接传环境变量给 `08_build_uefi_disk.sh`）。检查真机 `card0` 还是 `card1` 对应 eDP 背光，必要时在 `08_build_uefi_disk.sh` 的 `vendor_sepolicy.cil` 同步补一条 `card0-eDP-1` `genfscon`。 |
| **底包版本变化** | `lapis-user / 16833189` (`CL3B.260622.286.R2`, API 37) | 如更换更新版本的 recovery 镜像：`01_build_kernel.sh` 会自动从 `boot_a/kernel` 解析新 GKI build ID；但 `02_build_boringssl.sh` 的 `BORINGSSL_REV` 需与新镜像 `libcrypto.so` 导出符号匹配（脚本自带 100% 符号门禁，缺符号会自动拦下并输出缺失列表）。 |
| **磁盘与分区布局** | `deploy_install_nvme_free.sh` 全参数化 | **严禁硬编码或猜测扇区**。先用 `sudo parted <disk> unit s print free` 查出连续未分配空闲区，再通过 `--disk --start-sector --end-sector --first-part-num` 显式传入。 |

---

## 3. 跨 Linux 发行版依赖提示

- **Arch Linux**：
  `base-devel git curl unzip pigz zstd lz4 xz cpio python cmake ninja go jdk-openjdk pkgconf openssl llvm clang libclc spirv-llvm-translator erofs-utils gptfdisk dosfstools e2fsprogs attr grub linux-firmware qemu-full edk2-ovmf`
- **Ubuntu 24.04+ / Debian**：
  - 安装 `llvm-dev libclang-dev libclc-dev libllvmspirvlib-dev clang ninja-build pkg-config python3-venv erofs-utils gdisk dosfstools e2fsprogs attr grub-efi-amd64-bin grub-common qemu-system-x86 ovmf linux-firmware golang-go openjdk-21-jdk-headless cmake pigz zstd lz4 cpio`；
  - Ubuntu 自带的 `secilc` (3.5) 过旧无法编译 Android 17 策略，`00_download_and_unpack.sh` 已内置源码静态编译 `secilc 3.11`，无需手动处理；
  - 若 `erofs-utils` 低于 1.7 导致 `fsck.erofs --xattrs` 不可用，请从上游源码编译最新版 `erofs-utils`。
- **Fedora**：
  `gcc gcc-c++ clang llvm-devel libclc spirv-llvm-translator-devel meson ninja-build pkgconf-pkg-config python3 cmake golang java-latest-openjdk-devel erofs-utils gdisk dosfstools e2fsprogs attr grub2-efi-x64-modules grub2-tools-extra linux-firmware qemu-system-x86 edk2-ovmf pigz zstd lz4 cpio`

---

## 4. 关键工程排雷备忘（已踩过并内置解决）

在定制或排错时，请牢记以下 8 条实测结论，避免重复踩坑：

1. **不要删除 `vpd-executor` 服务本身**：
   `system_server` 中的 `DesktopRepairModeService` 会永久 `waitForService(IVpdExecutor)` 直到触发 watchdog 重启。正确做法是保留 `vpd-executor` 空壳，但**物理删除 `/vendor/bin/vpd`**（`08_build_uefi_disk.sh` 已强制断言 `/vendor/bin/vpd` 不存在）。
2. **Android 17 GKI 内核未开启 `CONFIG_FW_LOADER_COMPRESS`**：
   直接拷贝 Arch/Fedora 的 `.zst` 或 `.xz` 固件进 `/vendor/firmware/` 会全部加载失败，必须解压为原始未压缩文件（`04_prepare_firmware.sh` 已自动解压）。
3. **AX201 Wi-Fi 必须带 `iommu.passthrough=1`**：
   否则 `iwlmvm` 在该 GKI 内核下极易触发 IOMMU unmap 崩溃风暴。
4. **不要用宿主机 `gcc -static` 编译放进 Android 的工具**：
   现代发行版的静态 glibc（如 `strlen`/`strchr`）可能隐含 AVX-512 指令，在无 AVX-512 的 10 代酷睿上直接触发 `SIGILL`。所有放入 Android 的 C 工具（`crossystem-stub`、`kled-mixer`）均已改用 **NDK `-march=x86-64-v3`** 编译。
5. **写入 `super` 到物理分区时必须按精确字节偏移**：
   `super` 起始扇区可能不是 4 MiB 整倍数，使用 `dd bs=4M skip=...` 会向下取整导致 `Logical partition metadata has invalid geometry magic signature`。`deploy_install_nvme_free.sh` 已改用 `iflag=skip_bytes,count_bytes`。
6. **QEMU 测试必须将 GPU 固定在 `PCI 00:02.0` (`addr=0x2`)**：
   原厂 SELinux `genfscon` 写死了 `/devices/pci0000:00/0000:00:02.0/drm/...` 为 `sysfs_gpu`，变动槽位会导致 GPU 权限被拒。
7. **修改 `init_boot_a` 注入 SukiSU 时切勿以普通用户解包再打包**：
   普通用户 `cpio -idmu` 会丢失 `dev/null` 等字符设备节点。`09_build_sukisu_initrd.sh` 采用纯 Python 字节流无损解析/重写 `newc` cpio。
8. **SELinux 扩展属性铁律**：
   `unpacked/` 仅供非 root 审计查阅；任何重新打包进 EROFS 的文件变更都必须在 `sudo ./scripts/08_build_uefi_disk.sh` 中对 `raw/*.img` 以 `fsck.erofs --xattrs --preserve` 解包、原地覆写内容（不破坏原 xattr 或显式 `setfattr`），并必须通过离线 `secilc 3.11` 编译门禁。
9. **离线增量 OTA 与保数据升级要点（真机实测验证）**：
   - `10_ota_update_raw.sh` 直接在宿主机对纯净 `raw/*.img` 跑官方 delta/full 补丁，零改动只读母版。只要新旧 GKI 内核同属同一 KMI（例如 `6.18.21-android17-5`）且全部 `system_dlkm_a` / `vendor_dlkm_a` 模块符号 CRC 为 `0` 冲突，即可免重编复用已编好的内核。
   - **GKI `system_dlkm_a` 签名配对铁律**：每次官方 GKI 构建都会随机生成新的 X.509 内核签名密钥。若免重编复用原内核，**必须在 `08_build_uefi_disk.sh` 中传入 `SYSTEM_DLKM_IMG=raw/system_dlkm_a.img`** 以配对原内核信任的签名，否则 `ptp.ko` / `btbcm.ko` 会因 `Cannot use protected symbol (err -13)` 拒载，连带导致 `iwlmvm.ko` (AX201 Wi-Fi) 与蓝牙失效！
   - **不要使用 `/data/adb/service.d/` 或 `post-fs-data.d/` 编写修改系统/硬件的开机脚本**：跨版本 OTA 后旧版开机脚本（如 bind-mount 覆盖 `/vendor` 配置、强行重启 HAL 服务）极易导致一屏结束后黑屏只剩鼠标。需要持久化修改系统功能时，应直接改入 `08_build_uefi_disk.sh` 打包进只读 EROFS 分区并通过 `secilc 3.11` 门禁。
   - `05_build_setup_no_ota.sh` 会将签名私钥持久化至 `build/setup-no-ota-keystore.jks`，确保跨版本保数据升级时 `org.kled.overlay.setupnoota` 签名指纹一致。
   - `deploy_upgrade_nvme_keepdata.sh` 仅更新 `KLED-EFI`、`vbmeta_a`、`boot_a`、`init_boot_a`、`vendor_boot_a` 与 `super`，严禁触碰 `metadata`（加密密钥）与 `userdata`（全部用户应用与数据）。
