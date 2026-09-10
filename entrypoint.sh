#!/bin/bash
set -euo pipefail

: "${RTMP_URL:?RTMP_URL environment variable must be set, e.g. rtmp://192.168.1.10:1935/live/stream}"

PAGE_URL="${PAGE_URL:-https://joinmymusic.com/?display}"
WIDTH="${WIDTH:-1280}"
HEIGHT="${HEIGHT:-720}"
FPS="${FPS:-30}"
VIDEO_BITRATE="${VIDEO_BITRATE:-2500k}"
VIDEO_BUFSIZE="${VIDEO_BUFSIZE:-5000k}"
AUDIO_BITRATE="${AUDIO_BITRATE:-128k}"
X264_PRESET="${X264_PRESET:-veryfast}"
X264_CRF="${X264_CRF:-28}"
X264_THREADS="${X264_THREADS:-0}"
X264_SLICED_THREADS="${X264_SLICED_THREADS:-0}"
GOP_SECONDS="${GOP_SECONDS:-4}"
ENCODER="${ENCODER:-x264}"
PAGE_LOAD_WAIT="${PAGE_LOAD_WAIT:-6}"
SSE_URL="${SSE_URL:-https://joinmymusic.com/api/events}"
IDLE_TIMEOUT="${IDLE_TIMEOUT:-300}"

# A Chromium segfault otherwise drops a core dump the size of its address
# space (an 18G sparse core.<pid> was once left in /home/renderer, filling the
# host disk via the container's writable layer). The host's core_pattern isn't
# ours to change, so refuse cores here instead -- this is inherited by Chromium
# and every other child of this script.
ulimit -c 0 || echo "[entrypoint] WARNING: could not disable core dumps" >&2

export DISPLAY=":99"
export XDG_RUNTIME_DIR="/tmp/runtime-renderer"
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"

XVFB_PID=""
PULSE_STARTED=0
CHROMIUM_PID=""
FFMPEG_PID=""

cleanup() {
  trap - TERM INT EXIT
  [[ -n "$FFMPEG_PID" ]] && kill -TERM "$FFMPEG_PID" 2>/dev/null || true
  [[ -n "$CHROMIUM_PID" ]] && kill -TERM -- "-$CHROMIUM_PID" 2>/dev/null || kill -TERM "$CHROMIUM_PID" 2>/dev/null || true
  if [[ "$PULSE_STARTED" == 1 ]]; then pulseaudio --kill 2>/dev/null || true; fi
  [[ -n "$XVFB_PID" ]] && kill -TERM "$XVFB_PID" 2>/dev/null || true
  wait 2>/dev/null || true
}
trap cleanup TERM INT EXIT

echo "[entrypoint] Starting Xvfb on ${DISPLAY} at ${WIDTH}x${HEIGHT}"
Xvfb "$DISPLAY" -screen 0 "${WIDTH}x${HEIGHT}x24" -nolisten tcp &
XVFB_PID=$!

for _ in $(seq 1 20); do
  xdpyinfo -display "$DISPLAY" >/dev/null 2>&1 && break
  sleep 0.5
done

echo "[entrypoint] Starting PulseAudio + virtual sink"
pulseaudio --daemonize=yes --exit-idle-time=-1 --disallow-module-loading=no --log-level=warn
PULSE_STARTED=1
sleep 1
pactl load-module module-null-sink sink_name=virtual_speaker sink_properties=device.description=VirtualSpeaker >/dev/null
pactl set-default-sink virtual_speaker
pactl set-default-source virtual_speaker.monitor

