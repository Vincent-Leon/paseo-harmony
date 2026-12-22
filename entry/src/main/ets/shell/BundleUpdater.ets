/*
 * Fetches newer web bundles from the Paseo fork's latest release, so a change to the web app
 * reaches the device without a new HAP.
 *
 * A signature decides what runs, never where the bytes came from. The release carries
 * harmony-web.json, an Ed25519 signature of its exact bytes (harmony-web.json.sig, base64), and
 * the zip the manifest names by size and SHA-256. The manifest counts only if the signature
 * verifies against SIGNING_KEY below, and the zip only if it matches the manifest; GitHub, the
 * network and the redirect to the asset host are all untrusted. The private half is the Paseo
 * fork's fork-release environment secret FORK_HARMONY_WEB_SIGNING_KEY.
 *
 * A new bundle is installed beside the one being served and takes over at the next launch,
 * never under a running page. ShellHost marks one that never reaches `ready` as bad.
 */

import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SHELL_API } from './Bridge';
import { BundleManifest, BundleSource, BundleStore, bundleIdFor, ManifestZip } from './BundleStore';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoBundle';

/** Where bundles come from: the Paseo fork's releases on Gitea. */
export const RELEASES: string = 'https://gitea.vincentleon.cn/Vincent_Leon/paseo-releases/releases';

/** Ed25519 SubjectPublicKeyInfo, DER in base64; .fork/harmony-web-signing.pub in the Paseo fork. */
const SIGNING_KEY: string = 'MCowBQYDK2VwAyEAb5Z+ROxW6YanmV5G89NDfB1LsA8TFWMX0QbntVxRk0U=';

const MANIFEST_FORMAT: number = 1;
const MAX_MANIFEST_BYTES: number = 64 * 1024;
const MAX_SIGNATURE_BYTES: number = 1024;
// Http's own ceiling for a buffered response.
const MAX_ZIP_BYTES: number = 100 * 1024 * 1024;

const CHECK_INTERVAL_MS: number = 6 * 60 * 60 * 1000;
const RETRY_INTERVAL_MS: number = 30 * 60 * 1000;

const PREFERENCES_NAME: string = 'paseo-shell';
const NEXT_CHECK_KEY: string = 'bundleNextCheckAt';

export class UpdateStatus {
  servingId: string;
  servingBuiltAt: string;
  shellApi: number = SHELL_API;
  lastResult: string;
  checkedAt: number;
  nextCheckAt: number;

  constructor(serving: BundleSource, lastResult: string, checkedAt: number, nextCheckAt: number) {
    this.servingId = serving.id;
    this.servingBuiltAt = serving.builtAt;
    this.lastResult = lastResult;
    this.checkedAt = checkedAt;
    this.nextCheckAt = nextCheckAt;
  }
}

class CheckOutcome {
  result: string;
  retrySoon: boolean;

  constructor(result: string, retrySoon: boolean) {
    this.result = result;
    this.retrySoon = retrySoon;
  }
}

function errorText(error: Object): string {
  return error instanceof Error ? error.message : JSON.stringify(error);
}

function decodeText(bytes: ArrayBuffer): string {
  return util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(bytes));
}

async function fetchBytes(url: string, maxBytes: number): Promise<ArrayBuffer> {
  const request: http.HttpRequest = http.createHttp();
  try {
    const response: http.HttpResponse = await request.request(url, {
      method: http.RequestMethod.GET,
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      usingCache: false,
      connectTimeout: 15000,
      readTimeout: 120000,
      maxLimit: maxBytes,
    });
    if (response.responseCode !== 200) {
      throw new Error(`HTTP ${response.responseCode} for ${url}`);
    }
    return response.result as ArrayBuffer;
  } finally {
    request.destroy();
  }
}

