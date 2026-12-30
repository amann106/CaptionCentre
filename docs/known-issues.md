# Known issues

Issues found while testing CaptionCentre 1.0.0 on DaVinci Resolve 21.2 (Windows). Unless noted, each one comes
from the original AutoSubs code that CaptionCentre is based on; CaptionCentre has not changed that code.

Found an issue that is not listed here? Report it at https://github.com/amann106/CaptionCentre/issues.

## Broken

### Translating to English with the default model
- **What happens:** with **Translate** on and **English** as the target, the captions stay in the original language
  and their word timings are wrong (one word can span several seconds).
- **Why:** translation to English uses Whisper's built-in translation, which the default model (large-v3-turbo)
  does not support (`resolve_native_target` in `transcription-engine/src/engine.rs`).
- **Workaround:** choose a Whisper model that is not a "turbo" model when translating to English. Translating to
  any other language works (it uses the online translator).

### Forced Alignment joins some words
- **What happens:** with **Forced Alignment** on, some neighbouring words lose the space between them
  ("keepit", "willcontinue") and a few captions get zero length.
- **Workaround:** use **Whisper Word Refinement** instead for more accurate word timing.

### Long animations overlap
- **What happens:** with an animation length of about 1.7 seconds or more, the in and out animations overlap and
  captions animate wrongly.
- **Where:** the in/out keyframes in the caption macro (`Resolve-Integration/autosubs-macro.setting`, around lines
  394-395).
- **Workaround:** keep the animation length below about 1.5 seconds.

## May not work (not confirmed)

### Built-in styles that use macOS fonts may show no text on Windows
- **Affected:** built-in styles using **Chalkboard**, **Menlo** or **Futura**.
- **Why:** these fonts are not on Windows. CaptionCentre swaps in another font through `fu.FontManager`
  (`font_fallback.lua`), which is not confirmed to work in Resolve 21.2's script environment, and the swap is
  skipped when the transcript has no language set. A Text+ with a missing font renders nothing.
- **Workaround:** if a style shows no text, pick another style or change its font.

### "Bubble" highlight styles
- **What happens:** the bubble highlight probably does not appear. The styles set inputs that the caption macro
  does not have (`autosubs-macro.setting`, around lines 1039-1050).

### Small animation glitches
- **"Out only" animation mode:** the lead-in is calculated before the style settings are applied, so it can start
  at the wrong time (`caption_style.lua`, text set before settings).
- **Order spline "StretchEnd":** the macro sets an input that does not exist on that spline, so it has no effect
  (`autosubs-macro.setting`, around line 443).

## CaptionCentre-specific

### The Mac version is only partly tested
- **Intel version, tested on an Intel Mac:** installing, opening, transcribing, and CaptionCentre's side of the
  connection to Resolve.
- **Apple chip version (M1 or newer):** built, but not run on a Mac yet.
- **Not tested on either:** anything inside Resolve on a Mac, such as exporting the timeline audio and placing captions.
- The Resolve version from the **Mac App Store** may block the connection. If CaptionCentre can't connect, try the
  Resolve version from the Blackmagic Design website.

### Empty caption track can stay after "Remove existing captions"
- **What happens:** after the old captions are removed, Resolve sometimes still lists one item on the emptied track
  (no name, no position), so CaptionCentre does not delete the track. The new captions still go on that track, so
  nothing piles up. Cause not yet known; the app log records it as `leftovers` in the caption removal report.

### Don't run the command-line tool during a transcription in the app
- The command-line tool and the app share one temporary audio file (`normalized_audio.wav`), so running both at
  the same time can mix up their audio.
