/*
 * M0/V1: does the ArkTS NaCl port interoperate with the Node implementation?
 *
 * The vectors come from tweetnacl 1.0.3 via tools/gen-vectors.mjs. Both
 * directions are covered on-device: opening a Node-sealed bundle, and re-sealing
 * with the same fixed nonce and matching the Node ciphertext byte for byte.
 * Node-side equivalence of the port itself is covered by tools/verify-port.mjs.
 */

import { describe, expect, it } from '@ohos/hypium';
import { util } from '@kit.ArkTS';
import { decodeBase64OrEmpty } from '../../../main/ets/core/crypto/Base64';
import {
  decrypt,
  deriveSharedKey,
  encrypt,
  exportPublicKey,
  generateKeyPair,
  importPublicKey,
  importSecretKey,
} from '../../../main/ets/core/crypto/Crypto';
import { boxAfter, boxOpenAfter, derivePublicKey, NONCE_LENGTH } from '../../../main/ets/core/crypto/NaclBox';
import { randomBytes } from '../../../main/ets/core/crypto/Random';
import {
  BASE64_SELFTEST_BASE64,
  BASE64_SELFTEST_BYTES,
  CLIENT_PUBLIC_KEY_BASE64,
  CLIENT_SECRET_KEY_BASE64,
  CRYPTO_VECTORS,
  CryptoVector,
  DAEMON_PUBLIC_KEY_BASE64,
  DAEMON_SECRET_KEY_BASE64,
  SHARED_KEY_BASE64,
} from '../../../main/ets/core/crypto/CryptoVectors';

const base64: util.Base64Helper = new util.Base64Helper();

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

/** Reports the first differing index so a failure points at a limb, not a blob. */
function describeMismatch(actual: Uint8Array, expected: Uint8Array): string {
  if (actual.length !== expected.length) {
    return `length ${actual.length} != ${expected.length}`;
  }
  for (let i: number = 0; i < actual.length; i++) {
    if (actual[i] !== expected[i]) {
      return `byte ${i}: ${actual[i]} != ${expected[i]}`;
    }
  }
  return 'equal';
}

function toBytes(value: ArrayBuffer): Uint8Array {
  return new Uint8Array(value);
}

