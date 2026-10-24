/*
 * The Push Kit token, which the page registers with every daemon that holds
 * Push Kit credentials. Push is the only path to a person whose app is not
 * running: the daemon sends through Huawei, and the system shows the alert.
 *
 * Nothing in the Push Kit declarations carries an @permission tag, so a failure
 * is never "permission denied". 1000900010 is the one worth spelling out: it has
 * four unrelated causes, and the obvious one, no AGC project, is only the first.
 *
 * A tap on a pushed notification opens the app with the message's clickAction
 * data as want parameters. The daemon puts the alert's data under the same
 * parameter local notifications use, so EntryAbility routes both alike.
 */

import { pushService } from '@kit.PushKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'PaseoPush';

export class PushTokenResult {
  token: string | null;
  detail: string;

  constructor(token: string | null, detail: string) {
    this.token = token;
    this.detail = detail;
  }
}

function explain(error: BusinessError): string {
  const code: number = error.code;
  if (code === 1000900010) {
    return `${code}: illegal application identity. The AGC app record is not a HarmonyOS app, Push Kit is ` +
      'not enabled for it, the signing profile was not generated again after enabling Push Kit, or the ' +
      'client_id metadata in module.json5 does not match the app';
  }
  if (code === 1000900012) {
    return `${code}: push rights not activated. Enable Push Kit under Grow in AppGallery Connect`;
  }
  if (code === 1000900013) {
    return `${code}: the device is outside the project's data processing location`;
  }
  if (code === 1000900014) {
    return `${code}: this device cannot issue a push token`;
  }
  if (code === 1000900001 || code === 1000900008 || code === 1000900009 || code === 1000900011) {
    return `${code}: internal, network or service error; retry`;
  }
  return `${code}: ${error.message}`;
}

/**
 * Asked on every launch rather than cached: the tokenUpdate event is documented
 * for wearables and does not fire on phones, so asking again is how a rotated
 * token is noticed.
 */
export async function fetchPushToken(): Promise<PushTokenResult> {
  try {
    const token: string = await pushService.getToken();
    if (token.length === 0) {
      return new PushTokenResult(null, 'Push Kit returned an empty token');
    }
    return new PushTokenResult(token, 'token issued');
  } catch (error) {
    const detail: string = explain(error as BusinessError);
    hilog.warn(DOMAIN, TAG, 'no push token: %{public}s', detail);
    return new PushTokenResult(null, detail);
  }
}
