#!/bin/sh
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Lattice Semiconductor Corporation
#
# Configure the RP1 CFE pipeline for the dual-IMX258 CSI-2 virtual-channel
# aggregator, stream both virtual channels with no processing (v4l2-ctl into
# /dev/null) and report the frame rate seen at the receiver.
#
# The rate comes from the kernel's v4l2_dqbuf tracepoint, which logs the
# sequence number and timestamp of every buffer the CFE hands to user space:
#   link fps      - sequence numbers advanced per second. rp1-cfe counts every
#                   start of frame, so this includes frames that found no buffer.
#   delivered fps - buffers dequeued per second.
#   dropped       - sequence gaps (frames that arrived without a free buffer).
# A private tracing instance is used, so the global trace buffer is untouched.
#
# Run as root. The camera resolution is optional and defaults to 1920x1080; the
# frame rate is optional and must be one the sensor offers at that resolution
# (see below). MEASURE_SECONDS sets the measurement length (default 10 s) and
# EXPOSURE_US the exposure time in microseconds (default 14286), e.g.:
#   sudo ./configure_pipeline_measure_fps.sh [width] [height] [fps]
#   sudo MEASURE_SECONDS=20 ./configure_pipeline_measure_fps.sh 3840 2160
#   sudo ./configure_pipeline_measure_fps.sh 1280 720 60
#   sudo EXPOSURE_US=7000 ./configure_pipeline_measure_fps.sh 720 480 30
#
# POSIX sh compatible: no 'pipefail' (bashism). Pipelines here are used only for
# discovery and are guarded by the '[ -n ... ] || die' checks below.
set -eu

# ---- Stream parameters (edit as needed) ----
# Both sensors run the same mode. With 4 lanes the sensor driver offers:
#   749.25 Mbps/lane (link-frequencies 374625000): 1920x1080@30,
#     1280x720@60/30, 720x480@60/30
#   1498.5 Mbps/lane (link-frequencies 749250000): additionally
#     3840x2160@30 and 1920x1080@60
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
PIXFMT=pRAA                # packed RAW10 as received: no unpacking in the CFE
# Exposure time in microseconds; the default is 800 lines on 4 lanes at
# 749.25 Mbps/lane. Converted to lines per sensor in step 7.
EXPOSURE_US=${EXPOSURE_US:-14286}
case "$EXPOSURE_US" in
    ''|*[!0-9]*|0)
        echo "ERROR: EXPOSURE_US must be a positive whole number of microseconds, got '$EXPOSURE_US'" >&2
        exit 2 ;;
esac
GAIN=384
MEASURE_SECONDS=${MEASURE_SECONDS:-10}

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

case "$MEASURE_SECONDS" in
    ''|*[!0-9]*|0) die "MEASURE_SECONDS must be a positive whole number of seconds" ;;
esac

# Fail before touching any module if the tracepoint is not available.
TRACEFS=/sys/kernel/tracing
[ -d "$TRACEFS/instances" ] || TRACEFS=/sys/kernel/debug/tracing
[ -d "$TRACEFS/events/v4l2/v4l2_dqbuf" ] || \
    die "v4l2_dqbuf tracepoint not found under $TRACEFS (kernel built without tracing?)"
TRACE_INSTANCE=$TRACEFS/instances/lsc_measure_fps_$$

# Holds the trace copy and v4l2-ctl logs; created just before streaming.
WORK_DIR=""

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

remove_trace_instance() {
    [ -d "$TRACE_INSTANCE" ] || return 0
    echo 0 > "$TRACE_INSTANCE/events/v4l2/v4l2_dqbuf/enable" 2>/dev/null || true
    rmdir "$TRACE_INSTANCE" || echo "WARN: could not remove $TRACE_INSTANCE" >&2
}

