import { common, Want } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { promptAction } from '@kit.ArkUI';
import {
  DEFAULT_PORT,
  DEFAULT_RELAY_URL,
  formatBytes,
  HealthResponse,
  isTailscaleIp,
  MONTHLY_LIMIT_BYTES,
  PairingCredentials,
  PairResponse,
  ParsedQrPayload,
  RecentUpload,
  RouteTarget
} from '../common/Models';
import { L10n } from '../common/L10n';
import { BridgeApiClient } from '../services/BridgeApiClient';
import { BridgeStore } from '../services/BridgeStore';
import { SyncCoordinator } from '../services/SyncCoordinator';

@Entry
@Component
struct Index {
  @StorageProp('isDarkMode') isDarkMode: boolean = true;
  @StorageProp('appVersion') appVersion: string = '1.3.11';

  @State currentTab: number = 0;
  @State creds: PairingCredentials | null = null;

  // Pairing inputs
  @State hostInput: string = '';
  @State portInput: string = '8443';
  @State codeInput: string = '';
  @State deviceNameInput: string = '';
  @State isPairing: boolean = false;
  @State showManualPairing: boolean = false;
  @State pairingError: string = '';

  // Sync state
  @State isSyncing: boolean = false;
  @State statusText: string = '';
  @State lastError: string = '';
  @State currentFile: string = '';
  @State currentIndex: number = 0;
  @State totalCount: number = 0;
  @State activeRoute: string = '';
  @State completedCount: number = 0;
  @State recentUploads: RecentUpload[] = [];

  // Quota & Settings
  @State monthlyUsedBytes: number = 0;
  @State monthlyLimitBytes: number = MONTHLY_LIMIT_BYTES;
  @State includeVideos: boolean = true;
  @State skipScreenshots: boolean = false;
  @State retentionDays: number = 2;
  @State isSavingRetention: boolean = false;
  @State subscriptionEmail: string = '';

  private store: BridgeStore = BridgeStore.getInstance();

  aboutToAppear(): void {
    this.deviceNameInput = deviceInfo.marketName || 'Huawei HarmonyOS';
    this.reloadFromStore();
    if (this.creds !== null) {
      this.refreshHealthSilent();
    }
  }

  private reloadFromStore(): void {
    this.creds = this.store.loadCredentials();
    this.completedCount = this.store.completedCount();
    this.recentUploads = this.store.loadRecentUploads();
    this.includeVideos = this.store.getIncludeVideos();
    this.skipScreenshots = this.store.getSkipScreenshots();
    this.retentionDays = this.store.getRetentionDays();
    this.subscriptionEmail = this.store.getSubscriptionEmail();
    this.monthlyUsedBytes = this.store.getMonthlyUsedBytes();
    this.monthlyLimitBytes = this.store.getMonthlyLimitBytes();
    if (this.statusText.length === 0) {
      this.statusText = this.creds !== null
        ? L10n.t('Listo para respaldar', 'Ready to back up')
        : L10n.t('Sin vincular', 'Not paired');
    }
  }

  private bgColor(): string {
    return this.isDarkMode ? '#0B0D12' : '#F4F6FA';
  }

  private cardColor(): string {
    return this.isDarkMode ? '#151923' : '#FFFFFF';
  }

  private cardBorderColor(): string {
    return this.isDarkMode ? '#252B3B' : '#E3E8F2';
  }

  private textPrimary(): string {
    return this.isDarkMode ? '#F5F7FB' : '#111827';
  }

  private textSecondary(): string {
    return this.isDarkMode ? '#9AA4B8' : '#5B6476';
  }

  private accentColor(): string {
    return '#2563EB';
  }

  private async refreshHealthSilent(): Promise<void> {
    if (this.creds === null) {
      return;
    }
    try {
      const route: RouteTarget = await BridgeApiClient.resolveBestRoute(this.creds);
      this.activeRoute = route.label;
      const health: HealthResponse = await BridgeApiClient.getHealth(route, 6000);
      await this.store.setMonthlyQuota(health.monthlyUsedBytes, health.monthlyLimitBytes);
      await this.store.setRetentionDays(health.retentionDays);
      this.monthlyUsedBytes = health.monthlyUsedBytes;
      this.monthlyLimitBytes = health.monthlyLimitBytes;
      this.retentionDays = health.retentionDays;
    } catch {
      // keep cached values
    }
  }

