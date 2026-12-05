import type { ContextAccountingPayload } from "./lib/context-usage";

export type Agent = {
  allow_outside_workdir?: boolean;
  id: string;
  name?: string;
  description?: string;
  preview?: string;
  status: string;
  role?: string;
  provider?: string;
  model?: string;
  unread?: number;
  queue_count?: number;
  message_count?: number;
  channel_owner?: string | null;
  parent_id?: string | null;
  subagent?: boolean;
  archived?: boolean;
  pinned?: boolean;
  goal?: string;
  goal_status?: string;
  last_active_at?: string | null;
  project_root?: string;
  work_root?: string;
  git_branch?: string;
};

export type ResponseMetrics = {
  ttft_ms?: number;
  duration_ms?: number;
  output_tokens?: number;
};

export type TimeFormatPreference = "12h" | "24h";

export type AttachmentRef = {
  path: string;
  media_type: string;
  sha256: string;
};

export type DiffEntry = {
  path: string;
  status: string;
  added: number;
  removed: number;
  patch: string;
  truncated: boolean;
};

export type TextMessage = {
  id?: string;
  role: "user" | "assistant" | "reasoning" | "system" | "sent";
  text: string;
  at?: string;
  kind?: string;
  attachments?: AttachmentRef[];
  seq?: number;
  is_error?: boolean;
  response_metrics?: ResponseMetrics;
  timestamp?: string;
};

export type ToolMessage = {
  role: "tool";
  tool?: string;
  call_id: string;
  code: string;
  description?: string | null;
  status: "success" | "failure" | "cancelled" | "pending" | "running";
  output: string;
  at?: string;
  files_changed?: number;
  lines_changed?: number;
  diff?: DiffEntry[];
  attachments?: AttachmentRef[];
  seq?: number;
  is_error?: boolean;
  response_metrics?: ResponseMetrics;
  timestamp?: string;
};

export type Message = TextMessage | ToolMessage;

export type Todo = {
  task: string;
  done: boolean;
  status: "pending" | "in_progress" | "completed";
  priority: "P0" | "P1" | "P2" | null;
};

export type QuestionOption = {
  label: string;
  description?: string | null;
};

export type Question = {
  question: string;
  header?: string | null;
  options: QuestionOption[];
  multi_select?: boolean;
};

export type PendingQuestion = {
  questions: Question[];
};

export type Conversation = {
  agent_id: string;
  status: string;
  messages: Message[];
  draft?: string;
  goal?: string;
  goal_status?: string;
  todos?: Todo[];
  provider?: string;
  model?: string;
  context_limit?: number;
  input_tokens?: number;
  usage_turns?: number;
  context?: ContextAccountingPayload | null;
  queue_count?: number;
  queued_messages?: Array<TextMessage & { id: string }>;
  live_tools?: Message[];
  has_more?: boolean;
  pending_question?: PendingQuestion | null;
  pending_approval?: PendingApproval | null;
  pending_manual_approvals?: ManualApproval[];
  allow_outside_workdir?: boolean;
  permission_mode?: PermissionMode;
};

export type PendingApproval = {
  prompt: string;
};

export type ManualApproval = {
  reason?: string;
  call_id: string;
  tool: string;
  description: string;
  source: string;
};

type AgentListResponse = { agents: Agent[]; error?: string };
type ConversationResponse = { conversation: Conversation; error?: string };

export type ProtocolMessage = {
  type: string;
  id?: string;
  event?: string;
  result?: unknown;
  error?: string;
  agent_id?: string;
  text?: string;
  call_id?: string;
  tool?: string;
  code?: string;
  description?: string | null;
  source?: string;
  decision?: "allow" | "deny";
  reason?: string;
  status?: string;
  output?: string;
  diff?: DiffEntry[];
  attachments?: AttachmentRef[];
  todos?: Todo[];
  question?: PendingQuestion;
  approval?: PendingApproval;
  message?: Message;
  context?: ContextAccountingPayload | null;
  metadata?: Record<string, unknown>;
  queue_count?: number;
  queued_messages?: Array<TextMessage & { id: string }>;
  index?: number;
  mesh?: MeshStatus;
  [key: string]: unknown;
};

export type ProtocolEvent = ProtocolMessage & { event: string };

type PendingRequest = {
  resolve: (result: unknown) => void;
  reject: (reason: Error) => void;
  abort?: () => void;
};

export type GatewayAuthenticationState = {
  required: boolean;
  error: string;
};

