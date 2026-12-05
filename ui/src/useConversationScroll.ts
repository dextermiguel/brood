import { useCallback, useLayoutEffect, useRef, useState } from "react";

// Scroll offsets can be fractional while dimensions are rounded. Treat a reader
// within this distance of the end as being at the end so a visually bottom-most
// transcript continues to follow streamed content.
const BOTTOM_THRESHOLD = 24;

type ConversationScrollOptions = {
  conversationId: string | null;
  loaded: boolean;
  pending: boolean;
  messageCount: number;
  liveItemCount: number;
};

type ScrollMetrics = {
  clientHeight: number;
  scrollHeight: number;
  scrollTop: number;
};

/**
 * Keeps a conversation at its natural bottom until the reader chooses another
 * position. Sending a message, selecting a conversation, using the explicit
 * control, or manually returning to the bottom all opt back into following.
 */
export function useConversationScroll({
  conversationId,
  loaded,
  pending,
  messageCount,
  liveItemCount,
}: ConversationScrollOptions) {
  const transcriptRef = useRef<HTMLDivElement | null>(null);
  const contentRef = useRef<HTMLDivElement | null>(null);
  const seenConversationRef = useRef<string | null>(null);
  const followBottomRef = useRef(true);
  const scrollMetricsRef = useRef<ScrollMetrics | null>(null);
  const [showScrollToBottom, setShowScrollToBottom] = useState(false);

  const naturalBottom = useCallback(() => {
    const transcript = transcriptRef.current;
    if (!transcript) return 0;
    return Math.max(0, transcript.scrollHeight - transcript.clientHeight);
  }, []);

  const rememberScrollMetrics = useCallback(() => {
    const transcript = transcriptRef.current;
    if (!transcript) return;

    scrollMetricsRef.current = {
      clientHeight: transcript.clientHeight,
      scrollHeight: transcript.scrollHeight,
      scrollTop: transcript.scrollTop,
    };
  }, []);

  const updateScrollToBottomVisibility = useCallback(() => {
    const transcript = transcriptRef.current;
    if (!transcript) {
      setShowScrollToBottom(false);
      return;
    }

    setShowScrollToBottom(transcript.scrollTop < naturalBottom() - BOTTOM_THRESHOLD);
  }, [naturalBottom]);

  /** Moves to the natural end without treating the resulting event as reader intent. */
  const applyBottom = useCallback(() => {
    const transcript = transcriptRef.current;
    if (!transcript) return;

    const bottom = naturalBottom();
    if (Math.abs(transcript.scrollTop - bottom) > 1) {
      transcript.scrollTop = bottom;
    }

    updateScrollToBottomVisibility();
    rememberScrollMetrics();
  }, [naturalBottom, rememberScrollMetrics, updateScrollToBottomVisibility]);

  /** Explicitly resumes bottom-following (used by send and the down button). */
  const scrollToBottom = useCallback(() => {
    followBottomRef.current = true;
    applyBottom();
  }, [applyBottom]);

  const syncScroll = useCallback(
    (_contentVersion?: unknown) => {
      const transcript = transcriptRef.current;
      if (!transcript) return;

      const previous = scrollMetricsRef.current;
      const viewportChanged = previous && previous.clientHeight !== transcript.clientHeight;

      if (viewportChanged) {
        // The composer shares the workspace's vertical space with the transcript.
        // Preserve the reader's relative progress through the conversation when it
        // changes height. A progress of 1 keeps the bottom sticky, while an older
        // turn retains the same relative position.
        const previousBottom = Math.max(0, previous.scrollHeight - previous.clientHeight);
        const progress = previousBottom === 0 ? 1 : previous.scrollTop / previousBottom;
        const target = naturalBottom() * progress;

        if (Math.abs(transcript.scrollTop - target) > 1) {
          transcript.scrollTop = target;
        }
      } else if (followBottomRef.current) {
        applyBottom();
        return;
      }

      updateScrollToBottomVisibility();
      rememberScrollMetrics();
    },
    [applyBottom, naturalBottom, rememberScrollMetrics, updateScrollToBottomVisibility],
  );

  // A selection changes before its record arrives. Wait for that record before
  // moving, so teardown events from the previous conversation cannot opt the
  // newly selected one out of bottom-following.
  useLayoutEffect(() => {
    if (!conversationId || pending) return;

    if (seenConversationRef.current !== conversationId) {
      seenConversationRef.current = conversationId;
      followBottomRef.current = true;
    }

    if (loaded) scrollToBottom();
  }, [conversationId, loaded, pending, scrollToBottom]);

  // New transcript rows and streamed activity both grow the content. A reader
  // who has not scrolled away stays at its natural end.
  useLayoutEffect(() => {
    syncScroll(messageCount + liveItemCount);
  }, [liveItemCount, messageCount, syncScroll]);

  useLayoutEffect(() => {
    if (!conversationId) return;

    const transcript = transcriptRef.current;
    const content = contentRef.current;
    if (!transcript || !content || typeof ResizeObserver === "undefined") return;

    rememberScrollMetrics();
    const observer = new ResizeObserver(syncScroll);
    observer.observe(transcript);
    observer.observe(content);
    return () => observer.disconnect();
  }, [conversationId, rememberScrollMetrics, syncScroll]);

  const onTranscriptScroll = useCallback(() => {
    const transcript = transcriptRef.current;
    if (!transcript) return;

    // During a selection transition, DOM scroll events are side effects of
    // replacing the old transcript, not a deliberate reader action.
    if (!loaded || pending) return;

    const previous = scrollMetricsRef.current;
    if (
      previous &&
      (previous.clientHeight !== transcript.clientHeight ||
        previous.scrollHeight !== transcript.scrollHeight)
    ) {
      // A layout change can dispatch a scroll event before ResizeObserver. Do
      // not mistake it for a reader moving away from the bottom.
      syncScroll();
      return;
    }

    followBottomRef.current = transcript.scrollTop >= naturalBottom() - BOTTOM_THRESHOLD;
    updateScrollToBottomVisibility();
    rememberScrollMetrics();
  }, [
    loaded,
    naturalBottom,
    pending,
    rememberScrollMetrics,
    syncScroll,
    updateScrollToBottomVisibility,
  ]);

  return {
    transcriptRef,
    contentRef,
    onTranscriptScroll,
    scrollToBottom,
    showScrollToBottom,
  };
}
