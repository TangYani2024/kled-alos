#!/usr/bin/env bash
# Step 8 (需 sudo): 汇总全部修补组件 + 强制安全红线 + SELinux Enforcing 离线 secilc 强门禁
#                  -> 生成 Google Kled 真机 + QEMU 双通完整 GPT UEFI 稀疏磁盘镜像 out/kled-alos-uefi.img
# 可选参数：
#   --clean : 忽略增量缓存，强制重打全部 EROFS 分区
# 可选环境变量：
#   KLED_LCD_DENSITY (默认 200，适配 Kled 2256x1504 2K 屏)
#   ESP_PARTUUID     (默认 4b4c4544-0001-4a4c-8f01-000000000001)
set -euo pipefail
export LC_ALL=C

if [ "$(id -u)" != "0" ]; then
  echo "请使用 sudo 运行本脚本（保留 EROFS security.selinux 扩展属性及挂载 FAT32 必须 root 权限）" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_cmd fsck.erofs mkfs.erofs dump.erofs getfattr setfattr depmod sgdisk mkfs.fat mkfs.ext4 grub-mkstandalone cpio lz4 python3

M2_OUT="${M2_OUT:-$KERNEL_DIR/out-kled}"
SYSTEM_DLKM_IMG="${SYSTEM_DLKM_IMG:-$RAW_DIR/system_dlkm_a.img}"
BSSL_OUT="${BSSL_OUT:-$BUILD_DIR/boringssl/out}"
EMU_OUT="$BUILD_DIR/emu-assets"
MESA_ROOT="$BUILD_DIR/mesa/install"
MESA_LIB="$MESA_ROOT/usr/local/lib64"
FW_DIR="$BUILD_DIR/kled-firmware"
AUDIO_PACK="$BUILD_DIR/audio-pack"
NOOTA_APK="${NOOTA_APK:-$BUILD_DIR/setup-no-ota/KledSetupNoOta.apk}"
STUB="$TOOLS_DIR/crossystem-stub"
SECILC="$TOOLS_DIR/secilc"
PATCHED="${PATCHED_DIR:-$BUILD_DIR/erofs-patched}"
LCD_DENSITY="${KLED_LCD_DENSITY:-200}"
ESP_PARTUUID="${ESP_PARTUUID:-4b4c4544-0001-4a4c-8f01-000000000001}"

lbl() { setfattr -h -n security.selinux -v "$2" "$1"; }
get_lbl() { getfattr --only-values -h -n security.selinux "$1"; }

for req in "$MOTHER_IMG" "$M2_OUT/kernel" "$BSSL_OUT/libcrypto.so" "$BSSL_OUT/libssl.so" \
           "$EMU_OUT/system-libs/lib64/libz.so" \
           "$EMU_OUT/vendor-security/bin/hw/android.hardware.security.keymint-service" \
           "$MESA_LIB/libEGL_mesa.so" "$MESA_LIB/libGLESv1_CM_mesa.so" "$MESA_LIB/libGLESv2_mesa.so" \
           "$FW_DIR/i915/kbl_dmc_ver1_04.bin" \
           "$FW_DIR/intel/sof/community/sof-cml.ri" \
           "$FW_DIR/intel/sof-tplg/sof-cml-rt5682-max98357a.tplg" \
           "$AUDIO_PACK/bin/get_variant_audio" "$AUDIO_PACK/bin/kled-mixer" \
           "$NOOTA_APK" "$STUB" "$SECILC"; do
  [ -e "$req" ] || { echo "缺少前置构建产物: $req（请先按顺序运行 Steps 0..7）" >&2; exit 1; }
done

mkdir -p "$PATCHED" "$OUT_DIR"

WORK=$(mktemp -d "$BUILD_DIR/work-disk.XXXXXX")
MNT_ESP=""
cleanup() {
  set +e
  [ -n "$MNT_ESP" ] && mountpoint -q "$MNT_ESP" && umount "$MNT_ESP"
  rm -rf "$WORK"
}
trap cleanup EXIT

unpack_erofs() {
  local part=$1 dst=$2
  rm -rf "$dst"
  fsck.erofs --extract="$dst" --xattrs --preserve "$RAW_DIR/${part}.img" >/dev/null
}

repack_erofs() {
  local part=$1 src=$2 mp=$3
  local uuid
  uuid=$(dump.erofs "$RAW_DIR/${part}.img" | awk '/UUID/ {print $NF}')
  mkfs.erofs -zlz4hc,12 -C262144 -T0 --workers="$(nproc)" -U "$uuid" --mount-point="$mp" \
    "$PATCHED/${part}.img" "$src" >/dev/null
  log "封包完成: ${part}.img ($(du -h "$PATCHED/${part}.img" | cut -f1))"
}

REBUILD_ALL=0
[ "${1:-}" = "--clean" ] && REBUILD_ALL=1

# ==============================================================================
# 1. 改造 system_a（安全红线 + BoringSSL + 通用 bionic/libz + 清理 timberslide.rc）
# ==============================================================================
SYS="$WORK/system_a"
if [ "$REBUILD_ALL" = "0" ] && [ -s "$PATCHED/system_a.img" ]; then
  log "[1/7] 复用已构建的 system_a.img ($(du -h "$PATCHED/system_a.img" | cut -f1))"
  SYS_SE="$UNPACKED_DIR/system_a/system/etc/selinux"
else
  log "[1/7] 解包并改造 system_a..."
  unpack_erofs system_a "$SYS"

  rm -f "$SYS"/system/etc/init/{check_tpm_clear,gscutil,gscutil-executor,update_engine,timberslide}.rc \
        "$SYS"/system/bin/{check_tpm_clear,gscutil,com.google.android.system.desktop.gscutil-executor,update_engine}

  cat "$BSSL_OUT/libcrypto.so" > "$SYS/system/lib64/libcrypto.so"
  cat "$BSSL_OUT/libssl.so"    > "$SYS/system/lib64/libssl.so"

  APEX_RC="$SYS/system/etc/init/kled-apex-crypto.rc"
  cat > "$APEX_RC" <<'EOF'
