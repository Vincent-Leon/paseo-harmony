/*
 * Request/response correlation over the encrypted channel.
 *
 * Everything after the hello is wrapped: {"type":"session","message":{...}}.
 * Inside that envelope the correlation id sits in two different places, which is
 * the single easiest thing to get wrong:
 *
 *   request   message.requestId
 *   response  message.payload.requestId
 *
 * Response type names follow the request: a dotted RPC replaces the trailing
 * `.request` with `.response`; the older flat names use `foo_request` /
 * `foo_response`. Failures come back as `rpc_error` with the requestId in the
 * payload, so a waiter must settle on either or it hangs for the full timeout.
 */

import { util } from '@kit.ArkTS';

/** Deliberately long: mobile links over a relay are slow, and upstream uses 60s. */
const REQUEST_TIMEOUT_MS: number = 60000;

class PendingRequest {
  readonly requestType: string;
  readonly resolve: (payload: string) => void;
  readonly reject: (error: Error) => void;
  timer: number;

  constructor(
    requestType: string,
    resolve: (payload: string) => void,
    reject: (error: Error) => void,
    timer: number,
  ) {
    this.requestType = requestType;
    this.resolve = resolve;
    this.reject = reject;
    this.timer = timer;
  }
}

interface RpcErrorPayloadJson {
  requestId?: string;
  requestType?: string;
  error?: string;
  code?: string;
}

interface SessionMessageJson {
  type?: string;
  requestId?: string;
  payload?: RpcErrorPayloadJson;
}

interface EnvelopeJson {
  type?: string;
  message?: SessionMessageJson;
}

export type EnvelopeSender = (json: string) => void;
/** Session messages that are not RPC responses — streams, status, updates. */
export type UnsolicitedHandler = (messageType: string, messageJson: string) => void;

export function responseTypeFor(requestType: string): string {
  if (requestType.endsWith('.request')) {
    return `${requestType.slice(0, -'.request'.length)}.response`;
  }
  if (requestType.endsWith('_request')) {
    return `${requestType.slice(0, -'_request'.length)}_response`;
  }
  return requestType;
}

export class RpcClient {
  private send: EnvelopeSender;
  private pending: Map<string, PendingRequest> = new Map<string, PendingRequest>();

  onunsolicited: UnsolicitedHandler | null = null;

  constructor(send: EnvelopeSender) {
    this.send = send;
  }

  /**
   * Sends a session RPC and resolves with the raw response message JSON.
   *
   * `fieldsJson` is the request body without the envelope, type or requestId —
   * for example `{"includeArchived":false}` or `{}`. Returning raw JSON keeps
   * this layer free of every message's shape; callers parse what they know.
   */
  request(requestType: string, fieldsJson: string): Promise<string> {
    const requestId: string = util.generateRandomUUID(false);

    return new Promise<string>((resolve: (payload: string) => void, reject: (error: Error) => void) => {
      const timer: number = setTimeout((): void => {
        this.pending.delete(requestId);
        reject(new Error(`${requestType} timed out after ${REQUEST_TIMEOUT_MS}ms`));
      }, REQUEST_TIMEOUT_MS);

      this.pending.set(requestId, new PendingRequest(requestType, resolve, reject, timer));

      const fields: string = fieldsJson.trim();
      if (!fields.startsWith('{') || !fields.endsWith('}')) {
        clearTimeout(timer);
        this.pending.delete(requestId);
        reject(new Error(`Request body for ${requestType} must be a JSON object`));
        return;
      }
      // Splice the caller's fields in beside type and requestId. ArkTS has no
      // spread for dynamic objects, so the envelope is assembled as text.
      const body: string = fields.length <= 2 ? '' : `,${fields.slice(1, -1)}`;
      const envelope: string =
        `{"type":"session","message":{"type":${JSON.stringify(requestType)},` +
        `"requestId":${JSON.stringify(requestId)}${body}}}`;

      try {
        this.send(envelope);
      } catch (error) {
        clearTimeout(timer);
        this.pending.delete(requestId);
        reject(error instanceof Error ? error : new Error(String(error)));
      }
    });
  }

  /**
   * Routes one decrypted frame. Returns true when it belonged to a waiter.
   *
   * Anything unrecognised is handed to `onunsolicited` rather than validated:
   * replicating the reference client's full-union validation would make a newer
   * daemon break this one.
   */
  dispatch(json: string): boolean {
    let envelope: EnvelopeJson;
    try {
      envelope = JSON.parse(json) as EnvelopeJson;
    } catch {
      return false;
    }

    if (envelope.type !== 'session' || envelope.message === undefined) {
      return false;
    }

    const message: SessionMessageJson = envelope.message;
    const messageType: string = message.type ?? '';
    const requestId: string = message.payload?.requestId ?? '';

    if (requestId.length > 0) {
      const waiter: PendingRequest | undefined = this.pending.get(requestId);
      if (waiter !== undefined) {
        this.pending.delete(requestId);
        clearTimeout(waiter.timer);

        if (messageType === 'rpc_error') {
          const detail: string = message.payload?.error ?? 'unknown error';
          const code: string = message.payload?.code ?? 'unknown';
          waiter.reject(new Error(`${waiter.requestType} failed (${code}): ${detail}`));
        } else {
          waiter.resolve(JSON.stringify(message));
        }
        return true;
      }
    }

    this.onunsolicited?.(messageType, JSON.stringify(message));
    return false;
  }

  /** Fails every waiter. Called when the connection drops, so nothing hangs. */
  rejectAll(reason: string): void {
    const waiters: PendingRequest[] = Array.from(this.pending.values());
    this.pending.clear();
    for (const waiter of waiters) {
      clearTimeout(waiter.timer);
      waiter.reject(new Error(`${waiter.requestType} aborted: ${reason}`));
    }
  }

  pendingCount(): number {
    return this.pending.size;
  }
}
