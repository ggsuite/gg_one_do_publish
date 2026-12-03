<!--
@license
Copyright (c) ggsuite

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Let a publish report pull requests to merge by hand

## Motivation

- `DoPublish` merges through a pull request with auto-merge by default,
  on GitHub and on Azure DevOps, and waits until the provider merged it
- Enabling auto-merge is best-effort. When the provider rejects it — the
  repo does not allow auto-merge, or a policy forbids the squash strategy
  — the pull request stays open and the publish waits for a manual merge,
  without a time limit
- Only the log said so. A program that runs a publish had to read log
  lines to learn that the publish now waits for a person, and their
  wording is made for people
- The merge step comes from `MergeFlow`, which `DoPublish` creates itself,
  so a caller had no way to pass a callback down to it

## Strategy

- Take the callback at the constructor of `DoPublish`
- Hand it to the `MergeFlow` the publish creates; gg_one_merge and
  gg_merge carry it on to the commands that open and wait for the pull
  request
- Leave a `MergeFlow` passed in as it is: it brings its own callback
- Make the flow visible, so a test can follow the callback all the way
  down

## DoPublish takes onManualMerge

- New optional parameter `onManualMerge` of type `gg_merge.OnManualMerge`
- The callback gets a `ManualMerge`: the `url` of the pull request, or null
  when the provider named none, and the `reason`
- It is called when GitHub rejects auto-merge or Azure DevOps rejects
  auto-complete, and when the publish waits for a pull request without
  auto-merge
- A caller learns about the pull request the publish now waits for, at the
  moment the publish starts waiting
- Without callback the publish works as before; `--no-pr` and the local
  merge create no pull request and never call it

## mergeFlow getter

- New getter `mergeFlow` returns the `MergeFlow` that merges into the
  default branch
- A test creates `DoPublish` with a callback and follows it:
  `mergeFlow.doMerge.mergeGit.onManualMerge` and
  `mergeFlow.waitForMerge.onManualMerge` are the same function
- `CLAUDE.md` names the callback where it describes the merge through a
  pull request; `index.jsonc` lists `OnManualMerge` among the gg_merge
  types the package uses

## Dependency updates

- gg_merge 3.11: new types `ManualMerge` (`url` or null, `reason`) and
  `OnManualMerge`. `MergeGit`, `DoMerge` and `WaitForMerge` take an
  optional `onManualMerge`
- gg_merge now also logs a rejected auto-complete on Azure DevOps with its
  reason. Before, the publish waited without saying why
- gg_one_merge 2.8: `MergeFlow(onManualMerge:)` hands the callback to the
  `DoMerge` and `WaitForMerge` it creates; new getters `doMerge` and
  `waitForMerge`

## Open Points

- The callback is not told when the pull request is merged later; the
  publish simply goes on
- The merge itself stays a human decision; the publish never merges such
  a pull request on its own
