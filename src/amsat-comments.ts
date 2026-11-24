import { randomUUID } from "node:crypto";
import { mkdir, rename, rm, writeFile } from "node:fs/promises";
import { setTimeout as delay } from "node:timers/promises";
import { readJson } from "./profile.js";

const pages = {
  linear: "live-linear-satellites",
  fm: "live-fm-satellites",
  packet: "live-digipeater-satellites",
  image: "image-transmitting-satellites",
  other: "live-miscellaneous-mode-satellites",
  testing: "upcoming-satellites",
};
const hour = 60 * 60_000;
const refreshInterval = 12 * hour;
type Comment = { names: string[]; text: string; category: string };
type Cache = { retryAt: number; pages: Record<string, Comment[]> };

function cellText(html: string) {
  const entities: Record<string, string> = {
    amp: "&", apos: "'", quot: '"', lt: "<", gt: ">", nbsp: " ",
    ndash: "–", mdash: "—", lsquo: "‘", rsquo: "’", ldquo: "“", rdquo: "”",
  };
  return html.replace(/<!--[\s\S]*?-->|<(script|style)\b[^>]*>[\s\S]*?<\/\1>/gi, "")
    .replace(/<br\b[^>]*>|<\/(?:p|li)>/gi, "\n")
    .replace(/<[^>]*>/g, "")
    .replace(/&(#x[\da-f]+|#\d+|[a-z]+);/gi, (entity, code: string) => {
      if (!code.startsWith("#")) return entities[code.toLowerCase()] ?? entity;
      const number = code[1].toLowerCase() === "x" ? parseInt(code.slice(2), 16) : Number(code.slice(1));
      return number > 0 && number <= 0x10ffff ? String.fromCodePoint(number) : entity;
    });
}

export function parseAmsatComments(html: string, category: string): Comment[] {
  const comments: Comment[] = [];
  for (const [table] of html.matchAll(/<table\b[^>]*>[\s\S]*?<\/table>/gi)) {
    const rows = [...table.matchAll(/<tr\b[^>]*>([\s\S]*?)<\/tr>/gi)].map((row) =>
      [...row[1].matchAll(/<(td|th)\b[^>]*>([\s\S]*?)<\/\1>/gi)].map((cell) => cellText(cell[2])));
    const heading = rows.findIndex((row) => row.some((cell) => /^comments?$/i.test(cell.trim())));
    if (heading < 0) continue;
    const nameColumn = rows[heading].findIndex((cell) => /^satellite$/i.test(cell.trim()));
    const commentColumn = rows[heading].findIndex((cell) => /^comments?$/i.test(cell.trim()));
    if (nameColumn < 0) continue;
    for (const row of rows.slice(heading + 1)) {
      const nameCell = row[nameColumn]?.trim() ?? "";
      const firstLine = nameCell.split("\n")[0];
      const aliases = nameCell.match(/^[^\n]*(?:\n\s*)?(\([^\n]+?\))/)?.[1];
      const names = [...new Set([firstLine.replace(/\s*\(.*$/, ""),
        ...(aliases?.slice(1, -1).split(/\s+\/\s+/) ?? [])].map((name) => name.trim()).filter(Boolean))];
      const words = row[commentColumn]?.trim().split(/\s+/) ?? [];
      if (!names.length || !words[0]) continue;
      const text = words.length <= 25 ? words.join(" ") : `${words.slice(0, 25).join(" ")}…`;
      comments.push({ names, text, category });
    }
  }
  return comments;
}

export async function monitorAmsatComments(
  directory: URL,
  publish: (event: Record<string, unknown>) => void,
  signal: AbortSignal,
): Promise<void> {
  const destination = new URL("amsat-comments.json", directory);
  let cache: Cache = { retryAt: 0, pages: {} };
  try {
    const saved = await readJson(destination) as Partial<Cache>;
    if (typeof saved.retryAt === "number" && Number.isFinite(saved.retryAt) && saved.pages) {
      cache = { retryAt: saved.retryAt, pages: Object.fromEntries(Object.keys(pages).flatMap((category) => {
        const rows = saved.pages?.[category];
        return Array.isArray(rows) ? [[category, rows.filter((row) => row?.category === category &&
          Array.isArray(row.names) && row.names.every((name) => typeof name === "string") &&
          typeof row.text === "string")]] : [];
      })) };
    }
  } catch {
    // The next refresh can replace a missing or unreadable cache.
  }
  function send() {
    if (!signal.aborted) publish({ type: "amsatComments", comments: Object.values(cache.pages).flat() });
  }
  if (Object.keys(cache.pages).length) send();
  for (;;) {
    signal.throwIfAborted();
    const wait = Math.min(cache.retryAt - Date.now(), refreshInterval);
    if (wait > 0) await delay(wait, undefined, { signal });
    const results = await Promise.allSettled(Object.entries(pages).map(async ([category, slug]) => {
      const response = await fetch(`https://www.amsat.org/${slug}/`, {
        signal: AbortSignal.any([signal, AbortSignal.timeout(15_000)]),
        headers: { "User-Agent": "SatelliteStation/0.3.0 (private desktop client)", Accept: "text/html" },
        redirect: "error",
      });
      if (!response.ok) throw new Error(`AMSAT comments returned HTTP ${response.status}.`);
      const rows = parseAmsatComments(await response.text(), category);
      if (!rows.length) throw new Error("AMSAT returned no recognized comment rows.");
      return [category, rows] as const;
    }));
    signal.throwIfAborted();
    for (const result of results) if (result.status === "fulfilled") cache.pages[result.value[0]] = result.value[1];
    cache.retryAt = Date.now() + (results.every((result) => result.status === "fulfilled") ? refreshInterval : hour);
    send();
    const temporary = new URL(`amsat-comments-${randomUUID()}.tmp`, directory);
    try {
      await mkdir(directory, { recursive: true });
      await writeFile(temporary, JSON.stringify(cache));
      await rename(temporary, destination);
    } catch {
      await rm(temporary, { force: true }).catch(() => {});
    }
  }
}
