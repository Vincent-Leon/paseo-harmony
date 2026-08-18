/*
 * The one connection the whole app shares.
 *
 * Every screen reads from here rather than owning a socket: the daemon keys a
 * session by clientId and a second connection would be a second session, so a
 * per-screen connection would fan the same agent stream out twice and double the
 * traffic on a link that is paying for it.
 *
 * Screens subscribe with onChange and re-read; ArkUI's observable decorators do
 * not reach across pages, and a callback keeps the ownership obvious.
 */

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { parseConnectionOffer } from '../transport/ConnectionOffer';
import { DaemonConnection, generateClientId, ServerInfo } from '../transport/DaemonConnection';
import { RelayEndpoint } from '../transport/RelayEndpoint';
import { PairingStore } from '../storage/PairingStore';
import { Agent, AgentPage, AgentUpdate, parseAgentPage, parseAgentUpdate } from '../model/Agent';
import { parseWorkspacePage, sortWorkspaces, Workspace, WorkspacePage } from '../model/Workspace';
import {
  applyTimelinePage,
  ChangeKind,
  parseTimelinePage,
  prependTimelinePage,
  Timeline,
  TimelineChange,
  TimelinePage,
} from '../model/Timeline';
import {
  parsePermissionFromSnapshot,
  parsePermissionRequest,
  parseResolvedPermissionId,
  PermissionRequest,
} from '../model/Permission';
import { clearForAgent, notifyAttention, notifyPermission } from '../notify/LocalNotifications';
import { util } from '@kit.ArkTS';
import {
  BackgroundSessionResult,
  setBackgroundLostHandler,
  startBackgroundSession,
  stopBackgroundSession,
} from '../background/BackgroundSession';

const LOG_DOMAIN: number = 0x0001;
const LOG_TAG: string = 'PaseoApp';
const APP_VERSION: string = '0.1.0';

export enum ConnectionPhase {
  Unpaired = 'unpaired',
  Disconnected = 'disconnected',
  Connecting = 'connecting',
  Connected = 'connected',
  Failed = 'failed',
}

export type StateListener = () => void;

class AppStateImpl {
  private listeners: StateListener[] = [];
  private store: PairingStore | null = null;
  private connection: DaemonConnection | null = null;
  /** Held so background events can post notifications without a live page. */
  private abilityContext: common.UIAbilityContext | null = null;
  /** True between a successful connect and a user-initiated disconnect. */
  private wantsConnection: boolean = false;

  phase: ConnectionPhase = ConnectionPhase.Unpaired;
  lastError: string = '';
  clientId: string = '';
  offerUrl: string = '';
  serverInfo: ServerInfo | null = null;
  workspaces: Workspace[] = [];
  workspacesLoading: boolean = false;
  /**
   * Every active agent on the host, by id.
   *
   * One subscribing fetch per connection feeds this; screens derive their own
   * view from it. Re-fetching per screen would reset the daemon's bootstrap
   * dedupe state, because a subscribing request replaces the single slot.
   */
  private agentsById: Map<string, Agent> = new Map<string, Agent>();
  agentsLoading: boolean = false;

  /** The session currently on screen. One at a time in this milestone. */
  openAgentId: string = '';
  timeline: Timeline = new Timeline();
  timelineLoading: boolean = false;
  loadingOlder: boolean = false;
  sending: boolean = false;
  /**
   * Fine-grained timeline updates.
   *
   * The general onChange is a "something moved" signal; a lazily rendered list
   * needs to know which row, or it rebuilds everything on every token.
   */
  onTimelineChange: ((change: TimelineChange) => void) | null = null;
  /** Keyed `agentId|requestId`; three sources feed it, so dedup matters. */
  private permissionsByKey: Map<string, PermissionRequest> = new Map<string, PermissionRequest>();
  backgroundDetail: string = '';

  onChange(listener: StateListener): void {
    this.listeners.push(listener);
  }

  offChange(listener: StateListener): void {
    this.listeners = this.listeners.filter((item: StateListener) => item !== listener);
  }

  private notify(): void {
    for (const listener of this.listeners) {
      listener();
    }
  }

