# Maintainer: releasing a new caption template

> **For maintainers only.** Do not include `caption-bin.drb` in a contributor
> PR: the binary is opaque in code review.

When the macro changes, the caption bin must be regenerated before the installer is built. This is handled by the maintainer, not contributors, since the binary is opaque in code review.

The steps are in [the Resolve-Integration README](../README.md#rebuilding-the-caption-template-maintainers): in `AutoSubs-App/`, `npm run build-caption-template` (offline, no Resolve), then `npm run build-caption-template -- finalize`, then one check in Resolve that the imported captions look right. The header of `AutoSubs-App/scripts/build-caption-template.mjs` repeats these steps.

What the app expects inside `caption-bin.drb`: a bin named **`CaptionCentre`** (`caption_style.BIN_NAME`) holding a Fusion title clip named **`CaptionCentre Caption <version>`** (`caption_style.DISPLAY_NAME` plus the string in `modules/caption_template_version.lua`), whose comp contains the macro root tool **`CaptionCentre`** (`caption_style.TOOL_NAME`, the `MacroOperator` name in `autosubs-macro.setting`) connected to `MediaOut1`, with the macro's inner Text+ tool still named `Template`. Let the scripts do the naming: the Node step reads all three names from `modules/caption_style.lua` and refuses to finalize a `.drb` whose names, macro, wiring or version stamp do not match.

## How the offline build works

`scripts/caption-drb.mjs` takes an existing caption bin export (by default the current `caption-bin.drb`; the first one was upstream AutoSubs' bin) and changes only what CaptionCentre needs:

- the bin's `<Name>` and its zip folder (`MediaPool/Master/000_<bin name>/`), and `<ProjectName>` in `project.xml`;
- the template clip (the bin's only clip whose comp is a `MacroOperator`): its `<Name>`, the name inside its `FieldsBlob`, and its comp's tools, which become the macro's tools from `autosubs-macro.setting` followed by the base comp's own `MediaOut1` (fed by `Template.Output`, as before);
- the comp's `CustomData`, which becomes `{ TEMPLATE_ID = "Text+", CaptionCentre = { TemplateVersion = "<version>" } }`, what `comp:SetData("CaptionCentre.TemplateVersion", v)` stores;
- every UUID in every layer, each replaced by a fresh one (the same old id always maps to the same new id), so the bin never shares ids with an AutoSubs bin imported into the same project.

The `Basic Template` clip, the comp settings, frame rate and duration are kept byte for byte. The macro goes in the way Resolve writes comps: comments dropped, whitespace collapsed, long strings turned into quoted strings. The build checks it is the same Lua token for token.

## The .drb format

Decoded from Resolve 21.1 exports by `scripts/drb-codec.mjs`; `scripts/drb-codec.test.ts` proves the decoder re-encodes the shipped file unchanged.

- **The file** is a zip (deflate, data descriptors): `project.xml`, `MediaPool/Master/MpFolder.xml`, `MediaPool/Master/<NNN>_<bin>/MpFolder.xml`.
- **`<FieldsBlob>`** (hex) is either a Qt `QVariantMap` (starts with u32 1: version, count, then key/value pairs) or an *envelope*: u32 version, u32 length of the rest, a flag byte `0x80` (raw) or `0x81` (zstd frame), then the payload. A media pool clip's payload is protobuf: field 1 → field 2 is the clip name, then "Fusion Title", frame rate, duration, "Text+". The master folder's payload lists its sub-bins by UUID.
- **`<CompositionBA>`** (hex) is Qt `qCompress` (u32 big-endian length + zlib) of a `QVariantMap` `{ count, 0_name, 0_mediaIdList, 0_data }`. `0_data` is the comp text (`Composition { ... CustomData = {...} ... Compressed = true, }`), a NUL, a u32 little-endian length, and a zlib stream of the tools text (a Lua table, NUL-terminated).

Measured: the layout above, the round trip, and that every rewritten layer decodes back to what was written. Assumed, until Resolve imports the file: that Resolve accepts zstd and zlib streams written by Node (they are standard, but not byte-identical to Resolve's own), that it reads the clip name from `<Name>` and the protobuf alike (both are set), that the compact macro text parses like the pretty-printed `.setting`, and that fresh UUIDs everywhere (including the project settings inside `project.xml`) do not upset the import. `project.xml`'s settings blob still holds upstream's render path (`com.autosubs/Audio`); it is project configuration, not something the server reads.

## The older in-Resolve route

`npm run build-caption-template -- --in-resolve` bakes the macro into **CaptionCentre - Build Caption Template.lua** for **Workspace → Scripts**. It does not work on Resolve 21.2 (`comp:Paste` adds nothing for any input, and `bmd.readstring` errors), and is kept only in case a later Resolve fixes that. Notes on how it worked:

The split exists because Resolve 21 runs Workspace > Scripts scripts in a sandboxed Lua state with no `io`, `ffi`, `os.rename`, `os.remove` or `bmd.readfile`. The Node step bakes the macro text into the generated script as a Lua long string and does every file operation (clearing the staging folder, swapping in the new `.drb`, writing the version module); Resolve only writes the `.drb` itself, through `Folder:Export`.

#### Resolve/Fusion quirks the script works around

Both fail *silently*, and both previously caused an earlier version of this build to export a bin still containing the **previous** macro:

1. **`mediaPool:AppendToTimeline()` does not report a blocked append.** If anything already occupies the target slot on the target track, nothing is added but the call still returns a truthy `timelineItem`. Every method on that handle returns *no value at all* (not even `nil`), so `tostring(item:GetName())` raises "value expected" rather than printing `nil`. The script works on a scratch timeline of its own, appends onto freshly added tracks, and validates every handle before using it.

2. **`comp:Paste()` only works on the comp shown in the Fusion page, never the Resolve-API one.** A comp from `timelineItem:GetFusionCompByIndex()` reliably round-trips `SetData`/`GetData` and reports its tools, but `Paste()` on it returns `false` and adds nothing. Only the Fusion page's current comp (`fu.CurrentComp`) can paste, and "current" is whatever comp was last active, which appending does not change. A long session also accumulates hundreds of open comps, so the current comp is effectively arbitrary.

   The script bridges the two: it stamps a one-off token onto the Resolve-API comp, calls `LoadFusionCompByName()` plus `OpenPage("fusion")` to make that comp active, and refuses to paste unless the current comp reports the same token back. Before pasting it deletes the title's own tools (everything but `MediaOut1`), so the macro's `Template` tool is not renamed on paste. After pasting it stamps the template version and re-reads it through the Resolve API to confirm the edit landed on the timeline clip.

Resolve has no scripting call that turns a timeline clip into a media pool clip, so the finished clip has to be dragged into the bin by hand. Because that is a manual choice, the script checks the version stamp on whatever lands in the bin, ignores clips without it, and exports only when the bin holds exactly the template clip.
