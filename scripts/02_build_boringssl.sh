#!/usr/bin/env bash
# Step 2: 自动下载 Android NDK r28c -> 重编 -march=x86-64-v3 FIPS 版 BoringSSL (libcrypto/libssl) + 编译 crossystem-stub
# 目的：恢复运行时 CPUID 检测，消除 Intel Comet Lake-U 等无 SHA-NI / VAES / VPCLMULQDQ CPU 的海量 #UD 陷阱
set -euo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_cmd curl unzip git cmake ninja go readelf objdump

WORK="$BUILD_DIR/boringssl"
OUT="$WORK/out"
IMG_LIB64="$UNPACKED_DIR/system_a/system/lib64"

NDK_VER="${NDK_VER:-r28c}"
NDK_URL="${NDK_URL:-https://dl.google.com/android/repository/android-ndk-${NDK_VER}-linux.zip}"
NDK_ZIP="$DL_DIR/android-ndk-${NDK_VER}-linux.zip"
NDK="$TOOLS_DIR/android-ndk-${NDK_VER}"

# 与 Android 17 API 37 (build 16833189) 导出符号精准匹配的 BoringSSL 提交
REV="${BORINGSSL_REV:-e2da59b2d9e85f20a87d4b9116bc4a3de3525603}"
ARCH="${TARGET_MARCH:-x86-64-v3}"

[ -f "$IMG_LIB64/libcrypto.so" ] || {
  echo "缺少 unpacked/system_a/system/lib64/libcrypto.so，请先运行 ./scripts/00_download_and_unpack.sh" >&2
  exit 1
}

mkdir -p "$DL_DIR" "$TOOLS_DIR" "$WORK" "$OUT"

# 1. 自动下载并解压 Android NDK r28c
if [ ! -d "$NDK/toolchains/llvm" ]; then
  if [ ! -s "$NDK_ZIP" ]; then
    log "[1/5] 下载 Android NDK $NDK_VER..."
    curl -fL -C - --retry 3 -o "$NDK_ZIP.part" "$NDK_URL"
    mv "$NDK_ZIP.part" "$NDK_ZIP"
  fi
  log "[1/5] 解压 Android NDK $NDK_VER 到 $TOOLS_DIR..."
  unzip -q "$NDK_ZIP" -d "$TOOLS_DIR"
fi

T="$NDK/toolchains/llvm/prebuilt/linux-x86_64"

# 2. 用 NDK 编译零非法指令的安全空桩 tools/crossystem-stub
STUB="$TOOLS_DIR/crossystem-stub"
if [ ! -x "$STUB" ]; then
  log "[2/5] 编译 Android x86_64 (-march=$ARCH) 安全空桩 crossystem-stub..."
  "$T/bin/x86_64-linux-android35-clang" -Os -s -march="$ARCH" -Wall \
    -o "$STUB" "$SRC_DIR/crossystem-stub.c"
fi

# 3. 浅拉 BoringSSL 精准 commit
SRC="$WORK/src-$REV"
if [ ! -d "$SRC" ]; then
  log "[3/5] 拉取 BoringSSL @ $REV..."
  rm -rf "$SRC.tmp"
  git init -q "$SRC.tmp"
  git -C "$SRC.tmp" remote add origin https://github.com/google/boringssl.git
  git -C "$SRC.tmp" fetch --depth 1 origin "$REV"
  git -C "$SRC.tmp" checkout -q FETCH_HEAD
  mv "$SRC.tmp" "$SRC"
fi

# 4. 准备与系统 libc++ (std::__1) 对齐的 ABI 兼容层（避免 NDK 默认 std::__ndk1 符号错位）
mkdir -p "$WORK/cxx"
sed 's/_LIBCPP_ABI_NAMESPACE __ndk1/_LIBCPP_ABI_NAMESPACE __1/' \
  "$T/sysroot/usr/include/c++/v1/__config_site" > "$WORK/cxx/__config_site"

