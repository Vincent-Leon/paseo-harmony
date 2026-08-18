/*
 * The agent timeline — what a session actually looks like.
 *
 * Two sources feed the same list: a paged fetch on open, and live `agent_stream`
 * events after that. They carry the same item shapes, so both go through
 * `applyItem` and the merge rules live in one place.
 *
 * The merge rules are not cosmetic. Assistant text arrives as deltas that must
 * be concatenated or every token becomes its own bubble; tool calls arrive
 * repeatedly with the same `callId` and must mutate in place or a single command
 * appears three times as it moves through running → completed.
 */

/** What a single applied item did to the row list. */
export enum ChangeKind {
  None = 'none',
  Append = 'append',
  Update = 'update',
  Reload = 'reload',
}

export class TimelineChange {
  readonly kind: ChangeKind;
  /** Row index for Append and Update. */
  readonly index: number;

  constructor(kind: ChangeKind, index: number) {
    this.kind = kind;
    this.index = index;
  }
}

const NO_CHANGE: TimelineChange = new TimelineChange(ChangeKind.None, -1);

export enum RowKind {
  User = 'user',
  Assistant = 'assistant',
  Reasoning = 'reasoning',
  Tool = 'tool',
  Error = 'error',
  Todo = 'todo',
  Compaction = 'compaction',
}

export enum ToolStatus {
  Running = 'running',
  Completed = 'completed',
  Failed = 'failed',
  Canceled = 'canceled',
}

interface TodoItemJson {
  text?: string;
  completed?: boolean;
  status?: string;
}

interface ToolDetailJson {
  type?: string;
  command?: string;
  filePath?: string;
  query?: string;
  url?: string;
  text?: string;
  label?: string;
  exitCode?: number | null;
}

interface TimelineItemJson {
  type?: string;
  text?: string;
  messageId?: string;
  clientMessageId?: string;
  callId?: string;
  name?: string;
  status?: string;
  detail?: ToolDetailJson;
  message?: string;
  items?: TodoItemJson[];
}

interface TimelineEntryJson {
  item?: TimelineItemJson;
  timestamp?: string;
  seqStart?: number;
  seqEnd?: number;
}

interface TimelinePayloadJson {
  agentId?: string;
  epoch?: string;
  reset?: boolean;
  gap?: boolean;
  hasOlder?: boolean;
  hasNewer?: boolean;
  entries?: TimelineEntryJson[];
  endCursor?: CursorJson | null;
  startCursor?: CursorJson | null;
}

interface CursorJson {
  epoch?: string;
  seq?: number;
}

interface TimelineMessageJson {
  payload?: TimelinePayloadJson;
}

/** One rendered line. Mutable because deltas merge into existing rows. */
export class TimelineRow {
  kind: string;
  text: string;
  /** tool_call only. */
  callId: string;
  toolName: string;
  toolStatus: string;
  toolSummary: string;
  messageId: string;
  clientMessageId: string;
  seqEnd: number;
  /** Local rows shown before the daemon echoes them back. */
  pending: boolean;
  /**
   * Bumped on every mutation.
   *
   * Assistant deltas and tool status updates change a row in place, and ArkUI
   * diffs by key — without a changing key the bubble stays frozen on the first
   * chunk and a finished tool call keeps showing as running.
   */
  rev: number;

  constructor(kind: string, text: string) {
    this.kind = kind;
    this.text = text;
    this.callId = '';
    this.toolName = '';
    this.toolStatus = '';
    this.toolSummary = '';
    this.messageId = '';
    this.clientMessageId = '';
    this.seqEnd = -1;
    this.pending = false;
    this.rev = 0;
  }

  touch(): void {
    this.rev += 1;
  }

  /** Stable identity for ForEach; tool calls keep theirs across mutations. */
  key(): string {
    if (this.callId.length > 0) {
      return `tool:${this.callId}:${this.rev}`;
    }
    if (this.clientMessageId.length > 0) {
      return `user:${this.clientMessageId}:${this.rev}`;
    }
    if (this.messageId.length > 0) {
      return `msg:${this.messageId}:${this.rev}`;
    }
    return `${this.kind}:${this.seqEnd}:${this.rev}`;
  }
}

/** One line describing what a tool actually did, from its detail variant. */
function summariseDetail(name: string, detail: ToolDetailJson | undefined): string {
  if (detail === undefined) {
    return '';
  }
  const kind: string = detail.type ?? 'unknown';
  if (kind === 'shell') {
    return detail.command ?? '';
  }
  if (kind === 'read' || kind === 'edit' || kind === 'write') {
    return detail.filePath ?? '';
  }
  if (kind === 'search') {
    return detail.query ?? '';
  }
  if (kind === 'fetch') {
    return detail.url ?? '';
  }
  if (kind === 'plan' || kind === 'plain_text') {
    return (detail.text ?? detail.label ?? '').slice(0, 200);
  }
  // `unknown` is where every unmapped provider and MCP tool lands, so it has to
  // render as something rather than nothing.
  return name;
}

