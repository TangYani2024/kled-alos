# kled-alos — Local ALOS (Googlebook OS / Android 17 Desktop) Patching Pipeline for Google Kled

> **English** | **[简体中文](README_zh.md)**

A transparent, modular, zero-hardcoded-path local patching and build pipeline that converts Google's official **ALOS (Android 17 Desktop / Googlebook OS)** recovery image into a safe, UEFI-bootable disk image for **Google Kled (Acer Chromebook Spin 713, `MrChromebox` UEFI Full ROM)** and QEMU/KVM.

<p align="center">
  <img src="docs/assets/kled-alos-desktop.jpg" alt="Google Kled (Acer Chromebook Spin 713) running ALOS Android 17 Desktop at 2256x1504 with SELinux Enforcing and optional SukiSU Nova LKM" width="900">
  <br>
  <sub>Real hardware screenshot on Google Kled rev7 (i5-10210U, 16 GB RAM, 2256×1504 eDP): GKI 6.18.21 (0/4503 kABI diff), Mesa 26.2.4 Intel iris, SELinux Enforcing, Wi-Fi, battery gauge, and optional SukiSU Nova v3.0.0 LKM root.</sub>
</p>

> **No proprietary binaries or official images are redistributed in this repository.** Official recovery images, GKI kernel sources, Android NDK, Android 17 emulator generic libraries, Mesa, `sof-bin`, and optional SukiSU Nova assets are downloaded locally from their upstream sources and verified during the build.

---

## Strongly Recommended: Let Your AI Coding Assistant Read This Repo & Adapt It to Your Machine

> **Every device SKU and Linux host environment is different — do NOT blindly run scripts or flash disks without checking your hardware!**
>
> 1. **Even "Google Kled" / `Google_Hatch` has multiple hardware variants**: Different production revisions (`rev`), CPUs (i3/i5/i7), Wi-Fi/BT cards, audio codecs/amplifiers, touchpads/touchscreens, display resolutions, and backlight sysfs paths vary across units.
> 2. **Host Linux environments differ**: Package names, `OVMF` firmware paths, `linux-firmware` compression formats (`.zst` / `.xz` / raw), LLVM/`libclc` versions, and disk partition layouts differ across Arch, Ubuntu, Debian, and Fedora.
> 3. **Firmware & disk safety matters**: On Chromebooks running MrChromebox UEFI Full ROM, SPI Flash is writable and internal NVMe drives usually hold existing OSes. Every kernel flag, firmware binary, and partition boundary must match your exact machine.

**Best workflow**: Clone this repository and hand it directly to your AI coding assistant (Claude Code, Antigravity CLI, Codex, Cursor, etc.) with a prompt like this:

```text
Please read README.md and docs/AI_GUIDE.md in this repository first.
Then inspect my machine's exact hardware (DMI, CPU flags, lspci, ACPI audio/input IDs, display resolution/backlight path, and host Linux distro/toolchain),
compare it against the tested Google Kled rev7 baseline, list any differences, and adapt the scripts as needed (firmware, audio topology, LCD density, host dependencies).
After that, guide me step-by-step from downloading the official recovery image through building, verifying in QEMU OVMF first, and safely deploying to a USB drive or free disk space.
Strictly keep all Chromebook SPI/BIOS/EC safety guardrails intact and never touch my existing OS partitions.
```

See the dedicated AI adaptation & troubleshooting guide: **[`docs/AI_GUIDE.md`](docs/AI_GUIDE.md)** (Chinese: [`docs/AI_GUIDE_zh.md`](docs/AI_GUIDE_zh.md)).

---

## Exact Tested Hardware & Build Environment

The table below documents the **exact hardware SKU and host environment** verified 100% end-to-end on real hardware. If your Kled or another Hatch/Comet Lake Chromebook differs on any row, have your AI assistant cross-check [`docs/AI_GUIDE.md`](docs/AI_GUIDE.md) before building.

### 1. Target Device (Exact Google Kled SKU)

