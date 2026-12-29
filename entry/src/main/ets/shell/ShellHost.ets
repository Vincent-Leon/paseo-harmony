/*
 * Owns everything the shell does for the page, independent of the page's
 * component lifecycle: the bridge and its request handlers, app lifecycle and
 * back navigation, notification taps and deep links, network changes, the
 * system bar colours, rotation on foldables, and which web bundle is served.
 *
 * EntryAbility creates it and feeds it lifecycle; the Shell page attaches the
 * web view to it. Both reach the same instance through ShellHost.get().
 */

import { common, Want } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { connection } from '@kit.NetworkKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import BuildProfile from 'BuildProfile';
import { ASKS_CONSENT, createWebUpdates, DISTRIBUTION } from 'entry/ets/flavor/Flavor';
import { BridgeProxy, HostBridge, SHELL_API } from './Bridge';
import { BUILTIN_BUNDLE_ID, BundleSource, RawfileSource } from './BundleSource';
import { Consent } from './Consent';
import { hapticTick, openExternal, scanQrCode, writeClipboard } from './DeviceServices';
import { FoldRotation, RotationStatus } from './FoldRotation';
import {
  DismissInput,
  dismissAllNotifications,
  dismissNotification,
  NOTIFICATION_DATA_PARAM,
  notificationsEnabled,
  presentNotification,
  PresentInput,
  requestNotifications,
} from './Notifications';
import { isLegalDocument, LEGAL_PAGE, LegalDocument, LegalPageParams } from './Legal';
import { fetchPushToken } from './PushKit';
import { APP_ENTRY_URL, WebBundle } from './WebBundle';
import { UpdateStatus, WebUpdates } from './WebUpdates';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoShell';

/** How long the page gets to claim a back press before the shell acts alone. */
const BACK_TIMEOUT_MS: number = 600;

const NETWORK_SETTLE_MS: number = 1500;

/** How long a downloaded bundle gets to post `ready` before the shell gives up on it. */
const BOOT_TIMEOUT_MS: number = 30000;

/** Lets the page start before an update check competes with it for the network. */
const UPDATE_CHECK_DELAY_MS: number = 15000;

// The web app's own pre-render background (index.html), so nothing flashes before it paints.
const DARK_BACKGROUND: string = '#181B1A';
const LIGHT_BACKGROUND: string = '#FFFFFF';

interface UrlInput {
  url?: string;
}

interface TextInput {
  text?: string;
}

interface SystemBarsInput {
  dark?: boolean;
  background?: string;
}

interface KeepScreenOnInput {
  on?: boolean;
}

interface LogInput {
  level?: string;
  message?: string;
}

interface BundleCheckInput {
  releases?: string;
}

class BundleCheckResult {
  result: string;

  constructor(result: string) {
    this.result = result;
  }
}

interface LegalInput {
  document?: string;
}

interface RotationInput {
  lockWhenFolded?: boolean;
}

interface BackResultInput {
  seq?: number;
  handled?: boolean;
}

class EnabledResult {
  enabled: boolean;

  constructor(enabled: boolean) {
    this.enabled = enabled;
  }
}

class PresentedResult {
  presented: boolean;

  constructor(presented: boolean) {
    this.presented = presented;
  }
}

class ScanResultPayload {
  value: string | null;

  constructor(value: string | null) {
    this.value = value;
  }
}

class LifecyclePayload {
  state: string;
  at: number;

  constructor(state: string, at: number) {
    this.state = state;
    this.at = at;
  }
}

class BackPayload {
  seq: number;

  constructor(seq: number) {
    this.seq = seq;
  }
}

class NotificationOpenPayload {
  data: string;

  constructor(data: string) {
    this.data = data;
  }
}

class LinkPayload {
  url: string;

  constructor(url: string) {
    this.url = url;
  }
}

class NetworkPayload {
  available: boolean;

  constructor(available: boolean) {
    this.available = available;
  }
}

class HostInfo {
  shell: string = 'harmony';
  shellVersion: string = BuildProfile.VERSION_NAME;
  shellVersionCode: number = BuildProfile.VERSION_CODE;
  debug: boolean = BuildProfile.DEBUG;
  distribution: string = DISTRIBUTION;
  deviceType: string = deviceInfo.deviceType;
  osFullName: string = deviceInfo.osFullName;
  apiVersion: number = deviceInfo.sdkApiVersion;
  // Scan Kit is absent on some 2in1 devices; the page hides its scan button then.
  canScan: boolean = canIUse('SystemCapability.Multimedia.Scan.ScanBarcode');
  shellApi: number = SHELL_API;
  bundleId: string;
  bundleStamp: string;
  foreground: boolean;
  notificationsEnabled: boolean;

