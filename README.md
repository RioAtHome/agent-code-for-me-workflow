# /ticket and /rule

Manara's Claude Code workflow for developers. Each developer installs it for themselves (see INSTALL.md). You set a Jira ticket to In Progress; `/ticket` takes it from there: branch, plan, code, verify, PR, Slack. `/rule` turns your feedback on the agent's code into standing rules.

## Install

New here? Follow **[INSTALL.md](INSTALL.md)** for the full setup. The short version:

```sh
# clone next to manara-backend, manara-frontend and manara-interface
git clone git@github.com:RioAtHome/agent-code-for-me-workflow.git ~/code/manara/agent-code-for-me-workflow
cd ~/code/manara/agent-code-for-me-workflow
./install.sh      # asks for your Jira email + token, finds the repos, runs `ticket doctor`
```

Rerunning `install.sh` refreshes the prompts, scripts and PR template. It never overwrites `config.json`, `AGENT_RULES.md` or `.env`.

## Use

From any terminal:

```
ticket                          start a session that picks up your In Progress ticket
ticket MTP-12345                a specific ticket
ticket MTP-12345 --base MTP-10900 --repos be,fe
ticket resume MTP-12345         go back to that ticket's session
ticket rule "always reuse the existing DataTable"
ticket pending                  what's ready for pickup, without starting a session
ticket doctor                   health check
```

Each `ticket` session is a normal interactive Claude Code session named `ticket <KEY>`, so you can talk to the agent directly. It starts in the first `defaultRepos` repo and can reach the others.

**Notifications.** Whenever the agent stops and hands back to you (plan ready, review ready, a question, a failure, PR open), your laptop shows a notification with its last `Status:` line. Permission prompts notify too. The hooks are declared in `ticket/SKILL.md`, so they work the same when you type `/ticket` inside Claude Code or in VS Code. Turn them off with `"notify": {"enabled": false}` in config.json. On macOS they come from Script Editor; if none appear, allow Script Editor under System Settings → Notifications. With `brew install terminal-notifier`, clicking a notification brings your terminal back.

**Auto-start (`ticket watch`).** Move a ticket to In Progress and the agent starts on its own:

```
ticket watch install     # background check every 5 min via launchd (survives restarts)
ticket watch             # or: same check in the foreground, Ctrl-C to stop
ticket watch status      # installed? last session, handled tickets, recent log
ticket watch uninstall
```

When a ticket shows up as `new` in `ticket pending`, the watcher opens a new terminal window running `ticket <KEY>` and notifies you. The agent then runs up to the plan checkpoint and notifies you again. Rules:
- One ticket at a time. While a ticket session is open and its ticket has no PR yet, nothing new starts. Close the session (or open the PR) and the next one starts on the following check.
- Each ticket is auto-started at most once. Use `ticket resume <KEY>` to go back to it.
- A ticket that already has a branch is never auto-started, since you may be on it by hand. You get one notification instead.
- A Jira or GitHub failure notifies you once per distinct error.

Settings: `"watch": {"intervalMinutes": 5, "terminal": "auto"}` in config.json (`terminal` can be `auto`, `Terminal`, `iTerm` or `none`; `auto` uses iTerm if it is installed and Terminal otherwise; `none` notifies without opening a window). The first time it opens a window, macOS asks to allow automation of the terminal app; allow it. Try it safely with `WF_DRY_RUN=1 ticket watch --once`, which records nothing.

**Notifications and run log.** `notify.sh <event> <KEY> <message>` sends `waiting-plan`, `waiting-review`, `question`, `blocked` and `pr-opened` (plus `started`, `done`, `info`) by each method in `notify.methods` (`slack-dm` to yourself when `SLACK_USER_TOKEN` is set, and `os`). It never sends the same message twice in a row and never fails a run. Waiting events come from the Stop hook reading the agent's `Status: <event> <KEY> <message>` line, so they can't be forgotten. Every run appends events to `~/.cache/claude-ticket/runs.jsonl` (`log.sh`): start, plan, questions, **your corrections, verbatim**, verify rounds, PRs, finish, and later the PR's outcome (recorded by the watcher). `report.sh` prints one line per ticket.

