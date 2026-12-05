type Listener = (event: Event) => void;

function resolveReply(result: unknown, params?: Record<string, unknown>): unknown {
  return typeof result === "function"
    ? (result as (params?: Record<string, unknown>) => unknown)(params)
    : result;
}

function takeReply(method: string, params?: Record<string, unknown>): unknown {
  const queued = MockWebSocket.replies.get(method);
  if (!queued || queued.length === 0) {
    return method === "agents.list" ? { agents: [] } : {};
  }

  if (method === "conversation.get") {
    const agentId = params?.agent_id;
    const match = queued.find((item) => conversationAgentId(item) === agentId);
    if (match) return match;
  }

  if (method === "project.file.read") {
    const path = params?.path;
    const match = queued.find((item) => filePath(item) === path);
    if (match) return match;
  }

  return queued.shift() ?? {};
}

function conversationAgentId(item: unknown): string | undefined {
  if (!item || typeof item !== "object" || !("conversation" in item)) return undefined;
  const conversation = item.conversation;
  if (!conversation || typeof conversation !== "object" || !("agent_id" in conversation)) {
    return undefined;
  }
  return typeof conversation.agent_id === "string" ? conversation.agent_id : undefined;
}

function filePath(item: unknown): string | undefined {
  if (!item || typeof item !== "object" || !("file" in item)) return undefined;
  const file = item.file;
  if (!file || typeof file !== "object" || !("path" in file)) return undefined;
  return typeof file.path === "string" ? file.path : undefined;
}

export class MockWebSocket {
  static instances: MockWebSocket[] = [];
  static shouldOpen = true;
  static authenticationRequired = false;
  static replies = new Map<string, unknown[]>();
  static holdReplies = false;
  static CONNECTING = 0;
  static OPEN = 1;
  static CLOSING = 2;
  static CLOSED = 3;

  url: string;
  readyState = MockWebSocket.CONNECTING;
  sent: unknown[] = [];
  private listeners = new Map<string, Set<Listener>>();

  constructor(url: string | URL) {
    this.url = String(url);
    MockWebSocket.instances.push(this);
    queueMicrotask(() => {
      if (!MockWebSocket.shouldOpen) {
        this.emit("error", new Event("error"));
        this.close(1006, "connection unavailable");
        return;
      }
      this.readyState = MockWebSocket.OPEN;
      this.emit("open", new Event("open"));
      this.emitProtocol({
        type: "event",
        event: MockWebSocket.authenticationRequired ? "authentication.required" : "ready",
        protocol_version: 2,
        server_version: "test",
      });
    });
  }

  static respond(method: string, result: unknown) {
    const queued = MockWebSocket.replies.get(method) ?? [];
    queued.push(result);
    MockWebSocket.replies.set(method, queued);
  }

  addEventListener(type: string, listener: EventListenerOrEventListenerObject) {
    const callback =
      typeof listener === "function" ? listener : listener.handleEvent.bind(listener);
    const bucket = this.listeners.get(type) ?? new Set();
    bucket.add(callback);
    this.listeners.set(type, bucket);
  }

  removeEventListener(type: string, listener: EventListenerOrEventListenerObject) {
    if (typeof listener === "function") this.listeners.get(type)?.delete(listener);
  }

  send(data: string | ArrayBufferLike | Blob | ArrayBufferView) {
    if (typeof data !== "string") return;
    const message = JSON.parse(data) as {
      type: string;
      id?: string;
      method?: string;
      params?: Record<string, unknown>;
    };
    this.sent.push(message);
    if (message.type === "authenticate") {
      MockWebSocket.authenticationRequired = false;
      queueMicrotask(() =>
        this.emitProtocol({
          type: "event",
          event: "ready",
          protocol_version: 2,
          server_version: "test",
        }),
      );
      return;
    }
    if (message.type !== "request" || !message.id || !message.method) return;
    if (MockWebSocket.holdReplies) return;
    if (message.method === "session.scope") {
      queueMicrotask(() =>
        this.emitProtocol({
          type: "response",
          id: message.id,
          result: { project_root: message.params?.root ?? null },
        }),
      );
      return;
    }
    const result = resolveReply(takeReply(message.method, message.params), message.params);
    queueMicrotask(() => this.emitProtocol({ type: "response", id: message.id, result }));
  }

  close(code = 1000, reason = "") {
    if (this.readyState === MockWebSocket.CLOSED) return;
    this.readyState = MockWebSocket.CLOSED;
    this.emit("close", new CloseEvent("close", { code, reason }));
  }

  fail() {
    MockWebSocket.shouldOpen = false;
    this.emit("error", new Event("error"));
    this.close(1006, "connection lost");
  }

  emitProtocol(payload: unknown) {
    this.emit("message", new MessageEvent("message", { data: JSON.stringify(payload) }));
  }

  private emit(type: string, event: Event) {
    this.listeners.get(type)?.forEach((listener) => listener(event));
  }
}

export function installWebSocket(open = true) {
  MockWebSocket.shouldOpen = open;
  MockWebSocket.holdReplies = false;
  MockWebSocket.replies.clear();
  if (
    globalThis.WebSocket === (MockWebSocket as unknown as typeof WebSocket) &&
    MockWebSocket.instances.length
  ) {
    return;
  }
  MockWebSocket.instances = [];
  globalThis.WebSocket = MockWebSocket as unknown as typeof WebSocket;
}
