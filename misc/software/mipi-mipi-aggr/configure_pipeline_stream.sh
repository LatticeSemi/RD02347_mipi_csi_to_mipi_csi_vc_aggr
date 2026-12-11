#!/bin/sh
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Lattice Semiconductor Corporation
#
# Configure the RP1 CFE pipeline for the dual-IMX258 CSI-2 virtual-channel
# aggregator and render both virtual channels live with GStreamer, one window
# per channel. Stop with Ctrl-C; the kernel modules loaded by this run are
# unloaded afterwards.
#
# Run as root (sudo). The windows open on the desktop session of the invoking
# user, who must be logged in; starting the script over SSH works as well.
#
# Usage:
#   sudo ./configure_pipeline_stream.sh [width] [height] [fps]
#   sudo ./configure_pipeline_stream.sh 3840 2160
#   sudo ./configure_pipeline_stream.sh 1280 720 60
#   sudo EXPOSURE_US=7000 ./configure_pipeline_stream.sh 720 480 30
#
# The resolution defaults to 1920x1080. Without fps, the first mode the sensor
# driver lists for that size is used. Both sensors run the same mode. With 4
# lanes the sensor driver offers:
#   749.25 Mbps/lane (link-frequencies 374625000): 1920x1080@30,
#     1280x720@60/30, 720x480@60/30
#   1498.5 Mbps/lane (link-frequencies 749250000): additionally
#     3840x2160@30 and 1920x1080@60
#
# Environment overrides:
#   EXPOSURE_US     exposure time in microseconds (default 14286)
#   DISPLAY_WIDTH   window size (default 960x540), independent of the camera
#   DISPLAY_HEIGHT    resolution; keep the camera aspect ratio, otherwise
#                     black borders are added
#   VIDEO_SINK_IN0  GStreamer sink per virtual channel (default waylandsink),
#   VIDEO_SINK_IN1    e.g. VIDEO_SINK_IN1=fakesink to show only input 0;
#                     gtkwaylandsink always opens a 640x480 window
#
# What to expect:
#   - The image looks green, because no white balance is applied.
#   - The windows have no title bar and open on top of each other. On Wayfire,
#     hold Super and left-drag inside the video to move a window, or Super and
#     right-drag to resize it (labwc uses Alt instead of Super).
#   - The FPS overlay shows the rendering rate, which CPU processing keeps
#     below the sensor frame rate. Its dropped count covers only frames the
#     sink discarded, e.g. while the window is covered. Use
#     configure_pipeline_measure_fps.sh for the received frame rate.
#
# POSIX sh compatible: no 'pipefail' (bashism). Pipelines here are used only for
# discovery and are guarded by the '[ -n ... ] || die' checks below.
set -eu

# ---- Stream parameters (edit as needed) ----
[ "$#" -le 3 ] || {
    echo "Usage: $0 [width] [height] [fps]" >&2
    exit 2
}
WIDTH=${1:-1920}           # camera resolution (sensor mode)
HEIGHT=${2:-1080}
# Empty: keep the first mode the sensor driver lists for this size.
FPS=${3:-}
for value in "$WIDTH" "$HEIGHT" ${FPS:+"$FPS"}; do
    case "$value" in
        ''|*[!0-9]*)
            echo "ERROR: width, height and fps must be whole numbers, got '$value'" >&2
            exit 2 ;;
    esac
done
MBUS_CODE=SRGGB10_1X10     # media-bus code on sensor/aggregator/csi2 pads
# GStreamer has no packed RAW10 Bayer format, so the CFE unpacks RAW10 into
# 16-bit samples (RG16), which v4l2src exposes as rggb16le.
PIXFMT=RG16
GST_BAYER_FORMAT=rggb16le
# Exposure time in microseconds; the default is 800 lines on 4 lanes at
# 749.25 Mbps/lane. Converted to lines per sensor in step 7.
EXPOSURE_US=${EXPOSURE_US:-14286}
case "$EXPOSURE_US" in
    ''|*[!0-9]*|0)
        echo "ERROR: EXPOSURE_US must be a positive whole number of microseconds, got '$EXPOSURE_US'" >&2
        exit 2 ;;
