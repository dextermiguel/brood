import { Check, ChevronDown, ChevronRight } from "lucide-react";
import { Popover } from "radix-ui";
import { forwardRef, type ReactNode, useEffect, useRef, useState } from "react";

import type { ModelSelection, ProviderCatalog } from "@/api";
import { Button } from "@/components/ui/button";
import {
  Drawer,
  DrawerContent,
  DrawerDescription,
  DrawerHeader,
  DrawerTitle,
  DrawerTrigger,
} from "@/components/ui/drawer";
import { cn } from "@/lib/utils";
import { useIsDesktop } from "@/useMediaQuery";

type ModelSelectorProps = {
  providers: ProviderCatalog[];
  value: ModelSelection | null;
  onChange: (selection: ModelSelection) => void;
  label?: string;
  description?: string;
  side?: "top" | "bottom";
  align?: "start" | "center" | "end";
  className?: string;
  contentClassName?: string;
  settings?: ReactNode;
};

const triggerClassName =
  "h-8 max-w-full shrink-0 px-2.5 text-xs text-muted-foreground hover:text-foreground";

function ModelList({
  providers,
  value,
  onSelect,
  compact = false,
  open,
}: {
  providers: ProviderCatalog[];
  value: ModelSelection | null;
  onSelect: (selection: ModelSelection) => void;
  compact?: boolean;
  open: boolean;
}) {
  const [query, setQuery] = useState("");
  const [expandedProviderId, setExpandedProviderId] = useState<string | null>(
    value?.provider_id ?? null,
  );
  const selectedModelRef = useRef<HTMLButtonElement>(null);
  const normalizedQuery = query.trim().toLocaleLowerCase();
  const searching = normalizedQuery.length > 0;

  useEffect(() => {
    setExpandedProviderId(value?.provider_id ?? null);
  }, [value?.provider_id]);

  const selectedProviderId = value?.provider_id;
  const selectedModelId = value?.model;

  useEffect(() => {
    if (
      !open ||
      searching ||
      !selectedModelRef.current ||
      (!selectedProviderId && !selectedModelId && !expandedProviderId)
    )
      return;

    selectedModelRef.current.scrollIntoView({ block: "nearest" });
  }, [open, searching, selectedModelId, selectedProviderId, expandedProviderId]);

  const matchesQuery = (provider: ProviderCatalog, model: ProviderCatalog["models"][number]) => {
    if (!searching) return true;

    return [provider.name, provider.product, model.name, model.id, model.description].some(
      (value) => value?.toLocaleLowerCase().includes(normalizedQuery),
    );
  };

  const filteredProviders = providers
    .map((provider) => ({
      provider,
      models: provider.models.filter((model) => matchesQuery(provider, model)),
    }))
    .filter(({ models }) => models.length > 0);

  return (
    <div>
      <label className="sr-only" htmlFor="model-search">
        Search models
      </label>
      <input
        id="model-search"
        type="search"
        value={query}
        onChange={(event) => setQuery(event.target.value)}
        placeholder="Search models"
        className="mb-2 h-8 w-full rounded-md border border-input bg-background px-2.5 text-sm text-foreground outline-none placeholder:text-muted-foreground focus-visible:ring-2 focus-visible:ring-ring"
      />
      <div className={cn(compact ? "max-h-72 space-y-1 overflow-y-auto p-1" : "space-y-1 pb-1")}>
        {filteredProviders.map(({ provider, models }) => {
          const providerLabel = [provider.name, provider.product].filter(Boolean).join(" ");
          const expanded = searching || expandedProviderId === provider.id;
          const panelId = `provider-models-${provider.id}`;

          return (
            <section key={provider.id} aria-label={providerLabel}>
              <button
                type="button"
                aria-expanded={expanded}
                aria-controls={panelId}
                onClick={() =>
                  setExpandedProviderId((current) => (current === provider.id ? null : provider.id))
                }
                className="flex w-full items-center gap-1 rounded-md px-2 py-2 text-left text-sm font-medium text-foreground transition-colors hover:bg-accent hover:text-accent-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
              >
                <ChevronRight
                  className={cn("size-3.5 shrink-0 transition-transform", expanded && "rotate-90")}
                  aria-hidden="true"
                />
                <span className="min-w-0 flex-1 truncate">{providerLabel}</span>
                <span className="text-xs font-normal text-muted-foreground" aria-hidden="true">
                  {models.length}
                </span>
              </button>
              {expanded ? (
                <div
                  id={panelId}
                  className={cn(
                    "space-y-0.5",
                    compact
                      ? "pb-1 pl-3"
                      : "rounded-lg border border-border/70 bg-muted/40 p-1 pl-3",
                  )}
                >
                  {models.map((model) => {
                    const selected = value?.provider_id === provider.id && value.model === model.id;

                    return (
                      <button
                        key={model.id}
                        ref={selected ? selectedModelRef : null}
                        type="button"
                        aria-pressed={selected}
                        aria-label={model.name}
                        onClick={() => onSelect({ provider_id: provider.id, model: model.id })}
                        className={cn(
                          "flex w-full items-start gap-2 rounded-md px-2.5 text-left transition-colors hover:bg-accent hover:text-accent-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring",
                          compact ? "py-2" : "py-2.5",
                          selected && "bg-accent/70 text-accent-foreground",
                        )}
                      >
                        <span className="min-w-0 flex-1">
                          <span className="block truncate text-sm font-medium text-foreground">
                            {model.name}
                          </span>
                          {model.description ? (
                            <span className="mt-0.5 block text-xs leading-relaxed text-muted-foreground">
                              {model.description}
                            </span>
                          ) : model.name !== model.id ? (
                            <span className="mt-0.5 block truncate text-xs text-muted-foreground">
                              {model.id}
                            </span>
                          ) : null}
                        </span>
                        {selected ? (
                          <Check
                            className="mt-0.5 size-3.5 shrink-0 text-primary"
                            aria-hidden="true"
                          />
                        ) : null}
                      </button>
                    );
                  })}
                </div>
              ) : null}
            </section>
          );
        })}
        {filteredProviders.length === 0 ? (
          <p className="px-2 py-3 text-sm text-muted-foreground" role="status">
            No models match “{query.trim()}”.
          </p>
        ) : null}
      </div>
    </div>
  );
}

