/*
 * Continuous task, so the socket can outlive the app going to the background.
 *
 * Without one the system tears the WebSocket down when the ability backgrounds,
 * and does not even deliver the error/close callbacks until the process resumes.
 *
 * A DATA_TRANSFER task is not granted unconditionally. The system creates a
 * live-view notification on the app's behalf and expects the app to keep
 * updating it; measured on a GRL-AL10, a task that never publishes an update is
 * cancelled after about ten minutes. That is why this uses the `string[]`
 * overload — it is the one that returns the `notificationId` needed to publish
 * against (the enum overload returns void and leaves no way to refresh).
 *
 * DATA_TRANSFER is the mode whose meaning fits: the app really is moving data
 * for the user. TASK_KEEPING would be a better fit for a control channel but
 * needs the ACL permission KEEP_BACKGROUND_RUNNING_SYSTEM, which a normal
 * profile does not carry.
 *
 * Everything here is best-effort. A client that cannot hold the background is
 * still a working client in the foreground, and the socket is a latency
 * optimisation rather than something correctness depends on — the daemon owns
 * the agents and replays the timeline on reconnect.
 */

import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const LOG_DOMAIN: number = 0x0001;
const LOG_TAG: string = 'PaseoM0';

/** The observed cancellation ceiling is ~10 minutes; refresh well inside it. */
const REFRESH_INTERVAL_MS: number = 4 * 60 * 1000;
const LIVE_VIEW_TYPE_CODE: number = 1;

export class BackgroundSessionResult {
  readonly active: boolean;
  readonly detail: string;

  constructor(active: boolean, detail: string) {
    this.active = active;
    this.detail = detail;
  }
}

export type BackgroundLostHandler = (reason: string) => void;

let running: boolean = false;
let notificationId: number = -1;
let refreshTimer: number = -1;
let refreshCount: number = 0;
let startedAt: number = 0;
let lostHandler: BackgroundLostHandler | null = null;
let listenersBound: boolean = false;

/**
 * The live view refresh needs notification permission, which is not implied by
 * the continuous task.
 *
 * The system proxy creates the task's notification regardless, so the task
 * starts and looks healthy — but every attempt to publish an update against it
 * fails with 1600004 "Notification disabled", and the task is then cancelled for
 * never updating. The permission has to be asked for explicitly, once.
 */
async function ensureNotificationsEnabled(
  context: common.UIAbilityContext,
): Promise<boolean> {
  try {
    if (notificationManager.isNotificationEnabledSync()) {
      return true;
    }
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'background: could not read notification state');
  }

  try {
    await notificationManager.requestEnableNotification(context);
    return true;
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.warn(
      LOG_DOMAIN,
      LOG_TAG,
      'background: notification permission refused (code %{public}d: %{public}s)',
      businessError.code,
      businessError.message,
    );
    return false;
  }
}

/** Tapping the system notification returns to the app. */
async function buildReturnAgent(bundleName: string): Promise<WantAgent> {
  const info: wantAgent.WantAgentInfo = {
    wants: [
      {
        bundleName: bundleName,
        abilityName: 'EntryAbility',
      },
    ],
    actionType: wantAgent.OperationType.START_ABILITY,
    requestCode: 0,
    actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
  };
  return await wantAgent.getWantAgent(info);
}

/**
 * Republishes the system-created live view.
 *
 * A third-party app cannot create this content type; it publishes against the
 * id the background task system proxy already created, which both refreshes the
 * notification and tells the system the task is still doing something.
 */
async function refreshLiveView(status: string): Promise<void> {
  if (notificationId < 0) {
    return;
  }
  const elapsedMinutes: number = Math.floor((Date.now() - startedAt) / 60000);
  const request: notificationManager.NotificationRequest = {
    id: notificationId,
    content: {
      notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
      systemLiveView: {
        typeCode: LIVE_VIEW_TYPE_CODE,
        title: 'Paseo',
        text: `${status} · ${elapsedMinutes}m`,
      },
    },
  };

  try {
    await notificationManager.publish(request);
    refreshCount += 1;
    hilog.info(LOG_DOMAIN, LOG_TAG, 'background: live view refreshed (#%{public}d)', refreshCount);
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.warn(
      LOG_DOMAIN,
      LOG_TAG,
      'background: live view refresh failed (code %{public}d: %{public}s)',
      businessError.code,
      businessError.message,
    );
  }
}

