import { Check, ShieldCheck } from "lucide-react";
import { Popover } from "radix-ui";
import { useState } from "react";

import type { PermissionMode } from "@/api";
import { Button } from "@/components/ui/button";

const options: Array<{
  value: PermissionMode;
  label: string;
  description: string;
}> = [
  {
    value: "allow_all",
    label: "Allow all",
    description: "Run review-worthy evaluations without asking.",
  },
  {
    value: "approve",
    label: "Approve for me",
    description: "TypeSafe reviews each review-worthy evaluation.",
  },
  {
    value: "manual",
    label: "Manual",
    description: "Ask before each review-worthy evaluation.",
  },
];

function optionFor(mode: PermissionMode | null | undefined) {
  return options.find((option) => option.value === mode) ?? options[0];
}

export function PermissionModeMenu({
  mode,
  onChange,
  allowOutsideWorkdir = false,
  onAllowOutsideWorkdirChange,
}: {
  mode: PermissionMode | null | undefined;
  onChange: (mode: PermissionMode) => void | Promise<void>;
  allowOutsideWorkdir?: boolean;
  onAllowOutsideWorkdirChange?: (allow: boolean) => void | Promise<void>;
}) {
  const [updatingScope, setUpdatingScope] = useState(false);
  const selected = optionFor(mode);

  return (
    <Popover.Root>
      <Popover.Trigger asChild>
        <Button
          type="button"
          size="sm"
          variant="ghost"
          aria-label={`Permission review, current ${selected.label}`}
          className="gap-1.5 px-2 text-muted-foreground hover:text-foreground"
        >
          <ShieldCheck className="size-4" aria-hidden="true" />
          <span className="hidden sm:inline">{selected.label}</span>
        </Button>
      </Popover.Trigger>
      <Popover.Portal>
        <Popover.Content
          align="end"
          side="top"
          sideOffset={8}
          aria-label="Permission review"
          className="z-[80] w-[min(92vw,19rem)] rounded-lg border border-border/70 bg-popover p-1 text-sm text-popover-foreground shadow-xl outline-none"
        >
          <div className="px-2.5 pb-2 pt-1">
            <p className="text-sm font-medium text-foreground">Permission review</p>
            <p className="text-xs text-muted-foreground">
              Controls tool approval for this conversation only.
            </p>
          </div>
          {options.map((option) => {
            const isSelected = option.value === selected.value;

            return (
              <button
                key={option.value}
                type="button"
                aria-pressed={isSelected}
                onClick={() => void onChange(option.value)}
                className="flex w-full items-start gap-2 rounded-md px-2.5 py-2 text-left outline-none hover:bg-accent hover:text-accent-foreground focus-visible:bg-accent"
              >
                <ShieldCheck
                  className="mt-0.5 size-4 shrink-0 text-muted-foreground"
                  aria-hidden="true"
                />
                <span className="min-w-0 flex-1">
                  <span className="block font-medium">{option.label}</span>
                  <span className="block text-xs text-muted-foreground">{option.description}</span>
                </span>
                {isSelected ? (
                  <Check className="mt-0.5 size-4 shrink-0 text-primary" aria-label="Selected" />
                ) : null}
              </button>
            );
          })}
          {onAllowOutsideWorkdirChange ? (
            <label className="mt-1 flex cursor-pointer items-start gap-2 border-t border-border/70 px-2.5 py-3">
              <input
                type="checkbox"
                role="switch"
                checked={allowOutsideWorkdir}
                disabled={updatingScope}
                onChange={async (event) => {
                  setUpdatingScope(true);
                  try {
                    await onAllowOutsideWorkdirChange(event.target.checked);
                  } finally {
                    setUpdatingScope(false);
                  }
                }}
                className="mt-1 accent-primary"
              />
              <span>
                <span className="block font-medium">Allow outside working directory</span>
                <span className="block text-xs text-muted-foreground">
                  Authorizes external paths for this agent. Other safety checks and permission
                  review still apply.
                </span>
              </span>
            </label>
          ) : null}
        </Popover.Content>
      </Popover.Portal>
    </Popover.Root>
  );
}
