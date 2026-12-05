export const SHOW_THINKING_STORAGE_KEY = "pilot-show-thinking";
export const SIDEBAR_COLLAPSED_STORAGE_KEY = "pilot-sidebar-collapsed";
export const SIDEBAR_WIDTH_STORAGE_KEY = "pilot-sidebar-width";
export const CODE_VIEWER_OPEN_STORAGE_KEY = "pilot-code-viewer-open";
export const CODE_VIEWER_WIDTH_STORAGE_KEY = "pilot-code-viewer-width";
export const CODE_VIEWER_TREE_WIDTH_STORAGE_KEY = "pilot-code-viewer-tree-width";

// Desktop panel sizing. Widths are stored in pixels so a resized panel keeps
// its exact size across reloads; the bounds keep a panel usable no matter what
// was persisted (or hand-edited) in storage.
export const SIDEBAR_MIN_WIDTH = 208;
export const SIDEBAR_MAX_WIDTH = 480;
export const SIDEBAR_DEFAULT_WIDTH = 256;
export const CODE_VIEWER_MIN_WIDTH = 360;
export const CODE_VIEWER_MAX_WIDTH = 960;
export const CODE_VIEWER_DEFAULT_WIDTH = 640;
// The directory tree lives inside the code viewer, so its max is smaller than
// the panel itself; the panel enforces the real upper bound at drag time.
export const CODE_VIEWER_TREE_MIN_WIDTH = 160;
export const CODE_VIEWER_TREE_MAX_WIDTH = 480;
export const CODE_VIEWER_TREE_DEFAULT_WIDTH = 256;

export function clampWidth(width: number, min: number, max: number): number {
  if (!Number.isFinite(width)) return min;
  return Math.min(max, Math.max(min, Math.round(width)));
}

function getWidthPreference(key: string, min: number, max: number, fallback: number): number {
  try {
    const stored = window.localStorage.getItem(key);
    if (stored === null) return fallback;
    const parsed = Number.parseFloat(stored);
    if (!Number.isFinite(parsed)) return fallback;
    return clampWidth(parsed, min, max);
  } catch {
    return fallback;
  }
}

function saveWidthPreference(key: string, width: number): void {
  try {
    window.localStorage.setItem(key, String(Math.round(width)));
  } catch {
    // The preference still applies for this session when storage is unavailable.
  }
}

export function getSidebarWidthPreference(): number {
  return getWidthPreference(
    SIDEBAR_WIDTH_STORAGE_KEY,
    SIDEBAR_MIN_WIDTH,
    SIDEBAR_MAX_WIDTH,
    SIDEBAR_DEFAULT_WIDTH,
  );
}

export function saveSidebarWidthPreference(width: number): void {
  saveWidthPreference(SIDEBAR_WIDTH_STORAGE_KEY, width);
}

export function getCodeViewerWidthPreference(): number {
  return getWidthPreference(
    CODE_VIEWER_WIDTH_STORAGE_KEY,
    CODE_VIEWER_MIN_WIDTH,
    CODE_VIEWER_MAX_WIDTH,
    CODE_VIEWER_DEFAULT_WIDTH,
  );
}

export function saveCodeViewerWidthPreference(width: number): void {
  saveWidthPreference(CODE_VIEWER_WIDTH_STORAGE_KEY, width);
}

export function getCodeViewerTreeWidthPreference(): number {
  return getWidthPreference(
    CODE_VIEWER_TREE_WIDTH_STORAGE_KEY,
    CODE_VIEWER_TREE_MIN_WIDTH,
    CODE_VIEWER_TREE_MAX_WIDTH,
    CODE_VIEWER_TREE_DEFAULT_WIDTH,
  );
}

export function saveCodeViewerTreeWidthPreference(width: number): void {
  saveWidthPreference(CODE_VIEWER_TREE_WIDTH_STORAGE_KEY, width);
}

export function getCodeViewerOpenPreference(): boolean {
  try {
    return window.localStorage.getItem(CODE_VIEWER_OPEN_STORAGE_KEY) === "true";
  } catch {
    return false;
  }
}

export function saveCodeViewerOpenPreference(open: boolean): void {
  try {
    window.localStorage.setItem(CODE_VIEWER_OPEN_STORAGE_KEY, String(open));
  } catch {
    // The preference still applies for this session when storage is unavailable.
  }
}

export function getShowThinkingPreference(): boolean {
  try {
    return window.localStorage.getItem(SHOW_THINKING_STORAGE_KEY) === "true";
  } catch {
    return false;
  }
}

export function saveShowThinkingPreference(showThinking: boolean): void {
  try {
    window.localStorage.setItem(SHOW_THINKING_STORAGE_KEY, String(showThinking));
  } catch {
    // The preference still applies for this session when storage is unavailable.
  }
}

export function getSidebarCollapsedPreference(): boolean {
  try {
    return window.localStorage.getItem(SIDEBAR_COLLAPSED_STORAGE_KEY) === "true";
  } catch {
    return false;
  }
}

export function saveSidebarCollapsedPreference(collapsed: boolean): void {
  try {
    window.localStorage.setItem(SIDEBAR_COLLAPSED_STORAGE_KEY, String(collapsed));
  } catch {
    // The preference still applies for this session when storage is unavailable.
  }
}
