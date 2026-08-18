/*
 * Renders parsed markdown with ArkUI text primitives.
 *
 * Text with child Spans is the mechanism: Span carries fontWeight, fontStyle,
 * fontFamily and textBackgroundStyle, which covers bold, italic, inline code and
 * links without a WebView. Block structure is ordinary layout — a code block is
 * a scrollable monospace Text, a table is a Column of Rows.
 *
 * Parsing happens on assignment rather than in build(): build() runs on every
 * frame that touches this component, and a streaming assistant message would
 * otherwise be re-parsed continuously while it grows.
 */

import { BlockKind, InlineSpan, MarkdownBlock, parseMarkdown } from '../core/markdown/Markdown';

const CODE_BACKGROUND: string = '#F0F0F2';
const CODE_FONT: string = 'HarmonyMono, monospace';
const LINK_COLOUR: string = '#0A66C2';

@Component
export struct MarkdownView {
  @Prop @Watch('onTextChanged') text: string = '';
  @Prop baseFontSize: number = 14;
  @Prop baseColour: string = '#1A1A1A';
  @State private blocks: MarkdownBlock[] = [];

  aboutToAppear(): void {
    this.blocks = parseMarkdown(this.text);
  }

  onTextChanged(): void {
    this.blocks = parseMarkdown(this.text);
  }

  private headingSize(level: number): number {
    if (level <= 1) {
      return this.baseFontSize + 6;
    }
    if (level === 2) {
      return this.baseFontSize + 3;
    }
    if (level === 3) {
      return this.baseFontSize + 1;
    }
    return this.baseFontSize;
  }

  build() {
    Column({ space: 10 }) {
      ForEach(
        this.blocks,
        (block: MarkdownBlock, index?: number) => {
          this.Block(block, index ?? 0);
        },
        (block: MarkdownBlock, index?: number) => `${index}:${block.kind}`,
      );
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%');
  }

  @Builder
  Block(block: MarkdownBlock, index: number) {
    if (block.kind === BlockKind.Heading) {
      Text() {
        this.Spans(block.spans, this.headingSize(block.level), true);
      }
      .copyOption(CopyOptions.LocalDevice)
      .width('100%')
      .margin({ top: index === 0 ? 0 : 4 });
    } else if (block.kind === BlockKind.Code) {
      Scroll() {
        Text(block.text)
          .fontSize(this.baseFontSize - 2)
          .fontFamily(CODE_FONT)
          .fontColor('#2A2A2A')
          .copyOption(CopyOptions.LocalDevice);
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .align(Alignment.TopStart)
      .width('100%')
      .padding(10)
      .backgroundColor(CODE_BACKGROUND)
      .borderRadius(6);
    } else if (block.kind === BlockKind.Bullet || block.kind === BlockKind.Ordered) {
      Column({ space: 4 }) {
        ForEach(
          block.items,
          (item: InlineSpan[], itemIndex?: number) => {
            Row({ space: 7 }) {
              Text(block.kind === BlockKind.Ordered ? `${(itemIndex ?? 0) + 1}.` : '•')
                .fontSize(this.baseFontSize)
                .fontColor('#8A8A8A')
                .width(block.kind === BlockKind.Ordered ? 22 : 12);
              Text() {
                this.Spans(item, this.baseFontSize, false);
              }
              .layoutWeight(1);
            }
            .alignItems(VerticalAlign.Top)
            .width('100%');
          },
          (item: InlineSpan[], itemIndex?: number) => `${itemIndex}`,
        );
      }
      .width('100%');
    } else if (block.kind === BlockKind.Table) {
      Scroll() {
        Column() {
          ForEach(
            block.rows,
            (row: string[], rowIndex?: number) => {
              Row() {
                ForEach(
                  row,
                  (cell: string, cellIndex?: number) => {
                    Text(cell)
                      .fontSize(this.baseFontSize - 2)
                      .fontWeight((rowIndex ?? 0) === 0 ? FontWeight.Medium : FontWeight.Normal)
                      .fontColor(this.baseColour)
                      .padding({ left: 9, right: 9, top: 6, bottom: 6 })
                      .constraintSize({ minWidth: 64 });
                  },
                  (cell: string, cellIndex?: number) => `${cellIndex}`,
                );
              }
              .backgroundColor((rowIndex ?? 0) === 0 ? '#EFEFF1' : '#FFFFFF');
            },
            (row: string[], rowIndex?: number) => `${rowIndex}`,
          );
        }
        .border({ width: 1, color: '#E4E4E6' })
        .borderRadius(6);
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .align(Alignment.TopStart)
      .width('100%');
    } else if (block.kind === BlockKind.Quote) {
      Row({ space: 9 }) {
        Divider()
          .vertical(true)
          .strokeWidth(3)
          .color('#D0D0D4');
        Text() {
          this.Spans(block.spans, this.baseFontSize, false);
        }
        .layoutWeight(1);
      }
      .width('100%');
    } else if (block.kind === BlockKind.Divider) {
      Divider().strokeWidth(1).color('#E4E4E6').width('100%');
    } else {
      Text() {
        this.Spans(block.spans, this.baseFontSize, false);
      }
      .copyOption(CopyOptions.LocalDevice)
      .width('100%');
    }
  }

  /** Inline runs. Styling is additive, so bold code and linked bold both work. */
  @Builder
  Spans(spans: InlineSpan[], size: number, heading: boolean) {
    ForEach(
      spans,
      (span: InlineSpan, index?: number) => {
        // Inline code ignores bold/italic: a synthesised bold monospace face
        // renders badly and upstream makes the same call.
        Span(span.text)
          .fontSize(span.code ? size - 1 : size)
          .fontColor(span.link.length > 0 ? LINK_COLOUR : this.baseColour)
          .fontWeight(heading || (span.bold && !span.code) ? FontWeight.Medium : FontWeight.Normal)
          .fontStyle(span.italic && !span.code ? FontStyle.Italic : FontStyle.Normal)
          .fontFamily(span.code ? CODE_FONT : undefined)
          .decoration({
            type: span.link.length > 0 ? TextDecorationType.Underline : TextDecorationType.None,
            color: LINK_COLOUR,
          })
          .textBackgroundStyle(
            span.code ? { color: CODE_BACKGROUND, radius: 3 } : { color: Color.Transparent },
          );
      },
      (span: InlineSpan, index?: number) => `${index}:${span.text.length}`,
    );
  }
}