echo "[entrypoint] Launching Chromium -> ${PAGE_URL}"
# setsid makes chromium the leader of its own new process group, so
# SIGSTOP/SIGCONT/SIGTERM can later target -$CHROMIUM_PID and reach every
# child process it spawns (renderer, GPU, audio service), not just the one PID.
setsid chromium \
  --kiosk \
  --window-position=0,0 \
  --window-size="${WIDTH},${HEIGHT}" \
  --no-sandbox \
  --disable-setuid-sandbox \
  --disable-dev-shm-usage \
  --disable-gpu-sandbox \
  --use-gl=swiftshader \
  --enable-unsafe-swiftshader \
  --ignore-gpu-blocklist \
  --disable-infobars \
  --disable-session-crashed-bubble \
  --disable-features=TranslateUI,Translate,MediaRouter \
  --no-first-run \
  --no-default-browser-check \
  --disable-extensions \
  --disable-background-networking \
  --disable-background-timer-throttling \
  --disable-backgrounding-occluded-windows \
  --disable-renderer-backgrounding \
  --disable-sync \
  --autoplay-policy=no-user-gesture-required \
  --force-color-profile=srgb \
  --disable-breakpad \
  --disable-crash-reporter \
  --disable-domain-reliability \
  --disable-client-side-phishing-detection \
  --disable-component-update \
  --disable-back-forward-cache \
  --no-pings \
  --metrics-recording-only \
  --user-data-dir="${HOME}/.chromium-profile" \
  "${PAGE_URL}" \
  >/tmp/chromium.log 2>&1 &
CHROMIUM_PID=$!

echo "[entrypoint] Waiting ${PAGE_LOAD_WAIT}s for page load"
sleep "$PAGE_LOAD_WAIT"

if ! kill -0 "$CHROMIUM_PID" 2>/dev/null; then
  echo "[entrypoint] Chromium exited unexpectedly:" >&2
  cat /tmp/chromium.log >&2 || true
  exit 1
fi

VIDEO_ARGS=(-thread_queue_size 1024 -f x11grab -video_size "${WIDTH}x${HEIGHT}" -framerate "${FPS}" -draw_mouse 0 -i "${DISPLAY}")
AUDIO_ARGS=(-thread_queue_size 1024 -f pulse -i virtual_speaker.monitor)

vaapi_usable() {
  [[ -e /dev/dri/renderD128 ]] && vainfo --display drm --device /dev/dri/renderD128 >/dev/null 2>&1
}

if [[ "$ENCODER" == "vaapi" ]] && vaapi_usable; then
  echo "[entrypoint] Encoding with VAAPI hardware h264 (/dev/dri/renderD128)"
  ENCODE_ARGS=(-vaapi_device /dev/dri/renderD128 -vf "format=nv12,hwupload" -c:v h264_vaapi -b:v "${VIDEO_BITRATE}" -maxrate "${VIDEO_BITRATE}")
else
  if [[ "$ENCODER" == "vaapi" ]]; then
    echo "[entrypoint] ENCODER=vaapi requested but /dev/dri/renderD128 is missing or unusable -- falling back to libx264" >&2
  fi
  echo "[entrypoint] Encoding with libx264 (preset=${X264_PRESET}, crf=${X264_CRF}, capped at ${VIDEO_BITRATE})"
  # Capped-CRF instead of hard CBR: the encoder only spends bits (and RDO
  # effort) up to what each frame actually needs for that quality target,
  # with maxrate/bufsize as a hard ceiling so it never exceeds the link
  # budget. Downstream is an HLS relay, which doesn't care about strict CBR
  # the way some live-broadcast ingest specs do, so this is a free win here.
  #
  # sliced-threads=0 undoes what -tune zerolatency turns on implicitly. With
  # sliced threading, x264 splits every picture into one slice per thread, so
  # each keyframe goes out as SPS PPS IDR IDR... -- valid H.264, and ffmpeg/VLC
  # reassemble it fine, but players that treat one slice NAL as one whole
  # picture (AVPro in VRChat, over rtspt://) decode only the first slice and
  # render the rest of the frame grey. On P-frames the stale half carries over
  # from the reference frame and it's invisible; on an IDR there's no reference,
  # so it shows up as a grey flash once per GOP. x264-params is applied after
  # the tune, so this wins. Costs ~1 frame of latency (frame threading instead).
  ENCODE_ARGS=(-c:v libx264 -preset "${X264_PRESET}" -tune zerolatency -x264-params "sliced-threads=${X264_SLICED_THREADS}" -pix_fmt yuv420p -profile:v main -level 4.0 -crf "${X264_CRF}" -maxrate "${VIDEO_BITRATE}" -bufsize "${VIDEO_BUFSIZE}" -threads "${X264_THREADS}")
