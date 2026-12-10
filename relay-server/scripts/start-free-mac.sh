#!/usr/bin/env bash
set -euo pipefail

# PixelVault E2EE Relay — Zero-Cost Local Launcher for macOS
# Runs the lightweight Go relay (~10 MB RAM) and exposes it over free HTTPS via Cloudflare Tunnel.
# - Without CLOUDFLARE_TUNNEL_TOKEN: opens an instant free https://*.trycloudflare.com URL (no account needed).
# - With CLOUDFLARE_TUNNEL_TOKEN in .env: binds to your permanent free Cloudflare Tunnel URL.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELAY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BIN_PATH="$RELAY_DIR/bin/pixelvault-relay"

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

if [ -f "$RELAY_DIR/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  source "$RELAY_DIR/.env"
  set +a
fi

PORT="${PORT:-8080}"
export PORT
export MAX_BODY_MB="${MAX_BODY_MB:-36}"
export MAX_TUNNELS="${MAX_TUNNELS:-2000}"
export MAX_STREAMS_PER_PIXEL="${MAX_STREAMS_PER_PIXEL:-8}"

# 1. Build native Go binary if missing or outdated
if [ ! -x "$BIN_PATH" ] || find "$RELAY_DIR/cmd" "$RELAY_DIR/internal" -name '*.go' -newer "$BIN_PATH" | grep -q .; then
  if ! command -v go >/dev/null 2>&1; then
    echo "Error: Go no está instalado. Instálalo con: brew install go"
    exit 1
  fi
  echo "==> Compilando pixelvault-relay..."
  mkdir -p "$RELAY_DIR/bin"
  (cd "$RELAY_DIR" && go build -o "$BIN_PATH" ./cmd/pixelvault-relay)
fi

# 2. Ensure cloudflared is installed
if ! command -v cloudflared >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    echo "==> Instalando cloudflared (gratis) con Homebrew..."
    brew install cloudflared
  else
    echo "Error: cloudflared no está instalado. Instálalo con: brew install cloudflared"
    exit 1
  fi
fi

# 3. Start Go Relay in background & clean up on exit
echo "==> Iniciando PixelVault E2EE Relay en http://127.0.0.1:$PORT ..."
"$BIN_PATH" &
RELAY_PID=$!

cleanup() {
  echo ""
  echo "==> Deteniendo PixelVault E2EE Relay..."
  kill "$RELAY_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

sleep 1
if ! kill -0 "$RELAY_PID" 2>/dev/null; then
  echo "Error: pixelvault-relay no pudo iniciar (¿puerto $PORT ocupado?)."
  exit 1
fi

# 4. Expose via Cloudflare Tunnel (free HTTPS)
if [ -n "${CLOUDFLARE_TUNNEL_TOKEN:-}" ]; then
  echo "==> Conectando Cloudflare Named Tunnel (URL fija)..."
  cloudflared tunnel --no-autoupdate run --token "$CLOUDFLARE_TUNNEL_TOKEN"
else
  echo "==> Abriendo túnel HTTPS gratuito (Quick Tunnel)..."
  echo "    Copia la URL https://....trycloudflare.com que aparecerá abajo"
  echo "    y pégala en PixelVault (Pixel -> Ajustes -> Relay E2EE)."
  echo ""
  cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:$PORT"
fi
