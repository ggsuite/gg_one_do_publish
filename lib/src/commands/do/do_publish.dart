// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'package:gg_one_core/gg_one_core.dart';

import 'dart:convert';
import 'dart:io';

import 'package:gg_args/gg_args.dart';
import 'package:gg_changelog/gg_changelog.dart' as changelog;
import 'package:gg_console_colors/gg_console_colors.dart';
import 'package:gg_git/gg_git.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_merge/gg_merge.dart' as gg_merge;
import 'package:gg_lang/gg_lang.dart';
import 'package:gg_one_do_publish/src/commands/can/can_publish.dart';
import 'package:gg_one_do_publish/src/tools/add_git_only_version_tag.dart';
import 'package:gg_one_do_publish/src/tools/add_typescript_version_tag.dart';
import 'package:gg_one_do_publish/src/tools/move_unreleased_changes.dart';
import 'package:gg_one_do_publish/src/tools/npm_prepublish.dart';
import 'package:gg_one_do_publish/src/tools/release_merge_guard.dart';
import 'package:gg_one_do_publish/src/tools/workspace_folder_guard.dart';
import 'package:gg_process/gg_process.dart';
import 'package:gg_publish/gg_publish.dart';
import 'package:gg_version/gg_version.dart';
import 'package:path/path.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:gg_one_commit/gg_one_commit.dart';
import 'package:gg_one_merge/gg_one_merge.dart';

/// The option of `exec` that says whether the publish waits until the
/// uploaded version is visible on its registries. It waits unless the
/// option is false.
///
/// A caller that publishes several packages turns the wait off for a package
/// nothing published after it depends on, and waits for all of those
/// versions at once in the end — see [WaitUntilPublished], which can be run
/// at any later time.
const String waitUntilPublishedOption = 'waitUntilPublished';

/// Runs [body] as soon as it is its turn and completes when [body] did.
typedef RunExclusively = Future<void> Function(Future<void> Function() body);

/// The [RunExclusively] of a caller that schedules nothing: [body] runs
/// right away.
Future<void> _runNow(Future<void> Function() body) => body();

/// The option of `exec` that holds a [RunExclusively] for the upload to the
/// registries. Without it the upload starts right away.
///
/// An upload can own the terminal: npm asks for a one-time password there.
/// A caller that publishes several packages at the same time passes a
/// function that lets one upload through at a time.
const String uploadExclusivelyOption = 'uploadExclusively';

/// The option of `exec` that holds a [RunExclusively] for the checks the
/// publish runs itself — the tests and the build before an npm upload, see
/// [NpmPrepublish]. Without it they start right away.
///
/// A caller that publishes several packages at the same time passes a
/// function that lets as many of them through as the machine takes.
const String runChecksOption = 'runChecks';

/// The option of `exec` with which a caller says that the tests passed for
/// the content this publish releases — apart from what the release itself
/// changes: the version bump, the changelog, and the references the caller
/// pointed at the registry.
///
/// Without it the publish asks the recorded checks itself, before it bumps
/// the version. Either way the tests do not run a second time before an npm
/// upload, see [NpmPrepublish].
const String testsPassedOption = 'testsPassed';

/// Publishes the current directory.
///
/// The release order is: merge FIRST, upload SECOND. After the version bump
/// the »doCommit« and »doPush« states are recorded immediately before
/// the merge (so the merge carries them into the default branch), the
/// feature branch is merged into the default branch, and only then is the
/// package uploaded to its registries — from the feature branch, whose
/// content the merge made identical to the default branch. A merge that is
/// refused therefore stops the release while the registries are untouched;
/// the reverse order left versions on pub.dev/npm that never reached main,
/// and a registry cannot take an upload back. After the upload the default
/// branch is checked out to tag the release, then the feature branch is
/// checked out again and the workspace overrides are restored, so work on
/// the ticket can simply continue.
///
/// All interactive decisions (version increment, merge message, feature
/// branch deletion) are resolved up front — from explicit parameters,
/// `--config`, an existing `.gg/gg-publish.json` or an automatic
/// `do configure-publish` — so no prompt ever sits between the irreversible
/// publish steps. While the publish runs, its per-step progress is recorded
/// in `<repo>/.gg/gg-publish.json` (see [allowedPublishSteps]); a failed
/// run can be resumed with `--continue` and skips the steps already done.
/// The file is deleted after a fully successful publish.
///
/// With `--merge-only` the very same flow runs, minus every step that would
/// release the package: the version is not increased, no `CHANGELOG.md`
/// release heading is written, nothing is uploaded to a package registry and
/// no version tag is created — and no version increment is asked for either.
/// It brings a ticket onto the main branch without releasing it: the branch
/// keeps the released version and its »## Unreleased« entries, and the next
/// real publish releases them. Because the merged state is never resolvable
/// against a registry, it is refused while
/// [NoPubspecOverrides.hasLocalizedRefs] reports localized references —
/// `--force` overrides that.
/// Flags, in more detail than their one-line help texts carry:
/// - `--no-pr` performs a local merge instead of merging through an
///   auto-merge pull request and waiting for the provider.
/// - `--message` skips the interactive merge-message prompt.
/// - `--config` is resolved as given (relative to the CWD), then below the
///   repository.
/// - `--channel rc` publishes the next `X.Y.Z-rc.N` prerelease of the target
///   version instead of the stable release.
/// - `--continue` reuses `.gg/gg-publish.json` and skips the steps that are
///   already done; `--restart` discards config *and* progress. Commits added
///   after the merge, but before any upload or tag, are merged as well.
/// - `--upgrade` runs »dart pub upgrade [--major-versions] --tighten« right
///   before `can publish`. It is off by default: a release ships the
///   dependency constraints that were committed and tested, and new versions
///   of the dependencies arrive through a maintenance run of their own.
class DoPublish extends DirCommand<void> {
  /// Constructor
  DoPublish({
    required super.ggLog,
    super.name = 'publish',
    super.description = 'Publish this repo',
    CanPublish? canPublish,
    Publish? publish,
    GgState? state,
    AddVersionTag? addVersionTag,
    AddTypeScriptVersionTag? addTypeScriptVersionTag,
    AddGitOnlyVersionTag? addGitOnlyVersionTag,
    RemoveVersionTag? removeVersionTag,
    GgSystemCommit? systemCommit,
    DoPush? doPush,
    DidCommit? didCommit,
    PrepareNextVersion? prepareNextVersion,
    FromPubspec? fromPubspec,
    changelog.Release? release,
    changelog.HasVersion? hasVersion,
    PublishTo? publishTo,
    MergeFlow? mergeFlow,
    this._publishedVersion,
    GgProcessWrapper processWrapper = const GgProcessWrapper(),
    this._gitRetry = const GitRetry(),
    LocalBranch? localBranch,
    ConfirmDeleteFeatureBranch? confirmDeleteFeatureBranch,
    DoConfigurePublish? configurePublish,
    EnsurePublishConfigIgnored? ensureIgnored,
    WaitUntilPublished? waitUntilPublished,
    SyncHybridVersions? syncHybridVersions,
    DoUpgradeDeps? upgradeDeps,
    MainBranch? mainBranch,
    ReleaseMergeGuard? releaseMergeGuard,
    NpmPrepublish? npmPrepublish,
    gg_merge.OnManualMerge? onManualMerge,
    // coverage:ignore-start
  }) : _canPublish = canPublish ?? CanPublish(ggLog: ggLog),
       _publishToPubDev = publish ?? Publish(ggLog: ggLog),
       _state = state ?? GgState(ggLog: ggLog),
       _addVersionTag = addVersionTag ?? AddVersionTag(ggLog: ggLog),
       _addTypeScriptVersionTag =
           addTypeScriptVersionTag ??
           AddTypeScriptVersionTag(
             ggLog: (msg) => ggLog(_done(msg)),
             processWrapper: processWrapper,
           ),
       _addGitOnlyVersionTag =
           addGitOnlyVersionTag ??
           AddGitOnlyVersionTag(
             ggLog: (msg) => ggLog(_done(msg)),
             processWrapper: processWrapper,
           ),
       // Like _addVersionTag: operates on the real repo, not through the
       // command's own process wrapper.
       _removeVersionTag = removeVersionTag ?? RemoveVersionTag(ggLog: ggLog),
       _systemCommit = systemCommit ?? GgSystemCommit(ggLog: ggLog),
       _doPush = doPush ?? DoPush(ggLog: ggLog),
       _didCommit = didCommit ?? DidCommit(ggLog: ggLog),
       _prepareNextVersion =
           prepareNextVersion ?? PrepareNextVersion(ggLog: ggLog),
       _fromPubspec = fromPubspec ?? FromPubspec(ggLog: ggLog),
       _releaseChangelog = release ?? changelog.Release(ggLog: ggLog),
       _hasVersion = hasVersion ?? changelog.HasVersion(ggLog: ggLog),
       _publishTo = publishTo ?? PublishTo(ggLog: ggLog),
       // onManualMerge learns about a pull request of the merge that does
       // not merge on its own; a given mergeFlow brings its own.
       _mergeFlow =
           mergeFlow ?? MergeFlow(ggLog: ggLog, onManualMerge: onManualMerge),
       _processWrapper = processWrapper,
       _localBranch = localBranch ?? LocalBranch(ggLog: ggLog),
       _confirmDeleteFeatureBranch =
           confirmDeleteFeatureBranch ??
           DoConfigurePublish.defaultConfirmDeleteFeatureBranch,
       _configurePublish = configurePublish ?? DoConfigurePublish(ggLog: ggLog),
       _ensureIgnored =
           ensureIgnored ?? EnsurePublishConfigIgnored(ggLog: ggLog),
       _waitUntilPublished =
           waitUntilPublished ?? WaitUntilPublished(ggLog: ggLog),
       _syncHybridVersions =
           syncHybridVersions ?? SyncHybridVersions(ggLog: ggLog),
       _upgradeDeps = upgradeDeps ?? DoUpgradeDeps(ggLog: ggLog),
       _mainBranch = mainBranch ?? MainBranch(ggLog: ggLog),
       // Like _addVersionTag: works on the real repo, not the wrapper.
       _releaseMergeGuard =
           releaseMergeGuard ?? ReleaseMergeGuard(ggLog: ggLog),
       _headHash = HeadHash(ggLog: ggLog),
       _npmPrepublish = npmPrepublish ?? NpmPrepublish(ggLog: ggLog) {
    // coverage:ignore-end
    _addArgs();
  }