fi

start_ffmpeg() {
  # Keyframe interval = GOP_SECONDS: fewer, cheaper keyframes than a typical
  # 2s broadcast GOP compresses noticeably better, and since sc_threshold=0
  # disables scene-cut keyframes, this is also exactly the HLS segment
  # boundary interval on the relay side -- keep GOP_SECONDS matched to
  # whatever segment length the RTMP/HLS server is configured with so each
  # segment starts cleanly on a keyframe instead of the muxer padding it out
  # to the next one.
  local gop=$((FPS * GOP_SECONDS))
  ffmpeg -hide_banner -loglevel warning -y \
    "${VIDEO_ARGS[@]}" \
    "${AUDIO_ARGS[@]}" \
    "${ENCODE_ARGS[@]}" \
    -g "$gop" -keyint_min "$gop" -sc_threshold 0 -r "${FPS}" \
    -c:a aac -b:a "${AUDIO_BITRATE}" -ar 44100 -ac 2 \
    -f flv "${RTMP_URL}" &
  FFMPEG_PID=$!
}

# Pauses rendering (SIGSTOP freezes chromium + all its child processes with
# zero CPU use, without dropping its live SSE connection to the page) and
# ends the RTMP stream. Resumed instantly by start_stream when music returns.
stop_stream() {
  [[ "$ACTIVE" == 0 ]] && return
  echo "[watcher] Nothing playing for ${IDLE_TIMEOUT}s -- pausing render and stopping stream"
  if [[ -n "$FFMPEG_PID" ]]; then
    kill -TERM "$FFMPEG_PID" 2>/dev/null || true
    wait "$FFMPEG_PID" 2>/dev/null || true
    FFMPEG_PID=""
  fi
  kill -STOP -- "-$CHROMIUM_PID" 2>/dev/null || true
  ACTIVE=0
}

start_stream() {
  [[ "$ACTIVE" == 1 ]] && return
  echo "[watcher] Playback detected -- resuming render and stream"
  kill -CONT -- "-$CHROMIUM_PID" 2>/dev/null || true
  start_ffmpeg
  ACTIVE=1
}

connect_sse() {
  exec 3< <(curl -N -s --max-time 0 "$SSE_URL" 2>/dev/null)
}

echo "[entrypoint] Starting ffmpeg -> ${RTMP_URL}"
start_ffmpeg
ACTIVE=1

echo "[watcher] Watching ${SSE_URL} for playback state (idle timeout ${IDLE_TIMEOUT}s)"
is_playing=1
last_change_epoch=$(date +%s)
connect_sse

set +e
while true; do
  read -t 10 -r line <&3
  rc=$?

  if (( rc == 0 )); then
    if [[ "$line" == *'"playing":'*'true'* ]]; then
      is_playing=1
      last_change_epoch=$(date +%s)
      start_stream
    elif [[ "$line" == *'"playing":'*'false'* ]]; then
      if [[ "$is_playing" == 1 ]]; then
        is_playing=0
        last_change_epoch=$(date +%s)
      fi
    fi
  elif (( rc <= 128 )); then
    # EOF / connection error (not a read timeout) -- reconnect after a short delay.
    echo "[watcher] SSE connection lost, reconnecting in 3s" >&2
    exec 3<&- 2>/dev/null || true
    sleep 3
    connect_sse
    continue
  fi
  # rc > 128 means the 10s read timed out with no event -- fall through to the idle check below.

  if [[ "$is_playing" == 0 && "$ACTIVE" == 1 ]]; then
    now=$(date +%s)
    if (( now - last_change_epoch >= IDLE_TIMEOUT )); then
      stop_stream
    fi
  fi

  # If ffmpeg died on its own (e.g. RTMP server dropped the connection) while
  # we're supposed to be active, surface it instead of silently going dark.
  if [[ "$ACTIVE" == 1 && -n "$FFMPEG_PID" ]] && ! kill -0 "$FFMPEG_PID" 2>/dev/null; then
    echo "[entrypoint] ffmpeg exited unexpectedly" >&2
    exit 1
  fi
done
