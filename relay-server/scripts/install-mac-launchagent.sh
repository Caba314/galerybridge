#!/usr/bin/env bash
set -euo pipefail

# Installs macOS LaunchAgents so PixelVault E2EE Relay (+ optional Cloudflare Named Tunnel)
# starts automatically on boot and stays alive 24/7 using ~10 MB RAM.
#
# Usage:
#   ./install-mac-launchagent.sh [CLOUDFLARE_TUNNEL_TOKEN] [RELAY_AUTH_SECRET]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELAY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALL_DIR="$HOME/.pixelvault-relay"
BIN_PATH="$INSTALL_DIR/pixelvault-relay"
LOG_DIR="$INSTALL_DIR/logs"
AGENTS_DIR="$HOME/Library/LaunchAgents"

CF_TOKEN="${1:-${CLOUDFLARE_TUNNEL_TOKEN:-}}"
AUTH_SECRET="${2:-${RELAY_AUTH_SECRET:-}}"
PORT="${PORT:-8080}"

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

if ! command -v go >/dev/null 2>&1; then
  echo "Error: Go no está instalado. Instálalo con: brew install go"
  exit 1
fi

mkdir -p "$INSTALL_DIR" "$LOG_DIR" "$AGENTS_DIR"

echo "==> Compilando binario nativo en $BIN_PATH ..."
(cd "$RELAY_DIR" && go build -o "$BIN_PATH" ./cmd/pixelvault-relay)
chmod +x "$BIN_PATH"

RELAY_PLIST="$AGENTS_DIR/com.pixelvault.relay.plist"
cat > "$RELAY_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.pixelvault.relay</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN_PATH</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PORT</key>
        <string>$PORT</string>
        <key>RELAY_AUTH_SECRET</key>
        <string>$AUTH_SECRET</string>
        <key>MAX_BODY_MB</key>
        <string>36</string>
        <key>MAX_TUNNELS</key>
        <string>2000</string>
        <key>MAX_STREAMS_PER_PIXEL</key>
        <string>8</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$LOG_DIR/relay.out.log</string>
    <key>StandardErrorPath</key>
    <string>$LOG_DIR/relay.err.log</string>
</dict>
</plist>
EOF

launchctl unload "$RELAY_PLIST" 2>/dev/null || true
launchctl load -w "$RELAY_PLIST"
echo "==> LaunchAgent com.pixelvault.relay instalado y activo en 127.0.0.1:$PORT"

if [ -n "$CF_TOKEN" ]; then
  if ! command -v cloudflared >/dev/null 2>&1; then
    if command -v brew >/dev/null 2>&1; then
      echo "==> Instalando cloudflared con Homebrew..."
      brew install cloudflared
    else
      echo "Error: cloudflared no encontrado. Instálalo con: brew install cloudflared"
      exit 1
    fi
  fi
  CF_BIN="$(command -v cloudflared)"
  CF_PLIST="$AGENTS_DIR/com.pixelvault.cloudflared.plist"
  cat > "$CF_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.pixelvault.cloudflared</string>
    <key>ProgramArguments</key>
    <array>
        <string>$CF_BIN</string>
        <string>tunnel</string>
        <string>--no-autoupdate</string>
        <string>run</string>
        <string>--token</string>
        <string>$CF_TOKEN</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$LOG_DIR/cloudflared.out.log</string>
    <key>StandardErrorPath</key>
    <string>$LOG_DIR/cloudflared.err.log</string>
</dict>
</plist>
EOF
  launchctl unload "$CF_PLIST" 2>/dev/null || true
  launchctl load -w "$CF_PLIST"
  echo "==> LaunchAgent com.pixelvault.cloudflared instalado y activo 24/7."
else
  echo ""
  echo "Nota: No pasaste CLOUDFLARE_TUNNEL_TOKEN, así que solo se activó el Relay local."
  echo "Para exponerlo con URL fija gratis 24/7, crea un túnel gratis en Cloudflare Zero Trust y ejecuta:"
  echo "  $0 <TU_CLOUDFLARE_TUNNEL_TOKEN>"
fi
