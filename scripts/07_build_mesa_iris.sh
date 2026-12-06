#!/usr/bin/env bash
# Step 7: 完全自包含交叉编译 Android x86_64 (-march=x86-64-v3) Mesa 26.2.4 (Intel iris + QEMU virgl + softpipe)
# 宿主仅编译 mesa_clc/vtn_bindgen2 需要：llvm, clang, libclc, spirv-llvm-translator, pkg-config, ninja, python3-venv
#   Arch:   sudo pacman -S --needed llvm clang libclc spirv-llvm-translator ninja pkgconf python
#   Ubuntu: sudo apt install -y llvm-dev libclang-dev libclc-dev libllvmspirvlib-dev clang ninja-build pkg-config python3-venv
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_cmd curl tar patch python3 ninja pkg-config llvm-config clang readelf objdump

WORK="$BUILD_DIR/mesa"
NDK_VER="${NDK_VER:-r28c}"
NDK="$TOOLS_DIR/android-ndk-${NDK_VER}"
TC="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin"
PATCH_LONG_PROP="$PATCHES_DIR/mesa/mesa-android-long-property-names.patch"

MESA_VER="${MESA_VER:-26.2.4}"
LIBDRM_VER="${LIBDRM_VER:-2.4.133}"
API=35

[ -x "$TC/x86_64-linux-android${API}-clang" ] || { echo "缺少 NDK $NDK_VER，请先运行 02_build_boringssl.sh" >&2; exit 1; }
[ -f "$PATCH_LONG_PROP" ] || { echo "缺少补丁: $PATCH_LONG_PROP" >&2; exit 1; }

mkdir -p "$WORK" "$DL_DIR"

# 使用纯 ASCII 临时软链（脚本退出自动清理），彻底规避仓库路径含中文/空格导致 pkg-config / meson 报错
LINK_TMP="$(mktemp -d)"
cleanup() { rm -rf "$LINK_TMP"; }
trap cleanup EXIT
SYS="$WORK/sysroot"
HOST_TOOLS="$WORK/host-tools"
SYS_LINK="$LINK_TMP/sysroot"
HOST_LINK="$LINK_TMP/host-tools"
mkdir -p "$SYS/lib64/pkgconfig" "$HOST_TOOLS"
ln -sfn "$SYS" "$SYS_LINK"
ln -sfn "$HOST_TOOLS" "$HOST_LINK"

# 1. 准备私有 Python venv（不污染宿主机 Python 环境）
if [ ! -x "$WORK/venv/bin/meson" ]; then
  log "[1/6] 创建私有 Python venv 并安装 meson/mako/pyyaml/ply/packaging..."
  python3 -m venv "$WORK/venv"
  "$WORK/venv/bin/pip" install --quiet --upgrade pip
  "$WORK/venv/bin/pip" install --quiet 'meson>=1.4' mako pyyaml ply packaging
fi
export PATH="$WORK/venv/bin:$PATH"
log "meson 版本: $(meson --version)"

# 2. 下载 libdrm 与 Mesa 源码包
if [ ! -f "$DL_DIR/libdrm-$LIBDRM_VER.tar.xz" ]; then
  log "[2/6] 下载 libdrm-$LIBDRM_VER.tar.xz..."
  curl -fL --retry 3 -o "$DL_DIR/libdrm-$LIBDRM_VER.tar.xz.part" \
    "https://dri.freedesktop.org/libdrm/libdrm-$LIBDRM_VER.tar.xz"
  mv "$DL_DIR/libdrm-$LIBDRM_VER.tar.xz.part" "$DL_DIR/libdrm-$LIBDRM_VER.tar.xz"
fi
if [ ! -f "$DL_DIR/mesa-$MESA_VER.tar.xz" ]; then
  log "[2/6] 下载 mesa-$MESA_VER.tar.xz..."
  curl -fL --retry 3 -o "$DL_DIR/mesa-$MESA_VER.tar.xz.part" \
    "https://archive.mesa3d.org/mesa-$MESA_VER.tar.xz"
  mv "$DL_DIR/mesa-$MESA_VER.tar.xz.part" "$DL_DIR/mesa-$MESA_VER.tar.xz"
fi

# 3. 生成 Android x86_64 (-march=x86-64-v3) Meson 交叉配置文件
PKG_BIN="$(command -v pkg-config)"
cat > "$WORK/cross-android-x86_64" <<EOF
[binaries]
ar = '$TC/llvm-ar'
c = ['$TC/x86_64-linux-android${API}-clang', '-march=x86-64-v3']
cpp = ['$TC/x86_64-linux-android${API}-clang++', '-march=x86-64-v3', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '-static-libstdc++']
c_ld = 'lld'
cpp_ld = 'lld'
strip = '$TC/llvm-strip'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=$SYS_LINK/lib64/pkgconfig', '$PKG_BIN']

[host_machine]
system = 'android'
cpu_family = 'x86_64'
cpu = 'amd64'
endian = 'little'
EOF

