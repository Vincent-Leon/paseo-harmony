#!/usr/bin/env node
/**
 * Cross-validates the ArkTS port against tweetnacl on Node.
 *
 * The .ets files are TypeScript, so they compile and run outside HarmonyOS as
 * long as they touch no platform API — which is why NaclLowLevel.ets and
 * NaclBox.ets stay free of Kit imports. This runs the real ported code, not a
 * re-implementation of it: a limb that is wrong in the port fails here.
 *
 * Random keys and nonces are fine here because both sides are compared against
 * each other. The fixed vectors that go on-device are generated separately by
 * gen-vectors.mjs, where a mismatch must not be ambiguous between "algorithm is
 * wrong" and "PRNG is wrong".
 */

import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import nacl from "tweetnacl";

const HERE = dirname(fileURLToPath(import.meta.url));
const CRYPTO_DIR = resolve(HERE, "../entry/src/main/ets/core/crypto");
const BUILD_DIR = resolve(HERE, ".verify-build");

/** Only the platform-free sources are compiled; Crypto.ets and Random.ets need HarmonyOS. */
const PORTABLE_SOURCES = ["NaclLowLevel", "NaclBox"];

function compilePort() {
  rmSync(BUILD_DIR, { recursive: true, force: true });
  mkdirSync(resolve(BUILD_DIR, "src"), { recursive: true });
  for (const name of PORTABLE_SOURCES) {
    copyFileSync(resolve(CRYPTO_DIR, `${name}.ets`), resolve(BUILD_DIR, "src", `${name}.ts`));
  }
  execFileSync(
    resolve(HERE, "node_modules/.bin/tsc"),
    [
      "--strict",
      "--target", "es2021",
      "--module", "commonjs",
      "--moduleResolution", "node",
      "--outDir", resolve(BUILD_DIR, "out"),
      ...PORTABLE_SOURCES.map((name) => resolve(BUILD_DIR, "src", `${name}.ts`)),
    ],
    { stdio: "inherit" },
  );
  // tools/ is an ES module package; the CommonJS output needs its own scope.
  writeFileSync(resolve(BUILD_DIR, "out", "package.json"), '{"type":"commonjs"}\n');
  return createRequire(import.meta.url)(resolve(BUILD_DIR, "out", "NaclBox.js"));
}

// ---------------------------------------------------------------------------
// Assertions
// ---------------------------------------------------------------------------

let checks = 0;
const failures = [];

function check(name, condition) {
  checks += 1;
  if (!condition) failures.push(name);
}

function sameBytes(a, b) {
  if (a === null || b === null) return false;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) if (a[i] !== b[i]) return false;
  return true;
}

function randomBytes(n) {
  return nacl.randomBytes(n);
}

// ---------------------------------------------------------------------------
// Suites
// ---------------------------------------------------------------------------

function checkKeyDerivation(port) {
  for (let round = 0; round < 50; round += 1) {
    const secretKey = randomBytes(32);
    const expected = nacl.box.keyPair.fromSecretKey(secretKey).publicKey;
    check(`derivePublicKey round ${round}`, sameBytes(port.derivePublicKey(secretKey), expected));
  }
}

function checkSharedKeys(port) {
  for (let round = 0; round < 50; round += 1) {
    const alice = nacl.box.keyPair();
    const bob = nacl.box.keyPair();
    const expected = nacl.box.before(bob.publicKey, alice.secretKey);
    check(
      `boxBefore round ${round}`,
      sameBytes(port.boxBefore(bob.publicKey, alice.secretKey), expected),
    );
    check(
      `boxBefore is symmetric round ${round}`,
      sameBytes(port.boxBefore(alice.publicKey, bob.secretKey), expected),
    );
  }
}

/** 0 and 1 catch the padding edges; 63/64/65 and 127/128/129 straddle Salsa20 blocks. */
const LENGTHS = [0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 1023, 4096, 100000];

function checkSealAndOpen(port) {
  const sharedKey = nacl.box.before(nacl.box.keyPair().publicKey, nacl.box.keyPair().secretKey);

  for (const length of LENGTHS) {
    const message = randomBytes(Math.max(length, 1)).slice(0, length);
    const nonce = randomBytes(24);

    const portSealed = port.boxAfter(message, nonce, sharedKey);
    const naclSealed = nacl.box.after(message, nonce, sharedKey);
    check(`ciphertext matches at ${length} bytes`, sameBytes(portSealed, naclSealed));

    check(
      `port opens nacl ciphertext at ${length} bytes`,
      sameBytes(port.boxOpenAfter(naclSealed, nonce, sharedKey), message),
    );
    check(
      `nacl opens port ciphertext at ${length} bytes`,
      sameBytes(nacl.box.open.after(portSealed, nonce, sharedKey), message),
    );
  }
}

function checkTamperRejection(port) {
  const sharedKey = randomBytes(32);
  const nonce = randomBytes(24);
  const message = randomBytes(256);
  const sealed = port.boxAfter(message, nonce, sharedKey);

  for (const index of [0, 15, 16, 100, sealed.length - 1]) {
    const tampered = sealed.slice();
    tampered[index] ^= 0x01;
    check(`tampered byte ${index} is rejected`, port.boxOpenAfter(tampered, nonce, sharedKey) === null);
  }

  const wrongNonce = nonce.slice();
  wrongNonce[0] ^= 0x01;
  check("wrong nonce is rejected", port.boxOpenAfter(sealed, wrongNonce, sharedKey) === null);

  const wrongKey = sharedKey.slice();
  wrongKey[0] ^= 0x01;
  check("wrong key is rejected", port.boxOpenAfter(sealed, nonce, wrongKey) === null);

  check("truncated bundle is rejected", port.boxOpenAfter(sealed.slice(0, 8), nonce, sharedKey) === null);
}

function checkFuzz(port) {
  for (let round = 0; round < 500; round += 1) {
    const length = Math.floor(Math.random() * 2048);
    const message = length === 0 ? new Uint8Array(0) : randomBytes(length);
    const nonce = randomBytes(24);
    const sharedKey = randomBytes(32);
    const sealed = port.boxAfter(message, nonce, sharedKey);
    if (!sameBytes(sealed, nacl.box.after(message, nonce, sharedKey))) {
      failures.push(`fuzz round ${round}: ciphertext mismatch at ${length} bytes`);
      checks += 1;
      continue;
    }
    check(`fuzz round ${round} roundtrip`, sameBytes(port.boxOpenAfter(sealed, nonce, sharedKey), message));
  }
}

// ---------------------------------------------------------------------------

const port = compilePort();
checkKeyDerivation(port);
checkSharedKeys(port);
checkSealAndOpen(port);
checkTamperRejection(port);
checkFuzz(port);
rmSync(BUILD_DIR, { recursive: true, force: true });

if (failures.length > 0) {
  console.error(`FAIL  ${failures.length} of ${checks} checks failed:`);
  for (const failure of failures.slice(0, 20)) console.error(`  - ${failure}`);
  process.exit(1);
}
console.log(`PASS  ${checks} checks (tweetnacl 1.0.3 vs ArkTS port)`);
