import { spawn } from "node:child_process";
import type { IncomingMessage } from "node:http";

export type AudioDevice = { executable: string; deviceId: string };
export const voiceFrameBytes = 4800; // 100 ms of 24 kHz, 16-bit mono audio.

export async function readVoiceFrame(req: IncomingMessage) {
  if (req.headers["content-type"] !== "application/octet-stream" ||
      req.headers["content-length"] !== String(voiceFrameBytes)) {
    req.resume();
    throw new Error("Expected one 100 ms PCM audio frame.");
  }
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > voiceFrameBytes) throw new Error("The audio frame is too large.");
    chunks.push(chunk);
  }
  if (size !== voiceFrameBytes) throw new Error("The audio frame ended early.");
  return Buffer.concat(chunks, size);
}

export interface VoiceAudioOutput {
  write(pcm: Buffer): boolean;
  close(): void;
}

export async function openVoiceAudio(
  device: AudioDevice, signal: AbortSignal, onExit: () => void,
): Promise<VoiceAudioOutput> {
  signal.throwIfAborted();
  const child = spawn(device.executable, ["--play-device", device.deviceId], {
    windowsHide: true, stdio: ["pipe", "pipe", "pipe"],
  });
  let diagnostic = "";
  child.stderr.setEncoding("utf8").on("data", (chunk: string) => {
    diagnostic = (diagnostic + chunk).slice(-512).trim();
  });
  child.stdin.on("error", onExit);
  try {
    await new Promise<void>((resolve, reject) => {
      let status = "";
      const timer = setTimeout(() => finish(new Error("The radio audio output did not start.")), 3000);
      const abort = () => finish(new Error("PTT was released."));
      const exit = () => finish(new Error(diagnostic || "The radio audio output closed."));
      const data = (chunk: Buffer) => {
        status = (status + chunk.toString()).slice(-128);
        if (status.includes("READY\n") || status.includes("READY\r\n")) finish();
      };
      function finish(error?: Error) {
        clearTimeout(timer);
        signal.removeEventListener("abort", abort);
        child.off("close", exit);
        child.off("error", finish);
        child.stdout.off("data", data);
        if (error) reject(error);
        else resolve();
      }
      child.once("close", exit);
      child.once("error", finish);
      child.stdout.on("data", data);
      signal.addEventListener("abort", abort, { once: true });
      if (signal.aborted) abort();
    });
  } catch (error) {
    child.kill();
    throw error;
  }
  child.once("close", onExit);
  child.once("error", onExit);
  return {
    write: (frame) => !child.stdin.destroyed && child.stdin.write(frame),
    close: () => {
      child.off("close", onExit);
      child.stdin.off("error", onExit);
      child.stdin.on("error", () => {});
      child.kill();
    },
  };
}