esac
GAIN=384

# A channel can be hidden with fakesink but not removed: both capture nodes
# must stream (see step 3).
VIDEO_SINK_IN0=${VIDEO_SINK_IN0:-waylandsink}
VIDEO_SINK_IN1=${VIDEO_SINK_IN1:-waylandsink}

# Frames are scaled after capture, so the sensor still streams WIDTH x HEIGHT.
# waylandsink opens its window at the size of the video it receives, so this
# also sets the window size.
DISPLAY_WIDTH=${DISPLAY_WIDTH:-960}
DISPLAY_HEIGHT=${DISPLAY_HEIGHT:-540}

# ---- Pad layout (change only if `media-ctl -p` shows different pads) ----
# lsc-csi2-aggr: pads 0/1 = sinks for inputs 0/1; pad 2 / pad 4 = sources for
# inputs 0/1, linked to csi2 channels 0 and 2. Pad 3 is unused (csi2 channel 1
# is the metadata-only "embedded" node).
AGGR_SINK_PAD_IN0=0
AGGR_SINK_PAD_IN1=1
# csi2: channel N uses sink pad N and source pad N + 4.
CSI2_SINK_PAD_IN0=0
CSI2_SRC_PAD_IN0=4
CSI2_SINK_PAD_IN1=2
CSI2_SRC_PAD_IN1=6
VIDEO_ENTITY_IN0=rp1-cfe-csi2_ch0
VIDEO_ENTITY_IN1=rp1-cfe-csi2_ch2

SENSOR_NAME=lsc-imx258     # substring used to match the sensor entities
AGGR_NAME=lsc-csi2-aggr    # aggregator entity name
CFE_DRIVER=rp1-cfe         # media-device driver name

# ---- Kernel modules ----
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
BUILTIN_MODULES="v4l2-async v4l2-fwnode videobuf2-v4l2"
LOCAL_MODULES="lsc_i2c_mux/lsc_i2c_mux.ko imx258/lsc_imx258.ko lsc_csi2_aggr/lsc_csi2_aggr.ko"

log() { printf '%-14s: %s\n' "$1" "$2"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# Fail before touching any module if GStreamer cannot run the pipeline.
command -v gst-launch-1.0 >/dev/null || die "gst-launch-1.0 not found (install gstreamer1.0-tools)"
for element in bayer2rgb fpsdisplaysink timeoverlay videoconvertscale; do
    gst-inspect-1.0 "$element" >/dev/null 2>&1 || \
        die "GStreamer element '$element' not found (bayer2rgb/fpsdisplaysink: gstreamer1.0-plugins-bad, timeoverlay/videoconvertscale: gstreamer1.0-plugins-base)"
done

# sudo and SSH sessions drop XDG_RUNTIME_DIR / WAYLAND_DISPLAY, without which
# waylandsink cannot find the compositor. Point both at the desktop session of
# the invoking user (SUDO_USER under sudo) when they do not name a live socket.
use_desktop_wayland_session() {
    if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -S "${XDG_RUNTIME_DIR}/${WAYLAND_DISPLAY:-wayland-0}" ]; then
        return
    fi
    desktop_user=${SUDO_USER:-$(id -un)}
    runtime_dir=/run/user/$(id -u "$desktop_user")
    for socket in "$runtime_dir"/wayland-*; do
        [ -S "$socket" ] || continue
        export XDG_RUNTIME_DIR="$runtime_dir"
        export WAYLAND_DISPLAY="${socket##*/}"
        log "Wayland" "$socket"
        return
    done
    die "no Wayland socket in $runtime_dir; log in to the desktop as '$desktop_user'," \
        "or set VIDEO_SINK_IN0/VIDEO_SINK_IN1 to a non-Wayland sink (e.g. fakesink)"
}

