export const DEFAULT_RELAY_URL: string = 'https://159-54-142-160.sslip.io';
export const MONTHLY_LIMIT_BYTES: number = 45 * 1024 * 1024 * 1024;
export const DEFAULT_PORT: number = 8443;

export interface PairingCredentials {
  deviceId: string;
  accessToken: string;
  pixelId: string;
  tlsFingerprintHex: string;
  lanHost: string;
  lanPort: number;
  remoteHost: string;
  remotePort: number;
  pixelAlias: string;
  folderName: string;
  deviceName: string;
  relayBaseUrl: string;
  e2eeKeyHex: string;
}

export interface HealthResponse {
  status: string;
  pixelId: string;
  alias: string;
  freeBytes: number;
  port: number;
  lanIp: string;
  tailscaleIp: string;
  monthlyUsedBytes: number;
  monthlyLimitBytes: number;
  retentionDays: number;
}

export interface PairResponse {
  deviceId: string;
  accessToken: string;
  pixelId: string;
  folderName: string;
  port: number;
  lanIp: string;
  tailscaleIp: string;
  e2eeKey: string;
  relayUrl: string;
}

export interface BeginTransferResponse {
  transferId: string;
  chunkBytes: number;
  alreadyReceived: boolean;
  receivedChunks: number[];
  targetFolder: string;
}

export interface RecentUpload {
  filename: string;
  byteCount: number;
  uploadedAtMs: number;
}

export interface ParsedQrPayload {
  code: string;
  lanHost: string;
  remoteHost: string;
  relayUrl: string;
  port: number;
}

export interface RouteTarget {
  useRelay: boolean;
  host: string;
  port: number;
  relayBaseUrl: string;
  pixelId: string;
  label: string;
}

export class SyncProgressState {
  isSyncing: boolean = false;
  statusText: string = '';
  lastError: string = '';
  currentFile: string = '';
  currentIndex: number = 0;
  totalCount: number = 0;
  activeRoute: string = '';
  completedCount: number = 0;
}

export function formatBytes(bytes: number): string {
  if (bytes <= 0) {
    return '0 B';
  }
  const kb: number = 1024;
  const mb: number = kb * 1024;
  const gb: number = mb * 1024;
  if (bytes >= gb) {
    return `${(bytes / gb).toFixed(2)} GB`;
  }
  if (bytes >= mb) {
    return `${(bytes / mb).toFixed(1)} MB`;
  }
  if (bytes >= kb) {
    return `${(bytes / kb).toFixed(0)} KB`;
  }
  return `${bytes} B`;
}

export function isTailscaleIp(host: string): boolean {
  const parts: string[] = host.trim().split('.');
  if (parts.length !== 4) {
    return false;
  }
  const first: number = Number(parts[0]);
  const second: number = Number(parts[1]);
  return Number.isInteger(first) && Number.isInteger(second) && first === 100 && second >= 64 && second <= 127;
}
