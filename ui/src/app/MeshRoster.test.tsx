import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";

import { MeshRoster } from "@/app/MeshRoster";
import type { MeshPeer, MeshRemoteAgent, MeshStatus } from "@/gateway";

function peer(node: string, connected: boolean): MeshPeer {
  return { node, address: `ws://${node}:3032/mesh`, connected, source: "tailscale" };
}

function remoteAgent(node: string, id: string, status: string): MeshRemoteAgent {
  return {
    id,
    name: `${node}-worker`,
    description: "does things",
    status,
    project_root: "/work",
    archived: false,
    node,
    remote: true,
    address: `${node}/${id}`,
  };
}

function mesh(overrides: Partial<MeshStatus> = {}): MeshStatus {
  return {
    enabled: true,
    node_name: "node-alpha",
    listen: "0.0.0.0:3032",
    peers: [],
    remote_agents: [],
    ...overrides,
  };
}

describe("MeshRoster", () => {
  afterEach(() => cleanup());

  it("renders nothing when the mesh is disabled", () => {
    const { container } = render(
      <MeshRoster
        mesh={mesh({
          enabled: false,
          peers: [peer("node-beta", true)],
          remote_agents: [remoteAgent("node-beta", "9xAbC", "idle")],
        })}
      />,
    );

    expect(container).toBeEmptyDOMElement();
  });

  it("renders nothing when no peer is connected", () => {
    const { container } = render(
      <MeshRoster mesh={mesh({ peers: [peer("node-beta", false)] })} />,
    );

    expect(container).toBeEmptyDOMElement();
  });

  it("lists connected peer nodes with their badged remote agents and status", () => {
    render(
      <MeshRoster
        mesh={mesh({
          peers: [peer("node-beta", true)],
          remote_agents: [
            remoteAgent("node-beta", "9xAbC", "idle"),
            remoteAgent("node-beta", "7zQrS", "running"),
          ],
        })}
      />,
    );

    const section = screen.getByRole("region", { name: "Mesh" });
    expect(section.textContent).toContain("node-beta");
    expect(screen.getByText("node-beta/9xAbC")).toBeTruthy();
    expect(screen.getByText("node-beta/7zQrS")).toBeTruthy();
    expect(screen.getByText("idle")).toBeTruthy();
    expect(screen.getByText("running")).toBeTruthy();
  });

  it("omits unconnected peers and agents belonging to other nodes", () => {
    render(
      <MeshRoster
        mesh={mesh({
          peers: [peer("node-beta", true), peer("", false)],
          remote_agents: [
            remoteAgent("node-beta", "9xAbC", "idle"),
            remoteAgent("node-gamma", "ghost", "idle"),
          ],
        })}
      />,
    );

    expect(screen.getByText("node-beta/9xAbC")).toBeTruthy();
    expect(screen.queryByText("node-gamma/ghost")).toBeNull();
    expect(screen.queryByText("node-gamma")).toBeNull();
  });

  it("does not render remote agents as navigable links", () => {
    render(
      <MeshRoster
        mesh={mesh({
          peers: [peer("node-beta", true)],
          remote_agents: [remoteAgent("node-beta", "9xAbC", "idle")],
        })}
      />,
    );

    expect(screen.queryAllByRole("link")).toHaveLength(0);
  });
});