function normaliseToolStatus(status: string | undefined): string {
  if (status === ToolStatus.Completed || status === ToolStatus.Failed || status === ToolStatus.Canceled) {
    return status;
  }
  return ToolStatus.Running;
}

/**
 * Status never regresses.
 *
 * A late `running` after a `completed` would make a finished command look busy
 * forever, and cancellation must not overwrite a result that already arrived.
 */
function mergeToolStatus(existing: string, incoming: string): string {
  if (existing === ToolStatus.Canceled) {
    return ToolStatus.Canceled;
  }
  if (existing === ToolStatus.Completed && incoming === ToolStatus.Canceled) {
    return ToolStatus.Completed;
  }
  if (incoming === ToolStatus.Failed) {
    return ToolStatus.Failed;
  }
  if (incoming === ToolStatus.Running && existing !== ToolStatus.Running) {
    return existing;
  }
  return incoming;
}

export class Timeline {
  rows: TimelineRow[] = [];
  epoch: string = '';
  /** Highest applied sequence number; the gap detector's anchor. */
  endSeq: number = -1;
  /** Lowest applied sequence number; the anchor for loading older history. */
  startSeq: number = -1;
  hasOlder: boolean = false;

  clear(): void {
    this.rows = [];
    this.endSeq = -1;
    this.startSeq = -1;
  }

  /** Appends or merges one item, reporting what the list should refresh. */
  applyItem(item: TimelineItemJson, seqEnd: number): TimelineChange {
    const type: string = item.type ?? '';

    if (type === 'tool_call') {
      const callId: string = item.callId ?? '';
      const incomingStatus: string = normaliseToolStatus(item.status);
      const name: string = item.name ?? '';
      const summary: string = summariseDetail(name, item.detail);

      for (let i: number = 0; i < this.rows.length; i++) {
        const row: TimelineRow = this.rows[i];
        if (row.callId.length > 0 && row.callId === callId) {
          row.toolStatus = mergeToolStatus(row.toolStatus, incomingStatus);
          if (summary.length > 0) {
            row.toolSummary = summary;
          }
          row.seqEnd = seqEnd;
          row.touch();
          return new TimelineChange(ChangeKind.Update, i);
        }
      }

      const row: TimelineRow = new TimelineRow(RowKind.Tool, '');
      row.callId = callId;
      row.toolName = name;
      row.toolStatus = incomingStatus;
      row.toolSummary = summary;
      row.seqEnd = seqEnd;
      this.rows.push(row);
      return new TimelineChange(ChangeKind.Append, this.rows.length - 1);
    }

    if (type === 'assistant_message') {
      const text: string = item.text ?? '';
      const messageId: string = item.messageId ?? '';
      const last: TimelineRow | undefined = this.rows[this.rows.length - 1];
      // Deltas concatenate; a new messageId starts a new bubble.
      if (
        last !== undefined &&
        last.kind === RowKind.Assistant &&
        (messageId.length === 0 || last.messageId === messageId)
      ) {
        last.text += text;
        last.seqEnd = seqEnd;
        if (messageId.length > 0) {
          last.messageId = messageId;
        }
        last.touch();
        return new TimelineChange(ChangeKind.Update, this.rows.length - 1);
      }
      const row: TimelineRow = new TimelineRow(RowKind.Assistant, text);
      row.messageId = messageId;
      row.seqEnd = seqEnd;
      this.rows.push(row);
      return new TimelineChange(ChangeKind.Append, this.rows.length - 1);
    }

    if (type === 'reasoning') {
      const last: TimelineRow | undefined = this.rows[this.rows.length - 1];
      if (last !== undefined && last.kind === RowKind.Reasoning) {
        last.text += item.text ?? '';
        last.seqEnd = seqEnd;
        last.touch();
        return new TimelineChange(ChangeKind.Update, this.rows.length - 1);
      }
      const row: TimelineRow = new TimelineRow(RowKind.Reasoning, item.text ?? '');
      row.seqEnd = seqEnd;
      this.rows.push(row);
      return new TimelineChange(ChangeKind.Append, this.rows.length - 1);
    }

    if (type === 'user_message') {
      const clientMessageId: string = item.clientMessageId ?? '';
      // Reconcile the optimistic row rather than showing the prompt twice.
      if (clientMessageId.length > 0) {
        for (let i: number = 0; i < this.rows.length; i++) {
          const row: TimelineRow = this.rows[i];
          if (row.clientMessageId === clientMessageId) {
            row.pending = false;
            row.text = item.text ?? row.text;
            row.seqEnd = seqEnd;
            row.touch();
            return new TimelineChange(ChangeKind.Update, i);
          }
        }
      }
      const row: TimelineRow = new TimelineRow(RowKind.User, item.text ?? '');
      row.messageId = item.messageId ?? '';
      row.clientMessageId = clientMessageId;
      row.seqEnd = seqEnd;
      this.rows.push(row);
      return new TimelineChange(ChangeKind.Append, this.rows.length - 1);
    }

    if (type === 'error') {
      const row: TimelineRow = new TimelineRow(RowKind.Error, item.message ?? 'error');
      row.seqEnd = seqEnd;
      this.rows.push(row);
      return new TimelineChange(ChangeKind.Append, this.rows.length - 1);
    }

    if (type === 'todo') {
      const items: TodoItemJson[] = item.items ?? [];
      const lines: string[] = items.map((todo: TodoItemJson) =>
        `${todo.completed === true || todo.status === 'completed' ? '☑' : '☐'} ${todo.text ?? ''}`,
      );
      const row: TimelineRow = new TimelineRow(RowKind.Todo, lines.join('\n'));
      row.seqEnd = seqEnd;
      this.rows.push(row);
      return new TimelineChange(ChangeKind.Append, this.rows.length - 1);
    }

    // Unknown item types are ignored rather than rejected: a newer daemon must
    // not be able to brick this screen.
    return NO_CHANGE;
  }

