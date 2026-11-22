# Installing the `/ticket` workflow

`/ticket` turns a Jira ticket into a reviewed pull request. You move a ticket to **In Progress**; an agent in Claude Code reads it (including screenshots and the parent Story and Epic), creates its own worktree, plans, stops for your approval, implements, runs your repo's CI checks locally, stops again for your review, opens the PR and waits for CI to pass. A background watcher can start tickets on its own, up to two at a time, and notifies you whenever an agent is waiting for you.

Everything installs in your home folder (`~/.claude/skills/`, `~/.local/bin/ticket`). Nothing is added to the Manara repos, and your own checkouts are never switched or modified.

Setup takes about 15 minutes.

---

## 1. Before you start

**Machine:** macOS. On Linux the scripts and `/ticket` work, but the background watcher (`ticket watch install`) and desktop notifications are macOS only.

**Tools** (check each with the command shown):

| Tool | Check | Install |
|---|---|---|
| Claude Code, logged in | `claude --version` | https://code.claude.com |
| git | `git --version` | Xcode Command Line Tools |
| GitHub CLI, logged in | `gh auth status` | `brew install gh`, then `gh auth login` |
| jq | `jq --version` | `brew install jq` |
| curl | `curl --version` | preinstalled |
| nvm with Node 22 | `nvm ls 22` | https://github.com/nvm-sh/nvm, then `nvm install 22` |
| terminal-notifier (optional) | `terminal-notifier -help` | `brew install terminal-notifier` (makes notifications clickable) |

The Manara repos pin Node 22 in `.nvmrc`. The workflow loads nvm itself, so it works even in shells that don't read your `~/.zshrc`.

**Repos:** clone the three repos **side by side in one folder**. The frontend refers to its siblings by relative path (`../manara-interface`, `../manara-backend`), so the folder names must stay as they are:

```
~/code/manara/
  manara-backend/
  manara-frontend/
  manara-interface/
  TOF/                          optional: design prototype for TOF Epic tickets
  agent-code-for-me-workflow/   this repo (step 2)
```

Any parent folder works. Clone this repo into the same folder and the installer finds the others by itself.

**Access:**
- Read access to this repo (ask Oday to add you as a collaborator on `RioAtHome/agent-code-for-me-workflow`).
- A Jira account on `team-manara.atlassian.net` with access to the MTP project.
- `gh` logged in as an account that can push branches and open PRs on the three repos.

---

## 2. Install

```sh
git clone git@github.com:RioAtHome/agent-code-for-me-workflow.git ~/code/manara/agent-code-for-me-workflow
cd ~/code/manara/agent-code-for-me-workflow
./install.sh
```

