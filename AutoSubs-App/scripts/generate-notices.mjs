#!/usr/bin/env node
// Regenerates THIRD_PARTY_NOTICES.txt at the repository root (shipped in the
// install folder next to CaptionCentre.exe).
//
//   cd AutoSubs-App && npm run notices
//
// Needs: cargo + cargo-about (Rust crates), node_modules (npm ci), and
// vendor-cache/ (powershell -File tools\fetch-windows-deps.ps1) for the
// licence files of the bundled ONNX Runtime, DirectML and FFmpeg builds.
//
// Sections:
//   1. Programs and libraries bundled in binary form (FFmpeg, ONNX Runtime,
//      DirectML) or compiled in from vendored C/C++ (whisper.cpp/ggml,
//      kaldi-native-fbank).
//   2. AI models CaptionCentre downloads on first use.
//   3. Rust crates (cargo about, Windows release feature set).
//   4. JavaScript packages bundled into the UI (production dependencies plus
//      the @tauri-apps runtime packages, with every licence file they ship).
//
// The output is deterministic (no dates), so a regenerated file only shows a
// diff when a dependency or licence actually changed.

import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const appDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const repoRoot = path.resolve(appDir, "..");
const tauriDir = path.join(appDir, "src-tauri");
const vendor = path.join(repoRoot, "vendor-cache");
const outFile = path.join(repoRoot, "THIRD_PARTY_NOTICES.txt");

const RULE = "=".repeat(80);
const THIN = "-".repeat(80);

function fail(message) {
  console.error(`generate-notices: ${message}`);
  process.exit(1);
}

function read(file) {
  if (!fs.existsSync(file)) fail(`missing ${path.relative(repoRoot, file)}`);
  return normalize(fs.readFileSync(file, "utf8"));
}

/** Strip a BOM, unify line endings and trailing whitespace. */
function normalize(text) {
  return text
    .replace(/^﻿/, "")
    .replace(/\r\n?/g, "\n")
    .split("\n")
    .map((line) => line.replace(/\s+$/, ""))
    .join("\n")
    .trim();
}

function run(cmd, args, options = {}) {
  const result = spawnSync(cmd, args, { encoding: "utf8", maxBuffer: 256 * 1024 * 1024, ...options });
  if (result.error) fail(`could not run ${cmd}: ${result.error.message}`);
  if (result.status !== 0) fail(`${cmd} ${args.join(" ")} failed:\n${result.stderr}`);
  return result.stdout;
}

function heading(title) {
  return `${RULE}\n${title}\n${RULE}`;
}

function entry(title, lines, ...texts) {
  return [THIN, title, "", ...lines, ...texts.flatMap((t) => ["", t])].join("\n");
}

// ---------------------------------------------------------------------------
// 1. Bundled programs and vendored native code
// ---------------------------------------------------------------------------

function ffmpegPin() {
  const script = fs.readFileSync(path.join(repoRoot, "tools", "fetch-windows-deps.ps1"), "utf8");
  const block = script.match(/^\$ffmpeg = @\{([^}]*)\}/m)?.[1];
  if (!block) fail("could not find the $ffmpeg pin block in tools/fetch-windows-deps.ps1");
  const field = (name) => {
    const m = block.match(new RegExp(`^\\s*${name}\\s*=\\s*'([^']+)'`, "m"));
    if (!m) fail(`could not read the ffmpeg ${name} pin from tools/fetch-windows-deps.ps1`);
    return m[1];
  };
  return { tag: field("Tag"), zip: field("Zip"), sha256: field("Sha256").toLowerCase() };
}

