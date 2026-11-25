import assert from "node:assert/strict";
import { test } from "node:test";
import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import { fileURLToPath } from "node:url";
// @ts-expect-error -- plain .mjs maintainer script without type declarations
import * as codec from "./drb-codec.mjs";
// @ts-expect-error -- plain .mjs maintainer script without type declarations
import * as caption from "./caption-drb.mjs";

const here = path.dirname(fileURLToPath(import.meta.url));
const SHIPPED = path.join(here, "..", "src-tauri", "resources", "caption-bin.drb");
const SETTING = path.join(here, "..", "..", "Resolve-Integration", "autosubs-macro.setting");
const shipped = fs.readFileSync(SHIPPED);
const settingText = fs.readFileSync(SETTING, "latin1");

function blobs(buffer: Buffer) {
  const out: Array<{ tag: string; buf: Buffer }> = [];
  for (const e of codec.readZip(buffer).entries) {
    codec.mapHexBlobs(e.data.toString("utf8"), (buf: Buffer, tag: string) => {
      out.push({ tag, buf });
    });
  }
  return out;
}

test("the shipped .drb zip rewrites byte for byte", () => {
  assert.ok(codec.writeZip(codec.readZip(shipped)).equals(shipped));
});

test("every FieldsBlob and CompositionBA of the shipped .drb round-trips", () => {
  const all = blobs(shipped);
  assert.ok(all.length > 0);
  for (const { tag, buf } of all) {
    if (tag === "FieldsBlob") {
      const node = codec.decodeFieldsBlob(buf);
      assert.notEqual(node.kind, "opaque");
      assert.ok(codec.encodeFieldsBlob(node).equals(buf), "unchanged blob re-encodes identically");
      // Forced re-compression: same payload, consistent length field.
      const envs = node.kind === "envelope" ? [node.env] : [...node.children.values()].map((c: any) => c.env);
      for (const env of envs) {
        const again = codec.buildEnvelope({ ...env, stored: null });
        assert.equal(again.readUInt32BE(4), again.length - 8);
        assert.ok(codec.parseEnvelope(again).payload.equals(env.payload));
      }
    } else {
      const cba = codec.parseCompositionBA(buf);
      assert.ok(codec.serializeCompositionBA(cba).equals(buf));
      const raw = codec.qUncompress(buf);
      assert.ok(codec.serializeQtMap(codec.parseQtMap(raw)).equals(raw));
      // Forced re-compression of both zlib layers decodes to the same comp
      // text and tools (the outer bytes differ only by the inner stream).
      const texts = cba.comps.map((c: any) => [c.text, c.tools]);
      for (const comp of cba.comps) comp.toolsStream = null;
      const again = codec.parseCompositionBA(codec.serializeCompositionBA({ ...cba, stored: null }));
      assert.deepEqual(again.comps.map((c: any) => [c.text, c.tools]), texts);
      assert.deepEqual(again.map.entries.map((e: any) => e.key), cba.map.entries.map((e: any) => e.key));
    }
  }
});

test("media pool item names read and write through the FieldsBlob protobuf", () => {
  const env = codec.buildEnvelope({ version: 2, flag: codec.ENVELOPE_ZSTD, payload: Buffer.from("0a0412024142", "hex") });
  assert.equal(codec.itemNameFromFields(env), "AB");
  const renamed = codec.setItemNameInFields(env, "CaptionCentre Caption x");
  assert.equal(codec.itemNameFromFields(renamed), "CaptionCentre Caption x");
  assert.equal(renamed[8], codec.ENVELOPE_ZSTD);
  assert.ok(zlib.zstdDecompressSync(renamed.subarray(9)).length > 0);
});

test("UUIDs are found and replaced as ASCII and as UTF-16BE", () => {
  const u = "27ec124d-e3ff-48c6-bbba-dc5c1ac38b9f";
  const v = "00000000-1111-2222-3333-444444444444";
  const buf = Buffer.concat([Buffer.from(`x${u}y`, "latin1"), Buffer.from(u, "utf16le").swap16()]);
  assert.deepEqual([...codec.findUuids(buf)], [u]);
  const out = codec.replaceUuidsInBuffer(buf, new Map([[u, v]]));
  assert.equal(out.length, buf.length);
  assert.deepEqual([...codec.findUuids(out)], [v]);
});

test("compactLua drops comments and turns long strings into quoted ones, token for token", () => {
  const src = 'A = Op {\r\n\t-- note\r\n\tCode = [[\r\n\tlocal s = "q"\r\n\treturn s]],\r\n\tB = \'x\', --[==[ c ]==]\r\n}';
  const out = caption.compactLua(src);
  // Tabs stay literal and newlines become \n, as in comps Resolve writes.
  assert.equal(out, 'A = Op { Code = "\tlocal s = \\"q\\"\\n\treturn s", B = \'x\', }');
  assert.deepEqual(caption.luaTokens(out), caption.luaTokens(src));
});

const names = { binName: "CaptionCentre", displayName: "CaptionCentre Caption", toolName: "CaptionCentre" };

function counter() {
  let n = 0;
  return () => `00000000-0000-4000-8000-${String(++n).padStart(12, "0")}`;
}

