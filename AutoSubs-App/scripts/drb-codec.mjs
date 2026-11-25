// Reader and writer for DaVinci Resolve bin exports (.drb), enough to rewrite
// caption-bin.drb offline. No dependencies beyond Node (>= 22.15 for zstd).
//
// Layers, outermost first (decoded from Resolve 21.1 exports; see
// Resolve-Integration/docs/maintainer-template-release.md):
//
//   .drb            zip: project.xml, MediaPool/Master/MpFolder.xml,
//                   MediaPool/Master/<NNN_bin>/MpFolder.xml
//   <FieldsBlob>    hex. Starts with u32be 1: a Qt QVariantMap
//                   (u32be version, u32be count, then key/QVariant pairs).
//                   Starts with u32be 2: an "envelope" (below).
//   envelope        u32be version, u32be byte length of the rest, a flag byte
//                   (0x80 raw, 0x81 zstd frame) and the payload (protobuf for
//                   media pool items). QByteArray values inside a QVariantMap
//                   use the same envelope.
//   <CompositionBA> hex, Qt qCompress: u32be uncompressed length + zlib. Holds
//                   a QVariantMap {count, N_name, N_mediaIdList, N_data}.
//   N_data          Fusion comp text "Composition { ... Compressed = true, }",
//                   a NUL, u32le length of the tools text, then the tools text
//                   (a Lua table, NUL-terminated) as a zlib stream.

import zlib from 'zlib';

// ---------------------------------------------------------------------------
// Zip

const LOCAL_SIG = 0x04034b50;
const CENTRAL_SIG = 0x02014b50;
const EOCD_SIG = 0x06054b50;
const DESCRIPTOR_SIG = 0x08074b50;

/**
 * Every entry of a zip archive, with the header fields needed to write it
 * back the same way. `raw` is the stored (compressed) bytes, `data` the
 * uncompressed ones.
 */
