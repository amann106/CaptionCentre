// Builds and inspects CaptionCentre's caption-bin.drb without Resolve, by
// rewriting an existing caption bin export (see drb-codec.mjs for the format).
//
// What a build changes in the base .drb:
//   - the bin's name (and its zip folder "NNN_<name>") -> BIN_NAME
//   - the template clip's name (XML <Name> and the name inside its
//     FieldsBlob) -> "<DISPLAY_NAME> <version>"
//   - the template clip's Fusion tools -> the macro from
//     Resolve-Integration/autosubs-macro.setting plus the base's MediaOut1
//   - the comp's CustomData -> { TEMPLATE_ID, CaptionCentre = { TemplateVersion } }
//     (what comp:SetData("CaptionCentre.TemplateVersion", v) stores)
//   - project.xml's <ProjectName> -> BIN_NAME
//   - every UUID in every layer -> a fresh one (same old -> same new), so the
//     bin never shares ids with an AutoSubs bin in the same project
// Everything else (the "Basic Template" clip, frame rate, duration, comp
// settings) is kept byte for byte.

import crypto from 'crypto';
import fs from 'fs';
import os from 'os';
import path from 'path';
import { spawnSync } from 'child_process';
import { fileURLToPath } from 'url';
import {
  readZip, writeZip, mapHexBlobs, decodeFieldsBlob, encodeFieldsBlob,
  parseCompositionBA, serializeCompositionBA, itemNameFromFields, setItemNameInFields,
  findUuids, replaceUuidsInBuffer, replaceUuidsInString, QT_TYPES,
} from './drb-codec.mjs';

// ---------------------------------------------------------------------------
// Lua lexing (enough to move tables around and compare them token by token)

function longBracketLevel(text, pos) {
  // `[==[` at pos -> level (2), or -1 when there is no long bracket.
  if (text[pos] !== '[') return -1;
  let i = pos + 1;
  while (text[i] === '=') i += 1;
  return text[i] === '[' ? i - pos - 1 : -1;
}

/**
 * Splits Lua source into items { kind, text, start, end }: 'ws', 'comment',
 * 'string' (quoted), 'long' (long bracket string) and 'code' (one character).
 */
export function luaItems(text) {
  const items = [];
  let pos = 0;
  const push = (kind, end) => { items.push({ kind, text: text.slice(pos, end), start: pos, end }); pos = end; };
  while (pos < text.length) {
    const ch = text[pos];
    if (/[ \t\r\n\f\v]/.test(ch)) {
      let end = pos + 1;
      while (end < text.length && /[ \t\r\n\f\v]/.test(text[end])) end += 1;
      push('ws', end);
    } else if (ch === '-' && text[pos + 1] === '-') {
      const level = longBracketLevel(text, pos + 2);
      if (level >= 0) {
        const close = `]${'='.repeat(level)}]`;
        const end = text.indexOf(close, pos + 4 + level);
        if (end < 0) throw new Error('unterminated long comment');
        push('comment', end + close.length);
      } else {
        let end = pos + 2;
        while (end < text.length && text[end] !== '\n' && text[end] !== '\r') end += 1;
        push('comment', end);
      }
    } else if (ch === '"' || ch === "'") {
      let end = pos + 1;
      while (end < text.length && text[end] !== ch) {
        if (text[end] === '\\') end += 1;
        else if (text[end] === '\n') throw new Error('unterminated string');
        end += 1;
      }
      if (end >= text.length) throw new Error('unterminated string');
      push('string', end + 1);
    } else if (ch === '[' && longBracketLevel(text, pos) >= 0) {
      const level = longBracketLevel(text, pos);
      const close = `]${'='.repeat(level)}]`;
      const end = text.indexOf(close, pos + 2 + level);
      if (end < 0) throw new Error('unterminated long string');
      push('long', end + close.length);
    } else {
      push('code', pos + 1);
    }
  }
  return items;
}