  /// The key used to save the "all changes committed" state (read back by
  /// »gg did commit«, e.g. in CI).
  final String stateKeyDoCommit = GgState.doCommitKey;

  /// The key used to save the "this state is published" state (read back by
  /// »gg did publish« and by the multi-repo flow, which uses it to tell
  /// released repos from ones that still carry unpublished work).

  @override
  Future<void> exec({
    required Directory directory,
    required GgLog ggLog,
    bool? askBeforePublishing,
    String? message,
    bool? deleteFeatureBranch,
    bool? verbose,
    String? versionIncrement,
    String? channel,
    bool? resume,
    bool? pr,
    bool? mergeOnly,
    bool? force,
    bool? upgrade,
    Map<String, dynamic> options = const {},
  }) => get(
    directory: directory,
    ggLog: ggLog,
    askBeforePublishing: askBeforePublishing,
    message: message,
    deleteFeatureBranch: deleteFeatureBranch,
    verbose: verbose,
    versionIncrement: versionIncrement,
    channel: channel,
    resume: resume,
    pr: pr,
    mergeOnly: mergeOnly,
    force: force,
    upgrade: upgrade,
    pana: options[panaOption] as bool?,
    waitUntilPublished: options[waitUntilPublishedOption] as bool?,
    uploadExclusively: options[uploadExclusivelyOption] as RunExclusively?,
    runChecks: options[runChecksOption] as RunExclusively?,
    testsPassed: options[testsPassedOption] as bool?,
  );