export default function cryptoTest(): void {
  describe('CryptoE2EETest', () => {
    it('encodes base64 the same way the Node side does', 0, () => {
      const bytes: Uint8Array = new Uint8Array(BASE64_SELFTEST_BYTES);
      expect(base64.encodeToStringSync(bytes)).assertEqual(BASE64_SELFTEST_BASE64);
      expect(bytesEqual(base64.decodeSync(BASE64_SELFTEST_BASE64), bytes)).assertTrue();
    });

    it('derives the vector public keys from their secret keys', 0, () => {
      const clientSecret: Uint8Array = importSecretKey(CLIENT_SECRET_KEY_BASE64);
      const daemonSecret: Uint8Array = importSecretKey(DAEMON_SECRET_KEY_BASE64);
      expect(exportPublicKey(derivePublicKey(clientSecret))).assertEqual(CLIENT_PUBLIC_KEY_BASE64);
      expect(exportPublicKey(derivePublicKey(daemonSecret))).assertEqual(DAEMON_PUBLIC_KEY_BASE64);
    });

    it('agrees on the shared key from both sides', 0, () => {
      const clientSide: Uint8Array = deriveSharedKey(
        importSecretKey(CLIENT_SECRET_KEY_BASE64),
        importPublicKey(DAEMON_PUBLIC_KEY_BASE64),
      );
      const daemonSide: Uint8Array = deriveSharedKey(
        importSecretKey(DAEMON_SECRET_KEY_BASE64),
        importPublicKey(CLIENT_PUBLIC_KEY_BASE64),
      );
      expect(base64.encodeToStringSync(clientSide)).assertEqual(SHARED_KEY_BASE64);
      expect(base64.encodeToStringSync(daemonSide)).assertEqual(SHARED_KEY_BASE64);
    });

    it('opens every bundle sealed by the Node implementation', 0, () => {
      const sharedKey: Uint8Array = base64.decodeSync(SHARED_KEY_BASE64);
      for (const vector of CRYPTO_VECTORS) {
        const bundle: Uint8Array = base64.decodeSync(vector.bundleBase64);
        const expected: Uint8Array = decodeBase64OrEmpty(vector.plaintextBase64);
        const opened: Uint8Array = toBytes(decrypt(sharedKey, bundle.buffer as ArrayBuffer));
        expect(`${vector.name}: ${describeMismatch(opened, expected)}`).assertEqual(
          `${vector.name}: equal`,
        );
      }
    });

    it('reproduces the Node ciphertext byte for byte with a fixed nonce', 0, () => {
      const sharedKey: Uint8Array = base64.decodeSync(SHARED_KEY_BASE64);
      for (const vector of CRYPTO_VECTORS) {
        const plaintext: Uint8Array = decodeBase64OrEmpty(vector.plaintextBase64);
        const nonce: Uint8Array = base64.decodeSync(vector.nonceBase64);
        const expectedBundle: Uint8Array = base64.decodeSync(vector.bundleBase64);

        const ciphertext: Uint8Array = boxAfter(plaintext, nonce, sharedKey);
        const bundle: Uint8Array = new Uint8Array(nonce.length + ciphertext.length);
        bundle.set(nonce, 0);
        bundle.set(ciphertext, nonce.length);

        expect(`${vector.name}: ${describeMismatch(bundle, expectedBundle)}`).assertEqual(
          `${vector.name}: equal`,
        );
      }
    });

    it('rejects a tampered bundle', 0, () => {
      const sharedKey: Uint8Array = base64.decodeSync(SHARED_KEY_BASE64);
      const vector: CryptoVector = CRYPTO_VECTORS[CRYPTO_VECTORS.length - 1];
      const bundle: Uint8Array = base64.decodeSync(vector.bundleBase64);
      const nonce: Uint8Array = bundle.slice(0, NONCE_LENGTH);

      const tampered: Uint8Array = bundle.slice(NONCE_LENGTH);
      tampered[0] = tampered[0] ^ 0x01;
      expect(boxOpenAfter(tampered, nonce, sharedKey) === null).assertTrue();

      const wrongKey: Uint8Array = base64.decodeSync(SHARED_KEY_BASE64);
      wrongKey[0] = wrongKey[0] ^ 0x01;
      expect(boxOpenAfter(bundle.slice(NONCE_LENGTH), nonce, wrongKey) === null).assertTrue();
    });

    it('round-trips through the random-nonce path', 0, () => {
      const client = generateKeyPair();
      const daemon = generateKeyPair();
      const clientShared: Uint8Array = deriveSharedKey(client.secretKey, daemon.publicKey);
      const daemonShared: Uint8Array = deriveSharedKey(daemon.secretKey, client.publicKey);
      expect(bytesEqual(clientShared, daemonShared)).assertTrue();

      const message: string = '{"type":"ping","payload":"鸿蒙 🚀"}';
      const sealed: ArrayBuffer = encrypt(clientShared, message);
      const opened: Uint8Array = toBytes(decrypt(daemonShared, sealed));
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
      expect(decoder.decodeToString(opened)).assertEqual(message);
    });

    it('never reuses a nonce across two seals', 0, () => {
      const sharedKey: Uint8Array = base64.decodeSync(SHARED_KEY_BASE64);
      const first: Uint8Array = toBytes(encrypt(sharedKey, 'same plaintext'));
      const second: Uint8Array = toBytes(encrypt(sharedKey, 'same plaintext'));
      expect(bytesEqual(first.slice(0, NONCE_LENGTH), second.slice(0, NONCE_LENGTH))).assertFalse();
    });

    it('produces distinct random bytes of the requested length', 0, () => {
      const first: Uint8Array = randomBytes(32);
      const second: Uint8Array = randomBytes(32);
      expect(first.length).assertEqual(32);
      expect(bytesEqual(first, second)).assertFalse();

      let allZero: boolean = true;
      for (let i: number = 0; i < first.length; i++) {
        if (first[i] !== 0) {
          allZero = false;
          break;
        }
      }
      expect(allZero).assertFalse();
    });
  });
}
