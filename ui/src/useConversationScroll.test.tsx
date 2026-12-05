import { render } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { useConversationScroll } from "@/useConversationScroll";

type Props = Parameters<typeof useConversationScroll>[0];

const VIEWPORT = 800;

class TestResizeObserver {
  static callbacks = new Set<ResizeObserverCallback>();

  constructor(callback: ResizeObserverCallback) {
    TestResizeObserver.callbacks.add(callback);
  }

  disconnect() {
    TestResizeObserver.callbacks.clear();
  }

  observe() {}

  unobserve() {}

  static notify() {
    for (const callback of TestResizeObserver.callbacks) {
      callback([], {} as ResizeObserver);
    }
  }
}

/** jsdom has no layout, so give the transcript the geometry the hook reads. */
function harness(initialContentHeight: number) {
  const transcript = document.createElement("div");
  const content = document.createElement("div");
  transcript.append(content);
  document.body.append(transcript);

  let clientHeight = VIEWPORT;
  let contentHeight = initialContentHeight;
  let scrollTop = 0;
  Object.defineProperty(transcript, "scrollTop", {
    get: () => scrollTop,
    set: (value: number) => {
      scrollTop = value;
    },
  });
  Object.defineProperty(transcript, "clientHeight", { get: () => clientHeight });
  Object.defineProperty(transcript, "scrollHeight", { get: () => contentHeight });

  return {
    content,
    setContentHeight: (value: number) => {
      contentHeight = value;
    },
    setViewportHeight: (value: number) => {
      clientHeight = value;
    },
    transcript,
  };
}

function renderScroll(props: Props, dom: ReturnType<typeof harness>) {
  let scrollHandler: (() => void) | null = null;
  let scrollToBottom: (() => void) | null = null;
  let visible = false;

  function Probe(current: Props) {
    const refs = useConversationScroll(current);
    refs.transcriptRef.current = dom.transcript;
    refs.contentRef.current = dom.content;
    scrollHandler = refs.onTranscriptScroll;
    scrollToBottom = refs.scrollToBottom;
    visible = refs.showScrollToBottom;
    return null;
  }

  const view = render(<Probe {...props} />);
  const rerender = (next: Props) => view.rerender(<Probe {...next} />);
  return Object.assign(rerender, {
    buttonVisible: () => visible,
    fireScroll: () => scrollHandler?.(),
    scrollToBottom: () => scrollToBottom?.(),
  });
}

const base: Props = {
  conversationId: "a",
  loaded: true,
  pending: false,
  messageCount: 4,
  liveItemCount: 0,
};

afterEach(() => {
  TestResizeObserver.callbacks.clear();
  vi.unstubAllGlobals();
});

describe("useConversationScroll", () => {
  it("lands at the bottom when changing conversations", () => {
    const dom = harness(5000);
    const rerender = renderScroll(base, dom);

    rerender({ ...base, conversationId: "b", loaded: false });
    dom.transcript.scrollTop = 0;
    rerender.fireScroll();
    rerender({ ...base, conversationId: "b", loaded: true, messageCount: 40 });

    expect(dom.transcript.scrollTop).toBe(5000 - VIEWPORT);
  });

  it("keeps following content while the reader remains at the bottom", () => {
    const dom = harness(5000);
    const rerender = renderScroll(base, dom);

    rerender({ ...base, messageCount: 5 });

    expect(dom.transcript.scrollTop).toBe(5000 - VIEWPORT);
  });

  it("stops following after the reader scrolls away and exposes the return control", () => {
    const dom = harness(5000);
    const rerender = renderScroll(base, dom);
    dom.transcript.scrollTop = 600;
    rerender.fireScroll();

    rerender({ ...base, messageCount: 5 });

    expect(dom.transcript.scrollTop).toBe(600);
    expect(rerender.buttonVisible()).toBe(true);
  });

  it("resumes following when the reader manually reaches the bottom", () => {
    const dom = harness(5000);
    const rerender = renderScroll(base, dom);
    dom.transcript.scrollTop = 600;
    rerender.fireScroll();
    dom.transcript.scrollTop = 5000 - VIEWPORT;
    rerender.fireScroll();

    rerender({ ...base, messageCount: 5 });

    expect(dom.transcript.scrollTop).toBe(5000 - VIEWPORT);
    expect(rerender.buttonVisible()).toBe(false);
  });

  it("returns to and resumes following the bottom through the explicit control", () => {
    const dom = harness(5000);
    const rerender = renderScroll(base, dom);
    dom.transcript.scrollTop = 600;
    rerender.fireScroll();

    rerender.scrollToBottom();
    rerender({ ...base, messageCount: 5 });

    expect(dom.transcript.scrollTop).toBe(5000 - VIEWPORT);
    expect(rerender.buttonVisible()).toBe(false);
  });

  it("keeps the bottom sticky when a larger composer shrinks the transcript", () => {
    vi.stubGlobal("ResizeObserver", TestResizeObserver);
    const dom = harness(5000);
    renderScroll(base, dom);

    dom.setViewportHeight(600);
    TestResizeObserver.notify();

    expect(dom.transcript.scrollTop).toBe(5000 - 600);
  });

  it("preserves the reader's relative scroll position across composer resizes", () => {
    vi.stubGlobal("ResizeObserver", TestResizeObserver);
    const dom = harness(5000);
    const rerender = renderScroll(base, dom);
    dom.transcript.scrollTop = 2500;
    rerender.fireScroll();

    dom.setViewportHeight(600);
    TestResizeObserver.notify();

    // Before the resize the reader was 2,500px through a 4,200px scroll range.
    expect(dom.transcript.scrollTop).toBeCloseTo((2500 / 4200) * (5000 - 600));

    dom.setViewportHeight(900);
    TestResizeObserver.notify();

    expect(dom.transcript.scrollTop).toBeCloseTo((2500 / 4200) * (5000 - 900));
  });
});
