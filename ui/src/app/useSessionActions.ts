import type { ConversationSummary, ReasoningEffort } from "@/api";
import { invalidateConversationList, pilotQueryKeys, usePilotQueryClient } from "@/app/query";
import { usePilotNavigation } from "@/app/runtime";
import { usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { clearDraft, conversationDraftKey } from "@/drafts";
import {
  type AgentUpdate,
  archiveAgent,
  createAgent,
  deleteAgent,
  type PermissionMode as GatewayPermissionMode,
  updateAgent,
} from "@/gateway";

type ConversationSettings = {
  allow_outside_workdir?: boolean;
  provider_id?: string;
  model?: string;
  permission_mode?: import("@/api").PermissionMode | null;
  reasoning_effort?: ReasoningEffort | null;
  reasoning_mode?: import("@/api").ReasoningMode | null;
  fast_mode?: boolean | null;
};

function agentChanges(attributes: ConversationSettings): AgentUpdate {
  const changes: AgentUpdate = {};
  if (attributes.allow_outside_workdir !== undefined) {
    changes.allow_outside_workdir = attributes.allow_outside_workdir;
  }
  if (attributes.provider_id !== undefined) changes.provider = attributes.provider_id;
  if (attributes.model !== undefined) changes.model = attributes.model;
  if (
    attributes.reasoning_effort === null ||
    attributes.reasoning_effort === "low" ||
    attributes.reasoning_effort === "medium" ||
    attributes.reasoning_effort === "high" ||
    attributes.reasoning_effort === "xhigh"
  ) {
    changes.effort = attributes.reasoning_effort;
  }
  if (attributes.fast_mode !== undefined && attributes.fast_mode !== null) {
    changes.fast_mode = attributes.fast_mode;
  }
  const permission = gatewayPermission(attributes.permission_mode);
  if (permission) changes.permission_mode = permission;
  return changes;
}

function gatewayPermission(
  mode: ConversationSettings["permission_mode"],
): GatewayPermissionMode | undefined {
  if (mode === "allow_all" || mode === "approve" || mode === "manual") return mode;
  return undefined;
}

export function useSessionActions() {
  const store = usePilotStoreApi();
  const navigate = usePilotNavigation();
  const queryClient = usePilotQueryClient();

  const create = async () => {
    const state = store.getState();
    state.setCreating(true);
    state.setError("");
    try {
      const { agent } = await createAgent();
      store.getState().selectConversation(agent.id);
      navigate({ kind: "conversation", id: agent.id });
      await invalidateConversationList(queryClient);
      return agent;
    } catch {
      store.getState().setError("Could not create that agent.");
      return null;
    } finally {
      store.getState().setCreating(false);
    }
  };

  const select = (id: string) => {
    store.getState().selectConversation(id);
    navigate({ kind: "conversation", id });
  };

  const openNewSession = () => {
    store.getState().openNewSession();
    navigate({ kind: "index" });
  };

  const rename = async (name: string) => {
    const state = store.getState();
    const target = state.renameTarget;
    if (!target) return;

    state.setManaging(true);
    state.setError("");
    try {
      const agent = await updateAgent(target.id, { name });
      const title = agent.name ?? name;
      queryClient.setQueryData<ConversationSummary[]>(pilotQueryKeys.agents.list, (items) =>
        items?.map((item) => (item.id === target.id ? { ...item, title } : item)),
      );
      const current = store.getState();
      if (current.conversation?.id === target.id) {
        current.setConversation({ ...current.conversation, title });
      }
      current.setRenameTarget(null);
      void invalidateConversationList(queryClient);
    } catch {
      store.getState().setError("Could not rename that agent.");
    } finally {
      store.getState().setManaging(false);
    }
  };

  const remove = async () => {
    const target = store.getState().deleteTarget;
    if (!target) return;
    const id = target.item.id;

    store.getState().setManaging(true);
    store.getState().setError("");
    try {
      await deleteAgent(id);
      clearDraft(conversationDraftKey(id));
      const previous = queryClient.getQueryData<ConversationSummary[]>(pilotQueryKeys.agents.list);
      const remaining = previous?.filter((item) => item.id !== id) ?? [];
      queryClient.setQueryData(pilotQueryKeys.agents.list, remaining);

      const current = store.getState();
      if (current.selectedId === id) {
        const next = remaining.find((item) => !item.archived) ?? remaining[0];
        if (next) {
          current.selectConversation(next.id);
          navigate({ kind: "conversation", id: next.id }, true);
        } else {
          current.openNewSession();
          navigate({ kind: "index" }, true);
        }
      }
      current.setDeleteTarget(null);
      void invalidateConversationList(queryClient);
    } catch {
      store.getState().setError("Could not delete that agent.");
    } finally {
      store.getState().setManaging(false);
    }
  };

  const archive = async (item: ConversationSummary, archived: boolean) => {
    store.getState().setError("");
    try {
      await archiveAgent(item.id, archived);
      queryClient.setQueryData<ConversationSummary[]>(pilotQueryKeys.agents.list, (items) =>
        items?.map((entry) => (entry.id === item.id ? { ...entry, archived } : entry)),
      );
      const current = store.getState();
      if (current.conversation?.id === item.id) {
        current.setConversation({ ...current.conversation, archived });
      }
      void invalidateConversationList(queryClient);
    } catch {
      store
        .getState()
        .setError(archived ? "Could not archive that agent." : "Could not restore that agent.");
    }
  };

  const pin = async (agentId: string, pinned: boolean) => {
    store.getState().setError("");
    try {
      await updateAgent(agentId, { pinned });
      queryClient.setQueryData<ConversationSummary[]>(pilotQueryKeys.agents.list, (items) =>
        items?.map((entry) => (entry.id === agentId ? { ...entry, pinned } : entry)),
      );
      const current = store.getState();
      if (current.conversation?.id === agentId) {
        current.setConversation({ ...current.conversation, pinned });
      }
      void invalidateConversationList(queryClient);
    } catch {
      store
        .getState()
        .setError(pinned ? "Could not pin that agent." : "Could not unpin that agent.");
    }
  };

  const updateSettings = async (attributes: ConversationSettings) => {
    const id = store.getState().selectedId;
    if (!id) return;

    store.getState().setError("");
    try {
      const agent = await updateAgent(id, agentChanges(attributes));
      const current = store.getState();
      if (current.conversation?.id !== id) return;
      current.setConversation({
        ...current.conversation,
        model: agent.model ?? current.conversation.model,
        provider_id: agent.provider ?? current.conversation.provider_id,
        ...(attributes.allow_outside_workdir !== undefined
          ? {
              allow_outside_workdir: agent.allow_outside_workdir ?? false,
            }
          : {}),
        ...(attributes.permission_mode !== undefined
          ? { permission_mode: attributes.permission_mode }
          : {}),
        ...(attributes.reasoning_effort !== undefined
          ? { reasoning_effort: attributes.reasoning_effort }
          : {}),
        ...(attributes.fast_mode === true || attributes.fast_mode === false
          ? { fast_mode: attributes.fast_mode }
          : {}),
      });
    } catch {
      store.getState().setError("Could not update this agent.");
    }
  };

  return { create, select, openNewSession, rename, remove, archive, pin, updateSettings };
}
