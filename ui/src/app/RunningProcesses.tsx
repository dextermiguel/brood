import { LoaderCircle, Square, Terminal } from "lucide-react";
import { useEffect, useState } from "react";

import { type BackgroundJob, listProcesses, stopProcess, subscribeProtocol } from "@/gateway";

function formatUptime(startedAt: string): string {
  const seconds = Math.max(0, Math.floor((Date.now() - Date.parse(startedAt)) / 1000));
  if (seconds < 60) return `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m`;
  const hours = Math.floor(minutes / 60);
  return `${hours}h ${minutes % 60}m`;
}

export function RunningProcesses() {
  const [jobs, setJobs] = useState<BackgroundJob[]>([]);
  const [stoppingId, setStoppingId] = useState<string | null>(null);

  useEffect(() => {
    let active = true;

    const load = async () => {
      const listed = await listProcesses();
      if (active) setJobs(listed.filter((job) => job.status === "running"));
    };

    void load();
    const unsubscribe = subscribeProtocol(
      (event) => {
        if (event.event === "agents.updated") void load();
      },
      () => {},
    );
    return () => {
      active = false;
      unsubscribe();
    };
  }, []);

  if (jobs.length === 0) return null;

  const stop = async (job: BackgroundJob) => {
    setStoppingId(job.id);
    setJobs((current) => current.filter((item) => item.id !== job.id));
    try {
      await stopProcess(job.agent_id, job.id);
    } catch {
      const listed = await listProcesses();
      setJobs(listed.filter((item) => item.status === "running"));
    } finally {
      setStoppingId((current) => (current === job.id ? null : current));
    }
  };

  return (
    <section aria-labelledby="running-processes-heading">
      <h2 id="running-processes-heading" className="flex items-baseline gap-1.5 px-2 py-1.5">
        <span className="label-mono">Running</span>
        <span aria-hidden="true" className="label-mono opacity-70">
          {jobs.length}
        </span>
      </h2>
      <div className="space-y-0.5">
        {jobs.map((job) => {
          const stopping = stoppingId === job.id;
          return (
            <div
              key={job.id}
              className="group/proc flex min-w-0 items-center gap-2 rounded-lg px-2 py-1.5 hover:bg-sidebar-accent/70"
            >
              <Terminal aria-hidden="true" className="size-3.5 shrink-0 text-muted-foreground" />
              <div className="min-w-0 flex-1">
                <span
                  className="block truncate font-mono text-xs text-sidebar-foreground"
                  title={job.label}
                >
                  {job.label}
                </span>
                <span className="meta-mono block truncate">{formatUptime(job.started_at)}</span>
              </div>
              <button
                type="button"
                aria-label={`Stop ${job.label}`}
                disabled={stopping}
                onClick={() => void stop(job)}
                className="shrink-0 rounded p-1 text-muted-foreground opacity-0 transition-opacity hover:bg-sidebar-accent hover:text-sidebar-foreground focus-visible:opacity-100 group-hover/proc:opacity-100 disabled:opacity-50"
              >
                {stopping ? (
                  <LoaderCircle aria-hidden="true" className="size-3.5 animate-spin" />
                ) : (
                  <Square aria-hidden="true" className="size-3.5" />
                )}
              </button>
            </div>
          );
        })}
      </div>
    </section>
  );
}
