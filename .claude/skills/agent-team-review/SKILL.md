---
name: agent-team-review
description: Use when asked to review a branch, PR, commit range, or diff "with a team", "with multiple agents", "multi-agent review", "committee review", or "thoroughly before merge" in any repository, or when deciding whether a change is big enough to justify parallel reviewer sub-agents at all.
---

# Agent team review

An orchestrator sizes the team to the diff, gives each reviewer one lens and a clean brief, runs them
in parallel, then verifies, dedupes and ranks what comes back. Independence and evidence are what make
several reviewers better than one; extra reviewers on a small diff only add cost (multi-agent runs use
roughly 15x the tokens of a single chat).

| Idea | Source (Anthropic) |
|---|---|
| Scale agent count to task difficulty; brief = objective, output format, boundaries | *How we built our multi-agent research system* |
| Parallel reviewers → verify → dedupe → rank by severity | *Bringing Code Review to Claude Code* |
| Voting; evaluator-optimizer loop | *Common workflow patterns for AI agents* |

## 1. Pin the diff

`<TIP>` is the range end the user gave, else `HEAD`. If `HEAD` is past `<TIP>`, list the later commits
in the report — they may already fix what reviewers find.

```bash
git rev-parse <BASE> <TIP>               # both must resolve
git diff --shortstat <BASE>...<TIP>      # must be non-empty; note changed lines
git log --oneline <BASE>..<TIP>
```

Bad ref or empty diff: report and stop.

## 2. Size the team — decide before writing any prompt

**Changed code lines** = insertions + deletions in source, test, config and build files. Exclude
prose (`*.md`, `*.txt`), lockfiles and generated files. Test code counts.
**Concerns** = distinct layers touched: auth/security, routing/API, data/persistence, infra/build/deploy,
UI, tests-only. When lines and concerns point to different rows, take the larger team.

| Changed code lines | Concerns touched | Team |
|---|---|---|
| < 80 | one | **No team.** Review it yourself in one pass. Tell the user why. |
| 80–400 | one or two | **3 reviewers** |
| > 400, or crosses layers (auth + data + infra, API + client) | 3+ | **4 reviewers; 5 if 5+ lenses qualify**, never more |

If the user explicitly asks for a team on a below-threshold diff, run exactly 2 (Correctness +
Adversary), put any rule/spec files in both briefs' Material, and state in the report's `Team:` line
that the diff is below threshold and more reviewers would duplicate work.

## 3. Pick lenses

Every team of 3+ includes **Correctness** and **Adversary**. Fill remaining seats from what changed:

| Diff touches | Add lens |
|---|---|
| auth, sessions, cookies, input parsing, crypto, secrets, permissions | Security |
| tests, or production code without matching tests | Tests |
| an issue/spec/PRD exists | Spec |
| repo has written rules (CLAUDE.md, CONTRIBUTING, ADRs) | Repo rules |
| hot paths, queries, loops over unbounded data | Performance |

More lenses qualify than seats → fill in this order: Security, Spec, Repo rules, Tests, Performance.
Name the lenses left out in the report. "Spec" means a document saying what the change should do. If
the diff edits that document, the Spec brief points at the version at `<BASE>` as the requirement.

The Adversary's job: "Assume this change should be rejected; find the evidence the other lenses would
miss — a check that can never fail, a silent behaviour change, a rule met in letter not spirit.
Approve only if the search comes up empty."

## 4. Write each brief — exactly these parts, in this order

1. **Objective** — one sentence: the lens's question about this diff.
2. **Material** — repo path, the diff command, the commit list, spec/rule file paths (or "none").
3. **Lens** — what this reviewer checks.
4. **Not yours** — one line naming the other lenses on the team, so the reviewer skips their ground.
5. **Constraints** — must not edit, stage or commit; may read anything and run read-only git. Exactly
   one reviewer (Tests if on the team, else Correctness) may also run the test suite — parallel
   builds collide on shared output directories.
6. **Output contract** (paste verbatim):

   > Reply with only:
   > ```
   > VOTE: APPROVE | REJECT
   > FINDINGS:
   > - [Critical|Important|Nit] <path>:<line> — <what is wrong> — evidence: "<verbatim quote from diff, file, or command output>"
   > ```
   > For something missing (an absent test, a rule unmet across files), use `<path>` of the nearest
   > file and quote the rule or spec line it violates as the evidence.
   > `FINDINGS: none` if none. Critical = data loss, security hole, or broken main path. Important =
   > wrong behaviour, failed requirement, or breach of a written repo rule. Everything else is Nit.
   > Under 350 words.

The brief carries the material and the lens. Your own suspicions about the diff go to step 6, where you
check them yourself — a reviewer handed your hypothesis confirms it instead of finding its own.

## 5. Dispatch

All reviewer calls in **one message**, each a fresh context. No reviewer sees another's output.
Wait for all; if one returns malformed or empty, re-run that one once. Still malformed → record it
as "no ballot" in the report and continue.

## 6. Verify, dedupe, rank

1. **Verify** every Critical/Important: open the cited `path:line` and confirm the quoted evidence is
   there and means what the reviewer says. No location or no quote → downgrade to Nit. Wrong → drop it,
   listing it under "Rejected" with one line why.
2. **Check your own suspicions** from step 4 the same way; add confirmed ones tagged
   `found by: orchestrator`. Unconfirmed suspicions are not reported.
3. **Dedupe**: same location + same root cause → one finding, tagged with every lens that raised it.
4. **Rank**: Critical, then Important, then Nit.
5. **Settle disagreements with evidence** (code, a test run), never by headcount.

## 7. Report

```
## Team review: <BASE>...<TIP> (<n> commits, <n> files, +<a>/-<d>)
Team: <lens list> (<n> reviewers, parallel) | or: "No team — diff below threshold"
Left out: <lens — why> | No ballot: <lens, if any> | Later commits past TIP: <list, if any>
Votes: <APPROVE count>/<n>

| # | Severity | path:line | Finding | Found by |
|---|---|---|---|---|

Rejected findings: <claim — why dropped>
Checked and clean: <areas a lens covered with no findings>

VERDICT: PASS | CHANGES REQUESTED | BLOCK — <one-line reason>
```

Verdict rule: any verified Critical → **BLOCK**; any verified Important → **CHANGES REQUESTED**;
otherwise **PASS** (votes are informational unless the user asked for a voting gate, in which case PASS
also requires a majority APPROVE).

## 8. Fix loop (only when the user asks you to fix)

Evaluator-optimizer, bounded:
1. Fix verified Critical/Important findings only — Nits are out of scope.
2. Re-run **only the lenses that raised them**, same BASE, new TIP.
3. At most **2 rounds**. Still failing → stop and report remaining findings to the user.

## Common mistakes

| Mistake | Effect |
|---|---|
| Team on a 40-line diff | Three reviewers repeat one reviewer's findings at 3x+ cost |
| No Adversary lens | Every reviewer checks what the author intended; nobody hunts for what breaks |
| Seeding briefs with your own findings | Reviewers anchor on them; independence lost |
| Reviewers sequential, or shown each other's reports | One opinion, sampled several times |
| Passing findings through unverified | False positives reach the user as if confirmed |
| Fixing Nits inside the fix loop | Scope creep; loop never converges |
