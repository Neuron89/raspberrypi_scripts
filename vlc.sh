#!/bin/bash
# Launch VLC fullscreen with the USB camera feed.
# Intended to be run on login so the car baby monitor shows the camera
# immediately without any user interaction.

set -u

CAMERA_DEVICE="${CAMERA_DEVICE:-/dev/video0}"

# USB cameras can take a few seconds to enumerate after boot.
for _ in $(seq 1 30); do
    [ -e "$CAMERA_DEVICE" ] && break
    sleep 1
done

# Keep the screen awake (best-effort; ignore failures on minimal installs).
xset s off        2>/dev/null || true
xset -dpms        2>/dev/null || true
xset s noblank    2>/dev/null || true

exec cvlc \
    --fullscreen \
    --no-video-title-show \
    --no-osd \
    --video-on-top \
    --no-audio \
    "v4l2://$CAMERA_DEVICE"
