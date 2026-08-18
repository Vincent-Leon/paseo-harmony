/*
 * The E2EE channel, client side.
 *
 * Mirrors createClientChannel in packages/relay/src/encrypted-channel.ts. The
 * relay forwards frames it cannot read, so this is where confidentiality starts:
 *
 *   1. generate a Curve25519 key pair and derive the shared key from the daemon
 *      public key that arrived out of band, through pairing. The shared key is
 *      ready before any reply — `e2ee_ready` carries no key material.
 *   2. send `e2ee_hello` in PLAINTEXT as a TEXT frame, repeating every second.
 *      The relay accepts a client before the daemon attaches its side, so a
 *      single hello can be forwarded into nothing and answered by nobody.
 *   3. on `e2ee_ready` the channel is open and every later frame is ciphertext.
 *
 * Negotiating `binaryCiphertext` does NOT make the channel binary. String
 * plaintext — the hello, pings, every JSON RPC, `server_info` — stays standard
 * padded base64 in a TEXT frame forever; only ArrayBuffer plaintext (terminal
 * streams, file transfer) rides a binary frame. A receiver that assumes
 * "negotiated implies binary" breaks on the very first `server_info`.
 */

import { util } from '@kit.ArkTS';
import { decodeBase64, encodeBase64 } from '../crypto/Base64';
import { decrypt, deriveSharedKey, encrypt, exportPublicKey, generateKeyPair, importPublicKey } from '../crypto/Crypto';
import { KeyPair } from '../crypto/Crypto';
import { TransportMessage, WebSocketTransport } from './WebSocketTransport';

const HANDSHAKE_RETRY_MS: number = 1000;
const MAX_PENDING_SENDS: number = 200;
const CLOSE_PROTOCOL_FAULT: number = 1011;

/**
 * Fatal on purpose. The default decoder substitutes U+FFFD instead of throwing,
 * which would turn a corrupted frame into a plausible-looking message.
 */
const strictDecoderOptions: util.TextDecoderOptions = { fatal: true, ignoreBOM: false };
const textDecoder: util.TextDecoder = util.TextDecoder.create('utf-8', strictDecoderOptions);

export enum ChannelState {
  Handshaking = 'handshaking',
  Open = 'open',
  Closed = 'closed',
}

class E2eeCapabilities {
  binaryCiphertext: boolean = true;
}

class E2eeHello {
  type: string = 'e2ee_hello';
  key: string;
  capabilities: E2eeCapabilities = new E2eeCapabilities();

  constructor(key: string) {
    this.key = key;
  }
}

/** Shape of the plaintext control frames, for parsing only. */
interface E2eeControlFrame {
  type?: string;
  capabilities?: E2eeCapabilities;
}

/**
 * A decrypted frame. The frame kind is carried, never sniffed from the bytes:
 * binary payloads can happen to be valid UTF-8.
 */
export class ChannelPayload {
  readonly isBinary: boolean;
  /** UTF-8 text for text frames; null for binary frames. */
  readonly text: string | null;
  readonly bytes: ArrayBuffer;

  constructor(isBinary: boolean, text: string | null, bytes: ArrayBuffer) {
    this.isBinary = isBinary;
    this.text = text;
    this.bytes = bytes;
  }
}

export type ChannelOpenHandler = () => void;
export type ChannelMessageHandler = (payload: ChannelPayload) => void;
export type ChannelCloseHandler = (code: number, reason: string) => void;
export type ChannelErrorHandler = (error: Error) => void;

export class EncryptedChannel {
  private transport: WebSocketTransport;
  private keyPair: KeyPair;
  private sharedKey: Uint8Array;
  private state: ChannelState = ChannelState.Handshaking;
  private binaryCiphertext: boolean = false;
  private handshakeTimer: number = -1;
  private started: boolean = false;
  private closeReported: boolean = false;
  /** Sticky: `state` is already Closed by the time a local close reports back. */
  private wasEverOpen: boolean = false;
  private pendingSends: Array<string | ArrayBuffer> = [];

  onopen: ChannelOpenHandler | null = null;
  onmessage: ChannelMessageHandler | null = null;
  onclose: ChannelCloseHandler | null = null;
  onerror: ChannelErrorHandler | null = null;

  constructor(transport: WebSocketTransport, daemonPublicKeyBase64: string) {
    this.transport = transport;
    this.keyPair = generateKeyPair();
    this.sharedKey = deriveSharedKey(this.keyPair.secretKey, importPublicKey(daemonPublicKeyBase64));

    transport.onmessage = (message: TransportMessage): void => {
      this.handleMessage(message);
    };
    transport.onclose = (code: number, reason: string): void => {
      this.handleClose(code, reason);
    };
    transport.onerror = (error: Error): void => {
      this.onerror?.(error);
    };
  }

