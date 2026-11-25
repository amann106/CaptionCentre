#!/usr/bin/env node
// Maintainer tool: rebuild src-tauri/resources/caption-bin.drb from
// Resolve-Integration/autosubs-macro.setting.
//
// Default route, offline (no Resolve involved):
//
//   npm run build-caption-template [-- --version cc-YYYY-MM-DD] [-- --base <drb>]
//       Rewrites the current src-tauri/resources/caption-bin.drb (or --base)
//       into .caption-template-build/caption-bin.drb: bin <BIN_NAME>, clip
//       "<DISPLAY_NAME> <version>", the macro's tools wired to MediaOut1, the
//       comp stamped CaptionCentre.TemplateVersion = <version>, fresh UUIDs.
//       The work is in scripts/caption-drb.mjs and scripts/drb-codec.mjs.
//
//   npm run build-caption-template -- finalize
//       Checks the staged .drb holds bin <BIN_NAME> with clip
//       "<DISPLAY_NAME> <version>" (for an offline build also the macro, the
//       MediaOut1 wiring and the version stamp), then replaces
//       src-tauri/resources/caption-bin.drb (previous one kept in the staging
//       folder) and writes modules/caption_template_version.lua.
//
// Old route through Resolve, kept but not working on Resolve 21.2 (comp:Paste
// adds nothing there):
//
//   npm run build-caption-template -- --in-resolve [--version ...] [--out <dir>]
//       Bakes the macro text, the template version, the media pool names and
//       the staging path into "CaptionCentre - Build Caption Template.lua" and
//       writes it to Resolve's Scripts/Utility folder (or --out). Then, in
//       Resolve, Workspace > Scripts > CaptionCentre - Build Caption Template
//       exports the bin to the staging folder; finish with `-- finalize`.
//
// See Resolve-Integration/docs/maintainer-template-release.md.

import fs from 'fs';
import os from 'os';
import path from 'path';
import zlib from 'zlib';
import crypto from 'crypto';
import { fileURLToPath } from 'url';
import { buildCaptionDrb, checkCaptionDrb } from './caption-drb.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const APP_DIR = path.resolve(__dirname, '..');
const REPO_DIR = path.resolve(APP_DIR, '..');
const RESOURCES_DIR = path.join(APP_DIR, 'src-tauri', 'resources');
const MODULES_DIR = path.join(RESOURCES_DIR, 'modules');
const MACRO_PATH = path.join(REPO_DIR, 'Resolve-Integration', 'autosubs-macro.setting');
const TEMPLATE_PATH = path.join(REPO_DIR, 'Resolve-Integration', 'scripts', 'CaptionCentre - Build Caption Template.lua');
const SCRIPT_NAME = 'CaptionCentre - Build Caption Template.lua';
const SHIPPED_DRB = path.join(RESOURCES_DIR, 'caption-bin.drb');
const VERSION_MODULE = path.join(MODULES_DIR, 'caption_template_version.lua');
const STAGING_DIR = path.join(APP_DIR, '.caption-template-build');
const STAGED_DRB = path.join(STAGING_DIR, 'caption-bin.drb');
const BUILD_INFO = path.join(STAGING_DIR, 'build.json');

function fail(message) {
  console.error(`✗ ${message}`);
  process.exit(1);
}

function resolveScriptsUtilityDir() {
  const home = os.homedir();
  switch (process.platform) {
    case 'win32':
      return path.join(home, 'AppData', 'Roaming', 'Blackmagic Design', 'DaVinci Resolve', 'Support', 'Fusion', 'Scripts', 'Utility');
    case 'darwin':
      return path.join(home, 'Library', 'Application Support', 'Blackmagic Design', 'DaVinci Resolve', 'Fusion', 'Scripts', 'Utility');
    default:
      return path.join(home, '.local', 'share', 'DaVinciResolve', 'Fusion', 'Scripts', 'Utility');
  }
}

// The media pool names come from caption_style.lua, the one place the Lua
// server defines them, so the build can never name things differently.
function captionStyleNames() {
  const source = fs.readFileSync(path.join(MODULES_DIR, 'caption_style.lua'), 'utf8');
  const pick = (re, what) => {
    const match = source.match(re);
    if (!match) fail(`could not find ${what} in modules/caption_style.lua`);
    return match[1];
  };
  return {
    toolName: pick(/^local CC_TOOL = "([^"]+)"/m, 'the macro tool name (CC_TOOL)'),
    displayName: pick(/^caption_style\.DISPLAY_NAME = "([^"]+)"/m, 'caption_style.DISPLAY_NAME'),
    binName: pick(/^caption_style\.BIN_NAME = "([^"]+)"/m, 'caption_style.BIN_NAME'),
  };
}

