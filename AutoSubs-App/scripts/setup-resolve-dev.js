#!/usr/bin/env node

import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import os from 'os';
import { execFileSync } from 'child_process';
import { buildLauncher, MODULES_DIR, RESOURCES_DIR } from './resolve-bundle.js';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

// Get Resolve scripts folder path based on OS (user-specific paths)
function getResolveScriptsPath() {
  const platform = os.platform();
  
  switch (platform) {
    case 'win32':
      // Windows: %appdata%/Blackmagic Design/DaVinci Resolve/Support/Fusion/Scripts/Utility
      return path.join(os.homedir(), 'AppData', 'Roaming', 'Blackmagic Design', 'DaVinci Resolve', 'Support', 'Fusion', 'Scripts', 'Utility');
    
    case 'darwin':
      // macOS: User-specific path (no sudo required)
      return path.join(os.homedir(), 'Library', 'Application Support', 'Blackmagic Design', 'DaVinci Resolve', 'Fusion', 'Scripts', 'Utility');
    
    case 'linux':
      // Linux: the per-user tree. This matches fusion_support_dir() in
      // src-tauri/src/resolve_bridge.rs and the directory the release build
      // installs into via resolve_scripts.rs, so the dev launcher lands
      // alongside the paths the app already knows about.
      //
      // Deliberately NOT /opt/resolve/Fusion/Scripts/Utility: that tree is
      // where the deb/rpm packages install the production launcher, and it is
      // root-owned in a standard install, so writing there both needs sudo and
      // races the release launcher. Resolve scans the per-user tree as well,
      // so nothing is lost by staying out of /opt.
      return path.join(os.homedir(), '.local', 'share', 'DaVinciResolve', 'Fusion', 'Scripts', 'Utility');

    default:
      console.error(`❌ Unsupported platform: ${platform}`);
      process.exit(1);
  }
}

// Name of the dev launcher (also the label shown in Resolve's Scripts menu).
const LAUNCHER_NAME = 'CaptionCentre (Dev).lua';
const RESOURCES_PLACEHOLDER = '[[__CC_RESOURCES_FOLDER__]]';
const MAILBOX_PLACEHOLDER = '__CC_MAILBOX_DIR__';

// On Windows, Resolve's file APIs (fusion:OpenFile) use narrow (ANSI) paths,
// so a non-ASCII path is passed as its 8.3 short name to stay ASCII.
function isAsciiSafe(p) {
  for (let i = 0; i < p.length; i += 1) {
    if (p.charCodeAt(i) > 127) return false;
  }
  return true;
}

function toWindowsShortPath(longPath) {
  if (process.platform !== 'win32') return longPath;

  const escaped = longPath.replace(/'/g, "''");
  const command = [
    `Add-Type -Name Win32 -Namespace Kernel32 -MemberDefinition '[DllImport("kernel32.dll", CharSet=CharSet.Unicode)] public static extern uint GetShortPathNameW(string lpszLongPath, System.Text.StringBuilder lpszShortPath, int cchBuffer);'`,
    `$short = New-Object System.Text.StringBuilder 260`,
    `[Kernel32.Win32]::GetShortPathNameW('${escaped}', $short, $short.Capacity) | Out-Null`,
    `$short.ToString()`,
  ].join('; ');

  let shortPath;
  try {
    shortPath = execFileSync('powershell', ['-Command', command], { encoding: 'utf8' }).trim();
  } catch {
    shortPath = '';
  }

  if (shortPath && isAsciiSafe(shortPath)) {
    return shortPath;
  }
  if (isAsciiSafe(longPath)) {
    return longPath;
  }

  console.error(`❌ Repository path contains non-ASCII characters and Windows 8.3 short names are disabled or unavailable.`);
  console.error(`   Move the checkout to an ASCII-only path (e.g. C:\\CaptionCentre) or enable 8.3 short names.`);
  console.error(`   Path: ${longPath}`);
  process.exit(1);
}

function mailboxDir() {
  const base = process.platform === 'win32'
    ? (process.env.LOCALAPPDATA || path.join(os.homedir(), 'AppData', 'Local'))
    : process.platform === 'darwin'
      ? path.join(os.homedir(), 'Library', 'Application Support')
      : (process.env.XDG_DATA_HOME || path.join(os.homedir(), '.local', 'share'));
  return path.join(base, 'com.captioncentre.app', 'resolve-bridge');
}

function setupResolveDev() {
  console.log('Setting up Resolve integration for development...');

  const resolvePath = getResolveScriptsPath();
  const destFile = path.join(resolvePath, LAUNCHER_NAME);
  const template = path.join(__dirname, 'templates', LAUNCHER_NAME);

  // The mailbox must exist before its 8.3 short name can be looked up.
  const mailbox = mailboxDir();
  fs.mkdirSync(mailbox, { recursive: true });

  let launcher;
  try {
    launcher = buildLauncher(template, MODULES_DIR);
  } catch (err) {
    console.error(`❌ Failed to build the dev launcher: ${err.message}`);
    process.exit(1);
  }
  for (const placeholder of [RESOURCES_PLACEHOLDER, MAILBOX_PLACEHOLDER]) {
    if (!launcher.includes(placeholder)) {
      console.error(`❌ ${template} is missing the placeholder ${placeholder}.`);
      process.exit(1);
    }
  }
  // Lua long-bracket strings need no escaping for Windows backslashes, and
  // filesystem paths never contain "]]". Function replacements avoid `$`
  // patterns in paths being expanded.
  launcher = launcher
    .replace(RESOURCES_PLACEHOLDER, () => `[[${toWindowsShortPath(RESOURCES_DIR)}]]`)
    .replace(MAILBOX_PLACEHOLDER, () => `[[${toWindowsShortPath(mailbox)}]]`);

  try {
    fs.mkdirSync(resolvePath, { recursive: true });
    fs.writeFileSync(destFile, launcher);
  } catch (err) {
    console.error(`❌ Failed to write ${destFile}: ${err.message}`);
    process.exit(1);
  }
  console.log(`✓ ${LAUNCHER_NAME} generated (${launcher.length} bytes)`);
  console.log(`   Modules: ${MODULES_DIR}`);
  console.log(`   Mailbox: ${mailbox}`);
  console.log(`   Destination: ${destFile}`);

  const menuLabel = LAUNCHER_NAME.replace(/\.lua$/, '');
  console.log(`
Start the dev bridge once per Resolve session: Workspace → Scripts → ${menuLabel}`);
  console.log('The Lua modules are embedded in the launcher: re-run `npm run setup-resolve` after editing them.');
}

// Run the setup
setupResolveDev();