  getState(): ChannelState {
    return this.state;
  }

  isOpen(): boolean {
    return this.state === ChannelState.Open;
  }

  usesBinaryCiphertext(): boolean {
    return this.binaryCiphertext;
  }

  startHandshake(): void {
    if (this.started) {
      throw new Error('Handshake already started');
    }
    this.started = true;

    const hello: string = JSON.stringify(new E2eeHello(exportPublicKey(this.keyPair.publicKey)));
    this.sendHello(hello);
    this.handshakeTimer = setInterval((): void => {
      if (this.state !== ChannelState.Handshaking) {
        this.clearHandshakeTimer();
        return;
      }
      this.sendHello(hello);
    }, HANDSHAKE_RETRY_MS);
  }

  /**
   * Queues until the channel opens. The backlog is bounded and drops the oldest
   * entry on overflow, matching the reference channel: a client that keeps
   * queueing against a silent daemon must not grow without limit, and dropping
   * the newest would hide the most recent intent.
   */
  send(plaintext: string | ArrayBuffer): void {
    if (this.state === ChannelState.Closed) {
      throw new Error('Channel is closed');
    }
    if (this.state !== ChannelState.Open) {
      if (this.pendingSends.length >= MAX_PENDING_SENDS) {
        this.pendingSends.shift();
      }
      this.pendingSends.push(plaintext);
      return;
    }
    this.sendEncrypted(plaintext);
  }

  /**
   * Closes the channel. `onclose` fires exactly once whichever side initiates:
   * the transport reports a local close synthetically, and `handleClose` guards
   * against a second delivery.
   */
  async close(code?: number, reason?: string): Promise<void> {
    this.clearHandshakeTimer();
    if (this.state === ChannelState.Closed) {
      return;
    }
    this.state = ChannelState.Closed;
    this.pendingSends = [];
    await this.transport.close(code, reason);
  }

  private sendHello(hello: string): void {
    // Plaintext, and a TEXT frame: a binary hello is rejected by the daemon.
    this.transport.send(hello).catch((error: Error): void => {
      // Sends can fail while the socket transitions through CLOSING. Report it,
      // but never throw out of the retry timer.
      this.onerror?.(error);
    });
  }

  private sendEncrypted(plaintext: string | ArrayBuffer): void {
    const isBinaryPayload: boolean = typeof plaintext !== 'string';
    const bundle: ArrayBuffer = encrypt(this.sharedKey, plaintext);
    const frame: string | ArrayBuffer = isBinaryPayload && this.binaryCiphertext
      ? bundle
      : encodeBase64(new Uint8Array(bundle));

    this.transport.send(frame).catch((error: Error): void => {
      if (this.state === ChannelState.Closed) {
        // The socket died with sends in flight — HarmonyOS delivers those
        // rejections after the close, and on a backgrounded app it delivers all
        // of them at once when the process resumes. The channel is already gone;
        // failing it again would only bury the real close reason.
        return;
      }
      // A failed send on an open channel is fatal: the peer's view of the stream
      // has diverged from ours and there is no resynchronisation point.
      this.onerror?.(error);
      this.failChannel(`Send failed: ${error.message}`);
    });
  }

  /**
   * Entry point for every inbound frame.
   *
   * Wrapped whole: this runs inside the platform's message callback, where an
   * escaping exception has no handler above it in ArkTS. A malformed frame must
   * fail the channel — which the caller can see and recover from — not unwind
   * into native code.
   */
  private handleMessage(message: TransportMessage): void {
    try {
      this.dispatchMessage(message);
    } catch (error) {
      const detail: string = error instanceof Error ? error.message : String(error);
      this.failChannel(`Failed to handle an inbound frame: ${detail}`);
    }
  }

  private dispatchMessage(message: TransportMessage): void {
    if (this.state === ChannelState.Closed) {
      return;
    }

    if (message.isBinary) {
      if (this.state !== ChannelState.Open) {
        // Binary frames before the handshake completes are not ours to read.
        return;
      }
      this.decryptFrame(message.data as ArrayBuffer, true);
      return;
    }

    const text: string = message.data as string;

    // Only a JSON object can be a control frame, and base64 never starts with
    // '{'. Checking first avoids a parse attempt on every ciphertext frame.
    if (text.trim().startsWith('{')) {
      const control: E2eeControlFrame | null = parseControlFrame(text);
      if (control !== null) {
        this.handleControlFrame(control);
        return;
      }
    }

    if (this.state !== ChannelState.Open) {
      // Still handshaking: anything that is not e2ee_ready is not for us.
      return;
    }
    // decodeBase64 raises a plain Error on anything the alphabet rejects; the
    // wrapper in handleMessage turns that into a channel failure.
    this.decryptFrame(decodeBase64(text).buffer as ArrayBuffer, false);
  }

