/*
 * The web bundles the shell can serve: the one built into the HAP (rawfile/web) and the ones it
 * downloaded and verified (filesDir/web-bundles). BundleUpdater is what puts one there.
 *
 *   web-bundles/<id>/       an extracted bundle, the same files as rawfile/web
 *   web-bundles/<id>.json   its verified manifest, written last; a directory without one is an
 *                           install that did not finish, and is removed
 *   web-bundles/bad.json    ids that failed to boot, never chosen again
 *
 * The newest compatible bundle by build time is served, the built-in one included, so a HAP
 * installed with a newer bundle than the last download serves its own.
 */

import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { zlib } from '@kit.BasicServicesKit';
import { SHELL_API } from './Bridge';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoBundle';

export const BUILTIN_BUNDLE_ID: string = 'builtin';

const RAWFILE_ROOT: string = 'web';
const STAMP_PATH: string = 'paseo-bundle.json';
const INDEX_PATH: string = 'index.html';
const READ_CHUNK_BYTES: number = 4 * 1024 * 1024;

export interface ManifestZip {
  name?: string;
  size?: number;
  sha256?: string;
}

/** harmony-web.json, as the Paseo fork's release pipeline writes and signs it. */
export interface BundleManifest {
  format?: number;
  tag?: string;
  version?: string;
  revision?: string;
  builtAt?: string;
  shellApi?: number;
  zip?: ManifestZip;
}

interface BundleStamp {
  builtAt?: string;
}

interface BadList {
  ids?: string[];
}

class BadListFile implements BadList {
  ids: string[];

  constructor(ids: string[]) {
    this.ids = ids;
  }
}

export interface BundleSource {
  readonly id: string;
  /** ISO time the bundle was built; ISO strings in UTC order the same way as the times. */
  readonly builtAt: string;
  read(path: string): ArrayBuffer | null;
}

export class InstalledBundle {
  id: string;
  builtAt: string;
  shellApi: number;
  revision: string;

  constructor(id: string, builtAt: string, shellApi: number, revision: string) {
    this.id = id;
    this.builtAt = builtAt;
    this.shellApi = shellApi;
    this.revision = revision;
  }
}

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
}

function decodeText(bytes: ArrayBuffer): string {
  return util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(bytes));
}

function encodeText(text: string): ArrayBuffer {
  return toArrayBuffer(new util.TextEncoder().encodeInto(text));
}

function stampBuiltAt(stamp: ArrayBuffer | null): string {
  if (stamp === null) {
    return '';
  }
  try {
    const parsed: BundleStamp = JSON.parse(decodeText(stamp)) as BundleStamp;
    return typeof parsed.builtAt === 'string' ? parsed.builtAt : '';
  } catch (error) {
    return '';
  }
}

/** A file read whole; fs.readSync may return less than asked for, so it reads in chunks. */
function readFile(path: string): ArrayBuffer | null {
  let file: fs.File | null = null;
  try {
    const size: number = fs.statSync(path).size;
    const result: Uint8Array = new Uint8Array(size);
    file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    let offset: number = 0;
    while (offset < size) {
      const chunk: ArrayBuffer = new ArrayBuffer(Math.min(READ_CHUNK_BYTES, size - offset));
      const read: number = fs.readSync(file.fd, chunk, { offset: offset });
      if (read <= 0) {
        return null;
      }
      result.set(new Uint8Array(chunk, 0, read), offset);
      offset += read;
    }
    return result.buffer as ArrayBuffer;
  } catch (error) {
    return null;
  } finally {
    if (file !== null) {
      fs.closeSync(file);
    }
  }
}

function writeFile(path: string, data: ArrayBuffer): void {
  const file: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
  try {
    let offset: number = 0;
    while (offset < data.byteLength) {
      offset += fs.writeSync(file.fd, data.slice(offset));
    }
    fs.fsyncSync(file.fd);
  } finally {
    fs.closeSync(file);
  }
}

function removeQuietly(path: string): void {
  try {
    if (!fs.accessSync(path)) {
      return;
    }
    if (fs.statSync(path).isDirectory()) {
      fs.rmdirSync(path);
    } else {
      fs.unlinkSync(path);
    }
  } catch (error) {
    hilog.warn(DOMAIN, TAG, 'could not remove %{public}s', path);
  }
}

/** A directory-safe id that sorts by build time: 20261025T024241-<revision>. */
export function bundleIdFor(manifest: BundleManifest): string {
  const time: string = (manifest.builtAt ?? '').replace(/[^0-9T]/g, '').substring(0, 15);
  const revision: string = (manifest.revision ?? '').replace(/[^A-Za-z0-9]/g, '').substring(0, 16);
  return `${time}-${revision}`;
}

export class RawfileSource implements BundleSource {
  readonly id: string = BUILTIN_BUNDLE_ID;
  readonly builtAt: string;
  private readonly context: common.Context;

  constructor(context: common.Context) {
    this.context = context;
    this.builtAt = stampBuiltAt(this.read(STAMP_PATH));
  }

