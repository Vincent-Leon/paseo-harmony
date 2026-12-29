/*
 * The first launch of a store build: what Paseo handles, the two documents, and the choice.
 * The web app loads only after "agree" (Consent.ets).
 */

import { ShellHost } from '../shell/ShellHost';

@Entry
@Component
struct Welcome {
  private host: ShellHost = ShellHost.get();
  @State saving: boolean = false;

  private agree(): void {
    this.saving = true;
    this.host.consent.accept().then((): void => {
      this.getUIContext().getRouter().replaceUrl({ url: 'pages/Shell' });
    });
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 16 }) {
          Image($r('app.media.app_icon')).width(72).height(72).borderRadius(16).margin({ top: 48 })
          Text($r('app.string.welcome_title'))
            .fontSize(24).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary'))
          Text($r('app.string.welcome_intro'))
            .fontSize(15).lineHeight(24).fontColor($r('sys.color.font_primary')).width('100%')
          Text($r('app.string.welcome_data'))
            .fontSize(15).lineHeight(24).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary'))
            .width('100%')
          Text() {
            Span($r('app.string.welcome_read'))
            Span($r('app.string.privacy_policy'))
              .fontColor($r('sys.color.brand'))
              .onClick((): void => this.host.openLegal('privacy'))
            Span($r('app.string.welcome_and'))
            Span($r('app.string.terms_of_use'))
              .fontColor($r('sys.color.brand'))
              .onClick((): void => this.host.openLegal('terms'))
            Span($r('app.string.welcome_end'))
          }
          .fontSize(15).lineHeight(24).fontColor($r('sys.color.font_primary')).width('100%')
        }
        .constraintSize({ maxWidth: 560 })
        .padding({ left: 24, right: 24, bottom: 16 })
      }
      .align(Alignment.Top)
      .layoutWeight(1)
      .width('100%')

      Column({ space: 8 }) {
        Button($r('app.string.agree'))
          .width('100%').height(44).enabled(!this.saving)
          .onClick((): void => this.agree())
        Button($r('app.string.disagree'))
          .width('100%').height(44)
          .fontColor($r('sys.color.font_primary'))
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .onClick((): void => {
            this.host.getContext().terminateSelf();
          })
      }
      .constraintSize({ maxWidth: 560 })
      .padding({ left: 24, right: 24, top: 8, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_primary'))
  }
}
