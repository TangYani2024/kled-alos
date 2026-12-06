# AI Agent End-to-End Porting & Cross-Environment Adaptation Guide

> **English** | **[简体中文](AI_GUIDE_zh.md)**

This guide is written specifically for AI coding assistants (Claude Code, Antigravity CLI, Codex, Cursor, etc.). Your job is to **inspect the user's exact hardware and host Linux environment first, adapt the repository's patching scripts to match their specific machine, and safely guide them from downloading the official recovery image to booting on real hardware**.

---

## 1. Step Zero: Always Audit the User's Real Hardware & Host First

Never blindly run the default Kled rev7 scripts on an unknown machine. Run read-only probes first (never commit serial numbers, UUIDs, or MAC addresses):

```bash
# 1. Exact DMI identity & UEFI firmware version
for f in sys_vendor product_name product_family product_version board_name bios_vendor bios_version; do
  printf "%-18s: %s\n" "$f" "$(cat /sys/class/dmi/id/$f 2>/dev/null || echo N/A)"
done

# 2. CPU model & ISA flags (check avx2 / gfni / avx_vnni / sha_ni / vaes / avx512f)
grep -m1 'model name' /proc/cpuinfo
grep -m1 '^flags' /proc/cpuinfo | tr ' ' '\n' | grep -E '^(avx2|gfni|avx_vnni|sha_ni|vaes|vpclmulqdq|avx512f)$' | sort -u

# 3. PCI devices (focus on 00:02.0 GPU, Wi-Fi, Audio/cAVS, NVMe)
lspci -nn | grep -iE 'VGA|3D|Display|Network|Audio|Multimedia|NVMe|I2C'

# 4. Audio codecs & input devices via ACPI IDs
ls /sys/bus/acpi/devices/ 2>/dev/null | grep -iE '10EC|RT56|MX98|MAX9|DA72|CS42|ELAN|SYNA|ATML|GOOG'

# 5. Internal display resolution & backlight sysfs path
cat /sys/class/drm/card*-eDP-*/modes 2>/dev/null | head -n 3
ls -d /sys/devices/pci0000:00/*/drm/card*/card*-eDP-*/intel_backlight 2>/dev/null || true

# 6. Host Linux distro & firmware directory
cat /etc/os-release | grep -E '^(ID|PRETTY_NAME)='
ls -d /usr/lib/firmware /lib/firmware 2>/dev/null
```

---

## 2. Hardware-Difference Adaptation Matrix

| Dimension | Default (Google Kled rev7) | What to Modify if User's Machine Differs |
| :--- | :--- | :--- |
| **CPU ISA** | Comet Lake-U (`-march=x86-64-v3`) | Minimum CPU floor is AVX2 (Haswell+). Keep `TARGET_MARCH=x86-64-v3` for BoringSSL/Mesa/helpers; `patches/kernel/vex-emulate.patch` emulates remaining unsupported userland instructions. |
| **GPU Driver** | Intel Gen9.5 (`8086:9b41` -> `i915` + Mesa `iris`) | Adjust kernel module config in `01_build_kernel.sh` (`DRM_I915` / `DRM_AMDGPU`), `-Dgallium-drivers=` in `07_build_mesa_iris.sh` (`iris` for Gen9+, `crocus` for Gen8, `radeonsi` for AMD), and uncompressed GPU firmware in `04_prepare_firmware.sh`. |
| **Wi-Fi / Bluetooth** | Intel AX201 CNVi (`iwlwifi-QuZ-a0-hr-b0-*` + `ibt-19-0-4.*`) | Inspect the user's `dmesg | grep -iE 'iwlwifi|Bluetooth: hci|Direct firmware'` to identify exact firmware files and update `04_prepare_firmware.sh`. Keep `iommu.passthrough=1` to avoid Intel Wi-Fi IOMMU unmap storms on Android GKI. |
| **Audio Topology** | `sof-cml.ri` + `sof-cml-rt5682-max98357a.tplg` | Check `aplay -l`, `/proc/asound/cards`, and `dmesg | grep -i sof` on the host Linux. Other Hatch SKUs may use `da7219`, `cs42l42`, `max98373`, or `rt1011`. Update `.tplg` extraction in `04_prepare_firmware.sh` and PCM indices / `mixer_paths.xml` in `06_build_audio_pack.sh`. |
| **Display DPI & Backlight** | `2256×1504` -> `KLED_LCD_DENSITY=200`; `card1-eDP-1` | For 1080p laptops pass `KLED_LCD_DENSITY=160` to `08_build_uefi_disk.sh`. Check whether the internal panel enumerates as `card0-eDP-1` or `card1-eDP-1` and adjust the `genfscon` line in `08_build_uefi_disk.sh` accordingly. |
| **Newer Recovery Builds** | `lapis-user / 16833189` (`CL3B.260622.286.R2`, API 37) | `01_build_kernel.sh` auto-detects the GKI build ID from `boot_a/kernel`. If `02_build_boringssl.sh` fails its 100% symbol ABI gate on a newer recovery build, update `BORINGSSL_REV` to match the newer build's `libcrypto.so` exports. |
| **Disk Layout** | Parameterized `deploy_install_nvme_free.sh` | **Never guess or hardcode sectors.** Run `sudo parted <disk> unit s print free` first, verify no overlap, and pass `--disk`, `--start-sector`, `--end-sector`, and `--first-part-num` explicitly. |

---

## 3. Cross-Distro Host Package Guide

- **Arch Linux**:
  `base-devel git curl unzip pigz zstd lz4 xz cpio python cmake ninja go jdk-openjdk pkgconf openssl llvm clang libclc spirv-llvm-translator erofs-utils gptfdisk dosfstools e2fsprogs attr grub linux-firmware qemu-full edk2-ovmf`