The installer asks for your Jira email and API token (create one at https://id.atlassian.com/manage-profile/security/api-tokens; no admin access needed), points the config at the repos it finds next to this one, sets your name for PR titles from git, and finishes with a health check. Press Enter to skip any question and fill it in later (steps 3 and 4).

It also copies the skills to `~/.claude/skills/ticket` and `~/.claude/skills/rule`, the PR reviewer agent to `~/.claude/agents/ticket-pr-reviewer.md`, and installs the `ticket` command to `~/.local/bin/ticket`. If it prints that `~/.local/bin` is not on your PATH, add this to `~/.zshrc` and open a new terminal:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

Check it worked:

```sh
ticket help
```

---

## 3. Jira credentials (if you skipped them during install)

1. Create an API token at https://id.atlassian.com/manage-profile/security/api-tokens (no admin access needed).
2. Open `~/.claude/skills/ticket/.env` (the installer created it with permissions `600`) and fill in:

```sh
JIRA_EMAIL=you@manara.tech
JIRA_API_TOKEN=<the token you just created>

# Optional. Leave empty if you don't have one: Slack posts and Slack DMs are skipped.
SLACK_USER_TOKEN=
```

Never paste the token into a chat, a ticket or a commit. This file is only ever read locally.

---

## 4. Personalise the config

Open `~/.claude/skills/ticket/config.json`. It is yours: reinstalling never overwrites it. Change at least the fields below.

**Your name in PR titles and commits.** The installer fills in `author` with the first word of your `git config user.name`. Check it, and change it to the name you use in PR titles:

```json
"author": "YourName",
```

With the default patterns (`"{author}/[{ticketKey}]: {ticketSummary}"` for both `prTitlePattern` and `commitPattern`), PRs and commits are titled like `YourName/[MTP-10788]: Divider Component`. If `author` is empty, the first word of your git name is used.

**Where your repos are.** The installer set these to the repos it found next to this one, and printed a `note` for any it didn't find. Fix those by hand:

```json
"repos": {
  "be":        { "path": "~/code/manara/manara-backend",   ... },
  "fe":        { "path": "~/code/manara/manara-frontend",  ... },
  "interface": { "path": "~/code/manara/manara-interface", ... }
},
"defaultRepos": ["fe"],
```

`defaultRepos` is where the agent works when a ticket doesn't make the repo clear. Set it to the repo you work in most.

**Usually fine as they are:**

| Setting | Default | What it does |
|---|---|---|
| `session.model` | `claude-sonnet-5-5` | Model for ticket sessions. Override one run with `ticket MTP-12345 --model opus`. |
| `session.effort` | `medium` | Reasoning effort (`low`, `medium`, `high`, `xhigh`, `max`). Lower uses fewer tokens. Override with `--effort high`. |
| `defaultBase` | `main` | Base branch for tickets with no Epic above them. Tickets under an Epic branch from the branch named after the Epic key (e.g. `MTP-10741`), automatically. |
| `jira.stackLinkTypes` | `["Blocks"]` | A ticket that "is blocked by" exactly one ticket with **unmerged** work is **stacked**: it branches from that ticket's branch and its PR targets it. Unmerged means the blocker's branch is not contained in the ticket's Epic branch (or `defaultBase` without an Epic) nor in `defaultBase`, and has no PR merged into either (which covers squash merges). Link tickets in Jira to get this; `--base` overrides. |
| `jira.pickupStatus` | `In Progress` | The status that means "agent, take this". |
| `jira.afterPr` | `""` | Status to move the ticket to after the PR opens. Empty means leave it. |
| `investigate.match` | HubSpot panel, MTP-8384 | What makes a ticket a support ticket: `descriptionContains`, `issueTypes`, `labels`, `ancestorKeys`. |
| `investigate.maxQueryRounds` | `3` | Query batches per investigation before it must report. |
| `checkpoints.plan`, `checkpoints.diff` | `true` | Stop for your approval after the plan and before the PR. Keep both on. |
| `prReview.enabled` | `true` | After the PR opens, an independent reviewer agent lists numbered findings and you pick which to fix. Nothing is posted to GitHub. |
| `repos.<alias>.copyFiles` | `.env` files | Gitignored files copied from your checkout into each ticket's worktree. Add any your app needs to run. |
| `repos.<alias>.setup` | `npm ci` | Run once in each new worktree. |
| `worktreeRoot` | `~/.manara-worktrees` | Where ticket worktrees live. |
| `worktree.cleanup` | `after-pr` | Remove a ticket's worktrees when its run ends with a PR open (`after-pr`), or only once the PR is merged or closed (`after-merge`). |
| `watch.maxConcurrent` | `2` | Tickets the watcher runs at once. |
| `watch.maxRunMinutes` | `120` | A session working this long without reaching a checkpoint is stopped. Waiting on you never counts. |
| `watch.skipLabel` | `no-agent` | Tickets with this Jira label are never auto-started. |
| `watch.terminal` | `auto` | Where auto-started sessions open: `auto` (iTerm if installed, else Terminal), `Terminal`, `iTerm` or `none` (notify only). |
| `notify.methods` | `["slack-dm", "os"]` | Desktop notifications, plus a Slack DM to yourself if you have a Slack token. |
| `slack.channel` | placeholder | Only if you have a Slack token: the channel ID that PR links are posted to. |

`AGENT_RULES.md` next to it is your personal list of coding rules for the agent. It starts with sensible defaults; the team's settled conventions live in each repo's own `AGENTS.md`, which the agent reads on every run and follows first. You grow `AGENT_RULES.md` with `/rule` (see step 8).

---

## 5. Check everything

```sh
ticket doctor
```

Every line should say `ok` (Slack says `skip` if you have no token). Fix any `FAIL` before going on; the line says what is wrong.

Then see what the agent would pick up:

```sh
ticket pending
```

This lists Jira tickets assigned to you, in In Progress, that have no PR yet.

**Allow notifications.** The first notification on macOS comes from Script Editor. If you don't see one during your first run, enable it in System Settings, Notifications, Script Editor.

---

## 6. Your first ticket

Pick a small ticket assigned to you and run it by hand first:

```sh
ticket MTP-12345
```

This opens an interactive Claude Code session. Talk to the agent there as you would in any session. What happens:

1. **Read.** It reads the ticket, its comments, attachments (screenshots are the spec for UI work), and the parent Story and Epic as background.
2. **Base and worktree.** It works out the base branch from the Epic and creates `~/.manara-worktrees/MTP-12345/<repo>`, copies your `.env` files, and runs `npm ci`.
3. **Plan: checkpoint 1.** It posts what it will do, the base branch and where it came from, and its open questions. You get a notification. Answer the questions, correct the plan, or approve it.
4. **Implement and verify.** It writes the code and commits as it goes, then runs your repo's CI checks locally, worked out from `.github/workflows`.
5. **Review: checkpoint 2.** It posts the changes, anything it was unsure about, and every check it ran. You get a notification. Nothing has been pushed yet. See [Reviewing before you approve](#reviewing-before-you-approve).
6. **PR and CI.** After your approval it pushes, opens the PR, waits for CI, and fixes mechanical failures such as formatting by itself. It asks you before pushing any fix that changes behaviour.

### Reviewing before you approve

At checkpoint 2 the work exists only in the ticket's worktree on your machine. Run:

```sh
ticket review MTP-12345
```

It prints the commits and changed files per repo, and opens a **new VS Code window for that ticket** with only its worktrees (not your own checkouts) and a diff per repo against its base, uncommitted changes included. Two tickets waiting for review means two separate windows; nothing is shared. You can also run the app from the worktree folder.

---

## 7. Let it pick up tickets on its own (optional)

```sh
ticket watch install
```

From then on, a background watcher checks Jira every 5 minutes. When a ticket assigned to you moves to In Progress, it opens a terminal window (iTerm if installed, otherwise Terminal) running `ticket <KEY>` and notifies you. The first time, macOS asks to allow it to control that terminal app; allow it.

**Before you turn it on, look at `ticket pending`.** The watcher starts every ticket listed there that has no branch yet, two at a time. If old tickets are sitting in In Progress that you don't want the agent to touch, either move them out of In Progress, or mark them as already handled:

```sh
ticket pending | jq -r '.[].key' >> ~/.cache/claude-ticket/watch-handled
```

**What it never does:** start the same ticket twice, run more than `watch.maxConcurrent` sessions, auto-start a ticket that already has a branch (you might be working on it; you get a notification instead), or start tickets labelled `no-agent` or with nothing to work from. A ticket that can't start (for example its Epic branch doesn't exist) notifies you once, and is retried only when it changes in Jira or you run `ticket <KEY>` yourself.

| Command | Use |
|---|---|
| `ticket watch status` | Running or not, live sessions, recent log lines |
| `touch ~/.claude/skills/ticket/PAUSE` | Stop starting new tickets (running ones finish). `rm` the file to resume. |
| `ticket watch` | Run the watcher in the foreground instead (Ctrl-C to stop) |
| `ticket watch uninstall` | Remove the background watcher |

The log is in `~/Library/Logs/claude-ticket-watch.log`.

---

## 8. Day to day

| Command | What it does |
|---|---|
| `ticket` | Start a session on your In Progress ticket (asks if there are several) |
| `ticket MTP-12345` | Start on a specific ticket, in any status |
| `ticket MTP-12345 --base MTP-10900` | Override the base branch for this run |
| `ticket MTP-12345 --repos be,fe` | Override which repos it works in |
| `ticket MTP-12345 --model opus --effort high` | Use a stronger model for a hard ticket |
| `ticket MTP-12345 --investigate` | Treat it as a support ticket (investigate first); `--implement` does the opposite |
| `ticket resume MTP-12345` | Reopen that ticket's session |
| `ticket pending` | Tickets ready for pickup |
| `ticket rule "always reuse the existing DataTable"` | Turn feedback into a standing rule |
| `ticket rule --from-log` | Propose rules from the corrections you made on past tickets (grouped; you approve each) |
| `ticket review MTP-12345` | Review a ticket's changes in its own VS Code window |
| `ticket doctor` | Health check |
| `~/.claude/skills/ticket/scripts/report.sh` | One line per ticket: duration, check rounds, questions, your corrections, PR outcome, turns, tokens and model |

Inside any Claude Code session, `/ticket ...` and `/rule ...` do the same as the `ticket` and `ticket rule` commands.

**Stacked tickets.** When a ticket builds on another one that isn't merged yet, link them in Jira ("is blocked by"). The agent then cuts the branch from the blocker's branch, opens a PR against it, and notes "merge that first" in the description; the plan's `Base:` line shows it. Once the blocker merges and its branch is deleted, GitHub retargets the PR to the Epic branch.

**Teach it with `/rule`.** When you correct the agent, capture it: `/rule never add new colours, use the design tokens`. It generalises the feedback into one rule in your `AGENT_RULES.md`, sharpens an existing rule instead of adding a duplicate, and won't save a rule that contradicts a repo's `AGENTS.md` without asking. With no text, `/rule` proposes rules from the corrections you made in the current session; `ticket rule --from-log` does the same for every correction logged on past tickets, grouping repeats and never proposing the same correction twice.

**Token usage.** Every turn re-reads the conversation so far, so cost grows with turns times context size. The defaults keep it down: Sonnet at medium effort, a compact repo map (`scripts/repo-map.sh`) instead of exploring and reading whole guidance files, searches done by sub-agents, and command output kept to the lines that matter. `report.sh` shows tokens per ticket so you can compare; use `--model opus` only when a ticket needs it.

**Cleaning up, and checking a branch out yourself.** When a run ends with its PR open (and CI green), the agent removes the ticket's worktrees, so you can `git checkout MTP-12345` in your own checkout as usual. If a session window is left open, the watcher does it within 5 minutes of the session ending. A worktree with uncommitted or unpushed work is never removed; you're notified instead. If you ask the agent for more changes later, it re-creates the worktree from the pushed branch (while that branch is checked out in your own checkout, it asks you to switch away first). Set `"worktree": {"cleanup": "after-merge"}` to keep worktrees until the PR is merged instead. To see what exists: `~/.claude/skills/ticket/scripts/worktree.sh list`.

---

## Support tickets (investigate mode)

Some tickets are support issues, such as a customer's voucher not showing in HubSpot. Nobody knows yet whether they need a code fix, a data fix or just an explanation, so the agent **investigates first** and you decide once the facts are in.

**Detection.** A ticket is a support ticket when its description contains the "HubSpot linked tickets" panel, or it sits anywhere under MTP-8384, or it matches another rule in `investigate.match` (issue types, labels, parent keys). `ticket MTP-12345 --investigate` forces this mode; `--implement` forces the normal pipeline. A resumed session keeps its mode. The watcher starts support tickets before feature tickets.

**What the agent does, and doesn't do.** It reads the ticket, comments and screenshots, and the code **as production runs it**: a read-only copy of each repo at `origin/main` in `~/.manara-worktrees/_ref/`, never your checkouts. It writes numbered hypotheses (H1, H2...), then hands you a **batch of SQL queries** and waits. It has no database access and never gets any. During an investigation it creates no branch or worktree, edits nothing, and pushes nothing.

**Query handoff.** Each batch is printed in the session and saved as a `.sql` file in `~/.cache/claude-ticket/tickets/<KEY>.d/` so you can run it directly. Run it and paste the results back into the session; results are never saved anywhere else. Every query is checked before you see it: no aliases, `SELECT` only, schema-qualified tables (`lite.`), named columns, a `LIMIT`, and a header saying which hypothesis it tests. After `investigate.maxQueryRounds` rounds (default 3) it stops asking and reports with what it knows. For things outside the database (a HubSpot record, logs), it asks you a specific check instead.

**Report.** It posts a report in the session: summary, what the user saw, what happened, root cause with a confidence level, evidence (each claim cites a query, your check, or a file and line), **scope** (who else is affected), remedy, recommendation, and what's still unverified. Nothing goes to Jira until you've approved it, and Claude Code asks your permission before the comment is posted. You then pick one outcome:

| Outcome | What happens |
|---|---|
| Report only | The report is posted as a Jira comment. The ticket's status doesn't change, and nothing goes to Slack. |
| Data fix | It writes a script for you to run: a preview `SELECT`, `BEGIN`, the change, the expected row count, and a verification `SELECT`. It never commits by itself: you check the count, then `COMMIT`. Once you confirm, the report is posted with "Data fix applied". |
| Code fix | The report is posted, then the same session continues into the normal pipeline (plan, implement, review, PR), based on `main` (production), not the ticket's Epic. If the user also needs a data fix, that comes first. |

Customer data (emails, names, messages) stays in Jira and the session. It never goes into PR titles, commits, code, Slack, notifications or the run log, and the scripts mask email addresses as a safety net.

## 9. Updating

```sh
cd ~/code/manara/agent-code-for-me-workflow
git pull
./install.sh
```

This refreshes the skills, scripts and PR template, and restarts the background watcher. It never touches your `config.json`, `AGENT_RULES.md` or `.env`. New settings have defaults, so an older config keeps working; compare yours with `skills/ticket/config.json` in the repo to see what's new.

---

## 10. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `ticket: command not found` | `~/.local/bin` is not on your PATH (step 2). |
| `doctor`: Jira credentials FAIL, HTTP 401 | Wrong email or token in `.env`, or the token was revoked. Create a new one. |
| `doctor`: gh not authenticated | `gh auth login` |
| `ticket pending` is empty but your ticket is In Progress | It must be assigned to you and in project MTP. Epics are never picked up. A ticket that already has a PR in any repo is not listed. |
| Moved a ticket to In Progress, nothing opened | `ticket watch status`. If it says not running, run `ticket watch install` again. If the ticket is listed under handled tickets, start it with `ticket MTP-12345`. |
| "base MTP-XXXX not found in manara-frontend" | The ticket's Epic has no release branch yet in that repo. Ask for it to be created, or run with `--base <branch>` if you know the right one. The workflow never falls back to `main` for an Epic ticket. |
| "branch MTP-XXXX is checked out at ..." | That branch is checked out in your own checkout. Switch your checkout to another branch, then retry. |
| `git checkout MTP-XXXX` says the branch "is already used by worktree" | The ticket's worktree still exists: its session is still open, or it has unpushed work. Use that folder, close the session, or run `~/.claude/skills/ticket/scripts/worktree.sh remove MTP-XXXX` (refuses if anything is unpushed). |
| `npm` not found, or the wrong Node version | Install nvm and `nvm install 22`. The agent loads nvm through `scripts/node-env.sh`. |
| "already has a running session" | That ticket is open in another window. Use that window, or `ticket resume MTP-12345` after closing it. |
| No desktop notifications | Allow Script Editor in System Settings, Notifications. Check `~/.cache/claude-ticket/notify.log` for errors. |
| A support ticket was treated as a feature ticket (or the other way round) | Run it with `ticket MTP-12345 --investigate` (or `--implement`); the session remembers the choice. To catch similar tickets automatically, add a rule to `investigate.match`. |
| A session was stopped for running too long | It worked for `watch.maxRunMinutes` without reaching a checkpoint. `ticket resume MTP-12345` to see where it got to. |

---

## 11. Uninstalling

```sh
ticket watch uninstall
rm -rf ~/.claude/skills/ticket ~/.claude/skills/rule ~/.claude/agents/ticket-pr-reviewer.md ~/.local/bin/ticket
```

Optionally also remove the state and ticket worktrees: first check `~/.claude/skills/ticket/scripts/worktree.sh list` has nothing you still need, then delete `~/.cache/claude-ticket` and `~/.manara-worktrees`.

---

## What gets installed where

| Path | What | Overwritten on reinstall? |
|---|---|---|
| `~/.claude/skills/ticket/SKILL.md` | The `/ticket` pipeline | yes |
| `~/.claude/skills/rule/SKILL.md` | The `/rule` command | yes |
| `~/.claude/agents/ticket-pr-reviewer.md` | The PR reviewer agent (read-only tools) | yes |
| `~/.claude/skills/ticket/scripts/` | All scripts | yes |
| `~/.claude/skills/ticket/pr-template.md` | PR body template | yes |
| `~/.claude/skills/ticket/config.json` | Your settings | **no** |
| `~/.claude/skills/ticket/AGENT_RULES.md` | Your coding rules for the agent | **no** |
| `~/.claude/skills/ticket/.env` | Your secrets (mode 600) | **no** |
| `~/.local/bin/ticket` | The `ticket` command | yes |
| `~/.cache/claude-ticket/` | Per-ticket state, run log, locks, attachment cache | n/a |
| `~/.manara-worktrees/` | One folder per ticket, one worktree per repo; `_pr-review/<KEY>/` holds what the PR reviewer reads | n/a |
| `~/Library/LaunchAgents/local.claude-ticket-watch.plist` | The background watcher (only after `ticket watch install`) | by `ticket watch install` |