  /** Loads persisted pairing state. Safe to call more than once. */
  async initialise(context: common.Context): Promise<void> {
    if (this.clientId.length > 0) {
      return;
    }
    try {
      const store: PairingStore = await PairingStore.open(context);
      this.store = store;
      this.clientId = await store.clientId();
      this.offerUrl = await store.offerUrl();
    } catch (error) {
      // An in-memory id keeps this launch usable; an empty one is rejected by
      // the daemon's schema and surfaces as an indistinguishable relay close.
      this.clientId = generateClientId();
      this.lastError = `storage unavailable: ${describe(error)}`;
      hilog.warn(LOG_DOMAIN, LOG_TAG, '%{public}s', this.lastError);
    }
    this.phase = this.offerUrl.length > 0 ? ConnectionPhase.Disconnected : ConnectionPhase.Unpaired;
    this.notify();
  }

  async setOffer(offerUrl: string): Promise<void> {
    this.offerUrl = offerUrl;
    this.phase = offerUrl.length > 0 ? ConnectionPhase.Disconnected : ConnectionPhase.Unpaired;
    this.notify();
    try {
      await this.store?.setOfferUrl(offerUrl);
    } catch (error) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'could not persist the offer: %{public}s', describe(error));
    }
  }

  isConnected(): boolean {
    return this.phase === ConnectionPhase.Connected && this.connection !== null;
  }

  requireConnection(): DaemonConnection {
    const connection: DaemonConnection | null = this.connection;
    if (connection === null) {
      throw new Error('Not connected');
    }
    return connection;
  }

  async connect(context: common.UIAbilityContext): Promise<void> {
    if (this.phase === ConnectionPhase.Connecting || this.connection !== null) {
      return;
    }
    if (this.offerUrl.length === 0) {
      this.phase = ConnectionPhase.Unpaired;
      this.notify();
      return;
    }

    this.abilityContext = context;
    this.phase = ConnectionPhase.Connecting;
    this.lastError = '';
    this.notify();

    try {
      const endpoint: RelayEndpoint = RelayEndpoint.fromOffer(parseConnectionOffer(this.offerUrl));
      const connection: DaemonConnection = new DaemonConnection(endpoint, this.clientId, APP_VERSION);
      this.connection = connection;

      connection.onclose = (code: number, reason: string): void => {
        hilog.info(LOG_DOMAIN, LOG_TAG, 'connection closed %{public}d: %{public}s', code, reason);
        this.connection = null;
        this.serverInfo = null;
        this.phase = ConnectionPhase.Disconnected;
        this.notify();
      };
      connection.onerror = (error: Error): void => {
        hilog.warn(LOG_DOMAIN, LOG_TAG, 'connection error: %{public}s', error.message);
      };
      connection.onlivenesslost = (error: Error): void => {
        this.lastError = error.message;
        this.notify();
      };

      connection.rpc.onunsolicited = (messageType: string, messageJson: string): void => {
        this.handleUnsolicited(messageType, messageJson);
      };

      const info: ServerInfo = await connection.connect();
      this.serverInfo = info;
      this.phase = ConnectionPhase.Connected;
      this.wantsConnection = true;
      this.notify();

      setBackgroundLostHandler((reason: string): void => {
        this.backgroundDetail = reason;
        this.notify();
      });
      const background: BackgroundSessionResult = await startBackgroundSession(
        context,
        (): string => this.backgroundStatusLine(),
      );
      this.backgroundDetail = background.detail;
      this.notify();

      // Both directories subscribe once per connection; screens read the cache.
      await this.refreshWorkspaces();
      await this.loadAgents();
    } catch (error) {
      this.connection = null;
      this.serverInfo = null;
      this.lastError = describe(error);
      this.phase = ConnectionPhase.Failed;
      this.notify();
    }
  }

  /** Reconnects after a resume, unless the user asked to be disconnected. */
  async reconnectIfWanted(context: common.UIAbilityContext): Promise<void> {
    if (!this.wantsConnection || this.isConnected() || this.phase === ConnectionPhase.Connecting) {
      return;
    }
    await this.connect(context);
  }

  async disconnect(context: common.UIAbilityContext): Promise<void> {
    this.wantsConnection = false;
    const connection: DaemonConnection | null = this.connection;
    this.connection = null;
    this.serverInfo = null;
    this.workspaces = [];
    this.agentsById.clear();
    this.phase = ConnectionPhase.Disconnected;
    this.notify();

    const background: BackgroundSessionResult = await stopBackgroundSession(context);
    this.backgroundDetail = background.detail;
    if (connection !== null) {
      await connection.disconnect();
    }
    this.notify();
  }

  agentById(agentId: string): Agent | undefined {
    return this.agentsById.get(agentId);
  }

  /** What the persistent notification should say right now. */
  private backgroundStatusLine(): string {
    if (this.phase !== ConnectionPhase.Connected) {
      return 'Disconnected';
    }
    const blocked: number = this.permissionsByKey.size;
    if (blocked > 0) {
      return `${blocked} waiting for permission`;
    }
    const host: string = this.serverInfo?.hostname ?? this.serverInfo?.serverId ?? '';
    return host.length > 0 ? `Connected to ${host}` : 'Connected';
  }

  /**
   * Stops the running turn.
   *
   * `requestId` is not optional in practice: without one the daemon cancels
   * silently and swallows any failure, so a Stop button would give no feedback
   * whether it worked.
   */
  async cancelAgent(agentId: string): Promise<void> {
    if (!this.isConnected()) {
      return;
    }
    try {
      await this.requireConnection().rpc.request(
        'cancel_agent_request',
        `{"agentId":${JSON.stringify(agentId)}}`,
      );
    } catch (error) {
      this.lastError = describe(error);
      this.notify();
    }
  }

  /** The agents placed in one workspace, most recently updated first. */
  agentsForWorkspace(workspaceId: string): Agent[] {
    const matching: Agent[] = [];
    for (const agent of this.agentsById.values()) {
      if (agent.workspaceId === workspaceId) {
        matching.push(agent);
      }
    }
    matching.sort((a: Agent, b: Agent): number => b.updatedAt.localeCompare(a.updatedAt));
    return matching;
  }

  agentCount(): number {
    return this.agentsById.size;
  }

  /**
   * Subscribing fetch for the whole agent directory.
   *
   * `subscribe` is what makes the daemon send `agent_update` at all. Without it
   * the first page arrives and then nothing ever changes: status stays
   * `running` forever, pending permissions never clear, and the screen looks
   * correct while being frozen — the worst failure mode available here.
   */
  async loadAgents(): Promise<void> {
    if (!this.isConnected()) {
      return;
    }
    this.agentsLoading = true;
    this.notify();
    try {
      const response: string = await this.requireConnection().rpc.request(
        'fetch_agents_request',
        '{"scope":"active","sort":[{"key":"updated_at","direction":"desc"}],"page":{"limit":200},"subscribe":{}}',
      );
      const page: AgentPage = parseAgentPage(response);
      const next: Map<string, Agent> = new Map<string, Agent>();
      for (const agent of page.agents) {
        next.set(agent.id, agent);
        this.absorbSnapshotPermissions(agent);
      }
      this.agentsById = next;
    } catch (error) {
      this.lastError = describe(error);
    } finally {
      this.agentsLoading = false;
      this.notify();
    }
  }

  /**
   * Takes the pending requests carried by a snapshot into the live map.
   *
   * Also drops anything the snapshot no longer lists: that is how a request
   * answered on another device disappears from this one.
   */
  private absorbSnapshotPermissions(agent: Agent): void {
    const seen: Set<string> = new Set<string>();
    for (const requestJson of agent.pendingPermissionsJson) {
      const permission: PermissionRequest | null = parsePermissionFromSnapshot(agent.id, requestJson);
      if (permission === null) {
        continue;
      }
      seen.add(permission.key());
      if (!this.permissionsByKey.has(permission.key())) {
        this.permissionsByKey.set(permission.key(), permission);
        this.raisePermissionNotice(permission);
      }
    }
    for (const key of Array.from(this.permissionsByKey.keys())) {
      const owner: PermissionRequest | undefined = this.permissionsByKey.get(key);
      if (owner !== undefined && owner.agentId === agent.id && !seen.has(key)) {
        this.permissionsByKey.delete(key);
        clearForAgent(agent.id);
      }
    }
  }

  permissionsForAgent(agentId: string): PermissionRequest[] {
    const matching: PermissionRequest[] = [];
    for (const permission of this.permissionsByKey.values()) {
      if (permission.agentId === agentId) {
        matching.push(permission);
      }
    }
    return matching;
  }

  /**
   * Opens a session.
   *
   * The subscription must be acknowledged before the fetch: rows produced
   * between the two would otherwise be lost, and there is no replay on
   * subscribe. Because this client advertises `selective_agent_timeline`, no
   * stream arrives at all until this is sent — skipping it looks exactly like a
   * broken daemon.
   */
  async openAgent(agentId: string): Promise<void> {
    if (!this.isConnected()) {
      return;
    }
    this.openAgentId = agentId;
    this.timeline = new Timeline();
    this.timelineLoading = true;
    clearForAgent(agentId);
    this.notify();

    try {
      const connection: DaemonConnection = this.requireConnection();
      await connection.rpc.request(
        'agent.timeline.set_subscription.request',
        `{"agentIds":[${JSON.stringify(agentId)}]}`,
      );
      const response: string = await connection.rpc.request(
        'fetch_agent_timeline_request',
        `{"agentId":${JSON.stringify(agentId)},"direction":"tail","limit":40,"projection":"projected"}`,
      );
      const page: TimelinePage = parseTimelinePage(response);
      applyTimelinePage(this.timeline, page);
      this.onTimelineChange?.(new TimelineChange(ChangeKind.Reload, -1));
    } catch (error) {
      this.lastError = describe(error);
    } finally {
      this.timelineLoading = false;
      this.notify();
    }
  }

  /**
   * Loads the page before what is held.
   *
   * The tail fetch brings 40 rows; anything earlier only arrives if asked for.
   * Cursors are exclusive, so this asks for what sits before the oldest row.
   */
  async loadOlderTimeline(): Promise<void> {
    if (
      this.loadingOlder ||
      this.timelineLoading ||
      !this.timeline.hasOlder ||
      this.timeline.startSeq < 0 ||
      this.openAgentId.length === 0 ||
      !this.isConnected()
    ) {
      return;
    }
    this.loadingOlder = true;
    this.notify();
    try {
      const response: string = await this.requireConnection().rpc.request(
        'fetch_agent_timeline_request',
        `{"agentId":${JSON.stringify(this.openAgentId)},"direction":"before",` +
          `"cursor":{"epoch":${JSON.stringify(this.timeline.epoch)},"seq":${this.timeline.startSeq}},` +
          `"limit":40,"projection":"projected"}`,
      );
      const page: TimelinePage = parseTimelinePage(response);
      if (prependTimelinePage(this.timeline, page)) {
        this.onTimelineChange?.(new TimelineChange(ChangeKind.Reload, -1));
      }
    } catch (error) {
      this.lastError = describe(error);
    } finally {
      this.loadingOlder = false;
      this.notify();
    }
  }

  /** Releases the timeline subscription; the directories stay subscribed. */
  async closeAgent(): Promise<void> {
    this.openAgentId = '';
    this.timeline = new Timeline();
    this.onTimelineChange?.(new TimelineChange(ChangeKind.Reload, -1));
    this.notify();
    if (!this.isConnected()) {
      return;
    }
    try {
      await this.requireConnection().rpc.request('agent.timeline.set_subscription.request', '{"agentIds":[]}');
    } catch (error) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'could not release the timeline: %{public}s', describe(error));
    }
  }

  /**
   * Sends a prompt.
   *
   * `messageId` is our client message id and is not optional in practice:
   * without it the daemon never records the submitted prompt, so the canonical
   * echo carries nothing to reconcile against and the local row can never be
   * retired.
   */
  async sendPrompt(text: string): Promise<boolean> {
    const trimmed: string = text.trim();
    if (trimmed.length === 0 || this.openAgentId.length === 0 || !this.isConnected()) {
      this.lastError = 'Not connected — message not sent';
      this.notify();
      return false;
    }
    const clientMessageId: string = util.generateRandomUUID(false);
    this.timeline.addPendingUser(trimmed, clientMessageId);
    this.onTimelineChange?.(new TimelineChange(ChangeKind.Append, this.timeline.rows.length - 1));
    this.sending = true;
    this.notify();

    try {
      await this.requireConnection().rpc.request(
        'send_agent_message_request',
        `{"agentId":${JSON.stringify(this.openAgentId)},"text":${JSON.stringify(trimmed)},` +
          `"messageId":${JSON.stringify(clientMessageId)}}`,
      );
      return true;
    } catch (error) {
      this.lastError = describe(error);
      return false;
    } finally {
      this.sending = false;
      this.notify();
    }
  }

  /**
   * Answers a permission request.
   *
   * There is no direct reply — resolution arrives as `agent_permission_resolved`
   * and as an agent snapshot without the request. The card is cleared locally
   * straight away so it cannot be answered twice.
   */
  async respondToPermission(permission: PermissionRequest, actionId: string, allow: boolean): Promise<void> {
    this.permissionsByKey.delete(permission.key());
    this.notify();
    if (!this.isConnected()) {
      return;
    }

    const response: string = allow
      ? `{"behavior":"allow","selectedActionId":${JSON.stringify(actionId)}}`
      : `{"behavior":"deny","selectedActionId":${JSON.stringify(actionId)},"message":"Denied from HarmonyOS"}`;
    try {
      this.requireConnection().send(
        `{"type":"session","message":{"type":"agent_permission_response",` +
          `"agentId":${JSON.stringify(permission.agentId)},` +
          `"requestId":${JSON.stringify(permission.id)},"response":${response}}}`,
      );
    } catch (error) {
      this.lastError = describe(error);
      this.notify();
    }
  }

  /** Routes messages nobody is waiting for: the subscription deltas. */
  private handleUnsolicited(messageType: string, messageJson: string): void {
    if (messageType === 'agent_stream') {
      this.handleAgentStream(messageJson);
      return;
    }

    if (messageType === 'agent_permission_request') {
      const permission: PermissionRequest | null = parsePermissionRequest(messageJson);
      if (permission !== null) {
        this.permissionsByKey.set(permission.key(), permission);
        this.raisePermissionNotice(permission);
        this.notify();
      }
      return;
    }

    if (messageType === 'agent_attention_required') {
      this.handleAttention(messageJson);
      return;
    }

    if (messageType === 'agent_permission_resolved') {
      const resolvedId: string = parseResolvedPermissionId(messageJson);
      if (resolvedId.length > 0) {
        for (const key of Array.from(this.permissionsByKey.keys())) {
          if (key.endsWith(`|${resolvedId}`)) {
            const owner: PermissionRequest | undefined = this.permissionsByKey.get(key);
            this.permissionsByKey.delete(key);
            // Answered somewhere else: the notification here is now a lie.
            if (owner !== undefined) {
              clearForAgent(owner.agentId);
            }
          }
        }
        this.notify();
      }
      return;
    }

    if (messageType === 'agent_update') {
      const update: AgentUpdate | null = parseAgentUpdate(messageJson);
      if (update === null) {
        return;
      }
      if (update.kind === 'remove') {
        this.agentsById.delete(update.agentId);
      } else if (update.agent !== null) {
        this.agentsById.set(update.agent.id, update.agent);
        this.absorbSnapshotPermissions(update.agent);
      }
      this.notify();
      return;
    }

    if (messageType === 'workspace_update') {
      // A workspace delta is cheap to re-derive and rare; re-paging keeps one
      // code path rather than two ways to build the same list.
      this.refreshWorkspaces();
    }
  }

  streamEventCount: number = 0;

  /** Applies one `agent_stream` event to the open session. */
  private handleAgentStream(messageJson: string): void {
    this.streamEventCount += 1;
    let payload: StreamPayloadJson;
    try {
      const message: StreamMessageJson = JSON.parse(messageJson) as StreamMessageJson;
      payload = message.payload ?? {};
    } catch {
      return;
    }
    if (payload.agentId !== this.openAgentId || payload.event === undefined) {
      return;
    }

    const event: StreamEventJson = payload.event;
    if (event.type === 'timeline' && event.item !== undefined) {
      const seq: number = payload.seq ?? -1;

      // Duplicates are dropped, but a jump is NOT treated as a gap to repair.
      // Under the projected view several canonical sequence numbers collapse
      // into one entry, so consecutive events legitimately skip numbers;
      // demanding endSeq + 1 rejects nearly every live event, and refetching on
      // each rejection never catches up with a stream that keeps moving.
      if (seq >= 0 && seq <= this.timeline.endSeq) {
        return;
      }
      const change: TimelineChange = this.timeline.applyItemJson(JSON.stringify(event.item), seq);
      if (change.kind !== ChangeKind.None) {
        if (seq > this.timeline.endSeq) {
          this.timeline.endSeq = seq;
        }
        this.onTimelineChange?.(change);
        this.notify();
      }
      return;
    }

    if (event.type === 'permission_requested') {
      const permission: PermissionRequest | null = parsePermissionRequest(
        `{"payload":{"agentId":${JSON.stringify(payload.agentId ?? '')},"request":${JSON.stringify(event.request ?? {})}}}`,
      );
      if (permission !== null) {
        this.permissionsByKey.set(permission.key(), permission);
        this.raisePermissionNotice(permission);
        this.notify();
      }
    }
  }

  /**
   * Posts a local notification unless the agent is already on screen.
   *
   * Notifying about something the user is looking at is noise, and the card is
   * already visible in that case.
   */
  private raisePermissionNotice(permission: PermissionRequest): void {
    const context: common.UIAbilityContext | null = this.abilityContext;
    if (context === null || permission.agentId === this.openAgentId) {
      return;
    }
    const agent: Agent | undefined = this.agentsById.get(permission.agentId);
    notifyPermission(context, permission.agentId, agent?.title ?? '', permission.title);
  }

  /**
   * `agent_attention_required` arrives for every agent regardless of timeline
   * subscription, and carries the daemon's own notification copy — which is the
   * same text the other clients show, so the wording stays consistent.
   */
  private handleAttention(messageJson: string): void {
    const context: common.UIAbilityContext | null = this.abilityContext;
    if (context === null) {
      return;
    }
    let payload: AttentionPayloadJson;
    try {
      const message: AttentionMessageJson = JSON.parse(messageJson) as AttentionMessageJson;
      payload = message.payload ?? {};
    } catch {
      return;
    }
    const agentId: string = payload.agentId ?? '';
    if (agentId.length === 0 || agentId === this.openAgentId) {
      return;
    }
    // `shouldNotify` is the daemon's advice about PUSH, computed from client
    // presence. A local notification is a different question — the app is right
    // here and the user is not looking at this agent — and honouring the flag
    // made every finished/error notification dead code.
    const agent: Agent | undefined = this.agentsById.get(agentId);
    const title: string = payload.notification?.title ?? agent?.title ?? '';
    notifyAttention(context, agentId, title, payload.reason ?? '');
  }

  async refreshWorkspaces(): Promise<void> {
    if (!this.isConnected()) {
      return;
    }
    this.workspacesLoading = true;
    this.notify();
    try {
      const response: string = await this.requireConnection().rpc.request(
        'fetch_workspaces_request',
        '{"page":{"limit":200},"subscribe":{}}',
      );
      const page: WorkspacePage = parseWorkspacePage(response);
      this.workspaces = sortWorkspaces(page.workspaces);
    } catch (error) {
      this.lastError = describe(error);
    } finally {
      this.workspacesLoading = false;
      this.notify();
    }
  }
}

interface AttentionNotificationJson {
  title?: string;
  body?: string;
}

interface AttentionPayloadJson {
  agentId?: string;
  reason?: string;
  shouldNotify?: boolean;
  notification?: AttentionNotificationJson;
}

interface AttentionMessageJson {
  payload?: AttentionPayloadJson;
}

interface StreamEventJson {
  type?: string;
  /** Kept as opaque objects: they are re-serialised for the module that owns them. */
  item?: Object;
  request?: Object;
}

interface StreamPayloadJson {
  agentId?: string;
  event?: StreamEventJson;
  seq?: number;
}

interface StreamMessageJson {
  payload?: StreamPayloadJson;
}

function describe(error: Object): string {
  return error instanceof Error ? error.message : String(error);
}

/** Single instance for the process. */
export const appState: AppStateImpl = new AppStateImpl();
