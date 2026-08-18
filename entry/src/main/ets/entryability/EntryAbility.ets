import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';

const DOMAIN: number = 0x0001;
const TAG: string = 'Paseo';

/**
 * Key under which an inbound pairing offer is handed to the UI.
 *
 * This is the entry point a QR scan or a deep link will eventually use. It only
 * pre-fills the field — connecting stays an explicit user action, because a
 * pairing offer is a credential and an app that connected on arrival would let
 * anything on the device point this client at a daemon of its choosing.
 */
export const PENDING_OFFER_KEY: string = 'pendingPairingOffer';

/**
 * Bumped on every resume so the UI can reconnect.
 *
 * The socket does not survive an arbitrary stay in the background — a continuous
 * task buys minutes, not indefinite life — so returning to the foreground is the
 * one moment a client is guaranteed to be able to repair itself.
 */
export const FOREGROUND_TICK_KEY: string = 'foregroundTick';

/** Agent id carried by a notification tap. */
export const PENDING_AGENT_KEY: string = 'pendingOpenAgentId';

function capturePairingOffer(want: Want): void {
  const offer: string | undefined = want.parameters?.offer as string | undefined;
  if (offer !== undefined && offer.length > 0) {
    AppStorage.setOrCreate(PENDING_OFFER_KEY, offer);
    hilog.info(DOMAIN, TAG, 'Received a pairing offer (%{public}d chars)', offer.length);
  }

  // A notification is only useful if it lands on the agent it is about.
  const agentId: string | undefined = want.parameters?.openAgentId as string | undefined;
  if (agentId !== undefined && agentId.length > 0) {
    AppStorage.setOrCreate(PENDING_AGENT_KEY, agentId);
    hilog.info(DOMAIN, TAG, 'Notification asked for agent %{public}s', agentId);
  }
}

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onCreate');
    capturePairingOffer(want);
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    capturePairingOffer(want);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, 'loadContent succeeded');
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onForeground');
    const tick: number = (AppStorage.get<number>(FOREGROUND_TICK_KEY) ?? 0) + 1;
    AppStorage.setOrCreate(FOREGROUND_TICK_KEY, tick);
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onBackground');
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onDestroy');
  }
}
