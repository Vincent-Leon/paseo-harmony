/*
 * The application protocol on top of the encrypted channel.
 *
 * Two handshakes have to complete before a client is connected, and missing the
 * second one is diagnosed at the wrong end of the wire:
 *
 *   transport    e2ee_hello -> e2ee_ready   (plaintext, answered by the daemon)
 *   application  hello      -> server_info  (encrypted, answered by the daemon)
 *
 * The daemon arms a 15s hello timeout the moment it sends `e2ee_ready`. Miss it
 * and the daemon closes with 4001, which reaches the client as the relay's
 * 1012 "Server disconnected" — pointing at the relay for a client-side fault.
 * So the hello goes out synchronously from onopen, never after an await.
 */

import { util } from '@kit.ArkTS';
import { ChannelPayload, EncryptedChannel } from './EncryptedChannel';
import { RelayEndpoint } from './RelayEndpoint';
import { RpcClient } from './RpcClient';
import { WebSocketTransport } from './WebSocketTransport';

/** Strict equality against 1 upstream; this is not a minimum. */
const PROTOCOL_VERSION: number = 1;
const CONNECT_TIMEOUT_MS: number = 15000;
const PING_INTERVAL_MS: number = 10000;
const PONG_TIMEOUT_MS: number = 15000;
const MAX_PING_FAILURES: number = 2;

export class ServerInfo {
  readonly serverId: string;
  readonly hostname: string | null;
  readonly version: string | null;
  readonly desktopManaged: boolean;
  readonly features: Record<string, boolean>;

  constructor(
    serverId: string,
    hostname: string | null,
    version: string | null,
    desktopManaged: boolean,
    features: Record<string, boolean>,
  ) {
    this.serverId = serverId;
    this.hostname = hostname;
    this.version = version;
    this.desktopManaged = desktopManaged;
    this.features = features;
  }

  /**
   * Capability gate. Upstream's rule is one check, then run the feature or tell
   * the user to update the host — no fallback paths.
   */
  hasFeature(name: string): boolean {
    return this.features[name] === true;
  }

  featureCount(): number {
    return Object.keys(this.features).length;
  }
}

class ClientCapabilities {
  /**
   * Without this the daemon fans out agent_stream for every agent on the host.
   * On a mobile relay link that is the difference between a trickle and every
   * token of every running agent.
   */
  selective_agent_timeline: boolean = true;
}

class ClientHello {
  type: string = 'hello';
  clientId: string;
  /** A closed enum upstream: mobile | browser | cli | mcp. "harmony" fails validation. */
  clientType: string = 'mobile';
  protocolVersion: number = PROTOCOL_VERSION;
  appVersion: string;
  capabilities: ClientCapabilities = new ClientCapabilities();

  constructor(clientId: string, appVersion: string) {
    this.clientId = clientId;
    this.appVersion = appVersion;
  }
}

class PingMessage {
  type: string = 'ping';
}

interface StatusPayloadJson {
  status?: string;
  serverId?: string;
  hostname?: string;
  version?: string;
  desktopManaged?: boolean;
  features?: Record<string, boolean>;
}

interface SessionMessageJson {
  type?: string;
  payload?: StatusPayloadJson;
}

interface InboundJson {
  type?: string;
  message?: SessionMessageJson;
}

export type ServerInfoHandler = (info: ServerInfo) => void;
export type PayloadHandler = (payload: ChannelPayload) => void;
export type ConnectionCloseHandler = (code: number, reason: string) => void;
export type ConnectionErrorHandler = (error: Error) => void;

export function generateClientId(): string {
  return `cid_harmony_${util.generateRandomUUID(false).replace(/-/g, '')}`;
}

export class DaemonConnection {
  private endpoint: RelayEndpoint;
  private clientId: string;
  private appVersion: string;
  private transport: WebSocketTransport | null = null;
  private channel: EncryptedChannel | null = null;
  private serverInfo: ServerInfo | null = null;
  readonly rpc: RpcClient;

  private pingTimer: number = -1;
  private pongDeadlineTimer: number = -1;
  private pingFailures: number = 0;
  /** Instance state, not a closure: disconnect() has to be able to cancel it. */
  private connectDeadline: number = -1;
  private connectSettled: boolean = false;
  /** A close we asked for is not an error, and must not be reported as one. */
  private disconnecting: boolean = false;