/** The value of a Lua string literal (quoted or long bracket), as Lua reads it. */
export function luaStringValue(item) {
  const t = item.text;
  if (item.kind === 'long') {
    const level = longBracketLevel(t, 0);
    let body = t.slice(level + 2, t.length - level - 2);
    body = body.replace(/^(\r\n|\n\r|\n|\r)/, '');
    return body.replace(/\r\n|\n\r|\n|\r/g, '\n');
  }
  const body = t.slice(1, -1);
  const simple = { n: '\n', t: '\t', r: '\r', a: '\x07', b: '\b', f: '\f', v: '\v', '\\': '\\', '"': '"', "'": "'", '\n': '\n', '\r': '\n' };
  return body.replace(/\\(\d{1,3}|.|\n|\r)/gs, (_, e) => {
    if (/^\d/.test(e)) return String.fromCharCode(Number(e));
    if (e in simple) return simple[e];
    throw new Error(`unsupported escape \\${e} in Lua string`);
  });
}

/** A double-quoted Lua literal for `value`, escaped the way Fusion writes comps. */
export function luaQuote(value) {
  return `"${value.replace(/[\\"\n\r\x00-\x08\x0b-\x1f\x7f]/g, (c) => {
    if (c === '\\') return '\\\\';
    if (c === '"') return '\\"';
    if (c === '\n') return '\\n';
    if (c === '\r') return '\\r';
    return `\\${c.charCodeAt(0).toString().padStart(3, '0')}`;
  })}"`;
}

/**
 * Fusion's compact comp form of Lua source: comments dropped, whitespace
 * runs collapsed to one space, long strings rewritten as quoted strings.
 * Token for token the same Lua.
 */
export function compactLua(text) {
  let out = '';
  let space = false;
  for (const item of luaItems(text)) {
    if (item.kind === 'ws' || item.kind === 'comment') { space = true; continue; }
    if (space && out) out += ' ';
    space = false;
    out += item.kind === 'long' ? luaQuote(luaStringValue(item)) : item.text;
  }
  return out;
}

/** Tokens for comparing two pieces of Lua: code runs and string values. */
export function luaTokens(text) {
  const tokens = [];
  let run = '';
  const flush = () => { if (run) tokens.push(`c:${run}`); run = ''; };
  for (const item of luaItems(text)) {
    if (item.kind === 'code') run += item.text;
    else {
      flush();
      if (item.kind === 'string' || item.kind === 'long') tokens.push(`s:${luaStringValue(item)}`);
    }
  }
  flush();
  return tokens;
}

/** Index just past the `}` matching the `{` at `open` (strings and comments skipped). */
export function matchBrace(text, open) {
  if (text[open] !== '{') throw new Error(`no '{' at ${open}`);
  let depth = 0;
  for (const item of luaItems(text.slice(open))) {
    if (item.kind !== 'code') continue;
    if (item.text === '{') depth += 1;
    else if (item.text === '}') {
      depth -= 1;
      if (depth === 0) return open + item.end;
    }
  }
  throw new Error('unbalanced braces');
}

/** Depth of `{` nesting at `pos` (strings and comments skipped). */
function braceDepthAt(text, pos) {
  let depth = 0;
  for (const item of luaItems(text.slice(0, pos))) {
    if (item.kind !== 'code') continue;
    if (item.text === '{') depth += 1;
    else if (item.text === '}') depth -= 1;
  }
  return depth;
}

/**
 * The top-level entries of a Lua table text "{ a = X {...}, b = ... }" as
 * [{ name, text }] (text without the trailing comma). Only `name = value`
 * entries, which is all a Fusion tool list holds.
 */
export function tableEntries(text) {
  const entries = [];
  let depth = 0;
  let start = -1;
  let pending = false;
  const close = (end) => {
    if (start >= 0) {
      const body = text.slice(start, end).trimEnd();
      const m = body.match(/^([A-Za-z_][A-Za-z0-9_]*)\s*=/);
      if (!m) throw new Error(`unexpected table entry: ${body.slice(0, 60)}`);
      entries.push({ name: m[1], text: body });
    }
    start = -1;
  };
  for (const item of luaItems(text)) {
    const code = item.kind === 'code' ? item.text : null;
    if (depth === 1 && pending && item.kind !== 'ws' && item.kind !== 'comment' && code !== ',' && code !== '}') {
      start = item.start;
      pending = false;
    }
    if (code === '{') {
      depth += 1;
      if (depth === 1) pending = true;
    } else if (code === '}') {
      if (depth === 1) { close(item.start); pending = false; }
      depth -= 1;
    } else if (code === ',' && depth === 1) {
      close(item.start);
      pending = true;
    }
  }
  return entries;
}

