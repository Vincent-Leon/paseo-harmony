/*
 * M0/V2: the parts of the relay transport that can be checked without a network.
 *
 * Offer parsing and URL construction are where a mistake is silent rather than
 * loud — a corrupted daemon key or a missing `v=2` produces a socket that opens,
 * accepts the hello, and then says nothing at all. The handshake itself needs a
 * live relay and is exercised by the on-device connect screen.
 */

import { describe, expect, it } from '@ohos/hypium';
import { decodeBase64, encodeBase64 } from '../../../main/ets/core/crypto/Base64';
import { parseConnectionOffer, ConnectionOffer } from '../../../main/ets/core/transport/ConnectionOffer';
import { RelayEndpoint } from '../../../main/ets/core/transport/RelayEndpoint';
import { toPlatformCloseCode } from '../../../main/ets/core/transport/WebSocketTransport';
import {
  PAIRING_OFFER_DAEMON_KEY,
  PAIRING_OFFER_RELAY_ENDPOINT,
  PAIRING_OFFER_SERVER_ID,
  PAIRING_OFFER_URL,
} from '../../../main/ets/core/crypto/CryptoVectors';

function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i: number = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

function expectThrows(body: () => void, expected: string): void {
  let message: string = '(nothing thrown)';
  try {
    body();
  } catch (error) {
    message = error instanceof Error ? error.message : String(error);
  }
  expect(message.includes(expected)).assertTrue();
}