| Component | Exact Tested Hardware | Notes / Porting Details |
| :--- | :--- | :--- |
| **Commercial Model** | Acer Chromebook Spin 713 (`CP713-2W`) | `Google_Hatch` platform / `Kled` |
| **Exact DMI Identity** | `sys_vendor=Google` / `product_name=Kled` / `product_family=Google_Hatch` / `board_name=Kindred` / `product_version=rev7` | Other `rev` or Hatch derivatives may use different codecs/touchscreens |
| **UEFI Firmware** | `coreboot` / `MrChromebox-2609.3` (x86_64 UEFI Full ROM) | Standard UEFI boot; **SPI Flash is writable — safety guardrails are mandatory** |
| **CPU** | `Intel(R) Core(TM) i5-10210U` (Comet Lake-U, 4C/8T) | AVX2 / `x86-64-v3`; **lacks GFNI / AVX-VNNI / AVX-IFMA / SHA-NI / VAES / FRED / AVX-512** |
| **RAM** | `16 GB` | — |
| **Integrated GPU** | `Intel CometLake-U GT2 [UHD Graphics]` (`PCI 00:02.0`, `[8086:9b41]`, rev 02) | `i915.ko` + Mesa 26.2.4 `iris` GL + stock ANV Vulkan |
| **Display Panel** | `2256×1504` (3:2 2K eDP) | Configured with `ro.sf.lcd_density=200` and `card1-eDP-1/intel_backlight` SELinux label |
| **Wi-Fi / Bluetooth** | `Intel Wi-Fi 6 AX201 CNVi` (`PCI 00:14.3`, `[8086:02f0]`) | Uncompressed `iwlwifi-QuZ-a0-hr-b0-*` + `intel/ibt-19-0-4.{sfi,ddc}`; requires `iommu.passthrough=1` |
| **Audio DSP & Codecs** | `Intel 400 Series HD Audio / cAVS` (`PCI 00:1f.3`, `[8086:02c8]`) + `Realtek RT5682` (`ACPI 10EC5682:00`) + `Maxim MAX98357A` (`ACPI MX98357A:00`) | `sof-cml.ri` + `sof-cml-rt5682-max98357a.tplg` |
| **Touchpad / Touch / Stylus** | `Elan Touchpad` (`I2C 04f3:00bf`, `ELAN0000:00`) + `ELAN9004` Touchscreen/Stylus (`I2C 04f3:2a49`, `ELAN9004:00`) | Stock `vendor_dlkm` already ships `elan_i2c.ko` and `i2c-hid-acpi.ko` |
| **Chromebook EC** | `cros_ec` (`ACPI GOOG0002/0003/0004/0006/0007/000A`) | Lid switch, tablet mode, battery gauge |
| **Internal NVMe** | `Silicon Motion SM2263EN/SM2263XT` (`[126f:2263]`) | Verified multi-booting alongside Arch Linux & Windows 10 in dedicated free space |

### 2. Official Image Baseline & Host Build Environment

| Item | Verified Baseline |
| :--- | :--- |
| **Official Recovery Image** | `lapis-user / 16833189` (`CL3B.260622.286.R2`, Android 17 Desktop, API 37 / 37.1) |
| **Stock GKI Kernel** | `6.18.21-android17-5-g0e2640c903c1-ab16560873` (rebuilt with **0 / 4503** kABI CRC differences) |
| **Build Host OS** | Arch Linux (kernel `7.2.14-arch1-1`) |
| **Host Toolchain Versions** | `GCC 16.2.1`, `Clang/LLVM 23.1.5`, `libclc`, `spirv-llvm-translator`, `Python 3.14.9`, `Meson 1.12.1` (isolated venv), `Ninja 1.13.2`, `Go`, `OpenJDK (keytool)`, `CMake`, `erofs-utils`, `sgdisk 1.0.10`, `dosfstools`, `e2fsprogs 1.47.4`, `grub`, `QEMU 11.1.3` + KVM + OVMF |

### 3. Real-Hardware Verification Status

- **Verified working**: MrChromebox UEFI boot, 100% kABI-compatible GKI 6.18.21 kernel loading all stock `vendor_dlkm` modules, **SELinux Enforcing** (verified offline with `secilc 3.11`), `fscrypt`-encrypted `userdata`, Intel UHD 2K desktop with Mesa `iris` 3D acceleration, Elan touchpad, AX201 Wi-Fi 6, battery reporting, static RRO bypassing the 121 MB mandatory SetupWizard OTA, USB live boot & internal NVMe multi-boot, and optional SukiSU Nova v3.0.0 LKM root.
- **Known caveats / limitations**:
  - **Internal audio, camera, and built-in on-device AI (Google AICore / Gemini Nano)** are currently broken or unavailable (Panther Lake NPU / AICore components are stripped).
  - Hardware security (Trusty / StrongBox / GSC) is replaced by stock AOSP software `KeyMint` and software `Gatekeeper` (no hardware-backed Play Integrity).
  - Android 17 Desktop uses **HSUM (Headless System User Mode)** — the interactive desktop user is `User 10` (`/data/user/10/`), so legacy apps that hardcode `/data/data/` (`User 0`) may refuse to run.
  - On-device system OTA is disabled; to update, fetch a newer clean recovery image and re-run the pipeline.
  - Slow USB flash drives make first-boot `dexopt` very sluggish; use a fast USB 3.0+ drive or a dedicated internal NVMe free-space region.