  private async startQrScan(): Promise<void> {
    this.pairingError = '';
    if (!canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) {
      this.showManualPairing = true;
      this.pairingError = L10n.t(
        'Este dispositivo no tiene escáner QR integrado. Usa la conexión manual.',
        'This device does not have a built-in QR scanner. Use manual connection.'
      );
      return;
    }
    const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const options: scanBarcode.ScanOptions = {
      scanTypes: [scanCore.ScanType.QR_CODE],
      enableMultiMode: false,
      enableAlbum: true
    };
    try {
      const result: scanBarcode.ScanResult = await scanBarcode.startScanForResult(ctx, options);
      const raw: string = result.originalValue || '';
      const parsed: ParsedQrPayload | null = BridgeApiClient.parseQrPayload(raw);
      if (parsed === null) {
        this.pairingError = L10n.t(
          'El código QR escaneado no corresponde a GaleryBridge.',
          'The scanned QR code is not a valid GaleryBridge code.'
        );
        return;
      }
      this.codeInput = parsed.code;
      this.portInput = `${parsed.port}`;
      this.hostInput = parsed.lanHost.length > 0 ? parsed.lanHost : parsed.remoteHost;
      await this.executePairing(
        this.hostInput,
        parsed.port,
        parsed.code,
        parsed.remoteHost,
        parsed.relayUrl
      );
    } catch (e) {
      const msg: string = e instanceof Error ? e.message : String(e);
      if (!msg.toLowerCase().includes('cancel')) {
        this.pairingError = L10n.t(
          `No se pudo escanear el QR: ${msg}`,
          `Could not scan QR: ${msg}`
        );
      }
    }
  }

  private async executePairing(
    host: string,
    port: number,
    code: string,
    remoteHostOverride: string,
    relayUrlOverride: string
  ): Promise<void> {
    const cleanHost: string = host.trim();
    const cleanCode: string = code.trim();
    if (cleanHost.length === 0 || cleanCode.length !== 6) {
      this.pairingError = L10n.t(
        'Ingresa una IP válida y el código de 6 dígitos del receptor.',
        'Enter a valid IP and the 6-digit receiver code.'
      );
      return;
    }

    this.isPairing = true;
    this.pairingError = '';
    try {
      const deviceName: string = this.deviceNameInput.trim().length > 0
        ? this.deviceNameInput.trim()
        : (deviceInfo.marketName || 'Huawei HarmonyOS');
      const resp: PairResponse = await BridgeApiClient.pair(cleanHost, port, cleanCode, deviceName);
      const resolvedLan: string = resp.lanIp.length > 0 ? resp.lanIp : cleanHost;
      const resolvedRemote: string = resp.tailscaleIp.length > 0
        ? resp.tailscaleIp
        : (remoteHostOverride.length > 0 ? remoteHostOverride : cleanHost);
      const resolvedRelay: string = resp.relayUrl.length > 0
        ? resp.relayUrl
        : (relayUrlOverride.length > 0 ? relayUrlOverride : DEFAULT_RELAY_URL);

      const newCreds: PairingCredentials = {
        deviceId: resp.deviceId,
        accessToken: resp.accessToken,
        pixelId: resp.pixelId,
        tlsFingerprintHex: '',
        lanHost: resolvedLan,
        lanPort: resp.port > 0 ? resp.port : port,
        remoteHost: resolvedRemote,
        remotePort: resp.port > 0 ? resp.port : port,
        pixelAlias: resp.folderName.length > 0 ? resp.folderName : 'Receptor GaleryBridge',
        folderName: resp.folderName,
        deviceName: deviceName,
        relayBaseUrl: resolvedRelay,
        e2eeKeyHex: resp.e2eeKey
      };
      await this.store.saveCredentials(newCreds);
      this.creds = newCreds;
      this.codeInput = '';
      this.statusText = L10n.t('Vinculado correctamente', 'Paired successfully');
      this.refreshHealthSilent();
    } catch (e) {
      const msg: string = e instanceof Error ? e.message : String(e);
      this.pairingError = msg;
    } finally {
      this.isPairing = false;
    }
  }

