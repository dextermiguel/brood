import {
  Check,
  Eye,
  EyeOff,
  KeyRound,
  Laptop,
  Moon,
  Palette,
  Plug,
  ShieldCheck,
  Sun,
  X,
} from "lucide-react";
import { Dialog, Switch } from "radix-ui";
import { useEffect, useState } from "react";

import type { ModelSelection, ProviderCatalog } from "@/api";
import { projectProviderCatalogs } from "@/app/projection";
import { getShowThinkingPreference, saveShowThinkingPreference } from "@/appearance";
import { Button } from "@/components/ui/button";
import {
  type AuthProviderStatus,
  type AuthStatus,
  type Defaults,
  deleteAuthCredential,
  deleteMCPServer,
  getAuthStatus,
  getDefaults,
  importAuthCredential,
  listMCPServers,
  listModels,
  type MCPListResult,
  type MCPServer,
  type MCPServerStatus,
  type PermissionMode,
  type ReasoningEffort,
  setAuthCredential,
  setMCPServer,
  updateDefaults,
} from "@/gateway";
import { ModelSelector } from "@/ModelSelector";
import type { ThemePreference } from "@/theme";

function selectionEqual(left: ModelSelection | null, right: ModelSelection | null) {
  return left?.provider_id === right?.provider_id && left?.model === right?.model;
}

function titleCase(value: string) {
  if (value === "xhigh") return "Extra high";
  return value.charAt(0).toUpperCase() + value.slice(1);
}

function actionError(reason: unknown) {
  return reason instanceof Error ? reason.message : String(reason);
}

function ProviderAuthRow({
  provider,
  onAuthChange,
}: {
  provider: AuthProviderStatus;
  onAuthChange: (auth: AuthStatus) => void;
}) {
  const [key, setKey] = useState("");
  const [revealKey, setRevealKey] = useState(false);
  const [setting, setSetting] = useState(!provider.configured);
  const [contents, setContents] = useState("");
  const [confirmingRemove, setConfirmingRemove] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");

  useEffect(() => {
    setSetting(!provider.configured);
    setKey("");
    setRevealKey(false);
    setContents("");
    setConfirmingRemove(false);
  }, [provider.configured]);

  const refresh = async () => {
    onAuthChange(await getAuthStatus());
  };

  const saveKey = async () => {
    setBusy(true);
    setError("");
    try {
      await setAuthCredential(provider.provider, key);
      await refresh();
      setKey("");
      setRevealKey(false);
    } catch (reason) {
      setError(actionError(reason));
    } finally {
      setBusy(false);
    }
  };

  const importLogin = async () => {
    setBusy(true);
    setError("");
    try {
      await importAuthCredential(provider.provider, contents);
      await refresh();
      setContents("");
    } catch (reason) {
      setError(actionError(reason));
    } finally {
      setBusy(false);
    }
  };

  const remove = async () => {
    setBusy(true);
    setError("");
    try {
      await deleteAuthCredential(provider.provider);
      await refresh();
      setConfirmingRemove(false);
    } catch (reason) {
      setError(actionError(reason));
    } finally {
      setBusy(false);
    }
  };

  return (
    <li className="space-y-3 p-3">
      <div className="flex items-center justify-between gap-3">
        <span className="text-sm font-medium">{provider.provider}</span>
        <span className="text-sm text-muted-foreground">
          {provider.configured ? "Configured" : "Not configured"}
        </span>
      </div>
      {error ? (
        <p role="alert" className="text-sm text-destructive">
          {error}
        </p>
      ) : null}
      <div className="flex flex-wrap items-center gap-2">
        {provider.configured && !setting ? (
          <Button
            type="button"
            size="sm"
            variant="outline"
            disabled={busy}
            onClick={() => {
              setSetting(true);
              setConfirmingRemove(false);
            }}
          >
            Set key
          </Button>
        ) : null}
        {provider.configured && !confirmingRemove ? (
          <Button
            type="button"
            size="sm"
            variant="destructive"
            disabled={busy}
            onClick={() => setConfirmingRemove(true)}
          >
            Remove
          </Button>
        ) : null}
        {confirmingRemove ? (
          <>
            <Button
              type="button"
              size="sm"
              variant="ghost"
              disabled={busy}
              onClick={() => setConfirmingRemove(false)}
            >
              Cancel
            </Button>
            <Button
              type="button"
              size="sm"
              variant="destructive"
              disabled={busy}
              onClick={() => void remove()}
            >
              Remove
            </Button>
          </>
        ) : null}
      </div>
      {setting ? (
        <div className="flex flex-wrap items-center gap-2">
          <label className="min-w-0 flex-1">
            <span className="sr-only">Set {provider.provider} key</span>
            <input
              type={revealKey ? "text" : "password"}
              value={key}
              onChange={(event) => setKey(event.target.value)}
              autoComplete="off"
              className="h-9 w-full rounded-lg border border-input bg-background px-3 text-sm outline-none focus:ring-2 focus:ring-ring/40"
            />
          </label>
          <Button
            type="button"
            size="icon-sm"
            variant="ghost"
            aria-label={revealKey ? "Hide key" : "Show key"}
            disabled={busy}
            onClick={() => setRevealKey((visible) => !visible)}
          >
            {revealKey ? <EyeOff /> : <Eye />}
          </Button>
          <Button type="button" size="sm" disabled={busy || !key} onClick={() => void saveKey()}>
            Save
          </Button>
        </div>
      ) : null}
      {provider.importable ? (
        <div className="flex flex-wrap items-start gap-2">
          <label className="min-w-0 flex-1">
            <span className="sr-only">Import {provider.provider} login</span>
            <textarea
              value={contents}
              onChange={(event) => setContents(event.target.value)}
              className="min-h-20 w-full rounded-lg border border-input bg-background px-3 py-2 text-sm outline-none focus:ring-2 focus:ring-ring/40"
            />
          </label>
          <Button
            type="button"
            size="sm"
            variant="outline"
            disabled={busy || !contents}
            onClick={() => void importLogin()}
          >
            Import from local tool
          </Button>
        </div>
      ) : null}
    </li>
  );
}

