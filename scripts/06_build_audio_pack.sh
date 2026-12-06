#!/usr/bin/env bash
# Step 6: 生成 Google Kled (sof-cml-rt5682-max98357a) 精确声卡配置包 + NDK 编 0 非法指令 kled-mixer + get_variant_audio
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

NDK_VER="${NDK_VER:-r28c}"
NDK_CC="$TOOLS_DIR/android-ndk-${NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android35-clang"
VOL_CURVES=$(find "$UNPACKED_DIR/vendor_a/etc/audio" -name 'volume_curves.xml' -print -quit)
OUT="$BUILD_DIR/audio-pack"
TARGET_CARD="${TARGET_AUDIO_CARD:-sofsoundwire}"

[ -x "$NDK_CC" ] || { echo "缺少 NDK clang: $NDK_CC，请先运行 02_build_boringssl.sh" >&2; exit 1; }
[ -f "$VOL_CURVES" ] || { echo "缺少原厂 volume_curves.xml，请先运行 00_download_and_unpack.sh" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT/bin" "$OUT/etc/audio"

log "[1/3] 使用 NDK (-march=x86-64-v3) 编译 kled-mixer..."
cat > "$OUT/kled-mixer.c" <<'EOF'
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <sound/asound.h>

int main(int argc, char **argv) {
    char path[64];
    struct snd_ctl_elem_list list = {0};
    struct snd_ctl_elem_id *ids;
    unsigned i, c, done = 0;
    int fd;

    if (argc != 2) return 2;
    snprintf(path, sizeof(path), "/dev/snd/controlC%s", argv[1]);
    fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0 || ioctl(fd, SNDRV_CTL_IOCTL_ELEM_LIST, &list) < 0) return 1;
    ids = calloc(list.count ? list.count : 1, sizeof(*ids));
    list.space = list.count;
    list.pids = ids;
    if (!ids || ioctl(fd, SNDRV_CTL_IOCTL_ELEM_LIST, &list) < 0) return 1;

    for (i = 0; i < list.used; i++) {
        const char *name = (const char *)ids[i].name;
        int sw = (strstr(name, "Playback Switch") && !strstr(name, "Beep")) ||
                 !strcmp(name, "Capture Switch");
        int vol = !strcmp(name, "Master Playback Volume");
        struct snd_ctl_elem_info info = { .id = ids[i] };
        struct snd_ctl_elem_value v = { .id = ids[i] };
        if ((!sw && !vol) || ioctl(fd, SNDRV_CTL_IOCTL_ELEM_INFO, &info) < 0) continue;
        if (info.type != (sw ? SNDRV_CTL_ELEM_TYPE_BOOLEAN : SNDRV_CTL_ELEM_TYPE_INTEGER)) continue;
        for (c = 0; c < info.count && c < 128; c++)
            v.value.integer.value[c] = sw ? 1 : info.value.integer.max;
        if (ioctl(fd, SNDRV_CTL_IOCTL_ELEM_WRITE, &v) == 0) done++;
    }
    printf("kled-mixer: card %s: %u HDA controls initialized\n", argv[1], done);
    return 0;
}
EOF
"$NDK_CC" -Os -s -march=x86-64-v3 -Wall -o "$OUT/bin/kled-mixer" "$OUT/kled-mixer.c"
rm -f "$OUT/kled-mixer.c"