// A Lua long string holding `text` verbatim: the level is chosen so the
// closing bracket never occurs inside the text. A leading newline would be
// swallowed by Lua, so one is added in front of it.
export function luaLongString(text) {
  let level = 0;
  while (text.includes(`]${'='.repeat(level)}]`)) level += 1;
  const eq = '='.repeat(level);
  const prefix = text.startsWith('\n') || text.startsWith('\r') ? '\n' : '';
  return `[${eq}[${prefix}${text}]${eq}]`;
}

// Resolve's script engine passes path strings to the OS as narrow (ANSI)
// strings on Windows, so keep every baked-in path ASCII.
function requireAscii(p, what) {
  if (/[^\x20-\x7e]/.test(p)) {
    fail(`${what} contains non-ASCII characters, which Resolve's script engine may not handle: ${p}\n` +
      '  Move the checkout to an ASCII-only path.');
  }
  return p;
}

function parseArgs(argv) {
  const args = { command: 'build', version: null, out: null, base: null };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === 'finalize' || arg === 'build') args.command = arg;
    else if (arg === '--in-resolve' || arg === 'generate') args.command = 'generate';
    else if (arg === '--version') args.version = argv[++i];
    else if (arg === '--out') args.out = argv[++i];
    else if (arg === '--base') args.base = argv[++i];
    else if (arg === '--help' || arg === '-h') args.command = 'help';
    else fail(`unknown argument: ${arg}`);
  }
  return args;
}

