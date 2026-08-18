/*
 * Home: the workspaces on the connected host.
 *
 * A workspace is a directory the daemon watches. Everything else in the product
 * hangs off this list, so it is the first screen and the one that has to work
 * before any other is worth building.
 *
 * The screen owns no connection of its own — it reads appState and re-reads on
 * change. Pairing and connecting live here too, because a client with no host is
 * an empty list with no explanation otherwise.
 */

import { common } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import { appState, ConnectionPhase } from '../core/app/AppState';
import { Workspace } from '../core/model/Workspace';
import { FOREGROUND_TICK_KEY, PENDING_AGENT_KEY, PENDING_OFFER_KEY } from '../entryability/EntryAbility';

@Entry
@Component
struct Index {
  @State phase: string = ConnectionPhase.Unpaired;
  @State workspaces: Workspace[] = [];
  @State loading: boolean = false;
  @State hostLabel: string = '';
  @State errorText: string = '';
  @State offerDraft: string = '';
  @State showPairing: boolean = false;

  /** Resumes are the one moment a client can reliably repair its connection. */
  @StorageProp(FOREGROUND_TICK_KEY) @Watch('onForegroundTick') foregroundTick: number = 0;

  private listener: () => void = (): void => {
    this.syncFromState();
  };

  async aboutToAppear(): Promise<void> {
    appState.onChange(this.listener);
    await appState.initialise(this.context());
    this.offerDraft = appState.offerUrl;

    // A pairing link handed to the ability wins over the stored one.
    const pending: string | undefined = AppStorage.get<string>(PENDING_OFFER_KEY);
    if (pending !== undefined && pending.length > 0) {
      AppStorage.setOrCreate(PENDING_OFFER_KEY, '');
      this.offerDraft = pending;
      await appState.setOffer(pending);
    }

    this.syncFromState();
    if (appState.phase === ConnectionPhase.Disconnected) {
      await appState.connect(this.context());
    }
    this.followPendingAgent();
  }

  aboutToDisappear(): void {
    appState.offChange(this.listener);
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private onForegroundTick(): void {
    appState.reconnectIfWanted(this.context());
    this.followPendingAgent();
  }

  /** Opens the agent a notification tap asked for, once we can name it. */
  private followPendingAgent(): void {
    const agentId: string | undefined = AppStorage.get<string>(PENDING_AGENT_KEY);
    if (agentId === undefined || agentId.length === 0) {
      return;
    }
    AppStorage.setOrCreate(PENDING_AGENT_KEY, '');
    const agent = appState.agentById(agentId);
    router.pushUrl({
      url: 'pages/AgentSession',
      params: { agentId: agentId, agentTitle: agent?.title ?? 'Agent' },
    });
  }

  private syncFromState(): void {
    this.phase = appState.phase;
    this.workspaces = appState.workspaces;
    this.loading = appState.workspacesLoading;
    this.errorText = appState.lastError;
    const info = appState.serverInfo;
    this.hostLabel = info === null ? '' : (info.hostname ?? info.serverId);
    this.showPairing = appState.phase === ConnectionPhase.Unpaired;
  }

  private statusLine(): string {
    if (this.phase === ConnectionPhase.Connected) {
      return this.hostLabel;
    }
    if (this.phase === ConnectionPhase.Connecting) {
      return 'Connecting…';
    }
    if (this.phase === ConnectionPhase.Failed) {
      return 'Not connected';
    }
    if (this.phase === ConnectionPhase.Unpaired) {
      return 'No host paired';
    }
    return 'Disconnected';
  }

  private statusColour(): string {
    if (this.phase === ConnectionPhase.Connected) {
      return '#1E8E3E';
    }
    if (this.phase === ConnectionPhase.Failed) {
      return '#D93025';
    }
    return '#7A7A7A';
  }

  build() {
    Column() {
      this.Header();

      if (this.showPairing) {
        this.PairingPanel();
      } else if (this.workspaces.length === 0) {
        this.EmptyState();
      } else {
        List({ space: 8 }) {
          ForEach(
            this.workspaces,
            (workspace: Workspace) => {
              ListItem() {
                this.WorkspaceRow(workspace);
              }
            },
            (workspace: Workspace) => workspace.id,
          );
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: 16, right: 16 })
        .scrollBar(BarState.Off);
      }

      if (this.errorText.length > 0) {
        Text(this.errorText)
          .fontSize(11)
          .fontColor('#D93025')
          .width('100%')
          .padding({ left: 20, right: 20, bottom: 8 })
          .maxLines(2);
      }
    }
    .width('100%')
    .height('100%');
  }

