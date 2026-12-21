# Spec: main only takes merged PRs with green checks, and agents can't merge or touch the installed release

Status: proposal from the weekly research routine (not approved, not built).
Source: "Rethinking Claude Code best practices", claude.dev, 16 Dec 2026
(https://claude.dev/blog/rethinking-claude-code-best-practices/).

## What changes and why

In Ortus, every push to `main` that touches the app is a release that users get
as "Update available", and the updater only installs newer builds, so a bad
release can't be rolled back, only fixed forward. Today three things stand between
an agent session and a release, and all three are sentences in `CLAUDE.md`:

- "**Merging is shipping**: get the maintainer's OK before merging." (`CLAUDE.md:26`)
- "Never run a release-identity build on the maintainer's Mac." (`CLAUDE.md:66`)
- "Never kill a copy during a session." (`CLAUDE.md:94`)

Nothing enforces them:

- `main` has no branch protection and no ruleset (`GET repos/scandolo/Ortus/branches/main`
  returns `protected: false`). Any session with push access, a cloud session in auto mode
  included, can push straight to `main` and publish a release. Auto mode can push to the
  default branch; it only blocks force pushes by default.
- `checks.yml` runs on `pull_request` with a `paths:` filter, so it can't be made a
  required check as it is: on a PR that doesn't touch those paths the check never
  reports and the PR can't merge, and GitHub counts a skipped job as passed.
- `release.yml` builds and publishes on push to `main` without running
  `OrtusCoreChecks`, so a red PR that gets merged anyway still ships.
- `.claude/` is in `.gitignore` (line 17), so the repo can't carry deny rules or hooks
  for the agents that work on it.

The change moves those three sentences from the prompt into GitHub and the harness,
following the post's rule: "if Claude gets this wrong once, can you take it back?
If not, it should be a rule" (a deny rule, a hook or a CI check), and keep one plain
sentence with the reason in `CLAUDE.md`.

## The source principle

- A "never" in CLAUDE.md is still up to the model. If it really can't be broken, it
  should be a deny rule, a hook or a CI check.
- Deny rules are checked before the auto-mode classifier; the classifier never sees a
  matching call. They match the text of a command only, so they catch mistakes, not
  every spelling.
- Your branch rules are what really stop a merge: deny rules and hooks don't cover the
  built-in GitHub tools, and Project threads don't load the repo's deny rules at all.
- Require the CI job by name, pinned to GitHub Actions, and don't put it behind a
  condition.

## The concrete change

### 1. A ruleset on `main` (GitHub settings, done by the maintainer)

Ortus is public, so rulesets are free. Ruleset "main is release", target `main`:

- Require a pull request before merging (0 approvals: the maintainer works alone and
  can't approve their own PR; the merge itself is the OK).
- Require status checks: `build` from the Checks workflow, source pinned to GitHub
  Actions. Require branches to be up to date.
- Block force pushes and deletion.
- Bypass list: empty. If the maintainer wants an emergency path, add only their own
  account, with "for pull requests only".

The coding agent can't do this step (GitHub settings are the maintainer's); the PR
gives the exact settings.

### 2. `checks.yml` always reports

Move the path filter inside the job, so the `build` check exists on every PR:

```yaml
on:
  pull_request:          # no paths filter: the required check must always report

jobs:
  build:
    runs-on: macos-15
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }
      - name: Does this PR touch the app?
        id: app
        run: |
          base=${{ github.event.pull_request.base.sha }}
          if git diff --name-only "$base" HEAD | grep -qE '^(Ortus/|Sources/|BrowserExtension/|Package\.(swift|resolved)$|build\.sh$|\.github/workflows/)'; then
            echo "changed=true" >> "$GITHUB_OUTPUT"
          fi
      - name: Select Xcode 16
        if: steps.app.outputs.changed == 'true'
        run: ...            # as today
      - name: Build
        if: steps.app.outputs.changed == 'true'
        run: swift build -c release
      - name: Core checks
        if: steps.app.outputs.changed == 'true'
        run: swift run OrtusCoreChecks
```

A PR that only touches `landing/` or docs gets a green `build` in seconds; the macOS
minutes are only spent when the app changes. `BrowserExtension/` is added to the
filter, because `release.yml` ships it but `checks.yml` doesn't build or test it today
(add `cd BrowserExtension && npm test` as a step, with Node set up).

### 3. `release.yml` runs the core checks before it publishes

One step after the build, before signing and notarizing:

```yaml
      - name: Core checks
        run: swift run OrtusCoreChecks
```

So a release can't go out red, even if something reaches `main` around the ruleset.

### 4. Repo deny rules for what can't be undone

`.gitignore`: replace `.claude/` with

```
.claude/*
!.claude/settings.json
```

so personal files (`settings.local.json`, installed marketing skills in
`.claude/skills/`) stay ignored and the shared settings are tracked.

`.claude/settings.json`:

```json
{
  "permissions": {
    "deny": [
      "Bash(gh pr merge *)",
      "Bash(gh api *merge*)",
      "Bash(git push * main)",
      "Bash(git push * main:*)",
      "Bash(git push * HEAD:main*)",
      "Bash(./build.sh release*)",
      "Bash(bash build.sh release*)",
      "Bash(defaults delete com.ortusmode.app*)",
      "Bash(defaults write com.ortusmode.app *)",
      "Bash(osascript -e 'quit app \"Ortus\"'*)",
      "Bash(killall Ortus*)",
      "Bash(pkill *Ortus*)",
      "Read(.env)",
      "Read(.env.local)"
    ]
  }
}
```

Notes on the list:

- `killall Ortus` and `pkill *Ortus*` also match the preview. That's intended: the
  rules say never kill a copy during a session, and quitting the preview goes through
  `osascript -e 'quit app "Ortus Preview"'`, which no rule above matches.
- `defaults delete com.ortusmode.app` would wipe the maintainer's real settings; the
  throwaway runs use `com.ortusmode.preview`, which isn't matched.
- These match command text only. `sh -c '...'` or a script gets past them and goes to
  the classifier. The ruleset (step 1) is the real gate for merging; the deny rules
  catch the ordinary mistake early.

### 5. `CLAUDE.md`

Keep each rule as one plain sentence with its reason, and say it's enforced, so an
agent doesn't spend turns trying alternatives:

> Merging is shipping, and an update can't be rolled back, so only the maintainer
> merges. `main` only takes PRs with a green `build` check, and `.claude/settings.json`
> blocks merge, release-build and release-settings commands.

## How to verify

- Ruleset: open a PR that breaks a core check on purpose (e.g. a failing assertion in
  `Sources/OrtusCoreChecks`), and confirm the merge button is blocked. Then
  `git push origin HEAD:main` from a scratch branch and confirm it's rejected.
- `checks.yml`: open a docs-only PR and confirm `build` reports green without running
  the Swift steps; open an app PR and confirm it runs them.
- Deny rules: start a new Claude Code session from the repo root, run `/permissions`
  and confirm the rules are listed; ask it to run `./build.sh release` and
  `gh pr merge 1`, and confirm both are denied without reaching the classifier.
- Repo check: `swift run OrtusCoreChecks` (only the workflow and settings change; no
  app code).

## Risks and what it touches

- Touches `.github/workflows/checks.yml`, `.github/workflows/release.yml`,
  `.gitignore`, a new `.claude/settings.json`, and `CLAUDE.md`. No app code. Because
  `release.yml` is not in the release paths, this PR itself doesn't publish a release.
- The `build` check now runs on every PR. Docs-only PRs cost a macOS runner start
  (about a minute) but not a build.
- A repo `.claude/settings.json` applies to every session that starts at the repo
  root, including the maintainer's own. If a rule gets in the maintainer's way, they
  can override it in their own `settings.local.json`.
- Builds on the earlier idea "review every PR before it becomes a release": that one
  adds a review step; this one makes sure the merge and release gates exist at all.