async function signatureVerifies(data: ArrayBuffer, signatureText: string): Promise<boolean> {
  const base64: util.Base64Helper = new util.Base64Helper();
  const generator: cryptoFramework.AsyKeyGenerator = cryptoFramework.createAsyKeyGenerator('Ed25519');
  const keyPair: cryptoFramework.KeyPair = await generator.convertKey({ data: base64.decodeSync(SIGNING_KEY) }, null);
  const verifier: cryptoFramework.Verify = cryptoFramework.createVerify('Ed25519');
  await verifier.init(keyPair.pubKey);
  return await verifier.verify({ data: new Uint8Array(data) }, { data: base64.decodeSync(signatureText.trim()) });
}

async function sha256Hex(data: ArrayBuffer): Promise<string> {
  const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
  await md.update({ data: new Uint8Array(data) });
  const digest: cryptoFramework.DataBlob = await md.digest();
  let hex: string = '';
  for (const byte of digest.data) {
    hex += (byte < 16 ? '0' : '') + byte.toString(16);
  }
  return hex;
}

/** Why the manifest is unusable, or '' when every field the shell relies on is sound. */
function manifestProblem(manifest: BundleManifest): string {
  if (manifest.format !== MANIFEST_FORMAT) {
    return `format ${manifest.format}`;
  }
  if (typeof manifest.tag !== 'string' || !/^v[0-9A-Za-z.\-]+$/.test(manifest.tag)) {
    return 'no release tag';
  }
  if (typeof manifest.builtAt !== 'string' || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/.test(manifest.builtAt)) {
    return 'no build time';
  }
  if (typeof manifest.revision !== 'string' || manifest.revision.length === 0) {
    return 'no revision';
  }
  if (typeof manifest.shellApi !== 'number' || !Number.isInteger(manifest.shellApi) || manifest.shellApi < 1) {
    return 'no shell API level';
  }
  const zip: ManifestZip | undefined = manifest.zip;
  if (zip === undefined || typeof zip.name !== 'string' || !/^[A-Za-z0-9._\-]+\.zip$/.test(zip.name)) {
    return 'no zip name';
  }
  if (typeof zip.size !== 'number' || zip.size <= 0 || zip.size > MAX_ZIP_BYTES) {
    return 'no usable zip size';
  }
  if (typeof zip.sha256 !== 'string' || !/^[0-9a-f]{64}$/.test(zip.sha256)) {
    return 'no zip hash';
  }
  return '';
}

export class BundleUpdater {
  private readonly store: BundleStore;
  private readonly serving: BundleSource;
  private readonly builtIn: BundleSource;
  private readonly prefs: preferences.Preferences | null;
  private checking: boolean = false;
  private lastResult: string = 'not checked yet';
  private checkedAt: number = 0;
  private nextCheckAt: number = 0;

  constructor(context: common.Context, store: BundleStore, serving: BundleSource, builtIn: BundleSource) {
    this.store = store;
    this.serving = serving;
    this.builtIn = builtIn;
    this.prefs = openPreferences(context);
    if (this.prefs !== null) {
      const stored: preferences.ValueType = this.prefs.getSync(NEXT_CHECK_KEY, 0);
      this.nextCheckAt = typeof stored === 'number' ? stored : 0;
    }
  }

  status(): UpdateStatus {
    return new UpdateStatus(this.serving, this.lastResult, this.checkedAt, this.nextCheckAt);
  }

  /** Checks the release unless a check is running or the last one was recent. */
  maybeCheck(): void {
    if (this.checking || Date.now() < this.nextCheckAt) {
      return;
    }
    this.run(RELEASES).catch((): void => {
      // Already recorded by run().
    });
  }

  /**
   * Checks now, against `releases` laid out like Gitea's: download/latest/<manifest> and
   * download/<tag>/<zip>. For debug builds only (ShellHost), to try a bundle served from the
   * development machine; the signature is checked all the same.
   */
  async checkNow(releases: string): Promise<string> {
    if (this.checking) {
      return 'a check is already running';
    }
    return await this.run(releases);
  }

