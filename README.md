# CaptionCentre

Free, local AI subtitles for **DaVinci Resolve 21.2** on Windows, with a **beta for Mac**. No subscription, no account, and no audio leaving your computer.

> **CaptionCentre is a fork of [AutoSubs](https://github.com/tmoroney/auto-subs) by Tom Moroney (MIT licence).** It adapts AutoSubs for DaVinci Resolve 21.2, with minor improvements. All the core features (transcription, the AI models, speaker labels and caption templates) are AutoSubs' work.

- **Speech to subtitles:** turns your timeline audio (or any audio or video file) into timestamped subtitles. Pick from several AI models, from fast and lightweight to maximum accuracy.
- **Speaker labels:** detects who is speaking and labels each speaker, so each person can have their own caption style.
- **Many languages:** transcribe almost any language on your own PC, and translate the subtitles into other languages.
- **Animated captions:** sends word-by-word animated captions, or any Text+ title from your media pool, straight onto your Resolve timeline.

CaptionCentre also runs on its own as a standalone app, without Resolve.

**Privacy:** speech recognition runs entirely on your PC, and no audio is uploaded. Two things do use the internet: the AI models are downloaded from Hugging Face the first time you use them, and translating into a language marked with a cloud icon sends the subtitle text (not the audio) to Google Translate.

## Platform

CaptionCentre needs **DaVinci Resolve 21.2** (the free version is fine) and one of these:

- **Windows:** 64-bit Windows 10 or Windows 11.
- **Mac (beta):** macOS 13.4 or later, Apple Silicon or Intel.

**The Mac version is a beta.** The Intel version was tested on an Intel Mac (installing, opening and transcribing). The Apple chip version has **not been run on a Mac yet**. Neither has been tested **with DaVinci Resolve on a Mac**. Please [report](https://github.com/amann106/CaptionCentre/issues) what works and what doesn't. The Mac version builds on AutoSubs' Mac code. There is no Linux version.

## What's different from AutoSubs

- **Works with DaVinci Resolve 21.2's scripting changes**, including the free version: the connection to Resolve was rebuilt for Resolve's new scripting restrictions, and the caption template was fixed so it builds and works in 21.2.
- **Asks before replacing captions.** When the section you transcribed (between the In and Out points) already has captions, CaptionCentre offers to replace them. Captions outside that section are never touched, and neither are your own Text+ titles.
- **Leaves Resolve as it found it.** After exporting audio from your timeline, CaptionCentre restores Resolve's render settings, track states, In/Out marks and page.
- **Replace all with Undo** in the subtitle search, and **clearer, plain-English error messages** (with the technical details still available).
- **Installs alongside AutoSubs.** CaptionCentre has its own name, install folder, settings and Resolve menu entry, so installing or removing CaptionCentre does not affect an existing AutoSubs install.
- **Removed:** the automatic updater, Premiere Pro and After Effects support, and the donate and promotional screens.
- **The installer is not code-signed**, so Windows or macOS warns about it (see [Install](#install)).

Known problems found while testing on Resolve 21.2 are listed in **[Known issues](docs/known-issues.md)**. Changes for each version are in the **[release notes](release-notes.md)**.

---

## Download

Get the latest installer from the **[Releases page](https://github.com/amann106/CaptionCentre/releases)**:

- **Windows:** the file ending in `_x64-setup.exe`
- **Mac with an Apple chip (M1 or newer):** the file ending in `_Mac-Apple-Silicon.pkg`
- **Mac with an Intel chip:** the file ending in `_Mac-Intel.pkg`

To see which chip a Mac has: Apple menu > **About This Mac**.

## Install

### Windows

1. Download the `.exe` installer from the [Releases page](https://github.com/amann106/CaptionCentre/releases).
2. Run the installer. Windows SmartScreen may show **"Windows protected your PC"** because the installer is not code-signed. Click **More info**, then **Run anyway**.
3. Follow the installer. The installer also adds **CaptionCentre** to Resolve's **Workspace → Scripts** menu.

### Mac (beta)

The first time, macOS blocks the installer. To allow it:

1. Double-click the `.pkg` file. macOS says it can't check the file. Click **Done** (not **Move to Trash**).
2. Open the Apple menu > **System Settings** > **Privacy & Security**.
3. Scroll down to **Security**. Next to the message about CaptionCentre, click **Open Anyway**. The button is only there for about an hour after step 1.
4. Confirm with **Open Anyway** and enter your Mac password. The installer opens.

Apple shows this warning because CaptionCentre is not registered with Apple's paid developer programme. Only do this for a file you downloaded from the CaptionCentre Releases page. Apple's own page about this: [Open a Mac app from an unknown developer](https://support.apple.com/guide/mac-help/mh40616/mac).

---

For step-by-step instructions with more detail (including what to do if Windows blocks the installer completely), read the **[install and use guide](docs/install-guide.md)**.

## Use it in DaVinci Resolve

1. Open DaVinci Resolve, then open your project and a timeline.
2. In Resolve's top menu, choose **Workspace → Scripts → CaptionCentre**. This connects Resolve to CaptionCentre and opens the CaptionCentre window.
3. On the left side of the CaptionCentre window, set **Source** to **Timeline** and tick the audio track with the speech. Choose the **Language** (and **Translate** if you want the subtitles in another language) and the **Model**.
4. Click **Generate**. When the work finishes, the subtitles appear in the **Subtitles** list on the right.
5. Check and correct the subtitles. Choose the output track and caption style on the line above the **Send to Timeline** button, then click **Send to Timeline**.
6. If the section you transcribed already has captions, CaptionCentre asks **"Remove the previous captions?"**. Tick **Remove existing captions** to replace the old captions, or leave it unticked to keep them (the new captions then go on the next free track), then click **Send**.

Run **Workspace → Scripts → CaptionCentre** once each time you start Resolve, and again after switching projects.

## Use it on its own

1. Open CaptionCentre from the Start menu (Windows) or the Applications folder (Mac). If the mode menu at the top left shows **DaVinci Resolve**, switch it to **Standalone**.
2. Set **Source** to **File**, then drop an audio or video file onto the box or click the box to choose a file.
3. Choose the **Language** (and **Translate** if needed) and the **Model**.
4. Click **Generate**, then check the speakers and subtitles.
5. Click **Export** and choose a format: **Subtitles (.srt)**, **SRT with speakers**, **SRT speaker colours**, **Transcript (.txt)** or **Raw JSON (.json)**.

### Command line

CaptionCentre can also transcribe from a terminal. See the **[CLI Guide](CLI.md)**.

---

## Supported Models

CaptionCentre ships with several local transcription model families. All run fully on your computer; nothing is sent to the cloud. Models are downloaded on demand from the in-app Model Manager.

> Accuracy is a relative 1–4 rating within CaptionCentre (higher is better). Sizes and RAM figures are approximate.

### Whisper

OpenAI's Whisper, via `whisper-rs` (GGML). Each size is available in a multilingual variant and an `.en` English-only variant (the `.en` models are slightly more accurate on English audio).

| Model | Size | RAM | Languages | Accuracy |
|---|---|---|---|---|
| tiny / tiny.en | 80 MB | 1 GB | Multilingual / English | ★ |
| base / base.en | 150 MB | 1 GB | Multilingual / English | ★ |
| small / small.en | 480 MB | 2 GB | Multilingual / English | ★★ |
| medium / medium.en | 1.5 GB | 5 GB | Multilingual / English | ★★★ |
| large-v3-turbo | 1.6 GB | 6 GB | Multilingual | ★★★ |
| large-v3 | 3.1 GB | 10 GB | Multilingual | ★★★★ |

### Moonshine

Useful Sensors' Moonshine, via ONNX Runtime. The `tiny` English model is quantized; the language-specific `tiny` variants and the `base` model are float-precision.

| Model | Size | RAM | Language | Accuracy |
|---|---|---|---|---|
| moonshine-tiny | 60 MB | 1 GB | English | ★ |
| moonshine-tiny-ar | 120 MB | 1 GB | Arabic | ★★★ |
| moonshine-tiny-zh | 120 MB | 1 GB | Chinese | ★★★ |
| moonshine-tiny-ja | 120 MB | 1 GB | Japanese | ★★★ |
| moonshine-tiny-ko | 120 MB | 1 GB | Korean | ★★★ |
| moonshine-tiny-uk | 120 MB | 1 GB | Ukrainian | ★★ |
| moonshine-tiny-vi | 120 MB | 1 GB | Vietnamese | ★★★ |
| moonshine-base | 200 MB | 1 GB | English | ★★ |

### Parakeet

NVIDIA's Parakeet-TDT-0.6B-v3 (int8 ONNX). Fast and accurate, with support for 25 European languages plus Russian and Ukrainian. Orukeet is a community variant on the same engine, faster and more accurate than Parakeet, with weights under CC BY-SA 4.0.

| Model | Size | RAM | Languages | Accuracy |
|---|---|---|---|---|
| orukeet | 672 MB | 4 GB | 25 languages (EU + RU + UK) | ★★★★ |
| parakeet | 700 MB | 2 GB | 25 languages (EU + RU + UK) | ★★★★ |

### SenseVoice

Alibaba's SenseVoice (int8 ONNX). Compact and well-suited to CJK audio.

| Model | Size | RAM | Languages | Accuracy |
|---|---|---|---|---|
| sense-voice | 230 MB | 1 GB | Chinese, English, Japanese, Korean, Cantonese | ★★★ |

### Canary

NVIDIA's Canary-1B-v2 (int8 ONNX). A multilingual encoder-decoder model that also supports native translation.

| Model | Size | RAM | Languages | Accuracy |
|---|---|---|---|---|
| canary | 1 GB | 3 GB | 25 languages (EU + RU + UK) | ★★★★ |

### Cohere

Cohere Transcribe (int4 ONNX). The highest-accuracy option for a focused set of 14 widely-spoken languages.

| Model | Size | RAM | Languages | Accuracy |
|---|---|---|---|---|
| cohere | 2 GB | 4 GB | Arabic, German, Greek, English, Spanish, French, Italian, Japanese, Korean, Dutch, Polish, Portuguese, Vietnamese, Chinese | ★★★★ |

### GigaAM

Sber's GigaAM v3 (int8 ONNX). A Conformer model trained on 700k hours of Russian speech, and the most accurate option for Russian audio. The end-to-end CTC variant outputs punctuated, normalized text.

| Model | Size | RAM | Languages | Accuracy |
|---|---|---|---|---|
| gigaam-v3 | 225 MB | 2 GB | Russian, English | ★★★★ |

GigaAM Multilingual (600M, int8 ONNX) covers Central Asian languages that the other models handle poorly (Whisper large v3 scores 58–110% WER on Kazakh, Kyrgyz and Uzbek). It uses a character-wise CTC head, so unlike GigaAM v3 its output has no punctuation or capitalization.

| Model | Size | RAM | Languages | Accuracy |
|---|---|---|---|---|
| gigaam-multilingual | 592 MB | 3 GB | Russian, Kazakh, Kyrgyz, Uzbek, English | ★★★★ |

### Omni-ASR

Meta's Omnilingual ASR (1B CTC, fp32 ONNX). Covers 1600+ languages, making it the fallback for languages no specialist model supports. Output is lowercase with no punctuation.

| Model | Size | RAM | Languages | Accuracy |
|---|---|---|---|---|
| omni-asr-1b-ctc | 3.7 GB | 4 GB | 1600+ languages | ★★★ |

### Diarization & VAD

In addition to transcription models, CaptionCentre downloads a speaker diarization model (~40 MB, selectable in the Model Manager) and a Silero VAD model (downloaded automatically for voice activity detection during transcription). An optional MMS forced-alignment model (~320 MB, CC BY-NC 4.0) can also be downloaded for word-level timestamps; see [Model licensing](#model-licensing).

---

## Documentation

- **[Install and use guide](docs/install-guide.md)** - Installing CaptionCentre and making captions in Resolve
- **[Known issues](docs/known-issues.md)** - Problems found while testing on Resolve 21.2
- **[Release notes](release-notes.md)** - What changed in each version
- **[CLI Guide](CLI.md)** - Command-line interface reference
- **[Contributing Guide](CONTRIBUTING.md)** - Development setup and contribution workflow
- **[App README](AutoSubs-App/README.md)** - Technical architecture and code organization
- **[Resolve Integration](Resolve-Integration/README.md)** - DaVinci Resolve integration architecture and development

---

## Model licensing

CaptionCentre code is MIT-licensed. The optional MMS forced-alignment weights are downloaded separately and licensed under [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/) for noncommercial use. Users are responsible for ensuring their use complies with the model licence.

The forced-aligner weights originate from Meta's MMS model, with forced-alignment conversion work by MahmoudAshraf and ONNX/INT8 conversion by [onnx-community](https://huggingface.co/onnx-community/mms-300m-1130-forced-aligner-ONNX). Conversion and quantization changes were made by those respective projects; no endorsement is implied.

While MMS supports over a thousand languages, word-level alignment relies on romanizing the transcript with [uroman](https://github.com/o24s/uroman-rs). uroman covers the major world scripts (Latin, Cyrillic, Arabic, CJK, most Indic scripts, etc.), but very low-resource minority languages whose scripts are not included in its data may produce degraded or missing word timestamps.

## Credits

CaptionCentre is a fork of [AutoSubs](https://github.com/tmoroney/auto-subs) by Tom Moroney (MIT licence); the core features are AutoSubs' work. See [LICENSE](LICENSE).

CaptionCentre is also built on these open-source projects:

- [whisper-rs](https://codeberg.org/tazz4843/whisper-rs) - Rust bindings for Whisper C++ library
- [transcribe-rs](https://github.com/cjpais/transcribe-rs) - ONNX Runtime transcription with Moonshine and Parakeet models
- [pyannote-rs](https://github.com/thewh1teagle/pyannote-rs) - Rust implementation of Pyannote for speaker diarization (integrated into app code for improvements)