---

## Chromebook UEFI Safety Guardrails

Because MrChromebox UEFI Chromebooks expose writable SPI Flash and share storage with existing OSes, the build enforces these non-negotiable guardrails:

1. **Read-only source image**: `android-desktop_signed_recovery_image.bin` is marked read-only (`chmod a-w`) immediately after extraction.
2. **Complete removal of BIOS / EC / SPI / VPD flashers**:
   - Strips `spi-intel.writeable=1`, `spi-intel.ignore_protection_status=1`, and `fred=on` from kernel `cmdline`;
   - Injects `efi_pstore.pstore_disable=1` and `module_blacklist=cros_ec_debugfs,spi_intel,spi_intel_pci,spi_nor,mtd,tpm,tpm_tis,tpm_tis_core,tpm_tis_spi,tpm_tis_i2c_cr50,tpm_crb`;
   - Physically removes `spi-*`/`mtd`/`tpm*` early DLKMs and `/vendor` tools (`flashrom`, `futility`, `vpd`, `fwtool`, `elogtool`, `fwupd*`, `ota_recovery_updater`, `ec-executor`, `ap-ec-fw.zip`);
   - Replaces `/vendor/bin/crossystem` with a harmless NDK-compiled stub (`src/crossystem-stub.c`), and keeps the toothless `vpd-executor` shell while asserting `/vendor/bin/vpd` is deleted (preventing `DesktopRepairModeService` watchdog hangs).
3. **Thermal / power-limit protection**: Strips Lapis-specific `intel-rapl` (PL1=25W / PL2=55W) and `tcc_offset` sysfs writes from `vendor/etc/init/*.rc` to protect 15W Comet Lake-U laptops.
4. **Internal disk protection**: Removes non-USB `voldmanaged=` entries from `fstab.android-desktop` so Android never offers to format existing internal Linux/Windows partitions.

---

## Repository Layout

```text
.
├── README.md                              # English overview (this file)
├── README_zh.md                           # Chinese overview (简体中文)
├── docs/
│   ├── AI_GUIDE.md                        # AI Agent adaptation & troubleshooting manual (EN)
│   ├── AI_GUIDE_zh.md                     # AI Agent adaptation & troubleshooting manual (ZH)
│   └── assets/kled-alos-desktop.jpg       # Real hardware 2K desktop screenshot
├── src/crossystem-stub.c                  # Safe stub replacing /vendor/bin/crossystem
├── patches/
│   ├── kernel/                            # 4 GKI 6.18.21 patches (#UD emulation, fb handoff, no CAD)
│   └── mesa/                              # Mesa Android long property name patch
└── scripts/
    ├── lib/
    │   ├── common.sh                      # 100% REPO_ROOT-relative paths (zero hardcoded paths)
    │   ├── lp_super.py                    # Transparent Android super (liblp) sparse builder
    │   ├── mk_boot_bundle.py              # Optional minimal UEFI serial boot helper
    │   └── ota_helper.py                  # Zero-dep Google Checkin OTA query, CrAU parser & HTTP Range extractor
    ├── 00_download_and_unpack.sh          # Download/unpack Lapis recovery + slice raw/unpacked + build secilc 3.11
    ├── 01_build_kernel.sh                 # Rebuild kABI-identical GKI 6.18.21 kernel (0/4503 CRC gate)
    ├── 02_build_boringssl.sh              # Fetch NDK r28c + build -march=x86-64-v3 FIPS BoringSSL & crossystem-stub
    ├── 03_extract_emu_assets.py           # Fetch API 37 x86_64 emulator image + extract generic bionic/libz & soft KeyMint/Gatekeeper
    ├── 04_prepare_firmware.sh             # Extract & decompress i915 / AX201 / BT / SOF RT5682+MAX98357A firmware
    ├── 05_build_setup_no_ota.sh           # Build static RRO KledSetupNoOta.apk to skip mandatory SetupWizard OTA
    ├── 06_build_audio_pack.sh             # Generate Kled SOF audio routing configs + NDK-built 0-AVX512 kled-mixer
    ├── 07_build_mesa_iris.sh              # Self-contained cross-build of Mesa 26.2.4 (iris + virgl + softpipe)
    ├── 08_build_uefi_disk.sh              # [sudo] Repack EROFS w/ SELinux xattrs + secilc gate -> out/kled-alos-uefi.img
    ├── 09_build_sukisu_initrd.sh          # [Optional] Losslessly inject SukiSU Nova v3.0.0 LKM root into initrd-ksu.img
    ├── 10_ota_update_raw.sh               # [Optional] Fetch official delta/full OTA on host, patch raw/ & run ABI checks
    ├── test_qemu_disk.sh                  # QEMU + OVMF UEFI + KVM + VirGL 3D verification
    ├── deploy_flash_usb.sh                # [sudo] Safety-guarded USB flasher
    ├── deploy_install_nvme_free.sh        # [sudo] Parameterized internal free-space multi-boot installer
    ├── deploy_enable_nvme_sukisu.sh       # [sudo][Optional] Add SukiSU Nova GRUB entry alongside stock entry
    └── deploy_upgrade_nvme_keepdata.sh    # [sudo][Optional] Lossless keep-data internal upgrade (preserves metadata/userdata)
```

