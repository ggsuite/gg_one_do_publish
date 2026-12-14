// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:io';

import 'package:gg_args/gg_args.dart';
import 'package:gg_console_colors/gg_console_colors.dart';
import 'package:gg_lang/gg_lang.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_one_commit/gg_one_commit.dart';
import 'package:gg_one_core/gg_one_core.dart';
import 'package:mocktail/mocktail.dart' as mocktail;

/// Runs what an npm upload would run in the package's publish scripts — the
/// build, and the tests its `prebuild` runs — before the upload, so the
/// upload can pass `--ignore-scripts`.
///
/// Inside the upload the scripts run while the publish holds the terminal,
/// one package after the other, and the tests run again although the checks
/// passed for this very state. Here they run beforehand, side by side with
/// other packages, and the tests only where the checks have not passed for
/// the state that is uploaded.
class NpmPrepublish {
  /// Constructor. [canCommit] answers whether the checks passed for the
  /// current state, [tests] and [build] are the checks that run the tests
  /// and the build — by default all of one [Checks].
  NpmPrepublish({
    required GgLog ggLog,
    CanCommit? canCommit,
    DirCommand<void>? tests,
    Build? build,
    RepoLock? repoLock,
  }) : this._(Checks(ggLog: ggLog), ggLog, canCommit, tests, build, repoLock);

  NpmPrepublish._(
    Checks checks,
    GgLog ggLog,
    CanCommit? canCommit,
    DirCommand<void>? tests,
    Build? build,
    RepoLock? repoLock,
  ) : _canCommit = canCommit ?? CanCommit(ggLog: ggLog, checks: checks),
      _tests = tests ?? checks.tests,
      _build = build ?? checks.build,
      _repoLock = repoLock ?? RepoLock();

  // ...........................................................................
  /// Whether [run] can stand in for the publish scripts of the package in
  /// [directory]: they only build and test (see
  /// [publishLifecycleOnlyTestsAndBuilds]), and its package manager can run
  /// `build` without its `prebuild`.
  bool appliesTo(Directory directory) =>
      publishLifecycleOnlyTestsAndBuilds(directory) &&
      detectTypeScriptPackageManager(directory)
              .runCommandWithoutHooks('build') !=
          null;

  // ...........................................................................
  /// Whether the checks — the tests among them — passed for the current
  /// state of [directory].
  ///
  /// A publish asks this before it bumps the version: the bump changes the
  /// state, so asked after it, the answer would be no for content the tests
  /// passed for.
  Future<bool> testsPassed({
    required Directory directory,
    required GgLog ggLog,
  }) => _canCommit.passedForCurrentState(directory: directory, ggLog: ggLog);

  // ...........................................................................
  /// Builds the package in [directory] without the build's `prebuild`, after
  /// running the tests that `prebuild` would run — unless they passed
  /// already: [testsPassedBefore] says they did for the content before the
  /// version bump, else the checks must have passed for the current state.
  /// Call it only where [appliesTo] is true.
  ///
  /// Like the checks, it works in the repository only while no other gg run
  /// does: both write the build output.
  Future<void> run({
    required Directory directory,
    required GgLog ggLog,
    bool testsPassedBefore = false,
  }) => _repoLock.use(
    directory: directory,
    ggLog: ggLog,
    body: (_) async {
      if (hasNpmScript(directory, buildPreScript)) {
        if (testsPassedBefore) {
          ggLog(cDetail('✓ The tests passed for the released content already'));
        } else if (await testsPassed(directory: directory, ggLog: ggLog)) {
          ggLog(cDetail('✓ The tests passed for this state already'));
        } else {
          await _tests.exec(directory: directory, ggLog: ggLog);
        }
      }
      await _build.runBuildScript(directory: directory, ggLog: ggLog);
    },
  );

  // ######################
  // Private
  // ######################

  final CanCommit _canCommit;
  final DirCommand<void> _tests;
  final Build _build;
  final RepoLock _repoLock;
}

// .............................................................................
/// Mock for [NpmPrepublish].
class MockNpmPrepublish extends mocktail.Mock implements NpmPrepublish {}
