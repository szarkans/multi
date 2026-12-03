# Changelog

## 1.26.0 — 2026-12-03

- Added: Antigravity (`agy`) and Devin CLI work as hosts — `host-detect.sh` names them (ancestor `agy`/`antigravity`/`devin`, marker `ANTIGRAVITY_AGENT=1`), and every skill's host line lists their `/multi:<name>` commands. Verified end to end: `agy plugin install` converts the Claude plugin on its own, `/multi:ask` expands, the model finds `scripts/probe.sh` under `~/.gemini/config/plugins/multi` by itself.
- Added: OpenCode 2.3 installs with one command — `opencode plugin add github:szarkans/multi`. `package.json` now declares the server entrypoint (`exports["."]`/`./server` → `harnesses/opencode/index.js`) and the `@opencode/plugin` SDK dependency the package loader scans for. The clone-path `plugins` entry still works and covers older releases.
- Changed: every harness now has a one-line install in the README — `omp plugin install github:szarkans/multi`, `devin plugins install szarkans/multi`, `agy plugin install <github-url>`, `gemini extensions install <url>`, plus `npx skills add szarkans/multi` for everything that reads SKILL.md. INSTALL.md gained Antigravity and Devin sections and a harness/sigil table row each; the English README finally links it. One honest quirk documented: Devin injects the repo's root `AGENTS.md` as an always-on rule for plugin users — there is no manifest switch to exclude it, so it stays and says so.

Eleven days of the run journal (268 review runs) were independently audited and the audit itself re-verified; these are the fixes that survived the re-check:

- Fixed: the findings regex accepted any token as its optional author-tag, so a finding line whose path was split by a space or line wrap (`install.s h:32`) parsed as `file=h` — 110 of 1012 journaled findings carried one-letter paths, all of them tails of real extensions (`.sh`→`h`, `.py`→`y`). The path must now contain a dot or a slash, the literal `FILE:` prefix models copy out of the prompt template is consumed explicitly, and bare template junk (`FILE:885 | LOW | …`, a LINE with no file) is dropped instead of inventing findings. Cost: extensionless paths like `Makefile` no longer parse — a deliberate trade. `journal.py --reparse` re-reads the archived answers with the current parser, rewrites the index rows and re-merges the verdict buckets, so a journal already written by the old parser repairs itself: on a copy of the live journal, 31 rows corrected, zero one-letter paths remain.
- Fixed: `verdict.json` was written beside `report.md` but never archived — it is in the shared-files list now, so the finding inventory survives the weekly run-dir cleanup.
- Fixed: the review prompt showed the findings format as a bare `FILE:LINE` template, and models copied it literally — the prompt now shows a concrete example line instead.
- Fixed: `claude`/`claude-headless` write API-level failures (usage limit, account block, verification hold) to stdout and can still exit 0, and the runner counted any non-empty stdout as an answer — 121 archived "answers" are `API Error:` pages, including 16 of claude-opus's 26 "ok"s. A response that starts with the CLI's own `API Error:` diagnostic now marks the backend failed with the error as the reason and is kept as a partial. This is a harness signature at byte zero of stdout, not model-text parsing.
- Fixed: devin deaths were mostly transient and nobody retried them — 9 rate limits carrying `"retryable": true` (reset in 27–33s for the request limit, 5–10min for free-model) plus 5 `empty_response` deaths in the first 16 archived. The runner now waits out a documented retryable rate limit and tries again (at most 3 attempts per run, empty_response after a fixed pause), while non-retryable crashes still die on the first attempt. And devin's own service notices (`Feature not available in your country`) travel in stdout with exit 0 — five archived "answers" are exactly that; they now mark the backend failed as SERVICE ERROR, with the narration kept as a partial.
- Fixed: opencode reviewers ran with the user's whole global setup inside — measured live 2026-12-02: even `--standalone` with project config disabled loaded every user plugin (aimi-guards, dont-forget, two status bars) and `~/.agents/AGENTS.md`, and the journal shows 192 dont-forget calls by review backends plus 2272 reads of each other's answer logs in the audit's custom stand. The runner now points `OPENCODE_CONFIG_DIR` at a fresh empty per-run dir and sets `OPENCODE_DISABLE_CLAUDE_CODE=1`, so no user plugin, skill or instruction loads; the one legitimate thing in the global config — custom provider definitions (`go-b`, `numes`, …) that model names resolve through — is merged into the run config key by key, nothing else. HOME stays real on purpose: provider credentials live in opencode's own database under it. Kilo already isolates with `--pure`.
- Changed: `timeout` semantics documented where the audit tripped over them — the budget is per MODEL, not per backend, so a two-model fallback chain can legitimately hold a backend for 2× timeout (measured: 4801s on a 2400s budget). That is the price of a fallback that always gets its full chance; pick short chains for patient reviews.

## 1.25.0 — 2026-11-18

- Added: a `claude` backend type — `claude -p` on the user's own subscription login, no `base_url`, no `api_key_env` (config refuses both; they belong to `claude-headless`). `models = []` runs the account's default model, one entry pins it through `ANTHROPIC_MODEL`, more than one is refused — the login runs one model, there is no chain to walk. The account resolves its own model aliases, so the five headless env pins stay headless-only where they stop a foreign endpoint from billing subagent calls. Isolation is unchanged: `--setting-sources user`, `--strict-mcp-config` and an empty MCP config keep the reviewed repo's `.claude` out of the run. Headless defaults apply (timeout 1800, stall 600), and the stall watcher plus journal now scan the real `~/.claude/projects` beside the isolated child-home, so a login-mode run reports stall/timeout truthfully and its token usage reaches the journal. The training verdict is `unknown` — the account's privacy setting is not visible to the plugin, same as `codex` on a ChatGPT plan.

## 1.24.0 — 2026-11-17

- Added: a run journal. Every `ask.sh` run is now collected into `$MULTI_HOME/journal/` — permanent storage that survives the seven-day `/tmp/multi` cleanup. `index.jsonl` holds one row per (run_dir, prefix): the session id and slug, the exact prompt sent, and one entry per backend — the model that actually answered after fallbacks, status and failure reason, elapsed seconds, token usage (input/output/reasoning/cache read/write where the provider reports it), tool-call count, training verdicts, and findings parsed out of the answer. Beside the index a `<run>__<prefix>/` archive directory keeps the answers, logs, raw event streams, prompt, diff and transcripts; snapshots and `.running` markers are not copied — reproducible, transient or huge. Collection is best-effort and idempotent: a journal failure never fails a run, and re-collecting replaces the row in place.
- Added: the code-review judge now leaves `verdict.json` beside `report.md` — the finding inventory as data (`{n, author, file, line, severity, bucket}`, bucket one of corroborated/verified/minor/dropped/disagreed). The journal folds each bucket into the backend that raised it, matching authors by suffix or model name, so `scripts/journal.py --stats` reports a per-model scoreboard: runs, ok/fail, median seconds, median tokens with cache-hit %, findings/run, and confirmed-vs-dropped counts — precision, not just volume.
- Added: `journal = false` in config.toml or `MULTI_JOURNAL=0` disables journaling; `config.py journal` reports the setting. Claude-headless runs now write `<out>.sid` so the collector can bind the child transcript — which is where their token usage lives — to the run.
- Fixed: the findings regex let its optional author-tag prefix eat into the file name, so `x.sh:1 | LOW | …` parsed as `file=h` — every previously journaled finding carried a truncated path.

