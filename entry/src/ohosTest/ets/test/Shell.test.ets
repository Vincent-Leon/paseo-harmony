/*
 * The shell's URL handling, which decides what the web view may load from the
 * bundle and what leaves the app. Both fail quietly: a wrong mapping serves a
 * blank page, a wrong origin check hands app URLs to the browser.
 */

import { describe, expect, it } from '@ohos/hypium';
import { isExternalUrl } from '../../../main/ets/shell/DeviceServices';
import { APP_ORIGIN, bundlePathFor, isAppUrl } from '../../../main/ets/shell/WebBundle';

export default function shellTest(): void {
  describe('WebBundleTest', () => {
    it('serves the index for the bare origin', 0, () => {
      expect(bundlePathFor(APP_ORIGIN)).assertEqual('index.html');
      expect(bundlePathFor(`${APP_ORIGIN}/`)).assertEqual('index.html');
      expect(bundlePathFor(`${APP_ORIGIN}/?x=1#y`)).assertEqual('index.html');
    });

    it('maps assets and client routes under the bundle root', 0, () => {
      expect(bundlePathFor(`${APP_ORIGIN}/_expo/static/js/web/index-abc.js`))
        .assertEqual('_expo/static/js/web/index-abc.js');
      expect(bundlePathFor(`${APP_ORIGIN}/h/srv%20one/agent/a1?tab=1`)).assertEqual('h/srv one/agent/a1');
    });

    it('refuses paths that climb out of the bundle', 0, () => {
      expect(bundlePathFor(`${APP_ORIGIN}/../etc/passwd`)).assertEqual('');
      expect(bundlePathFor(`${APP_ORIGIN}/assets/%2e%2e/%2e%2e/x`)).assertEqual('');
      expect(bundlePathFor(`${APP_ORIGIN}/%E0%A4%A`)).assertEqual('');
    });

    it('claims its own origin and nothing that only looks like it', 0, () => {
      expect(isAppUrl(`${APP_ORIGIN}/settings`)).assertTrue();
      expect(isAppUrl(APP_ORIGIN)).assertTrue();
      expect(isAppUrl(`${APP_ORIGIN}0/`)).assertFalse();
      expect(isAppUrl('http://localhost/')).assertFalse();
      expect(isAppUrl('https://app.paseo.sh/')).assertFalse();
    });

    it('sends only web and contact links outside the app', 0, () => {
      expect(isExternalUrl('https://paseo.sh')).assertTrue();
      expect(isExternalUrl('mailto:hi@example.com')).assertTrue();
      expect(isExternalUrl('javascript:alert(1)')).assertFalse();
      expect(isExternalUrl('blob:http://localhost:6767/x')).assertFalse();
    });
  });
}
