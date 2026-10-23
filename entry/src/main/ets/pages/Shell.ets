/*
 * The only page: a full-window web view running the bundled Paseo web app.
 *
 * Layout stays inside the safe area, so the status bar and the navigation
 * indicator never cover the app; ShellHost paints the bars to match the
 * page's theme. Keyboard avoidance resizes the page itself, which is what the
 * app's composer expects from a mobile browser.
 */

import { ConfigurationConstant } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import BuildProfile from 'BuildProfile';
import { BRIDGE_ASYNC_METHODS, BRIDGE_OBJECT_NAME, BRIDGE_SYNC_METHODS } from '../shell/Bridge';
import { answerWebPermission, isExternalUrl, openExternal, pickFiles } from '../shell/DeviceServices';
import { ShellHost } from '../shell/ShellHost';
import { attachDownloads } from '../shell/WebDownloads';
import { APP_ENTRY_URL, APP_ORIGIN, isAppUrl } from '../shell/WebBundle';

const DOMAIN: number = 0x0001;

@Entry
@Component
struct Shell {
  private controller: webview.WebviewController = new webview.WebviewController();
  private host: ShellHost = ShellHost.get();
  @State bundleMissing: boolean = false;
  // What shows before the page paints; the web app's own pre-render colours.
  @State webBackground: string = '#FFFFFF';

  aboutToAppear(): void {
    const colorMode = this.host.getContext().config.colorMode;
    this.webBackground = colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ? '#181B1A' : '#FFFFFF';
    if (BuildProfile.DEBUG) {
      // chrome://inspect over `hdc fport tcp:9222 localabstract:webview_devtools_remote_<pid>`.
      webview.WebviewController.setWebDebuggingAccess(true);
    }
    this.host.attachController(this.controller);
    this.bundleMissing = !this.host.bundle.isPresent();
  }

  onBackPress(): boolean {
    this.host.back();
    return true;
  }

  build() {
    Stack() {
      if (this.bundleMissing) {
        Text('This build has no web bundle. Run scripts/sync-web.sh, then build again.')
          .fontSize(16)
          .padding(24)
          .textAlign(TextAlign.Center)
      } else {
        Web({ src: APP_ENTRY_URL, controller: this.controller })
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .databaseAccess(true)
          .fileAccess(false)
          .imageAccess(true)
          .onlineImageAccess(true)
          .darkMode(WebDarkMode.Auto)
          .forceDarkAccess(false)
          .keyboardAvoidMode(WebKeyboardAvoidMode.RESIZE_CONTENT)
          .overScrollMode(OverScrollMode.NEVER)
          // An app, not a document: the native app does not pinch-zoom either.
          .zoomAccess(false)
          .backgroundColor(this.webBackground)
          // window.open and target=_blank then navigate this view, where
          // onLoadIntercept hands them to the browser instead.
          .multiWindowAccess(false)
          .javaScriptProxy({
            object: this.host.proxy,
            name: BRIDGE_OBJECT_NAME,
            methodList: BRIDGE_SYNC_METHODS,
            asyncMethodList: BRIDGE_ASYNC_METHODS,
            controller: this.controller,
          })
          .onControllerAttached(() => {
            try {
              const agent: string = this.controller.getUserAgent();
              this.controller.setCustomUserAgent(`${agent} PaseoHarmony/${BuildProfile.VERSION_NAME}`);
            } catch (error) {
              hilog.warn(DOMAIN, 'PaseoShell', 'could not extend the user agent');
            }
            attachDownloads(this.controller, this.host.getContext());
          })
          .onInterceptRequest((event: OnInterceptRequestEvent) => {
            return this.host.bundle.intercept(event.request);
          })
          .onLoadIntercept((event: OnLoadInterceptEvent) => {
            const url: string = event.data.getRequestUrl();
            if (isAppUrl(url) || !event.data.isMainFrame()) {
              return false;
            }
            if (isExternalUrl(url)) {
              openExternal(this.host.getContext(), url).catch((): void => {
                hilog.warn(DOMAIN, 'PaseoShell', 'could not open an external link');
              });
              return true;
            }
            return false;
          })
          .onPageBegin(() => {
            this.host.bridge.pageReset();
          })
          .onPermissionRequest((event: OnPermissionRequestEvent) => {
            answerWebPermission(this.host.getContext(), event.request, APP_ORIGIN);
          })
          .onShowFileSelector((event: OnShowFileSelectorEvent) => {
            pickFiles(this.host.getContext(), event.fileSelector, event.result);
            return true;
          })
          .onConsole((event: OnConsoleEvent) => {
            const level: MessageLevel = event.message.getMessageLevel();
            const text: string = event.message.getMessage();
            if (level === MessageLevel.Error) {
              hilog.error(DOMAIN, 'PaseoWeb', '%{public}s', text);
            } else if (level === MessageLevel.Warn) {
              hilog.warn(DOMAIN, 'PaseoWeb', '%{public}s', text);
            } else if (BuildProfile.DEBUG) {
              hilog.info(DOMAIN, 'PaseoWeb', '%{public}s', text);
            }
            return false;
          })
          .onRenderExited(() => {
            this.host.renderExited();
          })
          .width('100%')
          .height('100%')
      }
    }
    .width('100%')
    .height('100%')
  }
}