export function readZip(buffer) {
  let eocd = -1;
  for (let i = buffer.length - 22; i >= Math.max(0, buffer.length - 65557); i -= 1) {
    if (buffer.readUInt32LE(i) === EOCD_SIG) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error('not a zip archive (no end of central directory)');
  const count = buffer.readUInt16LE(eocd + 10);
  const commentLength = buffer.readUInt16LE(eocd + 20);
  const comment = buffer.subarray(eocd + 22, eocd + 22 + commentLength);
  let offset = buffer.readUInt32LE(eocd + 16);
  const entries = [];
  for (let n = 0; n < count; n += 1) {
    if (buffer.readUInt32LE(offset) !== CENTRAL_SIG) throw new Error('corrupt central directory');
    const nameLength = buffer.readUInt16LE(offset + 28);
    const extraLength = buffer.readUInt16LE(offset + 30);
    const entryCommentLength = buffer.readUInt16LE(offset + 32);
    const entry = {
      versionMadeBy: buffer.readUInt16LE(offset + 4),
      versionNeeded: buffer.readUInt16LE(offset + 6),
      flags: buffer.readUInt16LE(offset + 8),
      method: buffer.readUInt16LE(offset + 10),
      time: buffer.readUInt16LE(offset + 12),
      date: buffer.readUInt16LE(offset + 14),
      crc: buffer.readUInt32LE(offset + 16),
      internalAttr: buffer.readUInt16LE(offset + 36),
      externalAttr: buffer.readUInt32LE(offset + 38),
      name: buffer.toString('utf8', offset + 46, offset + 46 + nameLength),
    };
    const compressedSize = buffer.readUInt32LE(offset + 20);
    const localOffset = buffer.readUInt32LE(offset + 42);
    if (buffer.readUInt32LE(localOffset) !== LOCAL_SIG) throw new Error(`corrupt local header for ${entry.name}`);
    const localNameLength = buffer.readUInt16LE(localOffset + 26);
    const localExtraLength = buffer.readUInt16LE(localOffset + 28);
    const dataStart = localOffset + 30 + localNameLength + localExtraLength;
    entry.raw = buffer.subarray(dataStart, dataStart + compressedSize);
    if (entry.method === 0) entry.data = entry.raw;
    else if (entry.method === 8) entry.data = zlib.inflateRawSync(entry.raw);
    else throw new Error(`unsupported compression method ${entry.method} for ${entry.name}`);
    if (zlib.crc32(entry.data) !== entry.crc) throw new Error(`CRC mismatch for ${entry.name}`);
    entries.push(entry);
    offset += 46 + nameLength + extraLength + entryCommentLength;
  }
  return { entries, comment };
}

/**
 * Writes a zip the way Resolve does (general flag bit 3 with the sizes also in
 * the local header, and a signed data descriptor after each entry). An entry
 * keeps its `raw` bytes when `raw` is given and still matches `data`'s CRC;
 * otherwise `data` is deflated.
 */
export function writeZip({ entries, comment = Buffer.alloc(0) }) {
  const parts = [];
  const centrals = [];
  let offset = 0;
  for (const e of entries) {
    const data = e.data;
    const crc = zlib.crc32(data);
    const method = e.method ?? 8;
    let raw = e.raw;
    if (!raw || e.crc !== crc) raw = method === 8 ? zlib.deflateRawSync(data, { level: 9 }) : data;
    const flags = e.flags ?? 0x0008;
    const name = Buffer.from(e.name, 'utf8');
    const local = Buffer.alloc(30);
    local.writeUInt32LE(LOCAL_SIG, 0);
    local.writeUInt16LE(e.versionNeeded ?? 20, 4);
    local.writeUInt16LE(flags, 6);
    local.writeUInt16LE(method, 8);
    local.writeUInt16LE(e.time ?? 0, 10);
    local.writeUInt16LE(e.date ?? 0x21, 12);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(raw.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(name.length, 26);
    parts.push(local, name, raw);
    let size = local.length + name.length + raw.length;
    if (flags & 0x0008) {
      const descriptor = Buffer.alloc(16);
      descriptor.writeUInt32LE(DESCRIPTOR_SIG, 0);
      descriptor.writeUInt32LE(crc, 4);
      descriptor.writeUInt32LE(raw.length, 8);
      descriptor.writeUInt32LE(data.length, 12);
      parts.push(descriptor);
      size += descriptor.length;
    }
    const central = Buffer.alloc(46);
    central.writeUInt32LE(CENTRAL_SIG, 0);
    central.writeUInt16LE(e.versionMadeBy ?? 0x031e, 4);
    central.writeUInt16LE(e.versionNeeded ?? 20, 6);
    central.writeUInt16LE(flags, 8);
    central.writeUInt16LE(method, 10);
    central.writeUInt16LE(e.time ?? 0, 12);
    central.writeUInt16LE(e.date ?? 0x21, 14);
    central.writeUInt32LE(crc, 16);
    central.writeUInt32LE(raw.length, 20);
    central.writeUInt32LE(data.length, 24);
    central.writeUInt16LE(name.length, 28);
    central.writeUInt16LE(e.internalAttr ?? 0, 36);
    central.writeUInt32LE(e.externalAttr ?? 0, 38);
    central.writeUInt32LE(offset, 42);
    centrals.push(central, name);
    offset += size;
  }
  const centralDir = Buffer.concat(centrals);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(EOCD_SIG, 0);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(centralDir.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(comment.length, 20);
  return Buffer.concat([...parts, centralDir, eocd, comment]);
}

// ---------------------------------------------------------------------------
// Envelope: u32be version, u32be length, flag (0x80 raw / 0x81 zstd), payload

export const ENVELOPE_RAW = 0x80;
export const ENVELOPE_ZSTD = 0x81;

export function isEnvelope(buf) {
  return buf.length >= 9
    && buf.readUInt32BE(4) === buf.length - 8
    && (buf[8] === ENVELOPE_RAW || buf[8] === ENVELOPE_ZSTD);
}

export function parseEnvelope(buf) {
  if (!isEnvelope(buf)) throw new Error('not an envelope (version, length, 0x80/0x81 flag)');
  const flag = buf[8];
  const stored = buf.subarray(9);
  const payload = flag === ENVELOPE_ZSTD ? zlib.zstdDecompressSync(stored) : stored;
  return { version: buf.readUInt32BE(0), flag, payload, stored };
}

export function buildEnvelope({ version, flag, payload, stored }) {
  let body;
  if (flag === ENVELOPE_RAW) body = payload;
  else if (stored && zstdMatches(stored, payload)) body = stored;
  else body = zlib.zstdCompressSync(payload);
  const head = Buffer.alloc(9);
  head.writeUInt32BE(version, 0);
  head.writeUInt32BE(body.length + 1, 4);
  head[8] = flag;
  return Buffer.concat([head, body]);
}

function zstdMatches(stored, payload) {
  try { return zlib.zstdDecompressSync(stored).equals(payload); } catch { return false; }
}

// ---------------------------------------------------------------------------
// Qt QVariantMap (QDataStream, big-endian)

const QT_BOOL = 1;
const QT_INT = 2;
const QT_UINT = 3;
const QT_LONGLONG = 4;
const QT_ULONGLONG = 5;
const QT_DOUBLE = 6;
const QT_STRING = 10;
const QT_STRINGLIST = 11;
const QT_BYTEARRAY = 12;
const FIXED_SIZES = { [QT_BOOL]: 1, [QT_INT]: 4, [QT_UINT]: 4, [QT_LONGLONG]: 8, [QT_ULONGLONG]: 8, [QT_DOUBLE]: 8 };
export const QT_TYPES = { QT_BOOL, QT_INT, QT_STRING, QT_STRINGLIST, QT_BYTEARRAY };

function readQString(buf, pos) {
  const len = buf.readUInt32BE(pos);
  if (len === 0xffffffff) return { value: null, end: pos + 4 };
  const swapped = Buffer.from(buf.subarray(pos + 4, pos + 4 + len)).swap16();
  return { value: swapped.toString('utf16le'), end: pos + 4 + len };
}

function writeQString(value) {
  if (value === null) return Buffer.from([0xff, 0xff, 0xff, 0xff]);
  const body = Buffer.from(value, 'utf16le').swap16();
  const head = Buffer.alloc(4);
  head.writeUInt32BE(body.length);
  return Buffer.concat([head, body]);
}

/** { version, entries: [{ key, type, isNull, value }] }. Fixed-size values stay as raw Buffers. */
export function parseQtMap(buf) {
  const version = buf.readUInt32BE(0);
  const count = buf.readUInt32BE(4);
  let pos = 8;
  const entries = [];
  for (let i = 0; i < count; i += 1) {
    const key = readQString(buf, pos);
    pos = key.end;
    const type = buf.readUInt32BE(pos);
    const isNull = buf[pos + 4];
    pos += 5;
    let value;
    if (type === QT_STRING) {
      const s = readQString(buf, pos);
      value = s.value; pos = s.end;
    } else if (type === QT_BYTEARRAY) {
      const len = buf.readUInt32BE(pos);
      if (len === 0xffffffff) { value = null; pos += 4; }
      else { value = buf.subarray(pos + 4, pos + 4 + len); pos += 4 + len; }
    } else if (type === QT_STRINGLIST) {
      const n = buf.readUInt32BE(pos);
      pos += 4;
      value = [];
      for (let j = 0; j < n; j += 1) {
        const s = readQString(buf, pos);
        value.push(s.value); pos = s.end;
      }
    } else if (FIXED_SIZES[type]) {
      value = buf.subarray(pos, pos + FIXED_SIZES[type]);
      pos += FIXED_SIZES[type];
    } else {
      throw new Error(`unsupported QVariant type ${type} for key "${key.value}"`);
    }
    entries.push({ key: key.value, type, isNull, value });
  }
  if (pos !== buf.length) throw new Error(`QVariantMap has ${buf.length - pos} trailing bytes`);
  return { version, entries };
}

export function serializeQtMap({ version, entries }) {
  const head = Buffer.alloc(8);
  head.writeUInt32BE(version, 0);
  head.writeUInt32BE(entries.length, 4);
  const parts = [head];
  for (const { key, type, isNull, value } of entries) {
    parts.push(writeQString(key));
    const t = Buffer.alloc(5);
    t.writeUInt32BE(type, 0);
    t[4] = isNull;
    parts.push(t);
    if (type === QT_STRING) parts.push(writeQString(value));
    else if (type === QT_BYTEARRAY) {
      const len = Buffer.alloc(4);
      len.writeUInt32BE(value === null ? 0xffffffff : value.length);
      parts.push(len);
      if (value !== null) parts.push(value);
    } else if (type === QT_STRINGLIST) {
      const n = Buffer.alloc(4);
      n.writeUInt32BE(value.length);
      parts.push(n, ...value.map(writeQString));
    } else parts.push(value);
  }
  return Buffer.concat(parts);
}

export function qtMapGet(map, key) {
  return map.entries.find((e) => e.key === key);
}

// ---------------------------------------------------------------------------
// qCompress (u32be length + zlib)

export function qUncompress(buf) {
  const data = zlib.inflateSync(buf.subarray(4));
  if (data.length !== buf.readUInt32BE(0)) {
    throw new Error(`qCompress length ${buf.readUInt32BE(0)} does not match ${data.length} inflated bytes`);
  }
  return data;
}

export function qCompress(data) {
  const head = Buffer.alloc(4);
  head.writeUInt32BE(data.length);
  return Buffer.concat([head, zlib.deflateSync(data)]);
}

// ---------------------------------------------------------------------------
// Fusion comp data (N_data of a CompositionBA)

/** { text, tools } as latin1 strings; `tools` keeps its trailing NUL. */
export function parseCompData(buf) {
  const nul = buf.indexOf(0);
  if (nul < 0) return { text: buf.toString('latin1'), tools: null };
  const text = buf.toString('latin1', 0, nul);
  const length = buf.readUInt32LE(nul + 1);
  const tools = zlib.inflateSync(buf.subarray(nul + 5));
  if (tools.length !== length) throw new Error(`comp tools length ${length} does not match ${tools.length} inflated bytes`);
  return { text, tools: tools.toString('latin1'), toolsStream: buf.subarray(nul + 5) };
}

export function serializeCompData({ text, tools, toolsStream }) {
  const head = Buffer.from(text, 'latin1');
  if (tools === null) return head;
  const toolsBuf = Buffer.from(tools, 'latin1');
  let stream = toolsStream;
  if (!stream || !safeInflate(stream)?.equals(toolsBuf)) stream = zlib.deflateSync(toolsBuf, { level: 9 });
  const len = Buffer.alloc(5);
  len.writeUInt32LE(toolsBuf.length, 1);
  return Buffer.concat([head, len, stream]);
}

function safeInflate(buf) {
  try { return zlib.inflateSync(buf); } catch { return null; }
}

/**
 * A <CompositionBA> payload, fully decoded: { map, comps: [{ text, tools }] }
 * where comps[i] is the parsed "i_data" entry.
 */
export function parseCompositionBA(buf) {
  const map = parseQtMap(qUncompress(buf));
  const count = qtMapGet(map, 'count');
  const n = count ? count.value.readInt32BE(0) : 0;
  const comps = [];
  for (let i = 0; i < n; i += 1) comps.push(parseCompData(qtMapGet(map, `${i}_data`).value));
  return { map, comps, stored: buf };
}

export function serializeCompositionBA({ map, comps, stored }) {
  comps.forEach((comp, i) => { qtMapGet(map, `${i}_data`).value = serializeCompData(comp); });
  const data = serializeQtMap(map);
  if (stored && safeQUncompress(stored)?.equals(data)) return stored;
  return qCompress(data);
}

function safeQUncompress(buf) {
  try { return qUncompress(buf); } catch { return null; }
}

// ---------------------------------------------------------------------------
// Protobuf (wire format only)

function readVarint(buf, pos) {
  let value = 0n;
  let shift = 0n;
  for (;;) {
    const b = buf[pos];
    if (b === undefined) throw new Error('truncated varint');
    pos += 1;
    value |= BigInt(b & 0x7f) << shift;
    if (!(b & 0x80)) return { value, end: pos };
    shift += 7n;
  }
}

function writeVarint(value) {
  let v = BigInt(value);
  const out = [];
  do {
    let b = Number(v & 0x7fn);
    v >>= 7n;
    if (v) b |= 0x80;
    out.push(b);
  } while (v);
  return Buffer.from(out);
}

/** [{ field, wire, value }]: value is a BigInt (varint) or a Buffer (fixed / length-delimited). */
export function parseProtobuf(buf) {
  const fields = [];
  let pos = 0;
  while (pos < buf.length) {
    const tag = readVarint(buf, pos);
    pos = tag.end;
    const field = Number(tag.value >> 3n);
    const wire = Number(tag.value & 7n);
    let value;
    if (wire === 0) { const v = readVarint(buf, pos); value = v.value; pos = v.end; }
    else if (wire === 1) { value = buf.subarray(pos, pos + 8); pos += 8; }
    else if (wire === 5) { value = buf.subarray(pos, pos + 4); pos += 4; }
    else if (wire === 2) {
      const len = readVarint(buf, pos);
      pos = len.end;
      value = buf.subarray(pos, pos + Number(len.value));
      pos += Number(len.value);
    } else throw new Error(`unsupported protobuf wire type ${wire}`);
    if (pos > buf.length) throw new Error('truncated protobuf');
    fields.push({ field, wire, value });
  }
  return fields;
}

export function serializeProtobuf(fields) {
  const parts = [];
  for (const { field, wire, value } of fields) {
    parts.push(writeVarint((BigInt(field) << 3n) | BigInt(wire)));
    if (wire === 0) parts.push(writeVarint(value));
    else if (wire === 2) parts.push(writeVarint(value.length), value);
    else parts.push(value);
  }
  return Buffer.concat(parts);
}

// ---------------------------------------------------------------------------
// Media pool item names (protobuf field 1 -> field 2)

/** The clip name carried in a media pool item's FieldsBlob envelope, or null. */
export function itemNameFromFields(blob) {
  const env = parseEnvelope(blob);
  const outer = parseProtobuf(env.payload).find((f) => f.field === 1 && f.wire === 2);
  if (!outer) return null;
  const name = parseProtobuf(outer.value).find((f) => f.field === 2 && f.wire === 2);
  return name ? name.value.toString('utf8') : null;
}

export function setItemNameInFields(blob, name) {
  const env = parseEnvelope(blob);
  const fields = parseProtobuf(env.payload);
  const outer = fields.find((f) => f.field === 1 && f.wire === 2);
  if (!outer) throw new Error('media pool item fields have no field 1');
  const inner = parseProtobuf(outer.value);
  const nameField = inner.find((f) => f.field === 2 && f.wire === 2);
  if (!nameField) throw new Error('media pool item fields have no name (field 1.2)');
  nameField.value = Buffer.from(name, 'utf8');
  outer.value = serializeProtobuf(inner);
  return buildEnvelope({ ...env, payload: serializeProtobuf(fields) });
}

// ---------------------------------------------------------------------------
// Hex blobs inside the XML

export function hexBlobs(xml, tag) {
  const re = new RegExp(`<${tag}>([0-9a-fA-F]+)</${tag}>`, 'g');
  return [...xml.matchAll(re)].map((m) => ({ hex: m[1], index: m.index, buf: Buffer.from(m[1], 'hex') }));
}

/** Calls `fn(buf, tag)` on every <FieldsBlob> and <CompositionBA>; a returned Buffer replaces it. */
export function mapHexBlobs(xml, fn) {
  return xml.replace(/<(FieldsBlob|CompositionBA)>([0-9a-fA-F]+)<\/\1>/g, (whole, tag, hex) => {
    const out = fn(Buffer.from(hex, 'hex'), tag);
    return out ? `<${tag}>${out.toString('hex')}</${tag}>` : whole;
  });
}

// ---------------------------------------------------------------------------
// Decoding a whole FieldsBlob, for round-trip checks and UUID rewriting

/**
 * Decodes a FieldsBlob into a tree: { kind: 'qtmap', map, children } or
 * { kind: 'envelope', env } or { kind: 'opaque', buf }. QByteArray values of a
 * QVariantMap that hold an envelope are decoded as children.
 */
export function decodeFieldsBlob(buf) {
  if (isEnvelope(buf)) return { kind: 'envelope', env: parseEnvelope(buf) };
  if (buf.length >= 8 && buf.readUInt32BE(0) === 1) {
    const map = parseQtMap(buf);
    const children = new Map();
    for (const e of map.entries) {
      if (e.type === QT_BYTEARRAY && e.value && isEnvelope(e.value)) {
        children.set(e.key, { kind: 'envelope', env: parseEnvelope(e.value) });
      }
    }
    return { kind: 'qtmap', map, children };
  }
  return { kind: 'opaque', buf };
}

export function encodeFieldsBlob(node) {
  if (node.kind === 'envelope') return buildEnvelope(node.env);
  if (node.kind === 'opaque') return node.buf;
  for (const e of node.map.entries) {
    const child = node.children.get(e.key);
    if (child) e.value = buildEnvelope(child.env);
  }
  return serializeQtMap(node.map);
}

// ---------------------------------------------------------------------------
// UUIDs

const UUID_SOURCE = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}';
export const UUID_RE = new RegExp(UUID_SOURCE, 'g');
const HEX16 = (n) => `(?:\\x00[0-9a-fA-F]){${n}}`;
const UUID16_RE = new RegExp([8, 4, 4, 4, 12].map(HEX16).join('\\x00-'), 'g');

/** UUIDs written as ASCII or as UTF-16BE inside `buf` (lower-cased). */
export function findUuids(buf) {
  const s = buf.toString('latin1');
  const found = new Set();
  for (const m of s.matchAll(UUID_RE)) found.add(m[0].toLowerCase());
  for (const m of s.matchAll(UUID16_RE)) found.add(m[0].replace(/\x00/g, '').toLowerCase());
  return found;
}

/** Replaces every UUID (ASCII or UTF-16BE) in `buf` that `map` knows; lengths never change. */
export function replaceUuidsInBuffer(buf, map) {
  const s = buf.toString('latin1');
  const swap = (u) => {
    const next = map.get(u.toLowerCase());
    if (!next) return u;
    return u === u.toUpperCase() && /[A-F]/.test(u) ? next.toUpperCase() : next;
  };
  const out = s
    .replace(UUID_RE, swap)
    .replace(UUID16_RE, (m) => swap(m.replace(/\x00/g, '')).replace(/(.)/g, '\x00$1'));
  return out === s ? buf : Buffer.from(out, 'latin1');
}

export function replaceUuidsInString(s, map) {
  return s.replace(UUID_RE, (u) => map.get(u.toLowerCase()) ?? u);
}
