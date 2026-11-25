import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import type { Subtitle } from "../src/types.ts";
import { classifyTranscriptionFailure } from "../src/utils/transcription-error.ts";
import {
  buildFindRegExp,
  countReplacements,
  replaceAllInSubtitles,
  undoReplaceAll,
} from "../src/utils/replace-all.ts";

// ── Transcription failure kinds ──────────────────────────────────────────────

test("an audio export failure is always reported as a Resolve problem", () => {
  assert.equal(
    classifyTranscriptionFailure("Failed to normalize audio: os error 2", { isAudioExport: true }),
    "audioExport",
  );
});

test("graphics memory and GPU driver errors are recognised", () => {
  for (const message of [
    "Transcription failed: ggml_vulkan: Device memory allocation of size 1048576 failed. ErrorOutOfDeviceMemory",
    "Transcription failed: CUDA error: out of memory",
    "Transcription failed: failed to allocate buffer",
    "Transcription failed: vk::Queue::submit: ErrorDeviceLost",
  ]) {
    assert.equal(classifyTranscriptionFailure(message), "gpu", message);
  }
});

test("model download failures are recognised", () => {
  for (const message of [
    "Failed to prepare models: Failed to download 'ggml-large-v3.bin' from 'ggerganov/whisper.cpp': error sending request",
    "Failed to prepare models: Model validation failed for 'model.onnx' from 'repo'",
    "Transcription failed: dns error: failed to lookup address information",
  ]) {
    assert.equal(classifyTranscriptionFailure(message), "download", message);
  }
});

test("a download wrapper that mentions a timeout is not mistaken for a GPU fault", () => {
  assert.equal(
    classifyTranscriptionFailure("Failed to prepare models: operation timed out"),
    "download",
  );
});

test("unreadable source files are recognised", () => {
  for (const message of [
    "Failed to normalize audio: ffmpeg failed: input.xyz: Invalid data found when processing input",
    "Failed to normalize audio: Output file #0 does not contain any stream",
    "Transcription failed: The system cannot find the file specified. (os error 2)",
  ]) {
    assert.equal(classifyTranscriptionFailure(message), "fileRead", message);
  }
});

test("anything else is unknown", () => {
  assert.equal(classifyTranscriptionFailure("Transcription failed: index out of bounds"), "unknown");
  assert.equal(classifyTranscriptionFailure(""), "unknown");
});

// ── Replace all ──────────────────────────────────────────────────────────────

const sub = (id: number, text: string): Subtitle => ({ id, start: id, end: id + 1, text, words: [] });

test("Replace all counts every occurrence, not every subtitle", () => {
  const subs = [sub(0, "the cat and the dog"), sub(1, "The end"), sub(2, "nothing")];
  const re = buildFindRegExp("the", { caseSensitive: false, wholeWord: true });
  assert.equal(countReplacements(subs, re), 3);
  const caseSensitive = buildFindRegExp("the", { caseSensitive: true, wholeWord: true });
  assert.equal(countReplacements(subs, caseSensitive), 2);
});

test("an empty query matches nothing", () => {
  assert.equal(buildFindRegExp("   ", { caseSensitive: false, wholeWord: false }), null);
  assert.equal(countReplacements([sub(0, "x")], null), 0);
});

test("the replacement is literal text, so $& is not expanded", () => {
  const re = buildFindRegExp("cost", { caseSensitive: false, wholeWord: false });
  const { next, count } = replaceAllInSubtitles([sub(0, "cost")], re, "$&5");
  assert.equal(count, 1);
  assert.equal(next[0].text, "$&5");
});

test("untouched subtitles keep their identity", () => {
  const subs = [sub(0, "a b"), sub(1, "c")];
  const re = buildFindRegExp("a", { caseSensitive: false, wholeWord: false });
  const { next } = replaceAllInSubtitles(subs, re, "z");
  assert.notEqual(next[0], subs[0]);
  assert.equal(next[1], subs[1]);
});

test("undo restores the replaced text and keeps later edits elsewhere", () => {
  const before = [sub(0, "colour"), sub(1, "colour me"), sub(2, "plain")];
  const re = buildFindRegExp("colour", { caseSensitive: false, wholeWord: false });
  const { next: after } = replaceAllInSubtitles(before, re, "color");
  // The user edits subtitle 2 and re-edits subtitle 1 after replacing.
  const current = [after[0], { ...after[1], text: "colorful me" }, { ...after[2], text: "plain edited" }];
  const restored = undoReplaceAll(current, before, after);
  assert.ok(restored);
  assert.deepEqual(
    restored.map((s) => s.text),
    ["colour", "colorful me", "plain edited"],
  );
});

test("undo refuses when subtitles were split or merged since", () => {
  const before = [sub(0, "a"), sub(1, "a")];
  const re = buildFindRegExp("a", { caseSensitive: false, wholeWord: false });
  const { next: after } = replaceAllInSubtitles(before, re, "b");
  assert.equal(undoReplaceAll([after[0]], before, after), null);
});

// ── Every new string exists in all eight locales ─────────────────────────────

const here = path.dirname(fileURLToPath(import.meta.url));
const localesDir = path.join(here, "..", "src", "i18n", "locales");

function lookup(obj: unknown, key: string): unknown {
  return key.split(".").reduce<unknown>(
    (node, part) => (node && typeof node === "object" ? (node as Record<string, unknown>)[part] : undefined),
    obj,
  );
}

test("every locale has the replace, restyle, export and failure strings", () => {
  const keys = [
    "subtitles.search.replaceAllCount_other",
    "subtitles.search.replacedCount_other",
    "subtitles.search.undo",
    "subtitles.search.replaceUndone",
    "subtitles.search.undoUnavailable",
    "captions.batchStyle.applyAll",
    "captions.batchStyle.applyAllHint",
    "captions.batchStyle.confirmTitle",
    "captions.batchStyle.confirmBodyPreset",
    "captions.batchStyle.confirmBodyTemplate",
    "captions.batchStyle.confirmScope",
    "captions.batchStyle.confirmAction",
    "importExport.exportSaved",
    "importExport.exportFailedHint",
    "importExport.openFolder",
    "importExport.openFolderFailed",
    "errorDialog.exportFailed",
    "errorDialog.transcriptionFailed",
    "errorDialog.technicalDetails",
    "errorDialog.hint.gpu",
    "errorDialog.hint.download",
    "errorDialog.hint.audioExport",
    "errorDialog.hint.fileRead",
    "errorDialog.hint.unknown",
  ];
  const locales = readdirSync(localesDir);
  assert.equal(locales.length, 8);
  for (const locale of locales) {
    const json = JSON.parse(readFileSync(path.join(localesDir, locale, "translation.json"), "utf8"));
    for (const key of keys) {
      const value = lookup(json, key);
      assert.equal(typeof value, "string", `${locale}: ${key}`);
      assert.ok((value as string).length > 0, `${locale}: ${key}`);
    }
  }
});
