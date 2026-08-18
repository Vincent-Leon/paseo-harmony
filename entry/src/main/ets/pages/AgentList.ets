/*
 * The agents inside one workspace.
 *
 * Rows lead with whether the agent needs a person: an agent waiting on a
 * permission is stopped dead until someone answers, and that is the reason to
 * pick up the phone in the first place.
 */

import { router } from '@kit.ArkUI';
import { appState } from '../core/app/AppState';
import { Agent, AgentStatus } from '../core/model/Agent';

interface AgentListParams {
  workspaceId: string;
  workspaceTitle: string;
}

@Entry
@Component
struct AgentList {
  @State agents: Agent[] = [];
  @State loading: boolean = false;
  @State workspaceTitle: string = '';
  private workspaceId: string = '';

  private listener: () => void = (): void => {
    this.agents = appState.agentsForWorkspace(this.workspaceId);
    this.loading = appState.agentsLoading;
  };

  aboutToAppear(): void {
    const params = router.getParams() as AgentListParams;
    this.workspaceId = params?.workspaceId ?? '';
    this.workspaceTitle = params?.workspaceTitle ?? 'Workspace';
    appState.onChange(this.listener);
    this.listener();
  }

  aboutToDisappear(): void {
    appState.offChange(this.listener);
  }

  private statusColour(status: string): string {
    if (status === AgentStatus.Running) {
      return '#1E8E3E';
    }
    if (status === AgentStatus.Error) {
      return '#D93025';
    }
    if (status === AgentStatus.Closed) {
      return '#A0A0A0';
    }
    return '#7A7A7A';
  }

  build() {
    Column() {
      Row({ space: 12 }) {
        Text('‹')
          .fontSize(24)
          .fontColor('#0A66C2')
          .onClick((): void => {
            router.back();
          });
        Column({ space: 1 }) {
          Text(this.workspaceTitle)
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis });
          Text(`${this.agents.length} agents`)
            .fontSize(11)
            .fontColor('#7A7A7A');
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1);

        Text('↻')
          .fontSize(18)
          .fontColor('#0A66C2')
          .onClick((): void => {
            this.listener();
          });
      }
      .width('100%')
      .padding({ left: 16, right: 20, top: 14, bottom: 10 });

      if (this.agents.length === 0) {
        Column() {
          Text(this.loading ? 'Loading agents…' : 'No active agents in this workspace')
            .fontSize(14)
            .fontColor('#7A7A7A');
        }
        .layoutWeight(1)
        .width('100%')
        .justifyContent(FlexAlign.Center);
      } else {
        List({ space: 8 }) {
          ForEach(
            this.agents,
            (agent: Agent) => {
              ListItem() {
                this.AgentRow(agent);
              }
            },
            (agent: Agent) => agent.id,
          );
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: 16, right: 16 })
        .scrollBar(BarState.Off);
      }
    }
    .width('100%')
    .height('100%');
  }

  @Builder
  AgentRow(agent: Agent) {
    Column({ space: 4 }) {
      Row({ space: 8 }) {
        Text('●')
          .fontSize(9)
          .fontColor(this.statusColour(agent.status));
        Text(agent.title)
          .fontSize(15)
          .fontWeight(agent.isBlocked() ? FontWeight.Medium : FontWeight.Normal)
          .layoutWeight(1)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
      }
      .width('100%');

      Row({ space: 8 }) {
        Text(`${agent.provider} · ${agent.model}`)
          .fontSize(11)
          .fontColor('#7A7A7A')
          .layoutWeight(1)
          .maxLines(1);
        Text(agent.status)
          .fontSize(11)
          .fontColor(this.statusColour(agent.status));
      }
      .width('100%');

      if (agent.pendingPermissionCount > 0) {
        Text(`⚠ waiting for permission (${agent.pendingPermissionCount})`)
          .fontSize(12)
          .fontColor('#B26A00')
          .width('100%');
      } else if (agent.requiresAttention) {
        Text(`⚠ needs attention${agent.attentionReason !== null ? `: ${agent.attentionReason}` : ''}`)
          .fontSize(12)
          .fontColor('#B26A00')
          .width('100%')
          .maxLines(1);
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(14)
    .backgroundColor(agent.isBlocked() ? '#FFF6E5' : '#F7F7F7')
    .borderRadius(10)
    .onClick((): void => {
      router.pushUrl({
        url: 'pages/AgentSession',
        params: { agentId: agent.id, agentTitle: agent.title },
      });
    });
  }
}