const ModelTrigger = forwardRef<
  HTMLButtonElement,
  {
    label: string;
    disabled?: boolean;
    className?: string;
  }
>(function ModelTrigger({ label, disabled, className, ...props }, ref) {
  return (
    <Button
      {...props}
      ref={ref}
      type="button"
      variant="ghost"
      aria-label={`Choose model, current ${label}`}
      disabled={disabled}
      className={cn(triggerClassName, className)}
    >
      <span className="max-w-[12rem] truncate whitespace-nowrap sm:max-w-[16rem]">{label}</span>
      <ChevronDown className="size-3 shrink-0 opacity-70" />
    </Button>
  );
});

export function ModelSelector({
  providers,
  value,
  onChange,
  label: heading = "Choose model",
  description = "Models available through Brood's connected providers.",
  side = "top",
  align = "start",
  className,
  contentClassName,
  settings,
}: ModelSelectorProps) {
  const [open, setOpen] = useState(false);
  const isDesktop = useIsDesktop();
  const selectedProvider = providers.find((provider) => provider.id === value?.provider_id);
  const selectedModel = selectedProvider?.models.find((model) => model.id === value?.model);
  const label = selectedModel?.name ?? value?.model ?? "Choose model";
  const disabled = !providers.some((provider) => provider.models.length > 0);

  const select = (selection: ModelSelection) => {
    onChange(selection);
    setOpen(false);
  };

  const list = (compactList: boolean) => (
    <ModelList
      providers={providers}
      value={value}
      onSelect={select}
      compact={compactList}
      open={open}
    />
  );

  if (isDesktop) {
    return (
      <Popover.Root open={open} onOpenChange={setOpen} modal>
        <Popover.Trigger asChild>
          <ModelTrigger label={label} disabled={disabled} className={className} />
        </Popover.Trigger>
        <Popover.Portal>
          <Popover.Content
            align={align}
            side={side}
            sideOffset={8}
            aria-label="Choose model"
            className={cn(
              "z-[80] w-[min(92vw,22rem)] rounded-lg border border-border/70 bg-popover p-2 text-sm text-popover-foreground shadow-xl outline-none",
              contentClassName,
            )}
          >
            <div className="border-b border-border/70 px-2 pb-2 pt-1">
              <p className="text-sm font-medium text-foreground">{heading}</p>
              <p className="text-xs text-muted-foreground">{description}</p>
            </div>
            <div className="pt-2">{list(true)}</div>
            {settings ? <div className="px-1 pb-1 pt-3">{settings}</div> : null}
          </Popover.Content>
        </Popover.Portal>
      </Popover.Root>
    );
  }

  return (
    <Drawer open={open} onOpenChange={setOpen}>
      <DrawerTrigger asChild>
        <ModelTrigger label={label} disabled={disabled} className={className} />
      </DrawerTrigger>

      <DrawerContent
        className={cn(
          "border-0 bg-popover pb-[max(1rem,env(safe-area-inset-bottom))]",
          contentClassName,
        )}
      >
        <div className="mx-auto flex min-h-0 w-full max-w-lg flex-col px-4 pb-4">
          <DrawerHeader className="px-0 pb-3 text-left">
            <DrawerTitle>{heading}</DrawerTitle>
            <DrawerDescription>{description}</DrawerDescription>
          </DrawerHeader>
          {/* The model list flexes and scrolls within its own bounded box so the
              response controls below it stay pinned and always visible, instead
              of a long list pushing them off a short viewport. */}
          <div className="min-h-0 flex-1 overflow-y-auto">{list(false)}</div>
          {settings ? <div className="shrink-0 pt-3">{settings}</div> : null}
        </div>
      </DrawerContent>
    </Drawer>
  );
}