  @override
  Future<void> get({
    required Directory directory,
    required GgLog ggLog,
    bool? askBeforePublishing,
    String? message,
    bool? deleteFeatureBranch,
    bool? verbose,
    String? versionIncrement,
    String? channel,
    bool? resume,
    bool? pr,
    bool? mergeOnly,
    bool? force,
    bool? upgrade,
    bool? pana,
    bool? waitUntilPublished,
    RunExclusively? uploadExclusively,
    RunExclusively? runChecks,
    bool? testsPassed,
  }) async {
    final isVerbose = verbose ?? _verboseFromArgs;
    var usePana = pana ?? _panaFromArgs;
    final useUpgrade = upgrade ?? _upgradeFromArgs;
    final isMergeOnly = mergeOnly ?? _mergeOnlyFromArgs;
    final isForce = force ?? _forceFromArgs;
    _publishedVersion ??= PublishedVersion(ggLog: ggLog);

    // Does directory exist?
    await check(directory: directory);
    void noLog(_) {} // coverage:ignore-line

    // A ticket folder is no repository — publishing it would fail somewhere
    // deep inside git. Point at »gg multi do publish« right away instead.
    throwWhenInWorkspaceFolder(directory);

    // Never publish a repo whose registry target is currently suppressed by
    // the ticket tooling (»gg multi do add« writes »publish_to: none« and
    // backs the original value up). Without this guard the publish silently
    // skips the upload and merges the suppressed manifest into main.
    _throwIfPublishTargetIsSuppressed(directory);

    final cliContinue = argResults?['continue'] as bool? ?? false;
    final restart = argResults?['restart'] as bool? ?? false;
    final configArg = argResults?['config'] as String?;
    message ??= _messageFromArgs;

    if (cliContinue && (configArg != null || restart)) {
      throw Exception(cError(continueConflictMessage));
    }

    // Step 0b: A pubspec_overrides.yaml redirects dependencies to local
    // working copies and must not be in effect while publishing. Delete it
    // before anything else — before »can publish« checks for it, and before
    // the first bookkeeping commit could carry it into the release.
    //
    // A merge-only run refuses instead of just deleting: it puts the branch on
    // the main branch WITHOUT releasing it, so a dependency that only exists
    // as a local working copy would never become resolvable for anybody else.
    // »--force« says the user knows and wants it merged regardless — then the
    // file is deleted like in a normal publish.
    if (isMergeOnly && !isForce) {
      _throwIfRefsAreLocalized(directory);
    }
    _deletePubspecOverrides(directory: directory, ggLog: ggLog);

    // Step 1: Read the answers (.gg/publish_config.json) and the progress of
    // a previous run (.gg/publish_state.json). A leftover legacy
    // .gg/gg-publish.json is split into the two halves so a ticket that was
    // in flight across the upgrade stays resumable.
    final configFile = DoConfigurePublish.configFileFor(directory);
    final stateFile = DoConfigurePublish.stateFileFor(directory);
    var files = loadRepoPublishFiles(directory);
    // A run that failed before its first step — in `can publish`, the push,
    // the version sync — records no progress, and resuming it is simply a
    // normal run. Refusing that would turn a harmless no-op into a dead end,
    // so the answers `do configure-publish` left behind are enough.
    final hasSomething =
        files.state.hasStepProgress ||
        files.config.mergeMessage != null ||
        files.config.versionIncrement != null;
    if (cliContinue && !hasSomething) {
      throw Exception(
        cError(
          'Nothing to continue: ${directory.path} has no publish '
          'configuration and no recorded progress. Start a normal '
          '"gg do publish" first.',
        ),
      );
    }
    // Drops everything the previous run recorded. The legacy file goes with
    // it: it carries progress *and* answers in one, so leaving it behind
    // would resurrect the very progress that was just discarded.
    void discardProgress() {
      if (stateFile.existsSync()) {
        stateFile.deleteSync();
      }
      final legacy = legacyPublishConfigFile(directory);
      if (legacy.existsSync()) {
        legacy.deleteSync();
      }
    }

    if (restart) {
      // Explicit user choice: discard the progress of the previous run. The
      // answers stay — they are what the user chose, not what the run did.
      discardProgress();
      // Read again: the answers the discarded state carried go with it.
      files = loadRepoPublishFiles(directory);
    }
    // The loader fills the answers publish_config.json lacks from what the
    // state recorded — the config is deleted right before the merge, so a
    // resume after a failed merge or upload finds its answers only there.
    RepoPublishConfig runtimeConfig = files.config;
    PublishState runtimeState = files.state;

    // Step 1b: Progress that was recorded on a DIFFERENT feature branch does
    // not belong to this publish — it is a leftover that arrived with a copy
    // of the repository (the file is gitignored, so copying a workspace
    // carries it along, e.g. »gg multi do add« copying the ocean
    // into a new ticket). Trusting it would skip this publish's version bump
    // and registry upload and could delete the wrong feature branch — so
    // discard it. Progress found while HEAD is on the default branch is
    // kept: a resumed run whose merge already happened legitimately sits
    // there.
    if (runtimeState.hasStepProgress) {
      final staleBranch = runtimeState.branch;
      final currentBranch = await _localBranch.get(
        directory: directory,
        ggLog: <String>[].add,
      );
      final onDefaultBranch =
          currentBranch == await _defaultBranchName(directory);
      if (staleBranch != null &&
          staleBranch != currentBranch &&
          !onDefaultBranch) {
        discardProgress();
        runtimeState = PublishState();
        // The answers that came with the stale state belong to that other
        // publish as well — read the config again without them.
        runtimeConfig = loadRepoPublishFiles(directory).config;
        final notice =
            'The progress in ${stateFile.path} belongs to the branch '
            '"$staleBranch", but the current branch is "$currentBranch". '
            'The file is a stale leftover of another publish and was '
            'discarded.';
        if (cliContinue) {
          throw Exception(
            cError(
              '$notice There is nothing to continue — start a fresh '
              '"gg do publish".',
            ),
          );
        }
        ggLog(cDetail(notice));
      }
    }

    // A resumed run continues at the first step that is not done yet.
    // gg_multi forwards its own --continue via [resume].
    final resuming =
        (cliContinue || (resume ?? false)) && runtimeState.hasStepProgress;

    if (!resuming && runtimeState.hasStepProgress) {
      throw Exception(
        cError(
          unfinishedPublishMessage(
            path: stateFile.path,
            command: 'gg do publish',
          ),
        ),
      );
    }

    // Step 3: Make the runtime file invisible to git before it is written.
    await _ensureIgnored.ensure(directory: directory);

    // Step 4: Resolve version increment, merge message and the
    // delete-feature-branch decision. Precedence: explicit parameters (the
    // gg_multi flow) / CLI flags > --config > the runtime
    // .gg/gg-publish.json > an interactive `do configure-publish`. Every
    // interactive decision happens HERE — never between the irreversible
    // publish steps.
    String? resolvedIncrement = versionIncrement;
    String? resolvedMessage = message;
    String? resolvedChannel = channel ?? _channelFromArgs;
    bool? resolvedDelete = deleteFeatureBranch;
    if (resolvedDelete == null && _deleteFeatureBranchWasProvided) {
      resolvedDelete = _deleteFeatureBranchFromArgs;
    }
    bool? resolvedPr = pr;
    if (resolvedPr == null && _prWasProvided) {
      resolvedPr = _prFromArgs;
    }
    // A merge-only run creates no release, so it needs no version increment —
    // neither from a config file nor from a prompt.
    final needsIncrement = !isMergeOnly;
    if ((needsIncrement && resolvedIncrement == null) ||
        resolvedMessage == null) {
      if (configArg != null) {
        final config = PublishConfig.load(
          configArg: configArg,
          fallbackDir: join(directory.path, '.gg'),
        );
        final resolved = config.resolveSingle(
          configPath: configArg,
          requireVersionIncrement: needsIncrement,
        );
        resolvedIncrement ??= resolved.versionIncrement;
        resolvedMessage ??= resolved.mergeMessage;
        resolvedChannel ??= config.channel;
        resolvedDelete ??= config.deleteFeatureBranch;
        resolvedPr ??= config.pr;
      } else if (runtimeConfig.mergeMessage != null &&
          (!needsIncrement || runtimeConfig.versionIncrement != null)) {
        resolvedIncrement ??= runtimeConfig.versionIncrement?.name;
        resolvedMessage ??= runtimeConfig.mergeMessage;
        resolvedChannel ??= runtimeState.channel;
        resolvedDelete ??= runtimeState.deleteFeatureBranch;
        resolvedPr ??= runtimeState.pr;
      } else {
        final configured = await _configurePublish.configure(
          directory: directory,
          ggLog: ggLog,
          versionIncrement: resolvedIncrement,
          mergeMessage: resolvedMessage,
          deleteFeatureBranch: resolvedDelete,
          mergeOnly: isMergeOnly,
        );
        resolvedIncrement = configured.config.versionIncrement?.name;
        resolvedMessage = configured.config.mergeMessage;
        resolvedChannel ??= configured.state.channel;
        resolvedDelete ??= configured.state.deleteFeatureBranch;
      }
    } else {
      // Increment + message came as parameters, only the channel, delete and
      // pr decisions may be open — read them from the state file when one is
      // present.
      resolvedChannel ??= runtimeState.channel;
      resolvedDelete ??= runtimeState.deleteFeatureBranch;
      resolvedPr ??= runtimeState.pr;
    }
    resolvedChannel ??= 'stable';
    resolvedPr ??= true;
    _resolved[directory.path] = (
      increment: resolvedIncrement,
      channel: resolvedChannel,
    );

    // The feature branch is persisted in the runtime file: a resumed run may
    // find HEAD on the default branch already (the merge happened), so it
    // must not be re-read from HEAD then. Only a RESUMED run may trust the
    // persisted value — a leftover file from a run that failed before its
    // first step (e.g. in canPublish) must not pin a stale branch that a
    // later publish of a different branch would then delete.
    final featureBranch =
        (resuming ? runtimeState.branch : null) ??
        await _localBranch.get(directory: directory, ggLog: <String>[].add);

    // A config source that predates the delete_feature_branch field (or an
    // explicit --config without it) leaves the decision open — ask NOW,
    // before anything irreversible runs. In non-interactive environments the
    // default prompt fails fast instead of hanging.
    resolvedDelete ??= await _confirmDeleteFeatureBranch(featureBranch);

    // Step 5: Persist the resolved answers and the run state. The state file
    // is the resume anchor of this run; the config file keeps the answers the
    // user gave, so a `--restart` can drop the state without asking again.
    // The delete decision is state, not an answer about the release content —
    // a resumed run must never re-ask it.
    await RepoPublishConfig(
      mergeMessage: resolvedMessage,
      versionIncrement: resolvedIncrement == null
          ? null
          : parseVersionIncrement(resolvedIncrement),
      nextCommitMessage: runtimeConfig.nextCommitMessage,
      commits: runtimeConfig.commits,
    ).save(file: configFile);

    var progress = PublishState(
      channel: resolvedChannel,
      deleteFeatureBranch: resolvedDelete,
      pr: resolvedPr,
      branch: featureBranch,
      doneSteps: resuming ? runtimeState.doneSteps : null,
      // Recorded here too: the config file goes before the merge, the state
      // survives until the publish is through.
      mergeMessage: resolvedMessage,
      versionIncrement: resolvedIncrement,
      mergedHead: resuming ? runtimeState.mergedHead : null,
    );
    await progress.save(file: stateFile);

    Future<void> markStepDone(String step) async {
      progress = progress.withStepDone(step);
      await progress.save(file: stateFile);
    }

    // gg_multi forwards its own --continue via [resume].
    final continueCommand = cliContinue
        ? 'gg do publish --continue'
        : 'gg multi do publish --continue';

    // Re-check a resumed merge while the tag and an upload are still open.
    final targets = resuming && !isMergeOnly
        ? (await _publishTo.targets(directory)).ordered.toList()
        : <PublishTarget>[];
    final uploaded = [
      for (final t in targets)
        if (progress.isStepDone(publishRegistryStep(t))) t,
    ];
    final recheckMerge =
        resuming &&
        progress.isStepDone('merge') &&
        !progress.isStepDone('tag') &&
        !progress.hasLegacyRegistryStep &&
        (targets.isEmpty || uploaded.length < targets.length);
    // The tag step leaves HEAD on the default branch; work on the feature.
    if (recheckMerge) {
      await _checkoutFeatureBranch(directory, featureBranch);
    }

    // Step 5b: A hybrid carries two version numbers describing one artifact,
    // and nothing keeps them together — they drift. Reconcile them to the
    // higher one before anything reads a version, and commit the result so
    // `did commit` inside `can publish` does not trip over the dirty manifest.
    //
    // A merge-only run releases nothing and therefore touches no version.
    if (!isMergeOnly) {
      final synced = await _syncHybridVersions.apply(
        directory: directory,
        ggLog: ggLog,
      );

      if (synced?.changed ?? false) {
        await _commitVersionSync(
          directory: directory,
          ggLog: noLog,
          version: synced!.version,
        );

        // The reconciled version has no CHANGELOG.md section yet, which pana
        // rejects. Skipping it is what keeps such a publish possible at all —
        // the alternative is an abort the user can only resolve by hand.
        if (usePana) {
          usePana = false;
          ggLog(
            cWarn(
              'Publishing without pana: the manifests disagreed on the '
              'version and were reconciled to ${synced.version}.',
            ),
          );
        }
      }
    }

    // Step 5c, only with `--upgrade` (`upgrade: true`): upgrade and tighten
    // the dependencies — »dart pub upgrade [--major-versions] --tighten«.
    // Off by default: a release ships the constraints that were committed
    // and tested, and a publish should change nothing else. When asked for, it
    // runs AFTER the pubspec_overrides.yaml deletion of Step 0b, so it
    // resolves against the registry and not against the local working
    // copies of a ticket workspace, and BEFORE `can publish`, whose pana
    // sees the result.
    //
    // A resumed run skips it for the same reason it skips `can publish`: its
    // version is bumped and possibly uploaded already, and re-resolving would
    // rewrite a mid-publish state.
    if (!resuming && useUpgrade) {
      // The hash covers the content of the working tree, so it answers
      // whether the upgrade changed anything — and it answers it about the
      // upgrade alone, not about dirt the tree already carried. An upgrade
      // that found everything up to date must write no commit and no state:
      // that would invalidate the recorded check results of a repository
      // nobody touched.
      final hashBefore = await _state.currentHash(
        directory: directory,
        ggLog: <String>[].add,
      );

      await _upgradeDeps.exec(directory: directory, ggLog: ggLog);

      final hashAfter = await _state.currentHash(
        directory: directory,
        ggLog: <String>[].add,
      );

      if (hashAfter != hashBefore) {
        // The upgrade rewrote pubspec.yaml and pubspec.lock — `can publish`
        // contains `did commit` and would refuse over the dirty tree. The
        // recorded hash covers exactly this content, so it is written anew.
        // Anything else the tree carries is the user's and gets its own,
        // prefix-less commit first.
        await _systemCommit.commit(
          directory: directory,
          ggLog: ggLog,
          message: _upgradeCommitMessage(directory),
          userCommitMessage: readTicketDescriptionForRepo,
          stateKey: GgState.doCommitKey,
        );
      }
    }

    // Step 6: Validate. The full `can publish` is skipped when resuming —
    // after a partial publish (version bumped, possibly merged) its checks
    // would fail although the remaining steps are perfectly resumable. But
    // commits added AFTER the failed run must not be published unvalidated:
    // »did commit« is hash-keyed and survives gg's own bookkeeping commits,
    // so it fails exactly when raw new commits sneaked in.
    if (resuming) {
      ggLog(
        cDetail('Resuming the unfinished publish — "can publish" is skipped.'),
      );
      final didCommit = await _didCommit.get(
        directory: directory,
        ggLog: <String>[].add,
      );
      if (!didCommit) {
        throw Exception(
          cError(
            'The repository changed since the failed publish. Run '
            '"gg do commit" first, then resume with "$continueCommand".',
          ),
        );
      }
    } else {
      await _canPublish.exec(
        directory: directory,
        ggLog: ggLog,
        options: <String, dynamic>{panaOption: usePana},
      );
    }

    // Whether the tests passed for what this publish releases. Asked here,
    // before the release changes the state — the version bump, the
    // changelog —, because the checks recorded their success for the state
    // before it. Asked after it, the answer is always no, and the tests ran
    // a second time before every npm upload, after the merge, while every
    // repo released after this one waited. A resumed run cannot ask any
    // more: its version may be bumped already.
    var testsPassedForRelease = testsPassed ?? false;
    if (!testsPassedForRelease &&
        !resuming &&
        !isMergeOnly &&
        _npmPrepublish.appliesTo(directory)) {
      testsPassedForRelease = await _npmPrepublish.testsPassed(
        directory: directory,
        ggLog: <String>[].add,
      );
    }

    // The final merge goes through an auto-merge pull request by default
    // (--pr): the PR is created with automerge, the publish waits until the
    // provider merged it, then continues. --no-pr restores the local merge
    // followed by a direct push of the default branch. Providers without PR
    // support
    // (anything but GitHub/Azure DevOps) fall back to the local merge with a
    // warning.
    final viaPullRequest =
        resolvedPr && await _pullRequestFlowSupported(directory);

    // Drop the ticket marker (written by `gg do add`) BEFORE the version
    // bump: the marker must neither ride into the release commits the merge
    // puts on the default branch nor ship inside the package the registry
    // upload publishes from the feature branch afterwards. Idempotent, so
    // resumes are safe.
    await _mergeFlow.removeTicketJson(
      directory: directory,
      ggLog: ggLog,
      verbose: isVerbose,
    );

    // Commits added after the release merge re-run the merge.
    final remerge =
        recheckMerge &&
        await _releaseMergeGuard.needsRemerge(
          directory: directory,
          defaultBranch: await _defaultBranchName(directory),
          featureBranch: featureBranch,
          continueCommand: continueCommand,
          mergedHead: progress.mergedHead,
          pushLocalMerge: !viaPullRequest,
          uploadedTo: [for (final t in uploaded) t.id],
          // Read only for the error that needs it.
          releasedVersion: () async =>
              '${await _manifestVersion(directory, uploaded.first)}',
        );
    if (remerge) {
      // Not saved: a resume that fails before the merge detects it again.
      progress = progress.copyWith(
        doneSteps: [...progress.doneSteps.where((s) => s != 'merge')],
      );
      if (!isMergeOnly && await _supportsChangeLog(directory)) {
        await _moveUnreleasedChanges(directory);
      }
    }

    // Push the feature branch — but only while the merge is still open: a
    // resumed run whose merge already happened has nothing new to offer
    // here, and the push would resurrect the possibly already-deleted
    // remote feature branch.
    if (!progress.isStepDone('merge')) {
      await _doPush.gitPush(directory: directory, force: false);
    }

    // A merge-only run stops short of every release artifact. Announced once,
    // because a run that ends without a release looks like a failed publish
    // otherwise.
    if (isMergeOnly) {
      ggLog(
        darkGray(
          'Merge only: not increasing the version, not releasing the '
          'changelog, not publishing to a package registry and not tagging '
          'the release.',
        ),
      );
    }

    // Step 7: Prepare version + changelog. Skipped by a merge-only run: the
    // version number, the CHANGELOG.md release heading and the git tag are
    // one unit, so bumping the manifest while neither of the other two
    // follows would leave the main branch claiming a version that was never
    // released. The main branch keeps the released version plus its
    // »## Unreleased« entries, and the next real publish releases them.
    if (!isMergeOnly && !progress.isStepDone('prepare_version')) {
      await _prepareVersion(directory: directory, ggLog: ggLog, noLog: noLog);
      await markStepDone('prepare_version');
    }

    // The version bump counts on from every version tagged on origin, so the
    // prepared version has no tag yet — unless somebody pushed one since
    // (e.g. between a failed run and its »--continue«). Releasing over it
    // would have to delete a tag that is not ours, which a remote may refuse
    // (Azure DevOps requires »Force push«) — after the merge. Stop now,
    // while the default branch is still untouched.
    if (!isMergeOnly && !progress.isStepDone('merge')) {
      await _throwIfVersionIsTaggedOnOrigin(directory: directory, ggLog: ggLog);
    }

    // Step 8: Record the release states and merge into the default branch.
    // The merge comes FIRST, the registry upload second: a merge that is
    // refused — a rejected pull request, a protected branch, a conflict —
    // must stop the release while nothing has reached a registry yet,
    // because pub.dev and npm cannot take an upload back. A merged but not
    // yet uploaded state is resumable; an uploaded but not mergeable one
    // was not.
    if (!progress.isStepDone('merge')) {
      // »doCommit« and »doPush« are written immediately
      // BEFORE the merge, so the merge itself carries them into the default
      // branch — in the pull-request flow the provider merges main, and gg
      // cannot push a fix afterwards; in the local flow main is pushed as a
      // bare ref below, without a checkout on which a state could be
      // written. [GgState] hashes the tree and ignores `.gg/`, and a squash
      // merge keeps the tree, so the hashes recorded here are exactly the
      // hashes of the default branch after the merge. »doCommit« makes a
      // later »gg did commit« accept the release commit; »doPush« keeps
      // »gg did push« green on a fresh CI checkout of main. »gg did
      // publish« needs no marker — it reads the tags. The registry upload
      // that still has to happen is guarded by its own step
      // markers — a run that dies between merge and upload is resumed with
      // »--continue«, never restarted.
      //
      // `ignoreUnstaged` — the states describe the *committed* release
      // content. [GgState] otherwise hashes untracked files as well, and a
      // publish runs build, test and packaging scripts: an artifact one of
      // them leaves behind for a moment would be hashed into the state
      // without ever being committed, and »gg did commit« / »gg did
      // publish« would fail the instant it is gone again. Real uncommitted
      // work still fails those checks, which read the full working tree.
      await _state.writeSuccess(
        directory: directory,
        key: stateKeyDoCommit,
        ignoreUnstaged: true,
      );
      await _state.writeSuccess(
        directory: directory,
        key: _doPush.stateKey,
        ignoreUnstaged: true,
      );

      // The answers describe work in progress on a feature branch — they have
      // no business on the default branch. Both files are gitignored, so this
      // is about not leaving them behind rather than about a clean tree; the
      // deletion happens BEFORE the merge anyway, so a repository whose
      // gitignore entry is missing cannot land the file on main either. The
      // state file survives — it is what a `--continue` resumes from, and it
      // carries the merge message and increment for that resume.
      if (configFile.existsSync()) {
        configFile.deleteSync();
      }

      // A second merge of the same release is told apart on main.
      await _merge(
        directory: directory,
        message: remerge && resolvedMessage != null
            ? '$resolvedMessage (commits after the release merge)'
            : resolvedMessage,
        verbose: isVerbose,
        viaPullRequest: viaPullRequest,
        deleteSourceBranch: resolvedDelete,
      );
      progress = progress.copyWith(
        mergedHead: await _headHash.get(
          directory: directory,
          ggLog: <String>[].add,
          force: true,
        ),
      );
      await markStepDone('merge');
    }

    // In the pull-request flow the provider already updated main when it
    // merged the PR. Otherwise the merge exists only locally so far — push
    // it NOW, before anything reaches a registry, so the release is durable
    // on the remote first. The push moves the bare ref (»git push origin
    // <main>«): the default branch is never checked out, so no editor
    // tooling can descend on an old worktree state and rewrite lock files
    // mid-release. The »doPush« state was recorded before the merge and
    // rode into the default branch with it.
    if (!viaPullRequest) {
      await _pushDefaultBranchRef(directory);
    }

    // The registry upload and its bookkeeping run on the FEATURE branch: the
    // lock-file commits the upload leaves behind must never sit on the local
    // default branch, which gg cannot push in the pull-request flow. The
    // merge made feature and default branch identical, so the upload
    // publishes exactly the merged content.
    await _checkoutFeatureBranch(directory, featureBranch);

    // Step 9: Publish to the registry (pub.dev/npm). The registry lookup is
    // a safety net: a version that is already visible must not be published
    // again on a resumed run whose marker got lost. Packages without a
    // registry target (`publish_to: none`, projects without a manifest)
    // skip the whole step — there is no registry version to compare or
    // lock file to update.
    //
    // A merge-only run never uploads anything, so the step (and the wait for
    // registry visibility that follows it) is skipped entirely. No step is
    // marked as done either — the markers would let a later `gg do publish
    // --continue` believe the release already happened.
    if (!isMergeOnly) {
      final targets = await _publishTo.targets(directory);

      if (targets.isEmpty) {
        // Skipping the registry must never be silent — a publish that ends
        // without an upload looks successful otherwise.
        ggLog(
          cDetail(
            'Not publishing to a registry: the manifests say '
            '"${targets.label}". Only the version bump, merge and tag run.',
          ),
        );
      } else {
        // A leftover marker of an older gg cannot say which registry it
        // reached, so it is re-checked rather than trusted — the lookup below
        // happens anyway.
        if (progress.hasLegacyRegistryStep) {
          ggLog(
            cDetail(
              'Found a publish marker of an older gg version — '
              're-checking each registry.',
            ),
          );
        }

        // Every registry gets its own marker: a run whose pub.dev upload
        // succeeded before npm failed must resume at npm alone.
        final open = <PublishTarget>{};
        for (final target in targets.ordered) {
          if (progress.isStepDone(publishRegistryStep(target))) {
            continue;
          }
          if (await _versionAlreadyPublishedOn(
            target: target,
            directory: directory,
            ggLog: ggLog,
          )) {
            // Nothing to upload, but the registry is settled — record it so a
            // resume does not probe it again.
            await markStepDone(publishRegistryStep(target));
            continue;
          }
          open.add(target);
        }

        if (open.isNotEmpty) {
          final hashBeforePubDev = await _state.currentHash(
            directory: directory,
            ggLog: ggLog,
          );

          // The npm publish scripts run here, in a check slot, instead of
          // inside the upload — see [NpmPrepublish].
          final ignoreNpmScripts =
              open.contains(PublishTarget.npm) &&
              _npmPrepublish.appliesTo(directory);
          if (ignoreNpmScripts) {
            final check = runChecks ?? _runNow;
            await check(
              () => _npmPrepublish.run(
                directory: directory,
                ggLog: ggLog,
                testsPassedBefore: testsPassedForRelease,
              ),
            );
          }

          // The caller may make the upload wait for its turn, see
          // [uploadExclusivelyOption].
          final upload = uploadExclusively ?? _runNow;
          await upload(
            () => _publishToPubDevIfNeeded(
              directory: directory,
              ggLog: ggLog,
              askBeforePublishing: askBeforePublishing,
              targets: open,
              ignoreNpmScripts: ignoreNpmScripts,
              // Awaited between the uploads, so a registry that already
              // accepted the version is on disk before the next one can
              // fail.
              onPublished: (target) =>
                  markStepDone(publishRegistryStep(target)),
            ),
          );

          await _commitLockFileIfChanged(
            directory: directory,
            ggLog: ggLog,
            hashBefore: hashBeforePubDev,
            verbose: isVerbose,
          );
        }
      }
    }

    // Step 9b: Registries take a while to make a fresh upload visible. Wait
    // until the version appears on pub.dev/npm — announced with a status
    // url, reporting progress and bounded by a timeout instead of hanging.
    // Idempotent (returns immediately once the version is visible), so it
    // also runs on resumed runs; packages that publish to no registry are
    // skipped inside. Nothing was uploaded in a merge-only run, so there is
    // nothing to wait for. A caller that waits itself, later and for several
    // packages at once, turns the wait off — the tag below needs git only.
    if (!isMergeOnly && (waitUntilPublished ?? true)) {
      await _waitUntilPublished.get(directory: directory, ggLog: ggLog);
    }

    // Step 10: Tag the release and push the tags. The tag has to sit on the
    // release commit of the default branch — the merge step brought local
    // main up to date, so switch over, tag, push the tags and return to the
    // feature branch below. A merge-only run marks no release, so it
    // creates no tag — and has none to push.
    if (!isMergeOnly) {
      await _checkoutDefaultBranch(directory);
      if (!progress.isStepDone('tag')) {
        await _publishGit(directory: directory, ggLog: ggLog);
        await markStepDone('tag');
      }
      await _doPush.gitPush(directory: directory, force: false, pushTags: true);
    }

    // Step 11: Back to the feature branch — work on the ticket continues
    // there, not on the default branch the release ended up on.
    await _checkoutFeatureBranch(directory, featureBranch);

    // Reactivate the overrides the publish had to remove, so the repository
    // resolves its dependencies against the sibling checkouts of its ticket
    // workspace again.
    if (restorePubspecOverrides(directory)) {
      ggLog(
        cDetail(
          'Restored ${NoPubspecOverrides.fileName} from '
          '$pubspecOverridesBackupPath.',
        ),
      );
    }

    // Step 12: Delete the feature branch. The decision was resolved up
    // front (Step 4). Idempotent instead of tracked: a resumed multi-flow
    // run re-pushes the branch before delegating here, so the deletion
    // must re-run — and deleting an already-gone remote ref (e.g. removed
    // by the provider after a pull-request merge) is tolerated inside
    // _deleteFeatureBranch.
    if (resolvedDelete) {
      await _deleteFeatureBranch(
        directory: directory,
        branchName: featureBranch,
        verbose: isVerbose,
      );
    }

    // Step 13: Fully published — the run state has served its purpose. The
    // config file went before the merge; a legacy leftover goes here so an
    // upgraded ticket does not keep a file nobody reads any more.
    discardProgress();
    if (configFile.existsSync()) {
      configFile.deleteSync();
    }
  }

