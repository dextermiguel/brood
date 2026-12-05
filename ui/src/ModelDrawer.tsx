import { Switch } from "radix-ui";

import type {
  ModelSelection,
  ProviderCatalog,
  ProviderModel,
  ReasoningEffort,
  ReasoningMode,
} from "@/api";
import { ModelSelector } from "@/ModelSelector";

export type ConversationModelSettings = {
  reasoning_effort?: ReasoningEffort | null;
  reasoning_mode?: ReasoningMode | null;
  fast_mode?: boolean | null;
};

export type ConversationModelSettingsUpdate = {
  reasoning_effort?: ReasoningEffort | null;
  reasoning_mode?: ReasoningMode | null;
  fast_mode?: boolean | null;
};

function selectedModel(
  providers: ProviderCatalog[],
  value: ModelSelection | null,
): ProviderModel | null {
  return (
    providers
      .find((provider) => provider.id === value?.provider_id)
      ?.models.find((model) => model.id === value?.model) ?? null
  );
}

function selectedValue<T extends string>(
  value: T | null | undefined,
  supported: readonly T[],
): T | null {
  return value && supported.includes(value) ? value : null;
}

function titleCase(value: string) {
  if (value === "xhigh") return "Extra high";
  return value.charAt(0).toUpperCase() + value.slice(1);
}

function ChoiceSelector<T extends string>({
  label,
  description,
  values,
  value,
  onChange,
}: {
  label: string;
  description: string;
  values: readonly T[];
  value: T | null;
  onChange: (value: T | null) => void;
}) {
  const choices: ReadonlyArray<{ label: string; value: T | null }> = [
    { label: "Inherited", value: null },
    ...values.map((choice) => ({ label: titleCase(choice), value: choice })),
  ];

  return (
    <section className="rounded-lg border border-border/70 bg-muted/40 p-3">
      <div className="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
        <span className="text-sm font-medium text-foreground">{label}</span>
        <span className="text-xs text-muted-foreground">
          {value === null ? "Using model default" : `Override: ${titleCase(value)}`}
        </span>
      </div>
      <p className="mt-0.5 text-xs leading-relaxed text-muted-foreground">{description}</p>
      <div className="mt-3 flex flex-wrap gap-1.5" role="group" aria-label={label}>
        {choices.map((choice) => (
          <button
            key={choice.value ?? "inherited"}
            type="button"
            aria-pressed={value === choice.value}
            onClick={() => onChange(choice.value)}
            className="min-w-[4.75rem] rounded-md border border-transparent bg-background/60 px-3 py-2 text-xs font-medium text-muted-foreground transition-colors hover:border-border hover:bg-accent hover:text-accent-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring aria-pressed:border-primary/40 aria-pressed:bg-primary/10 aria-pressed:text-foreground"
          >
            {choice.label}
          </button>
        ))}
      </div>
    </section>
  );
}

function FastModeToggle({
  fastMode,
  onFastModeChange,
}: {
  fastMode: boolean;
  onFastModeChange: (value: boolean) => void;
}) {
  return (
    <label className="flex items-center justify-between gap-3 rounded-md border border-border/70 bg-muted/40 px-2.5 py-2">
      <span className="min-w-0">
        <span className="block text-sm font-medium text-foreground">Fast Mode</span>
        <span className="block text-xs text-muted-foreground">
          Priority processing for this conversation.
        </span>
      </span>
      <Switch.Root
        checked={fastMode}
        onCheckedChange={onFastModeChange}
        aria-label="Fast Mode"
        className="relative h-5 w-9 shrink-0 rounded-full bg-input transition-colors data-[state=checked]:bg-primary"
      >
        <Switch.Thumb className="block size-4 translate-x-0.5 rounded-full bg-background transition-transform data-[state=checked]:translate-x-[1.125rem]" />
      </Switch.Root>
    </label>
  );
}

export function ModelDrawer({
  providers,
  value,
  settings,
  onModelChange,
  onSettingsChange,
}: {
  providers: ProviderCatalog[];
  value: ModelSelection | null;
  settings: ConversationModelSettings;
  onModelChange: (selection: ModelSelection) => void | Promise<void>;
  onSettingsChange: (settings: ConversationModelSettingsUpdate) => void | Promise<void>;
}) {
  const model = selectedModel(providers, value);
  const efforts: readonly ReasoningEffort[] = model?.reasoning_efforts ?? [];
  const modes: readonly ReasoningMode[] = model?.reasoning_modes ?? [];
  const reasoningEffort =
    efforts.length > 0 ? selectedValue(settings.reasoning_effort, efforts) : null;
  const reasoningMode = modes.length > 0 ? selectedValue(settings.reasoning_mode, modes) : null;
  const supportsFastMode = model?.fast_mode === true;

  return (
    <ModelSelector
      providers={providers}
      value={value}
      onChange={onModelChange}
      label="Model configuration"
      description="Change the model and response settings for this conversation. Changes apply to the next model request."
      contentClassName="md:w-[min(96vw,36rem)]"
      settings={
        <div className="space-y-3 border-t border-border/70 pt-3">
          {efforts.length > 0 ? (
            <ChoiceSelector<ReasoningEffort>
              label="Reasoning effort"
              description="Controls how thoroughly the model reasons before responding."
              values={efforts}
              value={reasoningEffort}
              onChange={(reasoning_effort) => void onSettingsChange({ reasoning_effort })}
            />
          ) : null}
          {modes.length > 0 ? (
            <ChoiceSelector
              label="Reasoning mode"
              description="Selects the model’s execution mode independently of effort."
              values={modes}
              value={reasoningMode}
              onChange={(reasoning_mode) => void onSettingsChange({ reasoning_mode })}
            />
          ) : null}
          {supportsFastMode ? (
            <FastModeToggle
              fastMode={settings.fast_mode === true}
              onFastModeChange={(value) => void onSettingsChange({ fast_mode: value })}
            />
          ) : null}
        </div>
      }
    />
  );
}
