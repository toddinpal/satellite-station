import { randomUUID } from "node:crypto";
import { readFile, rename, rm, writeFile } from "node:fs/promises";
import type { Pointing } from "./hamlib.js";
import { equivalentNear } from "./pointing.js";

export interface SavedCablePosition {
  version: 1;
  configuration: string;
  azimuthDeg: number;
  elevationDeg: number;
  cableOffsetDeg: number;
  recordedAt: number;
}

export function matchesCablePosition(saved: Pointing, measured: Pointing): boolean {
  return measured.azimuthDeg >= 0 && measured.azimuthDeg <= 360 &&
    Math.abs(equivalentNear(measured.azimuthDeg, saved.azimuthDeg) - saved.azimuthDeg) <= 1 &&
    Math.abs(measured.elevationDeg - saved.elevationDeg) <= 1;
}

export async function restartCheckingCablePosition(
  checkpoint: SavedCablePosition | undefined,
  readPosition: () => Promise<Pointing>,
  restart: () => Promise<"existing" | "started" | "restarted">,
) {
  const before = checkpoint && await readPosition().catch(() => undefined);
  const status = await restart();
  if (status !== "restarted" || !checkpoint || !before || !matchesCablePosition(checkpoint, before)) {
    return { status };
  }
  const after = await readPosition().catch(() => undefined);
  if (!after || !matchesCablePosition(before, after) || !matchesCablePosition(checkpoint, after)) {
    return { status };
  }
  return { status, position: after };
}

export async function readCablePosition(path: string): Promise<SavedCablePosition | undefined> {
  try {
    const record = JSON.parse(await readFile(path, "utf8")) as SavedCablePosition;
    if (record.version === 1 && typeof record.configuration === "string" &&
        [record.azimuthDeg, record.elevationDeg, record.cableOffsetDeg, record.recordedAt].every(Number.isFinite) &&
        Number.isFinite(new Date(record.recordedAt).getTime()) &&
        record.azimuthDeg >= 0 && record.azimuthDeg <= 360 && record.elevationDeg >= 0 && record.elevationDeg <= 180) {
      return record;
    }
  } catch {
    // A missing or unreadable checkpoint never establishes a reference.
  }
}

export async function writeCablePosition(path: string, record: SavedCablePosition): Promise<void> {
  const temporary = `${path}.${randomUUID()}.new`;
  try {
    await writeFile(temporary, JSON.stringify(record) + "\n", { flag: "wx", mode: 0o600 });
    await rename(temporary, path);
  } finally {
    await rm(temporary, { force: true });
  }
}

export async function clearCablePosition(path: string): Promise<void> {
  await rm(path, { force: true });
}