  final Publish _publishToPubDev;
  final SyncHybridVersions _syncHybridVersions;
  final DoUpgradeDeps _upgradeDeps;
  final CanPublish _canPublish;
  final GgState _state;
  final AddVersionTag _addVersionTag;
  final AddTypeScriptVersionTag _addTypeScriptVersionTag;
  final AddGitOnlyVersionTag _addGitOnlyVersionTag;
  final RemoveVersionTag _removeVersionTag;
  final DoPush _doPush;
  final GgSystemCommit _systemCommit;
  final DidCommit _didCommit;
  final PrepareNextVersion _prepareNextVersion;
  final FromPubspec _fromPubspec;
  final changelog.Release _releaseChangelog;
  final changelog.HasVersion _hasVersion;
  final PublishTo _publishTo;
  final MergeFlow _mergeFlow;

  /// The [MergeFlow] that merges into the default branch.
  MergeFlow get mergeFlow => _mergeFlow;
  PublishedVersion? _publishedVersion;
  final GgProcessWrapper _processWrapper;
  final GitRetry _gitRetry;
  final LocalBranch _localBranch;
  final ConfirmDeleteFeatureBranch _confirmDeleteFeatureBranch;
  final DoConfigurePublish _configurePublish;
  final EnsurePublishConfigIgnored _ensureIgnored;
  final WaitUntilPublished _waitUntilPublished;
  final ReleaseMergeGuard _releaseMergeGuard;
  final HeadHash _headHash;

