/*
 * Persisted pairing state.
 *
 * The client id is the important one. The daemon keeps a session alive for 90s
 * after a socket drops and resumes it when the same client id reconnects, so a
 * fresh id per launch leaks a session for a minute and a half and loses every
 * subscription with it. Generate once, keep forever.
 *
 * The offer is stored so the app reconnects without re-scanning. It is not a
 * secret in the confidentiality sense — the daemon public key is public — but it
 * identifies the daemon, so it stays in app-private preferences.
 */

import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { generateClientId } from '../transport/DaemonConnection';

const STORE_NAME: string = 'paseo_pairing';
const KEY_CLIENT_ID: string = 'clientId';
const KEY_OFFER_URL: string = 'offerUrl';

function describe(error: Object, action: string): Error {
  const businessError = error as BusinessError;
  return new Error(`${action} failed (code ${businessError.code}: ${businessError.message})`);
}

export class PairingStore {
  private store: preferences.Preferences;

  private constructor(store: preferences.Preferences) {
    this.store = store;
  }

  static async open(context: common.Context): Promise<PairingStore> {
    try {
      const options: preferences.Options = { name: STORE_NAME };
      return new PairingStore(await preferences.getPreferences(context, options));
    } catch (error) {
      throw describe(error, 'Opening preferences');
    }
  }

  /** Stable across launches; generated on first use. */
  async clientId(): Promise<string> {
    const existing: string = await this.read(KEY_CLIENT_ID);
    if (existing.length > 0) {
      return existing;
    }
    const generated: string = generateClientId();
    await this.write(KEY_CLIENT_ID, generated);
    return generated;
  }

  async offerUrl(): Promise<string> {
    return await this.read(KEY_OFFER_URL);
  }

  async setOfferUrl(url: string): Promise<void> {
    await this.write(KEY_OFFER_URL, url);
  }

  private async read(key: string): Promise<string> {
    try {
      return await this.store.get(key, '') as string;
    } catch (error) {
      throw describe(error, `Reading ${key}`);
    }
  }

  private async write(key: string, value: string): Promise<void> {
    try {
      await this.store.put(key, value);
      await this.store.flush();
    } catch (error) {
      throw describe(error, `Writing ${key}`);
    }
  }
}