  constructor(bundleId: string, bundleStamp: string, foreground: boolean, notifications: boolean) {
    this.bundleId = bundleId;
    this.bundleStamp = bundleStamp;
    this.foreground = foreground;
    this.notificationsEnabled = notifications;
  }
}

/** One of this app's notifications in the shade, without its text. */
class ActiveNotification {
  id: number;
  slotType: number;
  contentType: number;

  constructor(id: number, slotType: number, contentType: number) {
    this.id = id;
    this.slotType = slotType;
    this.contentType = contentType;
  }
}

class Diagnostics {
  host: HostInfo;
  bundle: UpdateStatus;
  rotation: RotationStatus;
  activeNotifications: ActiveNotification[] = [];
  lastForegroundAt: number;
  lastBackgroundAt: number;
  renderRestarts: number;
  networkAvailable: boolean;

  constructor(host: HostInfo, bundle: UpdateStatus, rotation: RotationStatus, lastForegroundAt: number,
    lastBackgroundAt: number, renderRestarts: number, networkAvailable: boolean) {
    this.host = host;
    this.bundle = bundle;
    this.rotation = rotation;
    this.lastForegroundAt = lastForegroundAt;
    this.lastBackgroundAt = lastBackgroundAt;
    this.renderRestarts = renderRestarts;
    this.networkAvailable = networkAvailable;
  }
}

let instance: ShellHost | null = null;

export class ShellHost {
  readonly bridge: HostBridge = new HostBridge();
  readonly proxy: BridgeProxy;
  readonly bundle: WebBundle;
  readonly consent: Consent;
  private readonly builtIn: BundleSource;
  private readonly updates: WebUpdates;
  private readonly rotation: FoldRotation;
  private context: common.UIAbilityContext;
  private mainWindow: window.Window | null = null;
  private controller: webview.WebviewController | null = null;
  private foreground: boolean = false;
  private lastForegroundAt: number = 0;
  private lastBackgroundAt: number = 0;
  private renderRestarts: number = 0;
  private backSeq: number = 0;
  private backTimer: number = -1;
  private networkAvailable: boolean = true;
  private networkTimer: number = -1;
  private netConnection: connection.NetConnection | null = null;
  private pageSetSystemBars: boolean = false;
  private bootTimer: number = -1;
  private bootCheckPending: boolean = false;
  private updateTimer: number = -1;

  static create(context: common.UIAbilityContext): ShellHost {
    if (instance === null) {
      instance = new ShellHost(context);
    }
    return instance;
  }

  static get(): ShellHost {
    if (instance === null) {
      throw new Error('ShellHost used before EntryAbility created it');
    }
    return instance;
  }

  private constructor(context: common.UIAbilityContext) {
    this.context = context;
    this.proxy = new BridgeProxy(this.bridge);
    this.consent = new Consent(context, ASKS_CONSENT);
    this.builtIn = new RawfileSource(context);
    this.updates = createWebUpdates(context, this.builtIn);
    const serving: BundleSource = this.updates.serving;
    this.bundle = new WebBundle(serving);
    this.bridge.onReady((): void => {
      this.pageBooted();
    });
    hilog.info(DOMAIN, TAG, 'serving web bundle %{public}s (%{public}s)', serving.id, serving.builtAt);
    this.rotation = new FoldRotation(context);
    this.bridge.setInfoProvider((): Object => this.hostInfo());
    this.registerHandlers();
  }

  attachWindow(mainWindow: window.Window): void {
    this.mainWindow = mainWindow;
    this.rotation.attach(mainWindow);
  }

  attachController(controller: webview.WebviewController): void {
    this.controller = controller;
    this.bridge.attach(controller);
    if (this.netConnection === null) {
      this.watchNetwork();
    }
  }

  getContext(): common.UIAbilityContext {
    return this.context;
  }

  /** A notification tap or a deep link, on cold start or while running. */
  handleWant(want: Want): void {
    const parameters: Record<string, Object> | undefined = want.parameters;
    if (parameters !== undefined) {
      const data: Object | undefined = parameters[NOTIFICATION_DATA_PARAM];
      if (typeof data === 'string' && data.length > 0) {
        this.bridge.emit('notification.open', new NotificationOpenPayload(data));
      }
      // scripts/pair-device.sh hands over the local daemon's pairing link this way.
      const offer: Object | undefined = parameters['offer'];
      if (typeof offer === 'string' && offer.length > 0) {
        this.bridge.emit('link.open', new LinkPayload(offer));
      }
    }
    const uri: string | undefined = want.uri;
    if (uri !== undefined && uri.length > 0) {
      this.bridge.emit('link.open', new LinkPayload(uri));
    }
  }