on post-fs-data
    mount none /system/lib64/libcrypto.so /apex/com.android.conscrypt/lib64/libcrypto.so bind
    mount none /system/lib64/libssl.so /apex/com.android.conscrypt/lib64/libssl.so bind
    mount none /system/lib64/libcrypto.so /apex/com.android.tethering/lib64/libcrypto.so bind
    mount none /system/lib64/libssl.so /apex/com.android.tethering/lib64/libssl.so bind
    mount none /system/lib64/libcrypto.so /apex/com.android.wifi/lib64/libcrypto.so bind
    mount none /system/lib64/libssl.so /apex/com.android.wifi/lib64/libssl.so bind
    mount none /system/lib64/libcrypto.so /apex/com.android.configinfrastructure/lib64/libcrypto.so bind
    mount none /system/lib64/libssl.so /apex/com.android.configinfrastructure/lib64/libssl.so bind
    mount none /system/lib64/libcrypto.so /apex/com.android.bt/lib64/libcrypto.so bind
    mount none /system/lib64/libcrypto.so /apex/com.android.adbd/lib64/libcrypto.so bind
    mount none /system/lib64/libcrypto.so /apex/com.android.ondevicepersonalization/lib64/libcrypto.so bind
    mount none /vendor/lib64/libcrypto.so /apex/com.android.hardware.drm.clearkey/lib64/libcrypto.so bind
    mount none /vendor/lib64/libcrypto.so /apex/com.android.hardware.fingerprint.crosfp/lib64/libcrypto.so bind
    mount none /vendor/lib64/libssl.so /apex/com.android.hardware.fingerprint.crosfp/lib64/libssl.so bind
EOF
  chmod 0644 "$APEX_RC"; chown root:root "$APEX_RC"
  lbl "$APEX_RC" "$(get_lbl "$SYS/system/etc/init/servicemanager.rc")"

  for rel in lib64/libz.so lib64/bootstrap/libc.so lib64/bootstrap/libm.so \
             lib64/bootstrap/libdl.so lib64/bootstrap/libdl_android.so \
             bin/bootstrap/linker64 apex/com.android.runtime.apex; do
    cat "$EMU_OUT/system-libs/$rel" > "$SYS/system/$rel"
  done
  repack_erofs system_a "$SYS" "/"
  SYS_SE="$SYS/system/etc/selinux"
fi

# ==============================================================================
# 2. 改造 system_ext_a（软安全 HAL + 动态图形栈 + KledSetupNoOta 静态覆盖包）
# ==============================================================================
SEXT="$WORK/system_ext_a"
if [ "$REBUILD_ALL" = "0" ] && [ -s "$PATCHED/system_ext_a.img" ]; then
  log "[2/7] 复用已构建的 system_ext_a.img ($(du -h "$PATCHED/system_ext_a.img" | cut -f1))"
  SEXT_SE="$UNPACKED_DIR/system_ext_a/etc/selinux"
else
  log "[2/7] 解包并改造 system_ext_a..."
  unpack_erofs system_ext_a "$SEXT"

  rm -f "$SEXT/etc/init/desktop-trusty_security_vm_launcher.rc" "$SEXT/bin/fwupd_splash"

  VINTF_SEXT="$SEXT/etc/vintf/manifest.xml"
  awk '
    /<hal[ >]/ { buf = $0 "\n"; inhal = 1; next }
    inhal {
      buf = buf $0 "\n"
      if ($0 ~ /<\/hal>/) {
        inhal = 0
        if (buf !~ /security\.keymint|security\.secureclock|security\.sharedsecret|finger_guard|KeyMintProvisioningService/) printf "%s", buf
      }
      next
    }
    { print }
  ' "$VINTF_SEXT" > "$VINTF_SEXT.new"
  cat "$VINTF_SEXT.new" > "$VINTF_SEXT"; rm -f "$VINTF_SEXT.new"

  SEXT_LBL=$(get_lbl "$SEXT/etc/vintf/manifest.xml")
  SEXT_DIR_LBL=$(get_lbl "$SEXT/etc/init")

  SOFT_RC="$SEXT/etc/init/kled-soft-security.rc"
  cat > "$SOFT_RC" <<'EOF'
on early-init
    setprop trusty.security_vm.enabled 0

service android.system.desktop.security.gscd /system/bin/gscd
    override
    class early_hal
    user hsm
    group hsm
    disabled
EOF
  chmod 0644 "$SOFT_RC"; chown root:root "$SOFT_RC"; lbl "$SOFT_RC" "$SEXT_LBL"

  mkdir -p "$SEXT/etc/init/kled"
  chmod 0755 "$SEXT/etc/init/kled"; chown root:root "$SEXT/etc/init/kled"
  lbl "$SEXT/etc/init/kled" "$SEXT_DIR_LBL"

  cat > "$SEXT/etc/init/zz-kled-gfx.rc" <<'EOF'
# Kled ALOS graphics stack selector: androidboot.kled.gfx=mesa (default) | native | soft
import /system_ext/etc/init/kled/gfx-${ro.boot.kled.gfx:-mesa}.rc
EOF

  cat > "$SEXT/etc/init/kled/gfx-soft.rc" <<'EOF'
on early-init
    exec u:r:vendor_modprobe:s0 -- /vendor/bin/modprobe -d /vendor/lib/modules vgem
    setprop ro.hardware.egl mesa
    setprop ro.hardware.vulkan none
    setprop ro.hwui.use_vulkan false
    setprop debug.renderengine.vulkan false
    setprop debug.renderengine.backend skiaglthreaded
    setprop debug.hwui.renderer skiagl
    setprop debug.mesa.libgl.always.software true
    setprop vendor.mesa.libgl.always.software true
EOF

  cat > "$SEXT/etc/init/kled/gfx-mesa.rc" <<'EOF'
# Mesa GL (Intel iris on Kled / virgl on QEMU) + optional ANV Vulkan
on early-init
    setprop ro.hardware.egl mesa
    setprop ro.hardware.vulkan ${ro.boot.kled.vulkan:-intel}
    setprop ro.hwui.use_vulkan false
    setprop debug.renderengine.vulkan false
    setprop debug.renderengine.backend skiaglthreaded
    setprop debug.hwui.renderer skiagl
EOF

  cat > "$SEXT/etc/init/kled/gfx-native.rc" <<'EOF'
# Stock Intel ANGLE + ANV Vulkan stack
on early-init
    setprop ro.hardware.egl angle
    setprop ro.hardware.vulkan intel
    setprop ro.hwui.use_vulkan true
    setprop debug.renderengine.vulkan true
