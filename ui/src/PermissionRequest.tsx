import { useState } from "react";

import type { TimelineItem } from "@/api";
import { Button } from "@/components/ui/button";
import { resolveApproval } from "@/gateway";

export function PermissionRequest({
  agentId,
  request,
}: {
  agentId: string;
  request: Extract<TimelineItem, { type: "permission_requested" }>;
}) {
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState("");

  const decide = async (decision: "allow" | "deny") => {
    setSubmitting(true);
    setError("");
    try {
      await resolveApproval(agentId, decision);
    } catch {
      setError("Could not send that decision.");
      setSubmitting(false);
    }
  };

  return (
    <section aria-label="Permission request" className="border border-border p-3 text-sm">
      <p className="whitespace-pre-wrap">{request.prompt}</p>
      {error ? (
        <p role="alert" className="mt-2 text-destructive">
          {error}
        </p>
      ) : null}
      <div className="mt-3 flex justify-end gap-2">
        <Button type="button" size="sm" disabled={submitting} onClick={() => void decide("allow")}>
          Allow
        </Button>
        <Button
          type="button"
          size="sm"
          variant="outline"
          disabled={submitting}
          onClick={() => void decide("deny")}
        >
          Deny
        </Button>
      </div>
    </section>
  );
}
