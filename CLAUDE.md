@AGENTS.md

## Group build rules (JDe-Leon fork, branch `group`)

These are the group owner's standing rules for building and publishing the group IPA.

- **Publish from the first runner to finish (owner's rule, 2026-12-06).** `.github/workflows/group-ipa.yml`
  builds on several macOS runners at once. The FIRST runner that finishes building a commit publishes its IPA
  right away; the others see "Built from <sha7> " in the release notes and skip. Never make publishing wait for
  every runner: no separate publish job with `needs:` on the matrix, no step that waits on the other jobs.
  Keep this when editing the workflow.
- **Judge a build by the release, not the run status.** A run can show "failure" or "cancelled" (a runner got no
  capacity, or was cancelled) while one runner already published. Check the release notes of `group-latest`
  (or `<branch>-latest`) for "Built from <sha7>".
- **Where builds go.** A push to `group` publishes `group-latest`, the link the group installs:
  https://github.com/JDe-Leon/Apparition/releases/download/group-latest/Apparition-Group.ipa
  Commit and push to `group` directly, so members update from inside the app (Check for Update). Don't use
  `group-test` (owner's rule, 2026-12-08: it's extra work).
- **No local builds.** Building needs macOS and Xcode 26; use the runners. A commit that changes only docs can
  carry `[skip ci]` so it doesn't rebuild and republish the same app.
