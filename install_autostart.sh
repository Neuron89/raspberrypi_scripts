#!/bin/bash
# Install the camera feed as a desktop autostart entry for the current user.
# Run this once; after the next reboot VLC will open the USB camera in
# fullscreen automatically.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LAUNCHER="$SCRIPT_DIR/vlc.sh"
AUTOSTART_DIR="$HOME/.config/autostart"
DESKTOP_FILE="$AUTOSTART_DIR/car-baby-monitor.desktop"

if [ ! -f "$LAUNCHER" ]; then
    echo "Error: $LAUNCHER not found" >&2
    exit 1
fi

chmod +x "$LAUNCHER"
mkdir -p "$AUTOSTART_DIR"

cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=Car Baby Monitor
Comment=Auto-launch the USB camera feed on login
Exec=$LAUNCHER
Terminal=false
X-GNOME-Autostart-enabled=true
EOF

echo "Installed autostart entry: $DESKTOP_FILE"
echo "Reboot to verify. To disable, delete that file."
