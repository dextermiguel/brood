export type Attachment = {
  name: string;
  media_type: string;
  data: string;
};

export type ToolAttachment = {
  path: string;
  media_type: string;
  sha256: string;
};

export type Message = {
  id?: string;
  role: "user" | "assistant";
  text: string;
  system_kind?: string | null;
  attachments?: Attachment[];
  created_at: number;
  optimistic?: boolean;
};

export type Continuation = {
  kind: "compaction" | "branch" | string;
  source_conversation_id: string;
  source_through_message_id: string | null;
  summary: string | null;
  created_at: number | null;
  model: string | null;
  earlier_message_count: number;
};

export type DiffLine = {
  kind: "context" | "removed" | "added";
  text: string;
};

export type DiffHunk = {
  start_line: number;
  lines: DiffLine[];
  truncated: boolean;
};

export type DiffFile = {
  path: string;
  status: string;
  added: number;
  removed: number;
  hunks: DiffHunk[];
  truncated: boolean;
};

export type Todo = {
  id: string;
  content: string;
  status: "pending" | "in_progress" | "completed";
  priority: "high" | "medium" | "low";
};

export type AskOption = {
  label: string;
  value: string;
  description?: string | null;
  recommended?: boolean;
};

export type TimelineItem =
  | {
      type: "message";
      id?: string;
      role: "user" | "assistant";
      text: string;
      system_kind?: string | null;
      attachments?: Attachment[];
      created_at: number;
    }
  | { type: "reasoning"; text: string }
  | { type: "todo_update"; todos: Todo[] }
  | {
      type: "tool_call";
      id: string;
      code: string;
      description?: string | null;
      output?: string;
    }
  | {
      type: "tool_result";
      tool_call_id: string;
      text: string | null;
      text_bytes: number;
      is_error: boolean;
      diffs?: DiffFile[];
      attachments?: ToolAttachment[];
    }
  | {
      type: "ask_requested";
      question: string;
      mode: "single" | "multi";
      options: AskOption[];
      notes?: string | null;
    }
  | { type: "permission_requested"; prompt: string }
  | {
      type: "ask_resolved";
      ask_id: string;
      answer: string | null;
    }
  | {
      type: "ask_answered";
      ask_id: string;
      question: string;
      mode: "single" | "multi";
      options: AskOption[];
      answer: string | null;
      notes?: string | null;
    }
  | { type: "notice"; text: string }
  | {
      type: "compaction_boundary";
      kind: string;
      parent_id: string;
      summary: string | null;
      earlier_message_count: number;
    };

export type ConversationSummary = {
  archived: boolean;
  pinned?: boolean;
  generation?: number;
  id: string;
  last_assistant_message_id?: string | null;
  parent_id?: string | null;
  title: string;
  model: string;
  provider_id: string | null;
  project_id: string | null;
  running: boolean;
  waiting?: boolean;
  awaiting?: boolean;
  thread_id?: string;
  working_dir: string;
  updated_at: number;
};

export type Conversation = {
  archived: boolean;
  pinned?: boolean;
  continuation?: Continuation | null;
  allow_outside_workdir?: boolean;
  fast_mode?: boolean;
  permission_mode?: PermissionMode | null;
  reasoning_effort?: ReasoningEffort | null;
  reasoning_mode?: ReasoningMode | null;
  generation?: number;
  id: string;
  model: string;
  model_info?: ModelInfo;
  parent_id?: string | null;
  provider_id: string | null;
  project_id: string | null;
  thread_id?: string;
  title: string;
  working_dir: string;
  messages: Message[];
  timeline?: TimelineItem[];
  context_timeline?: TimelineItem[];
  context_usage?: ContextUsageSnapshot;
  queued_messages?: QueuedMessage[];
  inbox_events?: InboxEvent[];
  queue_paused?: boolean;
  pending_manual_approvals?: ManualApproval[];
};

export type ContextUsageSnapshot = {
  model: string;
  limit_tokens: number | null;
  used_tokens: number | null;
  remaining_tokens: number | null;
  ratio: number | null;
  percent: number | null;
};

export type QueuedMessage = {
  id: string;
  text: string;
  status: "queued" | "sending" | "failed";
};

export type InboxEvent = {
  id: string;
  kind: string;
  text: string;
  status: "pending";
  created_at: number;
};

export type ConversationSelection = {
  provider_id?: string;
  model?: string;
  permission_mode?: PermissionMode | null;
  reasoning_effort?: ReasoningEffort | null;
  reasoning_mode?: ReasoningMode | null;
  fast_mode?: boolean | null;
};

export type ReasoningEffort = "low" | "medium" | "high" | "xhigh" | "max";
export type ReasoningMode = "standard" | "pro";

export type ProviderModel = {
  id: string;
  name: string;
  description: string | null;
  context_limit?: number | null;
  reasoning_efforts?: ReasoningEffort[];
  reasoning_modes?: ReasoningMode[];
  fast_mode?: boolean;
  vision?: boolean;
};

export type ProviderCatalog = {
  id: string;
  name: string;
  product: string | null;
  models: ProviderModel[];
};

export type ModelSelection = { provider_id: string; model: string };

export type PermissionMode = "allow_all" | "approve" | "manual";

export type ManualApproval = {
  reason?: string;
  call_id: string;
  tool: string;
  description: string;
  source: string;
};

export type ManualApprovalDecision = "allow" | "deny";

export { resolveManualApproval } from "@/gateway";

export type ModelInfo = {
  provider?: string;
  product?: string;
  model: string;
  reasoning_effort?: string;
  service_tier?: string;
};

export type FileEntry = {
  name: string;
  path: string;
  type: "directory" | "file";
  ignored: boolean;
};

export type DirectoryListing = {
  path: string;
  entries: FileEntry[];
};

export type FileContent = {
  path: string;
  kind: "text" | "image";
  content: string;
  mime?: string;
  truncated: boolean;
  bytes: number;
};

export type { MessageHit } from "@/gateway";
