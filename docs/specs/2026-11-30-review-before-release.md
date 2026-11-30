# Spec: a review layer before every release, weighted by what can't be undone

Status: proposal (weekly blog routine, 2026-11-30). Not built.

## What changes and why

Every merge to `main` that touches the app is a release that users receive through the
updater (`CLAUDE.md`, "Releasing: main = release"). Today a PR's checks are a release-toolchain
build and `OrtusCoreChecks` (`.github/workflows/checks.yml`). Nothing reviews the diff for
bugs before the maintainer tries the preview and merges.

The change adds three things, smallest first:

1. **A pre-PR review step for coding agents.** Before an agent opens a PR or asks to merge,
   it runs `/code-review` on its branch, at `high` for the risky paths below, fixes what it
   judges valid, and lists the findings with what it did about them in the PR description.
2. **A risk section in the PR description**, with the one Ortus-specific question that
   matters most: *can this be undone by the next release?*
3. **Risky paths in writing**, in `CLAUDE.md` (local `/code-review` reads `CLAUDE.md`, not
   `REVIEW.md`). They get a high-effort review and an explicit line in the PR saying the
   maintainer looked at them.

An automated reviewer on GitHub (the Claude Code GitHub Action, or Code Review if the plan
has it) is an optional fourth step, set out at the end. It needs a secret and a budget,
so it's the maintainer's call.

## Source principle

- *How the Claude Code team does code review* (claude.dev, 15 Oct 2026): review runs as layers
  (verification, CI, AI review, risk-based human approval, fast rollback). "The change sets
  the tier, not the author". Some paths, like the auto-updater and CI workflows, always need a
  person. The PR template asks how the change was tested and how to undo it. Turn incidents and
  reverts into an eval for the reviewer.
- *A practical guide to shipping with Claude Code* (claude.dev, 24 Nov 2026): "If you only do
  one thing from this post, review your branch before you push it." Write a rule down once a
  pattern repeats on at least 2 PRs. Local `/code-review` reads `CLAUDE.md` but not `REVIEW.md`.
  After about 3 failed attempts at the same issue, escalate instead of pushing again.

## Evidence in the current code

- **Volume.** 23 of the 50 commits on `main` landed in November. 12 PRs merged between 24 and
  27 Nov (#71–#85). Each one was a release.
- **No review on record.** #77 and #78 have no review threads. The only PR comment is the
  Vercel bot's.
- **Fix-forwards are common**, and they're the kind a reviewer reading the diff can catch:
  - #51 fixed a release-build break from #46 (`BlockedItem.all` lost main-actor isolation).
    The release-toolchain CI (#53) now catches that class.
  - #78 ("Updates never leave a broken Ortus"): the swap script ran `rm -rf` on the old app and
    then `mv`. With a read-only app folder (a non-admin account), that left an empty, "damaged"
    Ortus. A bug in the updater is the worst kind, because the fix ships through the same
    updater.
  - #77 had 27 fixes from one fresh-install test. #52, #56 and #59 are bug-fix PRs too.
- **A release can't be rolled back.** `UpdateVerification.verify(appAt:newerThan:)`
  (`Sources/OrtusCore/UpdateVerification.swift:64`) installs only bundles newer than the
  running app. A bad release is fixed only by a newer one. If the bug is in the update path
  (`UpdateInstaller.swift`, `UpdateVerification.swift`, `release.yml`, `landing/vercel.json`
  redirects, `scripts/notarize.sh`), users can be stranded on the bad version.
- **Other paths where a mistake is expensive.** These are the session lock and blocking (a
  session that can't end, or doesn't block), data that leaves the Mac (`UsageAnalytics.swift`,
  added in #83, and Slack credentials, `CredentialMigration.swift`), and the release/preview
  identity split (`BuildProfile.swift`, `build.sh`).

## The concrete change

### 1. `CLAUDE.md`: new subsection under "Checks"

```markdown
### Review before you ask to merge

Every merge is a release, and a release can only be fixed by a newer one. Before you open a PR
or ask to merge:

- Run `/code-review` on your branch (`/code-review high` if the diff touches a risky path below).
  Fix what's valid, then list each finding in the PR with what you did: fixed, or why not.
- If the same check or finding keeps failing after 3 attempts, stop and ask the maintainer.
  The approach is probably wrong.

**Risky paths** get a high-effort review and a "Risky paths touched" line in the PR:
- Updates: `Sources/OrtusCore/UpdateInstaller.swift`, `UpdateVerification.swift`,
  `.github/workflows/release.yml`, `scripts/notarize.sh`, update redirects in `landing/vercel.json`.
  A bug here can stop users from getting the fix.
- Sessions and blocking: anything that starts, ends, locks or enforces a session, and the
  browser companion (`Sources/OrtusBrowserBridge/`, `BrowserExtension/`).
- Data that leaves the Mac: `UsageAnalytics.swift`, Slack credentials, anything new that calls
  the network.
- The two identities: `BuildProfile.swift`, `build.sh`, bundle IDs.
- CI: `.github/workflows/`.
```

### 2. `CLAUDE.md`: "Pull requests: what the description covers" gets one bullet

```markdown
- **Risk and undo.** Which risky paths it touches (or "none"), the `/code-review` findings and
  what happened to each, and how it's undone: "the next release" for most changes. Say plainly
  if a mistake here could stop the next release from installing.
```

### 3. Rules from repeat findings

Nothing goes in on day one beyond the above. Once the same finding or maintainer comment shows
up on 2 PRs, add it as a one-line convention in `CLAUDE.md`, and delete rules that stop
earning their place. That's the post's bar.

### 4. Optional, the maintainer's call: a reviewer on GitHub

Add `.github/workflows/claude-review.yml` running `anthropics/claude-code-action` on
`pull_request` for the same paths as `checks.yml`, with a prompt to review for correctness
bugs only, read `CLAUDE.md`, cite file and line, report at most 5 nits, and post findings
without approving. Needs an `ANTHROPIC_API_KEY` repository secret and a monthly budget.
Start by commenting only. Don't make it a required check until a couple of weeks of findings
show it isn't noisy.

## How to verify

- **Seed eval: the reviewer on known bugs.** Before relying on step 1, check that
  `/code-review high` would have caught the bugs we know about:
  1. Check out the parent of the #78 fix commit that changes the swap behaviour, and review the
     swap script in `OrtusCore`. Expected: a finding that `rm -rf` before `mv` can leave no
     app when the move fails.
  2. Check out #46's merge commit and review `FocusView.swift`. Expected: a finding on the
     isolation of `BlockedItem.all` (CI now catches this, so it's a bonus).
  Record hit or miss for each in the PR that adds this spec. If both miss, the step still
  helps, but say so honestly in the PR.
- `swift build` and `swift run OrtusCoreChecks` are unaffected: no code changes in steps 1–3.
- After 2 weeks, count findings that led to a change against findings answered with "not a bug".
  Mostly the second means tighten the prompt or drop the step.

## Risks and what it touches

- Touches `CLAUDE.md` only (steps 1–3). Coding agents spend one extra review per PR: minutes
  and a little usage.
- Noise: an agent author fixes every nit, which means another round. The 3-attempt cap and
  "fix what's valid" keep it in check.
- This doesn't replace trying the preview. The maintainer still owns every merge.
- Step 4 adds a paid service and a secret on a public repo. Fork PRs don't get secrets, which
  is the safe default.
