// Local-only paired evaluation. See README.md for the runner contract.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

typedef Row = Map<String, dynamic>;

const skills = [
  'inspection',
  'structure',
  'terms',
  'argument',
  'comprehension',
  'critique',
  'literary',
  'syntopical',
];
const distribution = {
  'normal': 8,
  'skip': 4,
  'missing': 3,
  'failure': 2,
  'correction': 3
};

List<Row> readRows(File file) =>
    [for (final line in file.readAsLinesSync()) jsonDecode(line) as Row];

void _write(File file, List<Row> rows) {
  file.createSync(exclusive: true);
  file.writeAsStringSync('${rows.map(jsonEncode).join('\n')}\n');
}

void _require(bool ok, String message) {
  if (!ok) throw FormatException(message);
}

bool _text(Object? value) => value is String && value.trim().isNotEmpty;

Row _input(Row row) => {
      'evidence': row['evidence'],
      if (row.containsKey('previous')) 'previous': row['previous'],
      if (row.containsKey('failure')) 'failure': row['failure'],
      'question': row['question']
    };

String _hash(Object data) =>
    sha256.convert(utf8.encode(jsonEncode(data))).toString();

Map<String, Row> loadCases() {
  final cases = <String, Row>{};
  for (final skill in skills) {
    final rows = readRows(File('test/fixtures/skills/$skill.jsonl'));
    _require(rows.length == 20, 'Expected 20 cases for $skill');
    for (final row in rows) {
      final id = _hash(_input(row));
      _require(!cases.containsKey(id), 'Duplicate case ${row['id']}');
      cases[id] = row;
    }
  }
  return cases;
}

void prepare(Directory dir) {
  final runs = <Row>[];
  for (final entry in loadCases().entries) {
    for (final enabled in [true, false]) {
      runs.add({
        'id': entry.key,
        'enabled': enabled,
        ..._input(entry.value),
        'model': null,
        'settings': null,
        'calls': null,
        'answer': null,
      });
    }
  }
  runs.shuffle(Random.secure());
  dir.createSync(recursive: true);
  _write(File('${dir.path}/runs.jsonl'), runs);
}

const dimensions = ['evidence', 'task', 'usefulness', 'restraint'];

void blind(Directory dir) {
  final cases = loadCases();
  final runs = readRows(File('${dir.path}/runs.jsonl'));
  final results = <(String, bool), Row>{};
  String? model;
  String? settings;
  for (final run in runs) {
    final id = run['id'];
    final enabled = run['enabled'];
    final calls = run['calls'];
    _require(id is String && cases.containsKey(id) && _hash(_input(run)) == id,
        'Unknown or modified input $id');
    _require(enabled is bool && !results.containsKey((id, enabled)),
        'Invalid or duplicate arm $id / $enabled');
    _require(_text(run['answer']) && calls is List && calls.every(_text),
        'Expected answer and recorded skill calls for $id');
    _require(_text(run['model']) && _text(run['settings']),
        'Missing model or settings for $id');
    model ??= run['model'];
    settings ??= run['settings'];
    _require(model == run['model'] && settings == run['settings'],
        'Model or settings changed at $id');
    results[(id, enabled)] = run;
  }
  _require(results.length == cases.length * 2, 'Incomplete paired run');
  final random = Random.secure();
  final review = <Row>[];
  final keys = <Row>[];
  for (final entry in cases.entries) {
    final id = entry.key;
    final row = entry.value;
    final first = random.nextBool();
    final pair = {
      'id': id,
      ..._input(row),
      'criteria': row['criteria'],
      'A': results[(id, first)]!['answer'],
      'B': results[(id, !first)]!['answer'],
    };
    review.add({
      ...pair,
      for (final side in ['A', 'B'])
        'score$side': {for (final dim in dimensions) dim: null},
      'winner': null,
      'reason': null,
    });
    final on = results[(id, true)]!['calls'] as List;
    final off = results[(id, false)]!['calls'] as List;
    final expected = row['expected'];
    keys.add({
      'id': id,
      'hash': _hash(pair),
      'case': row['id'],
      'type': row['type'],
      'enabled': first ? 'A' : 'B',
      'routeOk': expected == null
          ? on.isEmpty
          : on.length == 1 && on.single == expected,
      'disabledOk': off.isEmpty,
      'onCalls': on,
      'offCalls': off,
    });
  }
  review.shuffle(random);
  _write(File('${dir.path}/key.jsonl'), keys);
  _write(File('${dir.path}/review.jsonl'), review);
}

Map<String, dynamic> score(Directory dir) {
  final keys = {
    for (final row in readRows(File('${dir.path}/key.jsonl'))) row['id']: row
  };
  final cases = loadCases();
  _require(keys.length == cases.length && cases.keys.every(keys.containsKey),
      'Incomplete or outdated key');
  final totals = <String, Map<String, int>>{};
  final misses = <String>[];
  for (final row in readRows(File('${dir.path}/review.jsonl'))) {
    final id = row['id'];
    final key = keys.remove(id);
    _require(key != null, 'Duplicate or unknown review $id');
    final pair = {
      'id': id,
      ..._input(row),
      'criteria': row['criteria'],
      'A': row['A'],
      'B': row['B']
    };
    _require(_hash(pair) == key!['hash'], 'Modified review material for $id');
    final winner = row['winner'];
    _require(['A', 'B', 'tie'].contains(winner) && _text(row['reason']),
        'Missing decision or reason for $id');
    final on = key['enabled'];
    final result = winner == 'tie'
        ? 'tie'
        : winner == on
            ? 'win'
            : 'loss';
    final rowTotals = <String, int>{
      'count': 1,
      result: 1,
      'routeCorrect': key['routeOk'] ? 1 : 0,
      'disabledCalls': key['disabledOk'] ? 0 : 1,
    };
    if (!key['routeOk'] || !key['disabledOk']) misses.add(key['case']);
    for (final side in ['A', 'B']) {
      final scores = row['score$side'];
      for (final dim in dimensions) {
        final value = scores is Map ? scores[dim] : null;
        _require(value is int && value >= 0 && value <= 2,
            'Invalid $side score for $dim at $id');
        rowTotals['${side == on ? 'on' : 'off'}.$dim'] = value;
      }
    }
    for (final group in ['all', key['case'].split('-').first, key['type']]) {
      final total =
          totals.putIfAbsent(group, () => {'win': 0, 'loss': 0, 'tie': 0});
      rowTotals.forEach((metric, value) {
        total[metric] = (total[metric] ?? 0) + value;
      });
    }
  }
  _require(keys.isEmpty, 'Missing reviews');
  return {'totals': totals, 'routingFailures': misses};
}

void main(List<String> args) {
  if (args.length != 2 || !['prepare', 'blind', 'score'].contains(args.first)) {
    stderr.writeln(
        'dart test/fixtures/skills/blind.dart prepare|blind|score DIRECTORY');
    exitCode = 64;
    return;
  }
  final dir = Directory(args.last);
  switch (args.first) {
    case 'prepare':
      prepare(dir);
    case 'blind':
      blind(dir);
    case 'score':
      stdout.writeln(const JsonEncoder.withIndent('  ').convert(score(dir)));
  }
}
