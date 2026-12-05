import type { ConversationSummary } from "@/api";

export type AppRouteSelection = { kind: "index" } | { kind: "conversation"; id: string };

export type ProviderModelSelection = {
  provider_id: string;
  model: string;
};

export type RenameTarget = {
  kind: "conversation";
  id: string;
  name: string;
};

export type DeleteTarget = {
  kind: "conversation";
  item: ConversationSummary;
};

export type RegenerateTarget = {
  index: number;
};