EOF

  for rc in "$SEXT/etc/init/zz-kled-gfx.rc" "$SEXT"/etc/init/kled/*.rc; do
    chmod 0644 "$rc"; chown root:root "$rc"; lbl "$rc" "$SEXT_LBL"
  done

  OV_DIR="$SEXT/overlay"
  OV_SAMPLE=$(find "$OV_DIR" -maxdepth 1 -name '*.apk' -print -quit)
  OV_LBL=$(get_lbl "$OV_SAMPLE")
  install -m 0644 "$NOOTA_APK" "$OV_DIR/KledSetupNoOta.apk"
  chown root:root "$OV_DIR/KledSetupNoOta.apk"
  lbl "$OV_DIR/KledSetupNoOta.apk" "$OV_LBL"

  OV_CFG="$OV_DIR/config/config.xml"
  if [ -f "$OV_CFG" ] && ! grep -q 'org.kled.overlay.setupnoota' "$OV_CFG"; then
    c=$(sed 's|</config>|  <overlay package="org.kled.overlay.setupnoota" enabled="true" />\n</config>|' "$OV_CFG")
    printf '%s\n' "$c" > "$OV_CFG"
    grep -q 'org.kled.overlay.setupnoota' "$OV_CFG" || { echo "overlay 注册失败: $OV_CFG" >&2; exit 1; }
  fi

  repack_erofs system_ext_a "$SEXT" "/system_ext"
  SEXT_SE="$SEXT/etc/selinux"
fi

# ==============================================================================
# 3. 改造 product_a（关闭 RKP-only，支持软件 KeyMint）
# ==============================================================================
PROD="$WORK/product_a"
if [ "$REBUILD_ALL" = "0" ] && [ -s "$PATCHED/product_a.img" ]; then
  log "[3/7] 复用已构建的 product_a.img ($(du -h "$PATCHED/product_a.img" | cut -f1))"
  PROD_SE="$UNPACKED_DIR/product_a/etc/selinux"
else
  log "[3/7] 解包并改造 product_a..."
  unpack_erofs product_a "$PROD"
  PPROP="$PROD/etc/build.prop"
  c=$(sed -E 's/^(remote_provisioning\.(tee|strongbox)\.rkp_only)=.*/\1=0/; /^remote_provisioning\.hostname=/d' "$PPROP")
  printf '%s\n' "$c" > "$PPROP"
  repack_erofs product_a "$PROD" "/product"
  PROD_SE="$PROD/etc/selinux"
fi

# ==============================================================================
# 4. 改造 vendor_a（安全红线 + 软安全 + BoringSSL + Mesa iris + 固件 + 声卡 + SELinux）
# ==============================================================================
log "[4/7] 解包并改造 vendor_a..."
VND="$WORK/vendor_a"
unpack_erofs vendor_a "$VND"

# 4a. 安全红线：物理删除全部 BIOS/EC/VPD/外设刷写器（保留无牙空壳 vpd-executor 防 system_server watchdog 阻塞）
rm -rf "$VND"/bin/{flashrom,futility,vpd,fwtool,elogtool,fwupd-binder,fwupd_blocking_update,fwupdmgr,ota_recovery_updater} \
       "$VND"/bin/hw/{vendor.google.desktop.futility-executor,vendor.google.desktop.ec-executor} \
       "$VND"/etc/init/{flashrom,futility-executor,fwtool,fwupd,ota_recovery_updater,desktop_kernel_max_rollforward_boot,ec-executor}.rc \
       "$VND"/etc/vintf/manifest/{vendor.google.desktop.futility-executor,vendor.google.desktop.ec-executor}.xml \
       "$VND"/usr/share/fwupd "$VND"/etc/fwupd "$VND"/firmware/ap-ec-fw.zip
[ ! -e "$VND/bin/vpd" ] || { echo "安全断言失败: /vendor/bin/vpd 仍存在！" >&2; exit 1; }

cat "$STUB" > "$VND/bin/crossystem"