  private async run(releases: string): Promise<string> {
    this.checking = true;
    let outcome: CheckOutcome;
    try {
      outcome = await this.check(releases);
    } catch (error) {
      outcome = new CheckOutcome(`failed: ${errorText(error as Object)}`, true);
    }
    this.finish(outcome);
    return outcome.result;
  }

  private finish(outcome: CheckOutcome): void {
    this.checking = false;
    this.lastResult = outcome.result;
    this.checkedAt = Date.now();
    this.nextCheckAt = this.checkedAt + (outcome.retrySoon ? RETRY_INTERVAL_MS : CHECK_INTERVAL_MS);
    hilog.info(DOMAIN, TAG, 'update check: %{public}s', outcome.result);
    const prefs: preferences.Preferences | null = this.prefs;
    if (prefs === null) {
      return;
    }
    try {
      prefs.putSync(NEXT_CHECK_KEY, this.nextCheckAt);
      prefs.flush().catch((): void => {
        hilog.warn(DOMAIN, TAG, 'could not save the next update check time');
      });
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'could not save the next update check time');
    }
  }

  private async check(releases: string): Promise<CheckOutcome> {
    const manifestUrl: string = `${releases}/download/latest/harmony-web.json`;
    const manifestBytes: ArrayBuffer = await fetchBytes(manifestUrl, MAX_MANIFEST_BYTES);
    const signature: string = decodeText(await fetchBytes(`${manifestUrl}.sig`, MAX_SIGNATURE_BYTES));
    if (!(await signatureVerifies(manifestBytes, signature))) {
      return new CheckOutcome('rejected: the manifest signature does not verify', false);
    }
    const manifestText: string = decodeText(manifestBytes);
    const manifest: BundleManifest = JSON.parse(manifestText) as BundleManifest;
    const problem: string = manifestProblem(manifest);
    if (problem.length > 0) {
      return new CheckOutcome(`rejected: ${problem}`, false);
    }
    const id: string = bundleIdFor(manifest);
    if ((manifest.builtAt as string) <= this.newestBuiltAt()) {
      return new CheckOutcome(`up to date (${this.serving.id})`, false);
    }
    if ((manifest.shellApi as number) > SHELL_API) {
      return new CheckOutcome(`${id} needs shell API ${manifest.shellApi}; this shell has ${SHELL_API}`, false);
    }
    if (this.store.isBad(id)) {
      return new CheckOutcome(`${id} failed to boot before`, false);
    }

    const zipName: string = (manifest.zip?.name ?? '');
    const zip: ArrayBuffer = await fetchBytes(`${releases}/download/${manifest.tag}/${zipName}`, MAX_ZIP_BYTES);
    if (zip.byteLength !== manifest.zip?.size) {
      return new CheckOutcome(`rejected: ${zipName} is ${zip.byteLength} bytes, not ${manifest.zip?.size}`, true);
    }
    if ((await sha256Hex(zip)) !== manifest.zip?.sha256) {
      return new CheckOutcome(`rejected: ${zipName} does not match its hash`, true);
    }
    await this.store.install(id, manifestText, zip);
    this.store.prune([this.serving.id, id]);
    return new CheckOutcome(`installed ${id}; it is served from the next launch`, false);
  }

  /** The newest bundle already on the device, served or waiting for the next launch. */
  private newestBuiltAt(): string {
    let newest: string = this.serving.builtAt > this.builtIn.builtAt ? this.serving.builtAt : this.builtIn.builtAt;
    for (const bundle of this.store.installed()) {
      if (bundle.shellApi <= SHELL_API && bundle.builtAt > newest) {
        newest = bundle.builtAt;
      }
    }
    return newest;
  }
}

function openPreferences(context: common.Context): preferences.Preferences | null {
  try {
    return preferences.getPreferencesSync(context, { name: PREFERENCES_NAME });
  } catch (error) {
    return null;
  }
}
