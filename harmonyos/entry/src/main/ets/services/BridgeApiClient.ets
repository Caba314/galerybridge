import { http } from '@kit.NetworkKit';
import {
  BeginTransferResponse,
  DEFAULT_PORT,
  DEFAULT_RELAY_URL,
  HealthResponse,
  MONTHLY_LIMIT_BYTES,
  PairResponse,
  PairingCredentials,
  ParsedQrPayload,
  RouteTarget
} from '../common/Models';
import { E2eeCrypto } from './E2eeCrypto';

interface RawJsonRecord {
  status?: string;
  pixelId?: string;
  alias?: string;
  freeBytes?: number;
  port?: number;
  lanIp?: string;
  tailscaleIp?: string;
  monthlyUsedBytes?: number;
  monthlyLimitBytes?: number;
  retentionDays?: number;
  deviceId?: string;
  accessToken?: string;
  folderName?: string;
  e2eeKey?: string;
  relayUrl?: string;
  transferId?: string;
  chunkBytes?: number;
  alreadyReceived?: boolean;
  receivedChunks?: number[];
  targetFolder?: string;
  error?: string;
  message?: string;
}

export class BridgeApiClient {
  static parseQrPayload(raw: string): ParsedQrPayload | null {
    const trimmed: string = raw.trim();
    const lower: string = trimmed.toLowerCase();
    if (!lower.startsWith('galerybridge://pair') && !lower.startsWith('pixelvault://pair')) {
      return null;
    }
    const qIdx: number = trimmed.indexOf('?');
    if (qIdx < 0) {
      return null;
    }
    const queryStr: string = trimmed.substring(qIdx + 1);
    const pairs: string[] = queryStr.split('&');
    let code: string = '';
    let lanHost: string = '';
    let remoteHost: string = '';
    let relayUrl: string = '';
    let port: number = DEFAULT_PORT;

    for (let i: number = 0; i < pairs.length; i++) {
      const kv: string[] = pairs[i].split('=');
      if (kv.length < 2) {
        continue;
      }
      const k: string = decodeURIComponent(kv[0]).trim().toLowerCase();
      const v: string = decodeURIComponent(kv.slice(1).join('=')).trim();
      if (v.length === 0) {
        continue;
      }
      if (k === 'code') {
        code = v;
      } else if (k === 'host') {
        lanHost = v;
      } else if (k === 'remote') {
        remoteHost = v;
      } else if (k === 'relay') {
        relayUrl = v;
      } else if (k === 'port') {
        const p: number = Number(v);
        if (Number.isInteger(p) && p >= 1 && p <= 65535) {
          port = p;
        }
      }
    }

    if (code.length !== 6) {
      return null;
    }
    return {
      code: code,
      lanHost: lanHost,
      remoteHost: remoteHost,
      relayUrl: relayUrl,
      port: port
    };
  }

  private static buildUrl(route: RouteTarget, path: string): string {
    if (route.useRelay && route.relayBaseUrl.length > 0 && route.pixelId.length > 0) {
      const base: string = route.relayBaseUrl.replace(/\/+$/, '');
      return `${base}/r/${route.pixelId}${path}`;
    }
    return `https://${route.host}:${route.port}${path}`;
  }

