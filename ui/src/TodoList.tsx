import { ChevronRight, LoaderCircle } from "lucide-react";
import { useId, useState } from "react";

import type { Todo } from "@/api";
import { Tooltip, TooltipContent, TooltipProvider, TooltipTrigger } from "@/components/ui/tooltip";
import { cn } from "@/lib/utils";
import { useMediaQuery } from "@/useMediaQuery";

const priorityDetails: Record<
  Todo["priority"],
  { level: string; description: string; className: string }
> = {
  high: {
    level: "P0",
    description: "P0 is the highest priority in this TODO list.",
    className: "bg-destructive/10 text-destructive",
  },
  medium: {
    level: "P1",
    description: "P1 is an important priority in this TODO list.",
    className: "bg-amber-500/10 text-amber-600 dark:text-amber-400",
  },
  low: {
    level: "P2",
    description: "P2 is a lower priority in this TODO list.",
    className: "bg-emerald-500/10 text-emerald-600 dark:text-emerald-400",
  },
};

export function TodoList({ todos }: { todos: Todo[] }) {
  const isMobile = useMediaQuery("(max-width: 39.999rem)");
  const [expanded, setExpanded] = useState(() => !isMobile);
  const listId = useId();

  if (todos.length === 0) return null;

  const completed = todos.filter((todo) => todo.status === "completed").length;

  return (
    <TooltipProvider>
      <section
        aria-label={`TODO list (${completed} of ${todos.length} completed)`}
        data-slot="conversation-todos"
        className="w-full"
      >
        <div className="rounded-xl border border-border/70 bg-card/80 px-3 py-2.5 text-sm shadow-sm">
          <h3>
            <button
              type="button"
              aria-controls={listId}
              aria-expanded={expanded}
              aria-label={`${expanded ? "Collapse" : "Expand"} TODO list`}
              onClick={() => setExpanded((current) => !current)}
              className="flex w-full items-center justify-between gap-3 rounded-sm text-left outline-none focus-visible:ring-2 focus-visible:ring-ring"
            >
              <span className="font-medium text-foreground">TODO</span>
              <span className="flex items-center gap-1.5 text-xs text-muted-foreground">
                {completed}/{todos.length}
                <ChevronRight
                  aria-hidden="true"
                  className={cn("size-3.5 transition-transform", expanded && "rotate-90")}
                />
              </span>
            </button>
          </h3>
          {expanded ? (
            <ul id={listId} className="mt-1.5 space-y-1.5">
              {todos.map((todo) => {
                const priority = priorityDetails[todo.priority];

                return (
                  <li
                    key={todo.id}
                    data-status={todo.status}
                    className="flex items-start gap-2 text-foreground"
                  >
                    {todo.status === "in_progress" ? (
                      <LoaderCircle
                        aria-label="In progress"
                        role="status"
                        className="mt-0.5 size-4 shrink-0 animate-spin text-primary"
                      />
                    ) : (
                      <span
                        aria-hidden="true"
                        data-slot="todo-checkbox"
                        className={cn(
                          "mt-0.5 inline-flex size-4 shrink-0 items-center justify-center rounded border text-[10px] leading-none",
                          todo.status === "completed"
                            ? "border-primary bg-primary text-primary-foreground"
                            : "border-muted-foreground/50 text-transparent",
                        )}
                      >
                        {todo.status === "completed" ? "✓" : null}
                      </span>
                    )}
                    <span
                      className={cn(
                        "min-w-0 flex-1",
                        todo.status === "completed" && "text-muted-foreground line-through",
                      )}
                    >
                      {todo.content}
                    </span>
                    <Tooltip>
                      <TooltipTrigger asChild>
                        <span
                          aria-label={`${priority.level}: ${todo.priority} priority`}
                          tabIndex={0}
                          className={cn(
                            "inline-flex min-w-6 shrink-0 items-center justify-center rounded px-1 py-0.5 font-mono text-[10px] font-semibold leading-none",
                            priority.className,
                          )}
                        >
                          {priority.level}
                        </span>
                      </TooltipTrigger>
                      <TooltipContent>{priority.description}</TooltipContent>
                    </Tooltip>
                  </li>
                );
              })}
            </ul>
          ) : null}
        </div>
      </section>
    </TooltipProvider>
  );
}