/**
 * Subscribes to the system telling us the task was suspended or cancelled.
 *
 * Without this the app has no way to learn it was killed — it simply stops
 * being connected and finds out on the way back to the foreground.
 */
function bindLifecycleListeners(): void {
  if (listenersBound) {
    return;
  }
  listenersBound = true;

  try {
    backgroundTaskManager.on('continuousTaskCancel', (info: backgroundTaskManager.ContinuousTaskCancelInfo) => {
      running = false;
      stopRefreshTimer();
      const reason: string = `continuous task cancelled (reason ${info.reason}, id ${info.id})`;
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'background: %{public}s', reason);
      lostHandler?.(reason);
    });
    backgroundTaskManager.on('continuousTaskSuspend', (info: backgroundTaskManager.ContinuousTaskSuspendInfo) => {
      const reason: string = `continuous task suspended (reason ${info.suspendReason}, id ${info.continuousTaskId})`;
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'background: %{public}s', reason);
      lostHandler?.(reason);
    });
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.warn(
      LOG_DOMAIN,
      LOG_TAG,
      'background: could not subscribe to task lifecycle (code %{public}d)',
      businessError.code,
    );
  }
}

function stopRefreshTimer(): void {
  if (refreshTimer !== -1) {
    clearInterval(refreshTimer);
    refreshTimer = -1;
  }
}

export function setBackgroundLostHandler(handler: BackgroundLostHandler | null): void {
  lostHandler = handler;
}

export type StatusProvider = () => string;

let statusProvider: StatusProvider | null = null;

export async function startBackgroundSession(
  context: common.UIAbilityContext,
  status: StatusProvider,
): Promise<BackgroundSessionResult> {
  if (running) {
    return new BackgroundSessionResult(true, 'already running');
  }

  bindLifecycleListeners();
  statusProvider = status;

  const notificationsEnabled: boolean = await ensureNotificationsEnabled(context);

  try {
    const agent: WantAgent = await buildReturnAgent(context.abilityInfo.bundleName);
    const notification: backgroundTaskManager.ContinuousTaskNotification =
      await backgroundTaskManager.startBackgroundRunning(context, ['dataTransfer'], agent);

    running = true;
    notificationId = notification.notificationId;
    startedAt = Date.now();
    refreshCount = 0;

    await refreshLiveView(status());
    stopRefreshTimer();
    refreshTimer = setInterval((): void => {
      // Re-read every time: the status captured at start would keep claiming a
      // healthy connection long after the socket died.
      refreshLiveView(statusProvider === null ? 'Paseo' : statusProvider());
    }, REFRESH_INTERVAL_MS);

    const caveat: string = notificationsEnabled
      ? ''
      : ' — WITHOUT notification permission, so refreshes will fail and the task will be cancelled';
    return new BackgroundSessionResult(
      true,
      `continuous task active (dataTransfer, notification ${notificationId})${caveat}`,
    );
  } catch (error) {
    const businessError = error as BusinessError;
    return new BackgroundSessionResult(false, describeFailure(businessError));
  }
}

export async function stopBackgroundSession(
  context: common.UIAbilityContext,
): Promise<BackgroundSessionResult> {
  stopRefreshTimer();
  statusProvider = null;
  if (!running) {
    return new BackgroundSessionResult(false, 'not running');
  }
  try {
    await backgroundTaskManager.stopBackgroundRunning(context);
    running = false;
    notificationId = -1;
    return new BackgroundSessionResult(false, `stopped after ${refreshCount} refreshes`);
  } catch (error) {
    const businessError = error as BusinessError;
    return new BackgroundSessionResult(running, describeFailure(businessError));
  }
}

export function isBackgroundSessionRunning(): boolean {
  return running;
}

function describeFailure(error: BusinessError): string {
  const code: number = error.code;
  if (code === 201) {
    return 'missing ohos.permission.KEEP_BACKGROUND_RUNNING';
  }
  if (code === 9800005) {
    return 'continuous task verification failed — the mode is not allowed for this app on this device';
  }
  if (code === 9800006) {
    return 'notification verification failed — the system could not post the required notification';
  }
  if (code === 9800004) {
    return 'system service rejected the request';
  }
  return `code ${code}: ${error.message}`;
}
