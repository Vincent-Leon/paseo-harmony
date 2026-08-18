/*
 * Pairing offer parsing.
 *
 * The QR payload and the pairing link are the same string:
 *
 *   <appBaseUrl>/#offer=<base64url(JSON), unpadded>
 *
 * Find the payload by searching for `#offer=`, never by parsing the URL: the
 * scheme, host and path are not validated anywhere upstream and the base URL is
 * configurable, so `paseo://anything#offer=...` is equally valid.
 *
 * Two base64 alphabets live in one payload. The fragment is base64url without
 * padding; `daemonPublicKeyB64` inside it is standard base64 with padding, and
 * real keys contain `+` and `/`. Decoding the inner key with a url-safe decoder
 * silently corrupts it, which surfaces much later as a failed handshake.
 */

import { util } from '@kit.ArkTS';
import { decodeBase64 } from '../crypto/Base64';

const OFFER_MARKER: string = '#offer=';
const OFFER_VERSION: number = 2;
const PUBLIC_KEY_LENGTH: number = 32;
const DEFAULT_TLS_PORT: number = 443;

const textDecoder: util.TextDecoder = util.TextDecoder.create('utf-8');

interface OfferRelayJson {
  endpoint?: string;
  useTls?: boolean;
}

interface OfferJson {
  v?: number;
  serverId?: string;
  daemonPublicKeyB64?: string;
  relay?: OfferRelayJson;
}

export class ConnectionOffer {
  readonly serverId: string;
  readonly daemonPublicKeyB64: string;
  /** `host:port`, never a URL. The port is required. */
  readonly relayEndpoint: string;
  readonly useTls: boolean;

  constructor(serverId: string, daemonPublicKeyB64: string, relayEndpoint: string, useTls: boolean) {
    this.serverId = serverId;
    this.daemonPublicKeyB64 = daemonPublicKeyB64;
    this.relayEndpoint = relayEndpoint;
    this.useTls = useTls;
  }
}

function parsePort(endpoint: string): number {
  const separator: number = endpoint.lastIndexOf(':');
  if (separator < 0 || separator === endpoint.length - 1) {
    throw new Error(`Relay endpoint must include a port: ${endpoint}`);
  }
  const port: number = Number.parseInt(endpoint.slice(separator + 1), 10);
  if (Number.isNaN(port) || port <= 0 || port > 65535) {
    throw new Error(`Relay endpoint has an invalid port: ${endpoint}`);
  }
  return port;
}

/**
 * Parses a scanned QR payload or a pasted pairing link.
 *
 * Unknown fields are ignored rather than rejected, matching the upstream schema,
 * so a newer daemon that adds a field still pairs with this client.
 */
export function parseConnectionOffer(input: string): ConnectionOffer {
  const marker: number = input.indexOf(OFFER_MARKER);
  if (marker < 0) {
    throw new Error("Not a pairing link: no '#offer=' found");
  }

  const encoded: string = input.slice(marker + OFFER_MARKER.length).trim();
  if (encoded.length === 0) {
    throw new Error('Pairing link has an empty offer payload');
  }

  let json: string;
  try {
    json = textDecoder.decodeToString(decodeBase64(encoded));
  } catch (error) {
    const message: string = error instanceof Error ? error.message : String(error);
    throw new Error(`Could not decode the offer payload: ${message}`);
  }

  let offer: OfferJson;
  try {
    offer = JSON.parse(json) as OfferJson;
  } catch {
    throw new Error('Offer payload is not valid JSON');
  }

  if (offer.v !== OFFER_VERSION) {
    throw new Error(`Unsupported offer version ${offer.v} (expected ${OFFER_VERSION})`);
  }

  const serverId: string = offer.serverId ?? '';
  if (serverId.length === 0) {
    throw new Error('Offer is missing serverId');
  }

  const daemonPublicKeyB64: string = offer.daemonPublicKeyB64 ?? '';
  if (daemonPublicKeyB64.length === 0) {
    throw new Error('Offer is missing daemonPublicKeyB64');
  }
  let keyBytes: Uint8Array;
  try {
    keyBytes = decodeBase64(daemonPublicKeyB64);
  } catch (error) {
    const message: string = error instanceof Error ? error.message : String(error);
    throw new Error(`Daemon public key is not valid base64: ${message}`);
  }
  if (keyBytes.length !== PUBLIC_KEY_LENGTH) {
    throw new Error(`Daemon public key must be ${PUBLIC_KEY_LENGTH} bytes (got ${keyBytes.length})`);
  }

  const endpoint: string = offer.relay?.endpoint ?? '';
  if (endpoint.length === 0) {
    throw new Error('Offer is missing relay.endpoint');
  }
  const port: number = parsePort(endpoint);

  // A legacy offer omits useTls; the port is the only signal left. An explicit
  // false must survive, so only the absent case falls back.
  const useTls: boolean = offer.relay?.useTls ?? port === DEFAULT_TLS_PORT;

  return new ConnectionOffer(serverId, daemonPublicKeyB64, endpoint, useTls);
}