- **Ubuntu 24.04+ / Debian**:
  - Install `llvm-dev libclang-dev libclc-dev libllvmspirvlib-dev clang ninja-build pkg-config python3-venv erofs-utils gdisk dosfstools e2fsprogs attr grub-efi-amd64-bin grub-common qemu-system-x86 ovmf linux-firmware golang-go openjdk-21-jdk-headless cmake pigz zstd lz4 cpio`.
  - Ubuntu's distro `secilc` (3.5) is too old for Android 17 CIL; `00_download_and_unpack.sh` automatically builds static `secilc 3.11`.
  - If distro `erofs-utils` lacks `fsck.erofs --xattrs`, build current `erofs-utils` from upstream source.
- **Fedora**:
  `gcc gcc-c++ clang llvm-devel libclc spirv-llvm-translator-devel meson ninja-build pkgconf-pkg-config python3 cmake golang java-latest-openjdk-devel erofs-utils gdisk dosfstools e2fsprogs attr grub2-efi-x64-modules grub2-tools-extra linux-firmware qemu-system-x86 edk2-ovmf pigz zstd lz4 cpio`

---

## 4. Eight Battle-Tested Pitfalls Already Solved in This Pipeline

Keep these verified findings in mind when adapting or debugging:

1. **Do NOT remove the `vpd-executor` service itself**:
   `DesktopRepairModeService` inside `system_server` blocks indefinitely on `waitForService(IVpdExecutor)` and triggers a watchdog bootloop. Keep the empty `vpd-executor` service while **physically deleting `/vendor/bin/vpd`** (enforced by an assertion in `08_build_uefi_disk.sh`).
2. **Android 17 GKI disables `CONFIG_FW_LOADER_COMPRESS`**:
   Copying `.zst` or `.xz` firmware directly from Arch/Fedora into `/vendor/firmware/` will silently fail to load. Always decompress to raw files (`04_prepare_firmware.sh` handles `.zst`, `.xz`, and raw automatically).
3. **`iommu.passthrough=1` is essential for Intel AX201 Wi-Fi**:
   Without it, `iwlmvm` frequently triggers IOMMU unmap storms/crashes on this GKI kernel.
4. **Never use host `gcc -static` for Android target helpers**:
   Modern distro static `glibc` may emit AVX-512 instructions inside string routines, causing `SIGILL` on 10th-gen Intel CPUs. Both `crossystem-stub` and `kled-mixer` are compiled with **Android NDK `-march=x86-64-v3`**.
5. **Write `super` using exact byte offsets**:
   The `super` partition inside `out/kled-alos-uefi.img` may not align to 4 MiB boundaries; `dd bs=4M skip=...` truncates the offset and breaks LP geometry magic (`gDla`). Always use `iflag=skip_bytes,count_bytes` (implemented in `deploy_install_nvme_free.sh`).
6. **Pin QEMU's `virtio-vga-gl` to `PCI 00:02.0` (`addr=0x2`)**:
   Stock SELinux `genfscon` labels `/devices/pci0000:00/0000:00:02.0/drm/...` as `sysfs_gpu`. Moving the GPU slot breaks GPU SELinux access.
7. **Do not extract/repack `init_boot_a` as non-root when injecting SukiSU**:
   Non-root `cpio -idmu` drops character device nodes like `/dev/null`. `09_build_sukisu_initrd.sh` rewrites the `newc` cpio stream losslessly in pure Python.
8. **SELinux xattr preservation rule**:
   `unpacked/` is strictly a non-root inspection view. Every EROFS partition rebuilt in `08_build_uefi_disk.sh` must be unpacked from `raw/*.img` as root with `fsck.erofs --xattrs --preserve`, patched in-place or explicitly labeled with `setfattr -h -n security.selinux`, and validated by `secilc 3.11` before assembling the disk image.
9. **Offline Delta OTA & Keep-Data Upgrade Notes (Real-Hardware Verified)**:
   - `10_ota_update_raw.sh` patches clean `raw/*.img` partitions offline on the Linux host without modifying the read-only mother recovery image. When an OTA stays on the same GKI KMI (e.g., `6.18.21-android17-5`) and reports `0` module symbol CRC conflicts across `system_dlkm_a` / `vendor_dlkm_a`, you can reuse the existing custom kernel without a full rebuild.
   - **GKI `system_dlkm_a` Signature Pairing Rule**: Each official GKI build generates a fresh ephemeral X.509 signing key. When reusing an older same-KMI kernel, **you MUST pass `SYSTEM_DLKM_IMG=raw/system_dlkm_a.img`** to `08_build_uefi_disk.sh` so the kernel trusts the `system_dlkm_a` module signatures; otherwise `ptp.ko` and `btbcm.ko` fail with `Cannot use protected symbol (err -13)`, breaking `iwlmvm.ko` (AX201 Wi-Fi) and Bluetooth.
   - **Do NOT put system/hardware-modifying boot scripts in `/data/adb/service.d/` or `post-fs-data.d/`**: Stale boot scripts (bind-mounting old `/vendor` files or restarting HALs) frequently cause a black screen with only a mouse cursor after an OTA upgrade. Integrate persistent OS tweaks into `08_build_uefi_disk.sh` (packed into read-only EROFS and validated by `secilc 3.11`) instead.
   - `05_build_setup_no_ota.sh` persists its signing key at `build/setup-no-ota-keystore.jks` so `org.kled.overlay.setupnoota` keeps a consistent signature across future keep-data upgrades.
   - `deploy_upgrade_nvme_keepdata.sh` updates only `KLED-EFI`, `vbmeta_a`, `boot_a`, `init_boot_a`, `vendor_boot_a`, and `super`, leaving `metadata` (fscrypt keys) and `userdata` completely untouched.