# Stop the captures, drop the trace instance, unload only what we loaded, then
# hand the devices back to rp1-cfe. INT/TERM just exit and let the EXIT trap
# run cleanup exactly once.
cleanup() {
    for pid in ${PID_IN0:-} ${PID_IN1:-}; do
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    remove_trace_instance
    [ -z "$WORK_DIR" ] || rm -rf "$WORK_DIR"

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

VIDEO_DEV_IN0=$(media-ctl -d "$MEDIA_DEV" -e "$VIDEO_ENTITY_IN0")
VIDEO_DEV_IN1=$(media-ctl -d "$MEDIA_DEV" -e "$VIDEO_ENTITY_IN1")
[ -n "$VIDEO_DEV_IN0" ] || die "${VIDEO_ENTITY_IN0} video node not found"
[ -n "$VIDEO_DEV_IN1" ] || die "${VIDEO_ENTITY_IN1} video node not found"

log "Sensors" "$(printf '%s' "$SENSOR_ENTITIES" | tr '\n' ',')"
log "Video input 0" "$VIDEO_DEV_IN0"
log "Video input 1" "$VIDEO_DEV_IN1"

# The tracepoint identifies a video node by its device minor number.
video_minor() { cut -d: -f2 "/sys/class/video4linux/$(basename "$1")/dev"; }
MINOR_IN0=$(video_minor "$VIDEO_DEV_IN0")
MINOR_IN1=$(video_minor "$VIDEO_DEV_IN1")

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

# ---- 6. Configure both capture nodes ----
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

# ---- 8. Stream both virtual channels into /dev/null while tracing ----
#WORK_DIR=$(mktemp -d)
WORK_DIR="./tmp/"
mkdir -p "$WORK_DIR"
echo "Working directory: $WORK_DIR"
mkdir "$TRACE_INSTANCE"
echo 1 > "$TRACE_INSTANCE/events/v4l2/v4l2_dqbuf/enable"

# The CFE starts the aggregator only after both nodes are streaming, so both
# captures run concurrently. The frame count is only an upper bound; timeout
# ends the measurement. v4l2-ctl progress output goes to a log, shown on error.
#
# Input 1 starts STREAM_START_GAP seconds after input 0. rp1-cfe checks whether
# every node is streaming under a per-node lock only, so two STREAMONs issued
# at the same moment can both start the receiver and the sensors; the second
# start resets the D-PHY and reprograms the sensors mid-stream, and capture can
# then stall. Input 0 runs that much longer so both captures end together.
STREAM_START_GAP=1
echo "---- streaming ${WIDTH}x${HEIGHT}${FPS:+@${FPS}} ${PIXFMT} for ${MEASURE_SECONDS} s, no processing ----"
timeout "$((MEASURE_SECONDS + STREAM_START_GAP))" v4l2-ctl -d "$VIDEO_DEV_IN0" --stream-mmap \
    --stream-count=1000000 --stream-to=/dev/null > "$WORK_DIR/in0.log" 2>&1 &
PID_IN0=$!
sleep "$STREAM_START_GAP"
timeout "$MEASURE_SECONDS" v4l2-ctl -d "$VIDEO_DEV_IN1" --stream-mmap \
    --stream-count=1000000 --stream-to=/dev/null > "$WORK_DIR/in1.log" 2>&1 &
PID_IN1=$!

RC_IN0=0
RC_IN1=0
wait "$PID_IN0" || RC_IN0=$?
wait "$PID_IN1" || RC_IN1=$?
PID_IN0=
PID_IN1=

echo 0 > "$TRACE_INSTANCE/events/v4l2/v4l2_dqbuf/enable"
cp "$TRACE_INSTANCE/trace" "$WORK_DIR/dqbuf.trace"
remove_trace_instance

# timeout exits with 124 when it ends a capture that was still running, which
# is the normal end of a measurement.
check_capture() {
    case "$2" in
        0|124) return 0 ;;
    esac
    echo "WARN: $1 capture exited with status $2; last v4l2-ctl output:" >&2
    tail -n 5 "$3" >&2
}
check_capture "input 0" "$RC_IN0" "$WORK_DIR/in0.log"
check_capture "input 1" "$RC_IN1" "$WORK_DIR/in1.log"

# ---- 9. Frame rate per virtual channel ----
# Timestamps are in nanoseconds. The interval statistics show whether a low
# rate is a steady frame period (sensor/FPGA timing) or irregular gaps.
echo "---- frame rate at the receiver ----"
awk -v minor0="$MINOR_IN0" -v minor1="$MINOR_IN1" '
    function field(name,    start) {
        if (!match($0, name " = [0-9]+"))
            return ""
        start = RSTART + length(name) + 3
        return substr($0, start, RSTART + RLENGTH - start)
    }
    {
        m = field("minor")
        if (m != minor0 && m != minor1)
            next
        t = field("timestamp")
        s = field("sequence")
        if (m in count) {
            interval = (t - last_time[m]) / 1e6
            if (interval < min_interval[m]) min_interval[m] = interval
            if (interval > max_interval[m]) max_interval[m] = interval
        } else {
            first_seq[m] = s
            first_time[m] = t
            min_interval[m] = 1e12
            max_interval[m] = 0
        }
        count[m]++
        last_seq[m] = s
        last_time[m] = t
    }
    function report(label, m,    seconds, frames) {
        if (count[m] < 2) {
            printf "%-14s: fewer than 2 frames received\n", label
            return
        }
        seconds = (last_time[m] - first_time[m]) / 1e9
        frames = last_seq[m] - first_seq[m]
        printf "%-14s: link %.2f fps, delivered %.2f fps, dropped %d of %d over %.2f s\n",
            label, frames / seconds, (count[m] - 1) / seconds,
            frames + 1 - count[m], frames + 1, seconds
        printf "%-14s  frame interval min %.3f / avg %.3f / max %.3f ms\n",
            "", min_interval[m], seconds * 1000 / (count[m] - 1), max_interval[m]
    }
    END {
        report("VC0 (input 0)", minor0)
        report("VC1 (input 1)", minor1)
    }
' "$WORK_DIR/dqbuf.trace"
