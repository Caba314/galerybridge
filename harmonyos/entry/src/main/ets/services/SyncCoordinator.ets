import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  BeginTransferResponse,
  HealthResponse,
  PairingCredentials,
  RouteTarget
} from '../common/Models';
import { L10n } from '../common/L10n';
import { BridgeApiClient } from './BridgeApiClient';
import { BridgeStore } from './BridgeStore';
import { E2eeCrypto } from './E2eeCrypto';

export interface SyncCallbacks {
  onProgress: (status: string, currentFile: string, currentIndex: number, totalCount: number, route: string) => void;
  onQuotaUpdated: (usedBytes: number, limitBytes: number, retentionDays: number) => void;
  onCompletedCountChanged: (count: number) => void;
}

export class SyncCoordinator {
  static async pickAndUploadMedia(
    creds: PairingCredentials,
    includeVideos: boolean,
    skipScreenshots: boolean,
    callbacks: SyncCallbacks
  ): Promise<number> {
    const picker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
    const opts: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
    opts.MIMEType = includeVideos
      ? photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE
      : photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
    opts.maxSelectNumber = 50;

    const selectResult: photoAccessHelper.PhotoSelectResult = await picker.select(opts);
    const uris: string[] = selectResult.photoUris;
    if (!uris || uris.length === 0) {
      return 0;
    }

    callbacks.onProgress(
      L10n.t('Conectando con tu receptor...', 'Connecting to your receiver...'),
      '',
      0,
      uris.length,
      ''
    );

    const route: RouteTarget = await BridgeApiClient.resolveBestRoute(creds);
    try {
      const health: HealthResponse = await BridgeApiClient.getHealth(route, 6000);
      await BridgeStore.getInstance().setMonthlyQuota(health.monthlyUsedBytes, health.monthlyLimitBytes);
      await BridgeStore.getInstance().setRetentionDays(health.retentionDays);
      callbacks.onQuotaUpdated(health.monthlyUsedBytes, health.monthlyLimitBytes, health.retentionDays);
      let credsChanged: boolean = false;
      if (health.lanIp.length > 0 && health.lanIp !== creds.lanHost) {
        creds.lanHost = health.lanIp;
        credsChanged = true;
      }
      if (health.tailscaleIp.length > 0 && health.tailscaleIp !== creds.remoteHost) {
        creds.remoteHost = health.tailscaleIp;
        credsChanged = true;
      }
      if (credsChanged) {
        await BridgeStore.getInstance().saveCredentials(creds);
      }
    } catch {
      // Proceed with selected route
    }

    const store: BridgeStore = BridgeStore.getInstance();
    let uploaded: number = 0;

    for (let i: number = 0; i < uris.length; i++) {
      const uri: string = uris[i];
      const filename: string = SyncCoordinator.extractFilename(uri, i);
      if (skipScreenshots && filename.toLowerCase().includes('screenshot')) {
        continue;
      }

      callbacks.onProgress(
        L10n.t(`Enviando ${i + 1} de ${uris.length}`, `Sending ${i + 1} of ${uris.length}`),
        filename,
        i + 1,
        uris.length,
        route.label
      );

      let file: fs.File | null = null;
      try {
        file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
        const stat: fs.Stat = fs.statSync(file.fd);
        const fileSize: number = stat.size;
        if (fileSize <= 0) {
          continue;
        }

        const assetKey: string = `${uri}|${fileSize}`;
        if (store.isCompleted(assetKey)) {
          uploaded++;
          continue;
        }

        const sha256: string = await E2eeCrypto.sha256File(file.fd, fileSize);
        const assetId: string = assetKey.length > 200 ? `sha256:${sha256}|${fileSize}` : assetKey;
        const mimeType: string = SyncCoordinator.guessMimeType(filename);
        const createdAtIso: string = new Date(stat.mtime > 0 ? stat.mtime * 1000 : Date.now()).toISOString();

        const begin: BeginTransferResponse = await BridgeApiClient.beginTransfer(
          route,
          creds.accessToken,
          assetId,
          filename,
          mimeType,
          fileSize,
          createdAtIso,
          sha256
        );

        if (!begin.alreadyReceived) {
          const chunkSize: number = begin.chunkBytes;
          const totalChunks: number = Math.ceil(fileSize / chunkSize);
          const receivedSet: Set<number> = new Set<number>(begin.receivedChunks);

          for (let chunkIndex: number = 0; chunkIndex < totalChunks; chunkIndex++) {
            if (receivedSet.has(chunkIndex)) {
              continue;
            }
            const offset: number = chunkIndex * chunkSize;
            const toRead: number = Math.min(chunkSize, fileSize - offset);
            const rawBuf: ArrayBuffer = new ArrayBuffer(toRead);
            let bytesReadTotal: number = fs.readSync(file.fd, rawBuf, { offset: offset, length: toRead });
            if (bytesReadTotal <= 0) {
              throw new Error(`No se pudo leer el fragmento ${chunkIndex}`);
            }
            let chunkBytes: Uint8Array;
            if (bytesReadTotal === toRead) {
              chunkBytes = new Uint8Array(rawBuf, 0, toRead);
            } else {
              chunkBytes = new Uint8Array(toRead);
              chunkBytes.set(new Uint8Array(rawBuf, 0, bytesReadTotal), 0);
              while (bytesReadTotal < toRead) {
                const remaining: number = toRead - bytesReadTotal;
                const tailBuf: ArrayBuffer = new ArrayBuffer(remaining);
                const readLen: number = fs.readSync(file.fd, tailBuf, {
                  offset: offset + bytesReadTotal,
                  length: remaining
                });
                if (readLen <= 0) {
                  throw new Error(`No se pudo leer el fragmento ${chunkIndex}`);
                }
                chunkBytes.set(new Uint8Array(tailBuf, 0, readLen), bytesReadTotal);
                bytesReadTotal += readLen;
              }
            }
            await BridgeApiClient.putChunk(
              route,
              creds.accessToken,
              begin.transferId,
              chunkIndex,
              chunkBytes,
              creds.e2eeKeyHex
            );
          }

          await BridgeApiClient.completeTransfer(route, creds.accessToken, begin.transferId, fileSize);
        }

        await store.markCompleted(assetKey, filename, fileSize);
        callbacks.onCompletedCountChanged(store.completedCount());
        uploaded++;
      } catch (err) {
        const msg: string = err instanceof Error ? err.message : String(err);
        if (msg.includes('HTTP_429_QUOTA')) {
          throw err instanceof Error ? err : new Error(msg);
        }
        console.error('GaleryBridge file upload failed (%{public}s): %{public}s', filename, msg);
      } finally {
        if (file !== null) {
          try {
            fs.closeSync(file);
          } catch {
            // ignore close error
          }
        }
      }
    }

    try {
      const postHealth: HealthResponse = await BridgeApiClient.getHealth(route, 5000);
      await store.setMonthlyQuota(postHealth.monthlyUsedBytes, postHealth.monthlyLimitBytes);
      callbacks.onQuotaUpdated(postHealth.monthlyUsedBytes, postHealth.monthlyLimitBytes, postHealth.retentionDays);
    } catch {
      // ignore post-sync health failure
    }

    return uploaded;
  }

  private static extractFilename(uri: string, index: number): string {
    let clean: string = uri;
    try {
      clean = decodeURIComponent(uri);
    } catch {
      clean = uri;
    }
    const slash: number = clean.lastIndexOf('/');
    const base: string = slash >= 0 ? clean.substring(slash + 1) : clean;
    return base.length > 0 ? base : `media_${Date.now()}_${index}.jpg`;
  }

  private static guessMimeType(filename: string): string {
    const lower: string = filename.toLowerCase();
    if (lower.endsWith('.mp4')) return 'video/mp4';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.heic') || lower.endsWith('.heif')) return 'image/heic';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.gif')) return 'image/gif';
    return 'image/jpeg';
  }
}
