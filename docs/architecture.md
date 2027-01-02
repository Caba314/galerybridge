# Arquitectura GaleryBridge

## Componentes
- **iOS / iPadOS app:** SwiftUI, PhotoKit, almacenamiento local y `Background URLSession`.
- **Android app:** Kotlin, servicio receptor/emisor en primer plano, MediaStore y SQLite.
- **HarmonyOS NEXT app:** ArkTS / ArkUI, PhotoAccessHelper y cliente cifrado E2EE.
- **Discovery LAN:** Bonjour/mDNS con servicio `_galerybridge._tcp`.
- **Remoto:** Red privada Tailscale entre dispositivos o Relay cifrado de extremo a extremo (AES-256-GCM).
- **Integridad:** Verificación SHA-256 por archivo tras la recepción completa.
- **Transferencia:** HTTPS, carga por partes y reintentos exponenciales.

## Preferencia de ruta
1. Descubrir el dispositivo receptor por Bonjour/mDNS en la red Wi-Fi local (o Hotspot directo).
2. Probar conexión autenticada con TLS.
3. Si no responde en red local, probar la dirección privada remota de Tailscale o el Relay cifrado E2EE.
4. Si no hay conectividad disponible, mantener los archivos en cola y reanudar automáticamente al recuperar la red.

## Flujo de respaldo
`discovered -> queued -> transferring -> received -> hash_verified -> visible_in_media_store -> verified`

Los archivos originales solo se ofrecen para limpieza local una vez que el receptor confirma la recepción íntegra y la verificación SHA-256.

## Receptor en segundo plano
Tras el emparejamiento y primer desbloqueo después de reiniciar, Android ejecuta un servicio receptor en primer plano con notificación persistente. El dispositivo receptor debe permanecer encendido, con Wi-Fi y preferiblemente conectado a corriente.

## Multi-instancia y separación por dispositivo
- Cada dispositivo emparejado recibe su propio `deviceId` y carpeta dedicada en el receptor, evitando colisiones al respaldar múltiples emisores en un mismo dispositivo receptor.
- En Android es posible ejecutar instancias independientes (por ejemplo, perfil Personal + Perfil de Trabajo) configurando un **alias** (anunciado en TXT `alias` de mDNS y `/v1/health`) y un **puerto HTTPS preferido** (`8443` / `8444`, con respaldo secuencial `+1..+10`).

## Carpetas
- Destino principal: `Pictures/GaleryBridge/<Dispositivo>` (fuera de `DCIM/`, manteniendo cada dispositivo emisor organizado de forma independiente).
- Si Android API 29 (`MediaStore.Video`) rechaza insertar videos bajo `Pictures/`, se utiliza automáticamente el respaldo `Movies/GaleryBridge/<Dispositivo>`.

## Calidad original y Live Photos
- Por defecto iOS prioriza los originales de cámara sin editar (ProRAW `.dng`, `.photo`, `.video`) sobre renders editados (`.fullSizePhoto`), con opción configurable para preferir versiones editadas.
- Para Live Photos, se transfiere la foto original y su clip `.mov` compañero (`::pairedVideo`) de forma independiente. Un elemento no queda elegible para borrado manual hasta que todos sus recursos vinculados están verificados en el receptor.

## Límites iOS
iOS decide cuándo reanudar trabajos en segundo plano. `Background URLSession` permite transferencias HTTP(S) administradas por el sistema, pero el usuario no debe forzar el cierre de la app. La primera importación histórica puede requerir que la app permanezca abierta y conectada a corriente/Wi-Fi.
