/*
 * Local notifications for events that need a person.
 *
 * This is the half of "knowing something needs you" that costs nothing: no AGC
 * project, no Push Kit credentials, no review, no cloud round trip. It works
 * whenever the app is alive — which, with the continuous task, includes being
 * backgrounded and screen-off.
 *
 * It does NOT replace push. When the process is gone nothing here runs, and that
 * is exactly what Push Kit is for.
 *
 * One upstream rule makes this load-bearing rather than a nicety: a connected
 * client whose user has been active within PRESENCE_THRESHOLD_MS (180s)
 * SUPPRESSES push for every device, and gets an in-app message instead. So a
 * client that holds a socket and reports presence, without rendering
 * notifications locally, silently swallows attention events — on the phone and
 * everywhere else. Notifications first, presence reporting only after.
 */

import { notificationManager } from '@kit.NotificationKit';
import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const LOG_DOMAIN: number = 0x0001;
const LOG_TAG: string = 'PaseoNotify';

/**
 * Notification ids are derived from the agent id so a second event for the same
 * agent replaces the first rather than stacking.
 */
const ID_BASE: number = 1000;
const ID_RANGE: number = 8000;

function idForAgent(agentId: string, offset: number): number {
  let hash: number = 0;
  for (let i: number = 0; i < agentId.length; i++) {
    hash = (hash * 31 + agentId.charCodeAt(i)) % ID_RANGE;
  }
  return ID_BASE + hash + offset;
}

async function buildOpenAgentAgent(
  context: common.UIAbilityContext,
  agentId: string,
): Promise<WantAgent> {
  const info: wantAgent.WantAgentInfo = {
    wants: [
      {
        bundleName: context.abilityInfo.bundleName,
        abilityName: 'EntryAbility',
        parameters: { openAgentId: agentId },
      },
    ],
    actionType: wantAgent.OperationType.START_ABILITY,
    // Distinct per agent, or the system reuses the first agent's payload.
    requestCode: idForAgent(agentId, 0),
    actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
  };
  return await wantAgent.getWantAgent(info);
}

async function publish(
  context: common.UIAbilityContext,
  agentId: string,
  offset: number,
  title: string,
  body: string,
  slot: notificationManager.SlotType,
): Promise<void> {
  try {
    const request: notificationManager.NotificationRequest = {
      id: idForAgent(agentId, offset),
      notificationSlotType: slot,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: { title: title, text: body },
      },
      wantAgent: await buildOpenAgentAgent(context, agentId),
      // Tapping opens the agent; it should not linger afterwards.
      tapDismissed: true,
    };
    await notificationManager.publish(request);
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.warn(
      LOG_DOMAIN,
      LOG_TAG,
      'publish failed (code %{public}d: %{public}s)',
      businessError.code,
      businessError.message,
    );
  }
}

/** An agent is blocked on a permission — the one event that stops work dead. */
export async function notifyPermission(
  context: common.UIAbilityContext,
  agentId: string,
  agentTitle: string,
  detail: string,
): Promise<void> {
  await publish(
    context,
    agentId,
    0,
    agentTitle.length > 0 ? agentTitle : 'Agent needs permission',
    detail.length > 0 ? detail : 'Waiting for your decision',
    notificationManager.SlotType.SOCIAL_COMMUNICATION,
  );
}

/** Finished, errored, or otherwise asking for a look. */
export async function notifyAttention(
  context: common.UIAbilityContext,
  agentId: string,
  agentTitle: string,
  reason: string,
): Promise<void> {
  const body: string = reason === 'error'
    ? 'Ended with an error'
    : reason === 'finished'
      ? 'Finished'
      : 'Needs attention';
  await publish(
    context,
    agentId,
    1,
    agentTitle.length > 0 ? agentTitle : 'Agent',
    body,
    notificationManager.SlotType.SERVICE_INFORMATION,
  );
}

/** Clears both notifications for an agent, e.g. when its session is opened. */
export async function clearForAgent(agentId: string): Promise<void> {
  for (const offset of [0, 1]) {
    try {
      await notificationManager.cancel(idForAgent(agentId, offset));
    } catch {
      // Nothing posted under that id; not worth reporting.
    }
  }
}
