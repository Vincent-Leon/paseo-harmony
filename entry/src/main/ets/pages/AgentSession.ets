/*
 * One agent session: what it did, and what it needs from you.
 *
 * The permission card sits above the composer rather than inline in the
 * timeline: an agent waiting on permission is stopped until someone answers,
 * and burying that in scrollback is how it stays stopped.
 */

import { KeyboardAvoidMode, router } from '@kit.ArkUI';
import { appState } from '../core/app/AppState';
import { PermissionAction, PermissionRequest } from '../core/model/Permission';
import { AgentStatus } from '../core/model/Agent';
import { ChangeKind, RowKind, TimelineChange, TimelineRow, ToolStatus } from '../core/model/Timeline';
import { TimelineDataSource } from '../components/TimelineDataSource';
import { MarkdownView } from '../components/MarkdownView';

interface SessionParams {
  agentId: string;
  agentTitle: string;
}

@Entry
@Component
struct AgentSession {
  private source: TimelineDataSource = new TimelineDataSource();
  @State rowCount: number = 0;
  @State permissions: PermissionRequest[] = [];
  @State loading: boolean = false;
  @State loadingOlder: boolean = false;
  @State agentRunning: boolean = false;
  @State sending: boolean = false;
  @State draft: string = '';
  @State agentTitle: string = '';
  @State streamCount: number = 0;
  /** Tool calls the user expanded; the summary holds the actual command. */
  @State expandedTools: Set<string> = new Set<string>();
  private agentId: string = '';
  private scroller: Scroller = new Scroller();
  /**
   * Whether to follow new content.
   *
   * Set false as soon as the user scrolls up: yanking someone back to the
   * bottom while they are reading earlier output is worse than missing a line.
   */
  private stickToBottom: boolean = true;

  private listener: () => void = (): void => {
    this.permissions = appState.permissionsForAgent(this.agentId);
    this.loading = appState.timelineLoading;
    this.loadingOlder = appState.loadingOlder;
    this.sending = appState.sending;
    this.streamCount = appState.streamEventCount;
    const agent = appState.agentById(this.agentId);
    this.agentRunning = agent?.status === AgentStatus.Running;
  };

  /** Row-level updates, so a token does not rebuild the whole list. */
  private timelineListener: (change: TimelineChange) => void = (change: TimelineChange): void => {
    const rows: TimelineRow[] = appState.timeline.rows;
    this.rowCount = rows.length;
    if (change.kind === ChangeKind.Append) {
      this.source.appended(rows, change.index);
    } else if (change.kind === ChangeKind.Update) {
      this.source.changed(rows, change.index);
    } else {
      this.source.reload(rows);
    }
    if (this.stickToBottom && change.kind !== ChangeKind.Reload) {
      this.scrollToEnd();
    }
  };

  aboutToAppear(): void {
    // The default keyboard behaviour offsets the whole page upwards, which
    // pushes the header — and with it the back button — off the top of the
    // screen, stranding the user in the session. RESIZE shrinks the page
    // instead, so the header stays put and only the timeline gets shorter.
    this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);

