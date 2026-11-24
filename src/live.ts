import { setTimeout as delay } from "node:timers/promises";
import { assertFreshEpoch, type LiveElements } from "./orbits.js";
import { findPass, trackAt, type Pass } from "./tracking.js";
import type { ObserverProfile, TargetProfile, TrackingProfile } from "./profile.js";

const MAX_WAIT_MS = 30_000;

interface LiveClock {
  now(): number;
  sleep(ms: number, signal: AbortSignal): Promise<void>;
}

const wallClock: LiveClock = {
  now: Date.now,
  sleep: (ms, signal) => delay(ms, undefined, { signal }),
};

interface LivePassOptions extends ObserverProfile {
  target: TargetProfile;
  minimumElevation: number;
  notBeforeMs?: number;
  stepMs: number;
  signal: AbortSignal;
  loadElements(): Promise<LiveElements>;
  planned(pass: Pass, elements: LiveElements): void;
  waiting?(timeMs: number, track: ReturnType<typeof trackAt>, profile: TrackingProfile): Promise<void>;
  prepare?(pass: Pass, profile: TrackingProfile): Promise<void>;
  begin(pass: Pass, profile: TrackingProfile): Promise<void>;
  sample(timeMs: number, track: ReturnType<typeof trackAt>): Promise<void>;
}

async function waitUntil(deadline: number, clock: LiveClock, signal: AbortSignal): Promise<void> {
  for (;;) {
    signal.throwIfAborted();
    const remaining = deadline - clock.now();
    if (remaining <= 0) return;
    await clock.sleep(Math.min(remaining, MAX_WAIT_MS), signal);
  }
}

export async function trackLivePass(options: LivePassOptions, clock: LiveClock = wallClock): Promise<void> {
  const { observer, target, minimumElevation, signal } = options;
  let elements = await options.loadElements();
  for (;;) {
    signal.throwIfAborted();
    const profile = { observer, ...target, orbit: elements.orbit };
    const nowMs = clock.now();
    const searchFromMs = Math.max(nowMs, options.notBeforeMs ?? nowMs);
    const pass = findPass(profile, searchFromMs, minimumElevation, 1);
    if (searchFromMs > nowMs) pass.startsInProgress = false;
    options.planned(pass, elements);
    const prepareAt = options.prepare ? pass.startMs - 180_000 : pass.startMs;
    const boundary = Math.min(pass.startMs, elements.refreshAtMs);
    let preparation: Promise<void> | undefined;
    try {
      for (;;) {
        signal.throwIfAborted();
        const time = clock.now();
        if (!preparation && options.prepare && time >= prepareAt && time < Math.min(pass.endMs, elements.refreshAtMs)) {
          assertFreshEpoch(elements.epochMs, time);
          preparation = options.prepare(pass, profile);
          // Preparation may still be running while CAT updates below the horizon.
          void preparation.catch(() => {});
        }
        if (time >= boundary) break;
        if (options.waiting) {
          assertFreshEpoch(elements.epochMs, time);
          await options.waiting(time, trackAt(profile, time), profile);
        }
        await waitUntil(Math.min(
          boundary,
          preparation ? Infinity : prepareAt,
          options.waiting ? time + options.stepMs : Infinity,
        ), clock, signal);
      }
    } finally {
      await preparation;
    }
    const now = clock.now();
    if (now >= elements.refreshAtMs) {
      elements = await options.loadElements();
      continue;
    }
    // A suspended computer can wake after the pass it was waiting for.
    if (now >= pass.endMs) continue;
    assertFreshEpoch(elements.epochMs, now);
    await options.begin(pass, profile);

    for (;;) {
      signal.throwIfAborted();
      const timeMs = clock.now();
      if (timeMs >= pass.endMs) return;
      if (timeMs < pass.startMs) {
        await waitUntil(pass.startMs, clock, signal);
        continue;
      }
      assertFreshEpoch(elements.epochMs, timeMs);
      const track = trackAt(profile, timeMs);
      if (track.elevationDeg < minimumElevation) return;
      await options.sample(timeMs, track);
      await waitUntil(Math.min(timeMs + options.stepMs, pass.endMs), clock, signal);
    }
  }
}
