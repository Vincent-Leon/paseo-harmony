/*
 * The device capabilities the web app reaches through the shell: runtime
 * permissions for getUserMedia, the file pickers behind <input type="file">,
 * QR scanning, the clipboard, haptics and opening links outside the app.
 *
 * Only clipboard writes go through here. Reading needs READ_PASTEBOARD, which a
 * normal profile cannot hold; pasting into a text field uses the system edit
 * menu and needs no permission at all.
 */

import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { vibrator } from '@kit.SensorServiceKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoDevice';

/** The most the system photo picker accepts in one go. */
const MAX_PICK: number = 50;

const MICROPHONE: Permissions = 'ohos.permission.MICROPHONE';

async function ensurePermission(context: common.UIAbilityContext, permission: Permissions): Promise<boolean> {
  const manager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
  try {
    const status: abilityAccessCtrl.GrantStatus =
      manager.checkAccessTokenSync(context.applicationInfo.accessTokenId, permission);
    if (status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
      return true;
    }
    const result = await manager.requestPermissionsFromUser(context, [permission]);
    return result.authResults.length > 0 && result.authResults[0] === 0;
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.warn(DOMAIN, TAG, 'permission %{public}s failed (code %{public}d)', permission, businessError.code);
    return false;
  }
}

/**
 * Answers a page's getUserMedia permission prompt.
 *
 * Only the bundled app's own origin is ever granted anything, and only the
 * microphone. The system permission is asked for the first time it is needed,
 * so dictation works on first use instead of failing silently.
 */
export async function answerWebPermission(context: common.UIAbilityContext, request: PermissionRequest,
  appOrigin: string): Promise<void> {
  const origin: string = request.getOrigin();
  if (!origin.startsWith(appOrigin)) {
    hilog.warn(DOMAIN, TAG, 'denied web permission for foreign origin %{public}s', origin);
    request.deny();
    return;
  }
  const granted: string[] = [];
  for (const resource of request.getAccessibleResource()) {
    // The app never asks for the camera through the page; pairing scans go
    // through Scan Kit, which needs no permission at all.
    if (resource === ProtectedResourceType.AUDIO_CAPTURE && await ensurePermission(context, MICROPHONE)) {
      granted.push(resource);
    }
  }
  if (granted.length > 0) {
    request.grant(granted);
  } else {
    request.deny();
  }
}

function acceptsOnlyMedia(acceptTypes: string[]): boolean {
  const meaningful: string[] = acceptTypes.filter((type: string): boolean => type.trim().length > 0);
  if (meaningful.length === 0) {
    return false;
  }
  return meaningful.every((type: string): boolean => {
    const lower: string = type.trim().toLowerCase();
    return lower.startsWith('image/') || lower.startsWith('video/') ||
      ['.png', '.jpg', '.jpeg', '.gif', '.webp', '.heic', '.heif', '.bmp'].indexOf(lower) >= 0;
  });
}

function acceptsVideo(acceptTypes: string[]): boolean {
  return acceptTypes.some((type: string): boolean => type.trim().toLowerCase().startsWith('video/'));
}

/**
 * Backs <input type="file">. Image-only inputs get the photo picker, which is
 * what a person expects when attaching a screenshot; everything else gets the
 * document picker. A cancelled pick still answers, with an empty list, or the
 * input never fires again.
 */
export async function pickFiles(context: common.UIAbilityContext, selector: FileSelectorParam,
  result: FileSelectorResult): Promise<void> {
  const multiple: boolean = selector.getMode() === FileSelectorMode.FileOpenMultipleMode;
  const acceptTypes: string[] = selector.getAcceptType();
  try {
    if (acceptsOnlyMedia(acceptTypes)) {
      const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
      options.MIMEType = acceptsVideo(acceptTypes)
        ? photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE
        : photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      options.maxSelectNumber = multiple ? MAX_PICK : 1;
      const photoPicker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
      const selection: photoAccessHelper.PhotoSelectResult = await photoPicker.select(options);
      result.handleFileList(selection.photoUris);
      return;
    }
    const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
    options.maxSelectNumber = multiple ? MAX_PICK : 1;
    const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
    const uris: string[] = await documentPicker.select(options);
    result.handleFileList(uris);
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.warn(DOMAIN, TAG, 'file pick failed (code %{public}d: %{public}s)', businessError.code,
      businessError.message);
    result.handleFileList([]);
  }
}

/** Returns the scanned text, or null when the person backs out. */
export async function scanQrCode(context: common.UIAbilityContext): Promise<string | null> {
  const options: scanBarcode.ScanOptions = {
    scanTypes: [scanCore.ScanType.QR_CODE],
    enableMultiMode: false,
    enableAlbum: true,
  };
  try {
    const scanned: scanBarcode.ScanResult = await scanBarcode.startScanForResult(context, options);
    return scanned.originalValue;
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.info(DOMAIN, TAG, 'scan ended without a result (code %{public}d)', businessError.code);
    return null;
  }
}

export async function writeClipboard(text: string): Promise<void> {
  const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
  await pasteboard.getSystemPasteboard().setData(data);
}

/** A light tick, the closest match to the native app's selection feedback. */
export async function hapticTick(): Promise<void> {
  try {
    await vibrator.startVibration({ type: 'time', duration: 12 }, { id: 0, usage: 'touch' });
  } catch (error) {
    // Haptics off, or no vibrator: nothing to do.
  }
}

const EXTERNAL_SCHEMES: string[] = ['http:', 'https:', 'mailto:', 'tel:', 'sms:'];

export function isExternalUrl(url: string): boolean {
  const lower: string = url.toLowerCase();
  return EXTERNAL_SCHEMES.some((scheme: string): boolean => lower.startsWith(scheme));
}

/** Hands a link to whichever app owns it, normally the browser. */
export async function openExternal(context: common.UIAbilityContext, url: string): Promise<void> {
  if (!isExternalUrl(url)) {
    throw new Error(`refusing to open ${url.substring(0, 16)}`);
  }
  try {
    await context.openLink(url, { appLinkingOnly: false });
  } catch (error) {
    const businessError = error as BusinessError;
    hilog.info(DOMAIN, TAG, 'openLink failed (code %{public}d), falling back to viewData', businessError.code);
    await context.startAbility({
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url,
    });
  }
}