function ffmpegSection() {
  const pin = ffmpegPin();
  const dir = path.join(vendor, pin.zip.replace(/\.zip$/, ""));
  const exe = path.join(dir, "bin", "ffmpeg.exe");
  if (!fs.existsSync(exe)) fail("vendor-cache has no ffmpeg; run tools\\fetch-windows-deps.ps1 first");
  const version = run(exe, ["-hide_banner", "-version"]).split(/\r?\n/)[0];
  const versionId = version.match(/^ffmpeg version (\S+)/)?.[1] ?? "unknown";
  const commit = versionId.match(/-g([0-9a-f]+)/)?.[1];
  const flags = run(exe, ["-hide_banner", "-buildconf"])
    .split(/\s+/)
    .filter((f) => f.startsWith("--enable-"))
    .map((f) => f.slice("--enable-".length));
  if (flags.includes("gpl") || flags.includes("nonfree")) fail("the vendored ffmpeg is not an LGPL build");
  const libs = flags.filter((f) => !["version3", "pthreads", "iconv"].includes(f));
  const lines = [
    `Version: ${versionId} (installed as ffmpeg.exe; CaptionCentre runs it as a`,
    "separate program to decode and resample audio and does not link to it).",
    "",
    "Licence: GNU Lesser General Public License, version 3 or later. FFmpeg itself",
    "is LGPL-2.1-or-later; this build is configured with --enable-version3, which",
    "makes the binary as a whole LGPL-3.0-or-later. It is not configured with",
    "--enable-gpl or --enable-nonfree.",
    "",
    "Binary: FFmpeg-Builds (formerly BtbN/FFmpeg-Builds), release",
    `${pin.tag}, ${pin.zip}`,
    `SHA-256 ${pin.sha256}`,
    `https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/tag/${pin.tag}`,
    "",
    "Corresponding source code:",
    commit
      ? `  FFmpeg ${versionId}: https://github.com/FFmpeg/FFmpeg/tree/${commit}`
      : `  FFmpeg ${versionId}: https://ffmpeg.org/download.html`,
    "  Build scripts, including the exact version and source location of every",
    "  statically linked library: https://github.com/FFmpeg-Builds/FFmpeg-Builds",
    "",
    "Statically linked libraries and features (from ffmpeg -buildconf), each under",
    "its own licence (LGPL, BSD, MIT, Apache-2.0, ISC or similar, all compatible",
    "with LGPL-3.0-or-later distribution):",
    ...wrapList(libs, 78, "  "),
    "",
    "You may replace ffmpeg.exe in the installation folder with another build.",
    "",
    "The licence text shipped with the build (LGPL-3.0) follows, then the GNU GPL",
    "version 3 that it incorporates by reference.",
  ];
  return entry(
    "FFmpeg",
    lines,
    read(path.join(dir, "LICENSE.txt")),
    read(path.join(repoRoot, "tools", "notices", "GPL-3.0.txt")),
  );
}

function wrapList(items, width, indent) {
  const out = [];
  let line = indent;
  for (const item of items) {
    const piece = (line.trim() ? ", " : "") + item;
    if (line.length + piece.length > width && line.trim()) {
      out.push(line + ",");
      line = indent + item;
    } else {
      line += piece;
    }
  }
  if (line.trim()) out.push(line);
  return out;
}

function nugetSections() {
  const ort = path.join(vendor, "microsoft.ml.onnxruntime.directml.1.24.4");
  const dml = path.join(vendor, "microsoft.ai.directml.1.15.4");
  if (!fs.existsSync(ort) || !fs.existsSync(dml)) {
    fail("vendor-cache has no ONNX Runtime / DirectML packages; run tools\\fetch-windows-deps.ps1 first");
  }
  return [
    entry(
      "ONNX Runtime 1.24.4 (onnxruntime.dll, onnxruntime_providers_shared.dll)",
      [
        "Licence: MIT. Copyright (c) Microsoft Corporation.",
        "Source: https://github.com/microsoft/onnxruntime (tag v1.24.4)",
        "Binary: NuGet package Microsoft.ML.OnnxRuntime.DirectML 1.24.4",
        "https://www.nuget.org/packages/Microsoft.ML.OnnxRuntime.DirectML/1.24.4",
        "",
        "Licence text, then the third-party notices shipped in the package:",
      ],
      read(path.join(ort, "LICENSE")),
      read(path.join(ort, "ThirdPartyNotices.txt")),
    ),
    entry(
      "DirectML 1.15.4 (DirectML.dll)",
      [
        "Licence: Microsoft Software License Terms for DirectML (redistributable",
        "binary), reproduced below, followed by the package's code licence and",
        "third-party notices.",
        "Binary: NuGet package Microsoft.AI.DirectML 1.15.4",
        "https://www.nuget.org/packages/Microsoft.AI.DirectML/1.15.4",
      ],
      read(path.join(dml, "LICENSE.txt")),
      read(path.join(dml, "LICENSE-CODE.txt")),
      read(path.join(dml, "ThirdPartyNotices.txt")),
    ),
    vcRuntimeSection(),
  ];
}

