/*
 * On-device E2EE self-check.
 *
 * Same assertions as the hypium suite, reachable without a test runner: the
 * DevEco test harness needs a wired device, while this runs from the app on any
 * phone, tablet or 2-in-1 you can install on. It is the fastest way to answer
 * M0/V1 — "does the ArkTS port interoperate with the Node implementation" — on
 * real hardware, and it doubles as the first performance baseline for the
 * terminal stream work in V4.
 */

import { util } from '@kit.ArkTS';
import { decodeBase64OrEmpty } from './Base64';
import { boxAfter, boxOpenAfter, derivePublicKey, NONCE_LENGTH } from './NaclBox';
import { randomBytes } from './Random';
import {
  decrypt,
  deriveSharedKey,
  encrypt,
  exportPublicKey,
  generateKeyPair,
  importPublicKey,
  importSecretKey,
} from './Crypto';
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
} from './CryptoVectors';

const base64: util.Base64Helper = new util.Base64Helper();

export class SelfTestResult {
  name: string;
  passed: boolean;
  detail: string;
  durationMs: number;

  constructor(name: string, passed: boolean, detail: string, durationMs: number) {
    this.name = name;
    this.passed = passed;
    this.detail = detail;
    this.durationMs = durationMs;
  }
}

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

function firstDifference(actual: Uint8Array, expected: Uint8Array): string {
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

function run(name: string, body: () => string): SelfTestResult {
  const started: number = Date.now();
  try {
    const detail: string = body();
    return new SelfTestResult(name, true, detail, Date.now() - started);
  } catch (error) {
    const message: string = error instanceof Error ? error.message : String(error);
    return new SelfTestResult(name, false, message, Date.now() - started);
  }
}

function ensure(condition: boolean, message: string): void {
  if (!condition) {
    throw new Error(message);
  }
}

/** Bundle layout is [nonce (24)][ciphertext...] — see packages/relay/src/crypto.ts. */
function sealBundle(plaintext: Uint8Array, nonce: Uint8Array, sharedKey: Uint8Array): Uint8Array {
  const ciphertext: Uint8Array = boxAfter(plaintext, nonce, sharedKey);
  const bundle: Uint8Array = new Uint8Array(nonce.length + ciphertext.length);
  bundle.set(nonce, 0);
  bundle.set(ciphertext, nonce.length);
  return bundle;
}

export function runCryptoSelfTest(): SelfTestResult[] {
  const results: SelfTestResult[] = [];

  results.push(run('base64 matches Node', () => {
    const bytes: Uint8Array = new Uint8Array(BASE64_SELFTEST_BYTES);
    ensure(base64.encodeToStringSync(bytes) === BASE64_SELFTEST_BASE64, 'encode mismatch');
    ensure(bytesEqual(base64.decodeSync(BASE64_SELFTEST_BASE64), bytes), 'decode mismatch');
    return `${bytes.length} bytes`;
  }));

  results.push(run('X25519 public keys', () => {
    const client: string = exportPublicKey(derivePublicKey(importSecretKey(CLIENT_SECRET_KEY_BASE64)));
    const daemon: string = exportPublicKey(derivePublicKey(importSecretKey(DAEMON_SECRET_KEY_BASE64)));
    ensure(client === CLIENT_PUBLIC_KEY_BASE64, 'client public key mismatch');
    ensure(daemon === DAEMON_PUBLIC_KEY_BASE64, 'daemon public key mismatch');
    return 'both derived';
  }));

  results.push(run('shared key agreement', () => {
    const clientSide: Uint8Array = deriveSharedKey(
      importSecretKey(CLIENT_SECRET_KEY_BASE64),
      importPublicKey(DAEMON_PUBLIC_KEY_BASE64),
    );
    const daemonSide: Uint8Array = deriveSharedKey(
      importSecretKey(DAEMON_SECRET_KEY_BASE64),
      importPublicKey(CLIENT_PUBLIC_KEY_BASE64),
    );
    ensure(base64.encodeToStringSync(clientSide) === SHARED_KEY_BASE64, 'client side mismatch');
    ensure(base64.encodeToStringSync(daemonSide) === SHARED_KEY_BASE64, 'daemon side mismatch');
    return 'symmetric';
  }));

  const sharedKey: Uint8Array = base64.decodeSync(SHARED_KEY_BASE64);

  results.push(run('open Node ciphertext', () => {
    for (const vector of CRYPTO_VECTORS) {
      const bundle: Uint8Array = base64.decodeSync(vector.bundleBase64);
      const expected: Uint8Array = decodeBase64OrEmpty(vector.plaintextBase64);
      const opened: Uint8Array = new Uint8Array(decrypt(sharedKey, bundle.buffer as ArrayBuffer));
      ensure(bytesEqual(opened, expected), `${vector.name}: ${firstDifference(opened, expected)}`);
    }
    return `${CRYPTO_VECTORS.length} vectors`;
  }));

  results.push(run('reproduce Node ciphertext', () => {
    for (const vector of CRYPTO_VECTORS) {
      const plaintext: Uint8Array = decodeBase64OrEmpty(vector.plaintextBase64);
      const nonce: Uint8Array = base64.decodeSync(vector.nonceBase64);
      const expected: Uint8Array = base64.decodeSync(vector.bundleBase64);
      const bundle: Uint8Array = sealBundle(plaintext, nonce, sharedKey);
      ensure(bytesEqual(bundle, expected), `${vector.name}: ${firstDifference(bundle, expected)}`);
    }
    return `${CRYPTO_VECTORS.length} vectors, byte-identical`;
  }));

  results.push(run('reject tampering', () => {
    const vector: CryptoVector = CRYPTO_VECTORS[CRYPTO_VECTORS.length - 1];
    const bundle: Uint8Array = base64.decodeSync(vector.bundleBase64);
    const nonce: Uint8Array = bundle.slice(0, NONCE_LENGTH);
    const ciphertext: Uint8Array = bundle.slice(NONCE_LENGTH);

    const flipped: Uint8Array = ciphertext.slice();
    flipped[0] = flipped[0] ^ 0x01;
    ensure(boxOpenAfter(flipped, nonce, sharedKey) === null, 'accepted a flipped byte');

    const wrongKey: Uint8Array = sharedKey.slice();
    wrongKey[0] = wrongKey[0] ^ 0x01;
    ensure(boxOpenAfter(ciphertext, nonce, wrongKey) === null, 'accepted a wrong key');

    ensure(boxOpenAfter(ciphertext.slice(0, 8), nonce, sharedKey) === null, 'accepted a truncated bundle');
    return 'flip, wrong key, truncation';
  }));

  results.push(run('random-nonce round trip', () => {
    const client = generateKeyPair();
    const daemon = generateKeyPair();
    const clientShared: Uint8Array = deriveSharedKey(client.secretKey, daemon.publicKey);
    const daemonShared: Uint8Array = deriveSharedKey(daemon.secretKey, client.publicKey);
    ensure(bytesEqual(clientShared, daemonShared), 'fresh key pairs disagree');

    const message: string = '{"type":"ping","payload":"鸿蒙 🚀"}';
    const opened: Uint8Array = new Uint8Array(decrypt(daemonShared, encrypt(clientShared, message)));
    const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
    ensure(decoder.decodeToString(opened) === message, 'round trip changed the message');

    const first: Uint8Array = new Uint8Array(encrypt(clientShared, message));
    const second: Uint8Array = new Uint8Array(encrypt(clientShared, message));
    ensure(
      !bytesEqual(first.slice(0, NONCE_LENGTH), second.slice(0, NONCE_LENGTH)),
      'nonce was reused',
    );
    return 'fresh keys, unique nonces';
  }));

  results.push(run('PRNG sanity', () => {
    const first: Uint8Array = randomBytes(32);
    const second: Uint8Array = randomBytes(32);
    ensure(first.length === 32, 'wrong length');
    ensure(!bytesEqual(first, second), 'two draws were identical');
    let allZero: boolean = true;
    for (let i: number = 0; i < first.length; i++) {
      if (first[i] !== 0) {
        allZero = false;
        break;
      }
    }
    ensure(!allZero, 'draw was all zeroes');
    return 'CryptoArchitectureKit';
  }));

  results.push(run('throughput 4 KiB x 200', () => {
    const payload: Uint8Array = randomBytes(4096);
    const nonce: Uint8Array = randomBytes(NONCE_LENGTH);
    const rounds: number = 200;

    const sealStarted: number = Date.now();
    let sealed: Uint8Array = new Uint8Array(0);
    for (let i: number = 0; i < rounds; i++) {
      sealed = boxAfter(payload, nonce, sharedKey);
    }
    const sealMs: number = Date.now() - sealStarted;

    const openStarted: number = Date.now();
    for (let i: number = 0; i < rounds; i++) {
      boxOpenAfter(sealed, nonce, sharedKey);
    }
    const openMs: number = Date.now() - openStarted;

    const sealRate: number = Math.round((rounds * 4096) / Math.max(sealMs, 1) / 1024 * 1000);
    const openRate: number = Math.round((rounds * 4096) / Math.max(openMs, 1) / 1024 * 1000);
    return `seal ${sealMs}ms (${sealRate} KiB/s), open ${openMs}ms (${openRate} KiB/s)`;
  }));

  return results;
}