// ---------------------------------------------------------------------------
// The macro

/** The body of `Tools = ordered() { ... }` of a .setting file, entries as [{ name, text }]. */
export function settingTools(settingText) {
  const m = /\bTools\s*=\s*ordered\(\)\s*\{/.exec(settingText);
  if (!m) throw new Error('the .setting has no "Tools = ordered() {" table');
  const open = m.index + m[0].length - 1;
  return tableEntries(settingText.slice(open, matchBrace(settingText, open)));
}

/** The comp's tools text: the macro's tools in comp form plus `mediaOut`, NUL-terminated. */
export function compToolsText(settingText, mediaOut) {
  const entries = settingTools(settingText).filter((e) => e.name !== 'MediaOut1');
  const body = entries.map((e) => `${compactLua(e.text)}, `).join('');
  return `{ ${body}${compactLua(mediaOut)} } \x00`;
}

// ---------------------------------------------------------------------------
// Comp text

/** [start, end) of the Composition's own `CustomData = { ... }`. */
function customDataSpan(compText) {
  const re = /\bCustomData\s*=\s*\{/g;
  for (let m = re.exec(compText); m; m = re.exec(compText)) {
    if (braceDepthAt(compText, m.index) === 1) {
      const open = m.index + m[0].length - 1;
      return [m.index, matchBrace(compText, open)];
    }
  }
  return null;
}

export function compCustomData(compText) {
  const span = customDataSpan(compText);
  return span ? compText.slice(span[0], span[1]) : null;
}

export function setCompCustomData(compText, { templateVersion }) {
  const span = customDataSpan(compText);
  if (!span) throw new Error('the template comp has no CustomData table');
  const old = compText.slice(span[0], span[1]);
  const templateId = /\bTEMPLATE_ID\s*=\s*"([^"]*)"/.exec(old)?.[1] ?? 'Text+';
  const next = `CustomData = { TEMPLATE_ID = ${luaQuote(templateId)}, CaptionCentre = { TemplateVersion = ${luaQuote(templateVersion)} } }`;
  return compText.slice(0, span[0]) + next + compText.slice(span[1]);
}

/** The TemplateVersion stamped by comp:SetData("CaptionCentre.TemplateVersion", v), or null. */
export function compTemplateVersion(compText) {
  const data = compCustomData(compText);
  const m = data && /\bCaptionCentre\s*=\s*\{[^{}]*\bTemplateVersion\s*=\s*"([^"]*)"/.exec(data);
  return m ? m[1] : null;
}

// ---------------------------------------------------------------------------
// The archive

const BIN_ENTRY_RE = /^MediaPool\/Master\/(\d+)_([^/]+)\/MpFolder\.xml$/;
const GENERATOR_RE = /<Sm2MpGenerator DbId="[^"]*">[\s\S]*?<\/Sm2MpGenerator>/g;