  private handleControlFrame(control: E2eeControlFrame): void {
    const type: string = control.type ?? '';

    if (type === 'e2ee_ready') {
      this.completeHandshake(control);
      return;
    }
    if (type === 'e2ee_hello') {
      // Only the daemon answers hellos; ours can be echoed back by a relay that
      // replays buffered frames. Ignore rather than treat as an attack.
      return;
    }
    if (this.state === ChannelState.Open) {
      // Anything else in plaintext on an encrypted channel is a protocol fault,
      // not a message: refusing it is what keeps the channel end-to-end.
      this.failChannel(`Received plaintext frame on encrypted channel (type=${type || 'unknown'})`);
    }
  }

  private completeHandshake(ready: E2eeControlFrame): void {
    if (this.state === ChannelState.Open) {
      // A duplicate e2ee_ready answers a retried hello; nothing to redo.
      return;
    }
    this.clearHandshakeTimer();
    // A bare {"type":"e2ee_ready"} from an older daemon means base64 only.
    this.binaryCiphertext = ready.capabilities?.binaryCiphertext === true;
    this.state = ChannelState.Open;
    this.wasEverOpen = true;

    const queued: Array<string | ArrayBuffer> = this.pendingSends;
    this.pendingSends = [];

    // onopen runs first so a send issued inside it reaches the wire before the
    // backlog, matching the reference channel's ordering.
    this.onopen?.();
    for (const plaintext of queued) {
      this.sendEncrypted(plaintext);
    }
  }

  private decryptFrame(bundle: ArrayBuffer, frameWasBinary: boolean): void {
    let plaintext: ArrayBuffer;
    try {
      plaintext = decrypt(this.sharedKey, bundle);
    } catch (error) {
      const message: string = error instanceof Error ? error.message : String(error);
      this.failChannel(`Failed to decrypt a ${frameWasBinary ? 'binary' : 'base64 text'} frame: ${message}`);
      return;
    }

    if (frameWasBinary) {
      this.onmessage?.(new ChannelPayload(true, null, plaintext));
      return;
    }

    try {
      const text: string = textDecoder.decodeToString(new Uint8Array(plaintext));
      this.onmessage?.(new ChannelPayload(false, text, plaintext));
    } catch {
      if (this.binaryCiphertext) {
        // With binary framing negotiated, a text frame always carries text.
        this.failChannel('Decrypted a text frame that is not valid UTF-8');
        return;
      }
      // A peer without binary framing sends binary payloads as base64 in a text
      // frame, so undecodable bytes are data rather than corruption.
      this.onmessage?.(new ChannelPayload(true, null, plaintext));
    }
  }

  private handleClose(code: number, reason: string): void {
    if (this.closeReported) {
      return;
    }
    this.closeReported = true;
    this.clearHandshakeTimer();
    this.state = ChannelState.Closed;
    this.pendingSends = [];
    this.onclose?.(code, this.wasEverOpen ? reason : describeEarlyClose(code, reason));
  }

  private failChannel(message: string): void {
    this.onerror?.(new Error(message));
    this.close(CLOSE_PROTOCOL_FAULT, message).catch((): void => {
      // Already closing; the error above is what matters.
    });
  }

  private clearHandshakeTimer(): void {
    if (this.handshakeTimer !== -1) {
      clearInterval(this.handshakeTimer);
      this.handshakeTimer = -1;
    }
  }
}

function parseControlFrame(text: string): E2eeControlFrame | null {
  try {
    return JSON.parse(text) as E2eeControlFrame;
  } catch {
    return null;
  }
}

/**
 * Close codes seen before the channel opens point at the wrong end of the
 * connection often enough to be worth naming.
 */
function describeEarlyClose(code: number, reason: string): string {
  const suffix: string = reason.length > 0 ? `: ${reason}` : '';
  if (code === 1012) {
    return `relay reports the daemon side dropped (1012${suffix}). ` +
      'After a successful e2ee_ready this usually means the application hello was not sent within 15s.';
  }
  if (code === 4001) {
    return `daemon closed the session on hello timeout (4001${suffix})`;
  }
  return `closed before the channel opened (${code}${suffix})`;
}
