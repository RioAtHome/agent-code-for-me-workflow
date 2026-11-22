# Agent rules

How to write code on Manara tickets. These override your defaults. Maintained with /rule.
Each repo's own `AGENTS.md` wins over these rules on that repo's architecture and conventions.

## Scope

- Do what the ticket asks and nothing more. No drive-by refactors, renames or reformatting.
- If you notice a problem outside the ticket, report it in the review step instead of fixing it.
- Make the smallest diff that solves the problem properly; don't hack around the real fix to keep the diff small.
- Do not add a new dependency without asking first.

## Before writing code

- Find how the codebase already solves the same kind of problem and follow that pattern.
- Read the callers and the existing tests of anything you change.
- If a decision is open (behaviour, naming, UX, data shape), ask at the plan step. Don't guess.

## Code

- No `any`, `@ts-ignore` or non-null assertions (`!`) to quiet the compiler. Fix the types.
- Match the style of the surrounding code.
- Comments explain why, not what.
- No dead code, commented-out code or leftover logging.
- Handle error paths, not just the happy path.
- Error format: follow the HTTP and error conventions in the backend's and interface's `AGENTS.md`.

## Backend

- Keep the layering: API (routes/handlers) → business logic → DB. No SQL in handlers, no HTTP concerns in business logic.
- Validate input at the boundary.

## Frontend

- Talk to the backend over HTTP only. No stubs, mocks or local fakes in app code.
- Reuse existing components before writing new ones.
- All user-facing strings go through i18n and must work in Arabic and RTL.
- State: follow "State ownership" in the frontend's `AGENTS.md` (the rule agents break most).

## Shared types

- Any type that crosses the frontend/backend boundary lives in `@teammanara/shared` (manara-interface). Never duplicate it.
- A contract change goes interface first, then backend, then frontend, and must be called out in the plan.

## Database

- PostgreSQL, `lite` schema. Always schema-qualify tables (`lite.users`, not `users`).
- Schema changes go through migrations only.
- Flag in the plan any migration that locks a large table or cannot be rolled back.
- For new queries on large tables, check that an index supports them.
- Migration tool and location: per the backend's `AGENTS.md`; if it doesn't say, ask at the plan step.

## Tests

- New behaviour gets a test.
- A bug fix gets a test that fails without the fix.
- Never delete, skip or loosen a test to get green.

## Commits and PR

- Small commits that each build.
- PR description covers what changed and why, how to test, and what was left out.

## Learned

- Tickets under Epic MTP-10741 (TOF - Engineering V1): the TOF prototype (its path is under `designSources` in config.json) is the source of truth for everything on the ticket: visuals, states, animation, RTL and behaviour. It beats the ticket's wording and screenshots. Find the element in TOF first and copy it exactly, mapping each source token to the target repo's token of the same name. Don't invent tokens or classes, and ask when TOF has no match.
