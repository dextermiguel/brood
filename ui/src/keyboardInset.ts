const editableSelector = 'input, textarea, select, [contenteditable="true"]';

function hasEditableFocus() {
  return (
    document.activeElement instanceof Element && document.activeElement.matches(editableSelector)
  );
}

export function calculateKeyboardInset({
  layoutHeight,
  visualHeight,
  visualOffsetTop,
  editableFocused,
}: {
  layoutHeight: number;
  visualHeight: number;
  visualOffsetTop: number;
  editableFocused: boolean;
}) {
  if (!editableFocused) return 0;
  return Math.max(0, layoutHeight - visualHeight - visualOffsetTop);
}

/**
 * Some mobile browsers overlay the software keyboard instead of resizing the
 * layout viewport. Keep the app as an absolute inset box and move only its
 * bottom edge above that overlay.
 */
export function installKeyboardInset() {
  const root = document.documentElement;
  const visualViewport = window.visualViewport;

  const update = () => {
    const obscuredHeight = visualViewport
      ? calculateKeyboardInset({
          layoutHeight: window.innerHeight,
          visualHeight: visualViewport.height,
          visualOffsetTop: visualViewport.offsetTop,
          editableFocused: hasEditableFocus(),
        })
      : 0;

    root.style.setProperty("--keyboard-inset", `${Math.round(obscuredHeight)}px`);
  };

  const updateAfterFocusChange = () => window.requestAnimationFrame(update);

  update();
  window.addEventListener("resize", update);
  document.addEventListener("focusin", updateAfterFocusChange);
  document.addEventListener("focusout", updateAfterFocusChange);
  visualViewport?.addEventListener("resize", update);
  visualViewport?.addEventListener("scroll", update);

  return () => {
    window.removeEventListener("resize", update);
    document.removeEventListener("focusin", updateAfterFocusChange);
    document.removeEventListener("focusout", updateAfterFocusChange);
    visualViewport?.removeEventListener("resize", update);
    visualViewport?.removeEventListener("scroll", update);
  };
}
