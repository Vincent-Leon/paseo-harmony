import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { ShellHost } from '../shell/ShellHost';

const DOMAIN: number = 0x0001;
const TAG: string = 'Paseo';

function isDark(colorMode: ConfigurationConstant.ColorMode | undefined): boolean {
  return colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
}

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onCreate');
    // Created before the page so a notification tap that cold-starts the app is
    // queued for the page rather than lost.
    ShellHost.create(this.context).handleWant(want);
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    ShellHost.get().handleWant(want);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    const host: ShellHost = ShellHost.get();
    try {
      host.attachWindow(windowStage.getMainWindowSync());
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'main window unavailable');
    }
    host.applySystemColorMode(isDark(this.context.config.colorMode));
    windowStage.loadContent(host.consent.isNeeded() ? 'pages/Welcome' : 'pages/Shell', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
      }
    });
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    ShellHost.get().applySystemColorMode(isDark(newConfig.colorMode));
  }

  onForeground(): void {
    ShellHost.get().setForeground(true);
  }

  onBackground(): void {
    ShellHost.get().setForeground(false);
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onWindowStageDestroy');
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onDestroy');
  }
}
