import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { MONTHLY_LIMIT_BYTES, PairingCredentials, RecentUpload } from '../common/Models';

const PREFS_NAME: string = 'galerybridge_harmony_prefs';
const KEY_CREDS: string = 'credentials_json';
const KEY_COMPLETED: string = 'completed_keys_json';
const KEY_RECENT: string = 'recent_uploads_json';
const KEY_INCLUDE_VIDEOS: string = 'include_videos';
const KEY_SKIP_SCREENSHOTS: string = 'skip_screenshots';
const KEY_RETENTION_DAYS: string = 'retention_days';
const KEY_SUB_EMAIL: string = 'subscription_email';
const KEY_MONTHLY_USED: string = 'monthly_used_bytes';
const KEY_MONTHLY_LIMIT: string = 'monthly_limit_bytes';
const KEY_ONBOARDING_DONE: string = 'onboarding_done';

export class BridgeStore {
  private static instance: BridgeStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private completedSet: Set<string> = new Set<string>();

  static getInstance(): BridgeStore {
    if (!BridgeStore.instance) {
      BridgeStore.instance = new BridgeStore();
    }
    return BridgeStore.instance;
  }

  async init(context: common.Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    try {
      this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    } catch (err) {
      console.error('GaleryBridge getPreferences failed: %{public}s', JSON.stringify(err));
      this.prefs = null;
      return;
    }
    const rawCompleted: string = this.getString(KEY_COMPLETED, '[]');
    try {
      const arr: string[] = JSON.parse(rawCompleted) as string[];
      if (Array.isArray(arr)) {
        this.completedSet = new Set<string>(arr);
      }
    } catch {
      this.completedSet = new Set<string>();
    }
  }

  private getString(key: string, fallback: string): string {
    if (!this.prefs) {
      return fallback;
    }
    try {
      const val: preferences.ValueType = this.prefs.getSync(key, fallback);
      return typeof val === 'string' ? val : fallback;
    } catch {
      return fallback;
    }
  }

  private getBool(key: string, fallback: boolean): boolean {
    if (!this.prefs) {
      return fallback;
    }
    try {
      const val: preferences.ValueType = this.prefs.getSync(key, fallback);
      return typeof val === 'boolean' ? val : fallback;
    } catch {
      return fallback;
    }
  }

  private getNumber(key: string, fallback: number): number {
    if (!this.prefs) {
      return fallback;
    }
    try {
      const val: preferences.ValueType = this.prefs.getSync(key, fallback);
      return typeof val === 'number' ? val : fallback;
    } catch {
      return fallback;
    }
  }

  private async putAndFlush(key: string, value: preferences.ValueType): Promise<void> {
    if (!this.prefs) {
      return;
    }
    try {
      this.prefs.putSync(key, value);
      await this.prefs.flush();
    } catch (err) {
      console.error('GaleryBridge putAndFlush failed: %{public}s', JSON.stringify(err));
    }
  }

  loadCredentials(): PairingCredentials | null {
    const raw: string = this.getString(KEY_CREDS, '');
    if (raw.length === 0) {
      return null;
    }
    try {
      const parsed: PairingCredentials = JSON.parse(raw) as PairingCredentials;
      if (!parsed.accessToken || !parsed.pixelId) {
        return null;
      }
      return parsed;
    } catch {
      return null;
    }
  }

  async saveCredentials(creds: PairingCredentials): Promise<void> {
    await this.putAndFlush(KEY_CREDS, JSON.stringify(creds));
  }

  async clearPairing(): Promise<void> {
    this.completedSet.clear();
    if (!this.prefs) {
      return;
    }
    try {
      this.prefs.deleteSync(KEY_CREDS);
      this.prefs.deleteSync(KEY_COMPLETED);
      this.prefs.deleteSync(KEY_RECENT);
      await this.prefs.flush();
    } catch (err) {
      console.error('GaleryBridge clearPairing failed: %{public}s', JSON.stringify(err));
    }
  }

  isCompleted(key: string): boolean {
    return this.completedSet.has(key);
  }

  completedCount(): number {
    return this.completedSet.size;
  }

  async markCompleted(key: string, filename: string, byteCount: number): Promise<void> {
    this.completedSet.add(key);
    const allKeys: string[] = Array.from(this.completedSet);
    await this.putAndFlush(KEY_COMPLETED, JSON.stringify(allKeys));

    const recent: RecentUpload[] = this.loadRecentUploads();
    const item: RecentUpload = {
      filename: filename,
      byteCount: byteCount,
      uploadedAtMs: Date.now()
    };
    const next: RecentUpload[] = [item, ...recent].slice(0, 30);
    await this.putAndFlush(KEY_RECENT, JSON.stringify(next));
  }

  loadRecentUploads(): RecentUpload[] {
    const raw: string = this.getString(KEY_RECENT, '[]');
    try {
      const arr: RecentUpload[] = JSON.parse(raw) as RecentUpload[];
      return Array.isArray(arr) ? arr : [];
    } catch {
      return [];
    }
  }

  getIncludeVideos(): boolean {
    return this.getBool(KEY_INCLUDE_VIDEOS, true);
  }

  async setIncludeVideos(val: boolean): Promise<void> {
    await this.putAndFlush(KEY_INCLUDE_VIDEOS, val);
  }

  getSkipScreenshots(): boolean {
    return this.getBool(KEY_SKIP_SCREENSHOTS, false);
  }

  async setSkipScreenshots(val: boolean): Promise<void> {
    await this.putAndFlush(KEY_SKIP_SCREENSHOTS, val);
  }

  getRetentionDays(): number {
    const d: number = this.getNumber(KEY_RETENTION_DAYS, 2);
    return Math.max(1, Math.min(90, d));
  }

  async setRetentionDays(days: number): Promise<void> {
    const clamped: number = Math.max(1, Math.min(90, Math.round(days)));
    await this.putAndFlush(KEY_RETENTION_DAYS, clamped);
  }

  getSubscriptionEmail(): string {
    return this.getString(KEY_SUB_EMAIL, '');
  }

  async setSubscriptionEmail(email: string): Promise<void> {
    await this.putAndFlush(KEY_SUB_EMAIL, email.trim());
  }

  getMonthlyUsedBytes(): number {
    return Math.max(0, this.getNumber(KEY_MONTHLY_USED, 0));
  }

  getMonthlyLimitBytes(): number {
    const lim: number = this.getNumber(KEY_MONTHLY_LIMIT, MONTHLY_LIMIT_BYTES);
    return lim > 0 ? lim : MONTHLY_LIMIT_BYTES;
  }

  async setMonthlyQuota(used: number, limit: number): Promise<void> {
    if (!this.prefs) {
      return;
    }
    try {
      this.prefs.putSync(KEY_MONTHLY_USED, Math.max(0, used));
      if (limit > 0) {
        this.prefs.putSync(KEY_MONTHLY_LIMIT, limit);
      }
      await this.prefs.flush();
    } catch (err) {
      console.error('GaleryBridge setMonthlyQuota failed: %{public}s', JSON.stringify(err));
    }
  }

  isOnboardingDone(): boolean {
    return this.getBool(KEY_ONBOARDING_DONE, false);
  }

  async setOnboardingDone(done: boolean): Promise<void> {
    await this.putAndFlush(KEY_ONBOARDING_DONE, done);
  }
}