  private async startManualUpload(): Promise<void> {
    if (this.creds === null || this.isSyncing) {
      return;
    }
    this.isSyncing = true;
    this.lastError = '';
    this.currentFile = '';
    this.currentIndex = 0;
    this.totalCount = 0;

    try {
      const count: number = await SyncCoordinator.pickAndUploadMedia(
        this.creds,
        this.includeVideos,
        this.skipScreenshots,
        {
          onProgress: (status: string, file: string, idx: number, total: number, route: string) => {
            this.statusText = status;
            this.currentFile = file;
            this.currentIndex = idx;
            this.totalCount = total;
            if (route.length > 0) {
              this.activeRoute = route;
            }
          },
          onQuotaUpdated: (used: number, limit: number, retDays: number) => {
            this.monthlyUsedBytes = used;
            this.monthlyLimitBytes = limit;
            this.retentionDays = retDays;
          },
          onCompletedCountChanged: (totalCompleted: number) => {
            this.completedCount = totalCompleted;
            this.recentUploads = this.store.loadRecentUploads();
          }
        }
      );

      if (count > 0) {
        this.statusText = L10n.t(
          `Respaldo completado (${count} archivo${count === 1 ? '' : 's'})`,
          `Backup completed (${count} file${count === 1 ? '' : 's'})`
        );
      } else {
        this.statusText = L10n.t('Listo para respaldar', 'Ready to back up');
      }
    } catch (e) {
      const msg: string = e instanceof Error ? e.message : String(e);
      if (msg.includes('HTTP_429_QUOTA')) {
        this.lastError = L10n.t(
          'Alcanzaste tu límite de 45 GB este mes en la nube. Conéctate por Wi-Fi local o Tailscale para transferir sin límite.',
          'You reached your 45 GB monthly cloud limit. Connect via local Wi-Fi or Tailscale for unlimited transfers.'
        );
      } else {
        this.lastError = msg;
      }
      this.statusText = L10n.t('Respaldo pausado', 'Backup paused');
    } finally {
      this.isSyncing = false;
      this.recentUploads = this.store.loadRecentUploads();
    }
  }

  private async updateRetentionOnReceiver(nextDays: number): Promise<void> {
    const clamped: number = Math.max(1, Math.min(90, nextDays));
    this.retentionDays = clamped;
    await this.store.setRetentionDays(clamped);
    if (this.creds === null) {
      return;
    }
    this.isSavingRetention = true;
    try {
      const route: RouteTarget = await BridgeApiClient.resolveBestRoute(this.creds);
      const saved: number = await BridgeApiClient.updateRetentionDays(route, this.creds.accessToken, clamped);
      this.retentionDays = saved;
      await this.store.setRetentionDays(saved);
    } catch {
      // Saved locally; will sync when receiver is reachable
    } finally {
      this.isSavingRetention = false;
    }
  }

