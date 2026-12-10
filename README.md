# PixelVault — starter técnico

Este paquete inicia el desarrollo de PixelVault. Contiene el contrato de transferencia y esqueletos nativos para iOS y Android. **No es todavía una app compilada ni lista para instalar.**

## Objetivo del MVP
1. iPhone concede acceso a toda la fototeca.
2. Se crea un inventario local de fotos, videos, ProRAW (`.dng`) y el clip `.mov` de Live Photos.
3. El iPhone descubre al Pixel (y sus instancias/perfiles por alias mDNS) en LAN; si no está disponible, intenta la ruta privada remota.
4. Envía cada archivo original con ID estable, tamaño, MIME, fecha y SHA-256.
5. Pixel valida, guarda por dispositivo en `Pictures/PixelVault/<Dispositivo>` (con respaldo en `Movies/PixelVault/<Dispositivo>` en API 29 si aplica) y registra el archivo en MediaStore.
6. Google Fotos respalda selectivamente la carpeta elegida mediante la opción de copia de seguridad de carpetas del dispositivo (y permite separar cuentas ejecutando otra instancia en Android Work Profile con alias y puerto propios).

## Decisión crítica: borrado seguro
La API pública de Google Fotos ya no permite consultar libremente toda la biblioteca ni confirmar el estado de respaldo de archivos que la app no creó. Desde 2025, la Library API se limita al contenido creado por la propia aplicación. Por ello, no existe una verificación fiable y soportada de que un archivo colocado en `Pictures/PixelVault/<Dispositivo>` ya terminó de subir por el respaldo nativo de Google Fotos.

**El MVP no borrará automáticamente originales del iPhone.** La recepción en el Pixel o la coincidencia SHA-256 local NO prueban que Google Fotos ya lo haya subido. Se implementará una bandeja “Pendiente de verificar en Google Fotos” y un borrado manual con confirmación explícita (esperando en Live Photos a que tanto la foto como su `.mov` estén confirmados en el Pixel). La eliminación automática solo se habilitará si se desarrolla y valida un mecanismo oficial de confirmación de nube, sin automatizar toques en la interfaz de Google Fotos.

## Seguridad
- Nunca expongas el receptor directamente a Internet.
- LAN: HTTPS con certificado/pinning y emparejamiento por código.
- Remoto: túnel privado (p. ej. Tailscale) o relay autenticado; no abrir puertos del router.
- Token de emparejamiento aleatorio por dispositivo (`deviceId` aislado), revocable y almacenado en Keychain/Android Keystore.
- No registrar tokens ni contenido de fotos en logs.
- Reanudar por fragmentos para videos grandes.

## Estructura
- `docs/architecture.md`: arquitectura y estados.
- `docs/protocol.md`: contrato HTTP.
- `ios/PixelVault/`: punto de partida SwiftUI/PhotoKit.
- `android/`: punto de partida Kotlin/Android.
