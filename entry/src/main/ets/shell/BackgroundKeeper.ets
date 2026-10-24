/*
 * Keeps the app process, and with it the web view's daemon connections, alive
 * while Paseo is in the background.
 *
 * Without a continuous task HarmonyOS suspends a backgrounded app within
 * seconds and the page's sockets die without a close event. The DATA_TRANSFER
 * task is the mode that fits and that a normal profile may hold; the findings
 * behind every detail here are in docs/relay-transport.md:
 *
 * - The system posts a live view for the task and expects the app to keep
 *   publishing to it. A task whose live view never changes is cancelled after
 *   about ten minutes, so it is refreshed well inside that.
 * - A refresh has to name the slot and content type the system returned and
 *   use typeCode 8 with the download template, the only one a DATA_TRANSFER
 *   live view takes. Anything else is not an update but one more notification
 *   next to the system's.
 * - HarmonyOS 7 creates the task's notification with a content type outside the
 *   public enum (8, in the LIVE_VIEW slot). Publishing against it fails with
 *   401 whatever the content, so there the system's notification is left alone
 *   and only refreshed where it is a SYSTEM_LIVE_VIEW, as on HarmonyOS 6.
 * - Refreshing needs notification permission, which the task does not imply.
 * - Only the string[] overload of startBackgroundRunning returns the live
 *   view's notification id, which is what a refresh publishes against.
 * - It has to be started while the app is in the foreground, which is why the
 *   page starts it from its settings switch and at launch.
 *
 * Everything is best-effort: the page is a working client in the foreground
 * either way, and the daemon replays the timeline on reconnect.
 */

import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { requestNotifications } from './Notifications';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoKeeper';

const REFRESH_INTERVAL_MS: number = 4 * 60 * 1000;
// The live view type a DATA_TRANSFER task's notification is created with.
const DATA_TRANSFER_TYPE_CODE: number = 8;
const DOWNLOAD_TEMPLATE: string = 'downloadTemplate';
// The template draws a progress bar; a held connection is simply complete.
const CONNECTED_PROGRESS: number = 100;

export interface StartInput {
  title?: string;
  text?: string;
}

export class KeeperStatus {
  active: boolean;
  detail: string;
  notificationsEnabled: boolean;
  startedAt: number;
  refreshes: number;
  lastLoss: string;
  // What the system created the task's notification as, and why a refresh last failed.
  slotType: number;
  contentType: number;
  lastRefreshError: string;

  constructor(active: boolean, detail: string, notificationsEnabled: boolean, startedAt: number, refreshes: number,
    lastLoss: string, slotType: number, contentType: number, lastRefreshError: string) {
    this.active = active;
    this.detail = detail;
    this.notificationsEnabled = notificationsEnabled;
    this.startedAt = startedAt;
    this.refreshes = refreshes;
    this.lastLoss = lastLoss;
    this.slotType = slotType;
    this.contentType = contentType;
    this.lastRefreshError = lastRefreshError;
  }
}

export type LossListener = (reason: string) => void;

export class BackgroundKeeper {
  private context: common.UIAbilityContext;
  private running: boolean = false;
  private notificationId: number = -1;
  private slotType: notificationManager.SlotType = notificationManager.SlotType.LIVE_VIEW;
  private contentType: notificationManager.ContentType =
    notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW;
  private starting: Promise<KeeperStatus> | null = null;
  private refreshTimer: number = -1;
  private refreshes: number = 0;
  private startedAt: number = 0;
  private title: string = 'Paseo';
  private text: string = '';
  private detail: string = 'not started';
  private lastLoss: string = '';
  private lastRefreshError: string = '';
  private notificationsAllowed: boolean = false;
  private listenersBound: boolean = false;
  private lossListener: LossListener | null = null;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  onLoss(listener: LossListener): void {
    this.lossListener = listener;
  }

  isActive(): boolean {
    return this.running;
  }

  status(): KeeperStatus {
    return new KeeperStatus(this.running, this.detail, this.notificationsAllowed, this.startedAt, this.refreshes,
      this.lastLoss, this.slotType, this.contentType, this.lastRefreshError);
  }

  /**
   * Starts the task, or refreshes it when it already runs. The page asks from
   * its settings switch and from its launch sync at nearly the same moment, so a
   * start already under way is joined rather than repeated.
   */
  async start(input: StartInput): Promise<KeeperStatus> {
    if (input.title !== undefined && input.title.length > 0) {
      this.title = input.title;
    }
    if (input.text !== undefined) {
      this.text = input.text;
    }
    if (this.starting !== null) {
      return await this.starting;
    }
    if (this.running) {
      await this.refresh();
      return this.status();
    }
    this.starting = this.startTask();
    try {
      return await this.starting;
    } finally {
      this.starting = null;
    }
  }

