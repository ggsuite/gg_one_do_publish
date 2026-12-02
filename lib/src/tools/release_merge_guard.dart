// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:io';

import 'package:gg_console_colors/gg_console_colors.dart';
import 'package:gg_git/gg_git.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_one_core/gg_one_core.dart';
import 'package:gg_one_merge/gg_one_merge.dart';
import 'package:gg_process/gg_process.dart';
import 'package:mocktail/mocktail.dart' as mocktail;

/// Finds commits a feature branch gained after its release merge, so a
/// resumed publish merges them too instead of uploading them past the
/// default branch and the tag.
class ReleaseMergeGuard {
  /// Constructor.
  ReleaseMergeGuard({
    required this.ggLog,
    this._processWrapper = const GgProcessWrapper(),
    this._gitRetry = const GitRetry(),
  });

  // ...........................................................................
  /// Whether HEAD changed since [mergedHead] (else the local default branch)
  /// and the merge has to run again, which is prepared then. Throws when it
  /// cannot: a registry in [uploadedTo] has the release, or origin moved on.
  Future<bool> needsRemerge({
    required Directory directory,
    required String defaultBranch,
    required String featureBranch,
    required String continueCommand,
    required String? mergedHead,
    bool pushLocalMerge = false,
    List<String> uploadedTo = const [],
    Future<String> Function()? releasedVersion,
  }) async {
    try {
      // Older gg kept no head; the merge flows leave main on the merge.
      final base = mergedHead ?? 'refs/heads/$defaultBranch';
      if ((await _releaseChanges(directory, base)).isEmpty) {
        return false;
      }

      if (uploadedTo.isNotEmpty) {
        final reset = mergedHead == null
            ? 'revert them'
            : 'keep them on a branch of their own, then reset with '
                  '"git reset --hard $mergedHead"';
        final version = await releasedVersion?.call();
        throw Exception(
          cError(
            '${uploadedTo.join(' and ')} already '
            '${uploadedTo.length == 1 ? 'has' : 'have'} '
            '${version == null ? 'the release' : 'version $version'} '
            'without the commits added after the release merge of '
            '$featureBranch. Take those commits back ($reset), run '
            '"$continueCommand", and publish them with the next version.',
          ),
        );
      }

      final remote = 'origin/$defaultBranch';
      await _network(directory, ['fetch', 'origin', defaultBranch]);
      if (pushLocalMerge &&
          !await _isAncestor(directory, 'refs/heads/$defaultBranch', remote)) {
        await _pushLocalMerge(
          directory: directory,
          defaultBranch: defaultBranch,
          featureBranch: featureBranch,
          continueCommand: continueCommand,
        );
      }

      // A squash merge leaves the feature branch behind the default branch.
      if (!await _isAncestor(directory, remote, 'HEAD')) {
        if (!await _historyHoldsTreeOf(directory, remote)) {
          throw Exception(
            cError(
              '$defaultBranch changed after the release merge of '
              '$featureBranch. Merge $remote into $featureBranch (expect '
              'conflicts in the version and CHANGELOG.md; the commits of '
              'others then become part of this release), commit it with '
              '"gg do commit", then run "$continueCommand".',
            ),
          );
        }
        await _recordMerge(directory, remote, defaultBranch);
      }

      ggLog(
        cWarn(
          '$featureBranch has commits that are not on $defaultBranch yet. '
          'They are merged into $defaultBranch before the release goes on.',
        ),
      );
      return true;
    } on _GitFailure catch (e) {
      throw Exception(
        cError('${e.message}\nFix the cause, then run "$continueCommand".'),
      );
    }
  }

  /// Receives the notice that the merge runs again.
  final GgLog ggLog;

  /// Example instance for tests.
  factory ReleaseMergeGuard.example() => ReleaseMergeGuard(ggLog: print);

  // ######################
  // Private
  // ######################

  final GgProcessWrapper _processWrapper;
  final GitRetry _gitRetry;

  /// How many first-parent commits are searched for the merged state.
  static const int _searchDepth = 200;

  // ...........................................................................
  Future<ProcessResult> _git(Directory directory, List<String> args) =>
      _processWrapper.run('git', args, workingDirectory: directory.path);

