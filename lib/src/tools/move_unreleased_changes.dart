// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'package:gg_changelog/gg_changelog.dart';
import 'package:pub_semver/pub_semver.dart';

/// Moves the entries of »## Unreleased« — with their sub-items, joined by
/// »###« heading, without repeats — into the section of [version] and drops
/// »## Unreleased«. Without entries to move, [changelog] is returned as is.
String moveUnreleasedChanges(String changelog, {required Version version}) {
  final lines = changelog.split('\n');
  final unreleased = _section(lines, isUnreleasedChangelogHeadline);
  final target = _section(
    lines,
    (line) => versionInChangelogHeadline(line) == version,
  );
  if (unreleased == null || target == null) {
    return changelog;
  }

  final moved = _Body.parse(
    lines.sublist(unreleased.start + 1, unreleased.end),
  );
  if (moved.groups.values.every((entries) => entries.isEmpty)) {
    return changelog;
  }

  final body = _Body.parse(lines.sublist(target.start + 1, target.end));
  moved.groups.forEach((heading, entries) {
    final existing = body.groups.putIfAbsent(heading, () => []);
    for (final entry in entries) {
      if (!existing.any((e) => e.join('\n') == entry.join('\n'))) {
        existing.add(entry);
      }
    }
  });
  // The link of the dropped »## [Unreleased]« headline goes with it.
  final unreleasedLink = RegExp(r'^\[unreleased\]:', caseSensitive: false);
  for (final line in [...moved.lead, ...moved.trailer]) {
    if (!body.trailer.contains(line) && !unreleasedLink.hasMatch(line)) {
      body.trailer.add(line);
    }
  }

  final result = <String>[
    for (var i = 0; i < lines.length; i++)
      if (i == target.start) ...[
        lines[i],
        '',
        ...body.render(),
      ] else if (!_contains(unreleased, i) && !_contains(target, i))
        lines[i],
  ];
  return result.join('\n');
}

// .............................................................................
typedef _Section = ({int start, int end});

// .............................................................................
/// The lines of the first »## « section whose headline matches [isHeadline]:
/// from the headline up to the next »## « headline.
_Section? _section(List<String> lines, bool Function(String) isHeadline) {
  final start = lines.indexWhere(isHeadline);
  if (start < 0) {
    return null;
  }
  final next = lines.indexWhere((l) => l.startsWith('## '), start + 1);
  return (start: start, end: next < 0 ? lines.length : next);
}

// .............................................................................
bool _contains(_Section section, int i) =>
    i >= section.start && i < section.end;

// .............................................................................
/// The body of a changelog section: lines before the first entry ([lead]),
/// the entries by their »###« heading ([groups], the empty heading for
/// entries above the first one) and the lines after the entries ([trailer]).
class _Body {
  _Body._();

  /// Parses the lines of a section below its headline.
  factory _Body.parse(List<String> lines) {
    final body = _Body._();
    var heading = '';
    List<String>? entry;
    var blanks = 0;
    for (final raw in lines) {
      final line = raw.trimRight();
      final indented = line.startsWith(' ') || line.startsWith('\t');
      if (line.isEmpty) {
        blanks++;
        continue;
      }
      if (body.trailer.isNotEmpty) {
        body.trailer.add(line);
      } else if (line.startsWith('### ')) {
        heading = line;
        body.groups.putIfAbsent(heading, () => []);
        entry = null;
      } else if (line.startsWith('- ') || line.startsWith('* ')) {
        entry = [line];
        body.groups[heading]!.add(entry);
      } else if (entry != null && (indented || blanks == 0)) {
        // A sub-item or a wrapped line of the entry above.
        entry.addAll([for (var i = 0; i < blanks; i++) '', line]);
      } else if (entry == null && heading.isEmpty) {
        body.lead.add(line);
      } else {
        body.trailer.add(line);
      }
      blanks = 0;
    }
    return body;
  }

  final lead = <String>[];
  final groups = <String, List<List<String>>>{'': []};
  final trailer = <String>[];

  /// The body as lines, each part followed by an empty line. The entries
  /// without a heading come first: their group is created first.
  List<String> render() => [
    if (lead.isNotEmpty) ...[...lead, ''],
    for (final group in groups.entries.where((g) => g.value.isNotEmpty)) ...[
      if (group.key.isNotEmpty) ...[group.key, ''],
      ...group.value.expand((entry) => entry),
      '',
    ],
    if (trailer.isNotEmpty) ...[...trailer, ''],
  ];
}