  onserverinfo: ServerInfoHandler | null = null;
  onmessage: PayloadHandler | null = null;
  onclose: ConnectionCloseHandler | null = null;
  onerror: ConnectionErrorHandler | null = null;
  /** Fires when liveness pings fail repeatedly; the caller decides to reconnect. */
  onlivenesslost: ConnectionErrorHandler | null = null;

  constructor(endpoint: RelayEndpoint, clientId: string, appVersion: string) {
    this.endpoint = endpoint;
    this.clientId = clientId;
    this.appVersion = appVersion;
    this.rpc = new RpcClient((json: string): void => {
      this.send(json);
    });
  }

  getServerInfo(): ServerInfo | null {
    return this.serverInfo;
  }

  usesBinaryCiphertext(): boolean {
    return this.channel?.usesBinaryCiphertext() === true;
  }

  /**
   * Connects and resolves with `server_info`, which is the point at which the
   * daemon considers the client connected. There is no connect timeout in the
   * platform API, so the deadline is enforced here: a blackholed host otherwise
   * leaves connect() pending forever with no error event.
   */
  async connect(): Promise<ServerInfo> {
    if (this.transport !== null) {
      throw new Error('Already connected; create a new connection to reconnect');
    }

    const transport: WebSocketTransport = new WebSocketTransport();
    const channel: EncryptedChannel = new EncryptedChannel(
      transport,
      this.endpoint.daemonPublicKeyBase64,
    );
    this.transport = transport;
    this.channel = channel;

    this.connectSettled = false;
    return new Promise<ServerInfo>((resolve, reject) => {
      this.connectDeadline = setTimeout((): void => {
        if (this.connectSettled) {
          return;
        }
        this.connectSettled = true;
        this.connectDeadline = -1;
        this.teardown();
        reject(new Error(`No server_info within ${CONNECT_TIMEOUT_MS}ms`));
      }, CONNECT_TIMEOUT_MS);

      const fail = (error: Error): void => {
        if (this.connectSettled) {
          // Already connected: the close path owns teardown, so only report.
          this.onerror?.(error);
          return;
        }
        this.connectSettled = true;
        this.clearConnectDeadline();
        this.teardown();
        reject(error);
      };

      channel.onopen = (): void => {
        // Synchronous: the daemon's 15s hello clock is already running.
        channel.send(JSON.stringify(new ClientHello(this.clientId, this.appVersion)));
      };

      channel.onmessage = (payload: ChannelPayload): void => {
        const info: ServerInfo | null = this.handlePayload(payload);
        if (info !== null && !this.connectSettled) {
          this.connectSettled = true;
          this.clearConnectDeadline();
          this.startLiveness();
          resolve(info);
        }
      };

      channel.onerror = (error: Error): void => {
        fail(error);
      };

      channel.onclose = (code: number, reason: string): void => {
        // Drop the references before notifying: a handler that reconnects must
        // not find the dead channel still installed.
        this.stopLiveness();
        this.channel = null;
        this.transport = null;
        this.rpc.rejectAll(`connection closed (${code})`);
        this.onclose?.(code, reason);
        if (!this.disconnecting) {
          fail(new Error(`Connection closed (${code}): ${reason}`));
        }
      };

      transport
        .connect(this.endpoint.clientUrl())
        .then((): void => {
          channel.startHandshake();
        })
        .catch((error: Error): void => {
          fail(error);
        });
    });
  }

  /** Sends an already-serialised application message over the encrypted channel. */
  send(message: string): void {
    const channel: EncryptedChannel | null = this.channel;
    if (channel === null) {
      throw new Error('Not connected');
    }
    channel.send(message);
  }

  async disconnect(): Promise<void> {
    this.disconnecting = true;
    this.stopLiveness();
    this.clearConnectDeadline();
    this.connectSettled = true;
    const channel: EncryptedChannel | null = this.channel;
    this.channel = null;
    this.transport = null;
    if (channel !== null) {
      await channel.close(1000, 'client disconnect');
    }
  }

  private clearConnectDeadline(): void {
    if (this.connectDeadline !== -1) {
      clearTimeout(this.connectDeadline);
      this.connectDeadline = -1;
    }
  }