  /// Resolves the default branch — what the remote declares as `origin/HEAD`,
  /// else a local `main`/`master`. The same resolver the merge flow uses, so
  /// the push, the checkout and the tag land on the branch the merge
  /// targeted.
  final MainBranch _mainBranch;

  /// Runs the build and the tests before an npm upload.
  final NpmPrepublish _npmPrepublish;

  /// The pre-resolved version increment and release channel of the run in
  /// a directory; always set before the steps of that run start.
  ///
  /// Kept per directory and not in two fields of the command: one instance
  /// may publish several repositories at the same time, and each run has to
  /// read its own answers.
  final Map<String, ({String? increment, String channel})> _resolved = {};

  /// The file »gg multi do add« writes when it replaces a repo's publish
  /// target with »none« for the duration of a ticket.
  ///
  /// A checkout made before the files inside `.gg` were unhidden still carries
  /// the dot-prefixed name. The guard below has to see it too — otherwise a
  /// standalone publish of such a ticket repo would silently release the
  /// suppressed manifest.
  static File publishToBackupFile(Directory directory) {
    const name = 'gg_localize_refs_publish_to_backup.json';
    final file = File(join(directory.path, '.gg', name));
    if (file.existsSync()) {
      return file;
    }

    final legacy = File(join(directory.path, '.gg', '.$name'));
    return legacy.existsSync() ? legacy : file;
  }

  /// Throws when the manifest's publish target was replaced by the ticket
  /// tooling. `gg multi do add` sets `publish_to: none` in every ticket repo
  /// and remembers the original value; `gg multi do publish` restores it
  /// before publishing. A standalone `gg do publish` does not — it would
  /// skip the registry upload and merge the suppressed `publish_to: none`
  /// into the main branch, breaking the released package.
  void _throwIfPublishTargetIsSuppressed(Directory directory) {
    final backup = publishToBackupFile(directory);
    if (!backup.existsSync()) {
      return;
    }

    final Map<String, dynamic> content;
    try {
      content = jsonDecode(backup.readAsStringSync()) as Map<String, dynamic>;
      // coverage:ignore-start
    } catch (_) {
      // An unreadable backup must not block a publish.
      return;
      // coverage:ignore-end
    }

    // The backed-up value is what the package publishes to outside the
    // ticket; »null« means the default (pub.dev). Only a genuinely private
    // package has »none« there — that one may be published as-is.
    final original = content['publish_to_original'] as String?;
    if (original == 'none') {
      return;
    }

    throw Exception(
      cError(
        'This repository is part of a ticket workspace: its publish target is '
        'temporarily set to "none" (${backup.path}). Publishing it directly '
        'would skip the registry upload and merge "publish_to: none" into the '
        'main branch. Publish the ticket with "gg multi do publish" instead, '
        'which restores the publish target first.',
      ),
    );
  }

  /// Returns true when the current version is already visible on the
  /// registry, i.e. publishing it again is obsolete.
  Future<bool> _versionAlreadyPublishedOn({
    required PublishTarget target,
    required Directory directory,
    required GgLog ggLog,
  }) async {
    // Read the version from the manifest that describes THIS registry. The
    // two are equal after the reconciliation, but reading the right one keeps
    // the check honest if a manual edit broke that.
    final currentVersion = await _manifestVersion(directory, target);

    try {
      // Prereleases never become the registry's "latest" version, so they
      // must be looked up in the full version list instead.
      if (currentVersion.preRelease.isNotEmpty) {
        // The null case is defensive: registryVersionsFor answers null only
        // for a registry the package does not publish to, and this is called
        // for its own targets.
        final allVersions =
            await _publishedVersion!.registryVersionsFor(
              target: target,
              directory: directory,
            ) ??
            const <Version>[]; // coverage:ignore-line
        return allVersions.contains(currentVersion);
      }

      final publishedVersion = await _publishedVersion!.latestVersionFor(
        target: target,
        directory: directory,
        ggLog: <String>[].add,
      );

      return currentVersion == publishedVersion;
      // coverage:ignore-start
    } catch (e) {
      ggLog(cError('$e'));
      ggLog(cDetail('Package probably not published on ${target.id}'));

      return false;
    }
    // coverage:ignore-end
  }

  /// Commits the manifests the hybrid reconciliation rewrote.
  ///
  /// The hash is transplanted the way `_addNextVersion` does it, so the check
  /// results recorded before the sync stay valid — otherwise `can publish`
  /// would re-run every check on a purely mechanical edit.
  Future<void> _commitVersionSync({
    required Directory directory,
    required GgLog ggLog,
    required Version version,
  }) async {
    // A resumed run finds the sync already committed; the system commit
    // reports »nothing to do« instead of throwing.
    await _commitKeepingHash(
      directory: directory,
      ggLog: ggLog,
      edit: () async => '${ggCommitPrefix}Sync manifest versions to $version',
    );
  }

  /// Prepare the next version and release the changelog.
  Future<void> _prepareVersion({
    required Directory directory,
    required GgLog ggLog,
    required GgLog noLog,
  }) async {
    await _addNextVersion(directory, ggLog);

    // CHANGELOG.md release is Dart/Flutter only; TS uses manifest versioning.
    if (await _supportsChangeLog(directory)) {
      await _prepareChangelog(
        directory: directory,
        ggLog: noLog,
        reportLog: ggLog,
      );
    }
  }

