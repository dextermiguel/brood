import { Check, Laptop, Moon, Palette, Sun } from "lucide-react";
import { DropdownMenu } from "radix-ui";

import { Button } from "@/components/ui/button";
import type { ThemePreference } from "@/theme";

const options: Array<{
  value: ThemePreference;
  label: string;
  icon: typeof Sun;
}> = [
  { value: "light", label: "Light", icon: Sun },
  { value: "dark", label: "Dark", icon: Moon },
  { value: "system", label: "System", icon: Laptop },
];

export function ThemeSelector({
  value,
  onChange,
  className,
}: {
  value: ThemePreference;
  onChange: (theme: ThemePreference) => void;
  className?: string;
}) {
  return (
    <DropdownMenu.Root>
      <DropdownMenu.Trigger asChild>
        <Button
          type="button"
          size="icon-sm"
          variant="ghost"
          aria-label={`Theme, current ${value}`}
          className={`text-muted-foreground ${className ?? ""}`}
        >
          <Palette className="size-4" />
        </Button>
      </DropdownMenu.Trigger>
      <DropdownMenu.Portal>
        <DropdownMenu.Content
          align="start"
          side="top"
          sideOffset={8}
          aria-label="Choose theme"
          className="z-[80] min-w-40 rounded-lg border border-border/70 bg-popover p-1 text-sm text-popover-foreground shadow-xl outline-none"
        >
          {options.map((option) => {
            const Icon = option.icon;
            const selected = value === option.value;

            return (
              <DropdownMenu.Item
                key={option.value}
                onSelect={() => onChange(option.value)}
                className="flex cursor-default select-none items-center gap-2 rounded-md px-2.5 py-1.5 outline-none data-[highlighted]:bg-accent data-[highlighted]:text-accent-foreground"
              >
                <Icon className="size-4 text-muted-foreground" />
                <span className="flex-1">{option.label}</span>
                {selected ? <Check aria-hidden="true" className="size-4 text-primary" /> : null}
              </DropdownMenu.Item>
            );
          })}
        </DropdownMenu.Content>
      </DropdownMenu.Portal>
    </DropdownMenu.Root>
  );
}
