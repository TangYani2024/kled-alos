#!/usr/bin/env bash
# Step 5: 生成静态 RRO 覆盖包 KledSetupNoOta.apk，优雅跳过 ALOS 首次开机向导里的强制 OTA 更新页
# 原理：读取镜像自带 SetupWizardDesktopPrebuilt 的 raw/wizard_script* 流程脚本，
#       仅把 ota_available -> ota_update 改为 early_update，签名后放入 /system_ext/overlay/
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_cmd curl unzip keytool sha1sum

OUT="${OUT_DIR_SETUP:-$BUILD_DIR/setup-no-ota}"
BT_URL="${BUILD_TOOLS_URL:-https://dl.google.com/android/repository/build-tools_r37_linux.zip}"
BT_SHA1="${BUILD_TOOLS_SHA1:-70954e99f4c3d9d46ee70fa32624672fe7cd6ebe}"
BT_ZIP="$DL_DIR/build-tools_r37_linux.zip"
BT_DIR="$TOOLS_DIR/build-tools-r37"

SUW_APK=$(find "$UNPACKED_DIR/system_ext_a/priv-app" -name 'SetupWizardDesktop*.apk' -print -quit)
FW_APK="$UNPACKED_DIR/system_a/system/framework/framework-res.apk"
SEXT_PROP="$UNPACKED_DIR/system_ext_a/etc/build.prop"

[ -f "$SUW_APK" ] || { echo "未找到 SetupWizardDesktop*.apk，请先运行 00_download_and_unpack.sh" >&2; exit 1; }
[ -f "$FW_APK" ]  || { echo "未找到 framework-res.apk" >&2; exit 1; }

mkdir -p "$DL_DIR" "$OUT"

if [ ! -f "$BT_DIR/.done" ]; then
  if ! echo "$BT_SHA1  $BT_ZIP" | sha1sum -c --quiet >/dev/null 2>&1; then
    log "[1/3] 下载 Android SDK build-tools r37..."
    curl -fL -C - --retry 3 -o "$BT_ZIP.part" "$BT_URL"
    mv "$BT_ZIP.part" "$BT_ZIP"
  fi
  echo "$BT_SHA1  $BT_ZIP" | sha1sum -c --quiet
  rm -rf "$BT_DIR"; mkdir -p "$BT_DIR"
  unzip -q "$BT_ZIP" -d "$BT_DIR"
  touch "$BT_DIR/.done"
fi

B=$(dirname "$(find "$BT_DIR" -name aapt2 -print -quit)")
log "[2/3] 解析 $(basename "$SUW_APK") 流程脚本..."

if [ -n "$("$B/aapt2" dump overlayable "$SUW_APK")" ]; then
  echo "警告: SetupWizard 存在 overlayable 限制，无法使用静态 RRO 跳过！" >&2
  exit 1
fi

W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/res/raw"

"$B/aapt2" dump resources "$SUW_APK" \
  | awk '/^ *resource 0x[0-9a-f]+ raw\/wizard_script/ { n = $3; sub(/^raw\//, "", n); getline; print n, $NF }' \
  | while read -r n f; do
      unzip -p "$SUW_APK" "$f" > "$W/in"
      grep -q 'id="early_update"' "$W/in" || continue
      sed -zE 's/(<result[^>]*wizard:name="ota_available"[^>]*wizard:action=")ota_update"/\1early_update"/g' "$W/in" > "$W/out"
      if ! cmp -s "$W/in" "$W/out"; then
        mv "$W/out" "$W/res/raw/$n.xml"
        log "  已修改向导脚本: raw/$n (ota_update -> early_update)"
      fi
    done

ls "$W"/res/raw/*.xml >/dev/null 2>&1 || { echo "未找到可修改的 wizard_script* 强制 OTA 步骤！" >&2; exit 1; }

PKG=$("$B/aapt2" dump packagename "$SUW_APK")
SDK=$(sed -n 's/^ro\.system_ext\.build\.version\.sdk=//p' "$SEXT_PROP")
log "[3/3] 编译并签名 KledSetupNoOta.apk (target=$PKG, sdk=$SDK)..."

cat > "$W/AndroidManifest.xml" <<M
<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="org.kled.overlay.setupnoota">
  <uses-sdk android:minSdkVersion="$SDK" android:targetSdkVersion="$SDK"/>
  <application android:hasCode="false"/>
  <overlay android:targetPackage="$PKG" android:isStatic="true" android:priority="0"/>
</manifest>
M

"$B/aapt2" compile --dir "$W/res" -o "$W/res.zip"
"$B/aapt2" link -o "$W/u.apk" -I "$FW_APK" --manifest "$W/AndroidManifest.xml" "$W/res.zip"
"$B/zipalign" -p -f 4 "$W/u.apk" "$W/a.apk"
KEYSTORE="${OVERLAY_KEYSTORE:-$BUILD_DIR/setup-no-ota-keystore.jks}"
if [ ! -f "$KEYSTORE" ]; then
  keytool -genkeypair -keystore "$KEYSTORE" -storepass kledalos -alias kled -keyalg RSA -keysize 2048 \
    -validity 365000 -dname CN=KledALOS >/dev/null 2>&1
  chmod 0600 "$KEYSTORE"
fi

OUT_APK="$OUT/KledSetupNoOta.apk"
"$B/apksigner" sign --ks "$KEYSTORE" --ks-pass pass:kledalos --out "$OUT_APK" "$W/a.apk"
chmod 0644 "$OUT_APK"
rm -f "$OUT_APK.idsig"
log "Step 5 完成: $OUT_APK ($(du -h "$OUT_APK" | cut -f1))"
