import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';

/// Report this page only. Two searches may overlap or use different filters.
String? notesCoverage(ParsedToolStep step, L10n l) {
  if (step.name != 'notes_search') return null;
  if (step.status == 'failed') return l.notesCoverageFailed;
  if (step.status != 'success' || step.output == null) return null;
  final Object? envelope;
  try {
    envelope = jsonDecode(step.output!);
  } on FormatException {
    return null;
  }
  if (envelope is! Map ||
      envelope['name'] != step.name ||
      envelope['status'] != 'ok') {
    return null;
  }
  final data = envelope['data'];
  if (data is! Map) return null;
  final denied = data['thoughtsDenied'] == true;
  final offset = data['offset'],
      count = data['returned'],
      total = data['total'];
  final rows = data['results'];
  if (offset is! int ||
      count is! int ||
      total is! int ||
      offset < 0 ||
      count < 0 ||
      total < 0 ||
      rows is! List ||
      count != rows.length ||
      (count > 0 && offset + count > total)) {
    // Older clients lack page counts. Declined threads have no visible rows.
    return denied ? l.notesCoverageDenied : null;
  }
  final end = offset + count;
  final range = count == 1 ? '$end' : '${offset + 1}–$end';
  return [
    if (denied) l.notesCoverageDenied,
    if (total == 0)
      l.notesCoverageEmpty
    else if (count == 0)
      l.notesCoverageEnd
    else
      l.notesCoverageRange(range, total),
    if (end < total && data['nextOffset'] == end && count > 0)
      if (data['reason'] == 'response_budget')
        l.notesCoverageBudget(end + 1)
      else if (data['reason'] == 'page_limit')
        l.notesCoveragePage(end + 1),
    if (rows.any((row) => row is Map && row['clipped'] == true))
      l.notesCoverageClipped,
  ].join(' ');
}
