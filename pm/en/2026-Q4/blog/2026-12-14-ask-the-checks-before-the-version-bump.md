<!--
@license
Copyright (c) ggsuite

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Ask the checks before the version bump

## Motivation

- Before an npm upload, `NpmPrepublish` runs the tests and the build
  itself. It skips the tests when the checks passed for the current state
- It asked the checks only right before the upload, after the merge. By
  then the version bump and the changelog had changed the state, so the
  answer was always no
- So the tests ran a second time before every npm upload, for content they
  had just passed for, while the publish waited
- The tests of `DoPublish` itself were slow too: one file of 223 tests
  took 171 s

## Strategy

- Ask the checks once, before the release changes the state
- Carry the answer to the npm upload instead of asking again
- Let a caller that changed the state itself say that the tests passed
- Split the `DoPublish` tests into parts that run side by side

## NpmPrepublish takes the earlier answer

- New method `testsPassed` asks the checks whether they passed for the
  current state of a directory
- `run` takes a new parameter `testsPassedBefore`. When it is true, the
  build runs without testing and without asking the checks; the log says
  "The tests passed for the released content already"
- Without it, `run` works as before: it asks the checks and tests only
  when they did not pass
- New tests cover both paths

## DoPublish asks before the bump

- `DoPublish` asks `testsPassed` right before the merge and the version
  bump, where the checks still match the recorded state
- It only asks when an npm upload will follow: not for a merge-only
  publish, and not where `NpmPrepublish` does not apply
- A resumed run does not ask: its version may be bumped already, so the
  upload asks the checks as before
- The answer goes to `NpmPrepublish.run` as `testsPassedBefore`
- The README explains why the checks are asked before the bump

## testsPassed option

- New option `testsPassed` of `exec`, constant `testsPassedOption`
- A caller sets it when the tests passed for the released content, apart
  from what the release itself changes: the version bump, the changelog
  and the references the caller pointed at the registry
- With it, the publish does not ask the checks at all

## DoPublish tests run side by side

- The test body moved to `test/commands/do/do_publish_suite.dart`
- The enum `DoPublishPart` assigns each group to one of six files:
  `do_publish_test.dart` and `do_publish.<part>_test.dart` for `options`,
  `typescript`, `release_merge`, `resume` and `variants`
- `groupIn` and `testIn` register a group or a test only in its part
- Each test starts about 170 git processes. The time was the single
  serial file, not one slow test
- On an 18-core Mac the suite went from 171 s to 48 s, with the same 223
  tests
- `CLAUDE.md` tells where a new group goes: into the part whose topic
  fits, keeping the parts about equally long

## Dependency updates

- gg_test now counts the coverage of `do_publish.<part>_test.dart` for
  `do_publish.dart`. Without it, the split test files would not count
  for the implementation file

## Open Points

- A resumed publish cannot use the earlier answer and may still test
  again before the upload
- The parts are balanced by hand; a new group must be placed with care to
  keep them about equally long
