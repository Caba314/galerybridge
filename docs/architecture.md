# Arquitectura PixelVault

## Componentes
- iOS app: SwiftUI, PhotoKit, SQLite/Core Data, Background URLSession.
- Android app: Kotlin, servicio receptor, MediaStore, Room/SQLite.
- Discovery LAN: Bonjour/mDNS con servicio `_pixelvault._tcp`.
- Remote: Tailscale entre dispositivos; relay opcional solo para señalización si la red lo exige.
- Integridad: SHA-256 por archivo y verificación tras recepción.
- Transferencia: HTTPS, carga por partes y reintentos exponenciales.

## Preferencia de ruta
1. Descubrir el Pixel por Bonjour en la red local.
2. Probar conexión autenticada y TLS.
3. Si no responde, probar la dirección privada remota de Tailscale.
4. Si ambas fallan, mantener los archivos en cola.

## Flujo de respaldo
`discovered -> queued -> transferring -> received -> hash_verified -> visible_in_media_store -> awaiting_google_photos -> cloud_verified`

`cloud_verified` no se puede establecer automáticamente con la API pública para elementos subidos por el respaldo nativo de Google Fotos. El estado debe permanecer `awaiting_google_photos` hasta que exista una confirmación fiable. No borrar originales antes de ello.

## Pixel bloqueado
Tras el emparejamiento y primer desbloqueo después de reiniciar, Android puede ejecutar un servicio receptor en primer plano con notificación persistente. El almacenamiento protegido por credenciales puede no estar disponible hasta el primer desbloqueo tras reinicio. El Pixel debe permanecer encendido, con Wi-Fi y conectado a corriente.

## Multi-instancia y separación por dispositivo
- Cada dispositivo emparejado recibe su propio `deviceId` y carpeta dedicada en el Pixel, evitando colisiones al respaldar múltiples iPhones en un mismo Pixel 1.
- En Android es posible ejecutar dos instancias independientes (por ejemplo, perfil Personal + Android Work Profile mediante Shelter/Island) para asociar cada una a una cuenta distinta de Google Fotos. Cada instancia configura un **alias** (anunciado en TXT `alias` de mDNS y `/v1/health`) y un **puerto HTTPS preferido** (`8443` / `8444`, con respaldo secuencial `+1..+10`).

## Carpetas
- Destino principal: `Pictures/PixelVault/<Dispositivo>` (fuera de `DCIM/`, evitando que Google Fotos mezcle o suba automáticamente todas las subcarpetas juntas).
- Si Android API 29 (`MediaStore.Video`) rechaza insertar videos bajo `Pictures/`, se utiliza automáticamente el respaldo `Movies/PixelVault/<Dispositivo>`.
- En Google Fotos: Perfil > Configuración de Fotos > Copia de seguridad > Copia de seguridad de carpetas del dispositivo > activar únicamente la carpeta `<Dispositivo>` deseada para la cuenta activa de ese perfil.

## Calidad original y Live Photos
- Por defecto iOS prioriza los originales de cámara sin editar (ProRAW `.dng`, `.photo`, `.video`) sobre renders editados (`.fullSizePhoto`), con opción configurable para preferir versiones editadas.
- Para Live Photos, se transfiere la foto original y también su clip `.mov` compañero (`::pairedVideo`) de forma independiente. Un elemento no queda elegible para borrado manual hasta que todos sus recursos vinculados están verificados en el Pixel.

## Límites iOS
iOS decide cuándo reanudar trabajos en segundo plano. Background URLSession permite transferencias HTTP(S) administradas por el sistema, pero el usuario no debe forzar el cierre de la app. La primera importación histórica puede requerir que la app permanezca abierta y conectada a corriente/Wi-Fi.