  @Builder
  Header() {
    Column({ space: 2 }) {
      Row({ space: 8 }) {
        Text('Paseo')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .layoutWeight(1);

        if (this.phase === ConnectionPhase.Connected) {
          Text('↻')
            .fontSize(20)
            .fontColor('#0A66C2')
            .onClick((): void => {
              appState.refreshWorkspaces();
            });
        }
        Text('⚙')
          .fontSize(18)
          .fontColor('#7A7A7A')
          .onClick((): void => {
            router.pushUrl({ url: 'pages/Diagnostics' });
          });
      }
      .width('100%');

      Row({ space: 6 }) {
        Text('●')
          .fontSize(10)
          .fontColor(this.statusColour());
        Text(this.statusLine())
          .fontSize(12)
          .fontColor('#7A7A7A')
          .layoutWeight(1);
        if (this.phase === ConnectionPhase.Disconnected || this.phase === ConnectionPhase.Failed) {
          Text('Connect')
            .fontSize(12)
            .fontColor('#0A66C2')
            .onClick((): void => {
              appState.connect(this.context());
            });
        }
      }
      .width('100%');
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding({ left: 20, right: 20, top: 16, bottom: 12 });
  }

  @Builder
  WorkspaceRow(workspace: Workspace) {
    Column({ space: 3 }) {
      Row({ space: 8 }) {
        Text(workspace.title)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
        if (workspace.pinned) {
          Text('📌').fontSize(11);
        }
      }
      .width('100%');

      Row({ space: 6 }) {
        Text(workspace.projectName)
          .fontSize(12)
          .fontColor('#7A7A7A')
          .maxLines(1);
        if (workspace.relativeDirectory().length > 0) {
          Text(workspace.relativeDirectory())
            .fontSize(12)
            .fontColor('#A0A0A0')
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis });
        }
      }
      .width('100%');
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(14)
    .backgroundColor('#F7F7F7')
    .borderRadius(10)
    .onClick((): void => {
      router.pushUrl({
        url: 'pages/AgentList',
        params: { workspaceId: workspace.id, workspaceTitle: workspace.title },
      });
    });
  }

  @Builder
  EmptyState() {
    Column({ space: 10 }) {
      Text(this.loading ? 'Loading workspaces…' : 'No workspaces')
        .fontSize(15)
        .fontColor('#7A7A7A');
      if (!this.loading && this.phase === ConnectionPhase.Connected) {
        Text('This host has no workspaces yet.')
          .fontSize(12)
          .fontColor('#A0A0A0');
      }
    }
    .layoutWeight(1)
    .width('100%')
    .justifyContent(FlexAlign.Center);
  }

  @Builder
  PairingPanel() {
    Column({ space: 12 }) {
      Text('Pair with a host')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .width('100%');
      Text('Paste the pairing link from the Paseo desktop app or CLI.')
        .fontSize(12)
        .fontColor('#7A7A7A')
        .width('100%');

      TextArea({ placeholder: '…/#offer=…', text: this.offerDraft })
        .width('100%')
        .height(96)
        .fontSize(12)
        .onChange((value: string): void => {
          this.offerDraft = value;
        });

      Button('Pair and connect')
        .width('100%')
        .enabled(this.offerDraft.length > 0)
        .onClick((): void => {
          appState.setOffer(this.offerDraft).then((): void => {
            appState.connect(this.context());
          });
        });
    }
    .layoutWeight(1)
    .width('100%')
    .padding({ left: 20, right: 20 });
  }
}