FL="-march=$ARCH -DBORINGSSL_ANDROID_SYSTEM"
cat > "$WORK/cxx/sort.cc" <<'EOF'
namespace std { inline namespace __1 {
template <class T1 = void, class T2 = T1> struct __less;
template <class C, class I> void __sort(I, I, C);
template <> void __sort<__less<unsigned short>&, unsigned short*>(unsigned short* f, unsigned short* l, __less<unsigned short>&) {
  for (unsigned short* i = f + (f != l); i < l; i++)
    for (unsigned short* j = i, v = *i; ; j--) {
      if (j == f || j[-1] <= v) { *j = v; break; }
      *j = j[-1];
    }
}
}}
EOF
"$T/bin/clang++" --target=x86_64-linux-android29 $FL -O2 -fPIC -c "$WORK/cxx/sort.cc" -o "$WORK/cxx/sort.o"
"$T/bin/llvm-ar" rcs "$WORK/cxx/libsort.a" "$WORK/cxx/sort.o"

# 5. CMake + Ninja 编译 FIPS 共享库
B="$SRC/build-$ARCH"
rm -rf "$B"
log "[4/5] 配置并编译 BoringSSL (-march=$ARCH, FIPS=1)..."
cmake -S "$SRC" -B "$B" -G Ninja -Wno-dev \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=x86_64 \
  -DANDROID_PLATFORM=android-29 \
  -DANDROID_STL=c++_static \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=1 \
  -DFIPS=1 \
  -DOPENSSL_SMALL=1 \
  -DBUILD_TESTING=OFF \
  -DGO_EXECUTABLE="$(command -v go)" \
  -DCMAKE_C_FLAGS="$FL" \
  -DCMAKE_CXX_FLAGS="$FL -isystem $WORK/cxx -D_LIBCPP_DISABLE_EXTERN_TEMPLATE" \
  -DCMAKE_CXX_STANDARD_LIBRARIES="$WORK/cxx/libsort.a" \
  -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-Bsymbolic -Wl,--exclude-libs,ALL" \
  > "$WORK/cmake.log" 2>&1 || { tail -n 30 "$WORK/cmake.log" >&2; exit 1; }

ninja -C "$B" crypto ssl > "$WORK/ninja.log" 2>&1 || { tail -n 30 "$WORK/ninja.log" >&2; exit 1; }

for l in crypto ssl; do
  "$T/bin/llvm-strip" --strip-unneeded -o "$OUT/lib$l.so" "$B/lib$l.so"
done

# 6. 严格 ABI 门禁
log "[5/5] 校验导出符号 ABI 与 FIPS 完整性..."
syms() {
  readelf --dyn-syms -W "$1" | awk '$7 != "UND" && $5 != "LOCAL" && NF >= 8 {
    sub(/@.*/, "", $8);
    if ($8 != "__llvm_fs_discriminator__") print $8, $4, $5, ($4 == "OBJECT" ? $3 : "")
  }' | LC_ALL=C sort -u
}

bad=0
for l in crypto ssl; do
  syms "$IMG_LIB64/lib$l.so" > "$WORK/abi-$l.image"
  syms "$OUT/lib$l.so" > "$WORK/abi-$l.ours"
  comm -23 "$WORK/abi-$l.image" "$WORK/abi-$l.ours" > "$WORK/abi-$l.missing"
  extra=$(comm -13 "$WORK/abi-$l.image" "$WORK/abi-$l.ours" | wc -l)
  img_cnt=$(wc -l < "$WORK/abi-$l.image")
  if [ -s "$WORK/abi-$l.missing" ]; then
    echo "错误: lib$l.so 缺少 $(wc -l < "$WORK/abi-$l.missing") 个原厂导出符号 (见 $WORK/abi-$l.missing)" >&2
    bad=1
  else
    log "  ABI 校验通过: lib$l.so ($img_cnt/$img_cnt 全部匹配, 额外 $extra 个)"
  fi
done
[ "$bad" = 0 ] || exit 1

grep -q BORINGSSL_integrity_test <(readelf --dyn-syms -W "$OUT/libcrypto.so") || { echo "错误: 非 FIPS 构建" >&2; exit 1; }
log "Step 2 完成 -> $OUT/lib{crypto,ssl}.so 与 $STUB"
