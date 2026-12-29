/*
 * Whether the person accepted the privacy policy and the terms. Until then the shell shows the
 * consent page instead of the web app, so nothing connects, asks for a permission or fetches a
 * push token. A new LEGAL_VERSION asks again.
 */

import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LEGAL_VERSION } from './Legal';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoConsent';

const PREFERENCES_NAME: string = 'paseo-shell';
const ACCEPTED_KEY: string = 'legalAcceptedVersion';

export class Consent {
  private readonly context: common.Context;
  private readonly asks: boolean;

  constructor(context: common.Context, asks: boolean) {
    this.context = context;
    this.asks = asks;
  }

  /** True while the consent page has to come first. A store that cannot be read counts as no. */
  isNeeded(): boolean {
    if (!this.asks) {
      return false;
    }
    try {
      return this.open().getSync(ACCEPTED_KEY, 0) !== LEGAL_VERSION;
    } catch (error) {
      return true;
    }
  }

  /** True in builds that ask, where the answer can also be taken back. */
  isRevocable(): boolean {
    return this.asks;
  }

  async accept(): Promise<void> {
    await this.save(LEGAL_VERSION);
  }

  async revoke(): Promise<void> {
    await this.save(0);
  }

  private async save(version: number): Promise<void> {
    try {
      const store: preferences.Preferences = this.open();
      store.putSync(ACCEPTED_KEY, version);
      await store.flush();
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'could not save the answer');
    }
  }

  private open(): preferences.Preferences {
    return preferences.getPreferencesSync(this.context, { name: PREFERENCES_NAME });
  }
}