for rc in "$VND"/etc/init/*.rc; do
  grep -qE '^\s*write /sys/.*(intel-rapl|tcc_offset)' "$rc" || continue
  c=$(sed -E '/^\s*write \/sys\/.*(intel-rapl|tcc_offset)/d' "$rc")
  printf '%s\n' "$c" > "$rc"
  log "  安全清除功耗墙硬写: $(basename "$rc")"
done

for fb in "$VND"/etc/fstab.*; do
  grep -q 'voldmanaged=' "$fb" || continue
  c=$(sed -E '/voldmanaged=/{/^\/devices\/\*\/usb/!d}' "$fb")
  printf '%s\n' "$c" > "$fb"
done

# 4b. 移除 Lapis 专属无效硬件服务、Trusty HAL、人脸 APEX 与 NPU/Panther Lake AICore 声明
rm -f "$VND"/etc/init/{android.hardware.gatekeeper-service.trusty,android.hardware.security.secretkeeper.trusty.desktop,android.hardware.weaver-service.android-desktop,vendor.google.desktop.oemlock-service,amp_calib_service,android.hardware.npu-intel-service,npuhal_proxy_service,hal_desktop_charge_control_default}.rc \
      "$VND"/etc/vintf/manifest/{android.hardware.gatekeeper-service.trusty,android.hardware.security.secretkeeper.trusty,android.hardware.weaver-service.android-desktop,vendor.google.desktop.oemlock-service,cirrus.amp.calib.service,android.hardware.npu-intel-service,npuhal_proxy_service,com.android.desktop.power.charge_control}.xml \
      "$VND"/apex/com.google.android.hardware.biometrics.face.apex \
      "$VND"/etc/permissions/android.hardware.npu.xml \
      "$VND"/etc/permissions/com.google.android.feature.aicore_intel_ptl.xml

# 4c. 替换 vendor BoringSSL
cat "$BSSL_OUT/libcrypto.so" > "$VND/lib64/libcrypto.so"
cat "$BSSL_OUT/libssl.so"    > "$VND/lib64/libssl.so"

# 4d. 软件 KeyMint + Gatekeeper
LIB_LBL=$(get_lbl "$VND/lib64/libbase.so")
CFG_LBL="u:object_r:vendor_configs_file:s0"
SPHAL_LBL="u:object_r:same_process_hal_file:s0"
FW_LBL="u:object_r:vendor_firmware_file:s0"

install -m 0755 "$EMU_OUT/vendor-security/bin/hw/android.hardware.security.keymint-service" "$VND/bin/hw/"
chown root:2000 "$VND/bin/hw/android.hardware.security.keymint-service"
lbl "$VND/bin/hw/android.hardware.security.keymint-service" "u:object_r:hal_keymint_default_exec:s0"

install -m 0755 "$EMU_OUT/vendor-security/bin/hw/android.hardware.gatekeeper-service" "$VND/bin/hw/"
chown root:2000 "$VND/bin/hw/android.hardware.gatekeeper-service"
lbl "$VND/bin/hw/android.hardware.gatekeeper-service" "u:object_r:hal_gatekeeper_default_exec:s0"

for rc in "$EMU_OUT"/vendor-security/etc/init/*.rc; do
  install -m 0644 "$rc" "$VND/etc/init/"
  chown root:root "$VND/etc/init/$(basename "$rc")"
  lbl "$VND/etc/init/$(basename "$rc")" "$CFG_LBL"
done
for xml in "$EMU_OUT"/vendor-security/etc/vintf/manifest/*.xml; do
  install -m 0644 "$xml" "$VND/etc/vintf/manifest/"
  chown root:root "$VND/etc/vintf/manifest/$(basename "$xml")"
  lbl "$VND/etc/vintf/manifest/$(basename "$xml")" "$CFG_LBL"
done
for so in "$EMU_OUT"/vendor-security/lib64/*.so; do
  [ -e "$so" ] || continue
  install -m 0644 "$so" "$VND/lib64/"
  chown root:root "$VND/lib64/$(basename "$so")"
  lbl "$VND/lib64/$(basename "$so")" "$LIB_LBL"
done

# 4e. 安装 Mesa EGL/GLES (iris + virgl + softpipe) 及 NEEDED 闭包
mkdir -p "$VND/lib64/egl"
chmod 0755 "$VND/lib64/egl"; chown root:root "$VND/lib64/egl"
lbl "$VND/lib64/egl" "u:object_r:vendor_file:s0"

mesa_todo=()
mesa_added=()
for f in "$MESA_LIB/libEGL_mesa.so" "$MESA_LIB/libGLESv1_CM_mesa.so" "$MESA_LIB/libGLESv2_mesa.so"; do
  dst="$VND/lib64/egl/$(basename "$f")"
  install -m 0644 "$f" "$dst"
  chown root:root "$dst"
  lbl "$dst" "$SPHAL_LBL"
  mesa_todo+=("$dst")
done
while [ ${#mesa_todo[@]} -gt 0 ]; do
  cur=${mesa_todo[0]}; mesa_todo=("${mesa_todo[@]:1}")
  for dep in $(readelf -d "$cur" | awk '/NEEDED/ {gsub(/[][]/, "", $NF); print $NF}'); do
    [ -e "$VND/lib64/$dep" ] && continue
    src=$(find "$MESA_ROOT" -name "$dep" -type f -print -quit 2>/dev/null || true)
    [ -n "$src" ] || continue
    install -m 0644 "$src" "$VND/lib64/$dep"
    chown root:root "$VND/lib64/$dep"
    lbl "$VND/lib64/$dep" "$SPHAL_LBL"
    mesa_added+=("$dep")
    mesa_todo+=("$VND/lib64/$dep")
  done
done
log "  已注入 Mesa EGL/GLES (附加依赖: ${mesa_added[*]:-无})"

# 4f. 注入 Kled 真机全套未压缩固件（严格标注 vendor_firmware_file）
fw_cnt=0
while IFS= read -r -d '' src; do
  rel="${src#$FW_DIR/}"
  dst="$VND/firmware/$rel"
  mkdir -p "$(dirname "$dst")"
  install -m 0644 "$src" "$dst"
  fw_cnt=$((fw_cnt + 1))
done < <(find "$FW_DIR" -type f -print0)
find "$VND/firmware" -exec chown -h root:root {} + -exec setfattr -h -n security.selinux -v "$FW_LBL" {} \;
log "  已注入未压缩真机固件: $fw_cnt 个"

# 4g. 注入 Kled 声卡包
AUDIO_DIR="$VND/etc/audio"
BOARDS=()
for bd in "$AUDIO_DIR"/*/; do
  bd=${bd%/}
  [ -f "$bd/audio_config.xml" ] && BOARDS+=("${bd##*/}")
