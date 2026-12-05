import { Network, Server } from "lucide-react";

import type { MeshStatus } from "@/gateway";

export function MeshRoster({ mesh }: { mesh: MeshStatus }) {
  const connectedPeers = mesh.enabled ? mesh.peers.filter((peer) => peer.connected) : [];
  if (connectedPeers.length === 0) return null;

  return (
    <section aria-labelledby="mesh-roster-heading">
      <h2 id="mesh-roster-heading" className="flex items-baseline gap-1.5 px-2 py-1.5">
        <span className="label-mono">Mesh</span>
        <span aria-hidden="true" className="label-mono opacity-70">
          {connectedPeers.length}
        </span>
      </h2>
      <div className="space-y-1">
        {connectedPeers.map((peer) => {
          const agents = mesh.remote_agents.filter(
            (agent) => agent.node === peer.node && !agent.archived,
          );
          return (
            <div key={peer.address} className="min-w-0">
              <div className="flex min-w-0 items-center gap-2 rounded-lg px-2 py-1">
                <Network aria-hidden="true" className="size-3.5 shrink-0 text-muted-foreground" />
                <span
                  className="min-w-0 flex-1 truncate font-mono text-xs text-sidebar-foreground"
                  title={peer.address}
                >
                  {peer.node}
                </span>
                <span aria-hidden="true" className="meta-mono shrink-0">
                  {peer.source}
                </span>
              </div>
              <div className="space-y-0.5">
                {agents.map((agent) => (
                  <div
                    key={agent.address}
                    className="flex min-w-0 items-center gap-2 rounded-lg px-2 py-1 pl-6 text-muted-foreground"
                  >
                    <Server aria-hidden="true" className="size-3.5 shrink-0" />
                    <div className="min-w-0 flex-1">
                      <span className="block truncate text-xs" title={agent.description}>
                        {agent.name}
                      </span>
                      <span className="meta-mono block truncate">{agent.address}</span>
                    </div>
                    <span className="meta-mono shrink-0">{agent.status}</span>
                  </div>
                ))}
              </div>
            </div>
          );
        })}
      </div>
    </section>
  );
}