case "$VIDEO_SINK_IN0 $VIDEO_SINK_IN1" in
    *waylandsink*) use_desktop_wayland_session ;;
esac

# Modules loaded by this run, newest first, so cleanup removes in reverse order.
LOADED_MODULES=""

module_loaded() { lsmod | grep -q "^$1[[:space:]]"; }

# rp1-cfe takes a module reference on every subdev bound into its v4l2_device
# and has no async unbind callback, so the aggregator and sensor modules can be
# removed only while rp1-cfe is unbound from its devices.
CFE_DRIVER_DIR=/sys/bus/platform/drivers/${CFE_DRIVER}

cfe_devices() {
    for dev in /sys/bus/platform/devices/*; do
        if grep -qs "$CFE_DRIVER" "$dev/of_node/compatible"; then
            basename "$dev"
        fi
    done
}

cfe_bound() { [ -e "$CFE_DRIVER_DIR/$1" ]; }

unbind_cfe() {
    for dev in $CFE_DEVICES; do
        if cfe_bound "$dev"; then
            echo "$dev" > "$CFE_DRIVER_DIR/unbind" || return 1
            log "$CFE_DRIVER" "$dev unbound"
        fi
    done
}

bind_cfe() {
    for dev in $CFE_DEVICES; do
        if ! cfe_bound "$dev"; then
            echo "$dev" > "$CFE_DRIVER_DIR/bind" || return 1
            log "$CFE_DRIVER" "$dev bound"
        fi
    done
}

CFE_DEVICES=$(cfe_devices)
[ -n "$CFE_DEVICES" ] || die "no ${CFE_DRIVER} device found (is the rp1_cfe module loaded?)"

# Unload only what we loaded, then hand the devices back to rp1-cfe. Ctrl-C is
# the normal way to stop streaming, so INT/TERM just exit and let the EXIT trap
# run cleanup exactly once.
cleanup() {
    if ! unbind_cfe; then
        echo "WARN: ${CFE_DRIVER} unbind failed, leaving modules loaded" >&2
        return
    fi
    for mod in $LOADED_MODULES; do
        if rmmod "$mod"; then
            log "rmmod" "$mod unloaded"
        else
            echo "WARN: rmmod $mod failed" >&2
        fi
    done
    bind_cfe || echo "WARN: ${CFE_DRIVER} bind failed" >&2
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---- 0. Load required kernel modules ----
for mod in $BUILTIN_MODULES; do
    name=$(echo "$mod" | tr '-' '_')
    if module_loaded "$name"; then
        log "modprobe" "$mod already loaded"
    else
        modprobe "$mod" || die "modprobe $mod failed"
        LOADED_MODULES="$name $LOADED_MODULES"
        log "modprobe" "$mod loaded"
    fi
done

unbind_cfe || die "${CFE_DRIVER} unbind failed (is a capture application still running?)"

# Remove leftovers newest first: the aggregator and sensors before the I2C mux
# whose adapters the sensors sit on.
RELOAD_ORDER=""
for ko in $LOCAL_MODULES; do
    RELOAD_ORDER="$(basename "$ko" .ko) $RELOAD_ORDER"
done

for name in $RELOAD_ORDER; do
    if module_loaded "$name"; then
        log "insmod" "$name already loaded. Re-loading the module..."
        rmmod "$name" || die "rmmod $name failed"
    fi
done

for ko in $LOCAL_MODULES; do
    name=$(basename "$ko" .ko)
    insmod "$SCRIPT_DIR/$ko" || die "insmod $ko failed"
    LOADED_MODULES="$name $LOADED_MODULES"
    log "insmod" "$name loaded"
done

bind_cfe || die "${CFE_DRIVER} bind failed"
# Wait for udev to create the media and video nodes of the rebound CFE.
udevadm settle

# ---- 1. Find the CFE media device ----
MEDIA_DEV=
for m in /dev/media*; do
    [ -e "$m" ] || continue
    if media-ctl -d "$m" -p 2>/dev/null | grep -q "driver.*${CFE_DRIVER}"; then
        MEDIA_DEV=$m
        break
    fi
done
[ -n "$MEDIA_DEV" ] || die "no '${CFE_DRIVER}' media device found"
log "Media device" "$MEDIA_DEV"

# ---- 2. Resolve entity names + device nodes ----
SENSOR_ENTITIES=$(media-ctl -d "$MEDIA_DEV" -p | grep -oE "${SENSOR_NAME} [0-9]+-[0-9a-f]+" | sort -u)
SENSOR_COUNT=$(printf '%s\n' "$SENSOR_ENTITIES" | grep -c . || true)
[ "$SENSOR_COUNT" -eq 2 ] || die "expected 2 '${SENSOR_NAME}' entities, found ${SENSOR_COUNT}"

AGGR_SUBDEV=$(media-ctl -d "$MEDIA_DEV" -e "$AGGR_NAME")
CSI2_SUBDEV=$(media-ctl -d "$MEDIA_DEV" -e "csi2")
VIDEO_DEV_IN0=$(media-ctl -d "$MEDIA_DEV" -e "$VIDEO_ENTITY_IN0")
VIDEO_DEV_IN1=$(media-ctl -d "$MEDIA_DEV" -e "$VIDEO_ENTITY_IN1")

[ -n "$AGGR_SUBDEV" ]   || die "${AGGR_NAME} subdev node not found"
[ -n "$CSI2_SUBDEV" ]   || die "csi2 subdev node not found"
[ -n "$VIDEO_DEV_IN0" ] || die "${VIDEO_ENTITY_IN0} video node not found"
[ -n "$VIDEO_DEV_IN1" ] || die "${VIDEO_ENTITY_IN1} video node not found"

log "Sensors" "$(printf '%s' "$SENSOR_ENTITIES" | tr '\n' ',')"
log "Aggr subdev"   "$AGGR_SUBDEV"
log "CSI2 subdev"   "$CSI2_SUBDEV"
log "Video input 0" "$VIDEO_DEV_IN0"
log "Video input 1" "$VIDEO_DEV_IN1"

# Numeric entity IDs (avoids quoting names in the link strings below)
entity_id() {
    media-ctl -d "$MEDIA_DEV" -p | \
        sed -n "s/^- entity \([0-9][0-9]*\): $1 (.*/\1/p" | head -n1
}

