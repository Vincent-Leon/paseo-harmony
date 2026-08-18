/*
 * Base64 with the leniency the wire actually needs.
 *
 * `util.Base64Helper.decodeSync` throws on any character outside the alphabet
 * (OpenHarmony's Base64::Finds returns -1 and the decoder raises "The input
 * string contains unsupported characters"), and on an empty string. The SDK
 * declaration only documents 401 for parameter-type errors, so the throw is easy
 * to miss — and a throw inside a WebSocket callback has no ArkTS handler above
 * it.
 *
 * Decoding mirrors packages/relay/src/base64.ts upstream: trim, accept the
 * url-safe alphabet, re-pad, then decode. Encoding always emits the standard
 * padded alphabet, because that is what the peer expects.
 */

import { util } from '@kit.ArkTS';

const helper: util.Base64Helper = new util.Base64Helper();

export function encodeBase64(bytes: Uint8Array): string {
  return helper.encodeToStringSync(bytes);
}

/**
 * Decodes standard or url-safe base64, padded or not.
 * Throws a plain Error — never a BusinessError — so callers can handle one shape.
 *
 * An empty string is rejected: on the wire an empty frame is never valid, and
 * the platform decoder throws on it anyway.
 */
export function decodeBase64(text: string): Uint8Array {
  const trimmed: string = text.trim();
  if (trimmed.length === 0) {
    throw new Error('Base64 input is empty');
  }

  let normalized: string = trimmed.replace(/-/g, '+').replace(/_/g, '/');
  const remainder: number = normalized.length % 4;
  if (remainder === 2) {
    normalized += '==';
  } else if (remainder === 3) {
    normalized += '=';
  } else if (remainder === 1) {
    throw new Error(`Base64 input has an invalid length (${trimmed.length})`);
  }

  try {
    return helper.decodeSync(normalized);
  } catch (error) {
    const message: string = error instanceof Error ? error.message : String(error);
    throw new Error(`Base64 decode failed: ${message}`);
  }
}

/**
 * Same, but an empty string decodes to zero bytes instead of throwing.
 *
 * For data where empty is a legitimate value rather than a malformed frame —
 * an encrypted empty message, an unset stored field. `decodeSync('')` raises
 * "The type of Parameter must be string and the length greater than 0", which
 * is a parameter-validation error rather than anything about the content.
 */
export function decodeBase64OrEmpty(text: string): Uint8Array {
  if (text.trim().length === 0) {
    return new Uint8Array(0);
  }
  return decodeBase64(text);
}
