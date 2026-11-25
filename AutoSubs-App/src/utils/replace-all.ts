import type { Subtitle } from "@/types";

/**
 * Find-and-replace across every subtitle, with what is needed to show the
 * count up front and to undo afterwards.
 *
 * Kept free of runtime imports so it can be unit tested under plain Node.
 */

function escapeRegExp(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function buildFindRegExp(
  query: string,
  options: { caseSensitive: boolean; wholeWord: boolean },
): RegExp | null {
  const q = (query ?? "").trim();
  if (!q) return null;
  const escaped = escapeRegExp(q);
  const pattern = options.wholeWord ? `\\b${escaped}\\b` : escaped;
  return new RegExp(pattern, options.caseSensitive ? "g" : "gi");
}

/** Number of separate occurrences that Replace all would change. */
export function countReplacements(subtitles: Subtitle[], re: RegExp | null): number {
  if (!re) return 0;
  let total = 0;
  for (const s of subtitles) {
    total += ((s.text ?? "").match(re) ?? []).length;
  }
  return total;
}

export interface ReplaceAllResult {
  next: Subtitle[];
  count: number;
}

/** Replaces every occurrence. The replacement is literal text, never a pattern. */
export function replaceAllInSubtitles(
  subtitles: Subtitle[],
  re: RegExp | null,
  replacement: string,
): ReplaceAllResult {
  const count = countReplacements(subtitles, re);
  if (!re || count === 0) return { next: subtitles, count: 0 };
  const next = subtitles.map((s) => {
    const text = s.text ?? "";
    const replaced = text.replace(re, () => replacement);
    return replaced === text ? s : { ...s, text: replaced };
  });
  return { next, count };
}

/**
 * Puts back the text Replace all changed, leaving any edit made since then
 * alone. A subtitle is restored only while it still holds exactly the text
 * Replace all wrote. Returns null when the list has been restructured (split,
 * merged, re-transcribed), because positions no longer line up.
 */
export function undoReplaceAll(
  current: Subtitle[],
  before: Subtitle[],
  after: Subtitle[],
): Subtitle[] | null {
  if (current.length !== before.length || after.length !== before.length) return null;
  let changed = false;
  const restored = current.map((s, i) => {
    if (before[i].text === after[i].text) return s;
    if (s.id !== after[i].id || s.text !== after[i].text) return s;
    changed = true;
    return { ...s, text: before[i].text };
  });
  return changed ? restored : current;
}