  /**
   * The page drops its daemon connections on 'background', so the daemon pushes
   * while HarmonyOS keeps the app frozen, and reconnects on 'active'.
   */
  setForeground(foreground: boolean): void {
    this.foreground = foreground;
    const now: number = Date.now();
    if (foreground) {
      this.lastForegroundAt = now;
      if (this.bootCheckPending && !this.bridge.isPageReady()) {
        this.armBootCheck();
      }
      this.scheduleUpdateCheck();
    } else {
      this.lastBackgroundAt = now;
    }
    this.bridge.emit('lifecycle', new LifecyclePayload(foreground ? 'active' : 'background', now));
  }

  /** The web view started loading the page (navigation, reload, recovery from a render crash). */
  pageBegan(): void {
    this.bridge.pageReset();
    this.armBootCheck();
  }

  /** Called from the page's onBackPress, which always consumes the press. */
  back(): void {
    if (!this.bridge.isPageReady()) {
      this.moveToBackground();
      return;
    }
    this.backSeq += 1;
    const seq: number = this.backSeq;
    this.clearBackTimer();
    this.backTimer = setTimeout((): void => {
      this.backTimer = -1;
      // The page never answered: it is busy or broken. Fall back to plain
      // history, which is what a browser would do.
      this.backByHistory();
    }, BACK_TIMEOUT_MS);
    this.bridge.emit('back', new BackPayload(seq));
  }

  /** The render process died; the page has to boot again from scratch. */
  renderExited(): void {
    this.renderRestarts += 1;
    this.bridge.pageReset();
    const controller: webview.WebviewController | null = this.controller;
    if (controller === null) {
      return;
    }
    setTimeout((): void => {
      try {
        controller.loadUrl(APP_ENTRY_URL);
      } catch (error) {
        hilog.error(DOMAIN, TAG, 'reload after render exit failed');
      }
    }, 300);
  }

  /** Until the page reports its theme, follow the system's light or dark mode. */
  applySystemColorMode(dark: boolean): void {
    if (this.pageSetSystemBars) {
      return;
    }
    this.setSystemBars(dark, dark ? DARK_BACKGROUND : LIGHT_BACKGROUND);
  }

  /** Shows the privacy policy, the terms or the licences over whatever page is in front. */
  openLegal(document: LegalDocument): void {
    const mainWindow: window.Window | null = this.mainWindow;
    if (mainWindow === null) {
      return;
    }
    mainWindow.getUIContext().getRouter().pushUrl({ url: LEGAL_PAGE, params: new LegalPageParams(document) })
      .catch((error: BusinessError): void => {
        hilog.warn(DOMAIN, TAG, 'legal page failed to open (code %{public}d)', error.code);
      });
  }

  private hostInfo(): HostInfo {
    return new HostInfo(this.bundle.current().id, this.bundle.readStamp(), this.foreground, notificationsEnabled());
  }

  private diagnostics(): Diagnostics {
    return new Diagnostics(this.hostInfo(), this.updates.status(), this.rotation.status(), this.lastForegroundAt,
      this.lastBackgroundAt, this.renderRestarts, this.networkAvailable);
  }

