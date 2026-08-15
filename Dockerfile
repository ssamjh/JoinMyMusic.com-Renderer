FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive \
    DISPLAY=:99 \
    PAGE_URL="https://joinmymusic.com/?display" \
    WIDTH=1280 \
    HEIGHT=720 \
    FPS=30 \
    VIDEO_BITRATE=400k \
    VIDEO_BUFSIZE=800k \
    AUDIO_BITRATE=96k \
    X264_PRESET=veryfast \
    X264_CRF=28 \
    X264_THREADS=0 \
    X264_SLICED_THREADS=0 \
    GOP_SECONDS=4 \
    ENCODER=x264 \
    PAGE_LOAD_WAIT=6 \
    SSE_URL="https://joinmymusic.com/api/events" \
    IDLE_TIMEOUT=300

# chromium        - renders the page (ships its own SwiftShader for software WebGL/Canvas)
# xvfb            - virtual X display, no physical GPU/monitor needed
# x11-utils       - xdpyinfo, used to wait for Xvfb to be ready
# pulseaudio(-utils) - virtual audio sink so Chromium's output can be captured
# ffmpeg          - captures x11grab video + pulse audio and streams to RTMP
# va-driver-all/mesa-va-drivers/vainfo - optional VAAPI HW encode path (ENCODER=vaapi)
# tini            - PID 1 init: reaps zombies Chromium leaves behind, forwards signals
# curl            - tails the /api/events SSE stream to detect idle playback state
RUN apt-get update && apt-get install -y --no-install-recommends \
      chromium \
      xvfb \
      x11-utils \
      pulseaudio \
      pulseaudio-utils \
      ffmpeg \
      fonts-liberation \
      va-driver-all \
      mesa-va-drivers \
      vainfo \
      tini \
      curl \
      ca-certificates \
    && rm -rf /var/lib/apt/lists/*

RUN useradd -m -s /bin/bash renderer

# Xvfb (running as the non-root "renderer" user below) can't create this
# itself, and warns loudly on every start if it's missing.
RUN mkdir -p /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh && chown renderer:renderer /entrypoint.sh

USER renderer
WORKDIR /home/renderer

ENTRYPOINT ["/usr/bin/tini", "--", "/entrypoint.sh"]
