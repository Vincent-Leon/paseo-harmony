/*
 * Downloads the page starts: files from the explorer, which the web app saves
 * through an <a download> on a blob: URL or the daemon's download endpoint.
 *
 * A web view has nowhere to put them on its own. Each one lands in the app's
 * cache first, then the system save dialog lets the person choose where it
 * goes, the way a browser asks "Save as". The cached copy is removed either way.
 */

import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoDownload';

function safeFileName(name: string): string {
  const trimmed: string = name.replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_').trim();
  return trimmed.length > 0 ? trimmed : 'download';
}

function removeQuietly(path: string): void {
  try {
    fs.unlinkSync(path);
  } catch (error) {
    // Already gone.
  }
}

async function offerToSave(context: common.UIAbilityContext, sourcePath: string, name: string): Promise<void> {
  try {
    const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
    options.newFileNames = [name];
    const saver: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
    const targets: string[] = await saver.save(options);
    if (targets.length === 0) {
      return;
    }
    const source: fs.File = fs.openSync(sourcePath, fs.OpenMode.READ_ONLY);
    const target: fs.File = fs.openSync(targets[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.copyFileSync(source.fd, target.fd);
    } finally {
      fs.closeSync(source);
      fs.closeSync(target);
    }
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.warn(DOMAIN, TAG, 'save failed (code %{public}d: %{public}s)', businessError.code, businessError.message);
  } finally {
    removeQuietly(sourcePath);
  }
}

/** Must be called once the controller is attached to its Web component. */
export function attachDownloads(controller: webview.WebviewController, context: common.UIAbilityContext): void {
  const directory: string = `${context.cacheDir}/downloads`;
  const delegate: webview.WebDownloadDelegate = new webview.WebDownloadDelegate();
  const names: Map<string, string> = new Map<string, string>();

  delegate.onBeforeDownload((item: webview.WebDownloadItem) => {
    const name: string = safeFileName(item.getSuggestedFileName());
    try {
      if (!fs.accessSync(directory)) {
        fs.mkdirSync(directory, true);
      }
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'could not create the download directory');
    }
    names.set(item.getGuid(), name);
    item.start(`${directory}/${Date.now()}-${name}`);
  });
  delegate.onDownloadFinish((item: webview.WebDownloadItem) => {
    const name: string = names.get(item.getGuid()) ?? safeFileName(item.getSuggestedFileName());
    names.delete(item.getGuid());
    offerToSave(context, item.getFullPath(), name);
  });
  delegate.onDownloadFailed((item: webview.WebDownloadItem) => {
    names.delete(item.getGuid());
    hilog.warn(DOMAIN, TAG, 'download failed (%{public}d)', item.getLastErrorCode());
    removeQuietly(item.getFullPath());
  });

  try {
    controller.setDownloadDelegate(delegate);
  } catch (error) {
    hilog.warn(DOMAIN, TAG, 'could not install the download delegate');
  }
}
