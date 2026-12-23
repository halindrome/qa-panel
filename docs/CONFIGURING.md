# Configuring

**Most projects need no configuration.** Branches are derived from the MR/PR at runtime,
so a single repo with an `origin` remote works out of the box. Everything below is
optional.

The fastest path is `/qa-init`, or directly:

```bash
bash lib/init.sh check    # read-only: what is present, what is missing
bash lib/init.sh config   # write/update the project config
bash lib/init.sh token    # store + verify a QA agent token
```

## Resolution order

Three layers, merged recursively, later winning: a project can override one nested key
without restating its block.

| Layer | Path | Holds |
|---|---|---|
| shipped | `config/defaults.json` | policy defaults |
| user | `~/.config/qa-panel/config.json` | credentials, approval policy |
| project | `<repo>/.claude/skills/qa-cycle/config.json` | targets, schema paths |

The split is deliberate: a project should never restate credentials, and a user config
should never need to know a repo's layout. The project file contains no secrets and
belongs in version control.

## `forge` — only needed when the hostname does not say

The forge is detected from the `origin` remote: a URL containing `gitlab` selects the
GitLab backend, `github` selects GitHub. That covers gitlab.com and github.com with no
configuration at all.

It does **not** cover a self-hosted GitLab at `git.example.com` or a GitHub Enterprise
instance — neither hostname contains either string. Rather than guess (a GitHub repo
driven through `glab` fails ten steps later in ways that look like an auth problem),
preflight stops with exit 2 and asks you to say which it is:

```json
{ "forge": "gitlab" }
```

`QA_FORGE=gitlab|github` in the environment overrides the config key for a single run.

## `schema.files` — the one setting worth stopping for

```json
{ "schema": { "files": ["db/template.sql"], "runbook": "docs/runbooks/schema.md" } }
```

These are the file(s) a provisioner reads to create a new instance. A change to one arms
a **mandatory human approval gate**: the QA agent may add a second approval but never the
first, and no flag relaxes it.

**This is not "files containing SQL."** Migrations and per-table artifacts are not the
schema. Matching is by path only — never by content — because content scanning matches
DDL in test fixtures, comments, and even test labels. See
[CASE-STUDIES.md](CASE-STUDIES.md) §schema-drift for what that cost.

**Either spelling of a monorepo path works.** For a target rooted at `apps/api`, both
`apps/api/db/template.sql` and `db/template.sql` match — the target's own path prefix is
stripped before matching. This used to matter: a submodule target's `git diff` prints
`db/template.sql`, so a superproject-relative config matched nothing and the gate reported
`detected=false, state=checked` on an MR that *did* change the schema.

**Leaving it empty is a real choice with a real consequence.** The gate reports
`schema.state = skipped:not-configured`, which is an *absent* check, not a passing one.
Nothing silently claims to have verified your schema.

Note the gate only catches changes *to* those files. Code that reads a column the schema
file never gained is caught by the `schema-propagation` review lens instead — enable it
with a target's `schema` lens tag.

## `targets` — only for a monorepo

Needed only when components are reviewed as independent MRs. `scope` is the
commit-message token used for fix commits (`fix(<scope>): address QA round N`). There is
no base-branch setting: every round uses the MR/PR's own target branch.

```json
{
  "targets": {
    "api": { "path": "apps/api", "remote": "origin", "scope": "api",
             "security_stage": true, "lens_tags": ["schema", "api"] }
  }
}
```

`lens_tags` must be an **array**. A scalar silently disables every conditional lens for
that target, so preflight rejects it rather than degrading quietly. Known tags — these
are **tags, not lens names**; each enables the lens beside it:

| tag | enables lens | the contract it checks |
|---|---|---|
| `schema` | `schema-propagation` | schema changes reach the provisioning schema file; no code depends on schema it lacks |
| `api` | `api-envelope` | response/error shape, nullability, units, compatibility of public interfaces |
| `ui` | `ui-styling` | design tokens and shared components, framework render rules, accessibility basics |
| `perf` | `performance` | no material regression on hot paths or scaling dimensions |