---

## End-to-End Build Pipeline (Starting from Download)

### Prerequisites

On **Arch Linux**:

```bash
sudo pacman -S --needed \
  base-devel git curl unzip zip pigz zstd lz4 xz cpio \
  python cmake ninja go jdk-openjdk pkgconf openssl \
  llvm clang libclc spirv-llvm-translator \
  erofs-utils gptfdisk dosfstools e2fsprogs attr grub \
  linux-firmware qemu-full edk2-ovmf
```

> For Ubuntu / Debian / Fedora package mappings, see [`docs/AI_GUIDE.md`](docs/AI_GUIDE.md) or ask your AI assistant to install the equivalent packages for your distro.

### Build Steps (Rootless until Step 8)

```bash
# 0. Download official lapis-user/16833189 recovery (~7.3 GiB), unpack read-only mother image,
#    slice raw/ & unpacked/, extract ikconfig, and build offline secilc 3.11
#    (Optionally pass a local recovery.zip or .bin path as $1)
./scripts/00_download_and_unpack.sh

# 1. Rebuild kABI-identical GKI 6.18.21 kernel (enforces 0 / 4503 symbol CRC diff)
#    Optional mirror override: AOSP_CLANG_GIT_URL=... ./scripts/01_build_kernel.sh
./scripts/01_build_kernel.sh

# 2. Download NDK r28c, build -march=x86-64-v3 FIPS BoringSSL (100% ABI gate) & crossystem-stub
./scripts/02_build_boringssl.sh

# 3. Download Android 17 x86_64 emulator image, verify & extract generic bionic/libz + soft KeyMint/Gatekeeper
./scripts/03_extract_emu_assets.py

# 4. Extract & decompress Kled hardware firmware (i915 / AX201 / Intel BT / sof-bin RT5682+MAX98357A)
./scripts/04_prepare_firmware.sh

# 5. Download build-tools r37 and build static RRO KledSetupNoOta.apk
./scripts/05_build_setup_no_ota.sh

# 6. Build Kled SOF audio config pack & NDK-compiled kled-mixer
./scripts/06_build_audio_pack.sh

# 7. Self-contained cross-compile of Mesa 26.2.4 (Intel iris + QEMU virgl + softpipe)
./scripts/07_build_mesa_iris.sh

# 8. Patch & repack EROFS partitions (preserving SELinux xattrs), pass secilc Enforcing gate,
#    and assemble out/kled-alos-uefi.img (~3.6 GiB sparse, 25 GiB logical)
sudo ./scripts/08_build_uefi_disk.sh
```

### Verify in QEMU OVMF (UEFI + VirGL 3D) First

```bash
./scripts/test_qemu_disk.sh          # Auto-selects SDL or GTK VirGL 3D window
# Or headless smoke test:
./scripts/test_qemu_disk.sh headless
```

### Deploy to Real Hardware

1. **Flash to an independent USB 3.0+ drive (recommended first test)**:
   ```bash
   sudo ./scripts/deploy_flash_usb.sh /dev/sdX
   ```
   Reboot, press `Esc` at the MrChromebox splash screen -> `Boot Menu` -> pick your USB drive.

2. **Install into unallocated free space on an internal NVMe drive (multi-boot)**:
   First inspect exact free sectors with `sudo parted /dev/nvme0n1 unit s print free`, then run:
   ```bash
   sudo ./scripts/deploy_install_nvme_free.sh \
     --disk /dev/nvme0n1 \
     --start-sector <START_SECTOR> \
     --end-sector <END_SECTOR> \
     --first-part-num <FIRST_NEW_PART_NUM>
   ```

3. **(Optional) Add SukiSU Nova v3.0.0 LKM Root alongside the stock unrooted GRUB entry**:
   ```bash
   sudo ./scripts/deploy_enable_nvme_sukisu.sh --efi-part /dev/nvme0n1pX
   ```