## 1.23.0 — 2026-11-17

- Security: the agy read-only gate closed a family of bypasses that reached `.env` files — shell globs (`cat .env*`, `cat /etc/*` escaping the workspace, brace alternation `cat {x,.env}` and `{~,.}/.env`, ranges `.e{a..z}v`, and bash `[^x]` classes), recursive grep (`grep -rn KEY .`, `-d r`, `--directories=recurse`, unambiguous long-option prefixes like `--rec` and `--dereference-recursive`, and glob targets `grep -rn KEY *` that the shell turns into real directories), and git blob args (`git show HEAD:.env`, `git show :.env`, `HEAD:.en{v,}`, and a bare `git show <blob-sha>` after `git ls-tree`). Recursive grep denies when any directory operand's tree holds a `.env`-family file, and a scan that exceeds the walk bound now denies instead of passing silently.
- Fixed: `multi_untracked_note` and `collect-context.sh` read git's file lists without `core.quotePath=false`, so every non-ASCII new file name (Cyrillic, CJK, Thai) arrived C-quoted and was withheld from reviewers as an "unsafe name". A name that is not valid UTF-8 is still withheld — it kills `codex exec` with "invalid UTF-8 in arguments" if it ever reached the argv.
- Fixed: `--paths` elements starting with `:` or `^` are refused — git pathspec magic (`:!x` excludes, `^x` negates) could silently drop the path that was asked for; the check normalizes tabs, which downstream consumers split on as well.
- Fixed: an orphaned backend subshell could overwrite a newer run's markers — the runner now stands down unless the marker still carries this run's pid AND nonce and the pid is alive, instead of writing `.dead` and a roster line over the new run.
- Fixed: `setup.sh mask` used `${v: -4}`, which fails on bash 3.2 (stock macOS). And `setup.sh unset` did not validate the name — it lands inside a grep pattern, so `unset 'A.*'` removed every key at once; only plain variable names are accepted now.
- Fixed: `probe.sh` piped `codex login status` into `grep -q` under pipefail — the SIGPIPE trap that setup.sh already guards against — and now checks the exit status too, since a failed command printing "Not logged in" still greps positive.
- Fixed: the agy gate no longer refuses `grep -n '.*' f` — the pattern operand is regex, exempt from glob expansion — and `git log --format=%H:%s` colons that name no blob stop being denied.
- Fixed: `multi-rune` is in the shared command catalog, but `skills/rune` declares `disable-model-invocation` — the OpenCode adapter now honours that flag instead of autoinvoking a skill whose whole behaviour is posting a picture, and the flag travels beside the skill object rather than inside it so nothing unknown reaches `editor.add`.
- Security: a second review round of this same change found the gate's own hardening incomplete, and it is now complete: brace expansion covers descending (`{n..a}`) and stepped (`{a..z..2}`) ranges, and exceeding the expansion caps denies instead of returning a truncated list the shell out-expands; `git show <abbrev-sha>` and uppercase object names resolve to blobs the way the full 40-hex does, so the check probes object type rather than pattern-matching length; a wildcard git pathspec (`git log -p -- '.e*'`, `HEAD:.e*`, `:(glob)`) expands through `ls-files`/`ls-tree` instead of the filesystem glob that cannot see a committed secret; a file symlink inside a `grep -R` tree is dereferenced the way grep does, and every shell path argument resolves through `realpath` so `cat leak` where `leak -> ../.env` (or `/etc/passwd`) is refused by the resolved target, not the link's own name.
- Fixed: `grep -e '.env' f` and `grep --regexp=.env f` are allowed — the `-e`/`--regexp` value is regex data, and it no longer passes through the path checks that `--file`/`-f` values still do.
- Fixed: a signal-killed backend (exit >= 128) and a timed-out codex run no longer read as answers — a mass kill of a detached run left partial answer streams that the old checks counted as done; codex, OpenCode and the headless path now mark KILLED/TIMEOUT like the agy and devin runners already did.
- Fixed: `probe.sh` still trusted `codex login status` exiting 0 while printing "Not logged in" — the text must also not match that phrase. And `multi_check_paths`' UTF-8 guard resolves its checker once (iconv, else the python3 the plugin already requires) instead of silently doing nothing on a host without iconv.
- Refactor: the six copies of the harness-config denylist in snapshot.sh are now file/dir name lists and two matchers — adding a harness's config name is a one-line change, a directory named `opencode.json` keeps its subtree, and `test-snapshot-paths.sh` pins that diff-excluded names stay a subset of stripped names.
- Added: `multi-rune` is a real command on omp and OpenCode now — it already reached Codex through the wholesale skills path, so it is a listed command everywhere instead of a leak on one host.
- Security: a third review round of this same change found more gate bypasses, all closed: a brace range's length is now computed before the expansion list exists (`cat {0..100000000}` used to allocate the whole list before the cap check — the gate's own OOM vector), and a zero step (`{a..z..0}`) follows bash and counts as one; POSIX bracket classes in globs (`cat .[[:alpha:]]nv`, `[[:digit:]]`, `[=e=]`, `[.e.]`) are widened conservatively because Python's glob does not implement them while bash and dash do; `grep --color KEY .env` and `--colour` no longer treat the next argv as their value — both take optional `=`-values only, so `KEY` was swallowed as the "option value" and `.env` walked free as the pattern; a symlink inside a `grep -R`/`find` tree pointing anywhere outside the workspace denies, not just one named like a secret; and `grep -f.env` (`--file=x`) reads its pattern list from a path, so attached values are checked as paths.
- Security: git arms closed the same way: `git grep` without a safe pathspec — or with `--untracked`, `--no-exclude-standard`, or `--recurse-submodules` — denies while a `.env` is tracked, since its output prints matched content; `git log -p`, `git show <commit>`, `git diff` and other content-emitting commands deny while a `.env` is tracked unless scoped to a clean path or revision, and stay allowed in a repo with no tracked secret; `git show <sha>^{blob}` peel suffixes resolve like the plain object name; `git diff HEAD~0..HEAD` range syntax probes through `rev-list` because `rev-parse --verify` does not accept ranges; and every git probe now runs with `-c core.quotePath=false` (a committed `café/.env` used to come back C-quoted and unrecognised) and fails closed inside a real repository — a probe that errors there denies, while a non-git root lets the command fail on its own.
- Fixed: a signal-killed opencode/kilo run (exit >= 128) with a partial answer file now gets a `.dead` KILLED marker instead of silently reading as `ok` — the same hole the codex and headless arms had, found twice independently.
- Fixed: `skillFlags` accepts `true`, `"true"`, `yes` and `on` case-insensitively for `disable-model-invocation` — only the literal lowercase `true` matched before; the four-field `.running` marker format (`pid start timeout nonce`) is documented where it had said three; and the UTF-8 checker is resolved once in the parent shell so command-substitution children inherit it instead of re-forking per file.

## 1.22.0 — 2026-11-16