  // ...........................................................................
  /// Runs git and returns its trimmed stdout; throws a [_GitFailure].
  Future<String> _gitOrThrow(Directory directory, List<String> args) async {
    final result = await _git(directory, args);
    _throwOnError(result, args);
    return result.stdout.toString().trim();
  }

  // ...........................................................................
  void _throwOnError(ProcessResult result, List<String> args) {
    if (result.exitCode != 0) {
      throw _GitFailure(
        'git ${args.join(' ')} failed: ${'${result.stderr}'.trim()}',
      );
    }
  }

  // ...........................................................................
  /// Runs a git command that talks to origin, retrying transient failures.
  Future<void> _network(Directory directory, List<String> args) async {
    final result = await _gitRetry.run(
      () => _git(directory, args),
      ggLog: ggLog,
      description: 'git ${args.join(' ')}',
    );
    _throwOnError(result, args);
  }

  // ...........................................................................
  /// Pushes the local merge, explaining what to do when origin refuses it.
  Future<void> _pushLocalMerge({
    required Directory directory,
    required String defaultBranch,
    required String featureBranch,
    required String continueCommand,
  }) async {
    try {
      await _network(directory, ['push', 'origin', defaultBranch]);
    } on _GitFailure catch (e) {
      throw Exception(
        cError(
          'The release merge on $defaultBranch could not be pushed. If '
          'origin/$defaultBranch got other commits meanwhile, put the merge '
          'on top of them with "git rebase origin/$defaultBranch '
          '$defaultBranch" and "git checkout $featureBranch", then run '
          '"$continueCommand".\n${e.message}',
        ),
      );
    }
  }

  // ...........................................................................
  /// The files HEAD changed since [base]. gg's bookkeeping in `.gg/` and lock
  /// files are no release content — the merge flow ignores them as well.
  Future<List<String>> _releaseChanges(Directory directory, String base) async {
    final files = await _gitOrThrow(directory, [
      'diff',
      '--name-only',
      base,
      'HEAD',
    ]);
    return files
        .split('\n')
        .map((f) => f.trim())
        .where((f) => f.isNotEmpty && !f.startsWith('.gg/') && !isLockFile(f))
        .toList();
  }

  // ...........................................................................
  Future<bool> _isAncestor(
    Directory directory,
    String ancestor,
    String descendant,
  ) async {
    final args = ['merge-base', '--is-ancestor', ancestor, descendant];
    final result = await _git(directory, args);
    if (result.exitCode == 1) {
      return false;
    }
    _throwOnError(result, args);
    return true;
  }

  // ...........................................................................
  /// Whether a recent first-parent commit of HEAD has exactly the tree of
  /// [ref] — then [ref] holds nothing the feature branch did not have.
  Future<bool> _historyHoldsTreeOf(Directory directory, String ref) async {
    final tree = await _gitOrThrow(directory, ['rev-parse', '$ref^{tree}']);
    final trees = await _gitOrThrow(directory, [
      'log',
      '--first-parent',
      '-n',
      '$_searchDepth',
      '--format=%T',
      'HEAD',
    ]);
    return trees.split('\n').map((t) => t.trim()).contains(tree);
  }

  // ...........................................................................
  /// Records [ref] as merged into HEAD without changing the tree — plumbing,
  /// so no merge setting, hook or index gets in the way. The recorded states
  /// stay valid and the next pull request shows the new commits only.
  Future<void> _recordMerge(
    Directory directory,
    String ref,
    String defaultBranch,
  ) async {
    final head = await _gitOrThrow(directory, ['rev-parse', 'HEAD']);
    final merge = await _gitOrThrow(directory, [
      'commit-tree',
      'HEAD^{tree}',
      '-p',
      'HEAD',
      '-p',
      ref,
      '-m',
      '${ggCommitPrefix}Record the release merge of $defaultBranch',
    ]);
    await _gitOrThrow(directory, ['update-ref', 'HEAD', merge, head]);
  }
}

// .............................................................................
/// A git command that failed; [message] names it and its error.
class _GitFailure implements Exception {
  _GitFailure(this.message);

  final String message;
}

/// Mock for [ReleaseMergeGuard].
class MockReleaseMergeGuard extends mocktail.Mock
    implements ReleaseMergeGuard {}