function vcRuntimeSection() {
  const dll = path.join(vendor, "vc-runtime", "msvcp140.dll");
  if (!fs.existsSync(dll)) fail("vendor-cache has no VC++ runtime; run tools\\fetch-windows-deps.ps1 first");
  const version = run("powershell", [
    "-NoProfile",
    "-Command",
    `(Get-Item -LiteralPath '${dll.replace(/'/g, "''")}').VersionInfo.FileVersion`,
  ]).trim();
  return entry(
    "Microsoft Visual C++ runtime (msvcp140.dll, msvcp140_1.dll, vcruntime140.dll, vcruntime140_1.dll)",
    [
      `Version: ${version}, from the Visual Studio redistributable folder.`,
      "Copyright (c) Microsoft Corporation. Redistributed app-locally as",
      "\"Distributable Code\" under the Microsoft Visual Studio license terms",
      "(https://visualstudio.microsoft.com/license-terms/), which allow these files",
      "to be shipped with an application. Use of them is subject to those terms;",
      "they may not be modified, and Microsoft provides them without warranty.",
    ],
  );
}

function vendoredNativeSections() {
  const meta = JSON.parse(
    run("cargo", [
      "metadata",
      "--format-version",
      "1",
      "--no-default-features",
      "--features",
      "windows",
      "--manifest-path",
      path.join(tauriDir, "Cargo.toml"),
    ]),
  );
  const pkg = (name) => meta.packages.find((p) => p.name === name) ?? fail(`${name} is not in the dependency tree`);
  const whisperSys = pkg("whisper-rs-sys");
  const whisperDir = path.join(path.dirname(whisperSys.manifest_path), "whisper.cpp");
  const knfSys = pkg("knf-rs-sys");
  const knfDir = path.join(path.dirname(knfSys.manifest_path), "knf");
  return [
    entry(
      `whisper.cpp and ggml (compiled into CaptionCentre.exe via whisper-rs-sys ${whisperSys.version})`,
      [
        "Licence: MIT.",
        "Source: https://github.com/ggml-org/whisper.cpp and https://github.com/ggml-org/ggml",
      ],
      read(path.join(whisperDir, "LICENSE")),
    ),
    entry(
      "kaldi-native-fbank (compiled into CaptionCentre.exe via knf-rs-sys)",
      ["Licence: Apache-2.0.", "Source: https://github.com/csukuangfj/kaldi-native-fbank"],
      read(path.join(knfDir, "LICENSE")),
    ),
  ];
}

// ---------------------------------------------------------------------------
// 2. AI models downloaded on first use
// ---------------------------------------------------------------------------

const MIT_BODY = `Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.`;

function modelSection() {
  const manifest = JSON.parse(fs.readFileSync(path.join(appDir, "models.json"), "utf8"));
  const turbo = manifest.models.find((m) => m.id === "large-v3-turbo");
  if (!turbo?.source?.revision) fail("models.json has no pinned large-v3-turbo entry");
  return [
    heading("2. AI models downloaded on first use"),
    "",
    "Models are not included in the installer. CaptionCentre downloads the one you",
    "select from Hugging Face the first time it is needed and checks its SHA-256",
    "where models.json pins one. Each model's licence is shown in the app's model",
    "manager; the two downloaded by default are:",
    "",
    entry(
      "Whisper large-v3-turbo (default transcription model), ggml conversion",
      [
        "Licence: MIT. Weights by OpenAI (https://github.com/openai/whisper),",
        "converted to ggml format by the whisper.cpp project.",
        `Download: https://huggingface.co/ggerganov/whisper.cpp/blob/${turbo.source.revision}/ggml-large-v3-turbo.bin`,
        `SHA-256 ${turbo.source.sha256}`,
      ],
      `MIT License\n\nCopyright (c) 2022 OpenAI\n\n${MIT_BODY}`,
    ),
    entry(
      `Silero VAD (voice activity detection), ${manifest.vad.file}`,
      [
        "Licence: MIT. Model by Silero Team (https://github.com/snakers4/silero-vad),",
        `converted to ggml format by the whisper.cpp project (https://huggingface.co/${manifest.vad.repo}).`,
      ],
      `MIT License\n\nCopyright (c) 2020-present Silero Team\n\n${MIT_BODY}`,
    ),
  ].join("\n");
}