  private static async requestJson(
    route: RouteTarget,
    path: string,
    method: http.RequestMethod,
    bodyJson: string | null,
    accessToken: string,
    timeoutMs: number
  ): Promise<RawJsonRecord> {
    const client: http.HttpRequest = http.createHttp();
    const url: string = BridgeApiClient.buildUrl(route, path);
    const headers: Record<string, string> = {
      'Accept': 'application/json'
    };
    if (bodyJson !== null) {
      headers['Content-Type'] = 'application/json; charset=utf-8';
    }
    if (accessToken.length > 0) {
      headers['Authorization'] = `Bearer ${accessToken}`;
    }

    try {
      const resp: http.HttpResponse = await client.request(url, {
        method: method,
        header: headers,
        extraData: bodyJson !== null ? bodyJson : undefined,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: timeoutMs,
        readTimeout: Math.max(timeoutMs, 15000),
        remoteValidation: route.useRelay ? 'system' : 'skip'
      });
      const text: string = typeof resp.result === 'string' ? resp.result : '';
      let parsed: RawJsonRecord = {};
      if (text.length > 0) {
        try {
          parsed = JSON.parse(text) as RawJsonRecord;
        } catch {
          parsed = {};
        }
      }
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        if (resp.responseCode === 429) {
          throw new Error('HTTP_429_QUOTA');
        }
        const detail: string = parsed.message || parsed.error || text || `HTTP ${resp.responseCode}`;
        throw new Error(`HTTP ${resp.responseCode}: ${detail}`);
      }
      return parsed;
    } finally {
      client.destroy();
    }
  }

  static async getHealth(route: RouteTarget, timeoutMs: number = 5000): Promise<HealthResponse> {
    const j: RawJsonRecord = await BridgeApiClient.requestJson(
      route,
      '/v1/health',
      http.RequestMethod.GET,
      null,
      '',
      timeoutMs
    );
    return {
      status: j.status || 'ok',
      pixelId: j.pixelId || '',
      alias: j.alias || '',
      freeBytes: typeof j.freeBytes === 'number' ? j.freeBytes : 0,
      port: typeof j.port === 'number' && j.port > 0 ? j.port : DEFAULT_PORT,
      lanIp: j.lanIp || '',
      tailscaleIp: j.tailscaleIp || '',
      monthlyUsedBytes: typeof j.monthlyUsedBytes === 'number' ? Math.max(0, j.monthlyUsedBytes) : 0,
      monthlyLimitBytes: typeof j.monthlyLimitBytes === 'number' && j.monthlyLimitBytes > 0
        ? j.monthlyLimitBytes
        : MONTHLY_LIMIT_BYTES,
      retentionDays: typeof j.retentionDays === 'number'
        ? Math.max(1, Math.min(90, j.retentionDays))
        : 2
    };
  }

  static async pair(
    host: string,
    port: number,
    pairingCode: string,
    deviceName: string
  ): Promise<PairResponse> {
    const route: RouteTarget = {
      useRelay: false,
      host: host,
      port: port,
      relayBaseUrl: '',
      pixelId: '',
      label: 'Wi-Fi / LAN'
    };
    const payload: string = JSON.stringify({
      pairingCode: pairingCode,
      deviceName: deviceName
    });
    const j: RawJsonRecord = await BridgeApiClient.requestJson(
      route,
      '/v1/pair',
      http.RequestMethod.POST,
      payload,
      '',
      12000
    );
    if (!j.deviceId || !j.accessToken || !j.pixelId) {
      throw new Error('Respuesta incompleta del receptor');
    }
    return {
      deviceId: j.deviceId,
      accessToken: j.accessToken,
      pixelId: j.pixelId,
      folderName: j.folderName || '',
      port: typeof j.port === 'number' && j.port > 0 ? j.port : port,
      lanIp: j.lanIp || '',
      tailscaleIp: j.tailscaleIp || '',
      e2eeKey: j.e2eeKey || '',
      relayUrl: j.relayUrl || DEFAULT_RELAY_URL
    };
  }

  static async resolveBestRoute(creds: PairingCredentials): Promise<RouteTarget> {
    const candidates: RouteTarget[] = [];
    if (creds.lanHost.length > 0) {
      candidates.push({
        useRelay: false,
        host: creds.lanHost,
        port: creds.lanPort > 0 ? creds.lanPort : DEFAULT_PORT,
        relayBaseUrl: '',
        pixelId: creds.pixelId,
        label: 'Wi-Fi local'
      });
    }
    if (creds.remoteHost.length > 0 && creds.remoteHost !== creds.lanHost) {
      candidates.push({
        useRelay: false,
        host: creds.remoteHost,
        port: creds.remotePort > 0 ? creds.remotePort : DEFAULT_PORT,
        relayBaseUrl: '',
        pixelId: creds.pixelId,
        label: 'Tailscale'
      });
    }
    if (creds.relayBaseUrl.length > 0 && creds.pixelId.length > 0) {
      candidates.push({
        useRelay: true,
        host: creds.remoteHost,
        port: creds.remotePort,
        relayBaseUrl: creds.relayBaseUrl,
        pixelId: creds.pixelId,
        label: 'Nube cifrada (E2EE)'
      });
    }

    for (let i: number = 0; i < candidates.length; i++) {
      try {
        await BridgeApiClient.getHealth(candidates[i], candidates[i].useRelay ? 8000 : 3500);
        return candidates[i];
      } catch {
        // Try next route
      }
    }
    if (candidates.length > 0) {
      return candidates[candidates.length - 1];
    }
    throw new Error('No hay ruta configurada hacia el receptor');
  }

  static async beginTransfer(
    route: RouteTarget,
    accessToken: string,
    assetId: string,
    filename: string,
    mimeType: string,
    byteCount: number,
    createdAtIso: string,
    sha256: string
  ): Promise<BeginTransferResponse> {
    const payload: string = JSON.stringify({
      assetId: assetId,
      filename: filename,
      mimeType: mimeType,
      byteCount: byteCount,
      createdAt: createdAtIso,
      sha256: sha256
    });
    const j: RawJsonRecord = await BridgeApiClient.requestJson(
      route,
      '/v1/transfers',
      http.RequestMethod.POST,
      payload,
      accessToken,
      15000
    );
    return {
      transferId: j.transferId || '',
      chunkBytes: typeof j.chunkBytes === 'number' && j.chunkBytes >= 65536
        ? j.chunkBytes
        : (route.useRelay ? 2 * 1024 * 1024 : 4 * 1024 * 1024),
      alreadyReceived: Boolean(j.alreadyReceived),
      receivedChunks: Array.isArray(j.receivedChunks) ? j.receivedChunks : [],
      targetFolder: j.targetFolder || ''
    };
  }

  static async putChunk(
    route: RouteTarget,
    accessToken: string,
    transferId: string,
    chunkIndex: number,
    plainBytes: Uint8Array,
    e2eeKeyHex: string
  ): Promise<void> {
    const client: http.HttpRequest = http.createHttp();
    const url: string = BridgeApiClient.buildUrl(route, `/v1/transfers/${transferId}/chunks/${chunkIndex}`);
    const headers: Record<string, string> = {
      'Authorization': `Bearer ${accessToken}`,
      'Content-Type': 'application/octet-stream'
    };

    let bodyBytes: Uint8Array = plainBytes;
    if (e2eeKeyHex.length === 64) {
      bodyBytes = await E2eeCrypto.encryptChunk(e2eeKeyHex, transferId, chunkIndex, plainBytes);
      headers['X-PixelVault-E2EE'] = '1';
    } else if (route.useRelay) {
      throw new Error('E2EE requerido para transferencias por nube');
    }

    const bodyBuffer: ArrayBuffer = bodyBytes.buffer.slice(
      bodyBytes.byteOffset,
      bodyBytes.byteOffset + bodyBytes.byteLength
    );

    try {
      const resp: http.HttpResponse = await client.request(url, {
        method: http.RequestMethod.PUT,
        header: headers,
        extraData: bodyBuffer,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 30000,
        readTimeout: 60000,
        remoteValidation: route.useRelay ? 'system' : 'skip'
      });
      if (resp.responseCode === 429) {
        throw new Error('HTTP_429_QUOTA');
      }
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        const msg: string = typeof resp.result === 'string' ? resp.result : '';
        throw new Error(`Chunk ${chunkIndex} HTTP ${resp.responseCode}: ${msg}`);
      }
    } finally {
      client.destroy();
    }
  }

  static async completeTransfer(
    route: RouteTarget,
    accessToken: string,
    transferId: string,
    byteCount: number
  ): Promise<void> {
    const timeoutMs: number = Math.min(300000, Math.max(60000, Math.round(byteCount / 2000)));
    await BridgeApiClient.requestJson(
      route,
      `/v1/transfers/${transferId}/complete`,
      http.RequestMethod.POST,
      '{}',
      accessToken,
      timeoutMs
    );
  }

  static async updateRetentionDays(
    route: RouteTarget,
    accessToken: string,
    days: number
  ): Promise<number> {
    const clamped: number = Math.max(1, Math.min(90, Math.round(days)));
    const j: RawJsonRecord = await BridgeApiClient.requestJson(
      route,
      '/v1/settings/retention',
      http.RequestMethod.POST,
      JSON.stringify({ retentionDays: clamped }),
      accessToken,
      12000
    );
    return typeof j.retentionDays === 'number'
      ? Math.max(1, Math.min(90, j.retentionDays))
      : clamped;
  }
}
