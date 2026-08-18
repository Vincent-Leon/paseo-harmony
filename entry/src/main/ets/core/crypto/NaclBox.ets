/*
 * NaCl box API on top of the ported low-level primitives.
 *
 * Mirrors tweetnacl's `nacl.box.before` / `nacl.box.after` / `nacl.box.open.after`,
 * including the zero-padding dance secretbox requires. Everything here is pure
 * computation with no HarmonyOS dependency, so tools/verify-port.mjs can run it
 * on Node and diff it against tweetnacl itself.
 *
 * Key generation is not here: it needs a PRNG, which lives in Random.ets.
 */

import {
  crypto_box_beforenm,
  crypto_scalarmult_base,
  crypto_secretbox,
  crypto_secretbox_open,
} from './NaclLowLevel';

export const PUBLIC_KEY_LENGTH: number = 32;
export const SECRET_KEY_LENGTH: number = 32;
export const SHARED_KEY_LENGTH: number = 32;
export const NONCE_LENGTH: number = 24;
export const BOX_OVERHEAD_LENGTH: number = 16;

const ZERO_BYTES: number = 32;
const BOX_ZERO_BYTES: number = 16;

export class BoxKeyPair {
  publicKey: Uint8Array;
  secretKey: Uint8Array;

  constructor(publicKey: Uint8Array, secretKey: Uint8Array) {
    this.publicKey = publicKey;
    this.secretKey = secretKey;
  }
}

function requireLength(value: Uint8Array, expected: number, what: string): void {
  if (value.length !== expected) {
    throw new Error(`Invalid ${what} length (expected ${expected}, got ${value.length})`);
  }
}

/** Derives the Curve25519 public key for a secret key. */
export function derivePublicKey(secretKey: Uint8Array): Uint8Array {
  requireLength(secretKey, SECRET_KEY_LENGTH, 'secret key');
  const publicKey: Uint8Array = new Uint8Array(PUBLIC_KEY_LENGTH);
  crypto_scalarmult_base(publicKey, secretKey);
  return publicKey;
}

/** X25519 key agreement, hashed into a secretbox key. Same as `nacl.box.before`. */
export function boxBefore(peerPublicKey: Uint8Array, ourSecretKey: Uint8Array): Uint8Array {
  requireLength(peerPublicKey, PUBLIC_KEY_LENGTH, 'public key');
  requireLength(ourSecretKey, SECRET_KEY_LENGTH, 'secret key');
  const shared: Uint8Array = new Uint8Array(SHARED_KEY_LENGTH);
  crypto_box_beforenm(shared, peerPublicKey, ourSecretKey);
  return shared;
}

/** XSalsa20-Poly1305 seal. Same as `nacl.box.after` / `nacl.secretbox`. */
export function boxAfter(message: Uint8Array, nonce: Uint8Array, sharedKey: Uint8Array): Uint8Array {
  requireLength(nonce, NONCE_LENGTH, 'nonce');
  requireLength(sharedKey, SHARED_KEY_LENGTH, 'shared key');

  const padded: Uint8Array = new Uint8Array(ZERO_BYTES + message.length);
  padded.set(message, ZERO_BYTES);
  const sealed: Uint8Array = new Uint8Array(padded.length);
  crypto_secretbox(sealed, padded, padded.length, nonce, sharedKey);
  return sealed.slice(BOX_ZERO_BYTES);
}

/** XSalsa20-Poly1305 open. Returns null when authentication fails. */
export function boxOpenAfter(
  sealed: Uint8Array,
  nonce: Uint8Array,
  sharedKey: Uint8Array,
): Uint8Array | null {
  requireLength(nonce, NONCE_LENGTH, 'nonce');
  requireLength(sharedKey, SHARED_KEY_LENGTH, 'shared key');

  const padded: Uint8Array = new Uint8Array(BOX_ZERO_BYTES + sealed.length);
  padded.set(sealed, BOX_ZERO_BYTES);
  if (padded.length < ZERO_BYTES) {
    return null;
  }
  const opened: Uint8Array = new Uint8Array(padded.length);
  if (crypto_secretbox_open(opened, padded, padded.length, nonce, sharedKey) !== 0) {
    return null;
  }
  return opened.slice(ZERO_BYTES);
}
