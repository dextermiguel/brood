import { Dialog } from "radix-ui";

import { Button } from "@/components/ui/button";

export type DeleteDialogTarget = {
  kind: "conversation" | "project";
  name: string;
};

export function DeleteDialog({
  target,
  busy,
  onClose,
  onConfirm,
}: {
  target: DeleteDialogTarget | null;
  busy: boolean;
  onClose: () => void;
  onConfirm: () => Promise<void>;
}) {
  const isProject = target?.kind === "project";

  return (
    <Dialog.Root open={Boolean(target)} onOpenChange={(open) => !open && !busy && onClose()}>
      <Dialog.Portal>
        <Dialog.Overlay className="fixed inset-0 z-[90] bg-black/45 backdrop-blur-sm" />
        <Dialog.Content className="fixed left-1/2 top-1/2 z-[100] w-[min(92vw,28rem)] -translate-x-1/2 -translate-y-1/2 rounded-2xl border border-border/70 bg-popover p-5 text-popover-foreground shadow-2xl outline-none">
          <Dialog.Title className="text-base font-semibold">
            {isProject ? "Remove project from Brood?" : "Delete conversation?"}
          </Dialog.Title>
          <Dialog.Description className="mt-2 text-sm leading-6 text-muted-foreground">
            {isProject ? (
              <>
                The project <strong className="font-medium text-foreground">{target?.name}</strong>{" "}
                will be removed from Brood. Nothing is deleted from disk: its conversations will
                be kept under Other sessions, and its working directory will not be changed or
                removed.
              </>
            ) : (
              <>
                The conversation{" "}
                <strong className="font-medium text-foreground">{target?.name}</strong> and its
                durable transcript will be permanently deleted.
              </>
            )}
          </Dialog.Description>

          <div className="mt-6 flex justify-end gap-2">
            <Dialog.Close asChild>
              <Button type="button" variant="ghost" disabled={busy}>
                Cancel
              </Button>
            </Dialog.Close>
            <Button
              type="button"
              variant="destructive"
              disabled={busy}
              onClick={() => void onConfirm()}
            >
              {isProject ? "Remove" : "Delete"}
            </Button>
          </div>
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
