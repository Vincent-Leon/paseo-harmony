/*
 * @ohos.net.webSocket wrapped in the transport shape the encrypted channel wants.
 *
 * Differences from a browser WebSocket that this file has to absorb:
 *   - callbacks are AsyncCallback<T> — every event carries a BusinessError to
 *     check first — except 'error', which is an ErrorCallback with ONE argument.
 *     Mixing the arities reads the wrong slot without any complaint.
 *   - there is no readyState and no way to recover a missed 'open', so every
 *     listener is registered before connect() and the state is tracked here
 *   - send() resolves a boolean instead of throwing; a resolved false is a real
 *     failure and has to be surfaced or send errors are invisible
 *   - close codes outside 1000 and 3000-4999 are rejected with BusinessError 401.
 *     The channel closes with 1011 on a protocol fault, so codes are remapped
 *     here; otherwise a rejected close leaves the socket open and silent forever.
 *   - a used socket cannot be reconnected (BusinessError 2302003) and there is no
 *     destroy, so reconnecting means a brand new instance
 *
 * The DevEco Previewer auto-mocks this module and synchronously fires fake open,
 * message and close events at registration time. Nothing here can be validated
 * in the Previewer — use a device.
 */

import { webSocket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';

/** Protocol pings keep the relay hop alive; they say nothing about the daemon. */
const PING_INTERVAL_SECONDS: number = 20;
const PONG_TIMEOUT_SECONDS: number = 20;

const CLOSE_NORMAL: number = 1000;
const CLOSE_APP_RANGE_START: number = 3000;
const CLOSE_APP_RANGE_END: number = 4999;
const CLOSE_FALLBACK: number = 4000;
/** Reported upwards when the platform gives us a close with no usable code. */
const CLOSE_UNKNOWN: number = 4000;

export class TransportMessage {
  readonly data: string | ArrayBuffer;
  readonly isBinary: boolean;

  constructor(data: string | ArrayBuffer, isBinary: boolean) {
    this.data = data;
    this.isBinary = isBinary;
  }
}

export type TransportMessageHandler = (message: TransportMessage) => void;
export type TransportCloseHandler = (code: number, reason: string) => void;
export type TransportErrorHandler = (error: Error) => void;

/**
 * Maps an internal close code onto one HarmonyOS accepts.
 *
 * 1011 (internal error) and 1008 (policy violation) are what the channel uses on
 * a protocol fault, and both are outside the range the platform allows a client
 * to send. They become 4011 and 4008 so the intent survives on the wire.
 */
export function toPlatformCloseCode(code: number): number {
  if (code === CLOSE_NORMAL) {
    return CLOSE_NORMAL;
  }
  if (code >= CLOSE_APP_RANGE_START && code <= CLOSE_APP_RANGE_END) {
    return code;
  }
  // Reserved protocol codes (1001-1015) shift into the application range so the
  // original intent stays readable on the wire: 1011 -> 4011, 1008 -> 4008.
  if (code > CLOSE_NORMAL && code <= 1015) {
    return CLOSE_FALLBACK + code - 1000;
  }
  return CLOSE_FALLBACK;
}

export class WebSocketTransport {
  private socket: webSocket.WebSocket | null = null;
  private closed: boolean = false;

  onmessage: TransportMessageHandler | null = null;
  onclose: TransportCloseHandler | null = null;
  onerror: TransportErrorHandler | null = null;

  /** Resolves once the socket is open. Rejects if the connect call fails. */
  async connect(url: string): Promise<void> {
    if (this.socket !== null) {
      throw new Error('Transport already connected; create a new one to reconnect');
    }

    const socket: webSocket.WebSocket = webSocket.createWebSocket();
    this.socket = socket;

    socket.on('message', (error: BusinessError, value: string | ArrayBuffer) => {
      if (error) {
        this.emitError(new Error(`WebSocket message error (code ${error.code}: ${error.message})`));
        return;
      }
      const isBinary: boolean = typeof value !== 'string';
      this.onmessage?.(new TransportMessage(value, isBinary));
    });

    socket.on('close', (error: BusinessError, result: webSocket.CloseResult) => {
      if (this.closed) {
        return;
      }
      this.closed = true;

      // A close always reaches the channel, including the error branch: leaving
      // it Open over a dead socket strands its timers and its reconnect signal.
      if (error) {
        this.emitError(new Error(`WebSocket close error (code ${error.code}: ${error.message})`));
        this.onclose?.(CLOSE_UNKNOWN, `close event failed (code ${error.code}: ${error.message})`);
      } else {
        this.onclose?.(result.code, result.reason);
      }
      this.teardown();
    });

    // ErrorCallback takes one argument, unlike the AsyncCallback events above.
    socket.on('error', (error: BusinessError) => {
      if (this.closed) {
        // A discarded socket can still report; attributing that to the current
        // attempt would blame the wrong connection.
        return;
      }
      this.emitError(new Error(`WebSocket error (code ${error.code}: ${error.message})`));
    });

    const options: webSocket.WebSocketRequestOptions = {
      // Defaults to 'system'; an MDM or VPN proxy would otherwise intercept the
      // upgrade and surface as an opaque 2302999.
      proxy: 'no-proxy',
      pingInterval: PING_INTERVAL_SECONDS,
      pongTimeout: PONG_TIMEOUT_SECONDS,
    };

    try {
      const opened: boolean = await socket.connect(url, options);
      if (!opened) {
        throw new Error(`Relay refused the connection to ${url}`);
      }
    } catch (error) {
      this.teardown();
      const businessError = error as BusinessError;
      throw new Error(`Failed to connect to ${url}: ${describeConnectError(businessError)}`);
    }
  }

  async send(data: string | ArrayBuffer): Promise<void> {
    const socket: webSocket.WebSocket | null = this.socket;
    if (socket === null || this.closed) {
      throw new Error('Transport is not connected');
    }
    let accepted: boolean;
    try {
      accepted = await socket.send(data);
    } catch (error) {
      const businessError = error as BusinessError;
      throw new Error(`Send failed (code ${businessError.code}: ${businessError.message})`);
    }
    if (!accepted) {
      throw new Error('Send was rejected by the platform');
    }
  }

  /**
   * Closes and reports it upwards.
   *
   * The close event is suppressed for a close we initiated (the listener bails
   * on `closed`), so without the synthetic callback the channel would never
   * learn its own session ended — leaving its liveness timer running and the
   * caller with no reconnect signal.
   */
  async close(code?: number, reason?: string): Promise<void> {
    const socket: webSocket.WebSocket | null = this.socket;
    if (socket === null || this.closed) {
      return;
    }
    this.closed = true;
    try {
      const options: webSocket.WebSocketCloseOptions = {
        code: toPlatformCloseCode(code ?? CLOSE_NORMAL),
        reason: reason ?? '',
      };
      await socket.close(options);
    } catch {
      // The socket may already be gone; closing twice is not worth raising.
    }
    this.teardown();
    this.onclose?.(code ?? CLOSE_NORMAL, reason ?? '');
  }

  isClosed(): boolean {
    return this.closed;
  }

  /** off() with the callback omitted drops every listener for that event. */
  private teardown(): void {
    const socket: webSocket.WebSocket | null = this.socket;
    if (socket === null) {
      return;
    }
    try {
      socket.off('message');
      socket.off('close');
      socket.off('error');
    } catch {
      // Best effort: the socket may already be torn down.
    }
    this.socket = null;
  }

  private emitError(error: Error): void {
    if (this.onerror !== null) {
      this.onerror(error);
    }
  }
}

function describeConnectError(error: BusinessError): string {
  const code: number = error.code;
  if (code === 201) {
    return 'missing ohos.permission.INTERNET (declare it in module.json5)';
  }
  if (code === 2302001) {
    return 'malformed URL';
  }
  if (code === 2302003) {
    return 'this socket was already used; create a new one per attempt';
  }
  if (code === 2302998) {
    return 'domain not on the atomic service allowlist';
  }
  if (code === 2302999) {
    return 'internal error — check that the upgrade is not being negotiated over HTTP/2, and that no system proxy is intercepting';
  }
  return `code ${code}: ${error.message}`;
}
