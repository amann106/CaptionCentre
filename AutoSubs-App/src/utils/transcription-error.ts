/**
 * Sorts a failed transcription run into the few kinds a user can act on, so
 * the error dialog can lead with plain words and a next step instead of the
 * engine's raw text. The raw text stays available as the dialog's details.
 *
 * Kept free of runtime imports so it can be unit tested under plain Node.
 */
export type TranscriptionFailureKind =
  | "gpu"
  | "download"
  | "audioExport"
  | "fileRead"
  | "unknown";

// Graphics-card failures from whisper.cpp / ggml (Vulkan, CUDA) and ONNX
// Runtime (DirectML), plus plain allocation failures, which on a large model
// are almost always graphics memory.
const GPU_PATTERNS = [
  /out of (device |video |gpu )?memory/i,
  /outofmemory|ErrorOutOfDeviceMemory|ErrorDeviceLost/i,
  /\bOOM\b/,
  /\bcuda\b|cublas|cudnn/i,
  /vulkan|\bvk_|VkResult|ggml_vulkan/i,
  /directml|\bdxgi\b|d3d12/i,
  /failed to allocate|allocation failed|cannot allocate|unable to allocate/i,
  /\bgpu\b/i,
];

// Model fetches: `ensure_models` wraps every failure in "Failed to prepare
// models", and the model manager names downloads and integrity checks.
const DOWNLOAD_PATTERNS = [
  /failed to prepare models/i,
  /failed to (re-)?download/i,
  /model validation failed|integrity check/i,
  /hf-hub|huggingface/i,
  /error sending request|dns error|failed to lookup address|connection (reset|refused|closed)|timed out|network/i,
];

// The source file could not be opened or decoded.
const FILE_READ_PATTERNS = [
  /failed to normalize audio/i,
  /ffmpeg (failed|execution failed)/i,
  /invalid data found|could not find codec|unsupported (codec|format)|does not contain any stream|no audio (stream|track)/i,
  /no such file|cannot find the (file|path)|os error 2\b|os error 3\b/i,
  /failed to (open|read|decode)|could not (open|read|decode)/i,
  /permission denied|access is denied|os error 5\b/i,
];

export function classifyTranscriptionFailure(
  rawMessage: string,
  options: { isAudioExport?: boolean } = {},
): TranscriptionFailureKind {
  // Where the run stopped decides the kind before the wording does: an audio
  // export failure can mention anything, but the fix is always on Resolve's side.
  if (options.isAudioExport) return "audioExport";

  const message = rawMessage ?? "";
  // Downloads are checked first: their wrapper text can carry words such as
  // "timed out" that never mean a graphics problem.
  if (DOWNLOAD_PATTERNS.some((re) => re.test(message))) return "download";
  if (GPU_PATTERNS.some((re) => re.test(message))) return "gpu";
  if (FILE_READ_PATTERNS.some((re) => re.test(message))) return "fileRead";
  return "unknown";
}
