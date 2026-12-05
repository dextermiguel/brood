import { describe, expect, it } from "vitest";
import { localId } from "./localId";

describe("localId", () => {
  it("does not depend on crypto.randomUUID", () => {
    // `randomUUID` exists only in a secure context, so it is undefined when
    // Pilot is opened over plain HTTP on a LAN hostname instead of localhost.
    // Reaching for it there threw and no message could be sent at all.
    const original = Object.getOwnPropertyDescriptor(globalThis.crypto, "randomUUID");
    Object.defineProperty(globalThis.crypto, "randomUUID", {
      value: undefined,
      configurable: true,
    });

    try {
      expect(localId()).toMatch(/^local_[A-Za-z0-9_-]{21}$/);
    } finally {
      if (original) Object.defineProperty(globalThis.crypto, "randomUUID", original);
    }
  });

  it("does not repeat", () => {
    // Two ids colliding would make the server treat a genuinely new message as
    // a retry of an earlier one and silently drop it.
    const ids = new Set(Array.from({ length: 2000 }, () => localId()));
    expect(ids.size).toBe(2000);
  });
});
