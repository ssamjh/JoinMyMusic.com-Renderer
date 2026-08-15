# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A Docker container that opens `https://joinmymusic.com/?display` in a rendered (not truly
headless) Chromium, captures the video + audio, and streams it to a local RTMP server via
ffmpeg. There is no application source code here — the entire project is a Dockerfile, a shell
entrypoint, and a compose file.

## Commands

```sh
docker compose up --build     # build and run
docker compose up -d --build  # run detached
docker compose down           # stop
bash -n entrypoint.sh         # syntax-check the entrypoint after editing it (no test suite exists)
```

`RTMP_URL` and other settings live directly in the `environment:` block of `docker-compose.yml`
— there is no `.env` file, by design. `RTMP_URL` must be reachable from inside the container's
default bridge network (a LAN/host IP), not `127.0.0.1`.

Note: there is no Docker daemon available in most agent sandboxes, so `docker compose up` cannot
actually be run/verified here — changes to `entrypoint.sh` should at least pass `bash -n`, and
logic changes should be reasoned through manually or tested with small standalone bash snippets.

## Architecture

Everything runs inside one container, orchestrated by `entrypoint.sh` (invoked via `tini` as
PID 1, so Chromium's zombie child processes get reaped and signals forward correctly). The
pipeline, in start order:

1. **Xvfb** — virtual X display at `${WIDTH}x${HEIGHT}` (default 1280x720), no GPU/monitor needed.
2. **PulseAudio** — a null sink (`virtual_speaker`) is created and set as the default sink/source,
   so Chromium's audio output can be captured as `virtual_speaker.monitor`.
3. **Chromium** — launched via `setsid` (not bare) specifically so it becomes the leader of its
   own process group. This matters: the idle watcher later sends `SIGSTOP`/`SIGCONT` to
   `-$CHROMIUM_PID` (negative PID = process group) to pause/resume *all* of Chromium's child
   processes (renderer, GPU, audio service) at once, not just the top PID. It runs in kiosk mode
   with `--use-gl=swiftshader` (software WebGL/Canvas rendering, since there's no real GPU for
   Chromium itself — VAAPI is only used for ffmpeg's encode step) and several
   `--disable-*backgrounding*` flags so the page's animation isn't throttled for being
   "occluded" in a virtual display.
4. **ffmpeg** — captures `x11grab` video + the pulse monitor audio and pushes FLV to `$RTMP_URL`.
   Started/stopped by `start_ffmpeg`/`stop_stream`/`start_stream`, not run once at the end of the
   script. Encoder choice is `libx264` (software) by default, or `h264_vaapi`
   (`/dev/dri/renderD128`) when `$ENCODER=vaapi` *and* `vaapi_usable()` confirms at startup
   (device exists + `vainfo` succeeds against it) that VAAPI actually works on this host —
   otherwise it logs a warning and silently uses libx264. This means the same image/compose file
   works unmodified on hosts with no GPU, hosts where `/dev/dri/renderD128` exists but isn't
   functional VAAPI, and hosts with a working Intel iGPU — `docker-compose.yml`'s device
   passthrough is commented out by default and is opt-in, not required.

   The x264 path uses capped-CRF (`-crf $X264_CRF` with `-maxrate`/`-bufsize` as a ceiling, not a
   hard `-b:v` target) since the RTMP target here is a local server relaying to HLS, which
   tolerates variable bitrate fine — unlike strict-ingest platforms. `-g`/`-keyint_min` are both
   set to `FPS * GOP_SECONDS`, which (combined with `-sc_threshold 0`, disabling adaptive
   scene-cut keyframes) makes that value the *exact* keyframe interval — this needs to stay
   matched to the downstream HLS server's segment length, or segments won't start cleanly on a
   keyframe.

   `-x264-params sliced-threads=${X264_SLICED_THREADS}` (default `0`) must stay *after*
   `-tune zerolatency`, which implicitly enables sliced threading — ffmpeg applies
   `x264-params` after the tune, so this is what overrides it. With sliced threading on, x264
   emits one slice NAL per thread per picture (a keyframe goes out as `SPS PPS IDR IDR`);
   that's legal H.264, but players that decode one slice NAL as one whole picture only render
   the first slice, which on a keyframe (no reference frame to inherit the rest from) shows as
   a grey flash once per GOP. Don't drop this flag, and don't reorder it before the tune.

### Idle detection (the part most likely to need changes)

The tail of `entrypoint.sh` is a single foreground loop that both watches for playback state and
runs ffmpeg — deliberately kept as one process/one shell scope rather than split into background
jobs, because bash subshells can't share the `CHROMIUM_PID`/`FFMPEG_PID`/`ACTIVE` variables that
the pause/resume logic depends on.

- It tails `$SSE_URL` (`https://joinmymusic.com/api/events`) directly with `curl`, independent of
  the browser's own connection to that same endpoint.
- It pattern-matches raw SSE lines for `"playing":` followed by `true`/`false` — this works
  because only the `event: metadata` payload contains a `playing` key; `listeners`/`history`/
  `skipvotes` events don't, so no event-type tracking is needed.
- `read -t 10` is used so the loop can periodically check elapsed idle time even when the SSE
  stream is silent for a while (no event ever repeats "still not playing" — the state is
  inferred from *time since the last `playing:false` transition*, not from repeated events).
- After `$IDLE_TIMEOUT` (default 300s) of continuous `playing:false`, `stop_stream` fires:
  ffmpeg is killed (ending the RTMP stream) and Chromium's process group gets `SIGSTOP` (freezes
  rendering at ~0 CPU without dropping its live SSE connection — the socket just sits idle in the
  kernel buffer). A `playing:true` event immediately reverses both via `start_stream`, with no
  page reload.
- Defaults to "keep streaming" whenever state is ambiguous (cold start before the first event,
  or the watcher's own SSE connection dropping) — it only ever goes idle on positive
  confirmation of sustained `playing:false`, reconnecting with a 3s backoff on connection loss.

### Distinguishing "read timeout" from "EOF/error" in the watcher loop

`read -t N`'s exit status is the mechanism that drives everything above: `0` means a line arrived
(inspect it), a status `<= 128` means EOF/error (the curl process died — reconnect), and `> 128`
means the 10s timeout elapsed with no data (fall through to the idle-time check). Any change to
this loop needs to preserve that three-way distinction.