class GatewaySocket {
  private socket: WebSocket | null = null;
  private connecting: Promise<void> | null = null;
  private pending = new Map<string, PendingRequest>();
  private eventListeners = new Set<(event: ProtocolMessage) => void>();
  private stateListeners = new Set<(connected: boolean) => void>();
  private authenticationListeners = new Set<(state: GatewayAuthenticationState) => void>();
  private authenticationState: GatewayAuthenticationState = { required: false, error: "" };
  private nextID = 0;
  private reconnectTimer = 0;
  private reconnectAttempt = 0;
  private stopped = false;
  private sessionScope = "";

  call<T>(method: string, params?: unknown, signal?: AbortSignal): Promise<T> {
    if (signal?.aborted)
      return Promise.reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
    return this.connect().then(
      () =>
        new Promise<T>((resolve, reject) => {
          const id = String(++this.nextID);
          const pending: PendingRequest = {
            resolve: (result) => resolve(result as T),
            reject,
          };
          if (signal) {
            const abort = () => {
              this.pending.delete(id);
              reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
            };
            signal.addEventListener("abort", abort, { once: true });
            pending.abort = () => signal.removeEventListener("abort", abort);
          }
          this.pending.set(id, pending);
          this.socket!.send(
            JSON.stringify({ type: "request", id, method, ...(params == null ? {} : { params }) }),
          );
        }),
    );
  }

  subscribe(
    onEvent: (event: ProtocolMessage) => void,
    onState: (connected: boolean) => void,
  ): () => void {
    this.eventListeners.add(onEvent);
    this.stateListeners.add(onState);
    this.stopped = false;
    if (this.socket?.readyState === WebSocket.OPEN && !this.connecting) onState(true);
    void this.connect();
    return () => {
      this.eventListeners.delete(onEvent);
      this.stateListeners.delete(onState);
    };
  }

  subscribeAuthentication(listener: (state: GatewayAuthenticationState) => void): () => void {
    this.authenticationListeners.add(listener);
    listener(this.authenticationState);
    return () => this.authenticationListeners.delete(listener);
  }

  authenticate(token: string) {
    const normalized = token.trim();
    if (!normalized) throw new Error("Enter the gateway token.");
    window.sessionStorage.setItem("brood.gateway.token", normalized);
    this.setAuthenticationState({ required: false, error: "" });
    if (this.socket?.readyState === WebSocket.OPEN) {
      this.socket.send(JSON.stringify({ type: "authenticate", token: normalized }));
    } else {
      void this.connect().catch(() => undefined);
    }
  }

  setScope(root: string) {
    this.sessionScope = root;
    if (root && this.socket?.readyState === WebSocket.OPEN && !this.connecting) {
      this.sendScope();
    }
  }

  close() {
    this.stopped = true;
    window.clearTimeout(this.reconnectTimer);
    this.socket?.close(1000, "client shutdown");
    this.socket = null;
    this.connecting = null;
    this.rejectPending(new Error("daemon connection closed"));
  }

  private connect(): Promise<void> {
    if (this.socket?.readyState === WebSocket.OPEN) return Promise.resolve();
    if (this.connecting) return this.connecting;
    this.stopped = false;
    this.connecting = new Promise<void>((resolve, reject) => {
      const socket = new WebSocket(gatewaySocketURL());
      this.socket = socket;
      let ready = false;
      socket.addEventListener("message", (incoming) => {
        let message: ProtocolMessage;
        try {
          message = JSON.parse(String(incoming.data)) as ProtocolMessage;
        } catch {
          return;
        }
        if (!ready && message.type === "event" && message.event === "authentication.required") {
          const token = gatewayToken();
          if (token) socket.send(JSON.stringify({ type: "authenticate", token }));
          else this.setAuthenticationState({ required: true, error: "" });
          return;
        }
        if (!ready && message.type === "event" && message.event === "ready") {
          ready = true;
          this.setAuthenticationState({ required: false, error: "" });
          this.connecting = null;
          this.reconnectAttempt = 0;
          this.stateListeners.forEach((listener) => listener(true));
          this.eventListeners.forEach((listener) => listener(message));
          if (this.sessionScope) this.sendScope();
          resolve();
          return;
        }
        if (message.type === "response" && message.id) {
          const pending = this.pending.get(message.id);
          if (!pending) return;
          this.pending.delete(message.id);
          pending.abort?.();
          const result = message.result as { error?: unknown } | undefined;
          if (result && typeof result.error === "string") pending.reject(new Error(result.error));
          else pending.resolve(message.result);
          return;
        }
        if (message.type === "event") {
          this.eventListeners.forEach((listener) => listener(message));
        }
      });
      socket.addEventListener("close", (event) => {
        this.socket = null;
        this.connecting = null;
        this.stateListeners.forEach((listener) => listener(false));
        const error = new Error(event.reason || "daemon connection closed");
        if (!ready && event.code === 1008) {
          window.sessionStorage.removeItem("brood.gateway.token");
          this.setAuthenticationState({
            required: true,
            error:
              event.reason === "authentication timed out"
                ? "Authentication timed out. Enter the gateway token to reconnect."
                : "That gateway token was not accepted.",
          });
        }
        this.rejectPending(error);
        if (!ready) reject(error);
        this.scheduleReconnect();
      });
      socket.addEventListener("error", () => {
        if (!ready) reject(new Error("cannot reach the daemon"));
      });
    });
    return this.connecting;
  }

