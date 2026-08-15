# JoinMyMusic.com Renderer

Docker container that opens `https://joinmymusic.com/?display` in a headless-but-rendered
Chromium (Xvfb + SwiftShader software GL, so Canvas/WebGL visuals still work), captures the
video and its audio output, and streams it to a local RTMP server via ffmpeg.

## How it works

- **Xvfb** provides a virtual 1280x720 X display (no GPU/monitor required).
- **PulseAudio** runs a null sink (`virtual_speaker`); Chromium's audio output is routed there.
- **Chromium** runs in kiosk mode against the target page, using bundled SwiftShader for
  software WebGL/Canvas rendering.
- **ffmpeg** captures the X display via `x11grab` and the PulseAudio monitor source, encodes
  with `libx264` (capped-CRF quality target, `maxrate`/`bufsize` as a hard ceiling, `tune
  zerolatency`) or optionally VAAPI hardware encoding, and pushes an FLV stream to your RTMP URL.
- **tini** is PID 1, so signals are forwarded correctly and Chromium's zombie processes get
  reaped.
- A background watcher tails the site's own `/api/events` SSE stream directly (independent of
  the browser) and looks at each `event: metadata` payload's `"playing"` field. If it stays
  `false` continuously for `IDLE_TIMEOUT` seconds (default 300 = 5 minutes), it pauses Chromium
  (`SIGSTOP` on the whole process group — zero CPU, no page reload, the browser's own SSE
  connection just sits idle in the kernel socket buffer without dropping) and stops ffmpeg
  (ending the RTMP stream). As soon as a `"playing": true` event arrives, it immediately resumes
  both. A brand-new container still waits out the full idle timeout before going dark, and any
  ambiguity (SSE unreachable, no event seen yet) is treated as "keep streaming," never as "go
  idle."

`--disable-dev-shm-usage` is set on Chromium, so no `--shm-size` bump is needed for the
container.

## Run

Edit the `environment:` block in `docker-compose.yml` — at minimum set `RTMP_URL` to your local
RTMP server — then:

```sh
docker compose up --build
```

Add `-d` to run detached, and `docker compose down` to stop it.

The container uses the default Docker bridge network, so `RTMP_URL` needs to be an address
reachable from inside the container -- e.g. your host's LAN IP or another container's service
name -- not `127.0.0.1`/`localhost` (that would point at the container itself). The target is
always assumed to be a local server, not a public service like YouTube.

## Environment variables

All of these are set directly in the `environment:` block of `docker-compose.yml`.

| Variable        | Default                                 | Description                                  |
|-----------------|------------------------------------------|-----------------------------------------------|
| `RTMP_URL`      | `rtmp://192.168.1.10:1935/live/stream`   | Destination RTMP URL of your local server     |
| `PAGE_URL`      | `https://joinmymusic.com/?display`       | Page to open                                  |
| `WIDTH`         | `1280`                                   | Capture width                                 |
| `HEIGHT`        | `720`                                    | Capture height                                |
| `FPS`           | `30`                                     | Capture/encode framerate                      |
| `VIDEO_BITRATE` | `400k`                                   | Video maxrate ceiling (x264: paired with CRF; vaapi: target bitrate) |
| `VIDEO_BUFSIZE` | `800k`                                   | x264/vaapi rate-control buffer size           |
| `AUDIO_BITRATE` | `96k`                                    | AAC audio bitrate                             |
| `X264_PRESET`   | `veryfast`                               | libx264 preset (only used when `ENCODER=x264`)|
| `X264_CRF`      | `28`                                     | libx264 quality target (lower = better quality/more bits, higher = worse/fewer); ignored when `ENCODER=vaapi` |
| `X264_THREADS`  | `0`                                      | libx264 encoder thread count, `0` = auto; lower it (e.g. `2`) if it's contending with Chromium's rendering threads for CPU |
| `X264_SLICED_THREADS` | `0`                                | `0` = one slice per picture (compatible with strict decoders); `1` restores x264's sliced threading, which `-tune zerolatency` would enable on its own |
| `GOP_SECONDS`   | `4`                                      | Keyframe interval in seconds; match your RTMP/HLS server's segment length |
| `ENCODER`       | `x264`                                   | `x264` (software) or `vaapi` (hardware)       |
| `PAGE_LOAD_WAIT`| `6`                                      | Seconds to wait for the page to load/render   |
| `SSE_URL`       | `https://joinmymusic.com/api/events`     | SSE stream polled for playback state          |
| `IDLE_TIMEOUT`  | `300`                                    | Seconds of continuous "nothing playing" before pausing render + stream |

