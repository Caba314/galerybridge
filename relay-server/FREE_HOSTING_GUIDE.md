# Guía de Despliegue 100 % Gratis (\$0/mes) — PixelVault E2EE Relay

Todas las opciones aquí cuestan **\$0/mes** y mantienen cifrado **AES-256-GCM de extremo a extremo** (el servidor nunca ve tus fotos ni videos).

---

## Opción 1: Probar HOY en 30 segundos en tu Mac (sin cuentas ni tarjeta)

Usa tu Mac + Cloudflare Quick Tunnel gratuito:

```bash
cd relay-server
bash scripts/start-free-mac.sh
```

1. En unos segundos aparecerá una URL como `https://algo-aleatorio.trycloudflare.com`.
2. En el **Pixel** abre PixelVault → **Ajustes** → **Relay E2EE** → pega esa URL → **Guardar Relay E2EE**.
3. Escanea el código QR desde tu iPhone o Android y prueba respaldar con datos móviles (4G/5G).

> **Para dejarlo 24/7 con URL fija gratis en tu Mac mini:**
> Crea una cuenta gratis en Cloudflare Zero Trust → *Networks → Tunnels → Create a tunnel*, apunta `http://127.0.0.1:8080` a tu subdominio y ejecuta:
> ```bash
> bash scripts/install-mac-launchagent.sh <TU_CLOUDFLARE_TUNNEL_TOKEN>
> ```
> Usa solo ~10–15 MB de RAM y arranca automáticamente al prender la Mac.

---

## Opción 2: En la nube 24/7 GRATIS de por vida (sin usar tu Mac)

Combina **Oracle Cloud Always Free** (10 TB/mes gratis para siempre) + **DuckDNS** (subdominio gratis `mi-pixelvault.duckdns.org`, sin comprar dominio):

1. Crea una cuenta en **Oracle Cloud Free Tier** y lanza una instancia **Ubuntu** (Ampere A1 ARM o E2.1.Micro — ambas son *Always Free*).
2. En **Networking → Virtual Cloud Networks → Security Lists**, agrega reglas *Ingress* para puertos TCP `80` y `443` desde `0.0.0.0/0`.
3. En **duckdns.org** crea un subdominio gratis (ej. `mipixelvault.duckdns.org`) apuntando a la IP pública de tu instancia Oracle.
4. Copia la carpeta `relay-server/` a tu instancia y ejecuta **un solo comando**:
   ```bash
   sudo bash scripts/setup-oracle-free.sh mipixelvault.duckdns.org
   ```
5. El script instala Docker, abre el firewall interno de Ubuntu/Oracle, genera el certificado HTTPS automático de Let's Encrypt e imprime tu **URL** y **Token** listos para pegar en el Pixel.

---

## Opción 3: Primer año \$0 con tu GitHub Student Developer Pack

1. Activa tu **GitHub Student Developer Pack** con tu correo universitario.
2. Reclama tu dominio `.me` gratis (Namecheap) y tus **\$200 USD de crédito** en DigitalOcean (crea un Droplet Ubuntu de \$4–\$6/mes).
3. Apunta un registro DNS `A` de `relay.tudominio.me` a la IP del Droplet.
4. Ejecuta el mismo script automático en el Droplet:
   ```bash
   sudo bash scripts/setup-oracle-free.sh relay.tudominio.me
   ```

---

## Docker sin puertos abiertos (cualquier PC/Linux/Raspberry Pi)

Si tienes Docker en cualquier equipo y no quieres abrir puertos en tu router:

```bash
docker compose -f docker-compose.free.yml up -d --build
docker compose -f docker-compose.free.yml logs -f cloudflared
```