CSI2_ID=$(entity_id csi2)
VIDEO_ID_IN0=$(entity_id "$VIDEO_ENTITY_IN0")
VIDEO_ID_IN1=$(entity_id "$VIDEO_ENTITY_IN1")
[ -n "$CSI2_ID" ]      || die "csi2 entity id not found"
[ -n "$VIDEO_ID_IN0" ] || die "${VIDEO_ENTITY_IN0} entity id not found"
[ -n "$VIDEO_ID_IN1" ] || die "${VIDEO_ENTITY_IN1} entity id not found"

# ---- 3. Start from a clean topology ----
# The CFE starts the source only when every enabled capture node streams, so
# no link left enabled by an earlier session (e.g. to the PiSP front end) may
# remain. Immutable links (sensor -> aggregator -> csi2) are not affected.
media-ctl -d "$MEDIA_DEV" -r

# ---- 4. Matching formats along both chains (must all agree) ----
FMT="fmt:${MBUS_CODE}/${WIDTH}x${HEIGHT} field:none"
# Only the sensors have a frame interval; the aggregator and csi2 have none.
SENSOR_FMT="fmt:${MBUS_CODE}/${WIDTH}x${HEIGHT}${FPS:+@1/${FPS}} field:none"
while IFS= read -r sensor; do
    media-ctl -d "$MEDIA_DEV" --set-v4l2 "'${sensor}':0 [${SENSOR_FMT}]"
    # The sensor driver snaps to its nearest mode, so an unsupported size would
    # otherwise only show up as a link validation failure at stream start.
    sensor_fmt=$(media-ctl -d "$MEDIA_DEV" --get-v4l2 "'${sensor}':0")
    echo "$sensor_fmt" | grep -qE "/${WIDTH}x${HEIGHT}[ @]" || \
        die "'${sensor}' has no ${WIDTH}x${HEIGHT} mode; it selected:${sensor_fmt}"
    # The driver also snaps to the closest frame rate available at this size.
    [ -z "$FPS" ] || echo "$sensor_fmt" | grep -q "@1/${FPS} " || \
        die "'${sensor}' has no ${FPS} fps mode at ${WIDTH}x${HEIGHT}; it selected:${sensor_fmt}"
