#!/usr/bin/env bash
set -euo pipefail

# One-command setup for PixelVault E2EE Relay on Oracle Cloud Always Free (Ubuntu ARM/AMD)
# or any Ubuntu/Debian VPS (DigitalOcean, Hetzner, etc.).
#
# Usage (with free DuckDNS or custom domain — automatic Let's Encrypt HTTPS):
#   sudo bash scripts/setup-oracle-free.sh relay.tudominio.me
#
# Usage (with free Cloudflare Tunnel token — zero open ports required):
#   sudo bash scripts/setup-oracle-free.sh --cloudflare <CLOUDFLARE_TUNNEL_TOKEN>

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELAY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "Ejecuta este script con sudo: sudo bash $0 <dominio | --cloudflare TOKEN>"
  exit 1
fi

MODE="caddy"
DOMAIN=""
CF_TOKEN=""

if [ "${1:-}" = "--cloudflare" ]; then
  MODE="cloudflare"
  CF_TOKEN="${2:-}"
  if [ -z "$CF_TOKEN" ]; then
    echo "Falta el token: sudo bash $0 --cloudflare <CLOUDFLARE_TUNNEL_TOKEN>"
    exit 1
  fi
else
  DOMAIN="${1:-}"
  if [ -z "$DOMAIN" ]; then
    echo "Uso:"
    echo "  sudo bash $0 tu-relay.duckdns.org          (HTTPS Let's Encrypt gratis)"
    echo "  sudo bash $0 --cloudflare <TUNNEL_TOKEN>   (Cloudflare Tunnel gratis)"
    exit 1
  fi
fi

echo "==> 1/4 Instalando Docker..."
if ! command -v docker >/dev/null 2>&1; then
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg
  curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker

echo "==> 2/4 Generando configuración .env..."
cd "$RELAY_DIR"
AUTH_SECRET="${RELAY_AUTH_SECRET:-$(openssl rand -hex 24)}"

if [ "$MODE" = "caddy" ]; then
  cat > .env <<EOF
RELAY_DOMAIN=$DOMAIN
RELAY_AUTH_SECRET=$AUTH_SECRET
EOF

  echo "==> 3/4 Abriendo puertos 80 y 443 (Ubuntu / Oracle Cloud iptables)..."
  if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
    ufw allow 80/tcp || true
    ufw allow 443/tcp || true
  fi
  iptables -C INPUT -p tcp --dport 80 -j ACCEPT 2>/dev/null || iptables -I INPUT 6 -p tcp --dport 80 -j ACCEPT || true
  iptables -C INPUT -p tcp --dport 443 -j ACCEPT 2>/dev/null || iptables -I INPUT 6 -p tcp --dport 443 -j ACCEPT || true
  if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save || true
  fi

  echo "==> 4/4 Levantando PixelVault Relay + Caddy HTTPS..."
  docker compose up -d --build
  echo ""
  echo "============================================================"
  echo "LISTO! Tu PixelVault E2EE Relay está corriendo en:"
  echo "  URL del Relay:    https://$DOMAIN"
  echo "  Token del Relay:  $AUTH_SECRET"
  echo "============================================================"
  echo "Recuerda abrir puertos 80 y 443 en Security List de Oracle Cloud."
else
  cat > .env <<EOF
CLOUDFLARE_TUNNEL_TOKEN=$CF_TOKEN
RELAY_AUTH_SECRET=$AUTH_SECRET
EOF
  echo "==> 3/4 Saltando firewall (Cloudflare Tunnel no requiere puertos abiertos)..."
  echo "==> 4/4 Levantando PixelVault Relay + Cloudflare Tunnel..."
  docker compose -f docker-compose.free.yml up -d --build
  echo ""
  echo "============================================================"
  echo "LISTO! Tu PixelVault E2EE Relay está conectado a Cloudflare Tunnel."
  echo "  Token del Relay:  $AUTH_SECRET"
  echo "============================================================"
fi
