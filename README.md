# CaptionCentre

Free, local AI subtitles for **DaVinci Resolve 21.2 on Windows**. No cloud, no subscription, no account, and no audio leaving your PC.

- 🎙️ **Speech to subtitles:** turns your timeline audio (or any audio or video file) into accurate, timestamped subtitles. Pick from several AI models, from fast and lightweight to maximum accuracy.
- 👥 **Speaker labels:** detects who is speaking and labels each speaker, so you can give each person their own caption style.
- 🌍 **Many languages:** transcribe or translate almost any language, all processed on your own machine.
- ✨ **Animated captions:** sends word-by-word animated captions, or any Text+ title from your media pool, straight onto your Resolve timeline.

CaptionCentre also runs on its own as a standalone app, without Resolve.

---

## Download

Get the latest Windows installer from the **[Releases page](https://github.com/amann106/CaptionCentre/releases)**.

## Install

1. Download the `.exe` installer from the [Releases page](https://github.com/amann106/CaptionCentre/releases).
2. Run it. Windows SmartScreen may show **"Windows protected your PC"** because the installer is new and not yet widely downloaded. Click **More info**, then **Run anyway**.
3. Follow the installer. When it finishes, CaptionCentre is ready to use from Resolve.

## Use it in DaVinci Resolve

1. Open DaVinci Resolve and your project.
2. In the top menu, choose **Workspace → Scripts → CaptionCentre**. This connects Resolve to the app and opens CaptionCentre.
3. Pick your timeline audio, model and language, then click **Transcribe**.
4. Check the subtitles and speakers, choose a caption style, and send them to your timeline.

Run **Workspace → Scripts → CaptionCentre** once each time you start Resolve.

## Use it on its own

1. Open CaptionCentre from the Start menu and select an audio or video file.
2. Pick your model and language or translation options.
3. Click **Transcribe**, then edit speakers and subtitles as needed.
4. Export as SRT or text, or copy to the clipboard.

### Command line

CaptionCentre can also transcribe from a terminal. See the **[CLI Guide](CLI.md)**.

---

## Supported Models

CaptionCentre ships with several local transcription model families. All run fully on your PC; nothing is sent to the cloud. Models are downloaded on demand from the in-app Model Manager.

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

Based on [AutoSubs](https://github.com/tmoroney/auto-subs) by Tom Moroney (MIT licence). See [LICENSE](LICENSE).

CaptionCentre is also built on these open-source projects:

- [whisper-rs](https://codeberg.org/tazz4843/whisper-rs) - Rust bindings for Whisper C++ library
- [transcribe-rs](https://github.com/cjpais/transcribe-rs) - ONNX Runtime transcription with Moonshine and Parakeet models
- [pyannote-rs](https://github.com/thewh1teagle/pyannote-rs) - Rust implementation of Pyannote for speaker diarization (integrated into app code for improvements)
