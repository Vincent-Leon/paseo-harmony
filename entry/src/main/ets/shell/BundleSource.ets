/*
 * A web bundle the shell can serve, and the one built into the HAP (rawfile/web).
 */

import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';

export const BUILTIN_BUNDLE_ID: string = 'builtin';

const RAWFILE_ROOT: string = 'web';
const STAMP_PATH: string = 'paseo-bundle.json';

interface BundleStamp {
  builtAt?: string;
}

export interface BundleSource {
  readonly id: string;
  /** ISO time the bundle was built; ISO strings in UTC order the same way as the times. */
  readonly builtAt: string;
  read(path: string): ArrayBuffer | null;
}

export function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
}

export function decodeText(bytes: ArrayBuffer): string {
  return util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(bytes));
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
