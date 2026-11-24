import assert from "node:assert/strict";
import { test } from "node:test";
import zlib from "node:zlib";
// @ts-expect-error -- plain .mjs maintainer script without type declarations
import { luaLongString, drbBins } from "./build-caption-template.mjs";

// Builds a zip with one entry per [name, text, deflate] tuple.
function makeZip(entries: Array<[string, string, boolean]>): Buffer {
  const locals: Buffer[] = [];
  const centrals: Buffer[] = [];
  let offset = 0;
  for (const [name, text, deflate] of entries) {
    const raw = Buffer.from(text, "utf8");
    const data = deflate ? zlib.deflateRawSync(raw) : raw;
    const nameBuf = Buffer.from(name, "utf8");
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(deflate ? 8 : 0, 8);
    local.writeUInt32LE(data.length, 18);
    local.writeUInt32LE(raw.length, 22);
    local.writeUInt16LE(nameBuf.length, 26);
    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(deflate ? 8 : 0, 10);
    central.writeUInt32LE(data.length, 20);
    central.writeUInt32LE(raw.length, 24);
    central.writeUInt16LE(nameBuf.length, 28);
    central.writeUInt32LE(offset, 42);
    locals.push(local, nameBuf, data);
    centrals.push(central, nameBuf);
    offset += local.length + nameBuf.length + data.length;
  }
  const centralDir = Buffer.concat(centrals);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(centralDir.length, 12);
  eocd.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, centralDir, eocd]);
}

test("lua long strings never contain their own closing bracket", () => {
  assert.equal(luaLongString("plain"), "[[plain]]");
  assert.equal(luaLongString("a]]b"), "[=[a]]b]=]");
  assert.equal(luaLongString("a]]b]=]c"), "[==[a]]b]=]c]==]");
  // Lua drops a newline right after the opening bracket, so one is added.
  assert.equal(luaLongString("\nx"), "[[\n\nx]]");
});

test("drbBins lists each bin's clip names from a .drb", () => {
  const folder = (name: string, clips: string[]) =>
    `<?xml version="1.0"?><Sm2MpFolder><Name>${name}</Name><MediaVec>` +
    clips.map((c) => `<Element><Sm2MpGenerator><Name>${c}</Name></Sm2MpGenerator></Element>`).join("") +
    "</MediaVec></Sm2MpFolder>";
  const zip = makeZip([
    ["project.xml", "<Project/>", false],
    ["MediaPool/Master/MpFolder.xml", folder("Master", []), true],
    ["MediaPool/Master/000_CaptionCentre/MpFolder.xml",
      folder("CaptionCentre", ["CaptionCentre Caption cc-2026-11-24"]), true],
  ]);
  assert.deepEqual(drbBins(zip), [
    { binName: "CaptionCentre", clipNames: ["CaptionCentre Caption cc-2026-11-24"] },
  ]);
});

test("drbBins rejects a file that is not a zip", () => {
  assert.throws(() => drbBins(Buffer.from("not a zip at all, just some bytes here")));
});
