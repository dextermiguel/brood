import { initialProviderModel } from "@/app/model";
import { projectProviderCatalogs } from "@/app/projection";
import type { PilotStoreApi } from "@/app/store/createPilotStore";
import { getDefaults, listModels } from "@/gateway";

export async function refreshCatalog(store: PilotStoreApi) {
  const [models, defaults] = await Promise.all([listModels(), getDefaults()]);
  const providers = projectProviderCatalogs(models);
  store.getState().setProviders(providers);
  store.getState().setConversationDefaults(defaults);
  const selected = initialProviderModel(providers, defaults);
  if (selected) {
    store.getState().setProviderModel(selected);
  } else {
    store.getState().setError("No models are available from the connected providers.");
  }
}