  /** Returns the ServerInfo when this payload was one, otherwise null. */
  private handlePayload(payload: ChannelPayload): ServerInfo | null {
    this.onmessage?.(payload);

    // Anything that decrypted came from the daemon, so it clears the liveness
    // strike count. Counting only pongs would reconnect a busy-but-healthy link.
    this.pingFailures = 0;

    if (payload.isBinary || payload.text === null) {
      // Binary frames (terminal streams) are not decoded at this milestone, but
      // they must not be treated as an error.
      return null;
    }

    // The RPC layer claims anything a caller is waiting for; what it does not
    // claim falls through to the status handling below.
    this.rpc.dispatch(payload.text);

    let inbound: InboundJson;
    try {
      inbound = JSON.parse(payload.text) as InboundJson;
    } catch {
      // Unknown or non-JSON payloads are ignored on purpose: validating against
      // the full upstream union would make a newer daemon break this client.
      return null;
    }

    if (inbound.type === 'pong') {
      this.handlePong();
      return null;
    }

    if (inbound.type !== 'session') {
      return null;
    }

    const payloadJson: StatusPayloadJson | undefined = inbound.message?.payload;
    if (inbound.message?.type !== 'status' || payloadJson?.status !== 'server_info') {
      return null;
    }

    const serverId: string = (payloadJson.serverId ?? '').trim();
    if (serverId.length === 0) {
      return null;
    }

    const info: ServerInfo = new ServerInfo(
      serverId,
      payloadJson.hostname ?? null,
      payloadJson.version ?? null,
      payloadJson.desktopManaged === true,
      payloadJson.features ?? {},
    );

    // server_info is re-broadcast whenever host capabilities change; the newest
    // one wins rather than being treated as a protocol error.
    this.serverInfo = info;
    this.onserverinfo?.(info);
    return info;
  }

  /**
   * The daemon holds a 45s lease on the socket that any inbound frame renews, so
   * pinging is all-or-nothing: a steady 10s timer, or never. Pinging once and
   * stopping is worse than not pinging at all.
   */
  private startLiveness(): void {
    this.stopLiveness();
    this.pingFailures = 0;
    this.pingTimer = setInterval((): void => {
      this.sendPing();
    }, PING_INTERVAL_MS);
  }

  private sendPing(): void {
    const channel: EncryptedChannel | null = this.channel;
    if (channel === null || !channel.isOpen()) {
      return;
    }
    if (this.pongDeadlineTimer !== -1) {
      // A pong for the previous ping never arrived.
      return;
    }

    channel.send(JSON.stringify(new PingMessage()));
    this.pongDeadlineTimer = setTimeout((): void => {
      this.pongDeadlineTimer = -1;
      this.pingFailures += 1;
      if (this.pingFailures >= MAX_PING_FAILURES) {
        this.stopLiveness();
        const error: Error = new Error(
          `No pong after ${MAX_PING_FAILURES} attempts (${PONG_TIMEOUT_MS}ms each)`,
        );
        // Close rather than going quiet: the daemon's 45s socket lease would
        // otherwise keep a dead session nominally alive on its side.
        this.channel?.close(1001, 'liveness lost').catch((): void => {
          // Reported through onlivenesslost below.
        });
        this.onlivenesslost?.(error);
      }
    }, PONG_TIMEOUT_MS);
  }

  private handlePong(): void {
    if (this.pongDeadlineTimer !== -1) {
      clearTimeout(this.pongDeadlineTimer);
      this.pongDeadlineTimer = -1;
    }
    this.pingFailures = 0;
  }

  private stopLiveness(): void {
    if (this.pingTimer !== -1) {
      clearInterval(this.pingTimer);
      this.pingTimer = -1;
    }
    if (this.pongDeadlineTimer !== -1) {
      clearTimeout(this.pongDeadlineTimer);
      this.pongDeadlineTimer = -1;
    }
  }

  private teardown(): void {
    this.stopLiveness();
    this.clearConnectDeadline();
    const channel: EncryptedChannel | null = this.channel;
    this.channel = null;
    this.transport = null;
    channel?.close(1000, 'connect aborted').catch((): void => {
      // Already closing.
    });
  }
}