// ---------------------------------------------------------------------------
// 3. Rust crates
// ---------------------------------------------------------------------------

function rustSection() {
  // cargo-about refuses to write to a pipe on Windows, so go through a file.
  const tmp = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "cc-notices-")), "rust.txt");
  run(
    "cargo",
    [
      "about",
      "generate",
      "--no-default-features",
      "--features",
      "windows",
      "--manifest-path",
      path.join(tauriDir, "Cargo.toml"),
      "--config",
      path.join(tauriDir, "about.toml"),
      "--output-file",
      tmp,
      path.join(tauriDir, "about.hbs"),
    ],
    { cwd: tauriDir },
  );
  const out = fs.readFileSync(tmp, "utf8");
  fs.rmSync(path.dirname(tmp), { recursive: true, force: true });
  return [
    heading("3. Rust crates compiled into CaptionCentre.exe"),
    "",
    "Grouped by licence text; each group lists the crates it covers.",
    "",
    normalize(out),
  ].join("\n");
}

// ---------------------------------------------------------------------------
// 4. JavaScript packages
// ---------------------------------------------------------------------------

/** devDependencies that end up in the UI bundle (Tauri's JS bindings). */
function bundledDevDependency(name) {
  return name === "@tauri-apps/api" || name.startsWith("@tauri-apps/plugin-");
}

