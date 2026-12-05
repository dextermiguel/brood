import { useState } from "react";

import type { ManualApproval } from "@/api";
import { resolveManualApproval } from "@/api";
import { Button } from "@/components/ui/button";

export function ManualApprovalCard({
  agentId,
  request,
}: {
  agentId: string;
  request: ManualApproval;
}) {
  const outsideWorkdir = request.reason === "outside_workdir";
  const [submitting, setSubmitting] = useState<"allow" | "deny" | null>(null);
  const [error, setError] = useState("");

  const decide = async (decision: "allow" | "deny") => {
    setSubmitting(decision);
    setError("");
    try {
      await resolveManualApproval(agentId, request.call_id, decision);
    } catch {
      setError("Could not send that decision.");
      setSubmitting(null);
    }
  };

  return (
    <section
      aria-label={
        outsideWorkdir ? "Outside working directory approval required" : "Manual approval required"
      }
      className="rounded-xl border border-amber-500/40 bg-amber-500/10 p-4"
    >
      <div className="min-w-0">
        {outsideWorkdir ? (
          <p className="mb-3 text-sm">
            This otherwise-safe evaluation needs access outside the working directory. Allow once
            authorizes only this evaluation; it does not enable the persistent outside-directory
            grant or change permission mode.
          </p>
        ) : null}
        <h3 className="font-medium">{request.description || "REPL evaluation"}</h3>
        <pre className="mt-3 overflow-x-auto rounded-lg bg-background/70 p-3 text-xs leading-relaxed">
          <code>{request.source}</code>
        </pre>
        <div className="mt-3 flex gap-2">
          <Button
            type="button"
            size="sm"
            disabled={submitting !== null}
            onClick={() => void decide("allow")}
          >
            {submitting === "allow" ? "Allowing…" : outsideWorkdir ? "Allow once" : "Allow"}
          </Button>
          <Button
            type="button"
            size="sm"
            variant="outline"
            disabled={submitting !== null}
            onClick={() => void decide("deny")}
          >
            {submitting === "deny" ? "Denying…" : "Deny"}
          </Button>
        </div>
        {error ? <p className="mt-2 text-sm text-destructive">{error}</p> : null}
      </div>
    </section>
  );
}
