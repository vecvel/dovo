// OWNER: AI-13
// EXTENDED: AIS-15 (the job result and `resegment` drafts carry word timings, D-69)
//
// Sub-barrel of `lib/src/pipeline/`: TranscriptionServiceImpl and the job pipeline (plan, cache,
// model, extract, language, transcribe, map, segment, result), progress/ETA, the speech folder
// layout and the result-to-command helper.
//
// Word timings (D-69, AIS-15): the segmenter puts each recognised word on its draft (grapheme
// range and cue-relative time); the job result, `resegment` and `toCommand` hand those drafts to
// `AddGeneratedCaptionTrack`/`ReplaceGeneratedCaptions` unchanged, so generated cues keep them.

library;

export 'caption_assembly.dart';
export 'job_progress.dart';
export 'pipeline_support.dart';
export 'transcription_service_impl.dart';
