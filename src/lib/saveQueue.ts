/**
 * Serializes variable row writes, so rapid edits build on the latest saved scope rather than an old
 * copy. A failed write stops the ones queued behind it (they would build on a save that didn't happen);
 * once the queue drains, writing can start again.
 */
export class SaveQueue {
  private rows = new Map<string, () => boolean>();
  private tail: Promise<boolean> | null = null;
  private pending = 0;
  private failed = false;

  /** A row's pending edit, committed when the dialog closes or exports. */
  register(id: string, commit: () => boolean) {
    this.rows.set(id, commit);
  }

  unregister(id: string) {
    this.rows.delete(id);
  }

  /** Commits every row's pending edit; false when one of them is invalid. */
  commitVisibleRows(): boolean {
    return [...this.rows.values()].map((commit) => commit()).every(Boolean);
  }

  enqueue(write: () => Promise<boolean> | boolean, onSkip: () => void = () => {}) {
    if (this.pending === 0) this.failed = false;
    const previous = this.tail;
    this.pending++;
    const next = (async () => {
      const canWrite = previous ? await previous : true;
      let result = false;
      if (canWrite) {
        try {
          result = await write();
        } catch {
          result = false;
        }
      } else {
        onSkip();
      }
      this.failed ||= !result;
      if (--this.pending === 0) this.tail = null;
      return result;
    })();
    this.tail = next;
  }

  /** Waits for every queued write; false when one failed. */
  async waitForWrites(): Promise<boolean> {
    const result = this.tail ? await this.tail : !this.failed;
    return result && !this.failed;
  }
}
