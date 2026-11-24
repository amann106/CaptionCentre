# Maintainer: releasing a new caption template

> **For maintainers only.** Do not include `caption-bin.drb` in a contributor
> PR: the binary is opaque in code review, and the app has to be codesigned
> before shipping.

When the macro changes, the caption bin must be regenerated before release. This is handled by the maintainer, not contributors, since the binary is opaque in code review and the app must be codesigned before shipping.

The steps are in [the Resolve-Integration README](../README.md#rebuilding-the-caption-template-maintainers): `npm run build-caption-template` in `AutoSubs-App/`, then **Workspace → Scripts → CaptionCentre - Build Caption Template** (it opens its own `CaptionCentre Template Build` project; one manual drag of the finished clip into the new **CaptionCentre** bin), then `npm run build-caption-template -- finalize`.

What the app expects inside `caption-bin.drb`: a bin named **`CaptionCentre`** (`caption_style.BIN_NAME`) holding a Fusion title clip named **`CaptionCentre Caption <version>`** (`caption_style.DISPLAY_NAME` plus the string in `modules/caption_template_version.lua`), whose comp contains the macro root tool **`CaptionCentre`** (`caption_style.TOOL_NAME`, the `MacroOperator` name in `autosubs-macro.setting`) connected to `MediaOut1`, with the macro's inner Text+ tool still named `Template`. Let the scripts do the naming: the Node step reads all three names from `modules/caption_style.lua` and refuses to finalize a `.drb` whose bin or clip name does not match.

The split exists because Resolve 21 runs Workspace > Scripts scripts in a sandboxed Lua state with no `io`, `ffi`, `os.rename`, `os.remove` or `bmd.readfile`. The Node step bakes the macro text into the generated script as a Lua long string and does every file operation (clearing the staging folder, swapping in the new `.drb`, writing the version module); Resolve only writes the `.drb` itself, through `Folder:Export`.

#### Resolve/Fusion quirks the script works around

Both fail *silently*, and both previously caused the old updater to export a bin still containing the **previous** macro:

1. **`mediaPool:AppendToTimeline()` does not report a blocked append.** If anything already occupies the target slot on the target track, nothing is added but the call still returns a truthy `timelineItem`. Every method on that handle returns *no value at all* (not even `nil`), so `tostring(item:GetName())` raises "value expected" rather than printing `nil`. The script works on a scratch timeline of its own, appends onto freshly added tracks, and validates every handle before using it.

2. **`comp:Paste()` only works on the comp shown in the Fusion page, never the Resolve-API one.** A comp from `timelineItem:GetFusionCompByIndex()` reliably round-trips `SetData`/`GetData` and reports its tools, but `Paste()` on it returns `false` and adds nothing. Only the Fusion page's current comp (`fu.CurrentComp`) can paste, and "current" is whatever comp was last active, which appending does not change. A long session also accumulates hundreds of open comps, so the current comp is effectively arbitrary.

   The script bridges the two: it stamps a one-off token onto the Resolve-API comp, calls `LoadFusionCompByName()` plus `OpenPage("fusion")` to make that comp active, and refuses to paste unless the current comp reports the same token back. Before pasting it deletes the title's own tools (everything but `MediaOut1`), so the macro's `Template` tool is not renamed on paste. After pasting it stamps the template version and re-reads it through the Resolve API to confirm the edit landed on the timeline clip.

Resolve has no scripting call that turns a timeline clip into a media pool clip, so the finished clip has to be dragged into the bin by hand. Because that is a manual choice, the script checks the version stamp on whatever lands in the bin, ignores clips without it, and exports only when the bin holds exactly the template clip.