  private registerHandlers(): void {
    const bridge: HostBridge = this.bridge;

    bridge.handle('notifications.status', async (): Promise<Object | null> => {
      return new EnabledResult(notificationsEnabled());
    });
    bridge.handle('notifications.request', async (): Promise<Object | null> => {
      return new EnabledResult(await requestNotifications(this.context));
    });
    bridge.handle('notifications.present', async (payload: Object | undefined): Promise<Object | null> => {
      return new PresentedResult(await presentNotification(this.context, (payload ?? new Object()) as PresentInput));
    });
    bridge.handle('notifications.dismiss', async (payload: Object | undefined): Promise<Object | null> => {
      await dismissNotification((payload ?? new Object()) as DismissInput);
      return null;
    });
    bridge.handle('notifications.dismissAll', async (): Promise<Object | null> => {
      await dismissAllNotifications();
      return null;
    });

    bridge.handle('push.token', async (): Promise<Object | null> => {
      return await fetchPushToken();
    });
    bridge.handle('links.open', async (payload: Object | undefined): Promise<Object | null> => {
      const input: UrlInput = (payload ?? new Object()) as UrlInput;
      if (input.url === undefined) {
        throw new Error('links.open needs a url');
      }
      await openExternal(this.context, input.url);
      return null;
    });
    bridge.handle('legal.open', async (payload: Object | undefined): Promise<Object | null> => {
      const input: LegalInput = (payload ?? new Object()) as LegalInput;
      if (!isLegalDocument(input.document)) {
        throw new Error('legal.open needs a document');
      }
      this.openLegal(input.document as LegalDocument);
      return null;
    });
    bridge.handle('scan.qr', async (): Promise<Object | null> => {
      return new ScanResultPayload(await scanQrCode(this.context));
    });
    bridge.handle('clipboard.write', async (payload: Object | undefined): Promise<Object | null> => {
      const input: TextInput = (payload ?? new Object()) as TextInput;
      await writeClipboard(input.text ?? '');
      return null;
    });
    bridge.handle('haptics.tick', async (): Promise<Object | null> => {
      await hapticTick();
      return null;
    });
    bridge.handle('systemBars.set', async (payload: Object | undefined): Promise<Object | null> => {
      const input: SystemBarsInput = (payload ?? new Object()) as SystemBarsInput;
      const dark: boolean = input.dark === true;
      const background: string = isOpaqueHexColor(input.background) ? (input.background as string)
        : (dark ? DARK_BACKGROUND : LIGHT_BACKGROUND);
      this.pageSetSystemBars = true;
      this.setSystemBars(dark, background);
      return null;
    });
    bridge.handle('screen.keepOn', async (payload: Object | undefined): Promise<Object | null> => {
      const input: KeepScreenOnInput = (payload ?? new Object()) as KeepScreenOnInput;
      await this.mainWindow?.setWindowKeepScreenOn(input.on === true);
      return null;
    });
    bridge.handle('rotation.status', async (): Promise<Object | null> => {
      return this.rotation.status();
    });
    bridge.handle('rotation.set', async (payload: Object | undefined): Promise<Object | null> => {
      const input: RotationInput = (payload ?? new Object()) as RotationInput;
      if (typeof input.lockWhenFolded !== 'boolean') {
        throw new Error('rotation.set needs lockWhenFolded');
      }
      return await this.rotation.setLockWhenFolded(input.lockWhenFolded);
    });
    if (BuildProfile.DEBUG) {
      // Debug builds only: check for a bundle now, optionally from another releases URL.
      bridge.handle('bundle.check', async (payload: Object | undefined): Promise<Object | null> => {
        const input: BundleCheckInput = (payload ?? new Object()) as BundleCheckInput;
        return new BundleCheckResult(await this.updates.checkNow(input.releases));
      });
    }
    bridge.handle('app.background', async (): Promise<Object | null> => {
      this.moveToBackground();
      return null;
    });
    bridge.handle('back.result', async (payload: Object | undefined): Promise<Object | null> => {
      const input: BackResultInput = (payload ?? new Object()) as BackResultInput;
      if (input.seq !== this.backSeq) {
        return null;
      }
      this.clearBackTimer();
      if (input.handled !== true) {
        this.moveToBackground();
      }
      return null;
    });
    bridge.handle('diagnostics', async (): Promise<Object | null> => {
      const diagnostics: Diagnostics = this.diagnostics();
      try {
        const active: notificationManager.NotificationRequest[] = await notificationManager.getActiveNotifications();
        diagnostics.activeNotifications = active.map((request: notificationManager.NotificationRequest) =>
          new ActiveNotification(request.id ?? -1, request.notificationSlotType ?? -1,
            request.content.notificationContentType ?? -1));
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'could not list active notifications');
      }
      return diagnostics;
    });
    bridge.handle('log', async (payload: Object | undefined): Promise<Object | null> => {
      const input: LogInput = (payload ?? new Object()) as LogInput;
      const message: string = input.message ?? '';
      if (input.level === 'error') {
        hilog.error(DOMAIN, 'PaseoWeb', '%{public}s', message);
      } else if (input.level === 'warn') {
        hilog.warn(DOMAIN, 'PaseoWeb', '%{public}s', message);
      } else {
        hilog.info(DOMAIN, 'PaseoWeb', '%{public}s', message);
      }
      return null;
    });
  }

  /**
   * A downloaded bundle has to reach `ready` within BOOT_TIMEOUT_MS of the page starting, counted
   * only while the app is in front: a frozen app boots nothing. The built-in bundle is not
   * checked; it is what the shell falls back to.
   */
  private armBootCheck(): void {
    this.clearBootTimer();
    this.bootCheckPending = false;
    if (this.bundle.current().id === BUILTIN_BUNDLE_ID) {
      return;
    }
    if (!this.foreground) {
      this.bootCheckPending = true;
      return;
    }
    this.bootTimer = setTimeout((): void => {
      this.bootTimer = -1;
      if (this.bridge.isPageReady()) {
        return;
      }
      if (!this.foreground) {
        this.bootCheckPending = true;
        return;
      }
      this.bootFailed();
    }, BOOT_TIMEOUT_MS);
  }

  private pageBooted(): void {
    this.clearBootTimer();
    this.bootCheckPending = false;
  }

  private bootFailed(): void {
    const failed: BundleSource = this.bundle.current();
    hilog.error(DOMAIN, TAG, 'web bundle %{public}s never became ready; serving the built-in one', failed.id);
    this.updates.markBad(failed.id);
    this.bundle.switchTo(this.builtIn);
    try {
      this.controller?.loadUrl(APP_ENTRY_URL);
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'reload with the built-in bundle failed');
    }
  }

  private clearBootTimer(): void {
    if (this.bootTimer !== -1) {
      clearTimeout(this.bootTimer);
      this.bootTimer = -1;
    }
  }

  private scheduleUpdateCheck(): void {
    if (this.updateTimer !== -1) {
      return;
    }
    this.updateTimer = setTimeout((): void => {
      this.updateTimer = -1;
      if (this.foreground) {
        this.updates.maybeCheck();
      }
    }, UPDATE_CHECK_DELAY_MS);
  }

  private clearBackTimer(): void {
    if (this.backTimer !== -1) {
      clearTimeout(this.backTimer);
      this.backTimer = -1;
    }
  }

  private backByHistory(): void {
    const controller: webview.WebviewController | null = this.controller;
    try {
      if (controller !== null && controller.accessBackward()) {
        controller.backward();
        return;
      }
    } catch (error) {
      // Not attached; fall through.
    }
    this.moveToBackground();
  }

  private moveToBackground(): void {
    this.context.moveAbilityToBackground().catch((error: BusinessError): void => {
      hilog.warn(DOMAIN, TAG, 'moveAbilityToBackground failed (code %{public}d)', error.code);
    });
  }

  private setSystemBars(dark: boolean, background: string): void {
    const mainWindow: window.Window | null = this.mainWindow;
    if (mainWindow === null) {
      return;
    }
    const content: string = dark ? '#FFFFFF' : '#000000';
    const properties: window.SystemBarProperties = {
      statusBarColor: background,
      statusBarContentColor: content,
      navigationBarColor: background,
      navigationBarContentColor: content,
    };
    mainWindow.setWindowSystemBarProperties(properties).catch((error: BusinessError): void => {
      hilog.warn(DOMAIN, TAG, 'system bar update failed (code %{public}d)', error.code);
    });
    try {
      mainWindow.setWindowBackgroundColor(background);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'window background update failed');
    }
  }

  /**
   * A network switch kills sockets without a close event. The page is told so
   * it can probe its connections instead of waiting out a heartbeat timeout.
   */
  private watchNetwork(): void {
    try {
      const netConnection: connection.NetConnection = connection.createNetConnection();
      netConnection.on('netAvailable', (): void => {
        this.networkChanged(true);
      });
      netConnection.on('netLost', (): void => {
        this.networkChanged(false);
      });
      netConnection.on('netUnavailable', (): void => {
        this.networkChanged(false);
      });
      netConnection.register((error: BusinessError): void => {
        if (error) {
          hilog.warn(DOMAIN, TAG, 'network watch failed (code %{public}d)', error.code);
        }
      });
      this.netConnection = netConnection;
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'network watch unavailable');
    }
  }

  private networkChanged(available: boolean): void {
    this.networkAvailable = available;
    if (this.networkTimer !== -1) {
      clearTimeout(this.networkTimer);
    }
    this.networkTimer = setTimeout((): void => {
      this.networkTimer = -1;
      this.bridge.emit('network', new NetworkPayload(this.networkAvailable));
    }, NETWORK_SETTLE_MS);
  }
}

function isOpaqueHexColor(value: string | undefined): boolean {
  return value !== undefined && /^#[0-9a-fA-F]{6}$/.test(value);
}
