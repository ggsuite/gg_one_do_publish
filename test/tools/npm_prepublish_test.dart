// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:convert';
import 'dart:io';

import 'package:gg_args/gg_args.dart';
import 'package:gg_one_commit/gg_one_commit.dart';
import 'package:gg_one_core/gg_one_core.dart';
import 'package:gg_one_do_publish/src/tools/npm_prepublish.dart';
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late MockCanCommit canCommit;
  late MockDirCommand<void> tests;
  late MockBuild build;
  late NpmPrepublish prepublish;
  final steps = <String>[];
  final messages = <String>[];
  void ggLog(String m) => messages.add(rmControls(m));

  setUpAll(() {
    registerFallbackValue(Directory(''));
  });

  setUp(() {
    steps.clear();
    messages.clear();
    tmp = Directory.systemTemp.createTempSync('npm_prepublish_test_');
    canCommit = MockCanCommit();
    tests = MockDirCommand<void>();
    build = MockBuild();
    prepublish = NpmPrepublish(
      ggLog: ggLog,
      canCommit: canCommit,
      tests: tests,
      build: build,
    );

    when(
      () => tests.exec(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async => steps.add('tests'));
    when(
      () => build.runBuildScript(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async => steps.add('build'));
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  // ...........................................................................
  /// A package whose publish only builds, and whose build tests first unless
  /// [prebuild] is false. [lockFile] picks the package manager.
  void writePackage({
    bool prebuild = true,
    String lockFile = 'pnpm-lock.yaml',
    Map<String, String> more = const {},
  }) {
    File(join(tmp.path, 'package.json')).writeAsStringSync(
      jsonEncode({
        'name': 'x',
        'version': '1.0.0',
        'scripts': {
          'test': 'vitest run',
          'build': 'vite build',
          if (prebuild) 'prebuild': 'pnpm test',
          'prepublishOnly': 'pnpm build',
          ...more,
        },
      }),
    );
    File(join(tmp.path, lockFile)).writeAsStringSync('');
  }

  void checksPassed(bool passed) => when(
    () => canCommit.passedForCurrentState(
      directory: any(named: 'directory'),
      ggLog: any(named: 'ggLog'),
    ),
  ).thenAnswer((_) async => passed);

  group('NpmPrepublish', () {
    test('uses the real checks when none are given', () {
      expect(NpmPrepublish(ggLog: ggLog), isNotNull);
    });

    group('appliesTo', () {
      test('is true for scripts that only build and test', () {
        writePackage();
        expect(prepublish.appliesTo(tmp), isTrue);
      });

      test('is false when the scripts do more', () {
        writePackage(more: {'prepack': 'node x.js'});
        expect(prepublish.appliesTo(tmp), isFalse);
      });

      test('is false for npm and yarn, which cannot leave the prebuild out '
          'alone', () {
        writePackage(lockFile: 'package-lock.json');
        expect(prepublish.appliesTo(tmp), isFalse);
        writePackage(lockFile: 'yarn.lock');
        expect(prepublish.appliesTo(tmp), isFalse);
      });
    });

    group('testsPassed', () {
      test('asks the checks for the current state', () async {
        checksPassed(true);
        expect(
          await prepublish.testsPassed(directory: tmp, ggLog: ggLog),
          isTrue,
        );
        checksPassed(false);
        expect(
          await prepublish.testsPassed(directory: tmp, ggLog: ggLog),
          isFalse,
        );
      });
    });

    group('run', () {
      test('builds without testing again when the checks passed', () async {
        writePackage();
        checksPassed(true);

        await prepublish.run(directory: tmp, ggLog: ggLog);

        expect(steps, ['build']);
        expect(messages, ['✓ The tests passed for this state already']);
      });

      test('builds without asking the checks when the tests passed before '
          'the version bump', () async {
        writePackage();

        await prepublish.run(
          directory: tmp,
          ggLog: ggLog,
          testsPassedBefore: true,
        );

        expect(steps, ['build']);
        expect(messages, [
          '✓ The tests passed for the released content already',
        ]);
        verifyNever(
          () => canCommit.passedForCurrentState(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        );
      });

      test('tests, then builds, when the checks did not pass', () async {
        writePackage();
        checksPassed(false);

        await prepublish.run(directory: tmp, ggLog: ggLog);

        expect(steps, ['tests', 'build']);
      });

      test('only builds when the build has no prebuild to replace', () async {
        writePackage(prebuild: false);

        await prepublish.run(directory: tmp, ggLog: ggLog);

        expect(steps, ['build']);
        verifyNever(
          () => canCommit.passedForCurrentState(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        );
      });

      test('logs through the logger of the run', () async {
        writePackage();
        checksPassed(true);
        final runMessages = <String>[];

        await prepublish.run(directory: tmp, ggLog: runMessages.add);

        expect(messages, isEmpty);
        expect(runMessages, hasLength(1));
      });

      test('stops before the build when the tests fail', () async {
        writePackage();
        checksPassed(false);
        when(
          () => tests.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenThrow(Exception('Tests failed'));

        await expectLater(
          prepublish.run(directory: tmp, ggLog: ggLog),
          throwsA(isA<Exception>()),
        );
        expect(steps, isEmpty);
      });
    });
  });
}