## Efficiency tuning

Since the RTMP target here just relays to HLS (not a strict-ingest platform like Twitch/
YouTube), a few things are tuned for that specifically:

- **Capped-CRF instead of hard CBR** — the x264 path uses `-crf` for quality-based rate control
  with `maxrate`/`bufsize` only as a ceiling, rather than forcing a constant bitrate. The encoder
  spends fewer bits (and less effort) on easy/low-motion frames instead of always filling the
  budget, which HLS repackaging doesn't care about the way strict live-broadcast ingest does.
  Lower `X264_CRF` for better quality at the cost of more bits/CPU; raise it for the opposite.
- **`GOP_SECONDS` (default 4)** sets the keyframe interval. Longer GOPs compress noticeably
  better than a typical 2s broadcast interval since keyframes are far more expensive than
  P-frames — but since `sc_threshold 0` means keyframes only ever land on this fixed interval,
  it also becomes the effective HLS segment boundary on the relay side. Set it to match your
  RTMP/HLS server's configured segment length so each segment starts cleanly on a keyframe
  instead of the muxer padding it out to the next one.
- **`X264_THREADS` (default `0` = auto)** — x264's own threads compete with Chromium's
  SwiftShader/compositor threads for CPU on the same host. If you're seeing contention on a
  small/shared machine, capping this (e.g. `2`) can help; leave it on auto otherwise.
- **`X264_SLICED_THREADS` (default `0`)** — leave this alone unless you know you want the old
  behaviour. `-tune zerolatency` implicitly turns on x264's sliced threading, which splits every
  picture into one slice per thread. That's valid H.264 and ffmpeg/VLC handle it, but a player
  that treats each slice NAL as a whole picture decodes only the first slice of each frame — on a
  keyframe there's no reference frame to fill in the rest, so it flashes grey once per GOP (seen
  in VRChat/AVPro over `rtspt://`). `0` forces one slice per picture, costing about one frame of
  encoder latency as x264 falls back to frame threading.
- **`X264_PRESET`** is the main quality-vs-CPU lever: `veryfast`/`superfast` use less CPU for a
  given bitrate/quality than `fast`/`medium`, at the cost of compression efficiency (needing more
  bits for the same quality). If CPU is the bottleneck, go faster; if bandwidth is, go slower.
- **VAAPI hardware encoding** (below) is the single biggest CPU win if the host actually has a
  working Intel iGPU — it takes video encoding off the CPU entirely.

## Hardware-accelerated encoding (Intel HD Graphics, optional)

By default the container needs no GPU at all -- `ENCODER: x264` (software) works on any host.

On a host with Intel HD Graphics, uncomment the `devices:`/`group_add:` block in
`docker-compose.yml` and set `ENCODER: vaapi` to offload ffmpeg's video encode to the GPU:

1. Find the host's `render` group GID:

   ```sh
   stat -c '%g' /dev/dri/renderD128
   ```

2. Put that number in the `group_add:` entry (the container's non-root user needs to be in that
   group to access the device node; `109` is a common default, but check your host).

`entrypoint.sh` verifies at startup that `/dev/dri/renderD128` exists *and* actually produces a
working VAAPI display (via `vainfo`) before using it -- if the device is missing, not passed
through, or the driver doesn't work on that hardware, it logs a warning and falls back to
`libx264` automatically rather than crashing. So it's safe to leave `ENCODER: vaapi` set even on
a host where VAAPI turns out not to work.

Note: Chromium's rendering always uses software SwiftShader regardless of `ENCODER` — VAAPI
only accelerates the ffmpeg video encode step.
