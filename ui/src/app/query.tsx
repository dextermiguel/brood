import {
  QueryClient,
  type QueryClientConfig,
  QueryClientProvider,
  queryOptions,
  useQuery,
  useQueryClient,
} from "@tanstack/react-query";
import { type ReactNode, useState } from "react";

import type { ConversationSummary } from "@/api";
import { projectRosterEntry } from "@/app/projection";
import { listAgents } from "@/gateway";

export const pilotQueryKeys = {
  agents: {
    all: ["agents"] as const,
    list: ["agents", "list"] as const,
  },
};

export function createPilotQueryClient(config: QueryClientConfig = {}) {
  const { defaultOptions, ...rest } = config;

  return new QueryClient({
    ...rest,
    defaultOptions: {
      queries: {
        refetchOnWindowFocus: false,
        retry: false,
        ...defaultOptions?.queries,
      },
      mutations: {
        retry: false,
        ...defaultOptions?.mutations,
      },
    },
  });
}

export function PilotQueryProvider({ children }: { children: ReactNode }) {
  const [queryClient] = useState(() => createPilotQueryClient());
  return <QueryClientProvider client={queryClient}>{children}</QueryClientProvider>;
}

export function agentRosterOptions() {
  return queryOptions({
    queryKey: pilotQueryKeys.agents.list,
    queryFn: async ({ signal }) => {
      const agents = await listAgents(signal);
      return agents.map(projectRosterEntry);
    },
    staleTime: 0,
  });
}

export function useConversationListQuery() {
  return useQuery(agentRosterOptions());
}

export function useConversationSummaries(): ConversationSummary[] {
  return useConversationListQuery().data ?? [];
}

export function useSelectedConversationSummary(selectedId: string | null) {
  const conversations = useConversationSummaries();
  return conversations.find((conversation) => conversation.id === selectedId) ?? null;
}

export function usePilotQueryClient() {
  return useQueryClient();
}

export async function refreshConversationList(queryClient: QueryClient) {
  await queryClient.refetchQueries({ queryKey: pilotQueryKeys.agents.list });
}

export function invalidateConversationList(queryClient: QueryClient) {
  return queryClient.invalidateQueries({
    queryKey: pilotQueryKeys.agents.list,
  });
}