# 4. 静态交叉编译 libdrm（sphal 命名空间不共享 vendor/lib64/libdrm.so，静态链入最稳）
if [ ! -f "$SYS/lib64/pkgconfig/libdrm.pc" ]; then
  log "[3/6] 交叉编译静态 libdrm-$LIBDRM_VER..."
  rm -rf "$WORK/libdrm-$LIBDRM_VER"
  tar -xJf "$DL_DIR/libdrm-$LIBDRM_VER.tar.xz" -C "$WORK"
  (
    cd "$WORK/libdrm-$LIBDRM_VER"
    meson setup build-android \
      --cross-file "$WORK/cross-android-x86_64" \
      --prefix=/ --libdir lib64 --buildtype release \
      -Ddefault_library=static \
      -Dintel=disabled -Damdgpu=disabled -Dradeon=disabled -Dnouveau=disabled -Dvmwgfx=disabled \
      -Dcairo-tests=disabled -Dman-pages=disabled -Dvalgrind=disabled -Dtests=false -Dudev=false \
      | tail -n 10
    ninja -C build-android
    DESTDIR="$SYS" meson install -C build-android --no-rebuild >/dev/null
  )
fi
sed -i "s#^prefix=.*#prefix=$SYS_LINK#" "$SYS"/lib64/pkgconfig/*.pc

# 5. 解包 Mesa 源码、打长属性名补丁、编译宿主 mesa_clc + vtn_bindgen2
log "[4/6] 准备 Mesa $MESA_VER 源码并打 Android 长属性名补丁..."
rm -rf "$WORK/mesa-$MESA_VER"
tar -xJf "$DL_DIR/mesa-$MESA_VER.tar.xz" -C "$WORK"
patch -d "$WORK/mesa-$MESA_VER" -p1 < "$PATCH_LONG_PROP"

if [ ! -x "$HOST_TOOLS/bin/mesa_clc" ] || [ ! -x "$HOST_TOOLS/bin/vtn_bindgen2" ]; then
  log "[5/6] 宿主原生编译 mesa_clc + vtn_bindgen2（若报错请确认已安装 libclc 与 spirv-llvm-translator）..."
  (
    cd "$WORK/mesa-$MESA_VER"
    meson setup build-host \
      --prefix="$HOST_LINK" --buildtype release \
      -Dgallium-drivers= -Dvulkan-drivers= -Dplatforms= \
      -Dglx=disabled -Degl=disabled -Dgbm=disabled \
      -Dllvm=enabled -Dshared-llvm=enabled \
      -Dmesa-clc=enabled -Dinstall-mesa-clc=true \
      -Dprecomp-compiler=enabled -Dinstall-precomp-compiler=true
    ninja -C build-host
    meson install -C build-host --no-rebuild >/dev/null
    rm -rf build-host
  )
else
  log "[5/6] 复用已编译的宿主 mesa_clc + vtn_bindgen2"
fi
export PATH="$HOST_LINK/bin:$PATH"

# 6. 交叉编译包含 Intel iris + QEMU virgl + softpipe 的 Android Mesa
log "[6/6] 交叉编译 Mesa $MESA_VER (iris + virgl + softpipe, -march=x86-64-v3)..."
(
  cd "$WORK/mesa-$MESA_VER"
  meson setup build-android \
    --cross-file "$WORK/cross-android-x86_64" \
    --libdir lib64 --buildtype release -Db_ndebug=true \
    -Dplatforms=android -Dplatform-sdk-version="$API" \
    -Dandroid-stub=true -Dandroid-libbacktrace=disabled \
    -Dgallium-drivers=iris,virgl,softpipe \
    -Dvulkan-drivers= \
    -Dgallium-va=disabled \
    -Dllvm=disabled -Dgbm=disabled -Dglx=disabled \
    -Degl=enabled -Dgles1=enabled -Dgles2=enabled \
    -Degl-lib-suffix=_mesa -Dgles-lib-suffix=_mesa \
    -Dmesa-clc=system -Dprecomp-compiler=system \
    -Dvalgrind=disabled -Dlibunwind=disabled -Dzstd=disabled \
    --force-fallback-for=expat -Dexpat:default_library=static
  ninja -C build-android
  rm -rf "$WORK/install"
  DESTDIR="$WORK/install" meson install -C build-android --no-rebuild --strip >/dev/null
)

# 7. 产物校验：NEEDED 依赖 + 0 非法指令扫描 + iris 符号确认
OUT_LIB="$WORK/install/usr/local/lib64"
log "核验 Mesa 产物、NEEDED 依赖与指令集安全性..."
ls -lh "$OUT_LIB"/*.so*
for f in "$OUT_LIB"/libEGL_mesa.so "$OUT_LIB"/libGLESv1_CM_mesa.so "$OUT_LIB"/libGLESv2_mesa.so "$OUT_LIB"/libgallium*.so; do
  [ -f "$f" ] || continue
  deps=$(readelf -d "$f" | awk '/NEEDED/ {gsub(/[][]/, "", $NF); printf "%s ", $NF}')
  bad=$(objdump -d "$f" | grep -E '\b(vpdpbusd|vpdpbusds|vpdpwssd|vpdpwssds|vgf2p8|gf2p8|vaes|vpclmulqdq|sha1|sha256|vpmadd52|vpbroadcastm)\b' | wc -l)
  log "  $(basename "$f") -> illegal_insns=$bad | NEEDED: $deps"
  [ "$bad" -eq 0 ] || { echo "致命错误: $(basename "$f") 包含 Comet Lake 不支持的指令！" >&2; exit 1; }
done
if strings "$OUT_LIB"/libgallium*.so | grep -q 'iris_dri\|iris_screen_create'; then
  log "Step 7 完成：已编入 Intel Gen9.5+ iris 真机核显驱动！"
else
  echo "警告: 未在 libgallium 中检测到 iris 符号！" >&2
  exit 1
fi