- Added a `devin` backend type: the Devin CLI as a reviewer, with the SWE-2 model ids `devin models` lists, at most one per backend, no effort setting (effort lives in the model name — `swe-2-max` vs `swe-2-max-lightning`). It is not in the built-in config: add a `[backends.devin]` table and put `"devin"` into a profile; sign in once with `devin auth login`. Why: one more reviewer family on a subscription you may already have.
- Security: devin reads the reviewed repo's `.devin/` project config by default, and project level outranks the forced `--config` — a repo can hand itself a `SessionStart`/`UserPromptSubmit` command hook, an MCP server command (inline `mcpServers` auto-migrates), or re-enable `.claude/` hook imports, and all three execute regardless of permission denies. The snapshot now strips `.devin/` like every other harness's config; on a live tree (`/multi:ask`) the runner refuses with a `REFUSED` marker on ANY `.devin/{hooks*, config*.json, mcp_config*.json}` — file names, not content, because `"\u0068ooks"` parses as `"hooks"` for devin but not for grep — and `.cognition/`, the pre-rename name of the same project dir, gets the identical strip and scan. Its allow-lists stay capped too: `scripts/devin-readonly.json` is forced via `--config` as a per-run copy (devin rewrites the file it is given, org_id and all), and deny beats allow at every level — the reviewer reads, greps and globs and nothing else. The read allow is the scoped `Read(**)` (a tool-name `read` silently ignores scoped denies — measured) so dotenv files, providers.env, credentials.toml and key material stay denied for reads; grep ignores Read() denies too — a documented residual on live trees, while snapshots strip secrets before review anyway. It runs under a fresh per-run HOME linking only `credentials.toml`, so the user's own MCP servers, skills and hooks stay out. Default timeout is 1800s (it walks the tree like an agent, not a one-shot call).

## 1.21.2 — 2026-11-02

Found by a live review of 1.21.0+1.21.1 by three models (OpenCode Go beam, OpenCode Go deepseek-flash, Antigravity Gemini 3.8 Flash).

- Fixed: `agy` could not run at all on a version-manager install. The runner demanded a token file that agy 1.4 no longer writes, and then called the mise shim under `env -i` with a throwaway HOME, where mise refuses its own config (`Config files … are not trusted`) and exits before agy starts. The token file is now optional and the runner invokes the real binary (`mise which`). Nothing to do on your side: update the plugin.
- Fixed: `host:` matched ancestor processes by substring, so an ancestor named `composer`, `compton`, or living under any path containing `omp` (macOS prints full paths) answered `omp`. The match is anchored to the basename now.
- Fixed: a Claude session was reported as `codex` where `CLAUDE_CODE_SESSION_ID` was set but not `CLAUDECODE`; that variable is checked now, before `CODEX_HOME`.
- Fixed: every omp session shared one `shared--*` run directory, because omp's session id was not in the identity chain — two omp reviews overwrote each other's files. `PI_SESSION_ID` is used now.
- Fixed (tests): the probe's `host: omp` assertion and the unknown-host case depended on which harness ran the suite; both are guarded. `test-portable.sh` counted a crashed catalog check as a pass; a non-zero exit now fails it.
- Added: a `universal` profile in `config.example.toml` — one reviewer per pool you already pay for (Codex, OpenCode Go flash, the Go free models, Gemini via Antigravity).

## 1.21.1 — 2026-11-02

- Fixed: `host:` named the wrong harness when one CLI was started from another — a `codex` run inside an omp session inherited `OMPCODE=1` and was reported as omp. The parent process now answers first, and the markers it falls back to are the ones the harnesses really set (`OPENCODE_PID`, `CODEX_THREAD_ID`, `CLAUDE_CODE_ENTRYPOINT`), with `CODEX_HOME` last because a shell profile can export it anywhere. Nothing to do on your side: update the plugin.
- Fixed: the OpenCode skill reached the model without its `[Skill directory: …]` line, so the skill's first step had no directory to resolve `scripts/probe.sh` from. Both adapters now build the text in `harnesses/shared/skills.mjs`. Tests only beyond that.
- Fixed: an omp command that failed while no UI existed threw a `TypeError` on the missing notify surface and lost the real error. It now logs the original message.
- Changed (tests): `test-portable.sh` no longer pins the catalog to six entries — adding a skill and its catalog entry is the documented way to add one, and the pinned count turned that into a red suite. `test-host-detect.sh` covers the nested-harness case.

## 1.21.0 — 2026-11-02

- Added: omp and OpenCode install multi from this same repository as a native plugin, so all four harnesses now run the same skills — Claude `/multi:<name>`, Codex `$multi:<name>`, OpenCode `@multi-<name>` or `/multi-<name>`, omp `/multi-<name>`. On omp run `omp plugin link ~/.claude/skills/multi`; on OpenCode list the clone under `plugins` in `opencode.json`. Why: the plugin only worked as a Claude plugin and as Codex's skill namespace.
- Changed: one command list, `harnesses/skills.json`, drives both new adapters, and the probe now prints `host:`. Each skill names its own command per harness from that line instead of telling the user to type `/multi:<name>` on every host. Nothing to do on your side: update the plugin.
- Added: a `test` profile in `config.example.toml` with one subscription model, `opencode-go/deepseek-v4.1-flash`, for cheap smoke runs (`--backend test`). `default_profile` is unchanged.
- Changed: skill descriptions say "the host model" instead of "Claude sub-agents", report headers label the host's own answer with its model instead of "Claude", and no skill body tells the user to run a `/multi:<name>` command any more — each one lists the command for every host and the probe's `host:` line says which is theirs. Why: the same text is now read on four harnesses, and a report that says "Checked by: Claude" on omp or OpenCode is wrong about who checked.

## 1.20.1 — 2026-10-22

- Fixed: every reviewer CLI (Codex, OpenCode, Kilo, headless Claude) got all the keys from `providers.env` in its environment, and its model could print them with `env`. Now each reviewer gets only its own key; agy was already covered. Nothing to do on your side: update the plugin. Keys exported in your own shell profile still reach the reviewers — keep them in `providers.env` instead.

## 1.20.0 — 2026-10-22

- Fixed: since ponytail 5, `ponytail:ponytail-review` reports bugs, security, load and tests too, not only extra code, and code-review filed all of it under the simplicity section as "what to delete". Now only its simplifications go there; its defects are checked against the cited code, and one that another reviewer also found becomes a note on that finding instead of a second opinion. Nothing to do on your side: update the plugin.
- Changed: reviewers now also look for code that works for one user and breaks at the load the repo expects (races between check and write, lists that only grow, a query per item), and say which load they assumed. Why: the prompts named races but not load, so these slipped through.
- Changed: a single-reviewer finding in the report says what stays broken if it is not fixed. Why: easier to decide what to fix first.

## 1.19.0 — 2026-10-21

- Added an `agy` backend type: the Google Antigravity CLI as a reviewer, with the model ids `agy models` lists (`claude-sonnet-4-6`, `gemini-3.8-flash-high` and others), at most one per backend, no effort setting. It is not in the built-in config: add a `[backends.agy]` table and put `"agy"` into a profile; sign in by running `agy` once. Why: one more reviewer family on an account you may already have.
- agy has no read-only mode of its own, so each run gets a fresh HOME under `$MULTI_HOME/agy-home`, removed afterwards, and a clean environment: sandboxed settings, a deny-by-default hook that lets through only reads inside the repository and one read-only shell command, and your sign-in token. Your own agy skills and hooks and the keys from `providers.env` never reach it. Why: a reviewer must not change your files or read your keys.
- The snapshot copy now also drops `.agent/` and `.agents/` folders at any depth. Why: agy loads rules and hooks from them, and hooks run shell commands.
- agy is marked as training (`yes`) by the Antigravity terms. Why: so a no-train run skips it; set `trains = false` under the backend if your account opted out.

