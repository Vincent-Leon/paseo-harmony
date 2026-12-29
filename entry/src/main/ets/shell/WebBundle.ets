/*
 * Serves the Paseo web build under a fixed origin, from rawfile/web or from a bundle the direct
 * build downloaded (src/direct).
 *
 * The origin is http://localhost:6767 on purpose, and it must never change:
 *
 * - localhost is a secure context, so getUserMedia (dictation, voice), the async
 *   clipboard and crypto.randomUUID work. A resource:// or file:// page gets none
 *   of them.
 * - It is plain http, so the page does not restrict mixed content. A daemon on
 *   the LAN is reached over ws://, which an https origin would block.
 * - A daemon accepts WebSocket upgrades only from origins it knows, and it
 *   always knows http://localhost:<its port>, the origin of its own web UI. The
 *   default port is 6767, so a direct LAN connection to a daemon on the default
 *   port needs no cors.allowedOrigins entry. Relay connections never reach the
 *   daemon's origin check.
 * - The web app keeps its host registry, client id and settings in localStorage,
 *   which is keyed by origin. A different origin is an empty app: every pairing
 *   would be lost on upgrade.
 *
 * Nothing listens on the device's port 6767. Every request under the origin is
 * answered here, before it reaches the network.
 */

import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BundleSource } from './BundleSource';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoBundle';

export const APP_ORIGIN: string = 'http://localhost:6767';
export const APP_ENTRY_URL: string = `${APP_ORIGIN}/`;

const INDEX_PATH: string = 'index.html';

class MimeRule {
  readonly suffix: string;
  readonly mime: string;
  readonly text: boolean;

  constructor(suffix: string, mime: string, text: boolean) {
    this.suffix = suffix;
    this.mime = mime;
    this.text = text;
  }
}

// WebAssembly.instantiateStreaming refuses anything but application/wasm, and
// module scripts refuse anything but a JavaScript type, so the table matters.
const MIME_RULES: MimeRule[] = [
  new MimeRule('.html', 'text/html', true),
  new MimeRule('.js', 'text/javascript', true),
  new MimeRule('.mjs', 'text/javascript', true),
  new MimeRule('.css', 'text/css', true),
  new MimeRule('.json', 'application/json', true),
  new MimeRule('.map', 'application/json', true),
  new MimeRule('.txt', 'text/plain', true),
  new MimeRule('.svg', 'image/svg+xml', true),
  new MimeRule('.wasm', 'application/wasm', false),
  new MimeRule('.png', 'image/png', false),
  new MimeRule('.jpg', 'image/jpeg', false),
  new MimeRule('.jpeg', 'image/jpeg', false),
  new MimeRule('.gif', 'image/gif', false),
  new MimeRule('.webp', 'image/webp', false),
  new MimeRule('.ico', 'image/x-icon', false),
  new MimeRule('.ttf', 'font/ttf', false),
  new MimeRule('.otf', 'font/otf', false),
  new MimeRule('.woff', 'font/woff', false),
  new MimeRule('.woff2', 'font/woff2', false),
  new MimeRule('.mp3', 'audio/mpeg', false),
  new MimeRule('.wav', 'audio/wav', false),
  new MimeRule('.onnx', 'application/octet-stream', false),
];

const FALLBACK_RULE: MimeRule = new MimeRule('', 'application/octet-stream', false);

function ruleFor(path: string): MimeRule {
  const lower: string = path.toLowerCase();
  for (const rule of MIME_RULES) {
    if (lower.endsWith(rule.suffix)) {
      return rule;
    }
  }
  return FALLBACK_RULE;
}

/** True for the app origin and nothing else, other ports included. */
export function isAppUrl(url: string): boolean {
  return url === APP_ORIGIN || url.startsWith(`${APP_ORIGIN}/`) || url.startsWith(`${APP_ORIGIN}?`) ||
    url.startsWith(`${APP_ORIGIN}#`);
}