`worktree: true` (per target, default off; qa-panel 0.6.0 or later, which also ships
`lib/qa-cleanup.sh` — an older copy ignores the key and checks the branch out in place)
runs each MR's rounds in a detached worktree
of the target's checkout, at `<qa_scratch>/wt`, instead of checking the MR branch out in
the checkout itself. The checkout is never moved, and since the concurrent-round guard
keys on the tree's path, rounds for several MRs on one target can run at once. Later
rounds of the same MR reuse the tree. `preflight.json` reports the target inside the tree
as `target_abs` (the same subdirectory, for a target that is one) and the configured
checkout as `checkout_abs`; the statusline matches the round to the checkout. When codebase-memory-mcp is available, the
tree (not the repo root) is what preflight indexes and names to the lenses as their CMM
project, so the graph shows the MR's code: a full index on the first round (about 11 s for a
42k-node repo), incremental afterwards. Verify runs in that fresh tree, so a
target whose tests need installed dependencies must have a `verify.command` that installs
them. Every round removes what earlier rounds on this checkout left once their MR is
merged or closed (the tree, its CMM project, the scratch dir) and lists those MRs in
`preflight.json` as `worktrees_removed`. A live round, an open MR, a dir another user
owns, and a dir another cleanup holds locked are left alone silently. Anything else kept
is named, with its reason, in a `worktree_kept` warning: for example an MR whose state
cannot be read, or a tree holding work (uncommitted or untracked files, or commits that
neither a remote nor the MR's head has). The removal is `lib/qa-cleanup.sh`, which callers such as a post-merge script run
directly: `qa-cleanup.sh <scratch-dir>...` or `qa-cleanup.sh --sweep [--checkout <dir>]`
(every `qa-cycle-*` dir under the scratch root, plain rounds included). It prints
`{"removed":[…],"kept":[…]}`, never touches an open MR, and takes a per-dir lock, so a
caller and preflight can run it at once. It also clears a dir whose MR it cannot look
up (no readable `preflight.json`, or a checkout that no longer exists) once nothing in
it has changed for 7 days, unless it holds a `wt/`. A dir named on the command line or
found by a plain `--sweep` qualifies; a `--checkout` sweep skips such dirs, since they
match no checkout. Do not also remove trees yourself. The tree stays detached at the MR head and never checks the branch out, so
the author can keep the branch open in their own checkout or worktree; fixes are pushed
with `git push <remote> HEAD:refs/heads/<branch>`. A force-pushed MR is followed. A tree
holding uncommitted changes, or commits the remote never had, is not moved: preflight
exits 4 and says which.

The three core lenses — `contract-security`, `regression-edges`, `test-quality` — always
run. Every lens's shipped text is generic; to teach a lens your project's own rules, see
[`lenses`](#lenses--project-conventions-per-lens).

Writing the lens name (`ui-styling`) instead of the tag (`ui`) is the common mistake: it
is not fatal, but the tag is inert and preflight warns `unknown_lens_tags`. The
authoritative list is `KNOWN_LENS_TAGS_RE` in `lib/preflight.sh`.

## `contract` — where acceptance criteria come from

Every round verifies the MR against a contract: the linked ticket's acceptance criteria
when one can be found, otherwise criteria synthesized from the MR title and description.

```json
{ "contract": { "tracker": "auto", "ticket_pattern": "[A-Z]+-[0-9]+", "min_description_length": 200 } }
```

| `tracker` | references looked for | fetched by |
|---|---|---|
| `auto` (default) | — | `jira` when an MCP server or plugin named `jira` is registered, else `forge` |
| `jira` | ids matching `ticket_pattern` | the Jira MCP (`mcp__jira__jira_get`) |
| `forge` | `#123` and `…/issues/123` | the GitHub or GitLab CLI you already use for the MR |
| `none` | nothing | — always synthesized |

Set `tracker` explicitly when `auto` guesses wrong — most often a Jira MCP registered
under another name. `ticket_pattern` applies to `jira` only. An MR with no ticket and a
description shorter than `min_description_length` characters is blocked rather than
reviewed against nothing.

None of this degrades silently: an unknown `tracker`, an invalid `ticket_pattern`, and a
round whose referenced tickets could not be fetched each raise a warning, and the last
records `contract_source=ticket-unfetched` instead of a plain synthesized contract.

## `qa_agent` — optional second identity

Used only for round notes and approvals. Fix commits and pushes always use the
developer's own credentials.

```json
{ "qa_agent": { "token_env": "QA_AGENT_TOKEN",
                "token_file": "~/.config/qa-panel/qa-agent-token",
                "expected_username": "qa-bot" } }
```

Resolution is env var first, then file. `token_env` must be an exported variable name
(`[A-Za-z_][A-Za-z0-9_]*`), or `""` to use the file alone; anything else is a preflight
usage error (exit 2). `expected_username` is verified at preflight; a
mismatch degrades to the developer identity and skips approval rather than posting under
the wrong name.

Use `lib/init.sh token` rather than writing the file by hand — it verifies the token
against the forge *before* storing it, sets mode 600, and records the resolved username.
A stored-but-wrong token is worse than none, because the setup looks complete while
every note posts under the wrong identity.

**Never commit a token.** It lives outside the repo; `.gitignore` covers `*token*` as a
backstop, and CI fails on secret-shaped literals.

## `qa_agent.approval` — when the agent may approve

```json
{ "qa_agent": { "approval": {
    "min_clean_round": 2,
    "tiny_mr_relax_to_round_1": true,
    "tiny_mr_max_lines_changed": 50,
    "unapprove_on_dirty_reround": true,
    "allow_deferred_findings_exit": true } } }
```

`min_clean_round_by_target` overrides `min_clean_round` by the MR's target branch:

```json
{ "qa_agent": { "approval": {
    "min_clean_round_by_target": [ { "target_branch": "epic/*", "min_clean_round": 1 } ] } } }
```

- `target_branch` is a shell glob (`*` also matches `/`). If several entries match, the
  highest `min_clean_round` wins.
- A target listed in `protected_branches` (exact names) is never relaxed below
  `min_clean_round`, though an entry may raise it. Put every branch that must keep full
  review in that list.
- A round made eligible only by the override is approved only while HEAD is still the
  head the panel reviewed (`sync.head_sha`). Any fix commit, minor ones included, needs
  another round.
- An invalid list (an entry without a non-empty `target_branch` or an integer
  `min_clean_round >= 1`) is ignored as a whole, with a `min_clean_round_by_target_invalid`
  warning.
- preflight reports the result as `effective_min_clean_round`, and
  `min_clean_round_relaxed` says whether eligibility rests on the override.

`allow_deferred_findings_exit` is the escape hatch for a cycle that ends on diminishing
returns with findings still open. Without it, taking the panel's own advice to stop makes
an MR permanently unapprovable — an endless cycle becomes a stuck one. It requires a
human to defer each remaining finding explicitly, enumerated in a posted note. See
[CASE-STUDIES.md](CASE-STUDIES.md) §stop-rules-need-exits.

## `lenses` — project conventions per lens

Each shipped lens states a generic contract (see the table under `targets`). Two fields
let a user or project config specialise one, keyed by **lens name**:

```json
{
  "lenses": {
    "api-envelope": {
      "extra": "Every response is {ok, error, data}; callers check ok before reading data. Timestamps are integer seconds since the epoch."
    },
    "ui-styling": {
      "extra": "Colours and spacing come from the --app-* CSS custom properties only; never hex literals."
    }
  }
}
```

- **`extra` is appended** to the lens prompt under `### Project conventions`, after the
  generic focus. This is what you normally want: the lens keeps its general checks and
  also enforces yours. The `api-envelope` and `ui-styling` lenses judge against these
  conventions when present, and against the codebase's own prevailing pattern when not.
- **`focus` replaces** the shipped text entirely. Use it only when the generic contract
  is wrong for your project, not merely incomplete, because a replacement no longer
  benefits from improvements to the shipped text.
- **The last layer wins per field.** A project `extra` replaces a user-layer `extra`
  for the same lens; they are not concatenated. Entries for different lenses in
  different layers all survive.
- It is an object rather than an array because the layers merge with jq `*`, which
  merges objects key by key but replaces an array whole.
- A non-object entry, a `focus` that is not a non-empty string, or a non-string `extra`
  stops preflight (exit 2): a silently dropped convention is a lens that stops enforcing
  it while reporting normally, and an empty `focus` would erase the lens's mandate. An
  `extra` of `null` or `""` is allowed, and is how a later layer unsets an inherited one.
  An unknown lens name warns `unknown_lens_config_keys`. Projects extend the shipped
  lenses; they cannot add new ones.
- **The project config is trusted input, and it is read from the branch under review.**
  An MR that edits it can change what this round's lenses are told to check, the
  security lens included, just as it can already change `verify.command` or the review
  model. The edit is visible in the diff; review a change to
  `.claude/skills/qa-cycle/config.json` as you would a change to CI.

### Per sub-project, in a monorepo

A target can carry its own `lenses`, with the same shape. It applies on top of the
top-level `lenses` for that target only, so one sub-project's conventions do not reach
the others:

```json
{
  "lenses": { "regression-edges": { "extra": "Applies to every target." } },
  "targets": {
    "api":   { "path": "apps/api", "lens_tags": ["schema", "api"],
               "lenses": { "api-envelope": { "extra": "Every response is {ok, error, data}." } } },
    "rpc":   { "path": "apps/rpc", "lens_tags": ["api"],
               "lenses": { "api-envelope": { "extra": "JSON-RPC 2.0 result/error objects." } } }
  }
}
```

The order is shipped text, then top-level `lenses` (user layer, then project layer), then
`targets.<name>.lenses`, the last winning per field. Put a rule at the top level only when
it is true of every target that enables the lens.

Preflight writes the resolved result to `$QA_SCRATCH/resolved-catalog.json`, which is the only
catalog the lenses read. Inspect it to see exactly what each lens was told.

## `review` — panel shape

The panel is the three core lenses plus whatever the target's `lens_tags` and the schema
signal enable, capped at 6, the measured concurrency ceiling for agent grandchildren,
which keeps the panel a single wave. To narrow a review, narrow a target's `lens_tags` —
**never** manage cost by downgrading the model. A cheaper reviewer is a weaker reviewer,
which defeats the point of the cycle.

### Which model reviews

```json
{ "review": { "model": "opus", "lens_models": {}, "allowed_models": ["opus", "fable"] } }
```

These are the shipped defaults. Every lens runs on a **named** model — `lens_models[<lens
name>]`, else `model` — and never on your session's model, so starting `/qa-cycle` from a
Haiku session still gets a frontier panel. `allowed_models` is the floor: an enumerated
list, matched as a case-insensitive substring (`opus` admits `claude-opus-5` and
`opus[1m]`). Preflight exits 2 if any configured model, or an empty `model`, is not on it,
and `run-panel.sh` checks the model each lens *actually ran as*: a lens below the floor is
recorded as `model_below_floor` and its findings are discarded. The `qa-manager` and
`qa-reviewer` agents pin `model: opus` for the Agent-spawned paths (the manager itself,
the sequential fallback, the fix-diff review).

`allowed_models` replaces rather than extends the default (jq `*` does not merge arrays).
Widening it is a deliberate statement about which models may review — not a way to make
a round start.

### If you also run the ponytail plugin

Ponytail injects rules for *writing* code into every session and subagent. The fix step
keeps them, with `fix-mandate.md` ranked above them, and `run-panel.sh` switches the plugin
off for each lens. The manager and the fix-diff reviewer are Agent subagents, which a
plugin cannot exempt for you; add this to `env` in your Claude Code `settings.json`:

```json
{ "env": { "PONYTAIL_SUBAGENT_MATCHER": "^(?!qa-panel:)" } }
```

Every other subagent still gets ponytail's rules.

## `second_opinion` — reviewers from other model providers

`--double`, `--triple` and `--reviewer=<name>` add a review from a model outside the
panel. Each reviewer is any OpenAI-compatible chat-completions endpoint — a hosted
provider or a local server — and none are configured by default; with an empty list
the flags stop with a message rather than skipping silently.

```json
{
  "second_opinion": {
    "reviewers": [
      { "name": "hosted", "endpoint": "https://<provider>/v1/chat/completions",
        "model": "<model-id>", "api_key_env": "SECOND_OPINION_KEY" },
      { "name": "local", "endpoint": "http://localhost:1234/v1/chat/completions",
        "model": "<local-model-id>", "max_tokens": 16000 }
    ]
  }
}
```

- `--double` runs the first reviewer, `--triple` the first two, `--reviewer=<name>` that
  one. Findings are tagged `[<name>]` and merged with the panel's.
- `api_key_env` **names** the environment variable holding the key; the key itself never
  goes in config. Omit it for an unauthenticated local server. Preflight reports
  `key_present` per reviewer, and a selected reviewer without its key stops the round
  before it starts.
- Optional per reviewer: `max_tokens` (8192), `timeout_seconds` (600), and
  `max_input_bytes` (400000). Changed-file contents beyond `max_input_bytes` are left
  out and named in the review; the diff is always sent whole.
- `name` is the tag in the round note: lowercase letters, digits, `.`, `_`, `-`.

A second opinion sees the diff, the changed files and the contract, with no tools —
it cannot trace a caller or open an unchanged file. It is a cross-check, not a lens.

## `flags` — defaults for `/qa-cycle` flags

Flags apply to one invocation, so a second opinion you always want has to be retyped on
every round, and forgetting it on round 2 quietly drops it. Set it once instead:

```json
{ "flags": { "double": true, "non_interactive": true } }
```

| key | same as | type |
|---|---|---|
| `double` | `--double` | boolean |
| `triple` | `--triple` | boolean |
| `reviewer` | `--reviewer=<name>` | a configured reviewer's `name` |
| `non_interactive` | `--non-interactive` | boolean |

- **The command line still wins.** `--single` turns a defaulted second opinion off for
  one run; `--interactive` does the same for `non_interactive`. Each round says which
  settings came from config.
- **Two flags cannot be defaulted:** `--auto-approve` and `--skip-contract-verification`.
  Approval and reviewing without a contract are each asked for by name, every time.
  Putting either under `flags` gets a `flag_default_ignored` warning, not a silent
  approval.
- **A default that cannot work is dropped with a warning**, not obeyed and not hidden:
  `double` with no `second_opinion.reviewers`, `triple` with fewer than two, a `reviewer`
  that is not configured, or a value of the wrong type.
- Put it in the **user** config to apply it everywhere you work, or in a **project**
  config to apply it to everyone who reviews that repo.

## `verify` — how a fix is checked before it is committed

Normally **empty**. The target's own test entry point is *discovered* (Makefile `test`,
`scripts.test`, `tox.ini`, `go.mod`, …), because your project already declares how it is
tested and a copy kept here would drift.

```json
{ "verify": { "command": "", "timeout_seconds": 900 } }
```

`command` — set only when detection is wrong, and prefer the per-target form
`targets.<name>.verify.command`, which wins. An override must name **another entry point
the project already provides** — never a piece lifted out of a detected recipe. A `test`
target is an interface; its recipe may bring up a container, seed fixtures, or wait on a
database, and a partial invocation still exits zero, so what you lose is lost silently.

`timeout_seconds` — how long the run may take before it is killed (TERM, then KILL, on the
whole process group). Detection proves an entry point *exists*; it never proves the command
*terminates*, and nothing checks that it is autonomous. A `scripts.test` that resolves to a
watcher, or a suite that reads stdin, would otherwise block the round forever. The runner
closes stdin and exports `CI=1`, which handles most of it; this is the backstop.

### The learned bound

The flat ceiling is safe but blunt: a 20-second suite that wedges still burns the whole
allowance. So the bound is also learned from how long this target's gate has actually taken.

```json
{ "verify": { "baseline": {
    "min_samples": 3, "window": 10, "multiplier": 5, "floor_seconds": 60
} } }
```

`multiplier` × the median of the last `window` durations, never below `floor_seconds` and
never above `timeout_seconds`. Below `min_samples` there is no baseline and the run reports
`limit_source: configured` — it does not invent one. **`min_samples: 0` turns the learned
bound off** and leaves the flat ceiling. Per-target `targets.<name>.verify.baseline` wins,
and merges over these rather than replacing them.

These are defaults, not laws — they were first chosen against one project's suite, so tune
them to yours. Two rules govern what gets measured:

- **Only the declared `verify.command` is recorded.** A round runs other commands through
  the same helper — a red-first check on one test file is seconds where the suite is
  minutes — and pooling them would let the narrow run set the bound for the suite.
- **Only runs that terminated are recorded.** Recording a timeout would ratchet the bound
  upward using the number that means "this did not finish".

Durations live outside the repo, in `~/.config/qa-panel/verify-timings/`: they are
observed local data, not configuration, and one machine's timings are wrong for another's
hardware. Delete a file there to reset that target's baseline.

A killed run reports `timeout`, which is **not** a pass: like `none-found` it means the
round has no execution evidence, and the round note says the fixes went unverified. Raise
`timeout_seconds` for a genuinely slow suite; for a watcher, name the non-watch entry point
in `command` instead.