  read(path: string): ArrayBuffer | null {
    try {
      return toArrayBuffer(this.context.resourceManager.getRawFileContentSync(`${RAWFILE_ROOT}/${path}`));
    } catch (error) {
      return null;
    }
  }
}

export class DirectorySource implements BundleSource {
  readonly id: string;
  readonly builtAt: string;
  private readonly root: string;

  constructor(id: string, builtAt: string, root: string) {
    this.id = id;
    this.builtAt = builtAt;
    this.root = root;
  }

  read(path: string): ArrayBuffer | null {
    return readFile(`${this.root}/${path}`);
  }
}

export class BundleStore {
  private readonly root: string;
  private readonly tempDir: string;

  constructor(context: common.Context) {
    this.root = `${context.filesDir}/web-bundles`;
    this.tempDir = context.tempDir;
  }

  /** The source to serve: the newest compatible bundle that never failed to boot. */
  choose(builtIn: BundleSource): BundleSource {
    let best: BundleSource = builtIn;
    for (const bundle of this.installed()) {
      if (bundle.shellApi <= SHELL_API && bundle.builtAt > best.builtAt) {
        best = new DirectorySource(bundle.id, bundle.builtAt, `${this.root}/${bundle.id}`);
      }
    }
    return best;
  }

  /** Complete, verified downloads that are not marked bad. Removes interrupted installs. */
  installed(): InstalledBundle[] {
    const result: InstalledBundle[] = [];
    let names: string[] = [];
    try {
      if (!fs.accessSync(this.root)) {
        return result;
      }
      names = fs.listFileSync(this.root);
    } catch (error) {
      return result;
    }
    const bad: string[] = this.badIds();
    for (const name of names) {
      if (name === 'bad.json' || name.endsWith('.json')) {
        continue;
      }
      const manifestBytes: ArrayBuffer | null = readFile(`${this.root}/${name}.json`);
      if (manifestBytes === null || readFile(`${this.root}/${name}/${INDEX_PATH}`) === null) {
        removeQuietly(`${this.root}/${name}`);
        removeQuietly(`${this.root}/${name}.json`);
        continue;
      }
      if (bad.indexOf(name) >= 0) {
        continue;
      }
      try {
        const manifest: BundleManifest = JSON.parse(decodeText(manifestBytes)) as BundleManifest;
        result.push(new InstalledBundle(name, manifest.builtAt ?? '', manifest.shellApi ?? Number.MAX_SAFE_INTEGER,
          manifest.revision ?? ''));
      } catch (error) {
        removeQuietly(`${this.root}/${name}`);
        removeQuietly(`${this.root}/${name}.json`);
      }
    }
    return result;
  }

  isBad(id: string): boolean {
    return this.badIds().indexOf(id) >= 0;
  }

  markBad(id: string): void {
    if (id === BUILTIN_BUNDLE_ID || this.isBad(id)) {
      return;
    }
    const ids: string[] = this.badIds();
    ids.push(id);
    try {
      this.ensureRoot();
      writeFile(`${this.root}/bad.json`, encodeText(JSON.stringify(new BadListFile(ids))));
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'could not record bundle %{public}s as bad', id);
    }
  }

  /**
   * Extracts a verified zip and records its manifest. The caller has checked the manifest's
   * signature and the zip's hash; nothing here trusts the network.
   */
  async install(id: string, manifestText: string, zip: ArrayBuffer): Promise<void> {
    this.ensureRoot();
    const zipPath: string = `${this.tempDir}/${id}.zip`;
    const staging: string = `${this.root}/${id}.staging`;
    const target: string = `${this.root}/${id}`;
    removeQuietly(staging);
    removeQuietly(target);
    removeQuietly(`${target}.json`);
    writeFile(zipPath, zip);
    try {
      fs.mkdirSync(staging);
      await zlib.decompressFile(zipPath, staging);
    } finally {
      removeQuietly(zipPath);
    }
    if (readFile(`${staging}/${INDEX_PATH}`) === null) {
      removeQuietly(staging);
      throw new Error('the bundle has no index.html');
    }
    fs.renameSync(staging, target);
    writeFile(`${target}.json`, encodeText(manifestText));
  }

  /** Keeps the bundles in `keep` and removes every other download. */
  prune(keep: string[]): void {
    for (const bundle of this.installed()) {
      if (keep.indexOf(bundle.id) < 0) {
        removeQuietly(`${this.root}/${bundle.id}`);
        removeQuietly(`${this.root}/${bundle.id}.json`);
      }
    }
  }

  private badIds(): string[] {
    const bytes: ArrayBuffer | null = readFile(`${this.root}/bad.json`);
    if (bytes === null) {
      return [];
    }
    try {
      const parsed: BadList = JSON.parse(decodeText(bytes)) as BadList;
      return Array.isArray(parsed.ids) ? parsed.ids : [];
    } catch (error) {
      return [];
    }
  }

  private ensureRoot(): void {
    if (!fs.accessSync(this.root)) {
      fs.mkdirSync(this.root, true);
    }
  }
}