  private rejectPending(error: Error) {
    this.pending.forEach((pending) => {
      pending.abort?.();
      pending.reject(error);
    });
    this.pending.clear();
  }

  private setAuthenticationState(state: GatewayAuthenticationState) {
    this.authenticationState = state;
    this.authenticationListeners.forEach((listener) => listener(state));
  }

  private scheduleReconnect() {
    if (this.stopped || (!this.eventListeners.size && !this.pending.size)) return;
    const delay = Math.min(500 * 2 ** this.reconnectAttempt++, 10_000);
    window.clearTimeout(this.reconnectTimer);
    this.reconnectTimer = window.setTimeout(
      () => void this.connect().catch(() => this.scheduleReconnect()),
      delay,
    );
  }

  private sendScope() {
    this.socket?.send(
      JSON.stringify({
        type: "request",
        id: `scope-${++this.nextID}`,
        method: "session.scope",
        params: { root: this.sessionScope },
      }),
    );
  }
}

function gatewaySocketURL(): string {
  const configured = __BROOD_SOCKET_URL__;
  if (configured) return configured;
  const protocol = window.location.protocol === "https:" ? "wss:" : "ws:";
  return `${protocol}//${window.location.host}/socket`;
}

function gatewayToken(): string {
  return window.sessionStorage.getItem("brood.gateway.token")?.trim() ?? "";
}

const gateway = new GatewaySocket();

export function subscribeGatewayAuthentication(
  listener: (state: GatewayAuthenticationState) => void,
): () => void {
  return gateway.subscribeAuthentication(listener);
}

export function authenticateGateway(token: string) {
  gateway.authenticate(token);
}

export async function listAgents(signal?: AbortSignal): Promise<Agent[]> {
  const payload = await gateway.call<AgentListResponse>("agents.list", undefined, signal);
  return payload.agents ?? [];
}

export type BackgroundJob = {
  id: string;
  agent_id: string;
  label: string;
  status: string;
  started_at: string;
  updated_at: string;
  finished_at: string | null;
  result: string | null;
  error: string | null;
  os_pid: number | null;
};

export async function listProcesses(signal?: AbortSignal): Promise<BackgroundJob[]> {
  const payload = await gateway.call<{ jobs: BackgroundJob[] }>(
    "processes.list",
    undefined,
    signal,
  );
  return payload.jobs ?? [];
}

export type MeshPeer = {
  node: string;
  address: string;
  connected: boolean;
  source: string;
};

export type MeshRemoteAgent = {
  id: string;
  name: string;
  description: string;
  status: string;
  project_root: string;
  archived: boolean;
  node: string;
  remote: boolean;
  address: string;
};

export type MeshStatus = {
  enabled: boolean;
  node_name: string;
  listen: string | null;
  peers: MeshPeer[];
  remote_agents: MeshRemoteAgent[];
};

export async function getMeshStatus(signal?: AbortSignal): Promise<MeshStatus> {
  const payload = await gateway.call<Partial<MeshStatus>>("mesh.status", undefined, signal);
  return {
    enabled: payload.enabled ?? false,
    node_name: payload.node_name ?? "",
    listen: payload.listen ?? null,
    peers: payload.peers ?? [],
    remote_agents: payload.remote_agents ?? [],
  };
}

export async function stopProcess(agentId: string, jobId: string): Promise<void> {
  await gateway.call("processes.stop", { agent_id: agentId, job_id: jobId });
}

export async function createAgent(): Promise<{ agent: Agent; conversation: Conversation }> {
  return gateway.call("agents.create");
}

export async function forkConversation(
  agentId: string,
  through: number,
): Promise<{ agent: Agent; conversation: Conversation }> {
  return gateway.call("conversation.fork", { agent_id: agentId, through });
}