done
[ ${#BOARDS[@]} -gt 0 ] || { echo "未找到原厂声卡配置目录" >&2; exit 1; }
TARGET_CARD=$(sed -n 's|.*<SoundCardName>hw:\([^<]*\)</SoundCardName>.*|\1|p' "$AUDIO_DIR/${BOARDS[0]}/audio_config.xml")

AUDIO_IDS=()
for src_d in "$AUDIO_PACK/etc/audio"/*/; do
  src_d=${src_d%/}
  id="${src_d##*/}"
  rm -rf "$AUDIO_DIR/$id"
  cp -a "$src_d" "$AUDIO_DIR/$id"
  find "$AUDIO_DIR/$id" -exec chown -h root:root {} + -exec setfattr -h -n security.selinux -v "$CFG_LBL" {} \;
  AUDIO_IDS+=("$id")
done

install -m 0755 "$AUDIO_PACK/bin/get_variant_audio" "$VND/bin/get_variant_audio"
chown root:2000 "$VND/bin/get_variant_audio"
lbl "$VND/bin/get_variant_audio" "u:object_r:get_variant_audio_exec:s0"

install -m 0755 "$AUDIO_PACK/bin/kled-mixer" "$VND/bin/kled-mixer"
chown root:2000 "$VND/bin/kled-mixer"
lbl "$VND/bin/kled-mixer" "u:object_r:vendor_toolbox_exec:s0"

AUDIO_RC="$VND/etc/init/kled-audio.rc"
{
  cat <<'EOF'
# Kled ALOS audio routing: probe Kled SOF RT5682+MAX98357A or HDA fallback
service vendor.kled.audio /vendor/bin/get_variant_audio
    class core
    user root
    group root audio
    oneshot
    disabled

on boot
    start vendor.kled.audio
EOF
  for idx in 0 1 2 3 4 5 6 7; do
    printf '\non property:vendor.audio.kled.index=%s\n    write /sys/class/sound/card%s/id %s\n' "$idx" "$idx" "$TARGET_CARD"
  done
  for id in "${AUDIO_IDS[@]}"; do
    printf '\non property:vendor.audio.kled.card=%s\n' "$id"
    for b in "${BOARDS[@]}"; do
      echo "    mount none /vendor/etc/audio/$id /vendor/etc/audio/$b bind"
    done
    echo "    restart vendor.audio-hal-aidl"
  done
} > "$AUDIO_RC"
chmod 0644 "$AUDIO_RC"; chown root:root "$AUDIO_RC"; lbl "$AUDIO_RC" "$CFG_LBL"

# 4h. 改造 vendor/build.prop + ueventd + 相机特效 CPU + cros-codecs seccomp
VPROP="$VND/build.prop"
c=$(sed -E \
  -e '/^(ro\.hardware\.egl|ro\.hardware\.vulkan|ro\.hwui\.use_vulkan|debug\.renderengine\.vulkan|debug\.renderengine\.backend)=/d' \
  -e 's/^vendor\.hwc\.drm\.enable_color_pipeline=.*/vendor.hwc.drm.enable_color_pipeline=false/' \
  -e '/^vendor\.hwc\.drm\.(force_color_mode|persistent_hdr|use_log_gamma_lut)=/d' \
  -e "s/^ro\.sf\.lcd_density=.*/ro.sf.lcd_density=${LCD_DENSITY}/" \
  "$VPROP")
printf '%s\n' "$c" > "$VPROP"
cat >> "$VPROP" <<'EOF'
vendor.hwc.drm.force_color_mode=7
vendor.hwc.drm.persistent_hdr=false
vendor.hwc.drm.use_log_gamma_lut=false
EOF

c=$(sed -E 's/^parallel_ueventd_main_loop enabled$/parallel_ueventd_main_loop disabled/' "$VND/etc/ueventd.rc")
printf '%s\n' "$c" > "$VND/etc/ueventd.rc"

CAM_CFG="$VND/etc/camera/effect_config_usb.json"
if [ -f "$CAM_CFG" ] && grep -q '_litert_accelerator": *"Npu"' "$CAM_CFG"; then
  c=$(sed -E 's/(_litert_accelerator": *)"Npu"/\1"Cpu"/' "$CAM_CFG")
  printf '%s\n' "$c" > "$CAM_CFG"
fi

SECCOMP_CROS="$VND/etc/seccomp_policy/android.hardware.media.c2-cros-codecs-seccomp_policy"
if [ -f "$SECCOMP_CROS" ] && ! grep -q '^sched_setscheduler:' "$SECCOMP_CROS"; then
  printf 'sched_setscheduler: 1\n' >> "$SECCOMP_CROS"
fi

# 4i. SELinux 规则
grep -q 'card\[0-9\]' "$VND/etc/selinux/vendor_file_contexts" || cat >> "$VND/etc/selinux/vendor_file_contexts" <<'EOF'
/dev/dri/card[0-9]+          u:object_r:gpu_device:s0
/dev/dri/renderD[0-9]+       u:object_r:gpu_device:s0
EOF

SE_DIR="$VND/etc/selinux"
SE_VER=$(cat "$SE_DIR/plat_sepolicy_vers.txt")
cat >> "$SE_DIR/vendor_sepolicy.cil" <<CIL
; Kled ALOS: allow init to bind-mount generic BoringSSL over APEX copies & audio config dir
(allow init_${SE_VER} system_lib_file_${SE_VER} (file (mounton)))
(allow init_${SE_VER} system_file_${SE_VER} (file (mounton)))
(allow init_${SE_VER} vendor_file_${SE_VER} (file (mounton)))
(allow init_${SE_VER} vendor_configs_file_${SE_VER} (dir (mounton)))
; Kled ALOS: allow mediacodec to read Mesa options quietly
(allow mediacodec vendor_mesa_prop (file (read open getattr map)))
(dontaudit mediacodec default_prop_${SE_VER} (file (read open getattr map)))
; Kled ALOS: audio probe + card rename + HDA mixer unmute + card1 backlight label
(genfscon sysfs "/devices/pci0000:00/0000:00:02.0/drm/card1/card1-eDP-1/intel_backlight" (u object_r sysfs_leds ((s0) (s0))))
(allow get_variant_audio vendor_configs_file_${SE_VER} (dir (search getattr open read)))
(allow get_variant_audio vendor_configs_file_${SE_VER} (file (getattr open read)))
(allow vendor_init_${SE_VER} sysfs_${SE_VER} (file (getattr open write)))
(allow get_variant_audio audio_device_${SE_VER} (dir (search getattr)))
(allow get_variant_audio audio_device_${SE_VER} (chr_file (getattr open read write ioctl)))
CIL
rm -f "$SE_DIR"/precompiled_sepolicy "$SE_DIR"/precompiled_sepolicy.*.sha256

repack_erofs vendor_a "$VND" "/vendor"

# ==============================================================================
# 5. 改造 vendor_dlkm_a（合并 M2 新增模块并重算跨分区 modules.dep）
# ==============================================================================
VDLKM="$WORK/vendor_dlkm_a"
SDLKM="$WORK/system_dlkm_a"
if [ "$REBUILD_ALL" = "0" ] && [ -s "$PATCHED/vendor_dlkm_a.img" ]; then
  log "[5/7] 复用已构建的 vendor_dlkm_a.img ($(du -h "$PATCHED/vendor_dlkm_a.img" | cut -f1))"
else
  log "[5/7] 解包并改造 vendor_dlkm_a (配对 system_dlkm_a=$(basename "$(dirname "$SYSTEM_DLKM_IMG")")/system_dlkm_a.img)..."
  unpack_erofs vendor_dlkm_a "$VDLKM"
  rm -rf "$SDLKM"
  fsck.erofs --extract="$SDLKM" --xattrs --preserve "$SYSTEM_DLKM_IMG" >/dev/null

  MODS="$VDLKM/lib/modules"
  c=$(grep -vE '^blocklist snd_hda_intel$' "$MODS/modules.blocklist" || true); printf '%s\n' "$c" > "$MODS/modules.blocklist"
  c=$(grep -vE '^(dyn_options snd_sof_pci|options snd_soc_sof_sdw quirk=)' "$MODS/modules.options" || true); printf '%s\n' "$c" > "$MODS/modules.options"

  M2_MODS=$(ls -d "$M2_OUT"/modroot/lib/modules/*/)
  MOD_LBL=$(get_lbl "$MODS/iwlwifi.ko")
  for name in i915.ko intel-gtt.ko virtio-gpu.ko virtio_dma_buf.ko virtio_input.ko virtio_net.ko failover.ko net_failover.ko vgem.ko; do
    [ -e "$MODS/$name" ] && continue
    src=$(find "$M2_MODS" -name "$name" -print -quit)
    if [ -n "$src" ]; then
      install -m 0644 "$src" "$MODS/$name"
      chown root:root "$MODS/$name"
      lbl "$MODS/$name" "$MOD_LBL"
    fi
  done

  KREL=$(cat "$M2_OUT/kernel.release")
  DTMP="$WORK/depmod"
  mkdir -p "$DTMP/lib/modules/$KREL/vendor" "$DTMP/lib/modules/$KREL/system"
  cp "$MODS"/*.ko "$DTMP/lib/modules/$KREL/vendor/"
  cp "$SDLKM"/lib/modules/*.ko "$DTMP/lib/modules/$KREL/system/"
  touch "$DTMP/lib/modules/$KREL/modules.order" "$DTMP/lib/modules/$KREL/modules.builtin" "$DTMP/lib/modules/$KREL/modules.builtin.modinfo"
  depmod -b "$DTMP" "$KREL"
  sed -E \
    -e 's#vendor/([^ :/]+\.ko)#/vendor/lib/modules/\1#g' \
    -e 's#system/([^ :/]+\.ko)#/system/lib/modules/\1#g' \
    "$DTMP/lib/modules/$KREL/modules.dep" > "$MODS/modules.dep"
  cat "$DTMP/lib/modules/$KREL/modules.alias" > "$MODS/modules.alias"
  repack_erofs vendor_dlkm_a "$VDLKM" "/vendor_dlkm"
fi

# ==============================================================================
# 6. 离线 SELinux CIL 策略编译校验（强门禁：Enforcing 编译必须 0 错误！）
# ==============================================================================
log "[6/7] 运行离线 SELinux 策略编译校验 (secilc)..."
SE_ARGS=(
  "$SYS_SE/plat_sepolicy.cil" -m -M true -G -N -c 30
  "$SYS_SE/mapping/$SE_VER.cil"
)
for f in \
  "$SYS_SE/mapping/$SE_VER.compat.cil" \
  "$SEXT_SE/system_ext_sepolicy.cil" \
  "$SEXT_SE/mapping/$SE_VER.cil" \
  "$PROD_SE/product_sepolicy.cil" \
  "$PROD_SE/mapping/$SE_VER.cil" \
  "$VND/etc/selinux/plat_pub_versioned.cil" \
  "$VND/etc/selinux/vendor_sepolicy.cil"; do
  [ -s "$f" ] && SE_ARGS+=("$f")
done
if ! "$SECILC" "${SE_ARGS[@]}" -o "$WORK/sepolicy.out" -f /dev/null > "$WORK/secilc.log" 2>&1; then
  cat "$WORK/secilc.log" >&2
  echo "致命错误: SELinux 策略编译失败！" >&2
  exit 1
fi
log "  SELinux 策略校验通过 ($(( $(stat -c %s "$WORK/sepolicy.out") / 1024 )) KiB，Enforcing 100% 合法)"

# ==============================================================================
# 7. 组装标准 GPT 稀疏 UEFI 磁盘镜像 out/kled-alos-uefi.img
# ==============================================================================
log "[7/7] 组装真机 + QEMU 双通 GPT UEFI 磁盘镜像..."
IMG="${OUT_IMG:-$OUT_DIR/kled-alos-uefi.img}"

python3 - "$REPO_ROOT" "$RAW_DIR" "$M2_OUT" "$WORK/initrd-m6.img" "$WORK/cmdline-serial.txt" "$WORK/cmdline-gfx.txt" "$ESP_PARTUUID" <<'PY'
import os, re, shutil, struct, subprocess, sys, tempfile

PROJ, RAW, M2_OUT, OUT_INITRD, OUT_CMD_SER, OUT_CMD_GFX, ESP_UUID = sys.argv[1:8]
EMU_LIBS = os.path.join(PROJ, "build", "emu-assets", "system-libs")
M2_MODS_ROOT = os.path.join(M2_OUT, "modroot", "lib", "modules")
KREL = open(os.path.join(M2_OUT, "kernel.release")).read().strip()
M2_MODS = os.path.join(M2_MODS_ROOT, KREL)

DANGEROUS_KOS = {"spi-intel.ko", "spi-intel-pci.ko", "spi-nor.ko", "mtd.ko", "tpm.ko", "tpm_tis_i2c_cr50.ko"}
STRIP_PREFIXES = (
    "spi-intel.writeable=", "spi-intel.ignore_protection_status=", "fred=", "console=",
    "module_blacklist=", "kvm-intel.pkvm=", "iommu.passthrough=",
    "snd_intel_sdw_acpi.sdw_link_mask=", "snd_intel_dspcfg.dsp_driver=",
    "snd_sof_intel_hda_common.sof_use_tplg_nhlt=", "snd_sof_pci.ipc_type=",
)
BLACKLIST = "cros_ec_debugfs,spi_intel,spi_intel_pci,spi_nor,mtd,tpm,tpm_tis,tpm_tis_core,tpm_tis_spi,tpm_tis_i2c_cr50,tpm_crb"

def align_up(x, p): return ((x + p - 1) // p) * p
def pad4(b): return b if len(b) % 4 == 0 else b + b"\x00" * (4 - len(b) % 4)

def pack_cpio(d):
    entries = []
    for root, dirs, files in os.walk(d):
        dirs.sort(); files.sort()
        rel = os.path.relpath(root, d)
        if rel != ".": entries.append(rel)
        for fn in files: entries.append(fn if rel == "." else os.path.join(rel, fn))
    fl = ("\n".join(entries) + "\n").encode()
    return subprocess.run(["cpio", "-o", "-H", "newc", "--reproducible", "--quiet"], cwd=d, input=fl, capture_output=True, check=True).stdout

with open(os.path.join(RAW, "init_boot_a.img"), "rb") as f:
    h = f.read(4096)
    ks, rs = struct.unpack("<II", h[8:16])
    f.seek(4096 + align_up(ks, 4096))
    ib_cpio = subprocess.run(["lz4", "-dc"], input=f.read(rs), capture_output=True, check=True).stdout

with open(os.path.join(RAW, "vendor_boot_a.img"), "rb") as f:
    vh = f.read(4096)
    _, pgsz, _, _, vr_sz = struct.unpack("<IIIII", vh[8:28])
    orig_cmd = vh[28:28+2048].split(b"\x00", 1)[0].decode()
    hsz, dtb_sz, _ = struct.unpack("<IIQ", vh[2096:2112])
    vrt_sz, vrt_num, vrt_esz, bc_sz = struct.unpack("<IIII", vh[2112:2128])
    vr_off = align_up(hsz, pgsz)
    vrt_off = vr_off + align_up(vr_sz, pgsz) + align_up(dtb_sz, pgsz)
    bc_off = vrt_off + align_up(vrt_sz, pgsz)
    f.seek(bc_off)
    orig_bc = f.read(bc_sz).decode().strip("\x00")
    f.seek(vrt_off)
    vrt_buf = f.read(vrt_num * vrt_esz)
    micro, plat_lz4, dlkm_lz4 = b"", b"", b""
    for i in range(vrt_num):
        ent = vrt_buf[i*vrt_esz:(i+1)*vrt_esz]
        rsz, rrel, rtype = struct.unpack("<III", ent[:12])
        f.seek(vr_off + rrel); blob = f.read(rsz)
        if rtype == 1:
            pos = blob.find(b"TRAILER!!!") + len(b"TRAILER!!!")
            while pos < len(blob) and blob[pos] == 0: pos += 1
            micro, plat_lz4 = blob[:pos], blob[pos:]
        elif rtype == 3:
            dlkm_lz4 = blob

with tempfile.TemporaryDirectory() as td:
    pd = os.path.join(td, "plat"); os.makedirs(pd)
    subprocess.run(["cpio", "-idmu", "--quiet"], cwd=pd, input=subprocess.run(["lz4", "-dc"], input=plat_lz4, capture_output=True, check=True).stdout, check=True)
    fb = os.path.join(pd, "first_stage_ramdisk", "fstab.android-desktop")
    lines = [l for l in open(fb) if not ("voldmanaged=" in l and not l.strip().startswith("/devices/*/usb"))]
    assert len(lines) > 5, "fstab 异常截断！"
    open(fb, "w").writelines(lines)
    fs_map = {
        "first_stage_ramdisk/system/lib64/libc.so": "lib64/bootstrap/libc.so",
        "first_stage_ramdisk/system/lib64/libm.so": "lib64/bootstrap/libm.so",
        "first_stage_ramdisk/system/lib64/libdl.so": "lib64/bootstrap/libdl.so",
        "first_stage_ramdisk/system/lib64/libz.so": "lib64/libz.so",
        "first_stage_ramdisk/system/bin/linker64": "bin/bootstrap/linker64",
    }
    for dst_rel, src_rel in fs_map.items():
        dst_p = os.path.join(pd, dst_rel)
        if os.path.exists(dst_p):
            shutil.copyfile(os.path.join(EMU_LIBS, src_rel), dst_p)
    plat_cpio = pack_cpio(pd)

    dd = os.path.join(td, "dlkm"); os.makedirs(dd)
    subprocess.run(["cpio", "-idmu", "--quiet"], cwd=dd, input=subprocess.run(["lz4", "-dc"], input=dlkm_lz4, capture_output=True, check=True).stdout, check=True)
    md = os.path.join(dd, "lib", "modules")
    for ko in DANGEROUS_KOS:
        p = os.path.join(md, ko)
        if os.path.exists(p): os.remove(p)

    early_extras = [
        "virtio_pci_legacy_dev.ko", "virtio_pci_modern_dev.ko", "virtio_pci.ko",
        "virtio_blk.ko", "virtio_input.ko", "virtio_console.ko",
        "virtio_dma_buf.ko", "virtio-gpu.ko",
        "libata.ko", "libahci.ko", "ahci.ko",
    ]
    copied_early = []
    for name in early_extras:
        for r, _, fns in os.walk(M2_MODS):
            if name in fns:
                shutil.copy2(os.path.join(r, name), os.path.join(md, name))
                copied_early.append(name)
                break

    dt = os.path.join(td, "dep"); lm = os.path.join(dt, "lib", "modules", KREL); os.makedirs(lm)
    for fn in os.listdir(md):
        if fn.endswith(".ko"): shutil.copy2(os.path.join(md, fn), os.path.join(lm, fn))
    for aux in ("modules.order", "modules.builtin", "modules.builtin.modinfo"):
        open(os.path.join(lm, aux), "w").close()
    subprocess.run(["depmod", "-b", dt, KREL], check=True)
    dep_txt = re.sub(r"([^ :]+/)*([^ :/]+\.ko)", r"/lib/modules/\2", open(os.path.join(lm, "modules.dep")).read())
    open(os.path.join(md, "modules.dep"), "w").write(dep_txt)
    shutil.copy2(os.path.join(lm, "modules.alias"), os.path.join(md, "modules.alias"))

    ml_path = os.path.join(md, "modules.load")
    base_bad = tuple(k[:-3].replace("-", "[-_]") for k in DANGEROUS_KOS)
    bad_re = re.compile(r"\b(" + "|".join(base_bad) + r")(\.ko)?\b")
    ml = [l.strip() for l in open(ml_path) if l.strip() and not bad_re.search(l)]
    for name in copied_early:
        if name not in ml: ml.append(name)
    open(ml_path, "w").write("\n".join(ml) + "\n")
    dlkm_cpio = pack_cpio(dd)

combined = pad4(plat_cpio) + pad4(dlkm_cpio) + pad4(ib_cpio)
lz4_blob = subprocess.run(["lz4", "-l", "-9", "-c"], input=combined, capture_output=True, check=True).stdout
lz4_blob = pad4(lz4_blob + b"\x00\x00\x00\x00")

bc_text = orig_bc.strip() + "\n" + "\n".join([
    f'androidboot.boot_part_uuid = "{ESP_UUID}"',
    'androidboot.slot_suffix = "_a"',
    'androidboot.force_normal_boot = "1"',
    'androidboot.verifiedbootstate = "orange"',
    'androidboot.vendor.apex.com.android.hardware.keymint.strongbox.desktop = "none"',
]) + "\n"
bc_raw = pad4(bc_text.encode() + b"\x00")
bc_trailer = bc_raw + struct.pack("<II", len(bc_raw), sum(bc_raw) & 0xFFFFFFFF) + b"#BOOTCONFIG\n"

with open(OUT_INITRD, "wb") as f:
    f.write(pad4(micro) + lz4_blob + bc_trailer)

def make_cmd(verbose_serial: bool):
    toks = [t for t in orig_cmd.split() if not any(t.startswith(p) for p in STRIP_PREFIXES)]
    toks = [t for t in toks if t not in ("softlockup_panic=1", "nmi_watchdog=panic")]
    if "bootconfig" not in toks: toks.append("bootconfig")
    # iommu.passthrough=1 避免 AX201 Wi-Fi iwlmvm 触发 IOMMU unmap 崩溃风暴
    toks += ["kvm-intel.pkvm=0", "efi_pstore.pstore_disable=1", "iommu.passthrough=1", f"module_blacklist={BLACKLIST}"]
    if verbose_serial:
        toks += ["console=tty0", "console=ttyS1,115200n8", "printk.devkmsg=on", "ignore_loglevel", "loglevel=7", "panic=0"]
    else:
        toks += ["console=tty0", "console=ttyS1,115200n8", "printk.devkmsg=on", "loglevel=6", "panic=0"]
    return " ".join(toks)

open(OUT_CMD_SER, "w").write(make_cmd(True) + "\n")
open(OUT_CMD_GFX, "w").write(make_cmd(False) + "\n")
print(f"  Boot-v4 initrd 生成完成: {os.path.getsize(OUT_INITRD)/1024**2:.2f} MiB")
PY

rm -f "$IMG"
truncate -s $(( (1 + 128 + 4 + 64 + 8 + 32 + 64 + 4 + 12288 + 12288 + 2) * 1024 * 1024 )) "$IMG"

sgdisk --zap-all "$IMG" >/dev/null
sgdisk \
  -n 1:2048:+128M   -t 1:ef00 -c 1:EFI-SYSTEM -u "1:$ESP_PARTUUID" \
  -n 2:0:+4M        -t 2:8300 -c 2:vbmeta_a \
  -n 3:0:+64M       -t 3:8300 -c 3:boot_a \
  -n 4:0:+8M        -t 4:8300 -c 4:init_boot_a \
  -n 5:0:+32M       -t 5:8300 -c 5:vendor_boot_a \
  -n 6:0:+64M       -t 6:8300 -c 6:metadata \
  -n 7:0:+4M        -t 7:8300 -c 7:misc \
  -n 8:0:+12288M    -t 8:8300 -c 8:super \
  -n 9:0:+12288M    -t 9:8300 -c 9:userdata \
  "$IMG" >/dev/null

part_off() { sgdisk -i "$1" "$IMG" | awk '/First sector:/ {print $3 * 512}'; }

cp "$RAW_DIR/vbmeta_a.img" "$WORK/vbmeta_a.img"
python3 -c 'f=open("'"$WORK/vbmeta_a.img"'","r+b"); f.seek(120); f.write(b"\x00\x00\x00\x03")'
dd if="$WORK/vbmeta_a.img"      of="$IMG" bs=1M seek="$(( $(part_off 2) / 1048576 ))" conv=notrunc status=none
dd if="$RAW_DIR/boot_a.img"     of="$IMG" bs=1M seek="$(( $(part_off 3) / 1048576 ))" conv=notrunc status=none
dd if="$RAW_DIR/init_boot_a.img" of="$IMG" bs=1M seek="$(( $(part_off 4) / 1048576 ))" conv=notrunc status=none
dd if="$RAW_DIR/vendor_boot_a.img" of="$IMG" bs=1M seek="$(( $(part_off 5) / 1048576 ))" conv=notrunc status=none

truncate -s $((64 * 1024 * 1024)) "$WORK/metadata.ext4"
mkfs.ext4 -q -F -L metadata "$WORK/metadata.ext4"
dd if="$WORK/metadata.ext4" of="$IMG" bs=1M seek="$(( $(part_off 6) / 1048576 ))" conv=notrunc status=none

SUPER_OFF=$(part_off 8)
python3 "$SCRIPT_DIR/lib/lp_super.py" "$MOTHER_IMG" "$IMG" "$SUPER_OFF" \
  "system_a=$PATCHED/system_a.img" \
  "vendor_a=$PATCHED/vendor_a.img" \
  "product_a=$PATCHED/product_a.img" \
  "system_ext_a=$PATCHED/system_ext_a.img" \
  "system_dlkm_a=$SYSTEM_DLKM_IMG" \
  "vendor_dlkm_a=$PATCHED/vendor_dlkm_a.img"

truncate -s $((128 * 1024 * 1024)) "$WORK/esp.fat"
mkfs.fat -F 32 -n KLED-EFI "$WORK/esp.fat" >/dev/null
MNT_ESP="$WORK/mnt-esp"; mkdir -p "$MNT_ESP"
mount -o loop "$WORK/esp.fat" "$MNT_ESP"
mkdir -p "$MNT_ESP/EFI/BOOT" "$MNT_ESP/kled"

cp "$M2_OUT/kernel"       "$MNT_ESP/kled/kernel"
cp "$WORK/initrd-m6.img"  "$MNT_ESP/kled/initrd.img"

CMD_SER=$(cat "$WORK/cmdline-serial.txt")
CMD_GFX=$(cat "$WORK/cmdline-gfx.txt")

cat > "$MNT_ESP/kled/grub.cfg" <<EOF
terminal_input console
terminal_output console
set timeout=5
set default=0

menuentry "Kled ALOS - Intel Iris Mesa GL + ANV Vulkan (Real HW, Enforcing)" {
    echo ">>> Booting Kled ALOS (Intel Iris Mesa GL + ANV Vulkan)..."
    linux /kled/kernel $CMD_GFX androidboot.kled.gfx=mesa androidboot.kled.vulkan=intel
    initrd /kled/initrd.img
}

menuentry "Kled ALOS - Intel Native ANGLE + ANV (Real HW Alt, Enforcing)" {
    echo ">>> Booting Kled ALOS (Intel Native ANGLE + ANV)..."
    linux /kled/kernel $CMD_GFX androidboot.kled.gfx=native
    initrd /kled/initrd.img
}

menuentry "Kled ALOS - QEMU VirGL 3D (VM Test, Enforcing)" {
    echo ">>> Booting Kled ALOS (QEMU VirGL 3D)..."
    linux /kled/kernel $CMD_GFX androidboot.kled.gfx=mesa androidboot.kled.vulkan=none
    initrd /kled/initrd.img
}

menuentry "Kled ALOS - Verbose Debug (Real HW, Enforcing)" {
    echo ">>> Booting Kled ALOS (Verbose Debug)..."
    linux /kled/kernel $CMD_SER androidboot.kled.gfx=mesa androidboot.kled.vulkan=intel
    initrd /kled/initrd.img
}
EOF

STUB_CFG="$WORK/stub.cfg"
cat > "$STUB_CFG" <<'EOF'
search --no-floppy --file --set=root /kled/grub.cfg
configfile ($root)/kled/grub.cfg
EOF
grub-mkstandalone -O x86_64-efi -o "$MNT_ESP/EFI/BOOT/BOOTX64.EFI" \
  --modules="part_gpt part_msdos fat normal linux configfile search search_fs_file serial terminal echo test all_video efi_gop" \
  --locales="" --fonts="" "boot/grub/grub.cfg=$STUB_CFG"

umount "$MNT_ESP"; MNT_ESP=""
dd if="$WORK/esp.fat" of="$IMG" bs=1M seek="$(( $(part_off 1) / 1048576 ))" conv=notrunc status=none

if [ -n "${SUDO_USER:-}" ]; then
  chown -R "$SUDO_USER:$SUDO_USER" "$OUT_DIR" "$PATCHED"
fi

log "============================================================"
log "Step 8 完成！UEFI 磁盘镜像: $IMG"
log "逻辑容量: $(ls -lh "$IMG" | awk '{print $5}') | 实际磁盘占用: $(du -h "$IMG" | cut -f1)"
log "============================================================"