done <<EOF
$SENSOR_ENTITIES
EOF
media-ctl -d "$MEDIA_DEV" --set-v4l2 "'${AGGR_NAME}':${AGGR_SINK_PAD_IN0} [${FMT}]"
media-ctl -d "$MEDIA_DEV" --set-v4l2 "'${AGGR_NAME}':${AGGR_SINK_PAD_IN1} [${FMT}]"
media-ctl -d "$MEDIA_DEV" --set-v4l2 "'csi2':${CSI2_SINK_PAD_IN0} [${FMT}]"
media-ctl -d "$MEDIA_DEV" --set-v4l2 "'csi2':${CSI2_SRC_PAD_IN0} [${FMT}]"
media-ctl -d "$MEDIA_DEV" --set-v4l2 "'csi2':${CSI2_SINK_PAD_IN1} [${FMT}]"
media-ctl -d "$MEDIA_DEV" --set-v4l2 "'csi2':${CSI2_SRC_PAD_IN1} [${FMT}]"

# ---- 5. Enable csi2 channel 0 -> csi2_ch0 and channel 2 -> csi2_ch2 ----
media-ctl -d "$MEDIA_DEV" -l "${CSI2_ID}:${CSI2_SRC_PAD_IN0}->${VIDEO_ID_IN0}:0[1]"
media-ctl -d "$MEDIA_DEV" -l "${CSI2_ID}:${CSI2_SRC_PAD_IN1}->${VIDEO_ID_IN1}:0[1]"

# ---- 6. Configure both capture nodes for 16-bit unpacked output ----
# The CFE silently falls back to a default format for an unknown fourcc, so
# read the format back instead of trusting --set-fmt-video.
for dev in "$VIDEO_DEV_IN0" "$VIDEO_DEV_IN1"; do
    v4l2-ctl -d "$dev" --set-fmt-video=width=${WIDTH},height=${HEIGHT},pixelformat=${PIXFMT}
    v4l2-ctl -d "$dev" --get-fmt-video | grep -q "'${PIXFMT}'" || \
        die "$dev did not accept pixel format ${PIXFMT}: $(v4l2-ctl -d "$dev" --get-fmt-video | grep 'Pixel Format')"
done

# ---- 7. Apply sensor controls to both sensors ----
# The exposure control counts lines, and a line lasts (width + horizontal
# blanking) / pixel rate. Both depend on the lane count and link frequency
# (a 2-lane line lasts twice as long as a 4-lane line at the same lane rate),
# so EXPOSURE_US is converted per sensor from the values its driver reports.
# Prints the line count, clamped to the exposure control's current range,
# whose maximum follows the frame length of the selected mode.
exposure_lines() {
    ctrls=$(v4l2-ctl -d "$1" --get-ctrl pixel_rate,horizontal_blanking) || return 1
    range=$(v4l2-ctl -d "$1" --list-ctrls | grep -E '^[[:space:]]*exposure ') || return 1
    printf '%s\n%s\n' "$ctrls" "$range" | awk -v us="$EXPOSURE_US" -v width="$WIDTH" '
        /^pixel_rate:/          { rate = $2 }
        /^horizontal_blanking:/ { hblank = $2 }
        / min=/ {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^min=/) min = substr($i, 5)
                if ($i ~ /^max=/) max = substr($i, 5)
            }
        }
        END {
            if (!rate || hblank == "" || max == "")
                exit 1
            lines = int(us * rate / (1e6 * (width + hblank)) + 0.5)
            if (lines < min + 0)
                lines = min + 0
            if (lines > max + 0) {
                printf "WARN: %d us is longer than the frame; exposure limited to %d lines\n", us, max > "/dev/stderr"
                lines = max + 0
            }
            print lines
        }'
}