function parseArgs(value: string) {
  const trimmed = value.trim();
  return trimmed === "" ? [] : trimmed.split(/\s+/);
}

function parseEnv(value: string) {
  const env: Record<string, string> = {};
  for (const line of value.split("\n")) {
    const trimmed = line.trim();
    if (trimmed === "") continue;
    const separator = trimmed.indexOf("=");
    if (separator === -1) return "Environment entries must be key=value pairs.";
    env[trimmed.slice(0, separator)] = trimmed.slice(separator + 1);
  }
  return env;
}

function MCPServerForm({
  initial,
  existingIds,
  onCancel,
  onSaved,
}: {
  initial?: MCPServer;
  existingIds: string[];
  onCancel: () => void;
  onSaved: (listed: MCPListResult) => void;
}) {
  const adding = initial == null;
  const [id, setId] = useState(initial?.id ?? "");
  const [command, setCommand] = useState(initial?.command ?? "");
  const [args, setArgs] = useState(initial ? initial.args.join(" ") : "");
  const [env, setEnv] = useState(initial ? initial.env_keys.map((key) => `${key}=`).join("\n") : "");
  const [timeout, setTimeoutSeconds] = useState(String(initial?.timeout_seconds ?? 30));
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");

  const save = async () => {
    const trimmedId = id.trim();
    if (adding && existingIds.includes(trimmedId)) {
      setError("A server with this id already exists.");
      return;
    }
    const parsedEnv = parseEnv(env);
    if (typeof parsedEnv === "string") {
      setError(parsedEnv);
      return;
    }
    setBusy(true);
    setError("");
    try {
      await setMCPServer(trimmedId, {
        command: command.trim(),
        args: parseArgs(args),
        env: parsedEnv,
        timeout_seconds: Number(timeout),
      });
      onSaved(await listMCPServers());
    } catch (reason) {
      setError(actionError(reason));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="space-y-3">
      {error ? (
        <p role="alert" className="text-sm text-destructive">
          {error}
        </p>
      ) : null}
      {adding ? (
        <label className="block space-y-1">
          <span className="text-sm font-medium">Id</span>
          <input
            value={id}
            onChange={(event) => setId(event.target.value)}
            autoComplete="off"
            aria-label="MCP server id"
            className="h-9 w-full rounded-lg border border-input bg-background px-3 text-sm outline-none focus:ring-2 focus:ring-ring/40"
          />
        </label>
      ) : null}
      <label className="block space-y-1">
        <span className="text-sm font-medium">Command</span>
        <input
          value={command}
          onChange={(event) => setCommand(event.target.value)}
          autoComplete="off"
          aria-label="Command"
          className="h-9 w-full rounded-lg border border-input bg-background px-3 text-sm outline-none focus:ring-2 focus:ring-ring/40"
        />
      </label>
      <label className="block space-y-1">
        <span className="text-sm font-medium">Arguments</span>
        <input
          value={args}
          onChange={(event) => setArgs(event.target.value)}
          autoComplete="off"
          aria-label="Arguments"
          className="h-9 w-full rounded-lg border border-input bg-background px-3 text-sm outline-none focus:ring-2 focus:ring-ring/40"
        />
      </label>
      <label className="block space-y-1">
        <span className="text-sm font-medium">Environment</span>
        <textarea
          value={env}
          onChange={(event) => setEnv(event.target.value)}
          aria-label="Environment"
          className="min-h-20 w-full rounded-lg border border-input bg-background px-3 py-2 text-sm outline-none focus:ring-2 focus:ring-ring/40"
        />
      </label>
      <label className="block space-y-1">
        <span className="text-sm font-medium">Timeout seconds</span>
        <input
          type="number"
          min={1}
          max={600}
          step={1}
          value={timeout}
          onChange={(event) => setTimeoutSeconds(event.target.value)}
          aria-label="Timeout seconds"
          className="h-9 w-full rounded-lg border border-input bg-background px-3 text-sm outline-none focus:ring-2 focus:ring-ring/40"
        />
      </label>
      <div className="flex flex-wrap items-center gap-2">
        <Button type="button" size="sm" variant="ghost" disabled={busy} onClick={onCancel}>
          Cancel
        </Button>
        <Button
          type="button"
          size="sm"
          disabled={busy || (adding && !id.trim()) || !command.trim()}
          onClick={() => void save()}
        >
          Save
        </Button>
      </div>
    </div>
  );
}

function MCPServerRow({
  server,
  status,
  existingIds,
  onChange,
}: {
  server: MCPServer;
  status?: MCPServerStatus;
  existingIds: string[];
  onChange: (listed: MCPListResult) => void;
}) {
  const [editing, setEditing] = useState(false);
  const [confirmingRemove, setConfirmingRemove] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");

  const remove = async () => {
    setBusy(true);
    setError("");
    try {
      await deleteMCPServer(server.id);
      onChange(await listMCPServers());
    } catch (reason) {
      setError(actionError(reason));
    } finally {
      setBusy(false);
    }
  };

  if (editing) {
    return (
      <li className="space-y-3 p-3">
        <MCPServerForm
          initial={server}
          existingIds={existingIds}
          onCancel={() => setEditing(false)}
          onSaved={onChange}
        />
      </li>
    );
  }

  return (
    <li className="space-y-3 p-3">
      <div className="flex items-center justify-between gap-3">
        <span className="min-w-0">
          <span className="block text-sm font-medium">{server.id}</span>
          <span className="mt-0.5 block truncate text-sm text-muted-foreground">
            {[server.command, ...server.args].join(" ")}
          </span>
        </span>
        {status ? (
          <span className="inline-flex shrink-0 items-center gap-1.5 text-sm text-muted-foreground">
            <span
              aria-hidden="true"
              className={`size-2 rounded-full ${
                status.status === "ready"
                  ? "bg-emerald-500"
                  : status.status === "error"
                    ? "bg-destructive"
                    : "bg-muted-foreground"
              }`}
            />
            {status.status}
          </span>
        ) : null}
      </div>
      {error ? (
        <p role="alert" className="text-sm text-destructive">
          {error}
        </p>
      ) : null}
      <div className="flex flex-wrap items-center gap-2">
        <Button
          type="button"
          size="sm"
          variant="outline"
          disabled={busy}
          onClick={() => {
            setEditing(true);
            setConfirmingRemove(false);
          }}
        >
          Edit
        </Button>
        {!confirmingRemove ? (
          <Button
            type="button"
            size="sm"
            variant="destructive"
            disabled={busy}
            onClick={() => setConfirmingRemove(true)}
          >
            Remove
          </Button>
        ) : (
          <>
            <Button
              type="button"
              size="sm"
              variant="ghost"
              disabled={busy}
              onClick={() => setConfirmingRemove(false)}
            >
              Cancel
            </Button>
            <Button
              type="button"
              size="sm"
              variant="destructive"
              disabled={busy}
              onClick={() => void remove()}
            >
              Remove
            </Button>
          </>
        )}
      </div>
    </li>
  );
}

export function SettingsDialog({
  open,
  onClose,
  theme,
  onThemeChange,
  showThinking,
  onShowThinkingChange,
  onModelsSaved,
}: {
  open: boolean;
  onClose: () => void;
  theme?: ThemePreference;
  onThemeChange?: (theme: ThemePreference) => void;
  showThinking?: boolean;
  onShowThinkingChange?: (showThinking: boolean) => void;
  onModelsSaved?: (providers: ProviderCatalog[], defaults: Defaults) => void;
}) {
  const [providers, setProviders] = useState<ProviderCatalog[]>([]);
  const [auth, setAuth] = useState<AuthStatus | null>(null);
  const [mcpServers, setMcpServers] = useState<MCPServer[]>([]);
  const [mcpStatus, setMcpStatus] = useState<MCPServerStatus[]>([]);
  const [addingMcp, setAddingMcp] = useState(false);
  const [defaultModel, setDefaultModel] = useState<ModelSelection | null>(null);
  const [savedDefaultModel, setSavedDefaultModel] = useState<ModelSelection | null>(null);
  const [permissionMode, setPermissionMode] = useState<PermissionMode>("approve");
  const [savedPermissionMode, setSavedPermissionMode] = useState<PermissionMode>("approve");
  const [fastMode, setFastMode] = useState(false);
  const [savedFastMode, setSavedFastMode] = useState(false);
  const [reasoningEffort, setReasoningEffort] = useState<ReasoningEffort | null>(null);
  const [savedReasoningEffort, setSavedReasoningEffort] = useState<ReasoningEffort | null>(null);
  const [loading, setLoading] = useState(true);
  const [savingModels, setSavingModels] = useState(false);
  const [error, setError] = useState("");
  const [modelError, setModelError] = useState("");
  const [modelNotice, setModelNotice] = useState("");
  const [activePanel, setActivePanel] = useState<
    "appearance" | "conversation-defaults" | "auth" | "mcp"
  >("appearance");
  const [localShowThinking, setLocalShowThinking] = useState(getShowThinkingPreference);
  const effectiveShowThinking = showThinking ?? localShowThinking;

  useEffect(() => {
    if (!open) return;

    let active = true;
    setActivePanel("appearance");
    setAddingMcp(false);
    setLoading(true);
    setError("");
    setModelError("");
    setModelNotice("");

    void Promise.all([listModels(), getDefaults(), getAuthStatus(), listMCPServers()])
      .then(([models, defaults, authStatus, mcp]) => {
        if (!active) return;
        const catalogs = projectProviderCatalogs(models);
        setProviders(catalogs);
        const selection =
          defaults.provider && defaults.model
            ? { provider_id: defaults.provider, model: defaults.model }
            : null;
        setDefaultModel(selection);
        setSavedDefaultModel(selection);
        setPermissionMode(defaults.permission_mode);
        setSavedPermissionMode(defaults.permission_mode);
        setFastMode(defaults.fast_mode);
        setSavedFastMode(defaults.fast_mode);
        setReasoningEffort(defaults.effort);
        setSavedReasoningEffort(defaults.effort);
        setAuth(authStatus);
        setMcpServers(mcp.servers);
        setMcpStatus(mcp.status);
      })
      .catch(() => {
        if (active) {
          setError("Could not load settings.");
          setModelError("Could not load model settings.");
        }
      })
      .finally(() => {
        if (active) setLoading(false);
      });

    return () => {
      active = false;
    };
  }, [open]);

  const saveModels = async () => {
    if (!defaultModel) return;
    setSavingModels(true);
    setModelError("");
    setModelNotice("");
    try {
      const settings = await updateDefaults({
        provider: defaultModel.provider_id,
        model: defaultModel.model,
        permission_mode: permissionMode,
        fast_mode: fastMode,
        effort: reasoningEffort,
      });
      const selection =
        settings.provider && settings.model
          ? { provider_id: settings.provider, model: settings.model }
          : defaultModel;
      setDefaultModel(selection);
      setSavedDefaultModel(selection);
      setPermissionMode(settings.permission_mode);
      setSavedPermissionMode(settings.permission_mode);
      setFastMode(settings.fast_mode);
      setSavedFastMode(settings.fast_mode);
      setReasoningEffort(settings.effort);
      setSavedReasoningEffort(settings.effort);
      setModelNotice("Conversation defaults saved.");
      onModelsSaved?.(providers, settings);
    } catch {
      setModelError("Could not save model settings.");
    } finally {
      setSavingModels(false);
    }
  };

  const modelsDirty =
    !selectionEqual(defaultModel, savedDefaultModel) ||
    permissionMode !== savedPermissionMode ||
    fastMode !== savedFastMode ||
    reasoningEffort !== savedReasoningEffort;
  const selectedProvider = providers.find((provider) => provider.id === defaultModel?.provider_id);
  const selectedCatalogModel = selectedProvider?.models.find(
    (model) => model.id === defaultModel?.model,
  );
  const supportedReasoningEfforts = selectedCatalogModel?.reasoning_efforts ?? [];

  return (
    <Dialog.Root
      open={open}
      onOpenChange={(nextOpen) => {
        if (!nextOpen && !savingModels) onClose();
      }}
    >
      <Dialog.Overlay className="absolute inset-0 z-[90] bg-black/45 backdrop-blur-sm" />
      <Dialog.Content className="absolute inset-0 z-[100] flex min-h-0 flex-col overflow-hidden bg-popover text-popover-foreground outline-none sm:inset-auto sm:left-1/2 sm:top-1/2 sm:h-[min(92%,56rem)] sm:w-[min(96%,68rem)] sm:-translate-x-1/2 sm:-translate-y-1/2 sm:rounded-2xl sm:border sm:border-border/70 sm:shadow-2xl">
        <header className="flex shrink-0 items-start gap-4 border-b border-border px-5 py-3 sm:px-6">
          <div className="min-w-0 flex-1">
            <Dialog.Title className="text-lg font-semibold tracking-tight">Settings</Dialog.Title>
            <Dialog.Description className="mt-0.5 text-sm text-muted-foreground">
              Configure appearance and conversation defaults.
            </Dialog.Description>
          </div>
          <Dialog.Close asChild>
            <Button
              type="button"
              size="icon-sm"
              variant="ghost"
              aria-label="Close settings"
              disabled={savingModels}
            >
              <X />
            </Button>
          </Dialog.Close>
        </header>
        <div className="grid min-h-0 flex-1 grid-cols-1 grid-rows-[auto_minmax(0,1fr)] sm:grid-cols-[14rem_minmax(0,1fr)] sm:grid-rows-1">
          <nav
            aria-label="Settings sections"
            className="flex shrink-0 gap-1 overflow-x-auto border-b border-border bg-muted/25 p-3 sm:flex-col sm:overflow-visible sm:border-b-0 sm:border-r sm:p-4"
          >
            <button
              type="button"
              aria-current={activePanel === "appearance" ? "page" : undefined}
              onClick={() => setActivePanel("appearance")}
              className={`flex min-w-max items-start gap-3 rounded-lg px-3 py-2 text-left transition-colors sm:min-w-0 sm:w-full ${
                activePanel === "appearance"
                  ? "bg-background text-foreground shadow-sm"
                  : "text-muted-foreground hover:bg-muted hover:text-foreground"
              }`}
            >
              <Palette aria-hidden="true" className="mt-0.5 size-4 shrink-0" />
              <span className="min-w-0">
                <span className="block text-sm font-medium">Appearance</span>
                <span className="mt-0.5 hidden break-words text-xs text-muted-foreground sm:block">
                  Theme and transcript visibility
                </span>
              </span>
            </button>
            <button
              type="button"
              aria-current={activePanel === "conversation-defaults" ? "page" : undefined}
              onClick={() => setActivePanel("conversation-defaults")}
              className={`flex min-w-max items-start gap-3 rounded-lg px-3 py-2 text-left transition-colors sm:min-w-0 sm:w-full ${
                activePanel === "conversation-defaults"
                  ? "bg-background text-foreground shadow-sm"
                  : "text-muted-foreground hover:bg-muted hover:text-foreground"
              }`}
            >
              <ShieldCheck aria-hidden="true" className="mt-0.5 size-4 shrink-0" />
              <span className="min-w-0">
                <span className="block text-sm font-medium">Conversation defaults</span>
                <span className="mt-0.5 hidden break-words text-xs text-muted-foreground sm:block">
                  Model and permission review
                </span>
              </span>
            </button>
            <button
              type="button"
              aria-current={activePanel === "auth" ? "page" : undefined}
              onClick={() => setActivePanel("auth")}
              className={`flex min-w-max items-start gap-3 rounded-lg px-3 py-2 text-left transition-colors sm:min-w-0 sm:w-full ${
                activePanel === "auth"
                  ? "bg-background text-foreground shadow-sm"
                  : "text-muted-foreground hover:bg-muted hover:text-foreground"
              }`}
            >
              <KeyRound aria-hidden="true" className="mt-0.5 size-4 shrink-0" />
              <span className="min-w-0">
                <span className="block text-sm font-medium">Providers</span>
                <span className="mt-0.5 hidden break-words text-xs text-muted-foreground sm:block">
                  Connected credentials
                </span>
              </span>
            </button>
            <button
              type="button"
              aria-current={activePanel === "mcp" ? "page" : undefined}
              onClick={() => setActivePanel("mcp")}
              className={`flex min-w-max items-start gap-3 rounded-lg px-3 py-2 text-left transition-colors sm:min-w-0 sm:w-full ${
                activePanel === "mcp"
                  ? "bg-background text-foreground shadow-sm"
                  : "text-muted-foreground hover:bg-muted hover:text-foreground"
              }`}
            >
              <Plug aria-hidden="true" className="mt-0.5 size-4 shrink-0" />
              <span className="min-w-0">
                <span className="block text-sm font-medium">MCP</span>
                <span className="mt-0.5 hidden break-words text-xs text-muted-foreground sm:block">
                  Local MCP servers
                </span>
              </span>
            </button>
          </nav>
          <div className="min-h-0 overflow-y-auto px-4 py-4 sm:px-6 sm:py-5">
            {error ? (
              <p role="alert" className="mb-4 rounded-lg bg-destructive/10 px-3 py-2 text-sm text-destructive">
                {error}
              </p>
            ) : null}

            <section
              aria-labelledby="appearance-heading"
              className={activePanel === "appearance" ? "space-y-4" : "hidden"}
            >
              <div>
                <h2 id="appearance-heading" className="text-base font-semibold">
                  Appearance
                </h2>
                <p className="mt-0.5 text-sm text-muted-foreground">
                  Choose how Brood looks and which progress details appear in conversation
                  transcripts.
                </p>
              </div>

              <div className="overflow-hidden rounded-xl border border-border bg-card">
                <div className="flex items-center justify-between gap-4 p-3">
                  <div>
                    <h3 className="flex items-center gap-2 text-sm font-medium">
                      <Palette aria-hidden="true" className="size-4" /> Theme
                    </h3>
                    <p className="mt-0.5 text-sm text-muted-foreground">
                      Use the light, dark, or system color scheme.
                    </p>
                  </div>
                  <div
                    className="grid shrink-0 grid-cols-3 rounded-lg border border-border bg-muted/40 p-1"
                    role="radiogroup"
                    aria-label="Theme"
                  >
                    {(
                      [
                        { value: "light", label: "Light", icon: Sun },
                        { value: "dark", label: "Dark", icon: Moon },
                        { value: "system", label: "System", icon: Laptop },
                      ] as const
                    ).map((option) => {
                      const Icon = option.icon;
                      const selected = (theme ?? "system") === option.value;

                      return (
                        <button
                          key={option.value}
                          type="button"
                          role="radio"
                          aria-checked={selected}
                          aria-label={`Use ${option.label} theme`}
                          onClick={() => onThemeChange?.(option.value)}
                          className="relative flex size-9 items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-background hover:text-foreground aria-checked:bg-background aria-checked:text-foreground aria-checked:shadow-sm"
                        >
                          <Icon aria-hidden="true" className="size-4" />
                          {selected ? (
                            <Check
                              aria-hidden="true"
                              className="absolute bottom-0.5 right-0.5 size-2.5"
                            />
                          ) : null}
                        </button>
                      );
                    })}
                  </div>
                </div>
                <label className="flex items-center justify-between gap-4 border-t border-border p-3">
                  <span className="min-w-0">
                    <span className="flex items-center gap-2 text-sm font-medium">
                      <Eye aria-hidden="true" className="size-4" /> Show thinking
                    </span>
                    <span className="mt-0.5 block text-sm text-muted-foreground">
                      Display model reasoning in the transcript. When hidden, adjacent tool calls
                      are grouped together.
                    </span>
                  </span>
                  <Switch.Root
                    checked={effectiveShowThinking}
                    onCheckedChange={(value) => {
                      setLocalShowThinking(value);
                      saveShowThinkingPreference(value);
                      onShowThinkingChange?.(value);
                    }}
                    aria-label="Show thinking"
                    className="relative h-6 w-11 shrink-0 rounded-full bg-input transition-colors data-[state=checked]:bg-primary"
                  >
                    <Switch.Thumb className="block size-5 translate-x-0.5 rounded-full bg-background shadow-sm transition-transform data-[state=checked]:translate-x-[1.375rem]" />
                  </Switch.Root>
                </label>
              </div>
            </section>

            <section
              aria-labelledby="conversation-defaults-heading"
              className={activePanel === "conversation-defaults" ? "space-y-4" : "hidden"}
            >
              <div>
                <h2 id="conversation-defaults-heading" className="text-base font-semibold">
                  Conversation defaults
                </h2>
                <p className="mt-0.5 text-sm text-muted-foreground">
                  Applied to new conversations. Existing conversations keep their own model.
                </p>
              </div>

              {modelError ? (
                <p
                  role="alert"
                  className="rounded-lg bg-destructive/10 px-3 py-2 text-sm text-destructive"
                >
                  {modelError}
                </p>
              ) : null}
              {modelNotice ? (
                <p
                  role="status"
                  className="rounded-lg bg-emerald-500/10 px-3 py-2 text-sm text-emerald-700 dark:text-emerald-300"
                >
                  {modelNotice}
                </p>
              ) : null}

              <div className="overflow-hidden rounded-xl border border-border bg-card">
                <div className="grid gap-3 p-3 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center">
                  <div>
                    <h3 className="text-sm font-medium">Default model</h3>
                    <p className="mt-0.5 text-sm text-muted-foreground">
                      Used when a new conversation starts without an explicit model choice.
                    </p>
                  </div>
                  <ModelSelector
                    providers={providers}
                    value={defaultModel}
                    onChange={(selection) => {
                      setDefaultModel(selection);
                      setModelNotice("");
                    }}
                    label="Choose default model"
                    description="This model is selected for ordinary new conversations."
                    side="bottom"
                    align="end"
                    contentClassName="z-[120]"
                    className="h-9 justify-between rounded-lg border border-input bg-background px-3 text-sm sm:w-56"
                  />
                </div>

                {supportedReasoningEfforts.length > 0 ? (
                  <label className="grid gap-2 border-t border-border p-3 text-sm font-medium sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center sm:gap-3">
                    Reasoning effort
                    <select
                      aria-label="Default reasoning effort"
                      value={reasoningEffort ?? ""}
                      onChange={(event) => {
                        setReasoningEffort((event.target.value || null) as ReasoningEffort | null);
                        setModelNotice("");
                      }}
                      className="h-9 rounded-lg border border-input bg-background px-3 font-normal outline-none focus:ring-2 focus:ring-ring/40 sm:w-56"
                    >
                      <option value="">Provider default</option>
                      {supportedReasoningEfforts.map((effort) => (
                        <option key={effort} value={effort}>
                          {titleCase(effort)}
                        </option>
                      ))}
                    </select>
                  </label>
                ) : null}

                <label className="flex items-center justify-between gap-4 border-t border-border p-3">
                  <span className="min-w-0">
                    <span className="block text-sm font-medium">Fast mode by default</span>
                    <span className="mt-0.5 block text-sm text-muted-foreground">
                      Start new conversations with priority processing when the selected provider
                      supports it.
                    </span>
                  </span>
                  <Switch.Root
                    checked={fastMode}
                    onCheckedChange={(value) => {
                      setFastMode(value);
                      setModelNotice("");
                    }}
                    aria-label="Fast mode by default"
                    className="relative h-6 w-11 shrink-0 rounded-full bg-input transition-colors data-[state=checked]:bg-primary"
                  >
                    <Switch.Thumb className="block size-5 translate-x-0.5 rounded-full bg-background shadow-sm transition-transform data-[state=checked]:translate-x-[1.375rem]" />
                  </Switch.Root>
                </label>
              </div>

              <div className="space-y-2">
                <div>
                  <h3 className="text-xs font-medium uppercase tracking-wide text-muted-foreground">
                    Permission review
                  </h3>
                  <p className="mt-0.5 text-sm text-muted-foreground">
                    The permission-review mode new conversations start with.
                  </p>
                </div>
                <div role="radiogroup" aria-label="Permission mode" className="grid gap-2 sm:grid-cols-3">
                  {(
                    [
                      {
                        value: "allow_all" as const,
                        label: "Allow all",
                        description: "Run review-worthy evaluations without asking.",
                      },
                      {
                        value: "approve" as const,
                        label: "Approve for me",
                        description: "TypeSafe reviews each review-worthy evaluation.",
                      },
                      {
                        value: "manual" as const,
                        label: "Manual",
                        description: "Ask before each review-worthy evaluation.",
                      },
                    ] as const
                  ).map((option) => (
                    <label
                      key={option.value}
                      className={`cursor-pointer rounded-lg border p-3 transition-colors ${
                        permissionMode === option.value
                          ? option.value === "allow_all"
                            ? "border-destructive bg-destructive/10"
                            : "border-primary bg-primary/5"
                          : "border-border bg-card hover:bg-muted/40"
                      }`}
                    >
                      <span className="flex items-start gap-2.5">
                        <input
                          type="radio"
                          name="permission-mode"
                          value={option.value}
                          checked={permissionMode === option.value}
                          onChange={() => {
                            setPermissionMode(option.value);
                            setModelNotice("");
                          }}
                          className="mt-0.5"
                        />
                        <span>
                          <span
                            className={`block text-sm font-medium ${option.value === "allow_all" ? "text-destructive" : ""}`}
                          >
                            {option.label}
                          </span>
                          <span className="mt-0.5 block text-xs text-muted-foreground">
                            {option.description}
                          </span>
                        </span>
                      </span>
                    </label>
                  ))}
                </div>
              </div>

              <div className="flex justify-end">
                <Button
                  type="button"
                  onClick={() => void saveModels()}
                  disabled={loading || savingModels || !modelsDirty || !defaultModel}
                >
                  {savingModels ? "Saving…" : "Save conversation defaults"}
                </Button>
              </div>
            </section>

            <section
              aria-labelledby="auth-heading"
              className={activePanel === "auth" ? "space-y-4" : "hidden"}
            >
              <div>
                <h2 id="auth-heading" className="text-base font-semibold">
                  Providers
                </h2>
                <p className="mt-0.5 text-sm text-muted-foreground">
                  Credentials already configured for this gateway.
                </p>
              </div>
              <div className="overflow-hidden rounded-xl border border-border bg-card">
                {loading ? (
                  <p role="status" className="p-4 text-sm text-muted-foreground">
                    Loading settings…
                  </p>
                ) : auth?.providers.length ? (
                  <ul className="divide-y divide-border">
                    {auth.providers.map((provider) => (
                      <ProviderAuthRow
                        key={provider.provider}
                        provider={provider}
                        onAuthChange={setAuth}
                      />
                    ))}
                  </ul>
                ) : (
                  <p className="p-4 text-sm text-muted-foreground">No providers reported.</p>
                )}
              </div>
            </section>

            <section
              aria-labelledby="mcp-heading"
              className={activePanel === "mcp" ? "space-y-4" : "hidden"}
            >
              <div>
                <h2 id="mcp-heading" className="text-base font-semibold">
                  MCP
                </h2>
                <p className="mt-0.5 text-sm text-muted-foreground">
                  Servers configured in this gateway's mcp.json.
                </p>
              </div>
              <div className="overflow-hidden rounded-xl border border-border bg-card">
                {loading ? (
                  <p role="status" className="p-4 text-sm text-muted-foreground">
                    Loading settings…
                  </p>
                ) : (
                  <ul className="divide-y divide-border">
                    {mcpServers.map((server) => (
                      <MCPServerRow
                        key={server.id}
                        server={server}
                        status={mcpStatus.find((entry) => entry.id === server.id)}
                        existingIds={mcpServers.map((entry) => entry.id)}
                        onChange={(listed) => {
                          setMcpServers(listed.servers);
                          setMcpStatus(listed.status);
                          setAddingMcp(false);
                        }}
                      />
                    ))}
                    {addingMcp ? (
                      <li className="p-3">
                        <MCPServerForm
                          existingIds={mcpServers.map((entry) => entry.id)}
                          onCancel={() => setAddingMcp(false)}
                          onSaved={(listed) => {
                            setMcpServers(listed.servers);
                            setMcpStatus(listed.status);
                            setAddingMcp(false);
                          }}
                        />
                      </li>
                    ) : (
                      <li className="p-3">
                        <Button type="button" size="sm" onClick={() => setAddingMcp(true)}>
                          Add server
                        </Button>
                      </li>
                    )}
                  </ul>
                )}
              </div>
            </section>
          </div>
        </div>
      </Dialog.Content>
    </Dialog.Root>
  );
}
