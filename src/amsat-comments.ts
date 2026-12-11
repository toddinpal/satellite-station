import { randomUUID } from "node:crypto";
import { mkdir, rename, rm, writeFile } from "node:fs/promises";
import { setTimeout as delay } from "node:timers/promises";
import { readJson } from "./profile.js";

const pages: Record<string, string> = {
  linear: "live-linear-satellites",
  fm: "live-fm-satellites",
  packet: "live-digipeater-satellites",
  image: "image-transmitting-satellites",
  other: "live-miscellaneous-mode-satellites",
  testing: "upcoming-satellites",
};
const hour = 60 * 60_000;
const refreshInterval = 12 * hour;
type Comment = { names: string[]; text: string; category: string; url: string };
type Cache = { version: 1; retryAt: number; pages: Record<string, Comment[]> };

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

function sourcePage(category: string) {
  return new URL("/" + (pages[category] ?? "amateur-satellite-index") + "/", "https://www.amsat.org");
}

function amsatLink(href: string, page: URL) {
  if (!href.trim()) return undefined;
  try {
    const url = new URL(cellText(href), page);
    if (url.protocol === "https:" && !url.username && !url.password && !url.port &&
        ["amsat.org", "www.amsat.org", "status.amsat.org"].includes(url.hostname)) return url.href;
  } catch {
    // Use the source listing when a row link cannot be resolved.
  }
}

function sourceLink(category: string, name: string) {
  const page = sourcePage(category);
  page.hash = ":~:text=" + encodeURIComponent(name).replaceAll("-", "%2D");
  return page.href;
}

export function parseAmsatComments(html: string, category: string): Comment[] {
  const comments: Comment[] = [];
  const page = sourcePage(category);
  for (const [table] of html.matchAll(/<table\b[^>]*>[\s\S]*?<\/table>/gi)) {
    const rows = [...table.matchAll(/<tr\b[^>]*>([\s\S]*?)<\/tr>/gi)].map((row) =>
      [...row[1].matchAll(/<(td|th)\b[^>]*>([\s\S]*?)<\/\1>/gi)].map((cell) => cell[2]));
    const heading = rows.findIndex((row) => row.some((cell) => /^comments?$/i.test(cellText(cell).trim())));
    if (heading < 0) continue;
    const header = rows[heading].map((cell) => cellText(cell).trim());
    const nameColumn = header.findIndex((cell) => /^satellite$/i.test(cell));
    const commentColumn = header.findIndex((cell) => /^comments?$/i.test(cell));
    if (nameColumn < 0) continue;
    for (const row of rows.slice(heading + 1)) {
      const nameHtml = row[nameColumn] ?? "";
      const nameCell = cellText(nameHtml).trim();
      const firstLine = nameCell.split("\n")[0];
      const aliases = nameCell.match(/^[^\n]*(?:\n\s*)?(\([^\n]+?\))/)?.[1];
      const names = [...new Set([firstLine.replace(/\s*\(.*$/, ""),
        ...(aliases?.slice(1, -1).split(/\s+\/\s+/) ?? [])].map((name) => name.trim()).filter(Boolean))];
      const href = [...nameHtml.matchAll(/<a\b[^>]*?\shref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/gi)]
        .map((match) => amsatLink(match[1] ?? match[2] ?? match[3], page)).find(Boolean);
      const words = cellText(row[commentColumn] ?? "").trim().split(/\s+/);
      if (!names.length || (!words[0] && !href)) continue;
      const text = words.length <= 25 ? words.join(" ") : `${words.slice(0, 25).join(" ")}…`;
      comments.push({ names, text, category, url: href ?? sourceLink(category, names[0]) });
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
  let cache: Cache = { version: 1, retryAt: 0, pages: {} };
  try {
    const saved = await readJson(destination) as Partial<Cache>;
    if (typeof saved.retryAt === "number" && Number.isFinite(saved.retryAt) && saved.pages) {
      cache = { version: 1, retryAt: saved.version === 1 ? saved.retryAt : 0,
        pages: Object.fromEntries(Object.keys(pages).flatMap((category) => {
        const rows = saved.pages?.[category];
        return Array.isArray(rows) ? [[category, rows.filter((row) => row?.category === category &&
          Array.isArray(row.names) && row.names.length > 0 && row.names.every((name) => typeof name === "string") &&
          typeof row.text === "string").map((row) => ({
          ...row, url: (typeof row.url === "string" && amsatLink(row.url, sourcePage(category))) ||
            sourceLink(category, row.names[0]),
        }))]] : [];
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
    const results = await Promise.allSettled(Object.keys(pages).map(async (category) => {
      const response = await fetch(sourcePage(category), {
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
