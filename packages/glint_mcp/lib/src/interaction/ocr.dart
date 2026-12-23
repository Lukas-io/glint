import 'dart:async';
import 'dart:convert';

import '../observability/call_progress.dart';
import 'backend.dart';
import 'result.dart';
import 'shipped_files.dart';
import 'swift_helper.dart';
import 'bounded_process.dart';

/// One line of text found on a screenshot, with its box in image pixels.
typedef OcrLine = ({String text, double x, double y, double w, double h});

/// The OCR helper's Swift source relative to glint's package root.
const String kOcrSource = 'native/ios_ocr/ocr.swift';

/// Raised when the helper cannot be built or run.
class OcrError implements Exception {
  OcrError(this.message, [this.detail]);
  final String message;
  final String? detail;
  @override
  String toString() => 'OcrError: $message${detail == null ? '' : ' ($detail)'}';
}

/// Vision is still compiling its model; the warm-up keeps running and a later read succeeds.
class OcrPreparing extends BackendFailure {
  OcrPreparing()
      : super(
          GlintErrorKind.toolTimeout,
          'macOS is still compiling its text recognition model, which happens once after install and takes a minute or more',
          nextSteps: const ['retry in $_retryInSec s; the preparation keeps running meanwhile'],
          data: const {'phase': 'ocrWarmUp', 'retryInSec': _retryInSec},
        );
}

const int _retryInSec = 30;

/// Long enough for most first compiles, short enough to answer inside the 60 s call ceiling.
const Duration _patience = Duration(seconds: 35);

Future<Object?>? _warming;

/// Builds the helper and lets Vision compile its model, once per process and outside any tool call so no ceiling kills it; completes with the failure, or null.
Future<Object?> warmUpOcr() => _warming ?? (_warming = Zone.root.run<Future<Object?>>(_warmUp));

Future<Object?> _warmUp() async {
  try {
    final r = await runBounded(await _helper(), ['--warm'],
        timeout: const Duration(minutes: 10), phase: 'preparing text recognition');
    if (r.exitCode == 0) return null;
    _warming = null;
    return OcrError('the OCR helper failed', '${r.stderr}'.trim());
  } on Object catch (e) {
    _warming = null;
    return e;
  }
}

/// Text on [image] read with macOS Vision, through a small helper compiled from [kOcrSource] on first use and cached by source hash; throws [OcrPreparing] when the first compile outlasts [patience].
Future<List<OcrLine>> readText(String image,
    {Duration patience = _patience, Duration limit = const Duration(seconds: 30)}) async {
  final failure = await CallProgress.during(
    'preparing text recognition (the first run on this Mac takes a minute or more)',
    () => warmUpOcr().timeout(patience, onTimeout: OcrPreparing.new),
    key: 'ocr',
  );
  if (failure != null) throw failure;
  final r = await runBounded(await _helper(), [image], timeout: limit, phase: 'OCR of the screenshot');
  if (r.exitCode != 0) throw OcrError('the OCR helper failed', '${r.stderr}'.trim());
  return [
    for (final m in (jsonDecode('${r.stdout}') as List).cast<Map<String, Object?>>())
      (
        text: m['text']! as String,
        x: (m['x']! as num).toDouble(),
        y: (m['y']! as num).toDouble(),
        w: (m['w']! as num).toDouble(),
        h: (m['h']! as num).toDouble(),
      ),
  ];
}

Future<String> _helper() async {
  final source = _locateSource();
  if (source == null) {
    throw OcrError('the OCR helper source is not part of this glint install', 'looked for $kOcrSource');
  }
  try {
    return await swiftHelper(source, 'glint-ocr', phase: 'building the OCR helper');
  } on SwiftHelperError catch (e) {
    throw OcrError(e.message, e.detail);
  }
}

String? _locateSource() => shippedPath(kOcrSource);