function today() {
  const d = new Date();
  const pad = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

function templateVersionOf(version) {
  const templateVersion = version || `cc-${today()}`;
  if (!/^[A-Za-z0-9._-]+$/.test(templateVersion)) {
    fail(`template version may only use letters, digits, '.', '_' and '-': ${templateVersion}`);
  }
  return templateVersion;
}

// Offline build: rewrite an existing caption bin export into the staged .drb.
function build({ version, base }) {
  const names = captionStyleNames();
  const templateVersion = templateVersionOf(version);
  const basePath = base ? path.resolve(base) : SHIPPED_DRB;
  if (!fs.existsSync(basePath)) fail(`base .drb not found: ${basePath}`);
  // latin1 keeps the macro's bytes (UTF-8 included) exactly as they are on disk.
  const settingText = fs.readFileSync(MACRO_PATH, 'latin1');
  const options = { settingText, ...names, templateVersion };

  const baseBuffer = fs.readFileSync(basePath);
  let result;
  try {
    result = buildCaptionDrb(baseBuffer, options);
  } catch (err) {
    fail(`could not build the template from ${basePath}: ${err.message}`);
  }
  const problems = checkCaptionDrb(result.buffer, options);
  if (problems.length) fail(`the built .drb failed its own checks:\n  ${problems.join('\n  ')}`);

  fs.rmSync(STAGING_DIR, { recursive: true, force: true });
  fs.mkdirSync(STAGING_DIR, { recursive: true });
  fs.writeFileSync(STAGED_DRB, result.buffer);
  fs.writeFileSync(BUILD_INFO, `${JSON.stringify({
    mode: 'offline',
    version: templateVersion,
    binName: names.binName,
    clipName: `${names.displayName} ${templateVersion}`,
    displayName: names.displayName,
    toolName: names.toolName,
    macroSha256: crypto.createHash('sha256').update(fs.readFileSync(MACRO_PATH)).digest('hex'),
    base: path.relative(REPO_DIR, basePath),
    baseSha256: crypto.createHash('sha256').update(baseBuffer).digest('hex'),
    generatedAt: new Date().toISOString(),
  }, null, 2)}\n`);

  console.log(`✓ Built ${STAGED_DRB} (${result.buffer.length} bytes) from ${path.relative(REPO_DIR, basePath)}`);
  console.log(`  Template clip: "${names.displayName} ${templateVersion}" in bin "${names.binName}", macro "${names.toolName}"`);
  console.log(`  ${result.uuidCount} UUIDs replaced with fresh ones`);
  console.log('Next: run `npm run build-caption-template -- finalize`.');
}

// In-Resolve route: bake the build script for Workspace > Scripts.
function generate({ version, out }) {
  const names = captionStyleNames();
  const templateVersion = templateVersionOf(version);

  const macro = fs.readFileSync(MACRO_PATH, 'utf8');
  if (!macro.includes(`\t\t${names.toolName} = MacroOperator {`)) {
    fail(`${MACRO_PATH} has no root tool "${names.toolName} = MacroOperator" (caption_style.lua expects that name)`);
  }

  let script = fs.readFileSync(TEMPLATE_PATH, 'utf8');
  const values = {
    __CC_MACRO__: macro,
    __CC_TEMPLATE_VERSION__: templateVersion,
    __CC_STAGED_DRB__: requireAscii(STAGED_DRB, 'the staging path'),
    __CC_SOURCE_DRB__: requireAscii(SHIPPED_DRB, 'the shipped .drb path'),
    __CC_BIN_NAME__: names.binName,
    __CC_DISPLAY_NAME__: names.displayName,
    __CC_TOOL_NAME__: names.toolName,
  };
  for (const [key, value] of Object.entries(values)) {
    const placeholder = `[[${key}]]`;
    if (!script.includes(placeholder)) fail(`${TEMPLATE_PATH} is missing the placeholder ${placeholder}`);
    // Function replacement: the macro text contains '$' sequences.
    script = script.replace(placeholder, () => luaLongString(value));
  }

  // A stale staged .drb would make the Resolve step refuse to export (Lua
  // there cannot delete files), so start from an empty staging folder.
  fs.rmSync(STAGING_DIR, { recursive: true, force: true });
  fs.mkdirSync(STAGING_DIR, { recursive: true });
  fs.writeFileSync(BUILD_INFO, `${JSON.stringify({
    mode: 'in-resolve',
    version: templateVersion,
    binName: names.binName,
    clipName: `${names.displayName} ${templateVersion}`,
    toolName: names.toolName,
    macroSha256: crypto.createHash('sha256').update(macro).digest('hex'),
    generatedAt: new Date().toISOString(),
  }, null, 2)}\n`);

  const outDir = out ? path.resolve(out) : resolveScriptsUtilityDir();
  fs.mkdirSync(outDir, { recursive: true });
  const outFile = path.join(outDir, SCRIPT_NAME);
  fs.writeFileSync(outFile, script);

  console.log(`✓ Generated ${outFile}`);
  console.log(`  Template clip: "${names.displayName} ${templateVersion}" in bin "${names.binName}"`);
  console.log(`  Resolve will export to: ${STAGED_DRB}`);
  console.log('Next: in Resolve, run Workspace > Scripts > CaptionCentre - Build Caption Template (it opens its own project),');
  console.log('      follow its Console output, then run `npm run build-caption-template -- finalize`.');
}

// Minimal ZIP reader (stored and deflated entries), enough to look inside a
// .drb without a dependency.
export function readZipEntries(buffer) {
  const EOCD = 0x06054b50;
  let eocd = -1;
  for (let i = buffer.length - 22; i >= Math.max(0, buffer.length - 65557); i -= 1) {
    if (buffer.readUInt32LE(i) === EOCD) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error('not a zip archive (no end of central directory)');
  const count = buffer.readUInt16LE(eocd + 10);
  let offset = buffer.readUInt32LE(eocd + 16);
  const entries = new Map();
  for (let n = 0; n < count; n += 1) {
    if (buffer.readUInt32LE(offset) !== 0x02014b50) throw new Error('corrupt central directory');
    const method = buffer.readUInt16LE(offset + 10);
    const compressedSize = buffer.readUInt32LE(offset + 20);
    const nameLength = buffer.readUInt16LE(offset + 28);
    const extraLength = buffer.readUInt16LE(offset + 30);
    const commentLength = buffer.readUInt16LE(offset + 32);
    const localOffset = buffer.readUInt32LE(offset + 42);
    const name = buffer.toString('utf8', offset + 46, offset + 46 + nameLength);
    const localNameLength = buffer.readUInt16LE(localOffset + 26);
    const localExtraLength = buffer.readUInt16LE(localOffset + 28);
    const dataStart = localOffset + 30 + localNameLength + localExtraLength;
    const raw = buffer.subarray(dataStart, dataStart + compressedSize);
    let data;
    if (method === 0) data = raw;
    else if (method === 8) data = zlib.inflateRawSync(raw);
    else throw new Error(`unsupported compression method ${method} for ${name}`);
    entries.set(name, data);
    offset += 46 + nameLength + extraLength + commentLength;
  }
  return entries;
}

// The bins of a .drb: { binName, clipNames[] } per MediaPool folder XML.
export function drbBins(buffer) {
  const bins = [];
  for (const [name, data] of readZipEntries(buffer)) {
    if (!/^MediaPool\/Master\/[^/]+\/MpFolder\.xml$/.test(name)) continue;
    const xml = data.toString('utf8');
    const names = [...xml.matchAll(/<Name>([^<]*)<\/Name>/g)].map((m) => m[1]);
    bins.push({ binName: names[0], clipNames: names.slice(1) });
  }
  return bins;
}

function finalize() {
  if (!fs.existsSync(BUILD_INFO)) fail('nothing to finalize: run `npm run build-caption-template` first');
  const info = JSON.parse(fs.readFileSync(BUILD_INFO, 'utf8'));
  if (!fs.existsSync(STAGED_DRB)) {
    fail(`${STAGED_DRB} does not exist yet: run "CaptionCentre - Build Caption Template" in Resolve first`);
  }

  const staged = fs.readFileSync(STAGED_DRB);
  let bins;
  try {
    bins = drbBins(staged);
  } catch (err) {
    fail(`${STAGED_DRB} is not a readable .drb: ${err.message}`);
  }
  const bin = bins.find((b) => b.binName === info.binName);
  if (!bin) fail(`the staged .drb has no "${info.binName}" bin (found: ${bins.map((b) => b.binName).join(', ') || 'none'})`);
  if (!bin.clipNames.includes(info.clipName)) {
    fail(`bin "${info.binName}" has no clip "${info.clipName}" (found: ${bin.clipNames.join(', ') || 'none'})`);
  }
  if (info.mode === 'offline') {
    const problems = checkCaptionDrb(staged, {
      settingText: fs.readFileSync(MACRO_PATH, 'latin1'),
      binName: info.binName,
      displayName: info.displayName,
      toolName: info.toolName,
      templateVersion: info.version,
    });
    if (problems.length) fail(`the staged .drb failed its checks (run the build again):\n  ${problems.join('\n  ')}`);
  }

  // Keep the previous .drb next to the staged one until the new pair is in.
  const previous = path.join(STAGING_DIR, 'caption-bin.previous.drb');
  const hadPrevious = fs.existsSync(SHIPPED_DRB);
  if (hadPrevious) fs.copyFileSync(SHIPPED_DRB, previous);
  const previousVersion = fs.existsSync(VERSION_MODULE) ? fs.readFileSync(VERSION_MODULE) : null;

  const tmp = `${SHIPPED_DRB}.tmp`;
  try {
    fs.copyFileSync(STAGED_DRB, tmp);
    fs.renameSync(tmp, SHIPPED_DRB);
    fs.writeFileSync(VERSION_MODULE, `return "${info.version}"\n`);
  } catch (err) {
    fs.rmSync(tmp, { force: true });
    if (hadPrevious) fs.copyFileSync(previous, SHIPPED_DRB);
    if (previousVersion) fs.writeFileSync(VERSION_MODULE, previousVersion);
    fail(`could not install the new template, previous files restored: ${err.message}`);
  }

  console.log(`✓ Installed ${SHIPPED_DRB}`);
  console.log(`  bin "${info.binName}", clip "${info.clipName}"`);
  console.log(`✓ ${path.relative(REPO_DIR, VERSION_MODULE)} = "${info.version}"`);
  if (hadPrevious) console.log(`  Previous .drb kept at ${previous}`);
  console.log('Commit caption-bin.drb and caption_template_version.lua together.');
}

function help() {
  console.log('Usage:');
  console.log('  npm run build-caption-template [-- --version <version>] [--base <drb>]   offline build (default)');
  console.log('  npm run build-caption-template -- finalize');
  console.log('  npm run build-caption-template -- --in-resolve [--version <version>] [--out <dir>]');
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const args = parseArgs(process.argv.slice(2));
  if (args.command === 'help') help();
  else if (args.command === 'finalize') finalize();
  else if (args.command === 'generate') generate(args);
  else build(args);
}
