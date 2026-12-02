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

/// Checks a resumed publish whose release merge is done, but whose upload
/// and tag are still open, for commits the feature branch gained after the
/// merge — a fix for a failed upload, say.
///
/// The upload runs from the feature branch and the tag lands on the default
/// branch. Without this check such a commit would ship to the registry but
/// reach neither the default branch nor the tag.
///
/// The feature-branch head the merge carried is kept in the git ref
/// [mergedHeadRef] — the run state belongs to gg_one_core and has no field
/// for it, and a ref keeps the commit alive without touching the worktree.
class ReleaseMergeGuard {
  /// Constructor.
  ReleaseMergeGuard({
    required this.ggLog,
    this._processWrapper = const GgProcessWrapper(),
    this._gitRetry = const GitRetry(),
  });

  // ...........................................................................
  /// Remembers HEAD as the state of [featureBranch] the release merge
  /// carried. Bookkeeping only: a failure is reported, not thrown — the check
  /// then compares with the local default branch instead.
  Future<void> recordMergedHead({
    required Directory directory,
    required String featureBranch,
  }) async {
    final result = await _git(directory, [
      'update-ref',
      mergedHeadRef(featureBranch),
      'HEAD',
    ]);
    if (result.exitCode != 0) {
      ggLog(
        cWarn(
          'Could not remember the merged state of $featureBranch: '
          '${'${result.stderr}'.trim()}',
        ),
      );
    }
  }

  // ...........................................................................
  /// Forgets what [recordMergedHead] remembered, once the publish is through.
  Future<void> forgetMergedHead({
    required Directory directory,
    required String featureBranch,
  }) async {
    // A ref that is already gone is fine.
    await _git(directory, ['update-ref', '-d', mergedHeadRef(featureBranch)]);
  }

  // ...........................................................................
  /// Returns whether HEAD carries content the release merge lacks, and then
  /// prepares the merge to run again. Throws when it cannot run again: a
  /// registry in [uploadedTo] has the release, or origin moved on.
  Future<bool> needsRemerge({
    required Directory directory,
    required String defaultBranch,
    required String featureBranch,
    required String continueCommand,
    Future<void> Function()? pushLocalMerge,
    List<String> uploadedTo = const [],
    String? version,
  }) async {
    try {
      // Older gg kept no head; the merge flows leave main on the merge.
      final mergedHead = await _mergedHead(directory, featureBranch);
      final base = mergedHead ?? 'refs/heads/$defaultBranch';
      if ((await _releaseChanges(directory, base)).isEmpty) {
        return false;
      }

      if (uploadedTo.isNotEmpty) {
        final reset = mergedHead == null
            ? 'revert them'
            : 'keep them on a branch of their own, then reset with '
                  '"git reset --hard $mergedHead"';
        throw Exception(
          cError(
            '${uploadedTo.join(' and ')} already '
            '${uploadedTo.length == 1 ? 'has' : 'have'} version $version '
            'without the commits added after the release merge of '
            '$featureBranch. Take those commits back ($reset), run '
            '"$continueCommand", and publish them with the next version.',
          ),
        );
      }

      final remote = 'origin/$defaultBranch';
      await _network(directory, ['fetch', 'origin', defaultBranch]);
      final local = 'refs/heads/$defaultBranch';
      if (pushLocalMerge != null &&
          !await _isAncestor(directory, local, remote)) {
        await _push(
          pushLocalMerge,
          defaultBranch,
          featureBranch,
          continueCommand,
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

  /// How many first-parent commits are searched for the merged state.
  static const int searchDepth = 200;

  /// The ref that remembers the merged state of [featureBranch].
  static String mergedHeadRef(String featureBranch) =>
      'refs/gg/merged-head/$featureBranch';

  /// Example instance for tests.
  factory ReleaseMergeGuard.example() => ReleaseMergeGuard(ggLog: print);

  // ######################
  // Private
  // ######################

  final GgProcessWrapper _processWrapper;
  final GitRetry _gitRetry;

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
  Future<void> _push(
    Future<void> Function() push,
    String defaultBranch,
    String featureBranch,
    String continueCommand,
  ) async {
    try {
      await push();
    } catch (e) {
      throw Exception(
        cError(
          'The release merge on $defaultBranch could not be pushed. If '
          'origin/$defaultBranch got other commits meanwhile, put the merge '
          'on top of them with "git rebase origin/$defaultBranch '
          '$defaultBranch" and "git checkout $featureBranch", then run '
          '"$continueCommand".\n${rmConsoleColors('$e')}',
        ),
      );
    }
  }

  // ...........................................................................
  Future<String?> _mergedHead(Directory directory, String featureBranch) async {
    final result = await _git(directory, [
      'rev-parse',
      '--verify',
      '--quiet',
      mergedHeadRef(featureBranch),
    ]);
    return result.exitCode == 0 ? result.stdout.toString().trim() : null;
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
      '$searchDepth',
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
