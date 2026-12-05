import { MoreHorizontal } from "lucide-react";
import { DropdownMenu } from "radix-ui";

import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";

export type SidebarAction = {
  label: string;
  onSelect: () => void;
  destructive?: boolean;
  separatorBefore?: boolean;
};

export function SidebarActionMenu({
  label,
  actions,
  className,
  ariaLabel,
}: {
  label: string;
  actions: SidebarAction[];
  className?: string;
  ariaLabel?: string;
}) {
  return (
    <DropdownMenu.Root>
      <DropdownMenu.Trigger asChild>
        <Button
          type="button"
          size="icon-sm"
          variant="ghost"
          aria-label={ariaLabel ?? `Actions for ${label}`}
          className={cn(
            "opacity-0 transition-opacity group-hover/row:opacity-100 group-focus-within/row:opacity-100 data-[state=open]:opacity-100",
            className,
          )}
        >
          <MoreHorizontal className="size-4" />
        </Button>
      </DropdownMenu.Trigger>
      <DropdownMenu.Portal>
        <DropdownMenu.Content
          align="end"
          sideOffset={4}
          className="z-[80] min-w-36 rounded-lg border border-border/70 bg-popover p-1 text-sm text-popover-foreground shadow-xl outline-none"
        >
          {actions.map((action) => (
            <div key={action.label}>
              {action.separatorBefore ? (
                <DropdownMenu.Separator className="my-1 h-px bg-border/70" />
              ) : null}
              <DropdownMenu.Item
                onSelect={action.onSelect}
                className={`cursor-default select-none rounded-md px-2.5 py-1.5 outline-none data-[highlighted]:bg-accent data-[highlighted]:text-accent-foreground ${
                  action.destructive ? "text-destructive data-[highlighted]:text-destructive" : ""
                }`}
              >
                {action.label}
              </DropdownMenu.Item>
            </div>
          ))}
        </DropdownMenu.Content>
      </DropdownMenu.Portal>
    </DropdownMenu.Root>
  );
}
