/*
 * One legal document, over the consent page or the web app. Back returns to it.
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { LegalDocument, LegalLine, LegalLineKind, LegalPageParams, readLegalDocument } from '../shell/Legal';
import { ShellHost } from '../shell/ShellHost';

@Entry
@Component
struct Legal {
  private host: ShellHost = ShellHost.get();
  @State lines: LegalLine[] = [];
  @State canRevoke: boolean = false;

  aboutToAppear(): void {
    const params: LegalPageParams = this.getUIContext().getRouter().getParams() as LegalPageParams;
    const document: LegalDocument = params.document;
    this.canRevoke = document === 'privacy' && this.host.consent.isRevocable() && !this.host.consent.isNeeded();
    try {
      this.lines = readLegalDocument(this.host.getContext(), document);
    } catch (error) {
      hilog.error(0x0001, 'PaseoShell', 'legal document missing');
    }
  }

  private askRevoke(): void {
    this.getUIContext().showAlertDialog({
      title: $r('app.string.revoke_title'),
      message: $r('app.string.revoke_message'),
      primaryButton: { value: $r('app.string.cancel'), action: (): void => {} },
      secondaryButton: {
        value: $r('app.string.revoke_confirm'),
        action: (): void => {
          this.host.consent.revoke().then((): void => {
            this.host.getContext().terminateSelf();
          });
        },
      },
    });
  }

  private sizeOf(kind: LegalLineKind): number {
    if (kind === LegalLineKind.Title) {
      return 24;
    }
    return kind === LegalLineKind.Heading ? 18 : 15;
  }

  build() {
    Column() {
      Row() {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(24).fontColor([$r('sys.color.font_primary')])
        }
        .width(40)
        .height(40)
        .backgroundColor($r('sys.color.comp_background_tertiary'))
        .accessibilityText($r('app.string.back'))
        .onClick((): void => {
          this.getUIContext().getRouter().back();
        })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })

      Scroll() {
        Column({ space: 12 }) {
          ForEach(this.lines, (line: LegalLine) => {
            Text(line.text)
              .fontSize(this.sizeOf(line.kind))
              .fontWeight(line.kind === LegalLineKind.Body ? FontWeight.Regular : FontWeight.Bold)
              .lineHeight(line.kind === LegalLineKind.Title ? 34 : 24)
              .margin({ top: line.kind === LegalLineKind.Heading ? 8 : 0 })
              .fontColor($r('sys.color.font_primary'))
              .copyOption(CopyOptions.LocalDevice)
              .width('100%')
          }, (line: LegalLine, index: number) => `${index}`)
          if (this.canRevoke) {
            Button($r('app.string.revoke_action'))
              .fontColor($r('sys.color.warning'))
              .backgroundColor($r('sys.color.comp_background_tertiary'))
              .margin({ top: 12 })
              .onClick((): void => this.askRevoke())
          }
        }
        .constraintSize({ maxWidth: 720 })
        .padding({ left: 24, right: 24, bottom: 32 })
      }
      .align(Alignment.Top)
      .layoutWeight(1)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_primary'))
  }
}