while IFS= read -r sensor; do
    subdev=$(media-ctl -d "$MEDIA_DEV" -e "$sensor")
    lines=$(exposure_lines "$subdev") || \
        die "'${sensor}': cannot read pixel_rate, horizontal_blanking or the exposure range"
    log "Exposure" "'${sensor}': ${EXPOSURE_US} us = ${lines} lines"
    v4l2-ctl -d "$subdev" --set-ctrl exposure=${lines},analogue_gain=${GAIN} \
        || echo "WARN: setting exposure/gain on '${sensor}' failed (check --list-ctrls)"
done <<EOF
$SENSOR_ENTITIES
EOF

# ---- 8. Show topology + render both virtual channels ----
echo "---- pipeline ----"
media-ctl -d "$MEDIA_DEV" -p | grep -A6 -E "${SENSOR_NAME}|${AGGR_NAME}|csi2|${VIDEO_ENTITY_IN0}|${VIDEO_ENTITY_IN1}" || true

# One gst-launch process holds both branches so that both capture nodes start
# streaming together (see step 3). bayer2rgb demosaics on the CPU and applies
# no white balance.
CAPS="video/x-bayer,format=${GST_BAYER_FORMAT},width=${WIDTH},height=${HEIGHT}"
# videoconvertscale converts and scales to the display size in one pass; the
# overlays are drawn after scaling so their size does not depend on the camera mode.
DISPLAY_CAPS="video/x-raw,width=${DISPLAY_WIDTH},height=${DISPLAY_HEIGHT}"

# Bottom overlay: fpsdisplaysink puts rendered/dropped/current/average FPS on the
# bottom line, centred (its internal textoverlay keeps the default alignment).
# timeoverlay puts the channel name and pipeline running time top-left, one
# line higher (ypad) so the two texts do not overlap in a narrow window.
# fpsdisplaysink passes sync=false on to the wrapped sink.
TIME_OVERLAY="time-mode=running-time halignment=left valignment=top ypad=55 shaded-background=true"
FPS_SINK="fpsdisplaysink text-overlay=true sync=false"
MODE_LABEL="${WIDTH}x${HEIGHT}@${FPS}"

echo "---- streaming ${WIDTH}x${HEIGHT}${FPS:+@${FPS}}, displayed at ${DISPLAY_WIDTH}x${DISPLAY_HEIGHT} (Ctrl-C to stop) ----"
# TIME_OVERLAY and FPS_SINK are intentionally unquoted so each property becomes
# its own gst-launch argument.
# shellcheck disable=SC2086
gst-launch-1.0 \
    v4l2src device="$VIDEO_DEV_IN0" ! "$CAPS" ! queue ! bayer2rgb ! videoconvertscale ! "$DISPLAY_CAPS" ! \
        timeoverlay text="VC0: ${MODE_LABEL}  " font-desc="Sans 15" $TIME_OVERLAY ! $FPS_SINK video-sink="$VIDEO_SINK_IN0" \
    v4l2src device="$VIDEO_DEV_IN1" ! "$CAPS" ! queue ! bayer2rgb ! videoconvertscale ! "$DISPLAY_CAPS" ! \
        timeoverlay text="VC1: ${MODE_LABEL}  " font-desc="Sans 15" $TIME_OVERLAY ! $FPS_SINK video-sink="$VIDEO_SINK_IN1"
