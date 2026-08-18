/*
 * Secure randomness for the E2EE stack.
 *
 * tweetnacl ships a pluggable PRNG that throws until you install one; on
 * HarmonyOS the source is CryptoArchitectureKit, which wraps the platform CSPRNG.
 * Isolated in its own file so the rest of the crypto code stays runnable on Node
 * for cross-validation against the upstream implementation.
 *
 * Failures are turned into thrown errors rather than a fallback: a silent
 * downgrade to a weak PRNG would break every nonce and key this app produces.
 */

import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BusinessError } from '@kit.BasicServicesKit';

let generator: cryptoFramework.Random | null = null;

function describe(error: BusinessError): string {
  return `code ${error.code}: ${error.message}`;
}

export function randomBytes(length: number): Uint8Array {
  if (length <= 0) {
    throw new Error(`randomBytes length must be positive (got ${length})`);
  }

  if (generator === null) {
    try {
      generator = cryptoFramework.createRandom();
    } catch (error) {
      throw new Error(`Failed to create the platform PRNG (${describe(error as BusinessError)})`);
    }
  }

  let blob: cryptoFramework.DataBlob;
  try {
    blob = generator.generateRandomSync(length);
  } catch (error) {
    throw new Error(`Failed to draw ${length} random bytes (${describe(error as BusinessError)})`);
  }

  if (blob.data.length !== length) {
    throw new Error(`PRNG returned ${blob.data.length} bytes, expected ${length}`);
  }
  return new Uint8Array(blob.data);
}
