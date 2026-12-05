import { Dialog } from "radix-ui";

import type { RegenerateTarget } from "@/app/types";
import { Button } from "@/components/ui/button";

export function RegenerateDialog({
  target,
  busy,
  onClose,
  onConfirm,
}: {
  target: RegenerateTarget | null;
  busy: boolean;
  onClose: () => void;
  onConfirm: () => Promise<void>;
}) {
  return (
    <Dialog.Root
      open={Boolean(target)}
      onOpenChange={(nextOpen) => !nextOpen && !busy && onClose()}
    >
      <Dialog.Portal>
        <Dialog.Overlay className="fixed inset-0 z-[90] bg-black/45 backdrop-blur-sm" />
        <Dialog.Content className="fixed left-1/2 top-1/2 z-[100] w-[min(92vw,32rem)] -translate-x-1/2 -translate-y-1/2 rounded-2xl border border-border/70 bg-popover p-5 text-popover-foreground shadow-2xl outline-none">
          <Dialog.Title className="text-base font-semibold">Rewind to this message</Dialog.Title>
          <Dialog.Description className="mt-2 text-sm leading-6 text-muted-foreground">
            Brood forks a new conversation from the prompt before this reply. Everything after it
            starts fresh; the existing conversation is preserved.
          </Dialog.Description>

          <div className="mt-6 flex justify-end gap-2">
            <Dialog.Close asChild>
              <Button type="button" variant="ghost" disabled={busy}>
                Cancel
              </Button>
            </Dialog.Close>
            <Button type="button" disabled={busy} onClick={() => void onConfirm()}>
              Regenerate
            </Button>
          </div>
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
