// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:convert';
import 'dart:io';

import 'package:gg_console_colors/gg_console_colors.dart';
import 'package:gg_git/gg_git.dart';
import 'package:gg_git/gg_git_test_helpers.dart';
import 'package:gg_one_do_publish/gg_one_do_publish.dart';
import 'package:gg_process/gg_process.dart';
import 'package:path/path.dart';
import 'package:test/test.dart';

void main() {
  late Directory d;
  late Directory dRemote;
  late ReleaseMergeGuard guard;
  final messages = <String>[];
  const continueCommand = 'gg do publish --continue';

  // ...........................................................................
  Future<String> git(List<String> args) async {
    final result = await Process.run('git', args, workingDirectory: d.path);
    if (result.exitCode != 0) {
      throw Exception('git ${args.join(' ')} failed: ${result.stderr}');
    }
    return (result.stdout as String).trim();
  }

  // ...........................................................................
  Future<void> commitFile(String name, String content) async {
    final file = File(join(d.path, name));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
    await git(['add', name]);
    await git(['commit', '-m', 'Change $name']);
  }

  // ...........................................................................
  // Squash-merges HEAD into main and moves the local main onto the merge,
  // like both merge flows do. [push] lets origin have it too.
  Future<String> squashMerge({bool push = true}) async {
    await git(['fetch', 'origin', 'main']);
    final squash = await git([
      'commit-tree',
      await git(['rev-parse', 'HEAD^{tree}']),
      '-p',
      'origin/main',
      '-m',
      'Release',
    ]);
    if (push) {
      await git(['push', 'origin', '$squash:refs/heads/main']);
    }
    await git(['update-ref', 'refs/heads/main', squash]);
    return squash;
  }

  // ...........................................................................
  // Pushes a commit somebody else added to main after the release merge.
  Future<void> addForeignCommitOnOrigin() async {
    await git(['fetch', 'origin', 'main']);
    await git(['checkout', '-b', 'foreign', 'origin/main']);
    await commitFile('foreign.txt', 'foreign');
    await git(['push', 'origin', 'foreign:main']);
    await git(['checkout', 'feat']);
  }

  // ...........................................................................
  Future<bool> needsRemerge({
    String defaultBranch = 'main',
    Future<void> Function()? pushLocalMerge,
    List<String> uploadedTo = const [],
  }) => guard.needsRemerge(
    directory: d,
    defaultBranch: defaultBranch,
    featureBranch: 'feat',
    continueCommand: continueCommand,
    pushLocalMerge: pushLocalMerge,
    uploadedTo: uploadedTo,
    version: '1.2.4',
  );

  // ...........................................................................
  Future<void> recordMergedHead() =>
      guard.recordMergedHead(directory: d, featureBranch: 'feat');

  // ...........................................................................
  Matcher throwsMessage(Matcher matcher) => throwsA(
    isA<Exception>().having(
      (e) => rmConsoleColors(e.toString()),
      'message',
      matcher,
    ),
  );

  setUp(() async {
    messages.clear();
    (d, dRemote) = await initCachedRepoPair(
      key: 'release_merge_guard',
      build: (local, remote) async {
        await initLocalGit(local);
        await initRemoteGit(remote);
        await addRemoteToLocal(local: local, remote: remote);
        final result = await Process.run('git', [
          'checkout',
          '-b',
          'feat',
        ], workingDirectory: local.path);
        expect(result.exitCode, 0);
        await addAndCommitSampleFile(local, fileName: 'a.txt', content: 'a');
        await pushLocalChangesUpstream(local, 'feat');
      },
    );
    guard = ReleaseMergeGuard(
      ggLog: messages.add,
      gitRetry: const GitRetry(attempts: 1),
    );
  });

  tearDown(() async {
    await d.delete(recursive: true);
    await dRemote.delete(recursive: true);
  });

  group('ReleaseMergeGuard', () {
    group('recordMergedHead(), forgetMergedHead()', () {
      test('keep HEAD in a ref of the feature branch', () async {
        final ref = ReleaseMergeGuard.mergedHeadRef('feat');
        expect(ref, 'refs/gg/merged-head/feat');

        await recordMergedHead();
        expect(await git(['rev-parse', ref]), await git(['rev-parse', 'HEAD']));

        await guard.forgetMergedHead(directory: d, featureBranch: 'feat');
        final gone = await Process.run('git', [
          'rev-parse',
          '--verify',
          '--quiet',
          ref,
        ], workingDirectory: d.path);
        expect(gone.exitCode, isNot(0));

        // Forgetting twice is fine.
        await guard.forgetMergedHead(directory: d, featureBranch: 'feat');
      });

      test('warn instead of failing the release', () async {
        guard = ReleaseMergeGuard(
          ggLog: messages.add,
          processWrapper: const _FailingGit('update-ref'),
        );

        await recordMergedHead();

        expect(
          rmConsoleColors(messages.single),
          'Could not remember the merged state of feat: fatal: update-ref '
          'failed',
        );
      });
    });

    group('needsRemerge()', () {
      group('returns false', () {
        test('when the default branch carries the content of HEAD', () async {
          await squashMerge();
          final head = await git(['rev-parse', 'HEAD']);

          expect(await needsRemerge(), isFalse);

          // Nothing was merged and nothing was announced.
          expect(await git(['rev-parse', 'HEAD']), head);
          expect(messages, isEmpty);
        });

        test(
          'when HEAD differs in gg bookkeeping or lock files only',
          () async {
            await squashMerge();
            await recordMergedHead();
            await commitFile(join('.gg', 'gg.json'), '{"doPush":1}');
            await commitFile('pubspec.lock', 'packages: {}');
            await commitFile(join('web', 'pnpm-lock.yaml'), 'lockfile: 9');

            expect(await needsRemerge(), isFalse);
          },
        );

        test('when origin moved on, but HEAD has nothing new', () async {
          // The upload of HEAD and the tag on the merge stay consistent.
          await squashMerge();
          await addForeignCommitOnOrigin();

          expect(await needsRemerge(), isFalse);
        });

        test('when main moved on while the merge was waited for', () async {
          // The pull-request flow moves the local main onto origin's, which
          // got a foreign commit meanwhile. The remembered head knows better.
          await squashMerge();
          await recordMergedHead();
          await addForeignCommitOnOrigin();
          await git(['update-ref', 'refs/heads/main', 'origin/main']);

          expect(await needsRemerge(), isFalse);
        });
      });

      group('returns true', () {
        test('without a merge commit when the default branch is an '
            'ancestor of HEAD', () async {
          // A fast-forward merge, or a default branch the user merged in.
          await git(['push', 'origin', 'feat:main']);
          await git(['update-ref', 'refs/heads/main', 'feat']);
          await commitFile('fix.txt', 'fix');
          final head = await git(['rev-parse', 'HEAD']);

          expect(await needsRemerge(), isTrue);

          expect(await git(['rev-parse', 'HEAD']), head);
          expect(
            rmConsoleColors(messages.single),
            'feat has commits that are not on main yet. They are merged '
            'into main before the release goes on.',
          );
        });

        test('and records a squash merge without changing the tree', () async {
          // The release commit adds version.txt, the fix after the failed
          // upload changes it.
          await commitFile('version.txt', '1.0.0');
          await squashMerge();
          await recordMergedHead();
          await commitFile('version.txt', '1.0.0 fixed');
          final fix = await git(['rev-parse', 'HEAD']);

          // A plain merge of the squash commit runs into an add/add
          // conflict — which is why the merge is recorded as »ours«.
          final plain = await Process.run('git', [
            'merge',
            '--no-commit',
            'origin/main',
          ], workingDirectory: d.path);
          expect(plain.exitCode, isNot(0));
          await git(['merge', '--abort']);

          expect(await needsRemerge(), isTrue);

          // HEAD is a merge of the fix and origin/main with the fix's tree.
          final parents = (await git([
            'rev-list',
            '--parents',
            '-n',
            '1',
            'HEAD',
          ])).split(' ');
          expect(parents.sublist(1), [
            fix,
            await git(['rev-parse', 'origin/main']),
          ]);
          expect(
            await git(['rev-parse', 'HEAD^{tree}']),
            await git(['rev-parse', '$fix^{tree}']),
          );
          expect(
            await git(['log', '-1', '--format=%s']),
            '#gg: Record the release merge of main',
          );
          expect(await git(['status', '--porcelain']), isEmpty);

          // The next pull request shows the fix only.
          expect(
            await git(['diff', '--name-only', 'origin/main', 'HEAD']),
            'version.txt',
          );
          expect(messages.single, contains('not on main yet'));
        });

        test('and pushes a local merge origin does not have yet', () async {
          final squash = await squashMerge(push: false);
          await commitFile('fix.txt', 'fix');

          expect(
            await needsRemerge(
              pushLocalMerge: () => git(['push', 'origin', 'main']),
            ),
            isTrue,
          );

          expect(await git(['rev-parse', 'origin/main']), squash);
          expect(
            await git(['log', '-1', '--format=%s']),
            '#gg: Record the release merge of main',
          );
        });

        test('and pushes nothing when origin already has the local '
            'merge', () async {
          await git(['push', 'origin', 'feat:main']);
          await git(['update-ref', 'refs/heads/main', 'feat']);
          await addForeignCommitOnOrigin();
          await git(['merge', '--no-edit', 'origin/main']);
          await commitFile('fix.txt', 'fix');

          expect(
            await needsRemerge(
              pushLocalMerge: () async => fail('Nothing to push.'),
            ),
            isTrue,
          );
        });
      });

      group('throws', () {
        test('when a registry has the release already', () async {
          await squashMerge();
          await recordMergedHead();
          final mergedHead = await git(['rev-parse', 'HEAD']);
          await commitFile('fix.txt', 'fix');

          await expectLater(
            () => needsRemerge(uploadedTo: ['pub.dev']),
            throwsMessage(
              contains(
                'pub.dev already has version 1.2.4 without the commits '
                'added after the release merge of feat. Take those commits '
                'back (keep them on a branch of their own, then reset with '
                '"git reset --hard $mergedHead"), run "$continueCommand", '
                'and publish them with the next version.',
              ),
            ),
          );
        });

        test('when a registry has it and no head was remembered', () async {
          await squashMerge();
          await commitFile('fix.txt', 'fix');

          await expectLater(
            () => needsRemerge(uploadedTo: ['pub.dev', 'npm']),
            throwsMessage(
              contains(
                'pub.dev and npm already have version 1.2.4 without the '
                'commits added after the release merge of feat. Take those '
                'commits back (revert them)',
              ),
            ),
          );
        });

        test('when the default branch changed after the release '
            'merge', () async {
          await squashMerge();
          await addForeignCommitOnOrigin();
          await commitFile('fix.txt', 'fix');
          final head = await git(['rev-parse', 'HEAD']);

          await expectLater(
            needsRemerge,
            throwsMessage(
              contains(
                'main changed after the release merge of feat. Merge '
                'origin/main into feat (expect conflicts in the version and '
                'CHANGELOG.md; the commits of others then become part of '
                'this release), commit it with "gg do commit", then run '
                '"$continueCommand".',
              ),
            ),
          );

          // Nothing was merged.
          expect(await git(['rev-parse', 'HEAD']), head);
        });

        test('when the default branch cannot be fetched', () async {
          // A local develop with other content, but none on origin.
          await git(['branch', 'develop', 'main']);
          await expectLater(
            () => needsRemerge(defaultBranch: 'develop'),
            throwsMessage(
              allOf(
                contains('git fetch origin develop failed'),
                contains('Fix the cause, then run "$continueCommand".'),
              ),
            ),
          );
        });

        test('when the local merge cannot be pushed', () async {
          await squashMerge(push: false);
          await commitFile('fix.txt', 'fix');

          await expectLater(
            () => needsRemerge(
              pushLocalMerge: () async => throw Exception(
                cError('git push origin main failed: rejected'),
              ),
            ),
            throwsMessage(
              allOf(
                contains(
                  'The release merge on main could not be pushed. If '
                  'origin/main got other commits meanwhile, put the merge on '
                  'top of them with "git rebase origin/main main" and "git '
                  'checkout feat", then run "$continueCommand".',
                ),
                contains('git push origin main failed: rejected'),
              ),
            ),
          );
        });

        for (final command in [
          'diff',
          'merge-base',
          'rev-parse',
          'log',
          'commit-tree',
        ]) {
          test('when git $command fails', () async {
            await commitFile('version.txt', '1.0.0');
            await squashMerge();
            await commitFile('version.txt', '1.0.0 fixed');
            guard = ReleaseMergeGuard(
              ggLog: messages.add,
              processWrapper: _FailingGit(command),
            );

            await expectLater(
              needsRemerge,
              throwsMessage(
                allOf(
                  contains('git $command '),
                  contains('Fix the cause, then run "$continueCommand".'),
                ),
              ),
            );
          });
        }
      });
    });

    test('example()', () {
      expect(ReleaseMergeGuard.example(), isA<ReleaseMergeGuard>());
    });
  });
}

// .............................................................................
/// Runs git for real, but lets [failing] end with exit code 128.
class _FailingGit extends GgProcessWrapper {
  const _FailingGit(this.failing);

  final String failing;

  @override
  Future<ProcessResult> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    bool runInShell = false,
    Encoding? stdoutEncoding,
    Encoding? stderrEncoding,
  }) async {
    // The remembered head is only read; its lookup may fail quietly.
    if (arguments.first == failing &&
        !arguments.contains('--quiet') &&
        !arguments.contains('--abbrev-ref')) {
      return ProcessResult(0, 128, '', 'fatal: $failing failed');
    }
    return Process.run(
      executable,
      arguments,
      workingDirectory: workingDirectory,
    );
  }
}