function xmlText(s) {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

/** The tools text of a generator element's first comp, or null. */
function generatorComp(generatorXml) {
  const m = /<CompositionBA>([0-9a-fA-F]+)<\/CompositionBA>/.exec(generatorXml);
  if (!m) return null;
  const cba = parseCompositionBA(Buffer.from(m[1], 'hex'));
  return cba.comps[0] ?? null;
}

function isMacroClip(generatorXml) {
  const comp = generatorComp(generatorXml);
  return Boolean(comp?.tools && /^\{\s*[A-Za-z_][A-Za-z0-9_]*\s*=\s*MacroOperator\s*\{/.test(comp.tools));
}

/** Every UUID in every layer of the archive's entries. */
export function archiveUuids(entries) {
  const found = new Set();
  const add = (buf) => { for (const u of findUuids(buf)) found.add(u); };
  for (const e of entries) {
    const xml = e.data.toString('utf8');
    add(Buffer.from(xml.replace(/<(FieldsBlob|CompositionBA)>[0-9a-fA-F]+<\/\1>/g, ''), 'utf8'));
    mapHexBlobs(xml, (buf, tag) => {
      add(buf);
      if (tag === 'FieldsBlob') {
        const node = decodeFieldsBlob(buf);
        if (node.kind === 'envelope') add(node.env.payload);
        if (node.kind === 'qtmap') for (const child of node.children.values()) add(child.env.payload);
      } else {
        const cba = parseCompositionBA(buf);
        for (const c of cba.comps) {
          add(Buffer.from(c.text, 'latin1'));
          if (c.tools) add(Buffer.from(c.tools, 'latin1'));
        }
        for (const entry of cba.map.entries) {
          if (entry.type === QT_TYPES.QT_STRINGLIST) add(Buffer.from(entry.value.join('\n'), 'utf8'));
        }
      }
    });
  }
  return found;
}

function remapFieldsBlob(buf, map) {
  const node = decodeFieldsBlob(buf);
  if (node.kind === 'envelope') {
    node.env = { ...node.env, payload: replaceUuidsInBuffer(node.env.payload, map) };
    return encodeFieldsBlob(node);
  }
  if (node.kind === 'opaque') return replaceUuidsInBuffer(buf, map);
  for (const e of node.map.entries) {
    const child = node.children.get(e.key);
    if (child) child.env = { ...child.env, payload: replaceUuidsInBuffer(child.env.payload, map) };
    else if (e.type === QT_TYPES.QT_STRING && e.value !== null) e.value = replaceUuidsInString(e.value, map);
    else if (e.type === QT_TYPES.QT_STRINGLIST) e.value = e.value.map((s) => (s === null ? s : replaceUuidsInString(s, map)));
    else if (e.type === QT_TYPES.QT_BYTEARRAY && e.value) e.value = replaceUuidsInBuffer(e.value, map);
  }
  return encodeFieldsBlob(node);
}

function remapCompositionBA(buf, map) {
  const cba = parseCompositionBA(buf);
  for (const c of cba.comps) {
    c.text = replaceUuidsInString(c.text, map);
    if (c.tools) c.tools = replaceUuidsInString(c.tools, map);
  }
  for (const e of cba.map.entries) {
    if (e.type === QT_TYPES.QT_STRINGLIST) e.value = e.value.map((s) => (s === null ? s : replaceUuidsInString(s, map)));
    else if (e.type === QT_TYPES.QT_STRING && e.value !== null) e.value = replaceUuidsInString(e.value, map);
  }
  return serializeCompositionBA(cba);
}

/** Rewrites every UUID of the archive through `map` (old lower-case -> new). */
function remapUuids(entries, map) {
  for (const e of entries) {
    let xml = e.data.toString('utf8');
    xml = mapHexBlobs(xml, (buf, tag) => (tag === 'FieldsBlob' ? remapFieldsBlob(buf, map) : remapCompositionBA(buf, map)));
    // Outside the blobs (hex blobs cannot hold a dashed UUID).
    xml = replaceUuidsInString(xml, map);
    e.data = Buffer.from(xml, 'utf8');
  }
}

/**
 * Builds the CaptionCentre caption bin from `baseDrb` (a caption bin export
 * holding one bin with a macro title clip). Returns { buffer, uuidCount }.
 */
export function buildCaptionDrb(baseDrb, { settingText, binName, displayName, toolName, templateVersion, freshUuid = crypto.randomUUID }) {
  const zip = readZip(baseDrb);
  const binEntries = zip.entries.filter((e) => BIN_ENTRY_RE.test(e.name));
  if (binEntries.length !== 1) throw new Error(`the base .drb must hold exactly one bin (found ${binEntries.length})`);
  const binEntry = binEntries[0];
  const [, prefix] = BIN_ENTRY_RE.exec(binEntry.name);
  const clipName = `${displayName} ${templateVersion}`;

  // The macro, in comp form.
  const tools = settingTools(settingText);
  if (!tools.some((t) => t.name === toolName && /^[A-Za-z_][A-Za-z0-9_]*\s*=\s*MacroOperator\s*\{/.test(t.text))) {
    throw new Error(`the macro has no root tool "${toolName} = MacroOperator"`);
  }

  // The bin.
  let xml = binEntry.data.toString('utf8');
  if (!/<Sm2MpFolder[^>]*>[\s\S]*?<Name>[^<]*<\/Name>/.test(xml)) throw new Error('the bin has no <Name>');
  xml = xml.replace(/(<Sm2MpFolder[^>]*>[\s\S]*?<Name>)[^<]*(<\/Name>)/, (_, a, b) => `${a}${xmlText(binName)}${b}`);

  const generators = [...xml.matchAll(GENERATOR_RE)].map((m) => m[0]);
  const templates = generators.filter(isMacroClip);
  if (templates.length !== 1) throw new Error(`the base bin must hold exactly one macro title clip (found ${templates.length})`);
  const oldClip = templates[0];

  const oldComp = generatorComp(oldClip);
  const mediaOutAt = /\bMediaOut1\s*=\s*MediaOut\s*\{/.exec(oldComp.tools);
  if (!mediaOutAt) throw new Error('the base template comp has no MediaOut1');
  const mediaOut = oldComp.tools.slice(mediaOutAt.index, matchBrace(oldComp.tools, mediaOutAt.index + mediaOutAt[0].length - 1));
  if (!/SourceOp\s*=\s*"Template"/.test(mediaOut)) throw new Error('the base MediaOut1 is not fed by "Template"');

  let newClip = oldClip.replace(/(<Sm2MpGenerator[^>]*>[\s\S]*?<Name>)[^<]*(<\/Name>)/, (_, a, b) => `${a}${xmlText(clipName)}${b}`);
  // The clip's own FieldsBlob is the first one in the element.
  let fieldsDone = false;
  newClip = newClip.replace(/<FieldsBlob>([0-9a-fA-F]+)<\/FieldsBlob>/, (whole, hex) => {
    fieldsDone = true;
    return `<FieldsBlob>${setItemNameInFields(Buffer.from(hex, 'hex'), clipName).toString('hex')}</FieldsBlob>`;
  });
  if (!fieldsDone) throw new Error('the template clip has no FieldsBlob');
  newClip = newClip.replace(/<CompositionBA>([0-9a-fA-F]+)<\/CompositionBA>/, (_, hex) => {
    const cba = parseCompositionBA(Buffer.from(hex, 'hex'));
    const comp = cba.comps[0];
    comp.text = setCompCustomData(comp.text, { templateVersion });
    comp.tools = compToolsText(settingText, mediaOut);
    comp.toolsStream = null;
    return `<CompositionBA>${serializeCompositionBA({ ...cba, stored: null }).toString('hex')}</CompositionBA>`;
  });
  xml = xml.replace(oldClip, () => newClip);
  binEntry.data = Buffer.from(xml, 'utf8');
  binEntry.name = `MediaPool/Master/${prefix}_${binName}/MpFolder.xml`;

  // project.xml names the project after the bin.
  const project = zip.entries.find((e) => e.name === 'project.xml');
  if (project) {
    project.data = Buffer.from(project.data.toString('utf8')
      .replace(/<ProjectName>[^<]*<\/ProjectName>/, `<ProjectName>${xmlText(binName)}</ProjectName>`), 'utf8');
  }

  // Fresh UUIDs, consistently across every file and layer.
  const map = new Map();
  for (const old of archiveUuids(zip.entries)) map.set(old, freshUuid().toLowerCase());
  remapUuids(zip.entries, map);
  for (const e of zip.entries) delete e.raw;

  return { buffer: writeZip(zip), uuidCount: map.size, oldUuids: [...map.keys()] };
}

/**
 * Everything the server and the build care about in a caption .drb:
 * { project, bins: [{ path, name, clips: [{ xmlName, fieldsName, macroTools,
 * templateVersion, customData, compText, tools }] }] }.
 */
export function inspectCaptionDrb(buffer) {
  const zip = readZip(buffer);
  const project = zip.entries.find((e) => e.name === 'project.xml');
  const bins = [];
  for (const e of zip.entries) {
    const m = BIN_ENTRY_RE.exec(e.name);
    if (!m) continue;
    const xml = e.data.toString('utf8');
    const name = /<Sm2MpFolder[^>]*>[\s\S]*?<Name>([^<]*)<\/Name>/.exec(xml)?.[1] ?? null;
    const clips = [...xml.matchAll(GENERATOR_RE)].map(([g]) => {
      const fields = /<FieldsBlob>([0-9a-fA-F]+)<\/FieldsBlob>/.exec(g);
      const comp = generatorComp(g);
      const root = comp?.tools && /^\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*MacroOperator\s*\{/.exec(comp.tools);
      return {
        xmlName: /<Sm2MpGenerator[^>]*>[\s\S]*?<Name>([^<]*)<\/Name>/.exec(g)?.[1] ?? null,
        fieldsName: fields ? itemNameFromFields(Buffer.from(fields[1], 'hex')) : null,
        macroRoot: root ? root[1] : null,
        templateVersion: comp ? compTemplateVersion(comp.text) : null,
        customData: comp ? compCustomData(comp.text) : null,
        compText: comp?.text ?? null,
        tools: comp?.tools ?? null,
      };
    });
    bins.push({ path: e.name, folder: m[2], name, clips });
  }
  return {
    projectName: project ? /<ProjectName>([^<]*)<\/ProjectName>/.exec(project.data.toString('utf8'))?.[1] ?? null : null,
    entryNames: zip.entries.map((e) => e.name),
    uuids: archiveUuids(zip.entries),
    bins,
  };
}

/**
 * Checks a built caption .drb against what the CaptionCentre server and the
 * build expect. Returns a list of problems (empty when it is good).
 */
export function checkCaptionDrb(buffer, { settingText, binName, displayName, toolName, templateVersion, luajit }) {
  const problems = settingText ? checkSettingLongStrings(settingText) : [];
  let info;
  try { info = inspectCaptionDrb(buffer); } catch (err) { return [`not a readable .drb: ${err.message}`]; }
  const clipName = `${displayName} ${templateVersion}`;
  const bin = info.bins.find((b) => b.name === binName);
  if (!bin) return [`no "${binName}" bin (found: ${info.bins.map((b) => b.name).join(', ') || 'none'})`];
  if (bin.folder !== binName) problems.push(`bin folder is "${bin.folder}", expected "${binName}"`);
  const clip = bin.clips.find((c) => c.xmlName === clipName);
  if (!clip) return [...problems, `bin "${binName}" has no clip "${clipName}" (found: ${bin.clips.map((c) => c.xmlName).join(', ')})`];
  if (clip.fieldsName !== clipName) problems.push(`clip FieldsBlob name is "${clip.fieldsName}", expected "${clipName}"`);
  if (clip.macroRoot !== toolName) problems.push(`comp root tool is "${clip.macroRoot}", expected "${toolName}"`);
  if (clip.templateVersion !== templateVersion) problems.push(`comp CaptionCentre.TemplateVersion is "${clip.templateVersion}", expected "${templateVersion}"`);
  const entries = clip.tools ? tableEntries(clip.tools.replace(/\x00$/, '')) : [];
  const mediaOut = entries.find((e) => e.name === 'MediaOut1');
  if (!mediaOut || !/Input\s*=\s*Input\s*\{\s*SourceOp\s*=\s*"Template",\s*Source\s*=\s*"Output"/.test(mediaOut.text)) {
    problems.push('MediaOut1 is missing or not fed by Template.Output');
  }
  const root = entries.find((e) => e.name === toolName);
  if (!root) problems.push(`the comp tool list has no "${toolName}" tool`);
  if (!/\bTemplate\s*=\s*TextPlus\s*\{/.test(root?.text ?? '')) problems.push(`the "${toolName}" macro has no "Template" Text+ tool`);
  if (clip.tools) problems.push(...checkCaptionLua(clip.tools, { toolName, luajit }));
  if (settingText) {
    const want = settingTools(settingText).filter((e) => e.name !== 'MediaOut1');
    const got = entries.filter((e) => e.name !== 'MediaOut1');
    const same = want.length === got.length && want.every((w, i) => w.name === got[i].name
      && JSON.stringify(luaTokens(w.text)) === JSON.stringify(luaTokens(got[i].text)));
    if (!same) problems.push('the comp tools differ from autosubs-macro.setting');
  }
  for (const c of bin.clips) {
    for (const [what, text] of [['name', c.xmlName], ['fields name', c.fieldsName], ['comp', c.compText], ['tools', c.tools]]) {
      if (text && /autosubs/i.test(text)) problems.push(`clip "${c.xmlName}" ${what} still mentions AutoSubs`);
    }
  }
  if (info.projectName && /autosubs/i.test(info.projectName)) problems.push(`project name is "${info.projectName}"`);
  return problems;
}

// ---------------------------------------------------------------------------
// Lua checks (a comp that is not valid Lua loads in Fusion as an empty comp,
// with no error until something looks for its tools)

/**
 * Problems with the long strings of a .setting. A `]]` inside a `[[ ... ]]`
 * script ends the string early, so every long string must be followed by
 * `,` or `}` (it is always a table field value in a .setting).
 */
export function checkSettingLongStrings(settingText) {
  const problems = [];
  let items;
  try { items = luaItems(settingText); } catch (err) { return [`the .setting does not lex: ${err.message}`]; }
  for (let i = 0; i < items.length; i += 1) {
    if (items[i].kind !== 'long') continue;
    let j = i + 1;
    while (j < items.length && (items[j].kind === 'ws' || items[j].kind === 'comment')) j += 1;
    const next = items[j];
    if (!next || next.kind !== 'code' || (next.text !== ',' && next.text !== '}')) {
      const line = settingText.slice(0, items[i].end).split('\n').length;
      problems.push(`autosubs-macro.setting line ${line}: a [[ ]] string ends early (a "]]" inside the script?)`);
    }
  }
  return problems;
}

const DEFAULT_LUAJIT = path.join(os.homedir(), 'tools-src', 'LuaJIT', 'src', 'luajit.exe');
const LUA_CHECKER = path.join(path.dirname(fileURLToPath(import.meta.url)), 'check-caption-lua.lua');

/** The LuaJIT used for the Lua checks: $LUAJIT, else the default path, else null. */
export function findLuajit() {
  for (const p of [process.env.LUAJIT, DEFAULT_LUAJIT]) if (p && fs.existsSync(p)) return p;
  return null;
}

let warnedNoLuajit = false;

/**
 * Parses a comp's tools text as Lua (as Fusion does) with LuaJIT, checks the
 * tool list holds `toolName` (MacroOperator), Template (TextPlus) and
 * MediaOut1 (MediaOut), and compiles every script string. Without a LuaJIT
 * (none found, or `luajit: false`) it is skipped with a warning.
 */
export function checkCaptionLua(toolsText, { toolName, luajit } = {}) {
  const exe = luajit === undefined ? findLuajit() : luajit;
  if (!exe) {
    if (!warnedNoLuajit) {
      warnedNoLuajit = true;
      console.warn('! LuaJIT not found (set LUAJIT=<path to luajit.exe>): SKIPPED the Lua parse of the caption comp and its scripts');
    }
    return [];
  }
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cc-lua-check-'));
  try {
    const file = path.join(dir, 'tools.txt');
    fs.writeFileSync(file, Buffer.from(toolsText, 'latin1'));
    const run = spawnSync(exe, [LUA_CHECKER, file], { encoding: 'latin1' });
    if (run.error || run.status !== 0) {
      return [`the Lua check could not run (${exe}): ${run.error?.message ?? run.stderr.trim()}`];
    }
    const problems = [];
    const tools = new Map();
    let scripts = 0;
    for (const line of run.stdout.split(/\r?\n/).filter(Boolean)) {
      const [kind, ...rest] = line.split(' ');
      if (kind === 'PARSE') return [`the comp tools are not valid Lua (Fusion would load an empty comp): ${rest.join(' ')}`];
      if (kind === 'TOOL') tools.set(rest[0], rest[1]);
      else if (kind === 'SCRIPT') scripts += 1;
      else if (kind === 'BAD') problems.push(`script ${rest[0]} does not compile: ${rest.slice(1).join(' ')}`);
    }
    for (const [name, type] of [[toolName, 'MacroOperator'], [`${toolName}/Template`, 'TextPlus'], ['MediaOut1', 'MediaOut']]) {
      if (tools.get(name) !== type) problems.push(`the comp has no "${name}" ${type} tool (Lua parse found: ${[...tools.keys()].join(', ') || 'none'})`);
    }
    if (scripts === 0) problems.push('the Lua check found no script strings in the comp');
    return problems;
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}
