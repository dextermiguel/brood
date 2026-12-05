import { MessageCircleQuestion } from "lucide-react";
import { useId, useState } from "react";

import { type AskOption, type TimelineItem } from "@/api";
import { Button } from "@/components/ui/button";
import { sendMessage } from "@/gateway";

export function AskRequest({
  agentId,
  request,
}: {
  agentId: string;
  request: Extract<TimelineItem, { type: "ask_requested" }>;
}) {
  const groupId = useId();
  const multi = request.mode === "multi";
  const recommendedLabels = request.options
    .filter((option) => option.recommended === true)
    .map((option) => option.label);
  const [selected, setSelected] = useState<string[]>(() =>
    multi ? recommendedLabels : recommendedLabels.slice(0, 1),
  );
  const [notes, setNotes] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState("");

  const toggle = (label: string) => {
    setSelected((current) => {
      if (multi) {
        return current.includes(label)
          ? current.filter((item) => item !== label)
          : [...current, label];
      }
      return [label];
    });
  };

  const submit = async () => {
    setSubmitting(true);
    setError("");
    const extra = notes.trim();
    const text = extra === "" ? selected.join(", ") : `${selected.join(", ")}\n\n${extra}`;
    try {
      await sendMessage(agentId, text);
    } catch {
      setError("Could not submit this answer. The question may no longer be pending.");
      setSubmitting(false);
    }
  };

  return (
    <section
      aria-label="Question from Brood"
      className="rounded-xl border border-sky-500/35 bg-sky-500/10 p-4"
    >
      <div className="flex items-start gap-3">
        <MessageCircleQuestion className="mt-0.5 size-5 shrink-0 text-sky-600 dark:text-sky-400" />
        <div className="min-w-0 flex-1">
          <h3 className="font-medium">{request.question}</h3>
          {request.notes ? (
            <p className="mt-1 whitespace-pre-wrap text-sm text-muted-foreground">
              {request.notes}
            </p>
          ) : null}
          <fieldset className="mt-3 flex flex-col gap-2">
            <legend className="sr-only">
              {multi ? "Select one or more options" : "Select one option"}
            </legend>
            {request.options.map((option: AskOption) => {
              const checked = selected.includes(option.label);
              return (
                <label
                  key={option.label}
                  className={`flex cursor-pointer items-start gap-3 rounded-lg border p-3 text-sm transition-colors ${
                    checked
                      ? "border-sky-500/70 bg-background/80"
                      : "border-border/70 bg-background/40 hover:bg-background/70"
                  }`}
                >
                  <input
                    type={multi ? "checkbox" : "radio"}
                    name={groupId}
                    className="mt-0.5 size-4 shrink-0 accent-sky-600"
                    checked={checked}
                    disabled={submitting}
                    onChange={() => toggle(option.label)}
                  />
                  <span className="min-w-0 flex-1">
                    <span className="flex items-center gap-2">
                      <span className="font-medium text-foreground">{option.label}</span>
                      {option.recommended ? (
                        <span className="rounded-full bg-sky-500/15 px-2 py-0.5 text-[10px] font-medium uppercase tracking-wide text-sky-700 dark:text-sky-300">
                          Recommended
                        </span>
                      ) : null}
                    </span>
                    {option.description ? (
                      <span className="mt-0.5 block text-xs text-muted-foreground">
                        {option.description}
                      </span>
                    ) : null}
                  </span>
                </label>
              );
            })}
          </fieldset>
          <textarea
            className="mt-3 w-full resize-y rounded-lg border border-border/70 bg-background/80 p-2 text-sm text-foreground placeholder:text-muted-foreground"
            rows={2}
            placeholder="Add a note (optional)"
            value={notes}
            disabled={submitting}
            onChange={(event) => setNotes(event.target.value)}
          />
          {error ? (
            <p role="alert" className="mt-2 text-sm text-destructive">
              {error}
            </p>
          ) : null}
          <div className="mt-3 flex justify-end">
            <Button
              type="button"
              disabled={submitting || selected.length === 0}
              onClick={() => void submit()}
            >
              {submitting ? "Submitting…" : "Submit answer"}
            </Button>
          </div>
        </div>
      </div>
    </section>
  );
}
