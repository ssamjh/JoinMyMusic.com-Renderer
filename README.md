# JoinMyMusic.com Renderer

Docker container that opens `https://joinmymusic.com/?display` in a headless-but-rendered
Chromium (Xvfb + SwiftShader software GL, so Canvas/WebGL visuals still work), captures the
1280x720 video and its audio output, and streams it to an RTMP server at 30fps via ffmpeg.

## How it works

- **Xvfb** provides a virtual 1280x720 X display (no GPU/monitor required).
- **PulseAudio** runs a null sink (`virtual_speaker`); Chromium's audio output is routed there.
- **Chromium** runs in kiosk mode against the target page, using bundled SwiftShader for
  software WebGL/Canvas rendering.
- **ffmpeg** captures the X display via `x11grab` and the PulseAudio monitor source, encodes
  with `libx264` (`veryfast` + `zerolatency`, capped at 30fps) or optionally VAAPI hardware
  encoding, and pushes an FLV stream to your RTMP URL.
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
| `VIDEO_BITRATE` | `2500k`                                  | Video bitrate (also used as maxrate)          |
| `VIDEO_BUFSIZE` | `5000k`                                  | x264 rate-control buffer size                 |
| `AUDIO_BITRATE` | `128k`                                   | AAC audio bitrate                             |
| `X264_PRESET`   | `veryfast`                               | libx264 preset (only used when `ENCODER=x264`)|
| `ENCODER`       | `vaapi`                                  | `vaapi` (hardware) or `x264` (software)       |
| `PAGE_LOAD_WAIT`| `6`                                      | Seconds to wait for the page to load/render   |
| `SSE_URL`       | `https://joinmymusic.com/api/events`     | SSE stream polled for playback state          |
| `IDLE_TIMEOUT`  | `300`                                    | Seconds of continuous "nothing playing" before pausing render + stream |

## Hardware-accelerated encoding (Intel HD Graphics)

`docker-compose.yml` passes through `/dev/dri/renderD128` and defaults `ENCODER=vaapi`, so
ffmpeg's video encode runs on the Intel GPU instead of the CPU.

The container's non-root user needs to be in the host's `render` group to access that device
node. Find the group's GID on the host:

```sh
stat -c '%g' /dev/dri/renderD128
```

...and put that number in the `group_add:` entry in `docker-compose.yml` (defaults to `109`,
the common Debian/Ubuntu GID, but check your host).

To fall back to software encoding instead, set `ENCODER: x264` in `docker-compose.yml`.

Note: Chromium's rendering always uses software SwiftShader regardless of `ENCODER` — VAAPI
only accelerates the ffmpeg video encode step.
