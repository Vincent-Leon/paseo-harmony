/*
 * Workspaces — the top level of the UI.
 *
 * A workspace is a directory the daemon is watching, belonging to a project.
 * The wire shape carries far more than a list needs (diff stats, scripts, custom
 * icons); this keeps the fields a list and a header actually show, and ignores
 * the rest rather than failing on it — a newer daemon adds fields, and rejecting
 * unknown ones would break this client on every upgrade.
 */

/** Nullable-on-the-wire fields arrive as null, not absent. */
interface WorkspaceJson {
  id?: string;
  projectId?: string;
  projectDisplayName?: string;
  projectCustomName?: string | null;
  projectRootPath?: string;
  workspaceDirectory?: string;
  projectKind?: string;
  workspaceKind?: string;
  name?: string;
  title?: string;
  status?: string;
  statusEnteredAt?: string | null;
  activityAt?: string | null;
  pinnedAt?: string | null;
  archivingAt?: string | null;
}

interface WorkspacesPayloadJson {
  entries?: WorkspaceJson[];
  pageInfo?: PageInfoJson;
}

interface PageInfoJson {
  nextCursor?: string | null;
  hasMore?: boolean;
}

interface WorkspacesMessageJson {
  payload?: WorkspacesPayloadJson;
}

/** Wire values, in the order a list should surface them. */
export enum WorkspaceStatus {
  NeedsInput = 'needs_input',
  Failed = 'failed',
  Running = 'running',
  Attention = 'attention',
  Done = 'done',
}

/** Lower sorts first. `activityAt` is always null from the daemon, so it cannot order anything. */
export function statusBucket(status: string): number {
  if (status === WorkspaceStatus.NeedsInput) {
    return 0;
  }
  if (status === WorkspaceStatus.Failed) {
    return 1;
  }
  if (status === WorkspaceStatus.Running) {
    return 2;
  }
  if (status === WorkspaceStatus.Attention) {
    return 3;
  }
  return 4;
}

export class Workspace {
  readonly id: string;
  readonly projectId: string;
  /** What the user renamed the project to, falling back to the daemon's name. */
  readonly projectName: string;
  readonly projectRootPath: string;
  readonly directory: string;
  /** `git` or `non_git`. */
  readonly projectKind: string;
  /** `directory`, `worktree`, ... */
  readonly workspaceKind: string;
  readonly title: string;
  readonly status: string;
  readonly activityAt: string | null;
  readonly pinned: boolean;
  readonly archiving: boolean;

  constructor(
    id: string,
    projectId: string,
    projectName: string,
    projectRootPath: string,
    directory: string,
    projectKind: string,
    workspaceKind: string,
    title: string,
    status: string,
    activityAt: string | null,
    pinned: boolean,
    archiving: boolean,
  ) {
    this.id = id;
    this.projectId = projectId;
    this.projectName = projectName;
    this.projectRootPath = projectRootPath;
    this.directory = directory;
    this.projectKind = projectKind;
    this.workspaceKind = workspaceKind;
    this.title = title;
    this.status = status;
    this.activityAt = activityAt;
    this.pinned = pinned;
    this.archiving = archiving;
  }

  needsAttention(): boolean {
    return this.status === WorkspaceStatus.NeedsInput
      || this.status === WorkspaceStatus.Failed
      || this.status === WorkspaceStatus.Attention;
  }

  /** The directory relative to the project root, for a subtitle line. */
  relativeDirectory(): string {
    if (this.directory === this.projectRootPath) {
      return '';
    }
    if (this.directory.startsWith(`${this.projectRootPath}/`)) {
      return this.directory.slice(this.projectRootPath.length + 1);
    }
    return this.directory;
  }
}

export class WorkspacePage {
  readonly workspaces: Workspace[];
  readonly hasMore: boolean;
  readonly nextCursor: string | null;

  constructor(workspaces: Workspace[], hasMore: boolean, nextCursor: string | null) {
    this.workspaces = workspaces;
    this.hasMore = hasMore;
    this.nextCursor = nextCursor;
  }
}

function toWorkspace(entry: WorkspaceJson): Workspace | null {
  const id: string = entry.id ?? '';
  if (id.length === 0) {
    return null;
  }
  const title: string = entry.title ?? entry.name ?? entry.workspaceDirectory ?? id;
  return new Workspace(
    id,
    entry.projectId ?? '',
    entry.projectCustomName ?? entry.projectDisplayName ?? '',
    entry.projectRootPath ?? '',
    entry.workspaceDirectory ?? entry.projectRootPath ?? '',
    entry.projectKind ?? 'non_git',
    entry.workspaceKind ?? 'directory',
    title,
    entry.status ?? '',
    entry.activityAt ?? null,
    entry.pinnedAt !== null && entry.pinnedAt !== undefined,
    entry.archivingAt !== null && entry.archivingAt !== undefined,
  );
}

/** Parses a `fetch_workspaces_response` message. Malformed entries are skipped. */
export function parseWorkspacePage(messageJson: string): WorkspacePage {
  let message: WorkspacesMessageJson;
  try {
    message = JSON.parse(messageJson) as WorkspacesMessageJson;
  } catch {
    throw new Error('fetch_workspaces_response was not valid JSON');
  }

  const entries: WorkspaceJson[] = message.payload?.entries ?? [];
  const workspaces: Workspace[] = [];
  for (const entry of entries) {
    const workspace: Workspace | null = toWorkspace(entry);
    if (workspace !== null) {
      workspaces.push(workspace);
    }
  }

  return new WorkspacePage(
    workspaces,
    message.payload?.pageInfo?.hasMore === true,
    message.payload?.pageInfo?.nextCursor ?? null,
  );
}

/**
 * Orders a workspace list.
 *
 * Sorting by `activityAt` looks obvious and is useless — this daemon always
 * sends null for it. Bucket by status so anything wanting a person floats, then
 * pinned, then by name so the order is stable between refreshes.
 */
export function sortWorkspaces(workspaces: Workspace[]): Workspace[] {
  const sorted: Workspace[] = workspaces.slice();
  sorted.sort((a: Workspace, b: Workspace): number => {
    const bucketDelta: number = statusBucket(a.status) - statusBucket(b.status);
    if (bucketDelta !== 0) {
      return bucketDelta;
    }
    if (a.pinned !== b.pinned) {
      return a.pinned ? -1 : 1;
    }
    return a.title.localeCompare(b.title);
  });
  return sorted;
}