  /// Uploads to the registries in [targets]. Only called from the registry
  /// step for the targets that are still open — registry-less packages are
  /// announced and skipped there.
  ///
  /// [onPublished] is awaited after each registry accepted the upload, which
  /// is what makes a partial failure resumable.
  Future<void> _publishToPubDevIfNeeded({
    required Directory directory,
    required GgLog ggLog,
    required bool? askBeforePublishing,
    required Set<PublishTarget> targets,
    required bool ignoreNpmScripts,
    required Future<void> Function(PublishTarget target) onPublished,
  }) async {
    final shouldAskBeforePublishing = await _shouldAskBeforePublishing(
      directory,
      ggLog,
      askBeforePublishing,
    );

    await _publishToPubDev.exec(
      directory: directory,
      ggLog: ggLog,
      askBeforePublishing: shouldAskBeforePublishing,
      targets: targets,
      onPublished: onPublished,
      ignoreNpmScripts: ignoreNpmScripts,
    );
  }

  /// Performs the merge. With [viaPullRequest] this merges through an
  /// auto-merge pull request and waits until it is merged; otherwise it does
  /// a local merge into the default branch. [deleteSourceBranch] lets the
  /// provider delete the feature branch when it completes the pull request.
  ///
  /// The merge logs stay visible in non-verbose mode too: the pull-request
  /// flow can block for minutes (provider CI + automerge), and without the
  /// »Waiting for pull request to be merged« progress messages the publish
  /// looks like it is hanging.
  Future<void> _merge({
    required Directory directory,
    required String? message,
    required bool verbose,
    required bool viaPullRequest,
    required bool deleteSourceBranch,
  }) async {
    if (viaPullRequest) {
      ggLog(
        darkGray(
          'Merging into the default branch via auto-merge pull request…',
        ),
      );
    }

    await _mergeFlow.get(
      directory: directory,
      ggLog: ggLog,
      automerge: false,
      local: !viaPullRequest,
      message: message,
      verbose: verbose,
      viaPullRequest: viaPullRequest,
      deleteSourceBranch: deleteSourceBranch,
    );
  }

  /// Returns whether the pull-request flow is possible: the git provider of
  /// `origin` must support it (GitHub or Azure DevOps). A missing remote or
  /// an unsupported provider (e.g. a self-hosted GitLab) falls back to the
  /// local merge with a warning instead of failing the publish.
  Future<bool> _pullRequestFlowSupported(Directory directory) async {
    final url = await gg_merge.readOriginUrl(
      directory: directory,
      processWrapper: _processWrapper,
    );
    if (url == null) {
      ggLog(
        cWarn(
          'No remote "origin" found — falling back to a local merge '
          'instead of a pull request.',
        ),
      );
      return false;
    }
    if (gg_merge.providerFromRemoteUrl(url) == null) {
      ggLog(
        cWarn(
          'The git provider of "$url" does not support the pull-request '
          'flow — falling back to a local merge.',
        ),
      );
      return false;
    }
    return true;
  }

  /// The name of the repository's default branch: the branch the remote
  /// declares as `origin/HEAD` — `develop`, say — else a local `main` or
  /// `master`. It is the branch the merge step released into, so it is also
  /// the branch to push, to check out and to tag.
  ///
  /// A repository without a default branch cannot be released: the merge
  /// would have had no target, and a silent skip here used to leave the
  /// release unpushed and the tag on the feature branch. So this throws.
  Future<String> _defaultBranchName(Directory directory) async {
    try {
      return await _mainBranch.get(directory: directory, ggLog: <String>[].add);
    } on ArgumentError catch (e) {
      throw Exception(
        cError(
          'No default branch found in ${directory.path}: ${e.message} '
          'Declare it with "git remote set-head origin --auto" or create '
          'a "main" branch.',
        ),
      );
    }
  }

  /// Pushes the local default branch to origin as a bare ref — WITHOUT
  /// checking it out, so no editor tooling ever sees an old default-branch
  /// state in
  /// the worktree. Used by the local merge flow, whose squash commit exists
  /// only locally until this push. Idempotent: an already-pushed ref is a
  /// no-op ("Everything up-to-date").
  Future<void> _pushDefaultBranchRef(Directory directory) async {
    final branch = await _defaultBranchName(directory);

    final result = await _gitRetry.run(
      () => _processWrapper.run('git', [
        'push',
        'origin',
        branch,
      ], workingDirectory: directory.path),
      ggLog: ggLog,
      description: 'git push origin $branch',
    );
    if (result.exitCode != 0) {
      throw Exception(
        cError('git push origin $branch failed: ${result.stderr}'),
      );
    }
    ggLog(cDetail('✓ Pushed $branch.'));
  }

  /// Checks out the default branch (see [_defaultBranchName]): the release
  /// commit to tag lives there, not on the feature branch HEAD may be on.
  /// The only place of the whole publish that checks the default branch
  /// out — and it runs after the merge, so the worktree switches to content
  /// that is identical to the feature branch, never to an old default-branch
  /// state.
  Future<void> _checkoutDefaultBranch(Directory directory) async {
    final candidate = await _defaultBranchName(directory);
    final current = await _localBranch.get(
      directory: directory,
      ggLog: <String>[].add,
    );
    if (current == candidate) {
      return;
    }
    final checkout = await _processWrapper.run('git', [
      'checkout',
      candidate,
    ], workingDirectory: directory.path);
    if (checkout.exitCode != 0) {
      throw Exception(
        cError('git checkout $candidate failed: ${checkout.stderr}'),
      );
    }
    ggLog(cDetail('Checked out $candidate.'));
  }

  /// Checks out the feature branch [branchName] again. The merge and the tag
  /// step leave HEAD on the default branch, but the registry upload and the
  /// state the user continues working on belong to the feature branch. A
  /// no-op when HEAD is already there.
  Future<void> _checkoutFeatureBranch(
    Directory directory,
    String branchName,
  ) async {
    final current = await _localBranch.get(
      directory: directory,
      ggLog: <String>[].add,
    );
    if (current == branchName) {
      return;
    }
    final checkout = await _processWrapper.run('git', [
      'checkout',
      branchName,
    ], workingDirectory: directory.path);
    if (checkout.exitCode != 0) {
      throw Exception(
        cError('git checkout $branchName failed: ${checkout.stderr}'),
      );
    }
    ggLog(cDetail('Checked out $branchName.'));
  }

  /// Adds the version tag for [directory] so `do_push --tags` carries it.
  /// Dart uses `AddVersionTag` (pubspec ↔ CHANGELOG); TS reads
  /// `package.json` via [AddTypeScriptVersionTag] — required for `#semver:`.
  ///
  /// A tag left behind by a publish that failed after tagging is removed first
  /// (locally and on the remote): it points at a commit this run replaced, so
  /// re-adding it would either be refused (`must be greater ...`) or leave the
  /// release tagged on an abandoned commit. Only a tag that was really removed
  /// is reported — the normal publish must not log a line for a tag that was
  /// never there.
  Future<void> _publishGit({
    required Directory directory,
    required GgLog ggLog,
  }) async {
    await _removeVersionTagOf(directory: directory, ggLog: ggLog);

    // One tag covers both registries of a hybrid: the manifests are
    // reconciled before the bump and bumped in lock-step. A manual edit that
    // broke that would otherwise tag the release with one side's version and
    // silently mislabel the other.
    if (await hybridVersionsDiffer(directory)) {
      throw Exception(
        cError(
          'pubspec.yaml and package.json carry different versions — '
          'refusing to tag the release.',
        ),
      );
    }

    if (await _supportsChangeLog(directory)) {
      // AddVersionTag enforces pubspec == CHANGELOG, which is exactly what a
      // package with a pub.dev page needs.
      await _addVersionTag.exec(
        directory: directory,
        ggLog: (msg) => ggLog(_done(msg)),
      );
      return;
    }
    final type = checkProjectType(directory);
    if (type == ProjectType.typescript) {
      // npm-only, including an npm-only hybrid: tag from package.json.
      // ggLog with the dark `✓` prefix is bound at construction time.
      await _addTypeScriptVersionTag.exec(directory: directory);
      return;
    }
    if (type == ProjectType.none) {
      // No manifest: the version lives in git tags only. The increment and
      // channel are always resolved before the steps run and survive a
      // resume via the runtime .gg/gg-publish.json.
      await _addGitOnlyVersionTag.exec(
        directory: directory,
        increment: parseVersionIncrement(_resolved[directory.path]!.increment!),
        channel: parseReleaseChannel(_resolved[directory.path]!.channel),
      );
    }
  }

  /// Throws when origin already has the tag of the version about to be
  /// released. Deletes nothing — the tag may be somebody else's.
  Future<void> _throwIfVersionIsTaggedOnOrigin({
    required Directory directory,
    required GgLog ggLog,
  }) async {
    final version = await _removeVersionTag.tagOnOrigin(
      directory: directory,
      ggLog: ggLog,
    );
    if (version == null) {
      return;
    }

    ggLog(
      cDetail(
        '✗ Origin already has the tag $version, but no registry has '
        'version $version.\n'
        'Either delete the tag on origin (Azure DevOps: Git permission '
        '»Force push«) and resume with "gg do publish --continue", or choose '
        'the next free version with "gg do publish --restart".',
      ),
    );
    throw Exception(cError('Version $version is already tagged on origin.'));
  }

  /// Removes the tag of the version about to be released, locally and on
  /// origin. Only a tag that was really removed is reported — the normal
  /// publish must not log a line for a tag that was never there. A failure
  /// is logged in full, since it names what the user has to do.
  Future<void> _removeVersionTagOf({
    required Directory directory,
    required GgLog ggLog,
  }) async {
    final messages = <String>[];
    final bool tagRemoved;
    try {
      tagRemoved = await _removeVersionTag.get(
        directory: directory,
        ggLog: messages.add,
      );
    } catch (_) {
      messages.forEach(ggLog);
      rethrow;
    }
    if (tagRemoved) {
      for (final message in messages) {
        ggLog(_done(message));
      }
    }
  }

