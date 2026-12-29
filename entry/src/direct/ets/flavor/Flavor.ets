/*
 * The direct build: installed by hand, and kept current by signed web bundles.
 */

import { common } from '@kit.AbilityKit';
import { BundleSource } from 'entry/ets/shell/BundleSource';
import { Distribution, WebUpdates } from 'entry/ets/shell/WebUpdates';
import { BundleUpdater } from './BundleUpdater';

export const DISTRIBUTION: Distribution = 'direct';

/** Whoever installs this build by hand does not go through the store's consent screen. */
export const ASKS_CONSENT: boolean = false;

export function createWebUpdates(context: common.Context, builtIn: BundleSource): WebUpdates {
  return new BundleUpdater(context, builtIn);
}