## 1.18.1 — 2026-10-20

- Fixed: with OpenCode 2.0 the OpenCode reviewer never ran. 2.0 dropped `--pure`, `--dir` and `--variant` and printed its help instead of an answer. The runner now uses `--standalone`, starts in the repo and passes effort as `model#level`. Nothing to do on your side: update the plugin. Needs OpenCode 2.0 or newer: an older one is reported as `TOO OLD` and is not run. Kilo keeps the old flags. 2.0 has no replacement for `--pure`, so your own global OpenCode plugins now load in the reviewer; the reviewed repo's plugins and config still do not.
- Fixed: under OpenCode 2.0 the read-only reviewer could not run `git diff` or `git log`. 2.0 renamed the `bash` tool to `shell`, and the old rules stopped matching. The same allowlist now covers both names.
- Changed: a reasoning level a model does not support no longer knocks that model out. OpenCode 2.0 refuses such a level, so the model reruns at its default and the log says so. Why: one `--effort` for a whole panel used to silently drop every model without that level.
- Fixed: on a fresh install with no `models` in config, OpenCode found no model. The default candidates are now `deepseek-v4.1-flash`, because the old `v4` names are gone from the catalogue.

## 1.18.0 — 2026-10-08

- Training verdicts (`no`, `yes`, `unknown`) are written to runner `.trains` sidecars, one line per model sent the prompt (fallbacks included, worst verdict counts); code-review, check-if-done and ask name reviewers that may train or whose policy is unknown on one report line. `ask.sh --no-train` or top-level `no_train = true` keeps only verdict `no` models; an exhausted backend stays in the roster as `SAT OUT`. Per-backend `trains = true|false` overrides the built-in rules for the user's account. Kilo reads the public gateway catalogue's `mayTrainOnYourPrompts` with a clean-result cache. Why: see where code goes and switch those reviewers off; default routing is unchanged.
- Added a `kilo` backend type: the Kilo Code CLI (an OpenCode fork) runs through the same read-only runner as OpenCode. `[backends.kilo]` with no `models` picks a free `kilo/...:free` model from `kilo models`; the `kilo-auto/*` and `openrouter/*` routers are never picked on their own, because the model that answers changes from call to call. It is not in the built-in config: `/multi:setup` offers it when the `kilo` CLI is installed, or add a `[backends.kilo]` table and put `"kilo"` into a profile. Free models need no login; if you are logged in to Kilo, your account is used. Why: one more free reviewer family. Read-only rests on the same plugin config as OpenCode (passed in `KILO_CONFIG_CONTENT`), and the snapshot copy now also drops `.kilo/`, `.kilocode/`, `kilo.json[c]`, `.kilocodemodes` and `.kilocoderules`.
- Fixed: the diff handed to reviewers took its format from your own git config — with `diff.noprefix`, `diff.mnemonicPrefix`, an external diff tool, `textconv` or forced color, `review.diff` came out in a shape reviewers and the plugin's own checks do not expect. The format is now fixed. Nothing to do on your side.

## 1.17.2 — 2026-10-04