  /**
   * Applies one item given as JSON.
   *
   * ArkTS has no structural typing, so a parsed object cannot cross a module
   * boundary as an anonymous shape. Text is the boundary; each module parses
   * into its own declared interface.
   */
  applyItemJson(itemJson: string, seqEnd: number): TimelineChange {
    try {
      return this.applyItem(JSON.parse(itemJson) as TimelineItemJson, seqEnd);
    } catch {
      return NO_CHANGE;
    }
  }

  /** Adds a row for a prompt that has been sent but not yet echoed back. */
  addPendingUser(text: string, clientMessageId: string): void {
    const row: TimelineRow = new TimelineRow(RowKind.User, text);
    row.clientMessageId = clientMessageId;
    row.pending = true;
    this.rows.push(row);
  }
}

export class TimelinePage {
  readonly agentId: string;
  readonly epoch: string;
  readonly reset: boolean;
  readonly hasOlder: boolean;
  readonly entries: TimelineEntryJson[];
  readonly endSeq: number;
  readonly startSeq: number;

  constructor(
    agentId: string,
    epoch: string,
    reset: boolean,
    hasOlder: boolean,
    entries: TimelineEntryJson[],
    endSeq: number,
    startSeq: number,
  ) {
    this.agentId = agentId;
    this.epoch = epoch;
    this.reset = reset;
    this.hasOlder = hasOlder;
    this.entries = entries;
    this.endSeq = endSeq;
    this.startSeq = startSeq;
  }
}

export function parseTimelinePage(messageJson: string): TimelinePage {
  let message: TimelineMessageJson;
  try {
    message = JSON.parse(messageJson) as TimelineMessageJson;
  } catch {
    throw new Error('fetch_agent_timeline_response was not valid JSON');
  }
  const payload: TimelinePayloadJson = message.payload ?? {};
  return new TimelinePage(
    payload.agentId ?? '',
    payload.epoch ?? '',
    payload.reset === true,
    payload.hasOlder === true,
    payload.entries ?? [],
    payload.endCursor?.seq ?? -1,
    payload.startCursor?.seq ?? -1,
  );
}

/** Applies a fetched page into a timeline, replacing when the daemon says to. */
export function applyTimelinePage(timeline: Timeline, page: TimelinePage): void {
  if (page.reset || page.epoch !== timeline.epoch) {
    timeline.clear();
    timeline.epoch = page.epoch;
  }
  for (const entry of page.entries) {
    if (entry.item !== undefined) {
      timeline.applyItem(entry.item, entry.seqEnd ?? -1);
    }
  }
  timeline.endSeq = page.endSeq;
  if (page.startSeq >= 0 && (timeline.startSeq < 0 || page.startSeq < timeline.startSeq)) {
    timeline.startSeq = page.startSeq;
  }
  timeline.hasOlder = page.hasOlder;
}

/**
 * Prepends an older page.
 *
 * Discarded unless it belongs to the same epoch and ends immediately before what
 * is already held: merging a page from a different epoch, or one with a hole,
 * would silently interleave two histories.
 */
export function prependTimelinePage(timeline: Timeline, page: TimelinePage): boolean {
  if (page.epoch !== timeline.epoch) {
    return false;
  }
  const older: Timeline = new Timeline();
  older.epoch = page.epoch;
  for (const entry of page.entries) {
    if (entry.item !== undefined) {
      older.applyItem(entry.item, entry.seqEnd ?? -1);
    }
  }
  if (older.rows.length === 0) {
    timeline.hasOlder = page.hasOlder;
    return false;
  }
  timeline.rows = older.rows.concat(timeline.rows);
  timeline.startSeq = page.startSeq;
  timeline.hasOlder = page.hasOlder;
  return true;
}
