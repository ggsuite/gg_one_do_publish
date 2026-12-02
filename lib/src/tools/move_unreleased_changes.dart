// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'package:gg_changelog/gg_changelog.dart';
import 'package:pub_semver/pub_semver.dart';

/// Moves the entries of the »## Unreleased« section of [changelog] into the
/// existing section of [version] and drops »## Unreleased«.
///
/// Used when commits added after a release merge are merged into that very
/// release: their entries describe it, not the next one. Entries under the
/// same »###« heading are joined, new headings are appended, entries the
/// version already lists are not repeated. A changelog without unreleased
/// entries or without a section for [version] is returned unchanged.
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

  final moved = _groups(lines.sublist(unreleased.start + 1, unreleased.end));
  if (moved.values.every((entries) => entries.isEmpty)) {
    return changelog;
  }

  final groups = _groups(lines.sublist(target.start + 1, target.end));
  moved.forEach((heading, entries) {
    final existing = groups.putIfAbsent(heading, () => []);
    existing.addAll(entries.where((e) => !existing.contains(e)));
  });

  final section = <String>[lines[target.start], ''];
  final ordered = [
    ...groups.entries.where((g) => g.key.isEmpty),
    ...groups.entries.where((g) => g.key.isNotEmpty),
  ];
  for (final group in ordered.where((g) => g.value.isNotEmpty)) {
    if (group.key.isNotEmpty) {
      section.addAll([group.key, '']);
    }
    section.addAll([...group.value, '']);
  }

  final result = <String>[
    for (var i = 0; i < lines.length; i++)
      if (i == target.start)
        ...section
      else if (!_contains(unreleased, i) && !_contains(target, i))
        lines[i],
  ];
  return prettyCiderChangelog(result.join('\n'));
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
/// The entries of a section body by their »###« heading; entries above the
/// first heading are kept under the empty heading.
Map<String, List<String>> _groups(List<String> body) {
  final groups = <String, List<String>>{'': []};
  var heading = '';
  for (final line in body) {
    final trimmed = line.trim();
    if (trimmed.startsWith('### ')) {
      heading = trimmed;
      groups.putIfAbsent(heading, () => []);
    } else if (trimmed.isNotEmpty) {
      groups[heading]!.add(trimmed);
    }
  }
  return groups;
}