export async function getConversation(
  agentID: string,
  signal?: AbortSignal,
): Promise<Conversation> {
  const payload = await gateway.call<ConversationResponse>(
    "conversation.get",
    { agent_id: agentID, limit: 250 },
    signal,
  );
  return payload.conversation;
}

export async function attachImage(
  agentID: string,
  name: string,
  data: string,
): Promise<AttachmentRef & { bytes?: number }> {
  return gateway.call("conversation.attach", { agent_id: agentID, name, data });
}

export async function readAttachment(
  agentId: string,
  sha256: string,
): Promise<{ data: string; mediaType: string; bytes: number }> {
  const payload = await gateway.call<{
    data: string;
    media_type: string;
    bytes: number;
  }>("attachment.read", { agent_id: agentId, sha256 });
  return { data: payload.data, mediaType: payload.media_type, bytes: payload.bytes };
}

export async function resolveManualApproval(
  agentID: string,
  callID: string,
  decision: "allow" | "deny",
): Promise<void> {
  await gateway.call("conversation.manual_approval", {
    agent_id: agentID,
    call_id: callID,
    decision,
  });
}

export async function resolveApproval(agentID: string, decision: "allow" | "deny"): Promise<void> {
  await gateway.call("conversation.approval", {
    agent_id: agentID,
    decision,
  });
}

export async function sendMessage(
  agentID: string,
  text: string,
  attachments: AttachmentRef[] = [],
): Promise<void> {
  await gateway.call("conversation.send", {
    agent_id: agentID,
    text: text.trim(),
    ...(attachments.length ? { attachments } : {}),
  });
}

export async function cancelRun(agentID: string): Promise<void> {
  await gateway.call("conversation.cancel", { agent_id: agentID });
}

export async function reorderQueue(agentId: string, order: string[]): Promise<void> {
  await gateway.call("conversation.queue.reorder", { agent_id: agentId, order });
}

export async function removeFromQueue(agentId: string, id: string): Promise<void> {
  await gateway.call("conversation.queue.remove", { agent_id: agentId, id });
}

export async function sendQueuedNow(agentId: string, id: string): Promise<void> {
  await gateway.call("conversation.queue.send_now", { agent_id: agentId, id });
}

export async function compactConversation(agentID: string, focus = ""): Promise<void> {
  const trimmed = focus.trim();
  const params = trimmed ? { agent_id: agentID, focus: trimmed } : { agent_id: agentID };
  await gateway.call("conversation.compact", params);
}

export async function setAgentModel(
  agentID: string,
  provider: string,
  model: string,
): Promise<void> {
  await gateway.call("agents.update", { agent_id: agentID, provider, model });
}

export type ProjectFileEntry = {
  path: string;
  kind: "file" | "dir";
};

export type ProjectFile = {
  path: string;
  content: string;
  bytes: number;
};

type ProjectFilesResponse = { files: ProjectFileEntry[]; project_root?: string; error?: string };
type ProjectFileResponse = { file: ProjectFile; error?: string };

export async function listProjectFiles(
  signal?: AbortSignal,
): Promise<{ files: ProjectFileEntry[]; projectRoot: string }> {
  const payload = await gateway.call<ProjectFilesResponse>("project.files", undefined, signal);
  const projectRoot = payload.project_root ?? "";
  gateway.setScope(projectRoot);
  return { files: payload.files ?? [], projectRoot };
}

export async function readProjectFile(path: string, signal?: AbortSignal): Promise<ProjectFile> {
  const payload = await gateway.call<ProjectFileResponse>("project.file.read", { path }, signal);
  return payload.file;
}

export function subscribeProtocol(
  onEvent: (event: ProtocolMessage) => void,
  onState: (connected: boolean) => void,
): () => void {
  return gateway.subscribe(onEvent, onState);
}

export async function writeProjectFile(path: string, content: string): Promise<ProjectFile> {
  const payload = await gateway.call<ProjectFileResponse>("project.file.write", { path, content });
  return payload.file;
}

export type PermissionMode = "allow_all" | "approve" | "manual";
export type ReasoningEffort = "low" | "medium" | "high" | "xhigh";
export type ThemePreference = "light" | "dark" | "system";

export type Defaults = {
  provider: string | null;
  model: string | null;
  effort: ReasoningEffort | null;
  fast_mode: boolean;
  permission_mode: PermissionMode;
  context_limit: number | null;
  catalog_context_limit?: number | null;
  compact_ratio: number | null;
};

