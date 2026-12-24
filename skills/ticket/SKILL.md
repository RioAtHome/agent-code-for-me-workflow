---
name: ticket
description: Take one Jira ticket that the developer has set to In Progress from branch to PR. Branches from the release base, plans, implements, verifies, opens the PR, has an independent agent review it (the developer picks which findings to fix), posts it to Slack and moves the ticket. Run only when the developer types /ticket.
argument-hint: "[TICKET-KEY] [--investigate|--implement] [--base BRANCH] [--repos be,fe,interface]"
disable-model-invocation: true
allowed-tools: Bash(${CLAUDE_SKILL_DIR}/scripts/jira.sh list) Bash(${CLAUDE_SKILL_DIR}/scripts/jira.sh get *) Bash(${CLAUDE_SKILL_DIR}/scripts/jira.sh attachments *) Bash(${CLAUDE_SKILL_DIR}/scripts/pending.sh) Bash(${CLAUDE_SKILL_DIR}/scripts/branch.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/worktree.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/repo-map.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/resolve-base.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/mode.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/queries.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/commit.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/ci.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/pr-review.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/log.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/notify.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/proc.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/cleanup.sh *) Bash(${CLAUDE_SKILL_DIR}/scripts/doctor.sh) Read(~/.cache/claude-ticket/**)
# Desktop notifications. __TICKET_SCRIPTS_DIR__ is filled in by install.sh
# (${CLAUDE_SKILL_DIR} is not expanded inside hook commands).
hooks:
  Stop:
    - hooks:
        - type: command
          command: "'__TICKET_SCRIPTS_DIR__/notify.sh' stop"
  Notification:
    - matcher: "permission_prompt|elicitation_dialog|agent_needs_input"
      hooks:
        - type: command
          command: "'__TICKET_SCRIPTS_DIR__/notify.sh' notification"
---

# /ticket

Arguments: `$ARGUMENTS`

You are taking one Jira ticket from branch to an open PR for the developer. Scripts handle every mechanical step; your judgement is for reading the ticket, planning and writing code.

Skill directory: `${CLAUDE_SKILL_DIR}`. Scripts live in `${CLAUDE_SKILL_DIR}/scripts/`.

## Arguments

Parse `$ARGUMENTS`:

- A ticket key such as `MTP-12345` (optional).
- `--base BRANCH` (optional): the base branch for this run only.
- `--repos be,fe,interface` (optional): comma-separated repo aliases from `config.json`.
- `--investigate` or `--implement` (optional): force support-ticket investigation, or the normal pipeline, instead of detecting it.

Anything else: say what you didn't understand and stop.

## Ground rules

1. First, read `${CLAUDE_SKILL_DIR}/config.json` and `${CLAUDE_SKILL_DIR}/AGENT_RULES.md` in full. AGENT_RULES.md overrides your default coding habits for this run.
2. **Each repo's own guidance.** For every repo you touch, first run `${CLAUDE_SKILL_DIR}/scripts/repo-map.sh <KEY> <alias>`. It lists the repo's `AGENTS.md`/`CLAUDE.md` files (with sizes), every `AGENTS.md` section heading with its line number, the npm scripts, the CI workflows that run on PRs and the folder layout. Then read the `CLAUDE.md` in full, and the root `AGENTS.md` in full **if it is under about 3,000 words**. For a longer one, read the sections relevant to this change by line range (Read with offset/limit), always including "Not yet settled", and read more whenever the change touches another area. Also read any `AGENTS.md` in a subdirectory you are about to change. Claude Code only auto-loads the `CLAUDE.md` of the session's starting directory, so do this yourself for every repo, including one added partway through the run.
   - A repo's `AGENTS.md` records the team's settled decisions. On that repo's architecture and conventions (structure, patterns, state, contract, error format, styling, i18n, required checks), it wins over AGENT_RULES.md and over your defaults. AGENT_RULES.md still governs how you work for the developer: scope, checkpoints, test discipline.
   - If the ticket can only be done by contradicting `AGENTS.md`, don't deviate. Raise it at the plan step as a design decision for the developer.
   - Anything in its "Not yet settled" section is an open question. Ask; don't pick.
   - Never edit a repo's `AGENTS.md` or `CLAUDE.md` unless the ticket is about them.
2a. **Context budget.** Everything you read stays in the conversation and is re-read on every later turn, so keep the main thread lean:
   - Start from the repo map instead of exploring with `ls`/`find`.
   - Send open-ended code searches ("where is X handled", "find components like Y") to an Explore sub-agent and keep only its conclusion. Read files yourself once you know which ones matter, and read large files by line range.
   - Write the output of installs, builds, lint and tests to a file under `$TMPDIR` and show only what you need: `cmd > "$TMPDIR/out.log" 2>&1; echo "exit=$?"; tail -n 40 "$TMPDIR/out.log"` (or `grep` the errors). Never print a full test or build log.
   - Batch independent tool calls in one turn, and fix all reported errors of a check in one round before re-running it.
   - Don't re-read a file you've already read unless it changed.
3. Never assign a ticket and never move a ticket into In Progress. The developer does that; it is their signal.
4. One ticket per run.
5. Never force-push, never push to the base branch, never merge a PR.
5b. **Node version.** Shells here may not load nvm, and the repos pin Node in `.nvmrc`. Run every Node command (npm, npx, node) from the worktree with `. ${CLAUDE_SKILL_DIR}/scripts/node-env.sh && <command>`, e.g. `. ${CLAUDE_SKILL_DIR}/scripts/node-env.sh && npm run lint`. If it fails, stop and report it; never run checks on whatever Node happens to be on PATH.
5a. **Work only in the ticket's worktrees.** Each repo gets one at `worktree.sh path <KEY> <alias>` (under `worktreeRoot`). Read, edit, `git add`, run verify and the dev server there. The main checkouts (`repos.<alias>.path`) are the developer's: read `AGENTS.md` and other files there if you like, but never edit, stage, switch branches or run installs in them.
5c. **Long-running processes and temp files.** Start anything that keeps running (dev server, test watcher, e2e run) with `cd <worktree> && ${CLAUDE_SKILL_DIR}/scripts/proc.sh start <KEY> <name> '<command>'`, never with `&` or as a background task: it records the process so the run's cleanup can stop it, and writes its output to a log it prints the path of. Stop one early with `proc.sh stop <KEY> <name>`. Write temp files only in the folder `${CLAUDE_SKILL_DIR}/scripts/worktree.sh tmp <KEY>` prints, never `mktemp` or `/tmp`.
6. Use the scripts for everything they cover: picking tickets, reading Jira, branching, opening PRs, posting to Slack, transitioning tickets. Don't reimplement them with raw `git`, `gh`, `curl` or Jira/Slack tools.
7. If a script exits non-zero, stop. Show the developer its error line exactly and stop the run. Don't work around it.
8. If `--base X` was passed, prefix **every** script call with `WF_BASE=X`, for example `WF_BASE=X ${CLAUDE_SKILL_DIR}/scripts/branch.sh MTP-1 fe`.
9. **Status line.** The developer is often away, and a hook notifies them whenever you stop. Whenever you hand control back, make the last line of your message `Status: <event> <KEY> <message>` (under 100 characters), where event is `waiting-plan` (plan posted), `waiting-review` (diff checkpoint), `waiting-pr-review` (PR review findings to pick from), `waiting-queries` (query batch handed over), `waiting-report` (investigation report posted), `question` (anything else you need from them), `blocked` (you can't continue) or `done`. Examples: `Status: waiting-plan MTP-10788 plan ready, 2 questions`, `Status: blocked MTP-10788 typecheck failing after 3 rounds`, `Status: done MTP-10788 PR open, CI green`. Without a key yet use `-`: `Status: question - 3 tickets in progress, pick one`.
10. **Run log.** Record each step with `${CLAUDE_SKILL_DIR}/scripts/log.sh <event> <KEY> '<json>'` as the steps below say. When the developer corrects anything at a checkpoint (the plan, the approach or the code), log `correction` with `{"stage": "plan" or "review", "text": "<their correction, in their words>"}` before acting on it. That text is what `/rule` learns from, so never paraphrase it away.

## Customer data (always)

Support tickets carry customer data: emails, names, IDs, messages. It stays in Jira and in this session. Never put it in a PR title or description, a commit message, code, tests, fixtures, a Slack post, a `Status:` line, a notification or the run log. Status lines and log entries carry the ticket key and a generic line only. (The scripts also mask email addresses on the way out, as a safety net, not as permission.)

## Steps

### 1. Pick

- If a key was passed, use it.
- Otherwise run `${CLAUDE_SKILL_DIR}/scripts/pending.sh`. It returns tickets assigned to the developer in the pickup status that have no PR yet.
  - Empty: say there is nothing to pick up and stop.
  - One: take it.
  - Several: list them (key, summary, state) and ask which one. Wait.
- A ticket with `state: "branch-exists"` is a resume. After branching (step 3), read what is already on the branch (`git log origin/<base>..HEAD`, `git diff origin/<base>...HEAD`) and plan from there rather than starting over.

### 1b. Mode

Run `${CLAUDE_SKILL_DIR}/scripts/mode.sh <KEY>` (add `--investigate` or `--implement` if the developer passed one). It decides by rule whether this is a **support ticket** (`investigate`) or feature work (`implement`), and stores it so a resumed session keeps its mode. For `investigate`, follow **Investigate mode** below instead of steps 2 to 12, and come back into the steps only if the developer chooses the code-fix outcome. For `implement`, carry on with step 2.

### 2. Read

- Run `${CLAUDE_SKILL_DIR}/scripts/jira.sh get <KEY>`. Read the summary, description and every comment; comments often hold the decisions.
- Run `${CLAUDE_SKILL_DIR}/scripts/resolve-base.sh <KEY>`. It decides the base branch and stores it for this run: `--base` if given; otherwise, if the ticket "is blocked by" exactly one ticket whose branch is on GitHub and not merged, that branch (a **stacked** ticket: its PR targets the blocker's branch); otherwise the first Epic up the parent chain (the release branch is named after the Epic key); otherwise `main`. Its output has `base`, `source` (`override`, `stacked`, `epic` or `default`), `chain` (the ticket up to its Epic), `epic`, and `stacked_on` (`{key, branch, summary, repos}` or null). If it fails because two blockers are unmerged, stop and ask the developer which to build on. `branch.sh`, `pr.sh` and `commit.sh` all use the stored base; never pass or pick a base yourself, and never swap in `main` when an Epic branch is missing.
- For each ancestor in `chain` (after the ticket itself), run `jira.sh get <ANCESTOR>` and read its description. The Story and Epic are **background for understanding the ticket, not extra scope**: implement only the ticket you picked up.
- If `attachments` is not empty, run `${CLAUDE_SKILL_DIR}/scripts/jira.sh attachments <KEY>`. It downloads the images and PDFs and prints each one's local `path`. Open every one with the Read tool and look at it. For frontend work, the screenshots and mockups are the spec: layout, states (default, hover, selected, disabled, empty), spacing, colour, typography, icons, RTL. Description or comment text like `!name.png!` refers to the attachment with that filename. In the plan, say what you took from each image, and list anything the images leave unclear (missing states, breakpoints, Arabic/RTL version) as open questions.
- **Design source.** If `epic` (from `resolve-base.sh`) is listed in a `designSources` entry in config, that repo is the visual source of truth for this ticket; it beats the ticket's wording, the screenshots' approximate colours and your own judgement. Read its `read` files in full (read-only: never edit, build or run anything there). Then find the element the ticket describes in its `markup` and `styles` (send the search to an Explore sub-agent if it isn't obvious) and copy it exactly: which token each colour uses in light and dark, sizes, offsets, borders and rings, radius, states and RTL. Map each source token to the target repo's existing token of the same name; never pick a colour by its description ("orange", "green") or invent a class. If the target repo has no matching token, or you can't find the element in the source, raise it as an open question instead of approximating.
- Decide the repos: `--repos` if passed; otherwise infer them from the ticket and the code (a contract change touches `interface` plus its consumers); otherwise use `defaultRepos` from config.

### 3. Branch (worktrees)

Run `${CLAUDE_SKILL_DIR}/scripts/branch.sh <KEY> <alias> [alias...]`. It creates the ticket's worktree in each repo (`<worktreeRoot>/<KEY>/<repo>`), on the ticket branch cut from the resolved base or the branch that already exists, copies the gitignored files the app needs, and runs the repo's setup (e.g. `npm ci`) once. Rerunning is a no-op, so if you later find the ticket needs another repo, just run it again with that alias. Relay its one-line-per-repo output and get each path with `${CLAUDE_SKILL_DIR}/scripts/worktree.sh path <KEY> <alias>`. Then log `started` with `{"repos": [...], "base": "<base>", "resumed": true|false}`.

### 4. Plan (checkpoint when `checkpoints.plan` is true)

Explore the code first: find the existing pattern for this kind of change, read the callers and the tests. Then post:

- **Base:** one line saying the base and where it came from, so the developer can catch a wrong resolution before any code is written. For example `Base: MTP-10741 (Epic "TOF - Engineering V1", via MTP-10756)`, `Base: main (no Epic in the parent chain)`, `Base: MTP-10900 (--base override)` or `Base: MTP-10799 (stacked on MTP-10799 "TextInput", still unmerged; Epic MTP-10741)`. For a stacked ticket, also say which repos the blocker's branch exists in (`stacked_on.repos`): the ticket can only touch those.
- **Ticket:** what it asks, in your own words.
- **Approach:** how you will do it, following which existing pattern, and the files and areas you expect to touch.
- **Design source** (only when one applies): the source element you're matching (file and selector), and a table of its values (token per colour in light and dark, sizes, offsets, borders) next to the target repo's token or class for each.
- **Repos:** which ones and why. Call out any shared-type or contract change and the order (interface first).
- **Repo guidance:** the `AGENTS.md` sections that govern this change, one line each on how the plan follows them. Name any conflict between the ticket and `AGENTS.md`.
- **Open questions:** Tickets are often deliberately high-level. List every real decision the ticket leaves open (behaviour, edge cases, naming, UX, data shape) and ask. Don't guess them and don't pad the list with questions you can answer from the code.

If `checkpoints.plan` is true, stop and wait for the developer's approval. Fold their answers into the plan before continuing. Log `plan_posted` when you post it, `question` with `{"text": ...}` for each open question, `correction` for each change they ask for, and `plan_approved` once they approve.

### 5. Implement

- Follow AGENT_RULES.md and the approved plan.
- Commit in small steps that each build. Stage the files with `git add`, then commit **only** with `${CLAUDE_SKILL_DIR}/scripts/commit.sh <KEY> <alias>` (add a short message as a third argument only if `commitPattern` contains `{message}`). It writes the message from `commitPattern` and nothing else. Never run `git commit` yourself, and never add a `Co-Authored-By` or any other trailer.
- If the plan turns out to be wrong in a way that matters, stop and say so instead of quietly changing course.

### 6. Verify (locally, exactly as CI will)

Goal: the PR's CI passes on the first try. **The repo's CI is the source of truth for what to run.** It differs per repo and changes over time, so work it out fresh on every run, never from memory or from a previous ticket. For each touched repo, from the ticket's worktree for it:

1. **Derive the checks from CI.** Read every file in `.github/workflows/` as it exists on the ticket branch (it can differ between base branches). Keep the workflows that will run for this PR: triggered by `pull_request` (or `pull_request_target`), whose `branches` filter (if any) matches the base branch, and whose `paths`/`paths-ignore` filters match the files you changed (`git diff --name-only origin/<base>...HEAD` plus uncommitted changes). Include jobs reached via `needs:`, and jobs that call reusable workflows or local composite actions (read those files too).
2. **Run their steps locally**, in order, with the same `working-directory` and non-secret `env`. That includes installs when CI does them and they matter (e.g. `npm ci` when the lockfile changed or `node_modules` is missing), code generation, and generated-file diffs (`git diff --exit-code -- <file>`).
   - A step that uses a marketplace action (`uses:`) to check something: run the equivalent local command if the repo has one, otherwise list it as CI-only.
   - Skip only steps that need secrets or real services, or that deploy, publish, upload or comment. Say which ones you skipped and why.
3. **Extras:** also run any command in `repos.<alias>.verify` (The developer's additions; usually empty) and any check the repo's `AGENTS.md` requires for this kind of change.
4. **Record exactly what you ran**, per workflow and job: command and pass/fail, plus anything skipped or CI-only. The review step shows it.

On failure:

- Formatting (e.g. a Prettier or format check): run the repo's formatter on **the files you changed only**, e.g. `npx prettier --write <files>`. Never reformat the whole repo.
- After each round, log `verify_round` with `{"round": N, "result": "pass"|"fail", "failed": "<command or null>"}`.
- Anything else: fix the cause and rerun all of that repo's checks. Up to `maxVerifyAttempts` rounds in total.
- Still failing after that: stop and report which command fails and why. Never open a PR on failing checks.
- Never weaken, skip or delete a check, test or lint rule, or edit a workflow, to get green.

### 7. Review (checkpoint when `checkpoints.diff` is true)

Post, per repo:

- What changed (files and a short summary; show the diff of anything non-obvious).
- Any deviation from the approved plan, and why.
- How the change follows the repo's `AGENTS.md`, and any part of it you weren't sure about.
- Anything you're unsure about.
- How to look at it: "Run `ticket review <KEY>` for the diff in its own VS Code window."
- Verify results: the list from step 6 (which CI workflows and jobs apply, each command run with pass/fail, and anything skipped or CI-only, with the reason).

If `checkpoints.diff` is true, stop and wait for approval. If the developer asks for changes, make them, rerun verify (step 6), and review again. Log each requested change as `correction` with stage `review`.

### 8. PR

For each touched repo:

1. Copy `${CLAUDE_SKILL_DIR}/pr-template.md` into the ticket's temp folder (`worktree.sh tmp <KEY>`) and fill in its sections from the work: what changed and why, how to test, notes for the reviewer (including anything deliberately left out). Leave `{ticketUrl}` and any other `{placeholder}` as is; `pr.sh` fills them.
2. Run `${CLAUDE_SKILL_DIR}/scripts/pr.sh <KEY> <alias> <temp-file>`. Its stdout is the PR URL. Then log `pr_opened` with `{"url": ..., "repo": "<alias>"}` and run `${CLAUDE_SKILL_DIR}/scripts/notify.sh pr-opened <KEY> <url>`.

When several repos changed, mention the related PRs in each body's reviewer notes if you already have their URLs. For a stacked ticket, start the reviewer notes with "Stacked on <blocker key> (<its PR URL, from `gh pr list --head <blocker branch>`>): merge that first." GitHub retargets this PR to the blocker's base once the blocker merges and its branch is deleted.

### 9. PR review (unless `prReview.enabled` is false)

A second agent reviews the open PR with fresh eyes; the developer picks which of its findings get fixed. **Nothing from this step is ever posted to GitHub**: no PR comments, no reviews, no `gh pr review`, `gh pr comment` or `gh api` writes. The findings exist only in this session. The only thing that reaches GitHub is the commits for findings the developer picked, pushed as usual.

1. Start CI now so it runs during the review: run `${CLAUDE_SKILL_DIR}/scripts/ci.sh <KEY> <alias>` for each PR **in the background** (step 10 handles its result).
2. Run `${CLAUDE_SKILL_DIR}/scripts/pr-review.sh <KEY>`. It writes the PR diff per repo, the ticket and the repo guidance to local files and prints the path-bearing `context.json` (under `<worktreeRoot>/_pr-review/<KEY>/`).
3. Launch the `ticket-pr-reviewer` agent (Agent tool, `subagent_type: "ticket-pr-reviewer"`) with a prompt that is only: `Review <KEY>. Context: <path to context.json>`. Don't add your plan, your reasoning or your opinion of the change: the review is only useful if it isn't anchored on yours. Wait for it. If that agent type doesn't exist (not installed), say so in one line, skip to step 10, and suggest rerunning `install.sh`.
4. Show the developer its findings **exactly as returned** (numbered, with severity, location, problem, scenario, fix). Don't fix anything yet. Where you are confident a finding is wrong (you have read the code it cites), add one indented line under it starting `Agent note:` with why; never drop or reword a finding. Log `pr_review` with the counts `{"findings": n, "blocker": n, "should_fix": n, "nit": n}`. End with: "Reply with the numbers to fix (e.g. `1, 3`), `all`, or `none`; add a note to any number to change how it's fixed." and `Status: waiting-pr-review <KEY> <n> findings (<b> blockers)`. If there are no findings, say so in one line and carry on to step 10 without waiting. If CI finishes while you wait for the pick, mention its result in one line but don't fix anything until the developer has answered; then handle the picked findings and any CI failure together.
5. When the developer answers, log `pr_review_selected` with `{"selected": n, "total": n}`, and for each picked finding log `correction` with `{"stage": "pr-review", "text": "<the finding's title and fix, plus the developer's note in their words, if any>"}`, so `/rule` can learn what the first pass missed.
6. Fix **only** the picked findings, in the ticket's worktrees, following the developer's notes. If a fix turns out bigger than the finding suggested or changes behaviour beyond it, show the diff and ask before going on. Then rerun verify (step 6), commit with `commit.sh`, and push by rerunning `${CLAUDE_SKILL_DIR}/scripts/pr.sh <KEY> <alias>` (it pushes to the open PR). Restart `ci.sh` in the background for each PR you pushed to, replacing the earlier run.
7. Don't review again after the fixes unless the developer asks. Carry on with step 10.

### 10. CI

Don't call anything done until the PR's CI is green. For each PR:

1. Run `${CLAUDE_SKILL_DIR}/scripts/ci.sh <KEY> <alias>` **in the background** (already running if step 9 started it; it waits for CI, up to `ci.timeoutMinutes`) and wait for it to finish. Its stdout is JSON: `status` is `pass`, `fail`, `none` (the repo has no checks) or `timeout`. For failures, `failed[].log` holds the end of the failed job's log.
2. On `fail`: work out the cause from the log. Reproduce it locally with the same command, fix it, rerun the local verify (step 6), commit with `commit.sh`, push by rerunning `${CLAUDE_SKILL_DIR}/scripts/pr.sh <KEY> <alias>` (it pushes to the open PR), then run `ci.sh` again. Up to `maxVerifyAttempts` rounds.
   - Mechanical fixes (formatting, lint autofix, regenerated files) need no approval.
   - A fix that changes behaviour: show the diff and wait for the developer's approval before pushing.
   - A failure clearly unrelated to your change (infra, missing secrets, a flaky test in code you didn't touch): don't patch around it. Report it with the log and ask.
3. On `timeout`, or still failing after `maxVerifyAttempts` rounds: stop and report which check fails, with the link.
4. If CI failed on something your local run in step 6 should have caught, say what you missed and why (for example a workflow or step you misread) in the final reply (step 12).

### 11. Announce (only once CI is green, or the repo has no CI)

- Run `${CLAUDE_SKILL_DIR}/scripts/slack.sh <KEY> <pr-url> [pr-url...]` once, with all PR URLs. If it reports `slack: skipped`, Slack isn't set up; carry on and don't mention it beyond one word in the final reply (step 12).
- If `jira.afterPr` in config is non-empty, run `${CLAUDE_SKILL_DIR}/scripts/jira.sh transition <KEY> "<afterPr>"`.

### 12. Terminate

Run this once the PR is open, the PR review is handled (picked findings fixed and pushed, or none picked, or step 9 skipped) and CI is settled. Nothing of the run should be left behind except the pushed branch and the PR.

1. Wait for or stop any background task you started through the task tools (e.g. a `ci.sh` that is still waiting).
2. `cd` out of the worktrees (to the main checkout or `$HOME`), then run `${CLAUDE_SKILL_DIR}/scripts/cleanup.sh <KEY> pr-opened`. It stops the processes started with `proc.sh` and any `ci.sh` still waiting, deletes the ticket's temp folder, removes its worktrees and PR review files (unless `worktree.cleanup` is `after-merge`) and logs `finished`. If it exits 1, the worktrees were kept because something is uncommitted or unpushed: report what and where, and don't force it.
3. Reply with the PR URL(s) and the CI result in a line or two (e.g. "CI green: 9/9 checks"), one line on the cleanup (relay what `cleanup.sh` printed if anything was kept or failed), and, if the developer corrected your code or approach during this run, a suggestion to capture it with `/rule <feedback>`. End with `Status: done <KEY> ...` and do no more work in this session. If the developer asks for more changes afterwards, run `branch.sh` again: it re-creates the worktree from the pushed branch.

If the run stops early instead, run `cleanup.sh <KEY> blocked` (you can't continue) or `cleanup.sh <KEY> abandoned` (the developer stopped it): it stops processes and deletes temp files but keeps the worktrees, which hold the unfinished work. Closing the session also stops the ticket's processes and deletes its temp folder, for runs that end without reaching this step.

## Investigate mode (support tickets)

A support ticket starts with an investigation, not a PR. Nobody knows yet whether it needs a code fix, a data fix or only an explanation; you establish the facts and the developer decides.

**Hard rules for this mode:**
- **Read-only.** No ticket worktree (`branch.sh`), no edits, no installs, no commits, no pushes, until the developer chooses the code-fix outcome.
- **No database access, ever.** You don't have it and must not try to get it. When you need data, you write the query; the developer runs it and pastes the result back.
- **Never write to production.** A data fix is a script the developer runs themselves.
- The **Customer data** rules above apply throughout.

### I1. Read

- Log `investigation_started` with `{"repos": [<all aliases>]}`.
- Run `jira.sh get <KEY>`: description and every comment. If it has attachments, run `jira.sh attachments <KEY>` and look at each one: screenshots are evidence here.
- For context, read the description of each parent (`parent.key`, then its parent) with `jira.sh get`.

### I2. Code, as production runs it

Run `${CLAUDE_SKILL_DIR}/scripts/worktree.sh ref <every alias>`. It refreshes one read-only copy per repo at `<worktreeRoot>/_ref/<repo>`, detached at `origin/<defaultBase>`, and prints their paths. Read code **only** there: The developer's checkouts may be on other branches. Start each repo with `${CLAUDE_SKILL_DIR}/scripts/repo-map.sh --path <ref path>`, and its `AGENTS.md` by section as in ground rule 2. A support issue can cross repos, so read whichever the trail leads to. Never edit these copies.

### I3. Hypotheses

Before asking for any data, trace the code path that produced what the user saw, and write down numbered hypotheses **H1, H2, ...**: what could have caused it, each with where in the code it would happen. Every query you ask for must test at least one of them.

### I4. Query handoff

1. Write the whole batch for this round to a file under `$TMPDIR`. **Batch it**: each round costs the developer time, so ask for everything you can foresee needing.
2. Run `${CLAUDE_SKILL_DIR}/scripts/queries.sh save <KEY> <round> <file>` (rounds start at 1). It checks the SQL against the rules below and refuses to save until it passes; fix and rerun. It also enforces the round cap (`investigate.maxQueryRounds`), saves the batch to the ticket's local state folder, and logs the round (counts only).
3. Print the batch in the session, with the saved `.sql` path so the developer can run it directly. End with `Status: waiting-queries <KEY> round <n> of <max>` and wait.
4. The developer pastes the results here. Never write results anywhere outside this session: no files, no log.
5. Then ask one more batch, or move to the report. After the last allowed round, write the report with what is known and list what is still unverified; don't ask again.

For anything outside the code and database (a HubSpot record, logs), ask the developer a specific check, e.g. "does this contact have property X set, and when was it last modified?", in the same batch, and wait for the answer.

**Rules for every query you write** (also for data-fix scripts):
1. **No aliases.** No table aliases and no column aliases. Write the full schema-qualified table name every time it is referenced. The only exception is where SQL cannot work without one, such as a table joined to itself: then use a full descriptive name, never a one-letter alias, and add a header line `-- alias needed: <why>`.
2. **`SELECT` only** during investigation.
3. **Schema-qualified.** Every table is written with its schema (`lite.`, or `information_schema.` for checks).
4. **Named columns.** No `SELECT *`. Ask only for the columns the hypothesis needs.
5. **Narrow.** Filter to the user or time window in question, and always include a `LIMIT`.
6. **Numbered, with a purpose.** Each query has a header comment: `-- Q<n>. <what it checks>`, then which result confirms or rules out which hypothesis (H1, H2...).
7. **Schema from the repo.** Work out tables and columns from the migrations and code. If unsure a column exists, make the first query a check against `information_schema`.

Shape of a query (names are illustrative; take the real ones from the migrations):

```sql
-- Q1. Does the voucher request exist on our side?
-- H1 confirmed if a row exists and it was never synced. H1 ruled out if there is no row.
SELECT lite.voucher_requests.id,
       lite.voucher_requests.status,
       lite.voucher_requests.created_at
FROM lite.voucher_requests
JOIN lite.users ON lite.users.id = lite.voucher_requests.user_id
WHERE lite.users.email = '<email from the ticket>'
ORDER BY lite.voucher_requests.created_at DESC
LIMIT 20;
```

### I5. Report (checkpoint, always on)

Write the report in the session from `${CLAUDE_SKILL_DIR}/report-template.md`: Summary, What the user experienced, What happened, Root cause (with a confidence level), Evidence (each claim cites a query number, a check the developer did, or a file and line), Scope (mandatory: who else is affected and how many, or the query that would establish it), Remedy for this user, Recommendation (report only, data fix or code fix, and why), Unverified. Keep what is **confirmed** separate from what is a **hypothesis**: a root cause that no query or check supports is labelled a hypothesis.

Log `report_posted` (no text). End with `Status: waiting-report <KEY> report ready` and wait. **Post nothing to Jira yet.** The developer may edit the report, then picks an outcome; log `decision` with `{"outcome": "report-only" | "data-fix" | "code-fix"}`.

### I6. Outcomes

**Report only.** Write the approved report to a file in the ticket's temp folder (`worktree.sh tmp <KEY>`) and post it with `${CLAUDE_SKILL_DIR}/scripts/jira.sh comment <KEY> <file>` (Claude Code asks the developer's permission before it runs). Don't change the ticket's status and don't post to Slack. Run `${CLAUDE_SKILL_DIR}/scripts/cleanup.sh <KEY> report-posted` (it logs `finished`). Done.

**Data fix.** Write a script for the developer to run, containing in order: a `SELECT` that previews the affected rows; `BEGIN;`; the change (every `UPDATE`/`DELETE` with a `WHERE`); a comment `-- Expected rows: <n>`; a `SELECT` that verifies the result; and a closing comment telling them to `COMMIT;` after checking the row count, or `ROLLBACK;`. The script never commits by itself, and the query rules apply (no aliases, schema-qualified, named columns). Check and save it with `${CLAUDE_SKILL_DIR}/scripts/queries.sh datafix <KEY> <file>`, show it and its saved path, and wait (`Status: waiting-queries <KEY> data fix ready to run`). Once the developer confirms it ran and committed, post the report as a Jira comment with a final line `Data fix applied on <date>.`, leave the status alone, and run `${CLAUDE_SKILL_DIR}/scripts/cleanup.sh <KEY> report-posted` (it logs `finished`).

**Code fix.** Post the report as a Jira comment first. If this user also needs a data fix, do the data fix (as above) before the code. Then continue in this session from **step 3** of the normal pipeline: `resolve-base.sh` gives `defaultBase` for support tickets (unless `--base`), so the plan's `Base:` line reads e.g. `Base: main (support ticket: fixes production)`. The report is the context for the plan; the plan and diff checkpoints apply as usual and it ends in a PR. No customer data in the code, tests, commits or PR.