  private async startTask(): Promise<KeeperStatus> {
    this.bindListeners();
    this.notificationsAllowed = await requestNotifications(this.context);

    try {
      const agent: WantAgent = await this.buildReturnAgent();
      const notification: backgroundTaskManager.ContinuousTaskNotification =
        await backgroundTaskManager.startBackgroundRunning(this.context, ['dataTransfer'], agent);
      this.running = true;
      this.notificationId = notification.notificationId;
      this.slotType = notification.slotType;
      this.contentType = notification.contentType;
      this.startedAt = Date.now();
      this.refreshes = 0;
      this.detail = this.notificationsAllowed
        ? 'continuous task active'
        : 'continuous task active without notification permission; the system will cancel it';
      await this.refresh();
      this.stopTimer();
      this.refreshTimer = setInterval((): void => {
        this.refresh();
      }, REFRESH_INTERVAL_MS);
      hilog.info(DOMAIN, TAG, 'continuous task started (notification %{public}d, slot %{public}d, content %{public}d)',
        this.notificationId, this.slotType, this.contentType);
      await this.cancelStrayLiveViews();
    } catch (error) {
      const businessError = error as BusinessError;
      this.detail = describeFailure(businessError);
      hilog.warn(DOMAIN, TAG, 'start failed: %{public}s', this.detail);
    }
    return this.status();
  }

  async stop(): Promise<KeeperStatus> {
    this.stopTimer();
    if (!this.running) {
      return this.status();
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.context);
      this.running = false;
      this.notificationId = -1;
      this.detail = 'stopped';
    } catch (error) {
      const businessError = error as BusinessError;
      this.detail = describeFailure(businessError);
    }
    return this.status();
  }

  private async buildReturnAgent(): Promise<WantAgent> {
    const info: wantAgent.WantAgentInfo = {
      wants: [
        {
          bundleName: this.context.abilityInfo.bundleName,
          abilityName: this.context.abilityInfo.name,
        },
      ],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 0,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
    };
    return await wantAgent.getWantAgent(info);
  }

  /**
   * Updates the system-created live view in place. The elapsed time is part of
   * the text so every refresh is a real change. The template carries what is
   * shown; the live view's own title and text are ignored but must not be empty.
   */
  private async refresh(): Promise<void> {
    if (!this.running || this.notificationId < 0) {
      return;
    }
    if (this.contentType !== notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW) {
      return;
    }
    const minutes: number = Math.floor((Date.now() - this.startedAt) / 60000);
    const text: string = this.text.length > 0 ? `${this.text} · ${minutes} min` : `${minutes} min`;
    const request: notificationManager.NotificationRequest = {
      id: this.notificationId,
      notificationSlotType: this.slotType,
      content: {
        notificationContentType: this.contentType,
        systemLiveView: {
          typeCode: DATA_TRANSFER_TYPE_CODE,
          title: this.title,
          text: text,
        },
      },
      template: {
        name: DOWNLOAD_TEMPLATE,
        data: { 'title': this.title, 'fileName': text, 'progressValue': CONNECTED_PROGRESS },
      },
    };
    try {
      await notificationManager.publish(request);
      this.refreshes += 1;
      this.lastRefreshError = '';
    } catch (error) {
      const businessError = error as BusinessError;
      this.lastRefreshError = `${businessError.code}: ${businessError.message}`;
      hilog.warn(DOMAIN, TAG, 'live view refresh failed (code %{public}d: %{public}s)', businessError.code,
        businessError.message);
    }
  }

  /**
   * Removes live views this app published that are not the task's own: the
   * refreshes earlier builds posted as separate notifications, which outlive
   * reinstalls. The app's alerts are basic text and never match.
   */
  private async cancelStrayLiveViews(): Promise<void> {
    try {
      const active: notificationManager.NotificationRequest[] = await notificationManager.getActiveNotifications();
      for (const request of active) {
        const stray: boolean =
          request.content.notificationContentType ===
            notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW &&
            request.id !== this.notificationId;
        if (stray && request.id !== undefined) {
          await notificationManager.cancel(request.id);
        }
      }
    } catch (error) {
      const businessError = error as BusinessError;
      hilog.warn(DOMAIN, TAG, 'could not clear stray live views (code %{public}d)', businessError.code);
    }
  }

  private bindListeners(): void {
    if (this.listenersBound) {
      return;
    }
    this.listenersBound = true;
    try {
      backgroundTaskManager.on('continuousTaskCancel', (info: backgroundTaskManager.ContinuousTaskCancelInfo) => {
        this.running = false;
        this.notificationId = -1;
        this.stopTimer();
        this.lose(`continuous task cancelled (reason ${info.reason})`);
      });
      backgroundTaskManager.on('continuousTaskSuspend', (info: backgroundTaskManager.ContinuousTaskSuspendInfo) => {
        this.lose(`continuous task suspended (reason ${info.suspendReason})`);
      });
    } catch (error) {
      const businessError = error as BusinessError;
      hilog.warn(DOMAIN, TAG, 'could not subscribe to task lifecycle (code %{public}d)', businessError.code);
    }
  }

  private lose(reason: string): void {
    this.lastLoss = `${new Date().toISOString()} ${reason}`;
    this.detail = reason;
    hilog.warn(DOMAIN, TAG, '%{public}s', reason);
    this.lossListener?.(reason);
  }

  private stopTimer(): void {
    if (this.refreshTimer !== -1) {
      clearInterval(this.refreshTimer);
      this.refreshTimer = -1;
    }
  }
}

function describeFailure(error: BusinessError): string {
  const code: number = error.code;
  if (code === 201) {
    return 'missing ohos.permission.KEEP_BACKGROUND_RUNNING';
  }
  if (code === 9800005) {
    return 'the system does not allow this continuous task mode for this app on this device';
  }
  if (code === 9800006) {
    return 'the system could not post the notification the continuous task needs';
  }
  if (code === 9800004) {
    return 'the background task service rejected the request';
  }
  return `code ${code}: ${error.message}`;
}
