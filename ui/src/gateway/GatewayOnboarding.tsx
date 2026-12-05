import { FormEvent, useEffect, useState } from "react";
import {
  authenticateGateway,
  subscribeGatewayAuthentication,
  type GatewayAuthenticationState,
} from "@/gateway";

const initialState: GatewayAuthenticationState = { required: false, error: "" };

export function GatewayOnboarding() {
  const [authentication, setAuthentication] = useState(initialState);
  const [token, setToken] = useState("");
  const [formError, setFormError] = useState("");

  useEffect(() => subscribeGatewayAuthentication(setAuthentication), []);

  if (!authentication.required) return null;

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setFormError("");
    try {
      authenticateGateway(token);
      setToken("");
    } catch (reason) {
      setFormError(reason instanceof Error ? reason.message : "Enter the gateway token.");
    }
  }

  const error = formError || authentication.error;

  return (
    <div className="fixed inset-0 z-[100] grid place-items-center bg-background/95 px-5 backdrop-blur-sm">
      <section
        aria-labelledby="gateway-onboarding-title"
        aria-modal="true"
        className="w-full max-w-md rounded-2xl border border-border bg-card p-7 shadow-2xl"
        role="dialog"
      >
        <p className="mb-2 text-xs font-semibold tracking-[0.14em] text-muted-foreground uppercase">
          Remote Brood gateway
        </p>
        <h1 className="text-2xl font-semibold text-foreground" id="gateway-onboarding-title">
          Connect to this gateway
        </h1>
        <p className="mt-3 text-sm leading-6 text-muted-foreground">
          Enter the token provided by the gateway administrator. It is kept only for this browser
          session.
        </p>

        <form className="mt-6 space-y-4" onSubmit={submit}>
          <label className="block space-y-2">
            <span className="text-sm font-medium text-foreground">Gateway token</span>
            <input
              autoComplete="current-password"
              autoFocus
              className="w-full rounded-lg border border-border bg-background px-3.5 py-2.5 font-mono text-sm text-foreground outline-none transition focus:border-ring focus:ring-2 focus:ring-ring/25"
              onChange={(event) => setToken(event.target.value)}
              placeholder="Paste gateway token"
              type="password"
              value={token}
            />
          </label>
          {error ? (
            <p className="text-sm text-destructive" role="alert">
              {error}
            </p>
          ) : null}
          <button
            className="w-full rounded-lg bg-primary px-4 py-2.5 text-sm font-semibold text-primary-foreground transition hover:opacity-90 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
            type="submit"
          >
            Connect
          </button>
        </form>
      </section>
    </div>
  );
}
