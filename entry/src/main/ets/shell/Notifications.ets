/*
 * Local notifications raised on behalf of the web app.
 *
 * The web app decides when something needs a person and what to say; this only
 * puts it on screen and remembers what to open when it is tapped. The tap data
 * travels back to the page untouched, as the same JSON the page handed over, so
 * the page routes it with the code it already uses for native notifications.
 *
 * Slots matter on HarmonyOS: SOCIAL_COMMUNICATION banners and rings, while
 * SERVICE_INFORMATION is quieter. A permission request blocks an agent until
 * someone answers, so it is the only alert that takes the loud slot.
 */

import { notificationManager } from '@kit.NotificationKit';
import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoNotify';

/** Want parameter carrying the page's notification data back on a tap. */
export const NOTIFICATION_DATA_PARAM: string = 'paseoNotificationData';

/**
 * Ids are derived from the page's key, so a second alert for the same agent
 * replaces the first instead of stacking. The range stays clear of the live
 * view id the background task system proxy allocates.
 */
const ID_BASE: number = 10000;
const ID_RANGE: number = 80000;

export interface PresentInput {
  key?: string;
  title?: string;
  body?: string;
  data?: string;
  urgent?: boolean;
}

export interface DismissInput {
  key?: string;
}

let anonymousCounter: number = 0;
let slotsReady: boolean = false;
// Ids this module posted. cancelAll() would also take down the continuous
// task's live view, and the task is cancelled once that cannot be refreshed.
const postedIds: Set<number> = new Set<number>();

function idForKey(key: string): number {
  let hash: number = 0;
  for (let i: number = 0; i < key.length; i++) {
    hash = (hash * 31 + key.charCodeAt(i)) % ID_RANGE;
  }
  return ID_BASE + hash;
}

function nextAnonymousKey(): string {
  anonymousCounter += 1;
  return `anonymous-${Date.now()}-${anonymousCounter}`;
}

async function ensureSlots(): Promise<void> {
  if (slotsReady) {
    return;
  }
  slotsReady = true;
  const slots: notificationManager.SlotType[] = [
    notificationManager.SlotType.SOCIAL_COMMUNICATION,
    notificationManager.SlotType.SERVICE_INFORMATION,
  ];
  for (const slot of slots) {
    try {
      await notificationManager.addSlot(slot);
    } catch (error) {
      const businessError = error as BusinessError;
      hilog.warn(DOMAIN, TAG, 'addSlot %{public}d failed (code %{public}d)', slot, businessError.code);
    }
  }
}

async function buildTapAgent(context: common.UIAbilityContext, id: number, data: string): Promise<WantAgent> {
  const info: wantAgent.WantAgentInfo = {
    wants: [
      {
        bundleName: context.abilityInfo.bundleName,
        abilityName: context.abilityInfo.name,
        parameters: { 'paseoNotificationData': data },
      },
    ],
    actionType: wantAgent.OperationType.START_ABILITY,
    // Distinct per notification, or the system hands every tap the first payload.
    requestCode: id,
    actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
  };
  return await wantAgent.getWantAgent(info);
}

export function notificationsEnabled(): boolean {
  try {
    return notificationManager.isNotificationEnabledSync();
  } catch (error) {
    return false;
  }
}

/** Asks once; HarmonyOS shows its own dialog and remembers the answer. */
export async function requestNotifications(context: common.UIAbilityContext): Promise<boolean> {
  if (notificationsEnabled()) {
    return true;
  }
  try {
    await notificationManager.requestEnableNotification(context);
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.warn(DOMAIN, TAG, 'permission request refused (code %{public}d: %{public}s)', businessError.code,
      businessError.message);
  }
  return notificationsEnabled();
}

export async function presentNotification(context: common.UIAbilityContext, input: PresentInput): Promise<boolean> {
  if (!notificationsEnabled()) {
    return false;
  }
  await ensureSlots();
  const key: string = input.key !== undefined && input.key.length > 0 ? input.key : nextAnonymousKey();
  const id: number = idForKey(key);
  const urgent: boolean = input.urgent === true;
  try {
    const request: notificationManager.NotificationRequest = {
      id: id,
      notificationSlotType: urgent
        ? notificationManager.SlotType.SOCIAL_COMMUNICATION
        : notificationManager.SlotType.SERVICE_INFORMATION,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: input.title !== undefined && input.title.length > 0 ? input.title : 'Paseo',
          text: input.body ?? '',
        },
      },
      wantAgent: await buildTapAgent(context, id, input.data ?? '{}'),
      tapDismissed: true,
    };
    await notificationManager.publish(request);
    postedIds.add(id);
    return true;
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.warn(DOMAIN, TAG, 'publish failed (code %{public}d: %{public}s)', businessError.code,
      businessError.message);
    return false;
  }
}

export async function dismissNotification(input: DismissInput): Promise<void> {
  if (input.key === undefined || input.key.length === 0) {
    return;
  }
  const id: number = idForKey(input.key);
  postedIds.delete(id);
  try {
    await notificationManager.cancel(id);
  } catch (error) {
    // Nothing posted under that id.
  }
}

/** Clears every alert this module posted, e.g. once the person is looking at the app. */
export async function dismissAllNotifications(): Promise<void> {
  const ids: number[] = Array.from(postedIds);
  postedIds.clear();
  for (const id of ids) {
    try {
      await notificationManager.cancel(id);
    } catch (error) {
      // Already gone.
    }
  }
}