export type DefaultsPatch = {
  provider?: string | null;
  model?: string | null;
  effort?: ReasoningEffort | null;
  fast_mode?: boolean;
  permission_mode?: PermissionMode;
  context_limit?: number | null;
  compact_ratio?: number | null;
};

export type CatalogModel = {
  provider: string;
  model: string;
  hint?: string;
  context_limit?: number;
  pinned?: boolean;
  effort_levels?: ReasoningEffort[];
  default_effort?: ReasoningEffort;
  fast_mode?: boolean;
};

export type AuthProviderStatus = {
  provider: string;
  configured: boolean;
  source?: string | null;
  type?: string | null;
  detail?: string | null;
  env?: string | null;
  console?: string | null;
  importable?: boolean;
};

export type AuthStatus = {
  providers: AuthProviderStatus[];
  configured: boolean;
  store?: string;
  store_error?: string | null;
};

export type AuthMutationResult = {
  auth: AuthStatus;
  provider?: string;
  default_model?: { provider: string; model: string } | null;
};

export async function getDefaults(signal?: AbortSignal): Promise<Defaults> {
  const payload = await gateway.call<{ defaults: Defaults }>("defaults.get", undefined, signal);
  return payload.defaults;
}

export async function updateDefaults(patch: DefaultsPatch): Promise<Defaults> {
  const payload = await gateway.call<{ defaults: Defaults }>("defaults.update", patch);
  return payload.defaults;
}

export async function listModels(signal?: AbortSignal): Promise<CatalogModel[]> {
  const payload = await gateway.call<{ models: CatalogModel[] }>("models.list", undefined, signal);
  return payload.models ?? [];
}

export async function getAuthStatus(signal?: AbortSignal): Promise<AuthStatus> {
  const payload = await gateway.call<{ auth: AuthStatus }>("auth.status", undefined, signal);
  return payload.auth;
}

export async function setAuthCredential(
  provider: string,
  key: string,
): Promise<AuthMutationResult> {
  return gateway.call("auth.set", { provider, key });
}

export async function importAuthCredential(
  provider: string,
  contents: string,
): Promise<AuthMutationResult> {
  return gateway.call("auth.import", { provider, contents });
}

export async function deleteAuthCredential(provider: string): Promise<AuthMutationResult> {
  return gateway.call("auth.delete", { provider });
}

export type MCPServer = {
  id: string;
  command: string;
  args: string[];
  cwd: string | null;
  timeout_seconds: number;
  status: string;
  tool_count: number;
  error: string | null;
  env_keys: string[];
};

export type MCPServerStatus = {
  id: string;
  status: string;
  tool_count: number;
  error: string | null;
};

export type MCPServerConfig = {
  command: string;
  args: string[];
  env?: Record<string, string>;
  timeout_seconds?: number;
  cwd?: string | null;
};

export type MCPListResult = {
  servers: MCPServer[];
  status: MCPServerStatus[];
};

export async function listMCPServers(signal?: AbortSignal): Promise<MCPListResult> {
  return gateway.call("mcp.list", undefined, signal);
}

export async function setMCPServer(id: string, config: MCPServerConfig): Promise<MCPListResult> {
  return gateway.call("mcp.set", { id, config });
}

export async function deleteMCPServer(id: string): Promise<MCPListResult> {
  return gateway.call("mcp.delete", { id });
}

export type AgentUpdate = {
  allow_outside_workdir?: boolean;
  name?: string;
  provider?: string;
  model?: string;
  effort?: ReasoningEffort | null;
  fast_mode?: boolean;
  permission_mode?: PermissionMode;
  pinned?: boolean;
};

export async function updateAgent(agentID: string, changes: AgentUpdate): Promise<Agent> {
  const payload = await gateway.call<{ agent: Agent }>("agents.update", {
    agent_id: agentID,
    ...changes,
  });
  return payload.agent;
}

export async function deleteAgent(agentID: string): Promise<void> {
  await gateway.call("agents.delete", { agent_id: agentID });
}

export async function archiveAgent(agentID: string, archived: boolean): Promise<void> {
  await gateway.call("agents.archive", { agent_id: agentID, archived });
}

export type MessageHit = {
  agent_id: string;
  message_index: number;
  role: string;
  title: string;
  snippet: string;
};

export async function searchConversation(
  query: string,
  options: { archived?: boolean } = {},
  signal?: AbortSignal,
): Promise<{ results: MessageHit[] }> {
  return gateway.call(
    "conversation.search",
    {
      query,
      ...(options.archived === undefined ? {} : { archived: options.archived }),
    },
    signal,
  );
}