/** Maps an app URL to a path under rawfile/web, or '' when it escapes the root. */
export function bundlePathFor(url: string): string {
  let path: string = url.substring(APP_ORIGIN.length);
  const queryAt: number = path.search(/[?#]/);
  if (queryAt >= 0) {
    path = path.substring(0, queryAt);
  }
  try {
    path = decodeURIComponent(path);
  } catch (error) {
    return '';
  }
  const segments: string[] = [];
  for (const segment of path.split('/')) {
    if (segment.length === 0 || segment === '.') {
      continue;
    }
    if (segment === '..') {
      return '';
    }
    segments.push(segment);
  }
  return segments.length === 0 ? INDEX_PATH : segments.join('/');
}

/** Client routes have no file extension; assets always do. */
function looksLikeRoute(path: string): boolean {
  const lastSegment: string = path.substring(path.lastIndexOf('/') + 1);
  return lastSegment.indexOf('.') < 0;
}

export class WebBundle {
  private source: BundleSource;
  private indexBytes: ArrayBuffer | null = null;

  constructor(source: BundleSource) {
    this.source = source;
  }

  /** The bundle being served: 'builtin', or the id of a download. */
  current(): BundleSource {
    return this.source;
  }

  /** Serves another bundle from the next request on; the caller reloads the page. */
  switchTo(source: BundleSource): void {
    this.source = source;
    this.indexBytes = null;
  }

  /** False when the HAP was built without running scripts/sync-web.sh first. */
  isPresent(): boolean {
    return this.read(INDEX_PATH) !== null;
  }

  /** The version stamp scripts/sync-web.sh writes next to the bundle. */
  readStamp(): string {
    const bytes: ArrayBuffer | null = this.read('paseo-bundle.json');
    if (bytes === null) {
      return '{}';
    }
    const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
    return decoder.decodeToString(new Uint8Array(bytes));
  }

  /**
   * Answers a request for the app origin, or returns null to let it through.
   *
   * Unknown routes fall back to index.html so that a reload on a deep link such
   * as /h/<server>/workspace/... boots the single-page app instead of a 404.
   */
  intercept(request: WebResourceRequest): WebResourceResponse | null {
    const url: string = request.getRequestUrl();
    if (!isAppUrl(url)) {
      return null;
    }

    const path: string = bundlePathFor(url);
    if (path.length === 0) {
      return this.respond(404, 'Not Found', FALLBACK_RULE, new ArrayBuffer(0));
    }

    const bytes: ArrayBuffer | null = this.read(path);
    if (bytes !== null) {
      return this.respond(200, 'OK', ruleFor(path), bytes);
    }

    if (looksLikeRoute(path)) {
      const index: ArrayBuffer | null = this.index();
      if (index !== null) {
        return this.respond(200, 'OK', ruleFor(INDEX_PATH), index);
      }
    }

    hilog.warn(DOMAIN, TAG, 'not in bundle: %{public}s', path);
    return this.respond(404, 'Not Found', FALLBACK_RULE, new ArrayBuffer(0));
  }

  private index(): ArrayBuffer | null {
    if (this.indexBytes === null) {
      this.indexBytes = this.read(INDEX_PATH);
    }
    return this.indexBytes;
  }

  private read(path: string): ArrayBuffer | null {
    return this.source.read(path);
  }

  private respond(code: number, reason: string, rule: MimeRule, body: ArrayBuffer): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseCode(code);
    response.setReasonMessage(reason);
    response.setResponseMimeType(rule.mime);
    if (rule.text) {
      response.setResponseEncoding('utf-8');
    }
    const headers: Header[] = [
      // A cached index.html that points at chunk names from another build would
      // load a blank app, and the bundle changes with every HAP and download.
      { headerKey: 'Cache-Control', headerValue: 'no-cache' },
      { headerKey: 'Content-Type', headerValue: rule.text ? `${rule.mime}; charset=utf-8` : rule.mime },
    ];
    response.setResponseHeader(headers);
    response.setResponseData(body);
    response.setResponseIsReady(true);
    return response;
  }
}
