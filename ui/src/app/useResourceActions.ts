import { listProjectFiles, readProjectFile, writeProjectFile } from "@/gateway";

export function useResourceActions() {
  return {
    listProjectFiles,
    readProjectFile,
    writeProjectFile,
  };
}