function npmSection() {
  const lock = JSON.parse(fs.readFileSync(path.join(appDir, "package-lock.json"), "utf8"));
  const manifest = JSON.parse(fs.readFileSync(path.join(appDir, "package.json"), "utf8"));
  const packages = lock.packages;

  // Resolve `name` as Node would from the package at `fromPath`.
  const resolve = (fromPath, name) => {
    let base = fromPath;
    for (;;) {
      const candidate = base ? `${base}/node_modules/${name}` : `node_modules/${name}`;
      if (packages[candidate]) return candidate;
      if (!base) return null;
      const idx = base.lastIndexOf("/node_modules/");
      base = idx === -1 ? "" : base.slice(0, idx);
    }
  };

  const roots = [
    ...Object.keys(manifest.dependencies ?? {}),
    ...Object.keys(manifest.devDependencies ?? {}).filter(bundledDevDependency),
  ];
  const seen = new Set();
  const queue = roots.map((name) => resolve("", name) ?? fail(`${name} is not in package-lock.json`));
  while (queue.length) {
    const p = queue.pop();
    if (seen.has(p)) continue;
    seen.add(p);
    const info = packages[p];
    for (const dep of Object.keys({ ...info.dependencies, ...info.optionalDependencies })) {
      const resolved = resolve(p, dep);
      if (resolved) queue.push(resolved);
    }
  }

  const repoOf = (pkgJson) => {
    const r = pkgJson.repository;
    const url = typeof r === "string" ? r : r?.url;
    return url ? url.replace(/^git\+/, "").replace(/\.git$/, "").replace(/^git:\/\//, "https://") : null;
  };
  const authorOf = (pkgJson) => {
    const a = pkgJson.author;
    return typeof a === "string" ? a.replace(/\s*[<(].*$/, "") : a?.name ?? null;
  };

  // Licence texts per installed package; packages from one monorepo share a
  // licence, so a package that ships no file can borrow its sibling's.
  const found = [];
  for (const p of [...seen].sort()) {
    const dir = path.join(appDir, p);
    if (!fs.existsSync(dir)) continue; // optional platform package not installed here
    const pkgJson = JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8"));
    const licenseFiles = fs
      .readdirSync(dir)
      .filter((f) => /^(licen[cs]e|copying|notice)(\b|[-._])/i.test(f))
      .filter((f) => fs.statSync(path.join(dir, f)).isFile())
      .sort();
    const texts = licenseFiles.map((f) => normalize(fs.readFileSync(path.join(dir, f), "utf8")));
    found.push({
      name: p.slice(p.lastIndexOf("node_modules/") + "node_modules/".length),
      version: packages[p].version,
      spdx: packages[p].license ?? pkgJson.license ?? "UNKNOWN",
      repo: repoOf(pkgJson),
      author: authorOf(pkgJson),
      text: texts.join(`\n\n${"- ".repeat(20).trim()}\n\n`),
    });
  }
  for (const pkg of found) {
    if (pkg.text) continue;
    const sibling = pkg.repo && found.find((o) => o.text && o.repo === pkg.repo && o.spdx === pkg.spdx);
    if (sibling) {
      pkg.text = `(No licence file in this package; licence file of ${sibling.name}, same repository ${pkg.repo}:)\n\n${sibling.text}`;
    } else if (/^MIT\b/.test(pkg.spdx)) {
      const holder = pkg.author ?? `the ${pkg.name} authors`;
      pkg.text =
        `(No licence file in this package; package.json declares ${pkg.spdx}.` +
        `${pkg.repo ? ` Source: ${pkg.repo}` : ""})\n\nMIT License\n\nCopyright (c) ${holder}\n\n${MIT_BODY}`;
    } else {
      fail(`${pkg.name} ships no licence file and declares ${pkg.spdx}; add a notice for it`);
    }
  }

  const groups = new Map();
  for (const pkg of found) {
    const { spdx, text } = pkg;
    const name = pkg.name;
    const info = { version: pkg.version };
    const key = `${spdx}\n${text}`;
    if (!groups.has(key)) groups.set(key, { spdx, text, users: [] });
    groups.get(key).users.push(`${name} ${info.version}`);
  }

  const body = [...groups.values()]
    .sort((a, b) => a.spdx.localeCompare(b.spdx) || a.users[0].localeCompare(b.users[0]))
    .map((g) => [THIN, `${g.spdx}`, "", "Used by:", ...g.users.map((u) => `  - ${u}`), "", g.text].join("\n"));

  return [
    heading("4. JavaScript packages bundled into the user interface"),
    "",
    `${found.length} packages, grouped by licence text.`,
    "",
    ...body,
  ].join("\n\n");
}

// ---------------------------------------------------------------------------

const parts = [
  "CaptionCentre third-party notices",
  "",
  "CaptionCentre is based on AutoSubs by Tom Moroney (MIT licence, see",
  "LICENSE.txt in the installation folder). It includes or downloads the",
  "third-party software listed below, under the licences reproduced here.",
  "",
  "This file is generated by AutoSubs-App/scripts/generate-notices.mjs",
  "(npm run notices). Do not edit it by hand.",
  "",
  "Contents",
  "  1. Programs and native libraries shipped with CaptionCentre",
  "  2. AI models downloaded on first use",
  "  3. Rust crates compiled into CaptionCentre.exe",
  "  4. JavaScript packages bundled into the user interface",
  "",
  heading("1. Programs and native libraries shipped with CaptionCentre"),
  "",
  ffmpegSection(),
  "",
  ...nugetSections().flatMap((s) => [s, ""]),
  ...vendoredNativeSections().flatMap((s) => [s, ""]),
  modelSection(),
  "",
  rustSection(),
  "",
  npmSection(),
  "",
];

const text = parts.join("\n").replace(/\n{3,}/g, "\n\n").replace(/\n/g, "\r\n");
fs.writeFileSync(outFile, text, "utf8");
console.log(`Wrote ${path.relative(process.cwd(), outFile)} (${(text.length / 1024).toFixed(0)} KiB)`);