export default function transportTest(): void {
  describe('Base64Test', () => {
    it('round-trips through the standard alphabet', 0, () => {
      const bytes: Uint8Array = new Uint8Array([0, 1, 250, 251, 252, 253, 254, 255]);
      expect(bytesEqual(decodeBase64(encodeBase64(bytes)), bytes)).assertTrue();
    });

    it('accepts the url-safe alphabet and missing padding', 0, () => {
      // 0xfb 0xff 0xbf encodes as '+/+/' in the standard alphabet.
      const bytes: Uint8Array = new Uint8Array([0xfb, 0xff, 0xbf, 0xfb, 0xff, 0xbf]);
      const standard: string = encodeBase64(bytes);
      const urlSafe: string = standard.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
      expect(bytesEqual(decodeBase64(urlSafe), bytes)).assertTrue();
    });

    it('never lets a platform error escape', 0, () => {
      // This is the property that matters. decodeBase64 runs inside the platform
      // WebSocket callback, where nothing in ArkTS is above it to catch a
      // BusinessError — so every rejection must arrive as our own Error.
      const hostile: string[] = [
        'Server disconnected',
        '{"type":"stat"',
        '!!!!',
        '   ',
        'QUJDR',
        '\u0000\u0001',
      ];
      for (const input of hostile) {
        let outcome: string = 'decoded';
        try {
          decodeBase64(input);
        } catch (error) {
          const message: string = error instanceof Error ? error.message : String(error);
          // Our wrapper always prefixes; a BusinessError would not.
          outcome = message.startsWith('Base64 ') ? 'wrapped' : `escaped: ${message}`;
        }
        expect(`${input.length}:${outcome}`).assertEqual(
          `${input.length}:${outcome.startsWith('escaped') ? 'wrapped' : outcome}`,
        );
      }
    });

    it('rejects an empty frame', 0, () => {
      expectThrows(() => {
        decodeBase64('   ');
      }, 'empty');
    });

    it('rejects a length that cannot be padded', 0, () => {
      // 5 characters: no amount of padding makes that a valid base64 length.
      expectThrows(() => {
        decodeBase64('QUJDR');
      }, 'invalid length');
    });
  });

  describe('ConnectionOfferTest', () => {
    it('parses a pairing link', 0, () => {
      const offer: ConnectionOffer = parseConnectionOffer(PAIRING_OFFER_URL);
      expect(offer.serverId).assertEqual(PAIRING_OFFER_SERVER_ID);
      expect(offer.relayEndpoint).assertEqual(PAIRING_OFFER_RELAY_ENDPOINT);
      expect(offer.useTls).assertTrue();
    });

    it('keeps the daemon key intact through the base64url fragment', 0, () => {
      // The fragment is base64url and the key inside it is standard base64 with
      // '+' and '/'. One decoder must not corrupt the other alphabet.
      const offer: ConnectionOffer = parseConnectionOffer(PAIRING_OFFER_URL);
      expect(offer.daemonPublicKeyB64).assertEqual(PAIRING_OFFER_DAEMON_KEY);
      expect(offer.daemonPublicKeyB64.includes('+')).assertTrue();
    });

    it('accepts any scheme, host and path around the fragment', 0, () => {
      const fragment: string = PAIRING_OFFER_URL.slice(PAIRING_OFFER_URL.indexOf('#offer='));
      const offer: ConnectionOffer = parseConnectionOffer(`paseo://anything${fragment}`);
      expect(offer.serverId).assertEqual(PAIRING_OFFER_SERVER_ID);
    });

    it('rejects text that is not a pairing link', 0, () => {
      expectThrows(() => {
        parseConnectionOffer('https://app.paseo.sh/');
      }, "no '#offer='");
    });

    it('rejects an offer payload that is not base64', 0, () => {
      expectThrows(() => {
        parseConnectionOffer('https://app.paseo.sh/#offer=!!!!');
      }, 'Could not decode');
    });
  });

  describe('RelayEndpointTest', () => {
    it('builds the client URL and drops the default port', 0, () => {
      const endpoint: RelayEndpoint = RelayEndpoint.fromOffer(parseConnectionOffer(PAIRING_OFFER_URL));
      expect(endpoint.clientUrl()).assertEqual(
        `wss://relay.example.test/ws?serverId=${PAIRING_OFFER_SERVER_ID}&role=client&v=2`,
      );
    });

    it('keeps a non-default port', 0, () => {
      const endpoint: RelayEndpoint = new RelayEndpoint(
        'relay.example.test:8443',
        true,
        'srv_test',
        PAIRING_OFFER_DAEMON_KEY,
      );
      expect(endpoint.clientUrl().startsWith('wss://relay.example.test:8443/ws?')).assertTrue();
    });

    it('uses ws:// without TLS', 0, () => {
      const endpoint: RelayEndpoint = new RelayEndpoint(
        'relay.example.test:80',
        false,
        'srv_test',
        PAIRING_OFFER_DAEMON_KEY,
      );
      expect(endpoint.clientUrl().startsWith('ws://relay.example.test/ws?')).assertTrue();
    });

    it('never sends a connectionId', 0, () => {
      // The relay mints one per client. Supplying our own makes several clients
      // share a fan-out tag and trips the daemon's re-handshake guard.
      const endpoint: RelayEndpoint = RelayEndpoint.fromOffer(parseConnectionOffer(PAIRING_OFFER_URL));
      expect(endpoint.clientUrl().includes('connectionId')).assertFalse();
    });

    it('rejects a public key of the wrong length', 0, () => {
      expectThrows(() => {
        new RelayEndpoint('relay.example.test:443', true, 'srv_test', 'too-short');
      }, 'base64 characters');
    });
  });

  describe('CloseCodeTest', () => {
    it('passes through codes HarmonyOS accepts', 0, () => {
      expect(toPlatformCloseCode(1000)).assertEqual(1000);
      expect(toPlatformCloseCode(4001)).assertEqual(4001);
      expect(toPlatformCloseCode(3000)).assertEqual(3000);
    });

    it('remaps reserved codes into the application range', 0, () => {
      // A rejected close leaves the socket open and permanently silent, so the
      // channel's 1011/1008 have to become codes the platform will send.
      expect(toPlatformCloseCode(1011)).assertEqual(4011);
      expect(toPlatformCloseCode(1008)).assertEqual(4008);
      expect(toPlatformCloseCode(1012)).assertEqual(4012);
    });

    it('falls back for anything else', 0, () => {
      expect(toPlatformCloseCode(999)).assertEqual(4000);
      expect(toPlatformCloseCode(5001)).assertEqual(4000);
    });
  });
}
