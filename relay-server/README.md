# PixelVault E2EE Relay Server

Servidor Relay Zero-Knowledge escrito en Go para conectar emisores **iOS / Android** con receptores **Pixel** fuera de la red Wi-Fi local (4G/5G / CGNAT) sin instalar Tailscale ni abrir puertos en el módem.

- **Zero-Knowledge:** los archivos llegan cifrados con **AES-256-GCM** desde el teléfono emisor y solo el Pixel tiene la llave (`e2eeKey`).
- **0 bytes en disco:** streaming puro en memoria (`io.CopyBuffer`) sobre WebSocket + Yamux.
- **Compatible con iOS Background Transfers (`nsurlsessiond`):** expone endpoints HTTPS estándar `/r/{pixelId}/v1/...`.

## Prueba local
```bash
go test -v -race ./...
RELAY_AUTH_SECRET="dev-secret" go run ./cmd/pixelvault-relay
```

## Despliegue en producción (1 VPS con Docker)
1. Crea un archivo `.env`:
   ```bash
   RELAY_DOMAIN=relay.tudominio.me
   RELAY_AUTH_SECRET=$(openssl rand -hex 32)
   ```
2. Apunta el registro DNS `A` de `relay.tudominio.me` a la IP pública de tu VPS.
3. Levanta el servicio con HTTPS automático (Let's Encrypt vía Caddy):
   ```bash
   docker compose up -d --build
   ```
4. Verifica el estado:
   ```bash
   curl https://relay.tudominio.me/health
   ```
