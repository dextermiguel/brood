export async function copyConversationId(id: string) {
  if (navigator.clipboard?.writeText) {
    try {
      await navigator.clipboard.writeText(id);
      return;
    } catch {
      // Fall back for browsers that block Clipboard API access.
    }
  }

  const textarea = document.createElement("textarea");
  textarea.value = id;
  textarea.setAttribute("aria-hidden", "true");
  textarea.style.cssText = "position:fixed;opacity:0;pointer-events:none";
  document.body.append(textarea);

  try {
    textarea.select();
    if (!document.execCommand("copy")) throw new Error("Unable to copy conversation ID");
  } finally {
    textarea.remove();
  }
}
