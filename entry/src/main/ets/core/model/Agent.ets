/*
 * Agents — the working units inside a workspace.
 *
 * The wire snapshot carries 26 fields; a list needs a handful of them plus the
 * two that decide whether the row shouts: `requiresAttention` and
 * `pendingPermissions`. An agent waiting on a permission blocks indefinitely —
 * there is no server-side timeout — so surfacing that is the single most
 * load-bearing thing this screen does.
 */

export enum AgentStatus {
  Initializing = 'initializing',
  Idle = 'idle',
  Running = 'running',
  Error = 'error',
  Closed = 'closed',
}

interface AgentJson {
  id?: string;
  provider?: string;
  model?: string;
  cwd?: string;
  workspaceId?: string;
  status?: string;
  title?: string;
  updatedAt?: string;
  lastUserMessageAt?: string | null;
  requiresAttention?: boolean;
  attentionReason?: string | null;
  pendingPermissions?: Object[];
  currentModeId?: string;
}

interface ProjectJson {
  projectKey?: string;
  projectName?: string;
  workspaceName?: string;
}

interface AgentEntryJson {
  agent?: AgentJson;
  project?: ProjectJson;
}

interface AgentsPayloadJson {
  entries?: AgentEntryJson[];
  pageInfo?: AgentPageInfoJson;
}

interface AgentPageInfoJson {
  nextCursor?: string | null;
  hasMore?: boolean;
}

interface AgentsMessageJson {
  payload?: AgentsPayloadJson;
}

interface AgentUpdatePayloadJson {
  kind?: string;
  agent?: AgentJson;
  project?: ProjectJson;
  agentId?: string;
}

interface AgentUpdateMessageJson {
  payload?: AgentUpdatePayloadJson;
}

export class AgentUpdate {
  /** `upsert` or `remove`. */
  readonly kind: string;
  readonly agent: Agent | null;
  readonly agentId: string;

  constructor(kind: string, agent: Agent | null, agentId: string) {
    this.kind = kind;
    this.agent = agent;
    this.agentId = agentId;
  }
}

export class Agent {
  readonly id: string;
  readonly title: string;
  readonly provider: string;
  readonly model: string;
  readonly cwd: string;
  readonly workspaceId: string;
  readonly status: string;
  readonly modeId: string;
  readonly updatedAt: string;
  /** The daemon's own judgement that a human is needed. */
  readonly requiresAttention: boolean;
  readonly attentionReason: string | null;
  readonly pendingPermissionCount: number;
  /** Raw request objects, kept so they can be answered, not just counted. */
  readonly pendingPermissionsJson: string[];
  readonly projectName: string;
  readonly workspaceName: string;

  constructor(
    id: string,
    title: string,
    provider: string,
    model: string,
    cwd: string,
    workspaceId: string,
    status: string,
    modeId: string,
    updatedAt: string,
    requiresAttention: boolean,
    attentionReason: string | null,
    pendingPermissionCount: number,
    pendingPermissionsJson: string[],
    projectName: string,
    workspaceName: string,
  ) {
    this.id = id;
    this.title = title;
    this.provider = provider;
    this.model = model;
    this.cwd = cwd;
    this.workspaceId = workspaceId;
    this.status = status;
    this.modeId = modeId;
    this.updatedAt = updatedAt;
    this.requiresAttention = requiresAttention;
    this.attentionReason = attentionReason;
    this.pendingPermissionCount = pendingPermissionCount;
    this.pendingPermissionsJson = pendingPermissionsJson;
    this.projectName = projectName;
    this.workspaceName = workspaceName;
  }

  /** True when the agent cannot make progress without a person. */
  isBlocked(): boolean {
    return this.pendingPermissionCount > 0 || this.requiresAttention;
  }

  isLive(): boolean {
    return this.status === AgentStatus.Running || this.status === AgentStatus.Initializing;
  }
}

export class AgentPage {
  readonly agents: Agent[];
  readonly hasMore: boolean;
  readonly nextCursor: string | null;

  constructor(agents: Agent[], hasMore: boolean, nextCursor: string | null) {
    this.agents = agents;
    this.hasMore = hasMore;
    this.nextCursor = nextCursor;
  }
}

function toAgent(entry: AgentEntryJson): Agent | null {
  const agent: AgentJson | undefined = entry.agent;
  const id: string = agent?.id ?? '';
  if (agent === undefined || id.length === 0) {
    return null;
  }
  return new Agent(
    id,
    agent.title ?? '(untitled)',
    agent.provider ?? '',
    agent.model ?? '',
    agent.cwd ?? '',
    agent.workspaceId ?? '',
    agent.status ?? AgentStatus.Idle,
    agent.currentModeId ?? '',
    agent.updatedAt ?? '',
    agent.requiresAttention === true,
    agent.attentionReason ?? null,
    agent.pendingPermissions?.length ?? 0,
    (agent.pendingPermissions ?? []).map((request: Object) => JSON.stringify(request)),
    entry.project?.projectName ?? '',
    entry.project?.workspaceName ?? '',
  );
}

/**
 * Parses an `agent_update`.
 *
 * The live stream does not re-apply `scope:"active"` — an agent in an archived
 * workspace still arrives as an upsert — so callers must re-test placement
 * themselves rather than trusting what the subscription sends.
 */
export function parseAgentUpdate(messageJson: string): AgentUpdate | null {
  let message: AgentUpdateMessageJson;
  try {
    message = JSON.parse(messageJson) as AgentUpdateMessageJson;
  } catch {
    return null;
  }
  const payload: AgentUpdatePayloadJson | undefined = message.payload;
  if (payload === undefined) {
    return null;
  }

  if (payload.kind === 'remove') {
    const removedId: string = payload.agentId ?? '';
    return removedId.length === 0 ? null : new AgentUpdate('remove', null, removedId);
  }

  const entry: AgentEntryJson = { agent: payload.agent, project: payload.project };
  const agent: Agent | null = toAgent(entry);
  return agent === null ? null : new AgentUpdate('upsert', agent, agent.id);
}

export function parseAgentPage(messageJson: string): AgentPage {
  let message: AgentsMessageJson;
  try {
    message = JSON.parse(messageJson) as AgentsMessageJson;
  } catch {
    throw new Error('fetch_agents_response was not valid JSON');
  }

  const entries: AgentEntryJson[] = message.payload?.entries ?? [];
  const agents: Agent[] = [];
  for (const entry of entries) {
    const agent: Agent | null = toAgent(entry);
    if (agent !== null) {
      agents.push(agent);
    }
  }

  return new AgentPage(
    agents,
    message.payload?.pageInfo?.hasMore === true,
    message.payload?.pageInfo?.nextCursor ?? null,
  );
}
