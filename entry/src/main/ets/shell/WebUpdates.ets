/*
 * Which web bundle the shell serves, and whether newer ones may arrive without a new HAP.
 *
 * Each product brings its own flavor/Flavor.ets: the direct build updates the web app from signed
 * bundles (src/direct), the store build serves the one it was reviewed with (src/store).
 */

import { SHELL_API } from './Bridge';
import { BundleSource } from './BundleSource';

export type Distribution = 'direct' | 'store';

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

export interface WebUpdates {
  readonly serving: BundleSource;
  status(): UpdateStatus;
  maybeCheck(): void;
  checkNow(releases: string | undefined): Promise<string>;
  markBad(id: string): void;
}
