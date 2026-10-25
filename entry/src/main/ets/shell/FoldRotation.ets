/*
 * Holds a foldable phone in portrait while it is folded, unless the person turns that off.
 *
 * module.json5 asks for auto_rotation_restricted: the window follows the sensor within the
 * system's rotation lock. Folded, that swings a phone-sized screen into landscape at the slightest
 * tilt; unfolded, landscape is much of the point of the big screen. So while the screen is
 * phone-sized the window asks for portrait, and otherwise for the manifest's orientation again.
 *
 * Folded is read from the screen's shape, not from display.getFoldStatus(): a tri-fold reports
 * combined states (FOLDED_WITH_SECOND_EXPANDED and the like) whose meaning differs by device,
 * while a short side under 600vp is a phone on every foldable.
 *
 * Only phones take part. A foldable 2in1 such as the MateBook Fold is never phone-sized, so the
 * switch would do nothing there.
 *
 * The choice lives in the shell's own preferences rather than the page's settings, so it holds
 * from the first frame, before the page has loaded.
 */

import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { display, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoRotation';

const PREFERENCES_NAME: string = 'paseo-shell';
const LOCK_WHEN_FOLDED_KEY: string = 'lockPortraitWhenFolded';

/** sw600dp, the usual line between a phone and a tablet. */
const PHONE_SHORT_SIDE_VP: number = 600;

export class RotationStatus {
  /** A foldable phone: the only device the switch applies to. */
  foldable: boolean;
  folded: boolean;
  lockWhenFolded: boolean;

  constructor(foldable: boolean, folded: boolean, lockWhenFolded: boolean) {
    this.foldable = foldable;
    this.folded = folded;
    this.lockWhenFolded = lockWhenFolded;
  }
}

export class FoldRotation {
  private readonly foldable: boolean;
  private readonly store: preferences.Preferences | null;
  private lockWhenFolded: boolean;
  private mainWindow: window.Window | null = null;
  private applied: window.Orientation | null = null;

  constructor(context: common.UIAbilityContext) {
    this.foldable = isFoldable();
    this.store = openStore(context);
    this.lockWhenFolded = this.store === null ? true : this.store.getSync(LOCK_WHEN_FOLDED_KEY, true) === true;
    if (this.foldable) {
      this.watch();
    }
  }

  attach(mainWindow: window.Window): void {
    this.mainWindow = mainWindow;
    this.apply();
  }

  status(): RotationStatus {
    return new RotationStatus(this.foldable, this.foldable && isPhoneSized(), this.lockWhenFolded);
  }

  async setLockWhenFolded(enabled: boolean): Promise<RotationStatus> {
    this.lockWhenFolded = enabled;
    const store: preferences.Preferences | null = this.store;
    if (store !== null) {
      try {
        store.putSync(LOCK_WHEN_FOLDED_KEY, enabled);
        await store.flush();
      } catch (error) {
        // Still applied below, for as long as the app runs.
        hilog.warn(DOMAIN, TAG, 'could not save the rotation choice');
      }
    }
    this.apply();
    return this.status();
  }

  private watch(): void {
    try {
      // Folding fires both, in an order that differs by device; applying twice is harmless.
      display.on('foldStatusChange', (): void => {
        this.apply();
      });
      display.on('change', (): void => {
        this.apply();
      });
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'fold and display events unavailable');
    }
  }

  private apply(): void {
    const mainWindow: window.Window | null = this.mainWindow;
    if (mainWindow === null || !this.foldable) {
      return;
    }
    const target: window.Orientation = this.lockWhenFolded && isPhoneSized()
      ? window.Orientation.PORTRAIT
      : window.Orientation.AUTO_ROTATION_RESTRICTED;
    if (target === this.applied) {
      return;
    }
    this.applied = target;
    mainWindow.setPreferredOrientation(target).catch((error: BusinessError): void => {
      this.applied = null;
      hilog.warn(DOMAIN, TAG, 'setPreferredOrientation failed (code %{public}d)', error.code);
    });
  }
}

function isFoldable(): boolean {
  try {
    return deviceInfo.deviceType === 'phone' && display.isFoldable();
  } catch (error) {
    return false;
  }
}

function isPhoneSized(): boolean {
  try {
    const current: display.Display = display.getDefaultDisplaySync();
    return Math.min(current.width, current.height) / current.densityPixels < PHONE_SHORT_SIDE_VP;
  } catch (error) {
    return false;
  }
}

function openStore(context: common.UIAbilityContext): preferences.Preferences | null {
  try {
    return preferences.getPreferencesSync(context, { name: PREFERENCES_NAME });
  } catch (error) {
    hilog.warn(DOMAIN, TAG, 'preferences unavailable; the choice will not persist');
    return null;
  }
}