- Fixed: a secret file inside a folder whose name has a space or a shell metacharacter (`My Project/.env`, `odd(dir)/id_rsa`) went to the reviewers with its contents — the secret check now runs before the name check. Nothing to do on your side: update the plugin.
- Fixed (#42): `test-target-anchor.sh` failed on macOS, where `/var` is a link to `/private/var` — the test now compares physical paths. Tests only, nothing changes for users.

## 1.17.1 — 2026-10-04

- Fixed (#43): the OpenCode participant could read any file on the disk through `head`, `tail`, `grep`, `wc`, `stat` and `ls` in its bash allowlist, `.env` and multi's own `providers.env` included — OpenCode keeps its read tools inside the repo but not bash. Those commands are gone, and so are `git blame` (`--contents=<file>` prints any file) and `git grep` (`-f <file>` reads one; bundled short flags defeat any pattern) — the read, grep, glob and list tools do the same inside the repo. `git diff` is limited to forms with a revision or flag (`git diff`, `git diff HEAD`, `--cached`, `--staged`, `--stat`; history through `git show` and `git log -p`): with two plain paths git switches to `--no-index` by itself and reads any file. Nothing to do on your side: update the plugin.

## 1.17.0 — 2026-10-04

- Added `/multi:skill <name|path> [args]` (#39): any installed skill runs on every participant, answers side by side — one model's reading of a skill is one opinion.
- Added `scripts/prepare-skill.sh`: one filled-in copy of the skill per run (`$ARGUMENTS`, `${CLAUDE_SKILL_DIR}`, secrets left out, `` !`command` `` listed for the host) — those substitutions are Claude Code only, Codex prints them as text.
- Added `ask.sh --read-dir <dir>`: one extra folder every participant may read — OpenCode refuses paths outside the repo without it (measured 2026-10-04).

## 1.16.0 — 2026-10-04

- Per-model reasoning effort (#38): `effort = { "model" = "level" }` in a backend's table, passed to Codex, OpenCode (`--variant`) and claude-headless (`output_config.effort`). Order: the effort you named in the request, then the model's entry, then Codex's old `medium` and nothing for the rest. Why: models behave differently at the same level, and every backend except Codex silently dropped `--effort`. Skills now pass `--effort` only when you name one. Gemini is not supported: its CLI has no effort control.
- `verbose_prompt = true` in `config.toml` (#10): the probe prints `verbose-prompt: on`, and every skill shows the exact prompt in chat before each send, without waiting. Why: you can see what goes to the models before it goes.
- Pool probe retries a 429 once (#35): a one-second spike no longer drops the preferred model for the whole run. The endpoint's own wording is kept in `.dead.log` and in `setup.sh status` (labelled as endpoint text), never in the answer or the trusted reason. Why: a spike and a used-up quota now read differently.

## 1.15.1 — 2026-09-13

- Install like superpowers: `INSTALL.md` in the repo, the person tells their agent "Fetch and follow instructions from …/INSTALL.md" and it does its own host. Codex is two commands (`codex plugin marketplace add szarkans/multi`, `codex plugin add multi@szkills`) because Codex reads the repo's `.claude-plugin/marketplace.json` as a marketplace, nothing extra needed; OpenCode is one `skills.paths` entry instead of five symlinks. Why: 1.15.0 made the person hand-edit a marketplace file and create symlinks, which nobody should have to.

## 1.15.0 — 2026-09-12

- Runs on any harness that reads `SKILL.md` (#30): skill bodies drop `~/.claude/skills/multi` and `CLAUDE_PLUGIN_ROOT`; the Claude header is `"${CLAUDE_SKILL_DIR}/../../scripts/probe.sh"`, every other host runs that same `scripts/probe.sh` as its first step. Why: the maintainer is now the first non-Claude user.
- **Config moved** to `${XDG_CONFIG_HOME:-~/.config}/multi`. Not migrated: move `config.toml` and `providers.env` from `~/.claude/multi` by hand, or set `MULTI_HOME` to stay; the probe says so once while the old files exist.
- Reviewer roles `agents/*.md` are the one source on every host: sub-agents where the host has them, an inline pass where it does not; the report names how many families ran.
- Update notice: the probe prints this section once after an upgrade (`$MULTI_HOME/.seen-version`). Why: a silent config move is a plugin silently on defaults.
- Host manifests: `.codex-plugin/plugin.json`, `gemini-extension.json`; OpenCode and marketplace-less Codex via one symlink per skill into `~/.agents/skills/multi-<name>` (both read only `<dir>/<name>/SKILL.md`). README lists each host with its install command and whether a live `code-review` passed under it.
- Hard stop, same as the stale-knob one: an old `~/.claude/multi/config.toml` plus `OPENROUTER_API_KEY` in the environment and no new config refuses to run. Why: the old file may have pointed that key at another host, and the built-in default would send it to openrouter.ai (found by the Codex-hosted review of this release).
- `run-dir.sh` identity: `MULTI_RUN_ID`, then `CODEX_THREAD_ID` / `OPENCODE_PID`, then `CLAUDE_CODE_SESSION_ID`; a Codex thread started from a Claude session no longer shares that session's run directory.
- `ask.sh --detach`: re-starts itself in a session of its own (python `setsid`, stock macOS has no binary) and returns with the pid, for hosts whose shell tool kills its process group at a timeout (OpenCode: two minutes by default). Why: the first OpenCode-hosted review lost every backend to that kill.
- Role reviewers are spawned as sub-agents only where the host can make them read-only; elsewhere (Codex sub-agents keep a shell in the live checkout) the roles run inline. Why: a copied role text cannot take a shell away.

## 1.14.0 — 2026-09-12

- `claude-headless` backends (OpenRouter, DeepSeek) are killed for silence, not by the clock: `stall` seconds (default 600) without the transcript growing → `STALLED`, `timeout` is now a ceiling (default 1800). Why: a flat 300s cut a model 38 paid turns into an `/ask` and threw its work away.

## 1.13.1 — 2026-09-11

- The `a|b` profile alternatives from 1.13.0 are gone, hours after they shipped. `["codex", "glm", "deepseek|glm"]` in DeepSeek's peak hours ran GLM twice and paid for both; deduplicating alternatives against the rest of the profile was ten more lines on a mechanism nobody had asked for. A backend with `avoid` simply sits out its windows: the user put them there, the answer file and the report say which hour it is sitting out and when it is back, and a profile that wants a reviewer in those hours lists one. `--ignore-avoid` stays. `resolve` is back to ten columns.

## 1.13.0 — 2026-09-10

- A backend can sit out hours: `avoid = ["Mon-Fri 01:00-04:00 UTC", "Mon-Fri 06:00-10:00 UTC"]` under any `[backends.<name>]`. Written for DeepSeek, which bills every token double in those windows (its published peak hours as of 2026-09-10; it moved them on 2026-08-16, which is why the windows live in the user's config and not in the plugin), and generic on purpose: any backend, any list of windows, a day range or none, a window that wraps midnight. UTC only — the word is required and nothing else is accepted, so nobody has to guess whose zone a config was written in. Decided once when the run starts: a review that begins at 09:50 finishes. Inside a window the backend is not launched, and its answer file says `deepseek: sits out Mon-Fri 06:00-10:00 UTC (avoid, in config.toml) — now Wed 08:12 UTC, back at Wed 10:00 UTC`, so the report names it as sat out rather than losing it; `setup.sh status` and `probe.sh` print `CLOSED NOW` with the same sentence. `config.py resolve` and `backends` carry the verdict as a new last column (`ask.sh`, `setup.sh` and `probe.sh` read it; `MULTI_NOW=<epoch>` in the environment evaluates the windows at a fixed instant for tests).
- A profile entry can be alternatives: `"deepseek|glm"` runs the first one whose backend is not sitting out a window, under its own name, and the answer ends with `[multi] deepseek sits out … ; glm ran in its place` — a peak-hour review swaps a reviewer instead of losing one. `|` splits before the `:` pin, so `deepseek|openrouter:z-ai/glm-5.2:free` pins the model to openrouter. When every alternative is closed the first is the participant and its reason names the rest. `resolve` carries this as an eleventh column, `swapped`. *(Removed in 1.13.1.)*
- `ask.sh --ignore-avoid` runs every backend as if it had no windows, this run only — the user's "forget peak hours, run it". The ask, code-review and check-if-done skills pass it only on that explicit word; the config is never edited for one run.
- DeepSeek as a backend is a config section, no code: `type = "claude-headless"`, `base_url = "https://api.deepseek.com/anthropic"`, `models = ["deepseek-flash"]` (V4.1 Flash; released 2026-09-10), key `DEEPSEEK_API_KEY`. Example in `config.example.toml`, `providers.example.env` and the setup skill's config reference. The endpoint is DeepSeek's documented Anthropic-compatible one; it was not exercised live in this release — no key on the machine that built it.

## 1.12.0 — 2026-09-08

- The judge lists everything before it judges. The review report opens with `## 📋 Everything raised (N)`: every finding from every reviewer, numbered, with its author, its `file:line` and its claim in the reviewer's words, and the buckets below cite those numbers. Two findings merge only when they name the same mechanism; the same line with a different mechanism stays two, and a dropped finding keeps its own text and a reason that cites the line contradicting *it*. Measured on 8 real bugs (commit that introduced the bug, headless, same reviewers): the old judge delivered 3 of 8 while its own reviewers had found 5 — Codex's real finding at one line was folded into a sub-agent's speculation at a neighbouring line and dropped with it, and a bug three reviewers agreed on was merged into a broader neighbour and lost its mechanism. With the inventory the report delivers what the reviewers found, 6 of 8, at the same cost per review; the one finding still lost is a compound sentence from Codex whose second half is the bug, and the rule now says a two-mechanism sentence is two lines — that clarification is checked on the judge step alone, not end-to-end. Swapping the judge model did not fix it: Opus on the same inputs lost the same finding two times out of three, by the same merge.
- Control arm against the built-in `/code-review high`, same bugs, same judge model: its report found 3 of 8. Scoreboard and protocol in `evals/RESULTS.md`; the harness is `evals/run-arms.sh` and `evals/grade-arms.sh` (blind grading: reports flattened to `file:line | claim`, three votes, majority). The comparison is one run per arm on eight bugs — a one-bug difference is noise; the reviewers' 5-vs-3 and the report's 6-vs-3 are the gaps that clear it.
- `evals/run.sh` and `run-arms.sh` accept a seventh `severity` column in the case file.

## 1.11.1 — 2026-09-07

- A pool passed over is named. `claude-headless` backends probe each model in the list with one token and run on the first that answers; the answer's trailer now says which ones were skipped and what they said — `[multi] openrouter pools skipped before it: qwen/qwen3.8-flash (RATE LIMITED (HTTP 429))` — and `setup.sh status` prints the same after `will use`. The review used to run on the second model with nothing saying the first was busy, which read as "the config order is wrong" (measured 2026-09-07: qwen first in the list, GLM ran). `ALL POOLS BUSY` carries the per-pool codes too.

## 1.11.0 — 2026-09-07

- A run no longer starts on top of one that is still going. `ask.sh` clears every answer file before launching, and a `claude`/`codex` from an earlier run on the same `--out-prefix` then finished into a deleted inode: its runner found an empty path and marked it `NO OUTPUT` with exit 0 while the transcript held a full review. Measured 2026-09-07: four branches reviewed in one session, all on `$RUN/review`, and three sets of GLM and OpenRouter answers went that way — that is what "OpenRouter and GLM don't work" was. `ask.sh` now takes a lock (bash's own `noclobber` open — not `mkdir`: the uutils coreutils that Ubuntu 25.10+ ships answer 0 to both of two racing `mkdir`s, measured 17 of 30 races on tmpfs), reads the previous run's roster, and refuses the prefix while any of its markers belongs to a live process, saying what to do instead; a marker whose pid is gone is a leftover, not a block. Markers are written whole and renamed into place, so a reader never sees a half-written one as "nobody here".
- `<answer>.running` says who and since when: `<pid of the backend's runner> <start epoch> <timeout>`, so an `ls` beside an empty answer shows three minutes in from thirty. The pid is the backend's own subshell, not `ask.sh`'s: it outlives a SIGKILLed `ask.sh` and keeps writing, and liveness has to mean that process. It used to be an empty file (#27).
- `<prefix>.run` is the roster of a run: one line per participant, written before anything launches, then `<backend> <seconds>` as each one ends — so a reader that arrives mid-launch sees the whole run, and the durations say which backend was the slow one. `scripts/wait.sh --prefix <prefix> [--max N]` reads it, blocks until every backend has ended, and prints one line per backend — `codex 5m12s ok`, `glm 23m04s ok`, `openrouter 40m00s FAILED: <the .dead text>`, or `still running (timeout 2400s)` when `--max` ran out first (exit 1: call again; a Bash tool call is capped at ten minutes). A marker nobody owns beside an answer means the runner was killed and the answer is partial, and it says so. Status is read from the roster and markers only, never from answer text and never from a glob (`review-*` would also match a `review-2` beside it). The review and check-if-done skills wait through it, say outright that an empty answer beside a live `.running` is a reviewer still writing, and say that `ask.sh` runs as a background task — GLM answered after 23 minutes with the one finding nobody else had, and had been written off at nine (#27).
- A runner that ends with nothing written and no marker is marked `NO OUTPUT` in its own subshell, the moment it ends; the parent used to do it only after every backend was done, so a reader in between saw a finished backend with no answer and no reason.
- `snapshot.sh --paths "<paths>"`: every path named must be in the final copy, or the snapshot fails (exit 2, no path on stdout, so the skill's "snapshot failed — not reviewing" guard fires) and says why — `docs/item-map is not in the copy: ignored via .git/info/exclude:40`, from `git check-ignore -v` (the source and line only; the pattern is text from the reviewed repo). The copy takes `git ls-files --exclude-standard`, which honours `.git/info/exclude`, so a `docs/` line there silently dropped the folder under review and Codex, OpenRouter and three sub-agents all agreed there was nothing to review. The check runs after the config purge, against the tree the reviewers get; a harness rule file (`CLAUDE.md`, `AGENTS.md`, `.mcp.json`, …) is stripped from the copy on purpose and is noted, not failed — its change is in `review.diff`; a path the diff deletes or renames is not missing either; a glob is not checked and says so; a path that does not exist at all fails the same way. The review skill passes `--paths` whenever the target is paths (#29).
- The skill headers work in a git worktree session. Claude Code gates every shell command there statically and refuses `sh -c`, `bash <file>`, `${VAR:-default}`, `for` loops and `$PWD` arguments (measured 2026-09-07 with `claude -w`); the probe header was a `sh -c` loop, so `/multi:code-review` died on line one with `Shell substitution failed`, reading as a broken plugin. It is now a `||` chain of plain paths — `"$CLAUDE_PLUGIN_ROOT/scripts/probe.sh" || "$HOME/.claude/skills/multi/scripts/probe.sh" || ./.claude/skills/multi/scripts/probe.sh` — which the gate lets through; `probe.sh` prints `scripts-dir:` itself. Every skill names the failure and the one-command workaround for the case the gate changes again (#26).
- `setup.sh status` times the one-token check of the model that answered and prints it (`OK — will use x (1s to answer one token right now)`); five seconds or more adds `SLOW — expect a review here to take tens of minutes; a bad choice for the default profile`. One token in seconds is eighty review turns in minutes; nothing measured that before a run. It is one sample at one moment, and says so (#28).
- The `isn't described by this version's model catalog … auto-compact keeps this session within 200k tokens` paragraph is now named in the `TIMEOUT` / `NO OUTPUT` marker for what it is: Claude Code's context-window notice for a model name it does not know, printed on every run on a non-Anthropic endpoint, not the cause. It was the only thing in the stderr log of a run that died silently, and read as the reason (#28).
- `config.example.toml`: OpenRouter's free/flash pools are out of the everyday profile (`normal = ["codex", "glm"]`) — measured 2026-09-06, 25–40 minutes for one review on `qwen3.8-flash` via OpenRouter while the same model on a direct key took 5. They belong in a profile picked on purpose, and the `free` profile pins `openrouter:z-ai/glm-5.2:free` rather than the bare backend, whose chain tries paid models first (#28). Not done from #28: a timeout derived from a measured speed — the pools' speed changes by the hour, and a measured 5-minute pool killing a 20-minute review would hide answers the current fixed budget keeps.
- Known limit, left as is: liveness is `kill -0` on the pid in the marker. A pid recycled by an unrelated long-lived process after a SIGKILL would hold the prefix until that process exits; the fix is `--out-prefix` something else. No portable way to tell a recycled pid from the real one was worth its size.

## 1.10.0 — 2026-09-04

- One config file: `~/.claude/multi/config.toml`. Backends, their models, endpoints, per-backend timeouts and named profiles all live there, with comments; `providers.env` keeps only keys. Read by `scripts/config.py` (stdlib `tomllib`, with a vendored `tomli` for python < 3.11). No file means the built-in default — codex, opencode, openrouter — and `setup.sh init` writes it out to edit.
  - Any number of Anthropic-compatible endpoints, each its own backend: `[backends.zcode]` with `type = "claude-headless"`, its own `base_url`, `models` and key variable, next to `openrouter` instead of replacing it. Before, one endpoint could be pointed away from OpenRouter and that was all.
  - Profiles: `[profiles] normal = ["openrouter:x-ai/grok-4.5", "zcode", "codex"]`, picked with `ask.sh --backend normal`; no `--backend` runs `default_profile`. `code-review`, `check-if-done` and `ask` stop hard-coding a backend list, so the config actually decides who reviews — a knob the skills bypass changes nothing. `adhd` keeps its fixed two external frames on purpose: its frames are distinct engines, not a reviewer roster.
  - `backend:model` pins exactly that model with no fallback. Asking for a paid model and silently getting a free one is worse than a marker saying it failed.
  - Per-backend `timeout`; `ask.sh --timeout N` is a floor (every backend gets at least N, the review skill passes 2400), never a cut — the same rule codex already had with its 600s.
  - A broken config stops every run before anything launches, naming the file and the key: unknown type, unknown key, a profile naming a backend that does not exist or sharing a backend's name, a `claude-headless` without `models` or `base_url`, a non-`https` endpoint (plain `http` only when the parsed host is the loopback), a model name with whitespace, a key variable or backend name that is not a plain identifier, more than one model on `codex` or `gemini` — those two do not walk a chain yet, and the config says so instead of ignoring the rest.
- Removed, not aliased: the `models` file, `MULTI_OPENROUTER_MODEL`, `MULTI_OPENROUTER_MODELS`, `MULTI_OPENROUTER_FALLBACKS`, `MULTI_OPENROUTER_BASE_URL`, `MULTI_OPENCODE_MODEL`, `MULTI_GEMINI_MODEL`, `MULTI_BACKEND_TIMEOUT`, `MULTI_CODEX_TIMEOUT`, `MULTI_OPENCODE_STALL`, and the `--or-model` / `--gemini-model` flags (`name:model` does it, and a by-type flag picks the wrong backend once two share a type). Reading the old variables "just in case" would be a third config. While `providers.env` still sets any of them nothing runs: the old `MULTI_OPENROUTER_BASE_URL` chose where the key goes, and a config that ignored it would send a z.ai key to openrouter.ai. `setup.sh init` still works in that state, the probe says `models-config: LEGACY` while the old file exists, and `setup.sh set MULTI_*` explains where the value went. `setup.sh set` accepts exactly the key variables the config's backends read.
  - Upgrading: move `MULTI_OPENROUTER_*` values into `[backends.openrouter]` (`base_url`, `models`) and the `models` file's list into `[backends.opencode]`; timeouts become `timeout = N` per backend. Keys need no change.
- `config.example.toml` and `providers.example.env` in the repo show every backend type, every field, a second endpoint with its own key, and several profiles; a test keeps the example valid.
- `python3` is now required to run anything: bash cannot read TOML. It was already needed to read OpenCode answers.

## 1.9.0 — 2026-09-02

- An OpenCode model that is out of quota no longer eats the whole review budget. Out of quota, `opencode run` writes no events at all and just sits there; the fallback chain then gave every next model a fresh full timeout — measured 44 minutes of a 71-minute review on one silent model, and a 6-model chain could take 4 hours. A healthy run writes its first JSON event within seconds, so a model that has written no event for `MULTI_OPENCODE_STALL` seconds (default 180; a stderr warning does not count) is now killed, with its whole process tree, and the chain moves on; its marker says `SILENT`, not `TIMEOUT` (#16).
- A killed `ask.sh` leaves markers. Terminating it from outside (Ctrl-C, `pkill`, a caller's own timeout) used to leave a 0-byte transcript and neither an answer nor a `.dead`, so a judge reading `*.dead` saw a reviewer that neither answered nor failed. TERM/INT/HUP now stop the children and write `<backend>: KILLED — …` for every backend still running (#23).
- A CLI that cannot write under `$HOME` says so. Run from a sandboxed shell where `$HOME` is read-only, both Codex and OpenCode die on startup and were reported as `NO OUTPUT`, the same text a model that answered nothing gets. The marker now adds that the CLI could not write under HOME and suggests the sandbox. Only the CLI's own stderr lines can trigger it, never text the model read from the reviewed repo. An OpenCode that died at startup without a single JSON event used to be counted as a live "raw capture" answer — that is how today's `RAW CAPTURE ONLY — model=sonnet exit=1` passed as alive — and is now a dead backend with a reason (#21, #22).
- `check-if-done` reviews with OpenRouter and Gemini too. It called `ask.sh` without `--backend`, so it silently got Codex + OpenCode only while `code-review` and `ask` used every configured backend; and its `--model <from probe>` wording sent the agent copying the Claude sub-agent model into OpenCode. It now passes the same explicit backend list as the other skills, and says which probe line to copy (#17, #22).
- Claude reviewer sub-agents cite lines from the file, not from `review.diff`. The agents were pointed at the diff and asked for `FILE:LINE` with nothing saying the diff's numbering is not the file's; one cited line 290 of a 16-line file, and the judge had to renumber by hand, which also broke corroboration against Codex and OpenRouter (#18).
- The ponytail section of the review report is labelled for what it is: the judge's own read under a different ruleset, not a fourth independent reviewer. Its placement between independent sections implied a fourth model family (#19).
- The rule-file skip note is honest about a gitignored `CLAUDE.md`. Untracked ignored files are deliberately counted as touched by the change (a `.gitignore` edit is how a hostile rule file hides), but the note called such a file "modified by the reviewed change" and sent readers hunting for a diff that does not exist. It now says the file is untracked and gitignored; it is still skipped (#20).
- Cleanup: `--fallback` documented as OpenCode-only, a duplicated `local` in the OpenRouter runner dropped, and the `MULTI_RUN_KEEP_DAYS=0` test now checks that an old run survives instead of comparing two literals (#24).

## 1.8.1 — 2026-09-02

- The honest timeout diagnosis now works on macOS too. 2.8.0 located the child's transcript with `find -print -quit`, and `-quit` is a GNU extension that stock macOS `find` does not have — there it failed silently, the transcript came back empty, and every timed-out OpenRouter reviewer was blamed on a rejected key again, which is the exact misdiagnosis 2.8.0 was written to end. It is a plain glob now, with no external command in the path at all.
- The usage example at the top of `ask.sh` still said `--timeout 900` after the default moved to 2400.

## 1.8.0 — 2026-09-02

- A slow reviewer is no longer killed and thrown away: the review budget went from 900s to 2400s. Measured on a real review — the OpenRouter reviewer worked for 36 model turns over 890s and was killed 5 seconds before writing its report, discarding 1.05M paid input tokens and leaving a 0-byte file. `claude -p` prints nothing until it finishes, so any kill costs the whole run.
- A failed OpenRouter reviewer now says what actually happened instead of guessing. It used to claim "the key was probably rejected" every time; now it counts the model turns the child really made and names its transcript, and no branch states a cause as settled — zero turns fits a rejected key, a pool that went 429, or a transcript format this code stopped recognising, and the message says so.
- OpenCode reviews code again: it runs as a plugin-owned read-only agent instead of `--agent plan`, which had been silently refusing its own grep calls and returning an "I'll review…" stub. It also closes the hole where a reviewed repo's own opencode config could re-enable write and bash (#12).
- OpenRouter and Gemini count as real reviewers, so a setup with either satisfies the multi-model gate. The probe stops printing OK for a key it never checked — a dead Gemini key used to show up green.
- Every backend now runs in the directory `--repo` names. OpenRouter and Gemini used to run wherever the caller stood, which meant reviewing a worktree copy could report an empty diff as clean.
- The isolated copy handed to reviewers is stripped of the reviewed repo's `CLAUDE.md`, `AGENTS.md`, `GEMINI.md`, `.claude/` and `.gemini/`, so a hostile repository cannot load its own hooks or instructions into a reviewer. They stay visible inside the diff, where they are inert text a reviewer should see.
- Model pinning moved to `~/.claude/multi/models`, next to everything else this plugin owns. The old `~/.config/multi/models` is still read for one release and setup offers the one-line move.
- A custom endpoint (9router, z.ai, self-hosted) must be `https://` — plain `http://` is refused except on localhost — and setting one says out loud that your API key will be sent there. The endpoint decides where the key goes, so it is as sensitive as the key.
- The probe reports an available paid OpenCode channel even when you already pin your own models. It only did so for users without a config, which excluded exactly the people the offer was written for.
- Reviewers are told the diff is where their reading starts, not where it ends — open the changed files, their tests and their callers before judging.
- `/multi:setup` rewritten, with per-backend reference pages it loads only when needed.
- Russian and Chinese READMEs match the rewritten English one.

## 1.7.0 — 2026-08-28

- Reviewers run on an isolated copy of your work tree, and the Claude reviewer sub-agents lost their shell entirely — a hostile-config opencode or a stray `git checkout -- .` can no longer wipe uncommitted edits, it hits the copy, not your work (#14, real fix; 2.5.0 was prompt-only).
- The copy strips the reviewed repo's `.opencode/`/`opencode.json`, so a hostile plan config can't re-enable opencode's write+bash (#12).
- Secrets stay home: an uncommitted `.env`, key, or `.tfstate` (tracked or not) is withheld from the copy and the diff, so it never reaches the cloud reviewers.
- OpenCode reviews the code again: the diff travels as a `review.diff` file it can read under `--agent plan`, instead of the "I'll review…" stub — until now only Codex actually reviewed.
- `.git`, ignored trees and files over 2 MiB (`MULTI_SNAPSHOT_MAX_FILE_BYTES`) stay out of the copy, so a large repo copies source, not gigabytes.
- Boundary: the copy stops cwd-relative damage (the real #14); it is not an OS sandbox — a reviewer reaching the original by absolute path is out of scope.

## 1.6.0 — 2026-08-28

- OpenCode fallback is now a chain through every free model, not one spare, and
  it advances on a timeout too — not only on an empty answer. A dead free model
  no longer sinks the whole review.
- `~/.config/multi/models` — pin your own OpenCode models by hand (`opencode:
  <primary> <fallbacks…>`), no agent needed. Overrides auto-detection; absent
  file keeps the free default.
- `/multi:setup` now warns loudly when you're on free models and offers to
  research current models, prices and usage for you, then writes your pick.
- Codex gets its own timeout (`MULTI_CODEX_TIMEOUT`, default 600s): high-effort
  runs stop dying at the shared 300s; review runs keep their longer budget.
- OpenCode `error` events are no longer swallowed — a failed run says why it was
  empty instead of "it ran but said nothing".
- Gemini stderr now lands in `.dead.log` on failure instead of vanishing.

## 1.5.0 — 2026-08-26

- `--repo`: reviewers read the right worktree instead of an empty diff when the
  target isn't the session checkout (#13).
- Review sub-agents are read-only — they can't revert your uncommitted work (#14).
- Merge fallback no longer leaks the commit SHA into the changed-files list (#9c).
- `test-injection.sh` passes with no global git identity, so CI stops going red
  on a clean tree (#9a).
- `MULTI_RUN_ID` keeps concurrent non-Claude-Code runs out of one shared dir (#9e-4).
- Marketplace owner name fixed (`szarkan` → `szarkans`).

## 1.4.1 — 2026-08-25

- When the OpenCode reviewer's chosen model dies mid-run, the reviewer retries
  on a fallback model — but the swap used to be silent: the fallback's name sat
  in the report header, and the only trace of the switch was a weak line
  appended to the very bottom, where the eye skates past it. You could read a
  review believing you got the model you asked for. The switch is now announced
  loud, on the first line: `opencode: <asked> produced no answer — fell back to
  <actual>`. If a model quietly degraded to a weaker one, you see it first
  thing, not in a footnote.
- The banner rewrite (and the pre-existing timeout-partial rewrite next to it)
  no longer risk clobbering a valid answer: the `mv` that swaps the rewritten
  file into place now only runs if the write actually succeeded, so a disk error
  mid-rewrite leaves the real answer intact instead of replacing it with a
  truncated file.

- The OpenCode reviewer no longer runs with `--auto`. `opencode run --pure
  --auto` pre-approved every tool call, so the reviewer had full write+exec in
  the live working tree — the comment that called it "read-only" was false
  (measured: a run created a file and ran a shell command). It now runs `--pure
  --agent plan`, which withholds write/edit/bash. A regression guard in
  `test-ask-backend.sh` fails if `--auto` ever comes back or `--agent plan` goes
  missing — the flag whose safety a comment used to assert is now pinned by a
  test that can fail.
  - Known limit, said plainly in the code and tracked as a follow-up: `--agent
    plan` is not a sandbox against a HOSTILE repo. `--pure` skips plugins, not
    the reviewed repo's own `opencode.json` / `.opencode/agent/plan.md`, which
    opencode loads and lets override the plan agent back to write+bash
    (independently verified). The real fix is isolation (issue #12) — reviewing
    a scratch copy with the repo's opencode config stripped. Until then `--agent
    plan` is a strict improvement over `--auto`, not a full fix.
- `check-if-done`: new honesty rule — a diff that only edits tests while the code
  under test stands still is flagged as possibly bending the tests to fit a bug
  instead of fixing the code. Catches "green but faked" completions.

## 1.3.1 — 2026-08-22

- `collect-context.sh` no longer exits 1 on success: the trailing `[ -f ]`
  in the nested-guidance loop leaked its status as the script's. Regression
  assert added to `test-injection.sh`.
- `evals/cases.tsv`: the media-publish ground truth now names the real
  planted bug — the lost `TelegramBadRequest` fallback for preview cards in
  `_send_card` — instead of a publish-status failure that isn't in the diff.

## 1.3.0 — 2026-08-22

The second transport core is gone. `review-codex.sh` and `review-opencode.sh`
(353 lines, two near-duplicate prompt builders each running its own backend)
are replaced by `review-prompt.sh` — prompt assembly only — with execution
routed through the one transport, `ask.sh`. Measured before and after on the
eval corpus: recall unchanged (5/5).

- `codex exec review` is not used anymore: measured equal to plain
  `codex exec` with the same prompt, and its own system prompt was overriding
  ours. Codex now always runs `exec -s read-only`.
- `ask.sh` learned `--timeout <seconds>` (reviews get 900s instead of the
  300s question budget) and now guards partial answers: a timed-out backend
  that already produced output keeps it, marked as partial, instead of being
  overwritten by a bare TIMEOUT line.
- The legacy raw-capture fallback keeps its anti-spoofing armor: bounded to
  80 lines, ANSI-stripped, every line prefixed `raw| ` so untrusted output
  can never masquerade as a finding. Caught by the multi-model review of this
  very refactor (three model families agreed), covered by restored tests.
- `evals/run.sh`: a relative `--out` no longer breaks the worktree revert
  (cases used to silently run on an empty diff).
- Test suites rewired to the new pair; every injection and failure-path
  assertion preserved.

## 1.2.0 — 2026-08-22

Two ways a failed reviewer could lie about its status are fixed, and the
core contract is now written down.

- Context truncation no longer cuts UTF-8 mid-character — a strict reviewer
  died on the broken prompt and the failure read as "backend unavailable"
  (#6, thanks @jojoprison). Regression test: `test-context-utf8.sh`.
- A failed backend now explains itself: the `.dead` marker carries a one-line
  reason (`codex: TIMEOUT after 900s`); the raw diagnostics tail goes to
  `.dead.log`, kept separate and treated as untrusted. Previously the reason
  was lost and the reviewer was reported as absent (#7).
- Injection through the status channel is closed and covered by tests:
  backend stderr can never reach the trusted marker (`test-injection.sh`,
  `test-reviewer-failures.sh`).
- README: the single-core contract — `ask.sh` is the only transport, a skill
  owns nothing but its prompt and report format — plus a 15-line new-skill
  template.
