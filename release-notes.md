# CaptionCentre 1.0.1

Free, local AI subtitles for **DaVinci Resolve 21.2**, on Windows and now on **Mac (beta)**.

## What's new

- **Only the section you selected.** When you send captions, CaptionCentre now only looks at the section between your **In and Out points**. It no longer counts, or offers to remove, the captions on the rest of the timeline, and it leaves your own Text+ titles alone.
- **Asking is now optional.** CaptionCentre asks before replacing captions. Tick **Don't ask me again**, or use **Settings > Existing captions**, to always keep or always replace them.
- **Mac version (beta).** For Apple Silicon and Intel Macs with macOS 13.4 or later.

## Download

| Your computer | File (under **Assets** below) |
|---|---|
| Windows 10 or 11 | `CaptionCentre_1.0.1_x64-setup.exe` |
| Mac with an Apple chip (M1 or newer) | `CaptionCentre_1.0.1_Mac-Apple-Silicon.pkg` |
| Mac with an Intel chip | `CaptionCentre_1.0.1_Mac-Intel.pkg` |

Already have CaptionCentre? Run the new installer over the old version, then restart DaVinci Resolve. Your settings and subtitles are kept.

**Windows:** if you see "Windows protected your PC", click **More info**, then **Run anyway**.

## Mac: allowing the installer the first time

1. Double-click the `.pkg` file. macOS says it can't check the file. Click **Done** (not **Move to Trash**).
2. Open the Apple menu > **System Settings** > **Privacy & Security**.
3. Scroll down to **Security**. Next to the message about CaptionCentre, click **Open Anyway**. The button is only there for about an hour after step 1.
4. Confirm with **Open Anyway** and enter your Mac password. The installer opens.

Apple shows this warning because CaptionCentre is not registered with Apple's paid developer programme. Only do this for a file you downloaded from the CaptionCentre Releases page.

**The Mac version is a beta.** The Intel version was installed, opened and used to transcribe on an Intel Mac. The Apple chip version (M1 or newer) is **untested**: it has not been run on a Mac yet. Neither has been tested **with DaVinci Resolve on a Mac**. Please [report](https://github.com/amann106/CaptionCentre/issues) what works and what doesn't.

## More help

- [Install and use guide](https://github.com/amann106/CaptionCentre/blob/main/docs/install-guide.md)
- [Known issues](https://github.com/amann106/CaptionCentre/blob/main/docs/known-issues.md)

CaptionCentre is based on [AutoSubs](https://github.com/tmoroney/auto-subs) by Tom Moroney, released under the MIT License.