**Worktrees: parallel tickets, your checkouts untouched.** Each ticket works in its own git worktree per repo, at `~/.manara-worktrees/<KEY>/<repo-folder>` (`worktreeRoot`). Your checkouts are never switched, stashed or required to be clean. On creation, `repos.<alias>.copyFiles` (gitignored files like `.env`) are copied from your checkout and `repos.<alias>.setup` runs once (`npm ci`, using npm's shared cache). Repos a ticket doesn't touch are symlinked to your checkouts, so `file:../manara-interface` and `../manara-backend` resolve as usual; a later worktree for that repo replaces the link. Node commands run through `scripts/node-env.sh`, which picks the version in the repo's `.nvmrc` via nvm. A ticket's worktrees are removed when its run ends with a PR open (by the agent in its terminate step, along with its PR review files, or by the watcher once the session closes), so you can check the branch out normally; `worktree.cleanup: "after-merge"` waits for the merge instead. Anything uncommitted or unpushed keeps them, with a notification. `worktree.sh list` shows them all.

**Cleanup.** Dev servers and other long-running processes the agent starts go through `scripts/proc.sh`, which records them; temp files go in `<worktreeRoot>/_tmp/<KEY>`. At the end of a run, `scripts/cleanup.sh <KEY> <outcome>` stops those processes (and any `ci.sh` still waiting), deletes the temp folder, removes the worktrees (only when the PR or report is done) and logs the result. Closing a `ticket` session does the first two as well, through a SessionEnd hook, so nothing keeps running after you close the window. Only recorded processes are stopped, never anything matched by name or port.

**Watcher guardrails.** Up to `watch.maxConcurrent` sessions at once (default 2; a session whose PR is open doesn't count), one per ticket (atomic per-ticket lock; `ticket <KEY>` refuses a duplicate). A session *running* longer than `watch.maxRunMinutes` (default 120) without reaching a checkpoint is stopped and reported; time spent waiting on you never counts. Create a `PAUSE` file in the skill folder to stop new starts (`touch ~/.claude/skills/ticket/PAUSE`). Before starting a ticket it checks `gh` auth, the base branch, the `no-agent` label (`watch.skipLabel`), and that there is something to work from (description, comments, attachments, or a parent's description). A blocked ticket notifies once and is retried only when it changes in Jira or you run `ticket <KEY>` yourself.

Inside Claude Code the same commands are:

```
/ticket                         pick up your In Progress ticket (asks if there are several)
/ticket MTP-12345               a specific ticket
/ticket --base MTP-10900        one run against a different base branch
/ticket --repos be,interface    override which repos it touches
/rule always use the existing DataTable instead of a custom table
```

`/ticket` stops twice for your approval: after the plan and before the PR (`checkpoints` in config). Before the PR it runs the repo's checks locally the way CI does. It reads the repo's `.github/workflows` fresh on every run and runs the pull-request jobs that apply to the changed files, so nothing goes stale when CI changes. `repos.<alias>.verify` in config is only for extra commands on top of CI, and is empty by default. Once the PR is open, a separate reviewer agent (`ticket-pr-reviewer`) reads the PR diff, the ticket and the repo's `AGENTS.md` with fresh eyes and returns numbered findings. You reply with the numbers to fix (`1, 3`, `all` or `none`); only those get fixed and pushed. Nothing from the review is posted to GitHub: the reviewer has only read tools, and the findings stay in your session. Turn it off with `"prReview": {"enabled": false}`. Meanwhile it waits for CI, fixes failures (mechanical fixes like formatting directly; behaviour changes only with your approval), and only reports done once CI is green.

## Where things live

| What | File |
|---|---|
| Default base, naming, repos, extra verify commands, Jira statuses, Slack | `ticket/config.json` |
| How the agent writes code | `ticket/AGENT_RULES.md` (edit by hand or with `/rule`) |
| Each repo's settled conventions | the repo's own `AGENTS.md` (read every run; wins over AGENT_RULES.md for that repo) |
| PR body | `ticket/pr-template.md` |
| Secrets | `ticket/.env` (mode 600) |

**Base branch, per ticket.** No config edit when you move between Epics. `resolve-base.sh` walks up the ticket's parents and uses the first Epic's key as the base (release branches are named after the Epic). With no Epic above the ticket, the base is `defaultBase` (`main`); `--base X` overrides both. It is resolved once per run and stored in `~/.cache/claude-ticket/tickets/<KEY>.json`, so the branch and the PR always use the same base. A resumed ticket keeps its stored base even if it was re-parented. If the Epic branch doesn't exist in a repo the ticket touches, the run stops before branching and names the repo; it never falls back to `main`. The plan shows the base and where it came from. Epics themselves are never picked up. The Story and Epic descriptions are read as background only.

Template placeholders: `{ticketKey}`, `{ticketSummary}`, `{ticketUrl}`, `{prTitle}`, `{prUrl}`, `{message}`.

## Scripts

All in `ticket/scripts/`. Data goes to stdout and errors to stderr, and every failure exits non-zero with a one-line reason.

| Script | Does |
|---|---|
| `pending.sh` | your In Progress tickets with no PR yet, `state: new \| branch-exists` |
| `jira.sh list \| get KEY \| attachments KEY \| transition KEY STATUS` | Jira; `attachments` downloads images/PDFs to `~/.cache/claude-ticket/KEY/` for the agent to look at |
| `resolve-base.sh KEY` | the ticket's base: `--base`, else a stacked blocker's unmerged branch, else first Epic up the parent chain, else `main`; stored per ticket |
| `branch.sh KEY alias...` | the ticket's worktrees (same as `worktree.sh create`) |
| `worktree.sh create\|path\|remove\|list\|ref` | per-ticket worktrees; `ref` = read-only copies at `origin/<defaultBase>` for investigations |
| `node-env.sh` | source before Node commands: nvm + the repo's `.nvmrc` |
| `pr.sh KEY alias [body-file]` | push and open the PR; rerunning returns the existing PR |
| `slack.sh KEY url...` | post to Slack (`WF_DRY_RUN=1` to preview); skipped when `SLACK_USER_TOKEN` is empty |
| `doctor.sh` | health check |
| `notify.sh <event> <KEY> <message>` | notification by every configured method; also the Stop/Notification hook handler |
| `log.sh <event> <KEY> [json]` / `report.sh [KEY]` | append to the run log / one line per ticket, with turns, tokens and model |
| `corrections.sh pending\|mark` | logged corrections not yet turned into rules (for `/rule --from-log`) |
| `mode.sh KEY [--investigate\|--implement\|--detect-only]` | support ticket (investigate) or feature work (implement), by rule; stored per ticket |
| `queries.sh check\|save\|datafix` | check SQL against the investigation rules, enforce query rounds, save batches and data-fix scripts for you to run |
| `repo-map.sh KEY alias` | compact index of a repo: AGENTS.md sections with line numbers, npm scripts, PR workflows, layout |
| `pr-review.sh KEY` | write the PR diff, ticket and repo guidance to `<worktreeRoot>/_pr-review/KEY/` for the reviewer agent; reads GitHub only |
| `ci.sh KEY alias` | wait for the PR's CI checks; JSON result with the failed jobs' log excerpts |
| `commit.sh KEY alias [message]` | commit staged changes with `commitPattern` (default `{author}/[KEY]: <Jira summary>`, `author` from config or your git name), no trailers |
| `cli.sh` | the `ticket` command (`~/.local/bin/ticket` runs it) |
| `watch.sh [--once\|install\|uninstall\|status]` | auto-start In Progress tickets |

`WF_BASE=<branch>` overrides the resolved base (what `--base` does).

## Tests

```sh
for t in tests/*_test.sh; do bash "$t"; done
```

These run offline against throwaway git repos, with `gh` and Jira stubbed out. `pr_slack_test.sh` makes one real Slack call with a fake token to check that Slack's error comes through.
