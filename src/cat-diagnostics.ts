import { appendFile, rename, stat } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import type { HamlibTrace } from "./hamlib.js";

const maxLogBytes = 2 * 1024 * 1024;
const traceLimit = 32;

export class CatDiagnostics {
  private readonly id = randomUUID();
  private readonly trace: HamlibTrace[] = [];
  private writes: Promise<void> = Promise.resolve();
  private failed = false;

  constructor(readonly path: string, private readonly warn: (message: string) => void) {}

  readonly command = (entry: HamlibTrace) => {
    this.trace.push(entry);
    if (this.trace.length > traceLimit) this.trace.shift();
  };

  record(event: string, fields: Record<string, unknown> = {}) {
    if (this.failed) return;
    const line = JSON.stringify({ at: new Date().toISOString(), session: this.id, event, ...fields }) + "\n";
    this.writes = this.writes.then(async () => {
      if (this.failed) return;
      const existing = await stat(this.path).catch((error: NodeJS.ErrnoException) => {
        if (error.code !== "ENOENT") throw error;
        return undefined;
      });
      if (existing && existing.size + Buffer.byteLength(line) > maxLogBytes) {
        await rename(this.path, this.path + ".previous");
      }
      await appendFile(this.path, line, { mode: 0o600 });
    }).catch((error: unknown) => {
      this.failed = true;
      this.warn(`Could not save CAT diagnostics to ${this.path}. ${String(error)}`);
    });
  }

  failure(event: string, error: unknown, fields: Record<string, unknown> = {}) {
    this.record(event, {
      ...fields,
      error: error instanceof Error ? error.message : String(error),
      commands: [...this.trace],
    });
  }

  flush() { return this.writes; }
}