log "[2/3] 生成 Kled sofrt5682 / sofrt5682_hdmi 与通用 HDA 声卡配置..."
gen_kled_rt5682() {
  local dir_name=$1 with_hdmi=$2
  local d="$OUT/etc/audio/$dir_name"
  mkdir -p "$d"

  {
    cat <<EOF
<?xml version="1.0" encoding="utf-8"?>
<!-- Kled ALOS audio config: sof-cml-rt5682-max98357a (renamed to $TARGET_CARD at boot) -->
<audio_config>
	<SoundCardName>hw:$TARGET_CARD</SoundCardName>
	<HiFi>
		<Speaker>
			<PlaybackPCM>hw:$TARGET_CARD,5</PlaybackPCM>
			<DSPLatency>0</DSPLatency>
		</Speaker>
		<Headphone>
			<PlaybackPCM>hw:$TARGET_CARD,0</PlaybackPCM>
			<JackDev>sof-rt5682 Headset Jack</JackDev>
			<JackSwitch>2</JackSwitch>
			<DSPLatency>0</DSPLatency>
		</Headphone>
		<InternalMic>
			<CapturePCM>hw:$TARGET_CARD,1</CapturePCM>
			<CaptureChannelMap>
				<FL>0</FL>
				<FR>1</FR>
			</CaptureChannelMap>
			<IntrinsicSensitivity>-2600</IntrinsicSensitivity>
			<DSPLatency>0</DSPLatency>
		</InternalMic>
		<Mic>
			<CapturePCM>hw:$TARGET_CARD,0</CapturePCM>
			<JackDev>sof-rt5682 Headset Jack</JackDev>
			<DSPLatency>0</DSPLatency>
		</Mic>
EOF
    if [ "$with_hdmi" = "1" ]; then
      cat <<EOF
		<HDMI1>
			<PlaybackPCM>hw:$TARGET_CARD,2</PlaybackPCM>
			<JackDev>sof-rt5682 HDMI/DP,pcm=2</JackDev>
			<PlaybackChannels>2</PlaybackChannels>
		</HDMI1>
		<HDMI2>
			<PlaybackPCM>hw:$TARGET_CARD,3</PlaybackPCM>
			<JackDev>sof-rt5682 HDMI/DP,pcm=3</JackDev>
			<PlaybackChannels>2</PlaybackChannels>
		</HDMI2>
		<HDMI3>
			<PlaybackPCM>hw:$TARGET_CARD,4</PlaybackPCM>
			<JackDev>sof-rt5682 HDMI/DP,pcm=4</JackDev>
			<PlaybackChannels>2</PlaybackChannels>
		</HDMI3>
EOF
    fi
    printf '\t</HiFi>\n</audio_config>\n'
  } > "$d/audio_config.xml"

  {
    cat <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<mixer enum_mixer_numeric_fallback="true">
	<!-- Kled RT5682 (I2C, no prefix) + MAX98357A boot init sequence -->
	<ctl name="Spk Switch" value="0" />
	<ctl name="Headphone Jack Switch" value="0" />
	<ctl name="Headset Mic Switch" value="0" />
	<ctl name="DAC L Mux" value="IF1" />
	<ctl name="DAC R Mux" value="IF1" />
	<ctl name="DAC1 MIXL DAC1 Switch" value="1" />
	<ctl name="DAC1 MIXR DAC1 Switch" value="1" />
	<ctl name="Stereo1 DAC MIXL DAC L1 Switch" value="1" />
	<ctl name="Stereo1 DAC MIXR DAC R1 Switch" value="1" />
	<ctl name="DAC1 Playback Volume" value="87 87" />
	<ctl name="HPOL Playback Switch" value="1" />
	<ctl name="HPOR Playback Switch" value="1" />
	<ctl name="CBJ Boost Volume" value="3" />
	<ctl name="IF1 01 ADC Swap Mux" value="L/L" />
	<ctl name="Stereo1 ADC L Mux" value="ADC1 L" />
	<ctl name="Stereo1 ADC R Mux" value="ADC1 R" />
	<ctl name="Stereo1 ADC L1 Mux" value="ADC" />
	<ctl name="Stereo1 ADC R1 Mux" value="ADC" />
	<ctl name="Stereo1 ADC MIXL ADC2 Switch" value="0" />
	<ctl name="Stereo1 ADC MIXR ADC2 Switch" value="0" />
	<ctl name="STO1 ADC Capture Volume" value="47 47" />
	<ctl name="STO1 ADC Capture Switch" value="0 0" />

	<path name="Speaker">
		<ctl name="Spk Switch" value="1" />
	</path>
	<path name="Headphone">
		<ctl name="HPOL Playback Switch" value="1" />
		<ctl name="HPOR Playback Switch" value="1" />
		<ctl name="Headphone Jack Switch" value="1" />
	</path>
	<path name="InternalMic" />
	<path name="Mic">
		<ctl name="Stereo1 ADC MIXL ADC1 Switch" value="1" />
		<ctl name="Stereo1 ADC MIXR ADC1 Switch" value="1" />
		<ctl name="STO1 ADC Capture Switch" value="1 1" />
		<ctl name="Headset Mic Switch" value="1" />
	</path>
EOF
    if [ "$with_hdmi" = "1" ]; then
      printf '\t<path name="HDMI1" />\n\t<path name="HDMI2" />\n\t<path name="HDMI3" />\n'
    fi
    printf '</mixer>\n'
  } > "$d/mixer_paths.xml"

  cp "$VOL_CURVES" "$d/"
}