test("the offline build passes every check and replaces every UUID", () => {
  const options = { settingText, ...names, templateVersion: "cc-test" };
  const built = caption.buildCaptionDrb(shipped, { ...options, freshUuid: counter() });
  assert.deepEqual(caption.checkCaptionDrb(built.buffer, options), []);
  const info = caption.inspectCaptionDrb(built.buffer);
  assert.ok(built.oldUuids.length > 0);
  for (const old of built.oldUuids) assert.ok(!info.uuids.has(old), `old UUID ${old} left`);
  assert.equal(info.uuids.size, built.uuidCount);
  assert.deepEqual(info.entryNames.filter((n: string) => n.includes("_")), ["MediaPool/Master/000_CaptionCentre/MpFolder.xml"]);
  const template = info.bins[0].clips.find((c: any) => c.macroRoot);
  assert.equal(template.xmlName, "CaptionCentre Caption cc-test");
  assert.equal(template.templateVersion, "cc-test");
  // The Basic Template clip keeps its tools.
  const before = caption.inspectCaptionDrb(shipped).bins[0].clips.find((c: any) => c.xmlName === "Basic Template");
  const after = info.bins[0].clips.find((c: any) => c.xmlName === "Basic Template");
  assert.equal(after.tools, before.tools);

  // A rebuild from the built file works the same way.
  const again = caption.buildCaptionDrb(built.buffer, { ...options, templateVersion: "cc-test2" });
  assert.deepEqual(caption.checkCaptionDrb(again.buffer, { ...options, templateVersion: "cc-test2" }), []);
});

test("the shipped .drb's caption comp parses as Lua and every script compiles", (t) => {
  const luajit = caption.findLuajit();
  if (!luajit) { t.skip("LuaJIT not found (set LUAJIT=<path to luajit.exe>)"); return; }
  const version = fs.readFileSync(path.join(here, "..", "src-tauri", "resources", "modules", "caption_template_version.lua"), "utf8")
    .match(/"([^"]+)"/)![1];
  assert.deepEqual(caption.checkCaptionDrb(shipped, { settingText, ...names, templateVersion: version, luajit }), []);
});

test("the setting check catches a ]] inside a [[ ]] script", () => {
  assert.deepEqual(caption.checkSettingLongStrings(settingText), []);
  const broken = "{ Tools = ordered() { A = Op { CustomData = { S = [[\n return t[u[1]][1]\n ]], } } } }";
  assert.equal(caption.checkSettingLongStrings(broken).length, 1);
});

test("the Lua check fails a comp whose script string was cut by ]]", (t) => {
  const luajit = caption.findLuajit();
  if (!luajit) { t.skip("LuaJIT not found (set LUAJIT=<path to luajit.exe>)"); return; }
  // What compactLua made of the broken macro: the rest of the script became code.
  const cut = '{ CaptionCentre = MacroOperator { CustomData = { F = "return function() return k[s[1"[1] end ]], }, '
    + 'Tools = ordered() { Template = TextPlus { } } }, MediaOut1 = MediaOut { } } \x00';
  const problems = caption.checkCaptionLua(cut, { toolName: "CaptionCentre", luajit });
  assert.ok(problems.some((p: string) => p.includes("not valid Lua")), problems.join("; "));
  // A script that parses as a string but not as Lua is reported by its path.
  const bad = '{ CaptionCentre = MacroOperator { CustomData = { F = "return function(\\n end" }, '
    + 'Tools = ordered() { Template = TextPlus { } } }, MediaOut1 = MediaOut { } } \x00';
  assert.ok(caption.checkCaptionLua(bad, { toolName: "CaptionCentre", luajit })
    .some((p: string) => p.startsWith("script CaptionCentre.CustomData.F does not compile")));
  // A comp without the Text+ tool.
  const noText = '{ CaptionCentre = MacroOperator { CustomData = { F = "return 1\\n" } }, MediaOut1 = MediaOut { } } \x00';
  assert.ok(caption.checkCaptionLua(noText, { toolName: "CaptionCentre", luajit })
    .some((p: string) => p.includes('"CaptionCentre/Template" TextPlus')));
});

test("checkCaptionDrb rejects the .drb whose macro was cut by ]] (cc-2026-11-26b)", (t) => {
  const luajit = caption.findLuajit();
  if (!luajit) { t.skip("LuaJIT not found (set LUAJIT=<path to luajit.exe>)"); return; }
  const broken = fs.readFileSync(path.join(here, "fixtures", "caption-bin-cut-macro.drb"));
  const problems = caption.checkCaptionDrb(broken, { ...names, templateVersion: "cc-2026-11-26b", luajit });
  assert.ok(problems.some((p: string) => p.includes("not valid Lua")), problems.join("; "));
});

test("checkCaptionDrb reports a wrong version stamp", () => {
  const options = { settingText, ...names, templateVersion: "cc-a" };
  const built = caption.buildCaptionDrb(shipped, options);
  const problems = caption.checkCaptionDrb(built.buffer, { ...options, templateVersion: "cc-b" });
  assert.ok(problems.length > 0);
});
