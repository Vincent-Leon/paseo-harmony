/*
 * E2EE primitives for the Paseo relay protocol.
 *
 * Wire-compatible with packages/relay/src/crypto.ts in the upstream repo:
 *   key exchange  Curve25519 (box.before)
 *   encryption    XSalsa20-Poly1305 (box.after / box.open.after)
 *   bundle        [nonce (24 bytes)][ciphertext...]
 *
 * Keep this file byte-oriented. The encrypted channel decides whether a frame
 * goes on the wire as binary or base64; crypto must never infer frame kind from
 * plaintext contents.
 */

import { util } from '@kit.ArkTS';
import {
  boxAfter,
  boxBefore,
  boxOpenAfter,
  derivePublicKey,
  NONCE_LENGTH,
  PUBLIC_KEY_LENGTH,
  SECRET_KEY_LENGTH,
  BoxKeyPair,
} from './NaclBox';
import { randomBytes } from './Random';

const base64Helper: util.Base64Helper = new util.Base64Helper();
const textEncoder: util.TextEncoder = new util.TextEncoder();

export type KeyPair = BoxKeyPair;
export type SharedKey = Uint8Array;

export function generateKeyPair(): KeyPair {
  const secretKey: Uint8Array = randomBytes(SECRET_KEY_LENGTH);
  return new BoxKeyPair(derivePublicKey(secretKey), secretKey);
}

export function exportPublicKey(publicKey: Uint8Array): string {
  if (publicKey.length !== PUBLIC_KEY_LENGTH) {
    throw new Error(`Invalid public key length (expected ${PUBLIC_KEY_LENGTH})`);
  }
  return base64Helper.encodeToStringSync(publicKey);
}

export function importPublicKey(base64: string): Uint8Array {
  const bytes: Uint8Array = base64Helper.decodeSync(base64);
  if (bytes.length !== PUBLIC_KEY_LENGTH) {
    throw new Error(`Invalid public key length (expected ${PUBLIC_KEY_LENGTH})`);
  }
  return bytes;
}

export function exportSecretKey(secretKey: Uint8Array): string {
  if (secretKey.length !== SECRET_KEY_LENGTH) {
    throw new Error(`Invalid secret key length (expected ${SECRET_KEY_LENGTH})`);
  }
  return base64Helper.encodeToStringSync(secretKey);
}

export function importSecretKey(base64: string): Uint8Array {
  const bytes: Uint8Array = base64Helper.decodeSync(base64);
  if (bytes.length !== SECRET_KEY_LENGTH) {
    throw new Error(`Invalid secret key length (expected ${SECRET_KEY_LENGTH})`);
  }
  return bytes;
}

export function deriveSharedKey(ourSecretKey: Uint8Array, peerPublicKey: Uint8Array): SharedKey {
  return boxBefore(peerPublicKey, ourSecretKey);
}

/** Encrypts to the binary bundle `[nonce (24)][ciphertext...]`. */
export function encrypt(sharedKey: SharedKey, data: string | ArrayBuffer): ArrayBuffer {
  const plaintext: Uint8Array =
    typeof data === 'string' ? textEncoder.encodeInto(data) : new Uint8Array(data);
  const nonce: Uint8Array = randomBytes(NONCE_LENGTH);
  const ciphertext: Uint8Array = boxAfter(plaintext, nonce, sharedKey);

  const bundle: Uint8Array = new Uint8Array(nonce.length + ciphertext.length);
  bundle.set(nonce, 0);
  bundle.set(ciphertext, nonce.length);
  return toArrayBuffer(bundle);
}

export function decrypt(sharedKey: SharedKey, data: ArrayBuffer): ArrayBuffer {
  const bytes: Uint8Array = new Uint8Array(data);
  if (bytes.length < NONCE_LENGTH) {
    throw new Error('Ciphertext bundle too short');
  }

  const nonce: Uint8Array = bytes.slice(0, NONCE_LENGTH);
  const ciphertext: Uint8Array = bytes.slice(NONCE_LENGTH);
  const opened: Uint8Array | null = boxOpenAfter(ciphertext, nonce, sharedKey);
  if (opened === null) {
    throw new Error('Decryption failed');
  }
  return toArrayBuffer(opened);
}

export function decryptToString(sharedKey: SharedKey, data: ArrayBuffer): string {
  const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
  return decoder.decodeToString(new Uint8Array(decrypt(sharedKey, data)));
}

/** Copies into a standalone buffer: `Uint8Array.buffer` can be a larger view. */
function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const copy: Uint8Array = new Uint8Array(bytes.length);
  copy.set(bytes, 0);
  return copy.buffer as ArrayBuffer;
}
