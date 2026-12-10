# Política de Privacidad — GaleryBridge

**Última actualización:** 2026

GaleryBridge es una aplicación de transferencia y respaldo privado de fotografías y videos en calidad original entre dispositivos del propio usuario (iOS y Android).

## 1. Qué datos recopilamos
- **No recopilamos, vendemos ni compartimos tus fotografías ni videos.**
- **No requerimos cuenta de usuario, correo electrónico ni número telefónico.**
- Todas las fotografías y videos se transfieren directamente entre tus dispositivos emparejados.

## 2. Arquitectura Zero-Knowledge (Cifrado de Extremo a Extremo)
- En tu red Wi-Fi local, los archivos viajan directamente de dispositivo a dispositivo sobre TLS con huella criptográfica verificada (SHA-256).
- Cuando transfieres de forma remota (datos móviles 4G/5G u otra red Wi-Fi) mediante el servidor Relay de GaleryBridge, cada fragmento se cifra en tu dispositivo emisor con **AES-256-GCM** usando una llave secreta que solo existe en tus dos dispositivos vinculados.
- El servidor Relay actúa únicamente como puente temporal en memoria RAM y **nunca almacena archivos en disco ni tiene acceso a las llaves de descifrado**.

## 3. Datos técnicos mínimos de conexión
Cuando se utiliza el servicio Relay remoto, el servidor procesa temporalmente en memoria:
- Un identificador aleatorio anónimo del dispositivo receptor (generado localmente en el dispositivo).
- La dirección IP de red necesaria para enrutar el túnel de conexión activa.
- Contadores agregados de estado del servicio (sin contenido personal).

## 4. Permisos del dispositivo
- **Fototeca / Galería:** leer fotos y videos para transferirlos en calidad original y, únicamente cuando tú lo confirmes, liberar espacio local.
- **Cámara:** escanear el código QR de vinculación entre tus dispositivos.
- **Red local:** descubrir tu dispositivo receptor en tu propia red Wi-Fi.

## 5. Contacto
Para dudas sobre privacidad o eliminación de datos de soporte, contáctanos en el correo de soporte publicado en la ficha de la tienda de aplicaciones.