gen_hda_generic() {
  local name=$1 jp=$2
  local d="$OUT/etc/audio/$name"
  mkdir -p "$d"
  cat > "$d/audio_config.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<audio_config>
	<SoundCardName>hw:$TARGET_CARD</SoundCardName>
	<HiFi>
		<Headphone>
			<PlaybackPCM>hw:$TARGET_CARD,0</PlaybackPCM>
			<JackDev>$jp Headphone</JackDev>
			<JackSwitch>2</JackSwitch>
			<DSPLatency>0</DSPLatency>
		</Headphone>
		<InternalMic>
			<CapturePCM>hw:$TARGET_CARD,0</CapturePCM>
			<CaptureChannelMap>
				<FL>0</FL>
				<FR>1</FR>
			</CaptureChannelMap>
			<IntrinsicSensitivity>-2600</IntrinsicSensitivity>
			<DSPLatency>0</DSPLatency>
		</InternalMic>
		<Mic>
			<CapturePCM>hw:$TARGET_CARD,0</CapturePCM>
			<JackDev>$jp Mic</JackDev>
			<DSPLatency>0</DSPLatency>
		</Mic>
		<Speaker>
			<PlaybackPCM>hw:$TARGET_CARD,0</PlaybackPCM>
			<DSPLatency>0</DSPLatency>
		</Speaker>
	</HiFi>
</audio_config>
EOF
  cat > "$d/mixer_paths.xml" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<mixer enum_mixer_numeric_fallback="true">
	<path name="Headphone" />
	<path name="InternalMic" />
	<path name="Mic" />
	<path name="Speaker" />
</mixer>
EOF
  cp "$VOL_CURVES" "$d/"
}

gen_kled_rt5682 "sofrt5682" 0
gen_kled_rt5682 "sofrt5682_hdmi" 1
gen_hda_generic "Intel" "HDA Intel"
gen_hda_generic "PCH" "HDA Intel PCH"

log "[3/3] 生成启动声卡探测脚本 get_variant_audio..."
cat > "$OUT/bin/get_variant_audio" <<'EOF'
#!/vendor/bin/sh
# Kled ALOS audio card probe: 识别真机 Kled (sofrt5682) 或 QEMU/通用 HDA (Intel/PCH)

i=0
while [ $i -lt 150 ]; do
    for d in /sys/class/sound/card[0-9]*; do
        [ -f "$d/id" ] || continue
        n=${d##*card}
        id=$(cat "$d/id" 2>/dev/null)
        drv=$(sed -n 's/^DRIVER=//p' "$d/device/uevent" 2>/dev/null)
        picked=""

        case "$id:$drv" in
            sofrt5682:*|*:sof_rt5682|*:cml_rt5682_def)
                picked="sofrt5682"
                if [ -e "/sys/class/sound/pcmC${n}D2p" ]; then
                    picked="sofrt5682_hdmi"
                fi
                ;;
            Intel:*|PCH:*)
                picked="$id"
                /vendor/bin/kled-mixer "$n"
                ;;
        esac

        if [ -n "$picked" ] && [ -f "/vendor/etc/audio/$picked/audio_config.xml" ]; then
            setprop vendor.audio.kled.index "$n"
            setprop vendor.audio.kled.card "$picked"
            exit 0
        fi
    done
    sleep 0.1
    i=$((i + 1))
done
exit 1
EOF
chmod 0755 "$OUT/bin/get_variant_audio" "$OUT/bin/kled-mixer"
log "Step 6 完成 -> $OUT"