  /// Prepare the changelog for release and commit the result.
  ///
  /// [ggLog] receives the step's own chatter (silenced by the caller),
  /// [reportLog] the messages the user has to see.
  Future<void> _prepareChangelog({
    required Directory directory,
    required GgLog ggLog,
    required GgLog reportLog,
  }) async {
    // The changelog release is a no-op once the version already has a
    // section in CHANGELOG.md — a run that bumped the version and released
    // the changelog but died before the registry upload reaches exactly that
    // state. The system commit reports »nothing to do« instead of throwing,
    // so the repair run gets past the step that is already done.
    final result = await _commitKeepingHash(
      directory: directory,
      ggLog: ggLog,
      ammendWhenNotPushed: true,
      edit: () async {
        await _releaseChangelog.exec(directory: directory, ggLog: ggLog);
        return '${ggCommitPrefix}Prepare changelog for release';
      },
    );
    if (!result.systemCommitCreated) {
      reportLog('The changelog is already released — nothing to commit.');
    }
  }

  /// Increases the version according to the selected increment.
  Future<void> _addNextVersion(Directory directory, GgLog ggLog) async {
    if (!_shouldIncreaseVersion) {
      return;
    }

    // Without a manifest there is no file to bump — the next version is
    // created as a git tag in the tag step instead.
    if (checkProjectType(directory) == ProjectType.none) {
      ggLog(
        'Git-only project — the next version is created as a git tag '
        'in the tag step.',
      );
      return;
    }

    late Version newVersion;
    // When resuming after a failed publish, the version is already bumped
    // and committed, so there is nothing left to commit — the system commit
    // reports that instead of throwing, which keeps »do publish« idempotent.
    final result = await _commitKeepingHash(
      directory: directory,
      ggLog: ggLog,
      edit: () async {
        await _bumpVersion(directory, ggLog);
        newVersion = await _fromPubspec.fromDirectory(directory: directory);
        return '${ggCommitPrefix}Finish development of version $newVersion';
      },
    );
    if (!result.systemCommitCreated) {
      ggLog('Version $newVersion is already prepared — nothing to commit.');
    }
  }

  // ...........................................................................
  /// Writes the next version into the manifest, refusing when CHANGELOG.md
  /// already has a section for it.
  Future<void> _bumpVersion(Directory directory, GgLog ggLog) async {
    final currentVersion = await _currentVersionForIncrementSelection(
      directory: directory,
      ggLog: ggLog,
    );

    // The increment and channel are always resolved before the steps run
    // (parameters, --config, runtime file or `do configure-publish`).
    final resolved = _resolved[directory.path]!;
    final increment = parseVersionIncrement(resolved.increment!);
    final releaseChannel = parseReleaseChannel(resolved.channel);

    // A git merge can carry the next version's section into CHANGELOG.md
    // before it is released (gg sets »CHANGELOG.md merge=union«). Publishing
    // over such a section would silently swallow the »## Unreleased« entries.
    // Refuse right after the registry was asked, before anything is written.
    if (await _supportsChangeLog(directory)) {
      await _throwIfNextVersionIsAlreadyInChangelog(
        directory: directory,
        ggLog: ggLog,
        increment: increment,
        channel: releaseChannel,
        publishedVersion: currentVersion,
      );
    }

    await _prepareNextVersion.exec(
      directory: directory,
      ggLog: ggLog,
      increment: increment,
      channel: releaseChannel,
      publishedVersion: currentVersion,
    );
  }

  // ...........................................................................
  /// Runs [edit], carries the recorded check results over to what it changed
  /// and commits that with the message [edit] returns. The commit's result
  /// tells whether there was anything to commit.
  Future<GgSystemCommitResult> _commitKeepingHash({
    required Directory directory,
    required GgLog ggLog,
    required Future<String> Function() edit,
    bool ammendWhenNotPushed = false,
  }) async {
    final hashBefore = await _state.currentHash(
      directory: directory,
      ggLog: ggLog,
    );
    final message = await edit();
    await _state.updateHash(hash: hashBefore, directory: directory);
    return _systemCommit.commit(
      ggLog: ggLog,
      directory: directory,
      message: message,
      ammendWhenNotPushed: ammendWhenNotPushed,
    );
  }

  /// Throws when the version about to be published already has a section in
  /// CHANGELOG.md and continuing would cause harm.
  ///
  /// Harm means: the »## Unreleased« section still contains entries that the
  /// skipped changelog release would silently swallow, or the version in
  /// pubspec.yaml does not match the version about to be published. A fully
  /// prepared state — pubspec.yaml carries the next version and no unreleased
  /// entries exist — passes silently, so »--restart« and runs that lost their
  /// »./.gg/gg-publish.json« can resume a failed publish.
  Future<void> _throwIfNextVersionIsAlreadyInChangelog({
    required Directory directory,
    required GgLog ggLog,
    required VersionIncrement increment,
    required ReleaseChannel channel,
    required Version publishedVersion,
  }) async {
    final next = await _prepareNextVersion.nextVersion(
      directory: directory,
      ggLog: <String>[].add,
      increment: increment,
      channel: channel,
      publishedVersion: publishedVersion,
    );

    final isInChangelog = await _hasVersion.get(
      directory: directory,
      ggLog: <String>[].add,
      version: next,
    );
    if (!isInChangelog) {
      return;
    }

    final unreleasedHasEntries = await _hasVersion.unreleasedHasEntries(
      directory: directory,
      ggLog: <String>[].add,
    );
    final pubspecVersion = await _fromPubspec.fromDirectory(
      directory: directory,
    );
    if (!unreleasedHasEntries && pubspecVersion == next) {
      return;
    }

    ggLog(
      cError(
        'The next version »$next« is already in ${cPath('./CHANGELOG.md')} '
        '— probably a git merge carried it in.',
      ),
    );
    if (unreleasedHasEntries) {
      ggLog(
        cError(
          'Publishing now would lose the entries still sitting in '
          '»## Unreleased«.',
        ),
      );
    }
    if (pubspecVersion != next) {
      ggLog(
        cError(
          'Additionally the version in ${cPath('./pubspec.yaml')} '
          '(»$pubspecVersion«) does not match »$next«.',
        ),
      );
    }
    ggLog(
      cAction(
        'Please fix ${cPath('./CHANGELOG.md')}: move the »## Unreleased« '
        'entries into the »## $next« section or remove the premature '
        '»## $next« section. Then run ${cCmd('gg do publish')} again.',
      ),
    );

    throw Exception(
      cError('CHANGELOG.md already contains the version »$next«.'),
    );
  }

  /// Resolve the version used as baseline for selecting the next increment.
  Future<Version> _currentVersionForIncrementSelection({
    required Directory directory,
    required GgLog ggLog,
  }) async {
    final publishedVersion = await _publishedVersion!.get(
      ggLog: ggLog,
      directory: directory,
    );

    if (publishedVersion != Version(0, 0, 0)) {
      return publishedVersion;
    }

    return _fromPubspec.fromDirectory(directory: directory);
  }

  /// Returns whether publishing confirmation should be shown.
  ///
  /// A package that is not on its registry yet is published like any other:
  /// asking for a confirmation flag was a dead end — the message named
  /// »gg do push --ask-before-publishing«, an option that command does not
  /// have — and the first upload has its own gate in gg_publish's [Publish],
  /// which walks the user through the manual first release.
  Future<bool> _shouldAskBeforePublishing(
    Directory directory,
    GgLog ggLog,
    bool? askBeforePublishing,
  ) async {
    askBeforePublishing ??= _askBeforePublishingFromParam;

    // A package without a public registry is never uploaded, so there is
    // nothing to confirm.
    final targets = await _publishTo.targets(directory);
    if (targets.isEmpty) {
      return false;
    }

    return askBeforePublishing;
  }

  /// Commits the lock file if it was modified during publishing.
  /// Lock file name is resolved per project type via the language catalog.
  Future<void> _commitLockFileIfChanged({
    required Directory directory,
    required GgLog ggLog,
    required int hashBefore,
    required bool verbose,
  }) async {
    // A hybrid carries a lock file per ecosystem, and the publish can touch
    // either of them.
    final lockFiles = <String>[
      if (File('${directory.path}/pubspec.yaml').existsSync()) 'pubspec.lock',
      if (File('${directory.path}/package.json').existsSync())
        detectTypeScriptPackageManager(directory).lockFile,
    ];

    final changed = <String>[];
    for (final lockFile in lockFiles) {
      final result = await _runProcess(
        'git',
        ['status', '--porcelain', lockFile],
        directory: directory,
        ggLog: ggLog,
        verbose: verbose,
      );
      if (result.stdout.toString().trim().isNotEmpty) {
        changed.add(lockFile);
      }
    }

    if (changed.isEmpty) {
      return;
    }

    await _state.updateHash(hash: hashBefore, directory: directory);

    // The lock files were determined above — hand them over as the pathspec
    // so the commit really contains what its message names.
    await _systemCommit.commit(
      ggLog: ggLog,
      directory: directory,
      message: '${ggCommitPrefix}Update ${changed.join(', ')}',
      paths: changed,
      ammendWhenNotPushed: true,
    );
  }

