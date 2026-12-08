import { describe, expect, test } from "vitest";
import { SaveQueue } from "./saveQueue";

// Ported from AppTests/VariableSaveQueueTests.swift.
describe("VariableSaveQueueTests", () => {
  test("writesRunInOrderAndDoneWaitsForThem", async () => {
    const queue = new SaveQueue();
    const values: string[] = [];
    queue.enqueue(async () => {
      await new Promise((resolve) => setTimeout(resolve, 20));
      values.push("name");
      return true;
    });
    queue.enqueue(() => (values.push("value"), true));
    expect(await queue.waitForWrites()).toBe(true);
    expect(values).toEqual(["name", "value"]);
  });

  test("failureStopsPendingWritesAndAllowsRetry", async () => {
    const queue = new SaveQueue();
    let skipped = false;
    let wrote = false;
    queue.enqueue(() => false);
    queue.enqueue(() => ((wrote = true), true), () => (skipped = true));
    expect(await queue.waitForWrites()).toBe(false);
    expect(skipped).toBe(true);
    expect(wrote).toBe(false); // A failed save must stop queued writes.
    queue.enqueue(() => true);
    expect(await queue.waitForWrites()).toBe(true);
  });
});
