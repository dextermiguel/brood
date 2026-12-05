import { Dialog } from "radix-ui";
import { FormEvent, useEffect, useState } from "react";

import { Button } from "@/components/ui/button";

type RenameTarget = {
  kind: "conversation" | "project";
  name: string;
  workingDir?: string;
};

export function RenameDialog({
  target,
  busy,
  onClose,
  onSave,
}: {
  target: RenameTarget | null;
  busy: boolean;
  onClose: () => void;
  onSave: (name: string) => Promise<void>;
}) {
  const [name, setName] = useState("");

  useEffect(() => setName(target?.name ?? ""), [target]);

  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (!name.trim() || busy) return;
    void onSave(name.trim());
  };

  return (
    <Dialog.Root open={Boolean(target)} onOpenChange={(open) => !open && onClose()}>
      <Dialog.Portal>
        <Dialog.Overlay className="fixed inset-0 z-[90] bg-black/45 backdrop-blur-sm" />
        <Dialog.Content className="fixed left-1/2 top-1/2 z-[100] w-[min(92vw,28rem)] -translate-x-1/2 -translate-y-1/2 rounded-2xl border border-border/70 bg-popover p-5 text-popover-foreground shadow-2xl outline-none">
          <Dialog.Title className="text-base font-semibold">
            Rename {target?.kind === "project" ? "project" : "conversation"}
          </Dialog.Title>
          <Dialog.Description className="mt-1 text-sm text-muted-foreground">
            {target?.kind === "project"
              ? "Only the project name can be changed."
              : "Set a custom title for this conversation."}
          </Dialog.Description>

          <form onSubmit={submit} className="mt-5 space-y-4">
            <label className="block space-y-1.5 text-sm">
              <span>{target?.kind === "project" ? "Project name" : "Conversation name"}</span>
              <input
                autoFocus
                value={name}
                onChange={(event) => setName(event.target.value)}
                className="h-10 w-full rounded-xl border border-input bg-background px-3 text-base outline-none focus:border-ring focus:ring-2 focus:ring-ring/30 sm:text-sm"
              />
            </label>

            {target?.kind === "project" && target.workingDir ? (
              <div className="space-y-1.5 text-sm">
                <span className="block text-muted-foreground">Working directory</span>
                <code className="block overflow-x-auto rounded-xl bg-muted px-3 py-2 text-xs text-foreground">
                  {target.workingDir}
                </code>
              </div>
            ) : null}

            <div className="flex justify-end gap-2">
              <Dialog.Close asChild>
                <Button type="button" variant="ghost" disabled={busy}>
                  Cancel
                </Button>
              </Dialog.Close>
              <Button type="submit" disabled={busy || !name.trim()}>
                Save
              </Button>
            </div>
          </form>
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
