// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'package:gg_one_do_publish/gg_one_do_publish.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:test/test.dart';

void main() {
  final version = Version(1, 2, 4);

  group('moveUnreleasedChanges()', () {
    test('joins the unreleased entries into the version section', () {
      const changelog =
          '# Changelog\n'
          '\n'
          '## Unreleased\n'
          '\n'
          '### Added\n'
          '\n'
          '- Add the fix\n'
          '\n'
          '### Fixed\n'
          '\n'
          '- Fix the build\n'
          '- Release the feature\n'
          '\n'
          '## 1.2.4 - 2026-12-01\n'
          '\n'
          '### Added\n'
          '\n'
          '- Release the feature\n'
          '\n'
          '## 1.2.3 - 2026-11-01\n'
          '\n'
          '- First version\n';

      expect(
        moveUnreleasedChanges(changelog, version: version),
        '# Changelog\n'
        '\n'
        '## 1.2.4 - 2026-12-01\n'
        '\n'
        '### Added\n'
        '\n'
        '- Release the feature\n'
        '- Add the fix\n'
        '\n'
        '### Fixed\n'
        '\n'
        '- Fix the build\n'
        '- Release the feature\n'
        '\n'
        '## 1.2.3 - 2026-11-01\n'
        '\n'
        '- First version\n',
      );
    });

    test('keeps entries without a heading in front', () {
      const changelog =
          '# Changelog\n'
          '\n'
          '## Unreleased\n'
          '- Plain entry\n'
          '## 1.2.4 - 2026-12-01\n'
          '\n'
          '### Changed\n'
          '\n'
          '- Change it\n';

      expect(
        moveUnreleasedChanges(changelog, version: version),
        '# Changelog\n'
        '\n'
        '## 1.2.4 - 2026-12-01\n'
        '\n'
        '- Plain entry\n'
        '\n'
        '### Changed\n'
        '\n'
        '- Change it\n',
      );
    });

    test('moves an entry with its sub-items and wrapped lines', () {
      const changelog =
          '# Changelog\n'
          '\n'
          '## Unreleased\n'
          '\n'
          '### Fixed\n'
          '\n'
          '- Fix the upload\n'
          '  - retry on a timeout\n'
          '  wrapped detail\n'
          '\n'
          '  second paragraph\n'
          '- Fix the build\n'
          'lazily wrapped\n'
          '\n'
          '## 1.2.4 - 2026-12-01\n'
          '\n'
          '### Fixed\n'
          '\n'
          '- Fix the tests\n'
          '  wrapped detail\n';

      expect(
        moveUnreleasedChanges(changelog, version: version),
        '# Changelog\n'
        '\n'
        '## 1.2.4 - 2026-12-01\n'
        '\n'
        '### Fixed\n'
        '\n'
        '- Fix the tests\n'
        '  wrapped detail\n'
        '- Fix the upload\n'
        '  - retry on a timeout\n'
        '  wrapped detail\n'
        '\n'
        '  second paragraph\n'
        '- Fix the build\n'
        'lazily wrapped\n',
      );
    });

    test('does not repeat an entry the version already lists', () {
      const changelog =
          '## Unreleased\n'
          '\n'
          '- Fix it\n'
          '  - in detail\n'
          '- Fix it\n'
          '\n'
          '## 1.2.4 - 2026-12-01\n'
          '\n'
          '- Fix it\n'
          '  - in detail\n';

      expect(
        moveUnreleasedChanges(changelog, version: version),
        '## 1.2.4 - 2026-12-01\n'
        '\n'
        '- Fix it\n'
        '  - in detail\n'
        '- Fix it\n',
      );
    });

    test('keeps link references and text at the end of the section', () {
      const changelog =
          '# Changelog\n'
          '\n'
          '## [Unreleased]\n'
          '\n'
          'Notes before the entries.\n'
          '\n'
          '### Added\n'
          '\n'
          '- Add the fix\n'
          '\n'
          '[Unreleased]: https://example.com/compare/1.2.4...HEAD\n'
          '\n'
          '## [1.2.4] - 2026-12-01\n'
          '\n'
          '### Added\n'
          '\n'
          '- Add the feature\n'
          '\n'
          '[1.2.4]: https://example.com/releases/1.2.4\n'
          'More text.\n';

      expect(
        moveUnreleasedChanges(changelog, version: version),
        '# Changelog\n'
        '\n'
        '## [1.2.4] - 2026-12-01\n'
        '\n'
        '### Added\n'
        '\n'
        '- Add the feature\n'
        '- Add the fix\n'
        '\n'
        '[1.2.4]: https://example.com/releases/1.2.4\n'
        'More text.\n'
        'Notes before the entries.\n',
      );
    });

    group('returns the changelog unchanged', () {
      test('without an unreleased section', () {
        const changelog = '# Changelog\n\n## 1.2.4 - 2026-12-01\n\n- A\n';
        expect(moveUnreleasedChanges(changelog, version: version), changelog);
      });

      test('when the unreleased section has no entries', () {
        const changelog =
            '# Changelog\n\n## Unreleased\n\n### Added\n\n'
            '## 1.2.4 - 2026-12-01\n\n- A\n';
        expect(moveUnreleasedChanges(changelog, version: version), changelog);
      });

      test('without a section for the version', () {
        const changelog =
            '# Changelog\n\n## Unreleased\n\n- B\n\n'
            '## 1.2.3 - 2026-11-01\n\n- A\n';
        expect(moveUnreleasedChanges(changelog, version: version), changelog);
      });
    });
  });
}
