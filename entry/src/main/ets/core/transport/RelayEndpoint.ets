/*
 * Where to connect and who to trust.
 *
 * HarmonyOS cannot run WireGuard, so the direct-to-daemon route the upstream
 * docs describe is unavailable and the relay is the only transport. Everything
 * needed to reach a daemon through it is here: the relay host, the daemon's
 * server id, and the daemon's Curve25519 public key.
 *
 * The relay is untrusted infrastructure — it pairs two sockets by server id and
 * forwards frames it cannot read. Trust comes from the public key alone.
 */

import { ConnectionOffer } from './ConnectionOffer';

const RELAY_PROTOCOL_VERSION: string = '2';
const PUBLIC_KEY_BASE64_LENGTH: number = 44;
const DEFAULT_TLS_PORT: string = '443';
const DEFAULT_PLAIN_PORT: string = '80';

export class RelayEndpoint {
  /** Host and port, e.g. `relay.example.com:443`. */
  readonly endpoint: string;
  readonly useTls: boolean;
  /** Daemon identity on the relay, e.g. `srv_XXXXXXXXXXXX`. */
  readonly serverId: string;
  /** Daemon Curve25519 public key, standard padded base64. */
  readonly daemonPublicKeyBase64: string;

  constructor(endpoint: string, useTls: boolean, serverId: string, daemonPublicKeyBase64: string) {
    if (endpoint.length === 0) {
      throw new Error('Relay endpoint is empty');
    }
    if (serverId.length === 0) {
      throw new Error('Server id is empty');
    }
    if (daemonPublicKeyBase64.length !== PUBLIC_KEY_BASE64_LENGTH) {
      throw new Error(
        `Daemon public key must be ${PUBLIC_KEY_BASE64_LENGTH} base64 characters (got ${daemonPublicKeyBase64.length})`,
      );
    }
    this.endpoint = endpoint;
    this.useTls = useTls;
    this.serverId = serverId;
    this.daemonPublicKeyBase64 = daemonPublicKeyBase64;
  }

  static fromOffer(offer: ConnectionOffer): RelayEndpoint {
    return new RelayEndpoint(
      offer.relayEndpoint,
      offer.useTls,
      offer.serverId,
      offer.daemonPublicKeyB64,
    );
  }

  /**
   * The client-role relay URL.
   *
   * `v=2` is mandatory in substance even though the relay accepts its absence:
   * without it the socket joins a separate v1 session where no daemon is
   * listening, so it opens, accepts the hello, and stays silent forever.
   *
   * `connectionId` is never sent. The relay mints one per client; supplying one
   * makes several clients share a fan-out tag and a second key on the daemon's
   * open channel trips its re-handshake guard.
   *
   * The default port is dropped to match the reference URL builder, which round
   * trips through WHATWG URL (packages/protocol/src/daemon-endpoints.ts:189).
   */
  clientUrl(): string {
    const scheme: string = this.useTls ? 'wss' : 'ws';
    return `${scheme}://${this.hostForUrl()}/ws?serverId=${encodeURIComponent(this.serverId)}` +
      `&role=client&v=${RELAY_PROTOCOL_VERSION}`;
  }

  private hostForUrl(): string {
    const separator: number = this.endpoint.lastIndexOf(':');
    if (separator < 0) {
      return this.endpoint;
    }
    const port: string = this.endpoint.slice(separator + 1);
    const isDefault: boolean = this.useTls ? port === DEFAULT_TLS_PORT : port === DEFAULT_PLAIN_PORT;
    return isDefault ? this.endpoint.slice(0, separator) : this.endpoint;
  }

  /** Redacted form for logs and UI — the server id identifies the daemon. */
  describe(): string {
    const tail: string = this.serverId.length > 4 ? this.serverId.slice(-4) : this.serverId;
    return `${this.endpoint} (srv …${tail})`;
  }
}
