/*
 * The AppGallery build. Its review guide (3.13) allows no code from elsewhere that changes what
 * the app does, so the web app is the one in the HAP and a new one arrives with a new version.
 */

import { common } from '@kit.AbilityKit';
import { BundleSource } from 'entry/ets/shell/BundleSource';
import { Distribution, UpdateStatus, WebUpdates } from 'entry/ets/shell/WebUpdates';

export const DISTRIBUTION: Distribution = 'store';

/** The review guide (7.5) wants the privacy policy accepted before anything is collected. */
export const ASKS_CONSENT: boolean = true;

class BuiltInOnly implements WebUpdates {
  readonly serving: BundleSource;

  constructor(builtIn: BundleSource) {
    this.serving = builtIn;
  }

  status(): UpdateStatus {
    return new UpdateStatus(this.serving, 'updates come with the app', 0, 0);
  }

  maybeCheck(): void {
  }

  async checkNow(_releases: string | undefined): Promise<string> {
    return 'updates come with the app';
  }

  markBad(_id: string): void {
  }
}

export function createWebUpdates(_context: common.Context, builtIn: BundleSource): WebUpdates {
  return new BuiltInOnly(builtIn);
}
