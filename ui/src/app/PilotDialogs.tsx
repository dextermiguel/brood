import { usePilotStore } from "@/app/store/PilotStoreProvider";
import { useRegenerationAction } from "@/app/useRegenerationAction";
import { useSessionActions } from "@/app/useSessionActions";
import { DeleteDialog } from "@/DeleteDialog";
import { RegenerateDialog } from "@/RegenerateDialog";
import { RenameDialog } from "@/RenameDialog";
import { SettingsDialog } from "@/SettingsDialog";
import { useTheme } from "@/theme";

export function PilotDialogs() {
  const settingsOpen = usePilotStore((state) => state.settingsOpen);
  const showThinking = usePilotStore((state) => state.showThinking);
  const renameTarget = usePilotStore((state) => state.renameTarget);
  const deleteTarget = usePilotStore((state) => state.deleteTarget);
  const regenerateTarget = usePilotStore((state) => state.regenerateTarget);
  const managing = usePilotStore((state) => state.managing);
  const setProviders = usePilotStore((state) => state.setProviders);
  const setProviderModel = usePilotStore((state) => state.setProviderModel);
  const setConversationDefaults = usePilotStore((state) => state.setConversationDefaults);
  const setSettingsOpen = usePilotStore((state) => state.setSettingsOpen);
  const setShowThinking = usePilotStore((state) => state.setShowThinking);
  const setRenameTarget = usePilotStore((state) => state.setRenameTarget);
  const setDeleteTarget = usePilotStore((state) => state.setDeleteTarget);
  const setRegenerateTarget = usePilotStore((state) => state.setRegenerateTarget);
  const sessions = useSessionActions();
  const confirmRegeneration = useRegenerationAction();
  const { theme, setTheme } = useTheme();

  return (
    <>
      <SettingsDialog
        open={settingsOpen}
        onClose={() => setSettingsOpen(false)}
        theme={theme}
        onThemeChange={setTheme}
        showThinking={showThinking}
        onShowThinkingChange={setShowThinking}
        onModelsSaved={(modelProviders, defaults) => {
          setProviders(modelProviders);
          if (defaults.provider && defaults.model) {
            setProviderModel({ provider_id: defaults.provider, model: defaults.model });
          }
          setConversationDefaults(defaults);
        }}
      />
      <RegenerateDialog
        target={regenerateTarget}
        busy={managing}
        onClose={() => setRegenerateTarget(null)}
        onConfirm={confirmRegeneration}
      />
      <RenameDialog
        target={renameTarget}
        busy={managing}
        onClose={() => setRenameTarget(null)}
        onSave={sessions.rename}
      />
      <DeleteDialog
        target={
          deleteTarget
            ? {
                kind: deleteTarget.kind,
                name: deleteTarget.item.title,
              }
            : null
        }
        busy={managing}
        onClose={() => setDeleteTarget(null)}
        onConfirm={sessions.remove}
      />
    </>
  );
}