  /// Whether [directory] uses the Dart/Flutter CHANGELOG.md based versioning
  /// flow. npm-only and manifest-less projects use a registry/manifest flow.
  ///
  /// A package without a `pubspec.yaml` never has it, and a plain Dart or
  /// Flutter package always does — a `publish_to: none` one included, whose
  /// CHANGELOG is still the human-facing release history.
  ///
  /// Only a *hybrid* is decided by its publish target: it used to resolve to
  /// TypeScript wholesale, so its CHANGELOG.md was never released. One that
  /// publishes to pub.dev now gets the Dart flow, because pub.dev shows the
  /// CHANGELOG on the package page and pana scores it. An npm-only hybrid
  /// keeps the TypeScript flow — it has no pub.dev page to fill.
  Future<bool> _supportsChangeLog(Directory directory) async {
    if (!detectProjectType(directory).isDartFamily) {
      return false;
    }
    if (!isHybridProject(directory)) {
      return true;
    }
    final targets = await _publishTo.targets(directory);
    return targets.contains(PublishTarget.pubDev);
  }

  /// Deletes the provided feature branch on the remote. Idempotent: the
  /// remote ref is looked up first, so a branch that is already gone (a
  /// resumed run, or a pull-request merge that deleted the source branch)
  /// is silently skipped instead of producing a misleading warning.
  Future<void> _deleteFeatureBranch({
    required Directory directory,
    required String branchName,
    required bool verbose,
  }) async {
    if (!await _remoteBranchExists(
      directory: directory,
      branchName: branchName,
      verbose: verbose,
    )) {
      return;
    }

    final result = await _gitRetry.run(
      () => _runProcess(
        'git',
        <String>['push', 'origin', '--delete', branchName],
        directory: directory,
        ggLog: ggLog,
        verbose: verbose,
      ),
      ggLog: ggLog,
      description: 'git push origin --delete $branchName',
    );

    if (result.exitCode != 0) {
      final stderr = result.stderr.toString();
      if (stderr.contains('remote ref does not exist')) {
        ggLog(
          cDetail('Remote feature branch $branchName was already deleted.'),
        );
        return;
      }
      throw Exception(
        cError('git push origin --delete $branchName failed: $stderr'),
      );
    }

    ggLog(cDetail('✓ Deleted remote feature branch $branchName.'));
  }

  /// Throws when [directory] still redirects dependencies to local working
  /// copies. A merge-only run does not release the package, so such a
  /// reference would never become resolvable for anyone but the developer who
  /// merged it — the main branch would carry a package nobody can build.
  void _throwIfRefsAreLocalized(Directory directory) {
    if (!NoPubspecOverrides.hasLocalizedRefs(directory)) {
      return;
    }

    throw Exception(
      cError(
        [
          'Project depends on other local projects. ',
          'Just merging is not possible.',
          '  - Either run ${cCmd('gg do publish')} ',
          '  - Or publish anyway adding ${cCmd('--force')} option.',
        ].join(('\n')),
      ),
    );
  }

  /// Deletes a `pubspec_overrides.yaml` left over from local development, so
  /// the package is published against the versions on pub.dev instead of the
  /// developer's working copies. Does nothing when there is none.
  ///
  /// The file is saved to [pubspecOverridesBackupPath] first: the end of the
  /// publish restores it once the release is through and the feature branch
  /// is checked out again, so the repository keeps resolving against its
  /// sibling checkouts after the publish.
  void _deletePubspecOverrides({
    required Directory directory,
    required GgLog ggLog,
  }) {
    final file = File(join(directory.path, NoPubspecOverrides.fileName));
    if (!file.existsSync()) {
      return;
    }

    backupPubspecOverrides(directory);
    file.deleteSync();
    ggLog(
      cDetail(
        'Saved ${NoPubspecOverrides.fileName} to '
        '$pubspecOverridesBackupPath and deleted it.',
      ),
    );
  }

  /// Returns whether [branchName] still exists on the remote. A failing
  /// lookup (no network, no remote) is treated as »exists« so the actual
  /// delete decides and reports the real error.
  Future<bool> _remoteBranchExists({
    required Directory directory,
    required String branchName,
    required bool verbose,
  }) async {
    final result = await _runProcess(
      'git',
      <String>['ls-remote', '--heads', 'origin', branchName],
      directory: directory,
      ggLog: ggLog,
      verbose: verbose,
    );

    if (result.exitCode != 0) {
      return true;
    }

    return result.stdout.toString().trim().isNotEmpty;
  }

  // ...........................................................................
  /// The version the manifest of [target] carries.
  static Future<Version> _manifestVersion(
    Directory directory,
    PublishTarget target,
  ) async {
    final catalog = await LanguageCatalog.load();
    return target.manifestIn(directory, catalog).readVersion();
  }

  // ...........................................................................
  /// Moves the »## Unreleased« entries of commits added after the release
  /// merge into the released version's section — they belong to it now.
  /// Committed like the changelog release, keeping the recorded states.
  Future<void> _moveUnreleasedChanges(Directory directory) async {
    final file = File(join(directory.path, 'CHANGELOG.md'));
    final version = await _fromPubspec.fromDirectory(directory: directory);
    final changelog = file.readAsStringSync();
    final moved = moveUnreleasedChanges(changelog, version: version);
    if (moved == changelog) {
      return;
    }

    await _commitKeepingHash(
      directory: directory,
      ggLog: <String>[].add,
      edit: () async {
        file.writeAsStringSync(moved);
        return '${ggCommitPrefix}Add the changes after the release merge to '
            '$version';
      },
    );
    ggLog(
      cDetail(
        'Moved the »## Unreleased« entries of CHANGELOG.md into '
        '»## $version«.',
      ),
    );
  }

  /// Wrapper around `_processWrapper.run` that prints the command in verbose
  /// mode.
  Future<ProcessResult> _runProcess(
    String executable,
    List<String> arguments, {
    required Directory directory,
    required GgLog ggLog,
    required bool verbose,
  }) {
    if (verbose) {
      ggLog('\$ $executable ${arguments.join(' ')}');
    }
    return _processWrapper.run(
      executable,
      arguments,
      workingDirectory: directory.path,
    );
  }

  bool get _verboseFromArgs => argResults?['verbose'] as bool? ?? false;

  bool get _askBeforePublishingFromParam =>
      argResults?['ask-before-publishing'] as bool? ?? true;

  bool get _shouldIncreaseVersion =>
      argResults?['increase-version'] as bool? ?? true;

  bool get _deleteFeatureBranchFromArgs =>
      argResults?['delete-feature-branch'] as bool? ?? false;

  bool get _deleteFeatureBranchWasProvided =>
      argResults?.wasParsed('delete-feature-branch') ?? false;

  bool get _prFromArgs => argResults?['pr'] as bool? ?? true;

  bool get _mergeOnlyFromArgs => argResults?['merge-only'] as bool? ?? false;

  bool get _forceFromArgs => argResults?['force'] as bool? ?? false;

  bool get _panaFromArgs => argResults?[panaOption] as bool? ?? true;

  bool get _upgradeFromArgs => argResults?['upgrade'] as bool? ?? false;

  bool get _prWasProvided => argResults?.wasParsed('pr') ?? false;

  String? get _messageFromArgs => argResults?['message'] as String?;

  String? get _channelFromArgs => argResults?['channel'] as String?;

  void _addArgs() {
    argParser.addFlag(
      'ask-before-publishing',
      abbr: 'a',
      help: 'Ask for confirmation before publishing to pub.dev.',
      defaultsTo: true,
      negatable: true,
    );

    argParser.addFlag(
      'increase-version',
      abbr: 'c',
      help: 'Increase version after publishing.',
      defaultsTo: true,
      negatable: true,
    );

    argParser.addFlag(
      'delete-feature-branch',
      help: 'Delete the feature branch on origin',
      defaultsTo: true,
      negatable: true,
    );

    argParser.addFlag(
      panaOption,
      help: 'Run »dart run pana« as part of »can publish«.',
      defaultsTo: true,
      negatable: true,
    );

    argParser.addFlag(
      'upgrade',
      help: 'Upgrade and tighten the dependencies before publishing.',
      defaultsTo: false,
      negatable: true,
    );

    argParser.addFlag(
      'pr',
      help: 'Merge via auto-merge pull request (default)',
      defaultsTo: true,
      negatable: true,
    );

    argParser.addOption(
      'message',
      abbr: 'm',
      help: 'The message of the final merge commit',
    );

    argParser.addOption(
      'config',
      help: 'Path to a .gg-publish.json to publish with',
    );

    argParser.addOption(
      'channel',
      help: 'The release channel: stable or rc',
      allowed: allowedReleaseChannels,
    );

    argParser.addFlag(
      'continue',
      help: 'Resume a failed publish where it stopped',
      defaultsTo: false,
      negatable: false,
    );

    argParser.addFlag(
      'restart',
      help: 'Discard the saved config and configure again',
      defaultsTo: false,
      negatable: true,
    );

    argParser.addFlag(
      'merge-only',
      help: 'Merge without releasing: no version bump, no tag.',
      defaultsTo: false,
      negatable: false,
    );

    argParser.addFlag(
      'force',
      help: 'Merge although local refs are still in place.',
      defaultsTo: false,
      negatable: false,
    );

    argParser.addFlag(
      'verbose',
      abbr: 'v',
      help: 'Prints each executed command before running it.',
      defaultsTo: false,
      negatable: false,
    );
  }

  // ...........................................................................
  /// The message of the commit that records the upgrade. It names
  /// »--major-versions« only when the repository's `.gg/gg_rc` allows
  /// crossing majors — the setting the upgrade itself followed.
  static String _upgradeCommitMessage(Directory directory) {
    final majors = DoUpgradeDeps.effectiveMajorVersions(directory);
    final flag = majors ? '--major-versions ' : '';
    return '${ggCommitPrefix}dart pub upgrade $flag--tighten';
  }
}

/// Prefixes a finished step's [message] with a check mark and dims both.
///
/// The step messages come colored already; the colors are stripped so the
/// whole line recedes in one dark span instead of a bright mark before it.
String _done(String message) => cDetail('✓ ${rmConsoleColors(message)}');

/// Mock for [DoPublish].
class MockDoPublish extends MockDirCommand<void> implements DoPublish {}