  private openBillingPortal(): void {
    const email: string = this.subscriptionEmail.trim();
    const base: string = `${DEFAULT_RELAY_URL}/billing/portal`;
    const url: string = email.length > 0
      ? `${base}?prefilled_email=${encodeURIComponent(email)}`
      : base;
    const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url
    };
    ctx.startAbility(want).catch(() => {
      promptAction.showToast({
        message: L10n.t('No se pudo abrir el navegador.', 'Could not open browser.')
      });
    });
  }

  private confirmUnlink(): void {
    promptAction.showDialog({
      title: L10n.t('¿Desvincular receptor?', 'Unlink receiver?'),
      message: L10n.t(
        'Se borrarán las credenciales de este dispositivo y tendrás que escanear el QR nuevamente.',
        'Credentials on this device will be removed and you will need to scan the QR again.'
      ),
      buttons: [
        { text: L10n.t('Cancelar', 'Cancel'), color: '#8E95A5' },
        { text: L10n.t('Desvincular', 'Unlink'), color: '#EF4444' }
      ]
    }).then(async (res) => {
      if (res.index === 1) {
        await this.store.clearPairing();
        this.reloadFromStore();
        this.activeRoute = '';
        this.lastError = '';
      }
    }).catch(() => {
      // dialog dismissed
    });
  }

  @Builder
  private buildHomeTab() {
    Scroll() {
      Column({ space: 16 }) {
        // Header
        Row() {
          Column({ space: 4 }) {
            Text('GaleryBridge')
              .fontSize(26)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.textPrimary())
            Text(L10n.t('Puente cifrado para HarmonyOS NEXT', 'Encrypted bridge for HarmonyOS NEXT'))
              .fontSize(13)
              .fontColor(this.textSecondary())
          }
          .alignItems(HorizontalAlign.Start)
          Blank()
          Text(`v${this.appVersion}`)
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.accentColor())
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .backgroundColor(this.isDarkMode ? '#1A2744' : '#E8F0FE')
            .borderRadius(12)
        }
        .width('100%')

        if (this.creds === null) {
          this.buildPairingCard()
        } else {
          this.buildConnectedCard()
          this.buildQuotaCard()
          this.buildSecurityCard()
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 640 })
      .padding({ left: 16, right: 16, top: 16, bottom: 32 })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
  }

  @Builder
  private buildPairingCard() {
    Column({ space: 14 }) {
      Text(L10n.t('Conecta tu dispositivo receptor', 'Connect your receiver device'))
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.textPrimary())

      Text(L10n.t(
        'Escanea el código QR que aparece en tu dispositivo receptor GaleryBridge para empezar a respaldar tus fotos y videos con cifrado de extremo a extremo.',
        'Scan the QR code shown on your GaleryBridge receiver device to start backing up photos and videos with end-to-end encryption.'
      ))
        .fontSize(14)
        .fontColor(this.textSecondary())
        .lineHeight(20)

      Button(this.isPairing ? L10n.t('Vinculando...', 'Pairing...') : L10n.t('Escanear código QR', 'Scan QR Code'))
        .width('100%')
        .height(48)
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF')
        .backgroundColor(this.accentColor())
        .borderRadius(14)
        .enabled(!this.isPairing)
        .onClick(() => {
          this.startQrScan();
        })

      Button(this.showManualPairing
        ? L10n.t('Ocultar conexión manual', 'Hide manual connection')
        : L10n.t('Ingresar IP y código manualmente', 'Enter IP and code manually'))
        .width('100%')
        .height(42)
        .fontSize(14)
        .fontColor(this.textPrimary())
        .backgroundColor(this.isDarkMode ? '#1F2533' : '#EEF2F8')
        .borderRadius(12)
        .onClick(() => {
          this.showManualPairing = !this.showManualPairing;
        })

      if (this.showManualPairing) {
        Column({ space: 10 }) {
          TextInput({ placeholder: L10n.t('IP del receptor (ej. 192.168.1.50)', 'Receiver IP (e.g. 192.168.1.50)'), text: this.hostInput })
            .height(44)
            .fontColor(this.textPrimary())
            .placeholderColor(this.textSecondary())
            .backgroundColor(this.bgColor())
            .borderRadius(10)
            .onChange((val: string) => {
              this.hostInput = val;
            })

          Row({ space: 10 }) {
            TextInput({ placeholder: L10n.t('Código 6 dígitos', '6-digit code'), text: this.codeInput })
              .layoutWeight(2)
              .height(44)
              .type(InputType.Number)
              .maxLength(6)
              .fontColor(this.textPrimary())
              .placeholderColor(this.textSecondary())
              .backgroundColor(this.bgColor())
              .borderRadius(10)
              .onChange((val: string) => {
                this.codeInput = val;
              })

            TextInput({ placeholder: '8443', text: this.portInput })
              .layoutWeight(1)
              .height(44)
              .type(InputType.Number)
              .fontColor(this.textPrimary())
              .placeholderColor(this.textSecondary())
              .backgroundColor(this.bgColor())
              .borderRadius(10)
              .onChange((val: string) => {
                this.portInput = val;
              })
          }
          .width('100%')

          Button(L10n.t('Vincular ahora', 'Pair now'))
            .width('100%')
            .height(44)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor('#FFFFFF')
            .backgroundColor('#10B981')
            .borderRadius(12)
            .enabled(!this.isPairing)
            .onClick(() => {
              const p: number = Number(this.portInput) || DEFAULT_PORT;
              this.executePairing(this.hostInput, p, this.codeInput, '', '');
            })
        }
        .width('100%')
        .padding({ top: 6 })
      }

      if (this.pairingError.length > 0) {
        Text(this.pairingError)
          .fontSize(13)
          .fontColor('#EF4444')
          .width('100%')
      }
    }
    .width('100%')
    .padding(18)
    .backgroundColor(this.cardColor())
    .border({ width: 1, color: this.cardBorderColor() })
    .borderRadius(20)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private buildConnectedCard() {
    Column({ space: 14 }) {
      Row() {
        Column({ space: 4 }) {
          Text(this.creds?.pixelAlias || L10n.t('Receptor vinculado', 'Paired receiver'))
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.textPrimary())
          Text(this.statusText)
            .fontSize(13)
            .fontColor(this.textSecondary())
        }
        .alignItems(HorizontalAlign.Start)
        Blank()
        Text(this.activeRoute.length > 0 ? this.activeRoute : L10n.t('En línea', 'Online'))
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#10B981')
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .backgroundColor(this.isDarkMode ? '#0F2922' : '#E6F9F3')
          .borderRadius(12)
      }
      .width('100%')

      if (this.isSyncing && this.totalCount > 0) {
        Column({ space: 6 }) {
          Progress({ value: this.currentIndex, total: this.totalCount, type: ProgressType.Linear })
            .width('100%')
            .color(this.accentColor())
          Text(this.currentFile)
            .fontSize(12)
            .fontColor(this.textSecondary())
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
      }

      Button(this.isSyncing
        ? L10n.t('Enviando archivos...', 'Uploading files...')
        : L10n.t('Seleccionar y enviar fotos y videos', 'Select & send photos and videos'))
        .width('100%')
        .height(50)
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF')
        .backgroundColor(this.isSyncing ? '#4B5563' : this.accentColor())
        .borderRadius(14)
        .enabled(!this.isSyncing)
        .onClick(() => {
          this.startManualUpload();
        })

      if (this.lastError.length > 0) {
        Text(this.lastError)
          .fontSize(13)
          .fontColor('#EF4444')
          .width('100%')
      }

      Row() {
        Text(L10n.t('Total respaldados desde este dispositivo', 'Total backed up from this device'))
          .fontSize(13)
          .fontColor(this.textSecondary())
        Blank()
        Text(`${this.completedCount}`)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.textPrimary())
      }
      .width('100%')
    }
    .width('100%')
    .padding(18)
    .backgroundColor(this.cardColor())
    .border({ width: 1, color: this.cardBorderColor() })
    .borderRadius(20)
  }

  @Builder
  private buildQuotaCard() {
    Column({ space: 10 }) {
      Row() {
        Text(L10n.t('Transferencia mensual en la nube', 'Monthly cloud transfer'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.textPrimary())
        Blank()
        if (this.creds !== null && isTailscaleIp(this.creds.remoteHost) && this.activeRoute === 'Tailscale') {
          Text(L10n.t('Tailscale · Sin límite', 'Tailscale · Unlimited'))
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor('#10B981')
        } else {
          Text(`${formatBytes(this.monthlyUsedBytes)} / ${formatBytes(this.monthlyLimitBytes)}`)
            .fontSize(12)
            .fontColor(this.textSecondary())
        }
      }
      .width('100%')

      Progress({
        value: Math.min(this.monthlyUsedBytes, this.monthlyLimitBytes),
        total: Math.max(1, this.monthlyLimitBytes),
        type: ProgressType.Linear
      })
        .width('100%')
        .color(this.monthlyUsedBytes >= this.monthlyLimitBytes * 0.9 ? '#F59E0B' : this.accentColor())

      Text(L10n.t(
        'Hasta 45 GB/mes por la nube cifrada. En Wi-Fi local o con tu propio Tailscale no tiene límite mensual.',
        'Up to 45 GB/month over encrypted cloud. Local Wi-Fi or your own Tailscale has no monthly cap.'
      ))
        .fontSize(12)
        .fontColor(this.textSecondary())
        .lineHeight(17)
    }
    .width('100%')
    .padding(16)
    .backgroundColor(this.cardColor())
    .border({ width: 1, color: this.cardBorderColor() })
    .borderRadius(18)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private buildSecurityCard() {
    Row({ space: 12 }) {
      Column({ space: 3 }) {
        Text(L10n.t('Seguridad y cifrado · Protegido', 'Security & encryption · Protected'))
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.textPrimary())
        Text(L10n.t(
          'Cifrado AES-256-GCM de extremo a extremo antes de salir de tu dispositivo.',
          'End-to-end AES-256-GCM encryption before leaving your device.'
        ))
          .fontSize(12)
          .fontColor(this.textSecondary())
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .padding(16)
    .backgroundColor(this.cardColor())
    .border({ width: 1, color: this.cardBorderColor() })
    .borderRadius(18)
  }

  @Builder
  private buildActivityTab() {
    Scroll() {
      Column({ space: 14 }) {
        Text(L10n.t('Actividad reciente', 'Recent activity'))
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.textPrimary())
          .width('100%')

        if (this.recentUploads.length === 0) {
          Column({ space: 8 }) {
            Text(L10n.t('Aún no hay archivos enviados', 'No files sent yet'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.textPrimary())
            Text(L10n.t(
              'Tus fotos y videos respaldados aparecerán aquí con su tamaño y fecha.',
              'Your backed up photos and videos will appear here with size and timestamp.'
            ))
              .fontSize(13)
              .fontColor(this.textSecondary())
          }
          .width('100%')
          .padding(24)
          .backgroundColor(this.cardColor())
          .border({ width: 1, color: this.cardBorderColor() })
          .borderRadius(18)
        } else {
          ForEach(this.recentUploads, (item: RecentUpload, idx: number) => {
            Row() {
              Column({ space: 4 }) {
                Text(item.filename)
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.textPrimary())
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(`${formatBytes(item.byteCount)} · ${new Date(item.uploadedAtMs).toLocaleString()}`)
                  .fontSize(12)
                  .fontColor(this.textSecondary())
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Text(L10n.t('Enviado', 'Sent'))
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor('#10B981')
            }
            .width('100%')
            .padding(14)
            .backgroundColor(this.cardColor())
            .border({ width: 1, color: this.cardBorderColor() })
            .borderRadius(14)
          }, (item: RecentUpload, idx: number) => `${item.uploadedAtMs}_${idx}`)
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 640 })
      .padding({ left: 16, right: 16, top: 16, bottom: 32 })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
  }

  @Builder
  private buildSettingsTab() {
    Scroll() {
      Column({ space: 16 }) {
        Text(L10n.t('Ajustes', 'Settings'))
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.textPrimary())
          .width('100%')

        // Sync Preferences Card
        Column({ space: 14 }) {
          Text(L10n.t('Respaldo', 'Backup'))
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.textPrimary())
            .width('100%')

          Row() {
            Text(L10n.t('Incluir videos', 'Include videos'))
              .fontSize(15)
              .fontColor(this.textPrimary())
            Blank()
            Toggle({ type: ToggleType.Switch, isOn: this.includeVideos })
              .selectedColor(this.accentColor())
              .onChange((isOn: boolean) => {
                this.includeVideos = isOn;
                this.store.setIncludeVideos(isOn);
              })
          }
          .width('100%')

          Row() {
            Text(L10n.t('Omitir capturas de pantalla', 'Skip screenshots'))
              .fontSize(15)
              .fontColor(this.textPrimary())
            Blank()
            Toggle({ type: ToggleType.Switch, isOn: this.skipScreenshots })
              .selectedColor(this.accentColor())
              .onChange((isOn: boolean) => {
                this.skipScreenshots = isOn;
                this.store.setSkipScreenshots(isOn);
              })
          }
          .width('100%')

          Column({ space: 8 }) {
            Row() {
              Text(L10n.t('Días de retención en el receptor', 'Receiver retention days'))
                .fontSize(14)
                .fontColor(this.textPrimary())
              Blank()
              Text(`${this.retentionDays} ${L10n.t('días', 'days')}`)
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.accentColor())
            }
            .width('100%')

            Row({ space: 8 }) {
              Button('-1')
                .height(34)
                .fontColor(this.textPrimary())
                .backgroundColor(this.bgColor())
                .onClick(() => this.updateRetentionOnReceiver(this.retentionDays - 1))
              Button('+1')
                .height(34)
                .fontColor(this.textPrimary())
                .backgroundColor(this.bgColor())
                .onClick(() => this.updateRetentionOnReceiver(this.retentionDays + 1))
              Button('7d')
                .height(34)
                .fontColor(this.textPrimary())
                .backgroundColor(this.bgColor())
                .onClick(() => this.updateRetentionOnReceiver(7))
              Button('30d')
                .height(34)
                .fontColor(this.textPrimary())
                .backgroundColor(this.bgColor())
                .onClick(() => this.updateRetentionOnReceiver(30))
            }
            .width('100%')
          }
          .width('100%')
        }
        .width('100%')
        .padding(16)
        .backgroundColor(this.cardColor())
        .border({ width: 1, color: this.cardBorderColor() })
        .borderRadius(18)

        // Subscription & Billing Portal Card
        Column({ space: 12 }) {
          Text(L10n.t('Suscripción Pro', 'Pro Subscription'))
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.textPrimary())
            .width('100%')

          TextInput({
            placeholder: L10n.t('Correo de tu suscripción Pro (opcional)', 'Your Pro subscription email (optional)'),
            text: this.subscriptionEmail
          })
            .height(44)
            .type(InputType.Email)
            .fontColor(this.textPrimary())
            .placeholderColor(this.textSecondary())
            .backgroundColor(this.bgColor())
            .borderRadius(10)
            .onChange((val: string) => {
              this.subscriptionEmail = val;
              this.store.setSubscriptionEmail(val);
            })

          Button(L10n.t('Gestionar o cancelar suscripción', 'Manage or cancel subscription'))
            .width('100%')
            .height(44)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor('#FFFFFF')
            .backgroundColor(this.accentColor())
            .borderRadius(12)
            .onClick(() => {
              this.openBillingPortal();
            })
        }
        .width('100%')
        .padding(16)
        .backgroundColor(this.cardColor())
        .border({ width: 1, color: this.cardBorderColor() })
        .borderRadius(18)

        // Unlink Receiver Card
        if (this.creds !== null) {
          Button(L10n.t('Desvincular receptor', 'Unlink receiver'))
            .width('100%')
            .height(46)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor('#EF4444')
            .backgroundColor(this.isDarkMode ? '#2A1418' : '#FEE2E2')
            .borderRadius(14)
            .onClick(() => {
              this.confirmUnlink();
            })
        }

        Text(`GaleryBridge v${this.appVersion} · HarmonyOS NEXT`)
          .fontSize(12)
          .fontColor(this.textSecondary())
          .margin({ top: 8 })
      }
      .width('100%')
      .constraintSize({ maxWidth: 640 })
      .padding({ left: 16, right: 16, top: 16, bottom: 32 })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
  }

  build() {
    Column() {
      Tabs({ barPosition: BarPosition.End, index: this.currentTab }) {
        TabContent() {
          this.buildHomeTab()
        }
        .tabBar(L10n.t('Inicio', 'Home'))

        TabContent() {
          this.buildActivityTab()
        }
        .tabBar(L10n.t('Actividad', 'Activity'))

        TabContent() {
          this.buildSettingsTab()
        }
        .tabBar(L10n.t('Ajustes', 'Settings'))
      }
      .onChange((idx: number) => {
        this.currentTab = idx;
      })
      .barBackgroundColor(this.cardColor())
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.bgColor())
  }
}