### Future OS Updates (Offline Host Delta OTA + Lossless Keep-Data Upgrade)

Because in-OS `update_engine` is intentionally removed to protect motherboard firmware and custom EROFS patches, you can apply Google's monthly delta/full OTAs (e.g. `CL3B.260622.286.R2 -> CL3B.260622.301.R2`, security patch `2026-12-01`) **offline on your Linux host** and upgrade your internal NVMe install **without losing any apps, logins, or user data** (`metadata` fscrypt keys and `userdata` are never touched):

```bash
# 1. Query Google Checkin for the latest delta/full OTA, download & apply to clean raw/ via AOSP ota_extractor,
#    and run full kernel KMI/CRC, BoringSSL/bionic ABI, and firmware-safety checks:
./scripts/10_ota_update_raw.sh

# 2. Rebuild the static SetupWizard RRO for the new build (replace <BUILD_ID>, e.g. CL3B.260622.301.R2):
UNPACKED_DIR=unpacked-ota/<BUILD_ID> OUT_DIR_SETUP=build/setup-no-ota-<BUILD_ID> \
  ./scripts/05_build_setup_no_ota.sh

# 3. Assemble the updated UEFI disk image (isolated EROFS cache, enforced by offline secilc 3.11 gate):
#    IMPORTANT: When reusing the existing same-KMI kernel without rebuilding it, you MUST set
#    SYSTEM_DLKM_IMG=raw/system_dlkm_a.img so GKI protected-symbol signatures match (otherwise ptp.ko /
#    iwlmvm.ko Wi-Fi and btbcm.ko Bluetooth fail with "Cannot use protected symbol").
sudo RAW_DIR=raw-ota/<BUILD_ID> UNPACKED_DIR=unpacked-ota/<BUILD_ID> \
  SYSTEM_DLKM_IMG=raw/system_dlkm_a.img \
  PATCHED_DIR=build/erofs-patched-<BUILD_ID> \
  NOOTA_APK=build/setup-no-ota-<BUILD_ID>/KledSetupNoOta.apk \
  OUT_IMG=out/kled-alos-uefi-<BUILD_ID>.img \
  ./scripts/08_build_uefi_disk.sh --clean

# 4. (Optional Root) Rebuild the SukiSU Nova initrd for the new build:
RAW_DIR=raw-ota/<BUILD_ID> ./scripts/09_build_sukisu_initrd.sh \
  "$(sudo blkid -s PARTUUID -o value /dev/nvme0n1p<N>)" \
  build/sukisu/initrd-ksu-<BUILD_ID>.img internal

# 5. Verify in QEMU (-snapshot) first, then run the keep-data in-place upgrade (never touches metadata/userdata!):
sudo ./scripts/deploy_upgrade_nvme_keepdata.sh \
  --disk /dev/nvme0n1 \
  --first-part-num <KLED_EFI_PART_NUM> \
  --img out/kled-alos-uefi-<BUILD_ID>.img \
  --initrd-ksu build/sukisu/initrd-ksu-<BUILD_ID>.img   # omit if unrooted
```

> **Important Upgrade Note**: Do **not** place system/hardware-modifying boot scripts in Root's `/data/adb/service.d/` or `/data/adb/post-fs-data.d/` (such as bind-mounting old `/vendor` configs or restarting HALs). After an OTA upgrade, stale boot scripts frequently cause a black screen with only a mouse cursor. For persistent OS customization, integrate changes into `scripts/08_build_uefi_disk.sh` (packed into read-only EROFS and validated by offline `secilc`).

---

## Acknowledgments & Disclaimer

- **Acknowledgments**:
  - **[Project Churro (`alesimula/project-churro`)](https://github.com/alesimula/project-churro)** & `google-ota-prober` for the in-kernel `#UD` instruction emulator (`vex-emulate.patch`), firmware framebuffer handoff patches, Google Checkin OTA protocol references, and foundational Android 17 Desktop porting insights.
  - **[MrChromebox](https://mrchromebox.tech/)** for the open-source UEFI Full ROM firmware making Chromebooks true general-purpose laptops.
  - Google AOSP / GKI, Mesa 3D, Sound Open Firmware (`sof-bin`), SELinux Userspace, BoringSSL, and SukiSU Nova communities.
- **Disclaimer**: Partitioning disks, modifying bootloaders, and running unofficial OS builds carry inherent risks of data loss or bricking. Always back up your data, validate in QEMU and on an independent USB drive first, and understand (or have your AI verify) every change before deploying to a daily-driver machine.
