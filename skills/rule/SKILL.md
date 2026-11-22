---
name: rule
description: Turn the developer's feedback on the /ticket agent's work into a standing rule (coding rules, config mechanics, or the /ticket pipeline). Run only when the developer types /rule.
argument-hint: "<feedback in your own words> | --from-log"
disable-model-invocation: true
allowed-tools: Bash(${CLAUDE_SKILL_DIR}/../ticket/scripts/corrections.sh *)
---

# /rule

Feedback: `$ARGUMENTS`

You turn the developer's feedback into a durable change so the /ticket agent behaves better next time. The files live in the ticket skill, next to this one:

- `${CLAUDE_SKILL_DIR}/../ticket/AGENT_RULES.md`: how the agent writes code.
- `${CLAUDE_SKILL_DIR}/../ticket/config.json`: mechanics (base branch, naming patterns, repos and verify commands, Jira statuses, Slack channel, checkpoints).
- `${CLAUDE_SKILL_DIR}/../ticket/SKILL.md`: the /ticket pipeline (step order and behaviour).

## 1. Route

Decide where the feedback belongs:

- **Coding behaviour** (what code to write and how, testing, scope, style, conventions) → AGENT_RULES.md.
- **Mechanics** (a name, pattern, path, status, channel, command, checkpoint on/off) → config.json. Edit the value, keep the file valid JSON (check with `jq . config.json`), and change nothing else.
- **Pipeline order or behaviour** (what /ticket does when, what it asks, what it reports) → ticket/SKILL.md. Show the developer the exact edit and ask before saving.

Never put coding rules into config.json or SKILL.md, or mechanics into AGENT_RULES.md. Feedback that mixes two kinds becomes one change in each file.

Each Manara repo has its own `AGENTS.md` (the team's settled decisions), and /ticket follows it over AGENT_RULES.md. Before saving a coding rule, check the `AGENTS.md` of the repo it concerns (repo paths are in config.json):

- Already covered there: don't duplicate it. Tell the developer which section covers it; save nothing unless they want a sharper personal version.
- Contradicts it: say so and ask before saving. A personal rule can't override a settled team decision without a design decision.
- Never edit a repo's `AGENTS.md` or `CLAUDE.md`. They belong to the team, and this setup adds nothing to Manara repos.

## 2. AGENT_RULES.md

1. Read the whole file first.
2. Generalise the feedback into a one or two line instruction that still makes sense on a different ticket. Drop ticket-specific names unless the rule is genuinely about them. Write it as an instruction ("Do X", "Never Y"). Add the reason in a few words when it isn't obvious.
3. Compare it with every existing rule:
   - An existing rule already covers it: sharpen that rule in place. Don't add a second one.
   - An existing rule contradicts it: replace that rule. Never leave two rules that disagree.
   - Otherwise: add it to the section it fits. Use `## Learned` only when no section fits.
4. Keep the file short. Edit the minimum lines.

## 3. No feedback text

If `$ARGUMENTS` is empty, look back over this session for corrections the developer made to the agent's code or approach. Propose one rule per distinct correction, each with its target file, and ask which to save. Save only what they approve.

## 3a. `--from-log`: learn from finished tickets

If `$ARGUMENTS` is `--from-log`, work from the corrections the developer made in past /ticket runs instead of this session:

1. Run `${CLAUDE_SKILL_DIR}/../ticket/scripts/corrections.sh pending`. It returns the logged corrections not yet reviewed, as `[{id, ticket, stage, text}]`. If it's empty, say so and stop.
2. Group corrections that say the same thing, even in different words and on different tickets. A correction that only made sense for its ticket (e.g. "base this on MTP-10799", "don't build this one") is a one-off: it gets no rule.
3. For each group that would apply beyond its ticket, draft one rule as in section 2, with its target file, and run the checks from section 1 (the repo's `AGENTS.md`, existing rules to sharpen or replace).
4. Show the developer a numbered list: the proposed rule, the target file, and the corrections behind it (ticket and their words). List the one-offs separately in a line each, so they see nothing was dropped silently. Ask which to save.
5. Save only what they approve, as in section 2.
6. Then mark **every** correction you showed them as reviewed, saved or not, with `${CLAUDE_SKILL_DIR}/../ticket/scripts/corrections.sh mark <id> [id...]`, so none is proposed again.

## 4. Reply

Reply with only the file path and the exact lines added or changed (before → after for a change). Nothing else.
