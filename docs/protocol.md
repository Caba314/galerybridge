# PixelVault HTTP protocol v1

Base path `/v1`; TLS required.

## Pairing
`POST /v1/pair`
Body: `{ "pairingCode": "six-digit-code", "deviceName": "Arturo's iPhone" }`
Response: `{ "deviceId": "...", "accessToken": "...", "pixelId": "...", "folderName": "Arturo_s_iPhone" }`
The code expires quickly and is single-use. Store token in Keychain/Keystore.

## Health
`GET /v1/health`
Response: `{ "protocol": 1, "pixelId": "...", "alias": "Principal", "freeBytes": 123456 }`

## Begin transfer
`POST /v1/transfers`
Authorization: `Bearer <token>`
Body:
{
  "assetId": "stable-photo-library-id-or-suffix::pairedVideo",
  "filename": "IMG_0001.HEIC",
  "mimeType": "image/heic",
  "byteCount": 12345,
  "createdAt": "2026-01-01T12:00:00Z",
  "sha256": "hex"
}
Response: `{ "transferId": "...", "chunkBytes": 4194304, "alreadyReceived": false, "targetFolder": "Pictures/PixelVault/Arturo_s_iPhone" }`

## Upload chunks
`PUT /v1/transfers/{transferId}/chunks/{index}`
Authorization required (must match the `deviceId` that created the transfer, otherwise `403`). Raw bytes body.
Response: `{ "accepted": true }`

## Finish
`POST /v1/transfers/{transferId}/complete`
Server validates `deviceId` ownership, assembles file, computes SHA-256, rejects mismatch, writes to MediaStore under `Pictures/PixelVault/<Dispositivo>` (falling back to `Movies/PixelVault/<Dispositivo>` if API 29 video MediaStore rejects `Pictures/`), and returns:
`{ "state": "hash_verified", "sha256": "...", "mediaStoreUri": "content://...", "targetFolder": "Pictures/PixelVault/Arturo_s_iPhone" }`

## Status
`GET /v1/transfers/{transferId}`
Authorization required (must match the `deviceId` that owns the transfer).
Returns one of:
`receiving`, `hash_verified`, `visible_in_media_store`, `awaiting_google_photos`, plus optional `targetFolder`.
No endpoint claims Google Photos cloud backup unless backed by an official, reliable signal.
