/*
 * The channel between the web app and this shell.
 *
 * The page calls window.paseoHarmony.post(json) to send a request, and the shell
 * answers by evaluating window.__paseoHarmonyReceive(json) in the page. Events
 * the shell raises on its own (lifecycle, back, notification taps) travel the
 * same way. The page side lives in the Paseo app as src/harmony/host.ts; the
 * message shapes there and here have to agree.
 *
 * Requests are posted through an async proxy method, so the page never blocks
 * on the ArkTS thread, and answered by id. Only hostInfo() is synchronous: the
 * page reads it once at startup, before it renders anything that depends on it.
 *
 * Events raised before the page has announced itself with a "ready" request are
 * queued, because a notification tap that cold-starts the app arrives long
 * before the bundle has loaded.
 */

import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoBridge';

/** Events kept for a page that is not ready yet; older ones are dropped first. */
const MAX_QUEUED_EVENTS: number = 64;

export const BRIDGE_OBJECT_NAME: string = 'paseoHarmony';
export const BRIDGE_SYNC_METHODS: string[] = ['hostInfo'];
export const BRIDGE_ASYNC_METHODS: string[] = ['post'];

/**
 * What this shell offers the page: request types, events and their payload fields. A downloaded
 * web bundle states the level it needs (`shellApi` in harmony-web.json), and the shell serves it
 * only when that is not above this. Raise it when the page starts relying on something new here;
 * the Paseo fork's .fork/harmony-shell-api then names the new level for the bundles it builds.
 */
export const SHELL_API: number = 1;

/** A request from the page. An id of 0 means nobody waits for the answer. */
interface BridgeRequest {
  id: number;
  type: string;
  payload?: Object;
}

class BridgeResponse {
  kind: string = 'response';
  id: number;
  ok: boolean;
  result: Object | null;
  error: string | null;

  constructor(id: number, ok: boolean, result: Object | null, error: string | null) {
    this.id = id;
    this.ok = ok;
    this.result = result;
    this.error = error;
  }
}

class BridgeEvent {
  kind: string = 'event';
  type: string;
  payload: Object | null;

  constructor(type: string, payload: Object | null) {
    this.type = type;
    this.payload = payload;
  }
}

export type RequestHandler = (payload: Object | undefined) => Promise<Object | null>;
export type InfoProvider = () => Object;

export class HostBridge {
  private controller: webview.WebviewController | null = null;
  private handlers: Map<string, RequestHandler> = new Map<string, RequestHandler>();
  private pageReady: boolean = false;
  private queued: string[] = [];
  private infoProvider: InfoProvider = (): Object => new Object();
  private readyListener: (() => void) | null = null;

  attach(controller: webview.WebviewController): void {
    this.controller = controller;
  }

  /** The page's JavaScript state is gone (navigation, reload, render crash). */
  pageReset(): void {
    this.pageReady = false;
  }

  isPageReady(): boolean {
    return this.pageReady;
  }

  onReady(listener: () => void): void {
    this.readyListener = listener;
  }

  handle(type: string, handler: RequestHandler): void {
    this.handlers.set(type, handler);
  }

  setInfoProvider(provider: InfoProvider): void {
    this.infoProvider = provider;
  }

  hostInfo(): string {
    return JSON.stringify(this.infoProvider());
  }

  receive(message: string): void {
    let request: BridgeRequest;
    try {
      request = JSON.parse(message) as BridgeRequest;
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'dropped a message that is not JSON');
      return;
    }
    if (typeof request.type !== 'string') {
      hilog.warn(DOMAIN, TAG, 'dropped a message without a type');
      return;
    }
    const id: number = typeof request.id === 'number' ? request.id : 0;

    if (request.type === 'ready') {
      this.markReady();
      this.respond(id, true, null, null);
      return;
    }

    const handler: RequestHandler | undefined = this.handlers.get(request.type);
    if (handler === undefined) {
      this.respond(id, false, null, `unknown request: ${request.type}`);
      return;
    }

    handler(request.payload)
      .then((result: Object | null): void => {
        this.respond(id, true, result, null);
      })
      .catch((error: Object): void => {
        const reason: string = error instanceof Error ? error.message : JSON.stringify(error);
        hilog.warn(DOMAIN, TAG, '%{public}s failed: %{public}s', request.type, reason);
        this.respond(id, false, null, reason);
      });
  }

  emit(type: string, payload: Object | null): void {
    const message: string = JSON.stringify(new BridgeEvent(type, payload));
    if (!this.pageReady) {
      this.queued.push(message);
      if (this.queued.length > MAX_QUEUED_EVENTS) {
        this.queued.shift();
      }
      return;
    }
    this.deliver(message);
  }

  private markReady(): void {
    this.pageReady = true;
    const pending: string[] = this.queued;
    this.queued = [];
    for (const message of pending) {
      this.deliver(message);
    }
    this.readyListener?.();
  }

  private respond(id: number, ok: boolean, result: Object | null, error: string | null): void {
    if (id === 0) {
      return;
    }
    this.deliver(JSON.stringify(new BridgeResponse(id, ok, result, error)));
  }

  private deliver(message: string): void {
    const controller: webview.WebviewController | null = this.controller;
    if (controller === null) {
      return;
    }
    // Stringified twice: once into the message, once into a JS string literal.
    const script: string =
      `window.__paseoHarmonyReceive && window.__paseoHarmonyReceive(${JSON.stringify(message)});`;
    try {
      controller.runJavaScript(script).catch((error: Object): void => {
        hilog.warn(DOMAIN, TAG, 'delivery failed: %{public}s', JSON.stringify(error));
      });
    } catch (error) {
      // The controller is not attached to a Web component yet, or any more.
      hilog.warn(DOMAIN, TAG, 'delivery skipped: web not attached');
    }
  }
}

/**
 * The object injected as window.paseoHarmony.
 *
 * Kept separate from HostBridge so the page can reach exactly these two methods
 * and nothing else on the bridge.
 */
export class BridgeProxy {
  private bridge: HostBridge;

  constructor(bridge: HostBridge) {
    this.bridge = bridge;
  }

  post(message: string): void {
    this.bridge.receive(message);
  }

  hostInfo(): string {
    return this.bridge.hostInfo();
  }
}
