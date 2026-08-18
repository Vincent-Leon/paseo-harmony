/*
 * The M0 checks, kept out of the product surface.
 *
 * These answered "does the crypto interoperate" and "does the transport work"
 * on real hardware. They stay reachable because a connection that fails in the
 * field is much easier to diagnose with a throughput number and a byte-for-byte
 * vector check than with a spinner.
 */

import { common } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import { notificationManager } from '@kit.NotificationKit';
import { notifyPermission } from '../core/notify/LocalNotifications';
import { runCryptoSelfTest, SelfTestResult } from '../core/crypto/SelfTest';
import { appState } from '../core/app/AppState';

@Entry
@Component
struct Diagnostics {
  @State results: SelfTestResult[] = [];
  @State summary: string = 'Not run yet';
  @State running: boolean = false;
  @State notifyResult: string = '';

  private async runSelfTest(): Promise<void> {
    if (this.running) {
      return;
    }
    this.running = true;
    this.summary = 'Running…';
    // Yield so the disabled button composites before the thread blocks.
    await new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, 0);
    });

    const started: number = Date.now();
    const results: SelfTestResult[] = runCryptoSelfTest();
    const failed: number = results.filter((item: SelfTestResult) => !item.passed).length;
    this.results = results;
    this.summary = failed === 0
      ? `PASS  ${results.length} checks in ${Date.now() - started} ms`
      : `FAIL  ${failed} of ${results.length} checks`;
    this.running = false;
  }

  /**
   * Exercises the notification path end to end.
   *
   * Worth a button of its own: a notification that never appears could be a
   * missing permission, a rejected slot, or a WantAgent failure, and only the
   * first of those is visible anywhere else in the app.
   */
  private async testNotification(): Promise<void> {
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const enabled: boolean = notificationManager.isNotificationEnabledSync();
      if (!enabled) {
        await notificationManager.requestEnableNotification(context);
      }
      await notifyPermission(context, 'diagnostic-agent', 'Test agent', 'Permission notification test');
      this.notifyResult = `posted (permission was ${enabled ? 'already granted' : 'just granted'})`;
    } catch (error) {
      this.notifyResult = `failed: ${error instanceof Error ? error.message : String(error)}`;
    }
  }

  build() {
    Column() {
      Row({ space: 12 }) {
        Text('‹ Back')
          .fontSize(16)
          .fontColor('#0A66C2')
          .onClick((): void => {
            router.back();
          });
        Text('Diagnostics')
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1);
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 16, bottom: 12 });

      Scroll() {
        Column({ space: 12 }) {
          Text(`client id: ${appState.clientId}`)
            .fontSize(11)
            .fontColor('#7A7A7A')
            .width('100%');
          Text(`background: ${appState.backgroundDetail || '(inactive)'}`)
            .fontSize(11)
            .fontColor('#7A7A7A')
            .width('100%');

          Button(this.running ? 'Running…' : 'Run E2EE self-check')
            .width('100%')
            .enabled(!this.running)
            .onClick((): void => {
              this.runSelfTest();
            });

          Button('Send a test notification')
            .width('100%')
            .backgroundColor('#8A8A8A')
            .onClick((): void => {
              this.testNotification();
            });

          if (this.notifyResult.length > 0) {
            Text(`notification: ${this.notifyResult}`)
              .fontSize(12)
              .fontColor(this.notifyResult.startsWith('failed') ? '#D93025' : '#1E8E3E')
              .width('100%');
          }

          Text(this.summary)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.summary.startsWith('FAIL') ? '#D93025' : '#1E8E3E')
            .width('100%');

          ForEach(
            this.results,
            (item: SelfTestResult) => {
              Column({ space: 2 }) {
                Row({ space: 8 }) {
                  Text(item.passed ? '✓' : '✗')
                    .fontSize(14)
                    .fontColor(item.passed ? '#1E8E3E' : '#D93025');
                  Text(item.name).fontSize(14).layoutWeight(1);
                  Text(`${item.durationMs} ms`).fontSize(12).fontColor('#7A7A7A');
                }
                .width('100%');
                Text(item.detail).fontSize(12).fontColor('#7A7A7A').width('100%');
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
              .padding(10)
              .backgroundColor('#F5F5F5')
              .borderRadius(8);
            },
            (item: SelfTestResult) => item.name,
          );
        }
        .width('100%')
        .padding({ left: 20, right: 20, bottom: 24 });
      }
      .layoutWeight(1)
      .width('100%');
    }
    .width('100%')
    .height('100%');
  }
}
