/*
 * Permission requests — the reason to pick up the phone.
 *
 * An unanswered permission blocks its agent forever: there is no server-side
 * timeout, it survives every disconnect, and it ends only when someone answers,
 * another client answers, or the turn is cancelled.
 *
 * `actions` is frequently absent (every Codex approval), so a UI that only
 * renders the supplied buttons shows a card nobody can answer. Two are
 * synthesized when none arrive.
 */

interface PermissionActionJson {
  id?: string;
  label?: string;
  behavior?: string;
  variant?: string;
}

interface PermissionDetailJson {
  type?: string;
  command?: string;
  filePath?: string;
  text?: string;
}

interface PermissionInputJson {
  plan?: string;
  question?: string;
  prompt?: string;
}

interface PermissionMetadataJson {
  planText?: string;
}

interface PermissionRequestJson {
  id?: string;
  name?: string;
  kind?: string;
  title?: string;
  description?: string;
  detail?: PermissionDetailJson;
  actions?: PermissionActionJson[];
  /** Plan text lives here, not in `detail`. */
  metadata?: PermissionMetadataJson;
  input?: PermissionInputJson;
}

interface PermissionPayloadJson {
  agentId?: string;
  request?: PermissionRequestJson;
  requestId?: string;
}

interface PermissionMessageJson {
  payload?: PermissionPayloadJson;
}

export class PermissionAction {
  readonly id: string;
  readonly label: string;
  readonly allow: boolean;
  readonly danger: boolean;

  constructor(id: string, label: string, allow: boolean, danger: boolean) {
    this.id = id;
    this.label = label;
    this.allow = allow;
    this.danger = danger;
  }
}

export enum PermissionKind {
  Tool = 'tool',
  Plan = 'plan',
  Question = 'question',
  Mode = 'mode',
  Other = 'other',
}

export class PermissionRequest {
  readonly agentId: string;
  /** The permission's own id — not an RPC requestId. */
  readonly id: string;
  readonly name: string;
  readonly kind: string;
  readonly title: string;
  readonly description: string;
  readonly detail: string;
  readonly actions: PermissionAction[];

  constructor(
    agentId: string,
    id: string,
    name: string,
    kind: string,
    title: string,
    description: string,
    detail: string,
    actions: PermissionAction[],
  ) {
    this.agentId = agentId;
    this.id = id;
    this.name = name;
    this.kind = kind;
    this.title = title;
    this.description = description;
    this.detail = detail;
    this.actions = actions;
  }

  key(): string {
    return `${this.agentId}|${this.id}`;
  }

  /**
   * True when answering needs more than a yes/no.
   *
   * A `question` expects structured content in `updatedInput`; sending a bare
   * allow consumes the request and lets the tool proceed with no answer at all,
   * which is worse than not offering the button.
   */
  needsStructuredAnswer(): boolean {
    return this.kind === PermissionKind.Question;
  }
}

function summariseBody(request: PermissionRequestJson): string {
  // Plans and questions do not use `detail` at all.
  const planText: string = request.metadata?.planText ?? request.input?.plan ?? '';
  if (planText.length > 0) {
    return planText;
  }
  const question: string = request.input?.question ?? request.input?.prompt ?? '';
  if (question.length > 0) {
    return question;
  }
  const detail: PermissionDetailJson | undefined = request.detail;
  if (detail === undefined) {
    return '';
  }
  return detail.command ?? detail.filePath ?? detail.text ?? '';
}

function toActions(json: PermissionActionJson[] | undefined, kind: string): PermissionAction[] {
  const actions: PermissionAction[] = [];
  for (const action of json ?? []) {
    const id: string = action.id ?? '';
    if (id.length === 0) {
      continue;
    }
    actions.push(
      new PermissionAction(
        id,
        action.label ?? id,
        action.behavior === 'allow',
        action.variant === 'danger',
      ),
    );
  }
  if (actions.length > 0) {
    return actions;
  }
  if (kind === PermissionKind.Question) {
    // Only a refusal is safe to synthesize here: an allow would run the tool
    // with no answer supplied.
    return [new PermissionAction('reject', 'Dismiss', false, false)];
  }
  // No actions supplied — the common case for Codex approvals.
  return [
    new PermissionAction('reject', 'Deny', false, false),
    new PermissionAction('accept', kind === PermissionKind.Plan ? 'Implement' : 'Allow', true, false),
  ];
}

export function parsePermissionRequest(messageJson: string): PermissionRequest | null {
  let message: PermissionMessageJson;
  try {
    message = JSON.parse(messageJson) as PermissionMessageJson;
  } catch {
    return null;
  }
  const payload: PermissionPayloadJson | undefined = message.payload;
  const request: PermissionRequestJson | undefined = payload?.request;
  const id: string = request?.id ?? '';
  if (request === undefined || id.length === 0) {
    return null;
  }

  const kind: string = request.kind ?? 'tool';
  return new PermissionRequest(
    payload?.agentId ?? '',
    id,
    request.name ?? '',
    kind,
    request.title ?? request.name ?? 'Permission required',
    request.description ?? '',
    summariseBody(request),
    toActions(request.actions, kind),
  );
}

/** Reads the resolved permission's id from `agent_permission_resolved`. */
export function parseResolvedPermissionId(messageJson: string): string {
  try {
    const message: PermissionMessageJson = JSON.parse(messageJson) as PermissionMessageJson;
    return message.payload?.requestId ?? '';
  } catch {
    return '';
  }
}

/**
 * Parses one request as it appears inside an agent snapshot.
 *
 * This is the path that matters most: the daemon does not replay permission
 * events on connect (`replayState:false`), so a request raised before the app
 * opened exists ONLY in `pendingPermissions` on the snapshot. Reading just its
 * length — as a badge count — leaves the user looking at a blocked agent with no
 * way to unblock it, which is the exact situation the phone exists for.
 */
export function parsePermissionFromSnapshot(agentId: string, requestJson: string): PermissionRequest | null {
  return parsePermissionRequest(
    `{"payload":{"agentId":${JSON.stringify(agentId)},"request":${requestJson}}}`,
  );
}
