import { useEffect, useState } from "react";

import { getMeshStatus, type MeshStatus, subscribeProtocol } from "@/gateway";

const EMPTY_MESH: MeshStatus = {
  enabled: false,
  node_name: "",
  listen: null,
  peers: [],
  remote_agents: [],
};

export function useMeshStatus(): MeshStatus {
  const [mesh, setMesh] = useState<MeshStatus>(EMPTY_MESH);

  useEffect(() => {
    const controller = new AbortController();
    let active = true;

    void getMeshStatus(controller.signal).then(
      (status) => {
        if (active) setMesh(status);
      },
      () => {},
    );

    const unsubscribe = subscribeProtocol(
      (event) => {
        if (event.event !== "mesh.changed" || !event.mesh) return;
        if (active) setMesh(event.mesh);
      },
      () => {},
    );

    return () => {
      active = false;
      controller.abort();
      unsubscribe();
    };
  }, []);

  return mesh;
}