    const params = router.getParams() as SessionParams;
    this.agentId = params?.agentId ?? '';
    this.agentTitle = params?.agentTitle ?? 'Agent';
    appState.onChange(this.listener);
    appState.onTimelineChange = this.timelineListener;
    appState.openAgent(this.agentId);
  }

  aboutToDisappear(): void {
    appState.offChange(this.listener);
    appState.onTimelineChange = null;
    appState.closeAgent();
  }

  private send(): void {
    const text: string = this.draft;
    if (text.trim().length === 0) {
      return;
    }
    this.draft = '';
    this.stickToBottom = true;
    appState.sendPrompt(text).then((accepted: boolean): void => {
      if (!accepted) {
        // Put the text back rather than losing what someone just typed.
        this.draft = text;
      }
      this.scrollToEnd();
    });
    this.scrollToEnd();
  }

  private toggleTool(callId: string): void {
    const next: Set<string> = new Set<string>(this.expandedTools);
    if (next.has(callId)) {
      next.delete(callId);
    } else {
      next.add(callId);
    }
    this.expandedTools = next;
  }

  private scrollToEnd(): void {
    // Deferred: the rows assigned above have not been laid out yet, so scrolling
    // in the same tick lands short of the new content.
    setTimeout((): void => {
      this.scroller.scrollEdge(Edge.Bottom);
    }, 0);
  }

  build() {
    Column() {
      Row({ space: 10 }) {
        Text('‹')
          .fontSize(26)
          .fontColor('#0A66C2')
          .height(40)
          .width(40)
          .textAlign(TextAlign.Center)
          .onClick((): void => {
            router.back();
          });
        Column({ space: 1 }) {
          Text(this.agentTitle)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis });
          Text(`${this.rowCount} rows · ${this.streamCount} live events${this.loadingOlder ? ' · loading older' : ''}`)
            .fontSize(10)
            .fontColor('#A0A0A0');
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1);
        if (this.agentRunning) {
          Text('Stop')
            .fontSize(14)
            .fontColor('#D93025')
            .height(40)
            .padding({ left: 10, right: 6 })
            .onClick((): void => {
              appState.cancelAgent(this.agentId);
            });
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ left: 14, right: 14, top: 12, bottom: 8 });

      List({ space: 10, scroller: this.scroller }) {
        LazyForEach(
          this.source,
          (row: TimelineRow) => {
            ListItem() {
              this.Row(row);
            }
          },
          (row: TimelineRow) => row.key(),
        );
      }
      .layoutWeight(1)
      .width('100%')
      .padding({ left: 14, right: 14 })
      .scrollBar(BarState.Off)
      .cachedCount(3)
      // A conversation is read from the newest end. stackFromEnd puts the list
      // there on open without waiting for a layout pass to scroll after it.
      .stackFromEnd(true)
      .maintainVisibleContentPosition(true)
      .onDidScroll((): void => {
        // Following only resumes when the user returns to the bottom themselves.
        this.stickToBottom = this.scroller.isAtEnd();
      })
      .onReachStart((): void => {
        // Reaching the top asks for the page before the oldest row held.
        appState.loadOlderTimeline();
      });

      if (this.loading && this.rowCount === 0) {
        Text('Loading timeline…')
          .fontSize(13)
          .fontColor('#7A7A7A')
          .padding(12);
      } else if (this.rowCount === 0) {
        Text('No messages yet')
          .fontSize(13)
          .fontColor('#A0A0A0')
          .padding(12);
      }

      ForEach(
        this.permissions,
        (permission: PermissionRequest) => {
          this.PermissionCard(permission);
        },
        (permission: PermissionRequest) => permission.key(),
      );

      this.Composer();
    }
    .width('100%')
    .height('100%');
  }

  @Builder
  Row(row: TimelineRow) {
    if (row.kind === RowKind.User) {
      Row() {
        Text(row.text)
          .fontSize(14)
          .fontColor('#FFFFFF')
          .copyOption(CopyOptions.LocalDevice)
          .padding({ left: 12, right: 12, top: 9, bottom: 9 })
          .backgroundColor(row.pending ? '#7FB0E8' : '#0A66C2')
          .borderRadius(12)
          .constraintSize({ maxWidth: '84%' });
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
      .margin({ top: 4, bottom: 4 });
    } else if (row.kind === RowKind.Assistant) {
      // No bubble. An agent's answer is a document — often screens of prose,
      // code and tables — and wrapping that in a chat bubble wastes the width it
      // needs and reads badly. The user's own messages stay bubbled, which is
      // what actually distinguishes the two sides.
      Column() {
        MarkdownView({ text: row.text });
      }
      .width('100%')
      .padding({ left: 2, right: 2, top: 2, bottom: 2 });
    } else if (row.kind === RowKind.Reasoning) {
      Text(row.text)
        .fontSize(12)
        .fontColor('#8A8A8A')
        .fontStyle(FontStyle.Italic)
        .width('100%')
        .padding({ left: 11, right: 11 })
        .maxLines(6)
        .textOverflow({ overflow: TextOverflow.Ellipsis });
    } else if (row.kind === RowKind.Tool) {
      Column({ space: 3 }) {
        Row({ space: 6 }) {
          Text(this.toolGlyph(row.toolStatus))
            .fontSize(11)
            .fontColor(this.toolColour(row.toolStatus));
          Text(row.toolName)
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .layoutWeight(1);
        }
        .width('100%');
        if (row.toolSummary.length > 0) {
          Text(row.toolSummary)
            .fontSize(11)
            .fontColor('#5A5A5A')
            .fontFamily('monospace')
            .copyOption(CopyOptions.LocalDevice)
            .width('100%')
            .maxLines(this.expandedTools.has(row.callId) ? 40 : 3)
            .onClick((): void => {
              this.toggleTool(row.callId);
            })
            .textOverflow({ overflow: TextOverflow.Ellipsis });
        }
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .padding(10)
      .backgroundColor('#FAFAFA')
      .border({ width: 1, color: '#EAEAEA' })
      .borderRadius(8);
    } else if (row.kind === RowKind.Error) {
      Text(row.text)
        .fontSize(12)
        .fontColor('#D93025')
        .copyOption(CopyOptions.LocalDevice)
        .width('100%')
        .padding(10)
        .backgroundColor('#FDECEA')
        .borderRadius(8);
    } else {
      Text(row.text)
        .fontSize(12)
        .fontColor('#5A5A5A')
        .width('100%')
        .padding(10)
        .backgroundColor('#F7F7F7')
        .borderRadius(8);
    }
  }

  private toolGlyph(status: string): string {
    if (status === ToolStatus.Completed) {
      return '✓';
    }
    if (status === ToolStatus.Failed) {
      return '✗';
    }
    if (status === ToolStatus.Canceled) {
      return '⊘';
    }
    return '◐';
  }

  private toolColour(status: string): string {
    if (status === ToolStatus.Completed) {
      return '#1E8E3E';
    }
    if (status === ToolStatus.Failed) {
      return '#D93025';
    }
    return '#B26A00';
  }

  @Builder
  PermissionCard(permission: PermissionRequest) {
    Column({ space: 8 }) {
      Text(permission.title)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .width('100%');
      if (permission.detail.length > 0) {
        Text(permission.detail)
          .fontSize(12)
          .fontFamily('monospace')
          .fontColor('#5A5A5A')
          .copyOption(CopyOptions.LocalDevice)
          .width('100%')
          .maxLines(12)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
      }
      if (permission.needsStructuredAnswer()) {
        Text('This request needs a written answer — open it on the desktop to reply.')
          .fontSize(11)
          .fontColor('#8A6A20')
          .width('100%');
      }

      Row({ space: 10 }) {
        ForEach(
          permission.actions,
          (action: PermissionAction) => {
            Button(action.label)
              .layoutWeight(1)
              .fontSize(14)
              .backgroundColor(action.allow ? '#0A66C2' : '#EFEFEF')
              .fontColor(action.allow ? '#FFFFFF' : '#333333')
              .onClick((): void => {
                appState.respondToPermission(permission, action.id, action.allow);
              });
          },
          (action: PermissionAction) => action.id,
        );
      }
      .width('100%');
    }
    .alignItems(HorizontalAlign.Start)
    .padding(14)
    .margin({ left: 14, right: 14, bottom: 8 })
    .backgroundColor('#FFF6E5')
    .border({ width: 1, color: '#F0D9A8' })
    .borderRadius(10);
  }

  @Builder
  Composer() {
    Row({ space: 10 }) {
      TextArea({ placeholder: 'Message this agent…', text: this.draft })
        .layoutWeight(1)
        .constraintSize({ minHeight: 44, maxHeight: 132 })
        .fontSize(14)
        .onChange((value: string): void => {
          this.draft = value;
        });
      Button(this.sending ? '…' : 'Send')
        .fontSize(14)
        .enabled(!this.sending && this.draft.trim().length > 0)
        .onClick((): void => {
          this.send();
        });
    }
    .width('100%')
    .alignItems(VerticalAlign.Bottom)
    .padding({ left: 14, right: 14, top: 8, bottom: 14 });
  }
}
