#!/usr/bin/env bash
# Put one question to Codex and OpenCode at the same time and write each answer
# to its own file. No review prompt, no parsing, no judging — whatever the
# question is, the answers come back raw.
#
#   ask.sh --question "is a channel or a mutex better here?" --out-prefix "$RUN/ask"
#   ask.sh --question-file "$RUN/prompt.md" --out-prefix "$RUN/done" --effort high
#   ask.sh --question-file "$RUN/review.md" --out-prefix "$RUN/review" --timeout 2400
#   ask.sh --question "..." --out-prefix /tmp/f2 --backend codex
#   ask.sh --question "..." --out-prefix /tmp/f4 --backend openrouter:x-ai/grok-4.5
#   ask.sh --question "..." --out-prefix /tmp/all --backend all
#   ask.sh --question "..." --out-prefix /tmp/two --backend "openrouter:z-ai/glm-5.2:free,openrouter:x-ai/grok-4.5"
#
# --backend picks who answers. Backends and profiles live in
# $MULTI_HOME/config.toml (scripts/config.py reads it; no file = the built-in
# default: codex, opencode, openrouter). The value is a profile name from that
# file, `all` (every configured backend), `both` (codex + opencode), or a
# comma-separated list of entries. An entry is a backend name — its whole
# configured model chain, walked in order — or name:model, which runs exactly
# that model with no fallback. Split on the FIRST colon only, because model
# names can contain colons themselves (z-ai/glm-5.2:free). The same backend
# can appear more than once with a different model — comparing two OpenRouter
# models does not need two runs. No --backend at all runs default_profile.
# A backend inside one of its `avoid` windows (config.toml) is not launched;
# its answer file says so and when it is back. --ignore-avoid runs every
# backend as if it had no windows, this run only: the user's "I don't care
# about peak hours, run it" -- the config is not touched.
# One backend at a time is what lets a caller send a DIFFERENT question to
# each model in parallel instead of the same one to all.
# --no-train (or top-level no_train = true) keeps only verdict no models in
# each effective chain. A backend with none stays in the roster as SAT OUT.
# trains = true|false under a backend overrides its built-in training rules.
#
# --model/--fallback (opencode) and --codex-model set the model for a bare
# (no-colon) entry of that type for this run only, over the config's chain.
# --fallback is a comma-separated model list for opencode, tried in order.
# Anything else is pinned as name:model. --timeout N raises every backend to
# at least N for this run; a backend configured higher keeps its own.
#
# openrouter runs Claude Code itself against OpenRouter's Anthropic endpoint —
# same agent loop, different weights. gemini runs the Google CLI, because
# Google has no Anthropic-compatible endpoint and its own CLI keeps the free
# daily quota. Both need a key: see scripts/providers.sh and scripts/setup.sh.
# agy runs the Google Antigravity CLI in an isolated HOME with a read-only hook.
#
# Writes:
#   <prefix>-<backend>.txt              one file per backend instance, or a
#                                        line saying why it did not run
#   <prefix>-<backend>-2.txt, -3.txt...  second and later instance of the same
#                                        backend (e.g. two openrouter entries)
#   <prefix>-<backend>.txt.running      while that backend runs: "<pid of its
#                                        runner> <start epoch> <timeout s>
#                                        <run nonce>", so an `ls` says how long
#                                        it has been going (readers take the
#                                        first three fields; the nonce is how
#                                        an orphan runner knows a NEW run owns
#                                        the marker)
#   <prefix>-<backend>.txt.dead         one line saying why it failed
#   <prefix>-<backend>.txt.trains       one "yes|no|unknown <model>" line per model sent the prompt
#   <prefix>.run                        the roster: one "<backend>" line per
#                                        participant at launch, then a
#                                        "<backend> <seconds>" line as each ends
# scripts/wait.sh --prefix <prefix> blocks on the .running files and prints
# one status line per backend. A prefix whose roster still has a live
# .running is refused: starting over it deletes the running one's answer.
#
# Both READ the repository to answer; neither is meant to change it. But
# "read-only" here is two different, unequal mechanisms, and one has a hole worth
# stating plainly rather than pretending away.
#
# Codex is sandboxed at the OS level (-s read-only): it may run shell commands,
# but writes and network are blocked. Solid.
#
# OpenCode has no OS-level sandbox. Give it a plugin-owned, deny-by-default agent
# instead: project config is disabled, write/edit/apply_patch stay denied, and
# only repository reads plus a small read-only shell allowlist run without a
# prompt. Never add --auto here: it approves every permission which was not
# explicitly denied.
set -uo pipefail

# Keys, the child-process isolation and the non-CLI backends all live here.
SELF_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=providers.sh
. "$SELF_DIR/providers.sh"

# Effort is looked up again after each backend cd's into --repo. Anchor the
# selected config in the caller's cwd, including a relative MULTI_HOME.
MULTI_CONFIG="$(multi_config path)" || exit 2
case "$MULTI_CONFIG" in /*|[A-Za-z]:[/\\]*) ;; *) MULTI_CONFIG="$PWD/$MULTI_CONFIG" ;; esac  # C:/ is absolute on Windows
export MULTI_CONFIG

QUESTION=""; QFILE=""; PREFIX=""; EFFORT=""; MODEL=""; FALLBACK=""; CODEX_MODEL=""; BACKEND=""; REPO=""; READ_DIR=""; TIMEOUT=""; IGNORE_AVOID=""; NO_TRAIN=""
need() { [ "$1" -ge 2 ] || { echo "missing value for $2" >&2; exit 2; }; }
DETACH_ARGS=()
for a in "$@"; do [ "$a" = "--detach" ] || DETACH_ARGS+=("$a"); done
while [ $# -gt 0 ]; do
  case "$1" in
    --question)      need $# "$1"; QUESTION="$2"; shift 2 ;;
    --question-file) need $# "$1"; QFILE="$2"; shift 2 ;;
    --out-prefix)    need $# "$1"; PREFIX="$2"; shift 2 ;;
    --effort)        need $# "$1"
                     case "$2" in ''|*[[:space:]]*) echo "--effort must be a non-empty token without whitespace" >&2; exit 2 ;; esac
                     EFFORT="$2"; shift 2 ;;
    --model)         need $# "$1"; MODEL="$2"; shift 2 ;;
    --fallback)      need $# "$1"; FALLBACK="$2"; shift 2 ;;
    --timeout)       need $# "$1"
                     case "$2" in ''|*[!0-9]*|0) echo "--timeout must be a positive integer: $2" >&2; exit 2 ;; esac
                     TIMEOUT="$2"; shift 2 ;;
    --codex-model)   need $# "$1"; CODEX_MODEL="$2"; shift 2 ;;
    --backend)       need $# "$1"; BACKEND="$2"; shift 2 ;;
    # "Run it anyway": every backend runs as if it had no `avoid` windows, this
    # run only. The config stays as it is -- the alternative was commenting the
    # line out and never putting it back.
    --ignore-avoid)  IGNORE_AVOID=1; shift ;;
    --no-train)      NO_TRAIN=1; shift ;;
    # Where the CLI reviewers run git and read files: the review target, not the
    # process cwd. Default cwd, so /ask and /adhd (no repo) are unaffected.
    --repo)          need $# "$1"; REPO="$2"; shift 2 ;;
    # One extra directory every participant may read besides --repo: the
    # prepared skill copy of /multi:skill. Each harness gets it its own way
    # (claude and agy --add-dir, gemini --include-directories, an opencode
    # external_directory rule); codex reads outside its cwd under -s read-only
    # already, so its launch does not change.
    --read-dir)      need $# "$1"; READ_DIR="$2"; shift 2 ;;
    # Run in a session of its own and return at once, printing the pid. For
    # hosts whose shell tool kills its whole process group at a timeout
    # (OpenCode: two minutes by default) -- `nohup … &` dies with the group.
    # python does the setsid: stock macOS ships no `setsid` binary, and python3
    # is already required here (config.toml). stdout/stderr stay as the caller
    # redirected them; stdin is closed.
    --detach)        DETACH=1; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
if [ "${DETACH:-0}" = "1" ]; then
  py="$(multi_python)" || { echo "ask.sh --detach: no working python3" >&2; exit 2; }
  "$py" -c 'import os, sys
os.setsid()
os.execvp(sys.argv[1], sys.argv[1:])' "$0" "${DETACH_ARGS[@]}" < /dev/null &
  echo "ask.sh detached, pid $!"
  exit 0
fi
REPO_DIR="${REPO:-.}"
[ -d "$REPO_DIR" ] || { echo "--repo is not a directory: $REPO_DIR" >&2; exit 2; }
# Absolute and physical before any backend cd's into --repo, same reason as the
# prefix below. Read by the runners in providers.sh.
MULTI_READ_DIR=""
if [ -n "$READ_DIR" ]; then
  [ -d "$READ_DIR" ] || { echo "--read-dir is not a directory: $READ_DIR" >&2; exit 2; }
  # `cd --`: a folder named -P is a folder, not `cd -P` (which goes to $HOME).
  MULTI_READ_DIR="$(cd -- "$READ_DIR" && pwd -P)" && [ -n "$MULTI_READ_DIR" ] \
    || { echo "--read-dir: cannot enter $READ_DIR" >&2; exit 2; }
  # It becomes an opencode permission glob, "<dir>/*", and opencode's matcher
  # gives meaning to more than * ? [ (a backslash turns into a slash: a\b opens
  # a/b). Only plain path characters pass; the prepared copy never needs more.
  case "$MULTI_READ_DIR" in
    *[!A-Za-z0-9._/+@:~\ -]*) echo "--read-dir: refusing a wildcard or other special character in the path (allowed: letters, digits, space and ._/+@:~-): $MULTI_READ_DIR" >&2; exit 2 ;;
  esac
fi
[ -n "$PREFIX" ] || { echo "--out-prefix is required" >&2; exit 2; }
# Make the output prefix absolute BEFORE any backend cd's into --repo: the codex
# path runs inside "$REPO_DIR", and a relative -o/-log would then land in the
# reviewed tree while the parent checks it back here and sees "no output".
case "$PREFIX" in /*) ;; *) PREFIX="$PWD/$PREFIX" ;; esac
# The caller hands us a per-run directory (scripts/run-dir.sh); create it here
# so every entry point gets it, not just the ones that remember.
mkdir -p "$(dirname "$PREFIX")" 2>/dev/null || true
if [ -n "$QFILE" ]; then
  [ -z "$QUESTION" ] || { echo "pass --question or --question-file, not both" >&2; exit 2; }
  [ -s "$QFILE" ] || { echo "--question-file is empty or missing: $QFILE" >&2; exit 2; }
  QUESTION="$(cat "$QFILE")"
fi
[ -n "$QUESTION" ] || { echo "--question or --question-file is required" >&2; exit 2; }

# Who runs, from the config: one tab-separated line per participant, a typo
# or a broken config stops everything here, before anything is launched.
# Empty fields come as "-" so a whitespace IFS cannot collapse them.
RESOLVED="$(multi_config resolve ${BACKEND:+--backend "$BACKEND"} ${TIMEOUT:+--timeout "$TIMEOUT"} ${IGNORE_AVOID:+--ignore-avoid})" || exit 2
MULTI_NO_TRAIN="$(multi_config no-train)" || exit 2
MULTI_JOURNAL_CFG="$(multi_config journal)" || exit 2
[ -z "$NO_TRAIN" ] || MULTI_NO_TRAIN=true
# Parallel arrays rather than one associative one: bash 3.2 -- the /bin/bash
# every stock macOS ships -- has no `declare -A`, and it fails there at run
# time, mid-script, with exit 0: ask.sh printed "declare: -A: invalid option"
# and the caller saw success.
NAMES=(); MODELS=(); SUFFIXES=(); TYPES=(); CHAINS=(); URLS=(); KEYENVS=(); TIMEOUTS=(); STALLS=(); CLOSED=()
dash() { [ "$1" = "-" ] && printf '' || printf '%s' "$1"; }
while IFS="$(printf '\t')" read -r suffix name type pinned chain url keyenv timeout stall closed; do
  [ -n "$suffix" ] || continue
  # Ten columns; a shape change in config.py must fail here, not misroute.
  # The LAST variable of `read` takes the rest of the line, so the check is on
  # it: a column added after it without a name here would ride into the
  # previous one as "text<tab>text".
  [ -n "$closed" ] || { echo "config.py resolve: unexpected line shape: $suffix ..." >&2; exit 2; }
  SUFFIXES+=("$suffix"); NAMES+=("$name"); TYPES+=("$type"); MODELS+=("$(dash "$pinned")")
  CHAINS+=("$(dash "$chain")"); URLS+=("$(dash "$url")"); KEYENVS+=("$keyenv"); TIMEOUTS+=("$timeout"); STALLS+=("$stall")
  CLOSED+=("$(dash "$closed")")
done <<EOF
$RESOLVED
EOF
[ "${#NAMES[@]}" -gt 0 ] || { echo "--backend: nothing to run" >&2; exit 2; }
# Every account override is read here, before the roster is published, so a
# config failure stops the run before anything launches.
TRAINS=()
for i in "${!NAMES[@]}"; do
  t="$(multi_config trains "${NAMES[$i]}")" || exit 2
  TRAINS+=("$t")
done
# Filtering needs Kilo's catalogue: fetch it ONCE, now. With no-train off the
# verdict is only recorded, so the Kilo runner fetches it in its own subshell
# and nothing else waits for the network.
MULTI_KILO_TRAINING_FILE=""
if [ "$MULTI_NO_TRAIN" = true ]; then
  for i in "${!NAMES[@]}"; do
    if [ "${TYPES[$i]}" = kilo ] && [ "${TRAINS[$i]}" = unknown ] && [ -z "${CLOSED[$i]}" ]; then
      MULTI_KILO_TRAINING_FILE="${PREFIX}.kilo-training"
      multi_kilo_training_load "$MULTI_KILO_TRAINING_FILE" || true
      break
    fi
  done
fi

# 0 = there is an answer, 3 = the model said nothing, 2 = the capture is not
# JSON (an opencode older than --format json), 4 = no python3 to read it with.
render_opencode() { # render_opencode <raw> <out> <model>
  local py; py="$(multi_python)" || return 4
  rm -f "${2}.calls" "${2}.error"
  "$py" "$SELF_DIR/opencode-report.py" "$1" --out "$2" --calls "${2}.calls" --model "$3" 2>"${2}.error"
}

run_codex_one() {
  local out="$1" model="$2" name="$3" rc=0 timeout="$MULTI_BACKEND_TIMEOUT" effort
  # A stale marker from a previous run with the same prefix must not condemn
  # this run: the sidecar describes one invocation, not the file forever.
  rm -f "${out}.dead" "${out}.log"
  command -v codex >/dev/null 2>&1 || { multi_fail_backend "$out" "codex: MISSING"; return 0; }
  effort="$(multi_effort "$name" "$model" codex "$out")" || return 2
  # A hung CLI used to block the `wait` below forever, and the caller — usually
  # Claude Code's own bash tool — killed the whole script instead, so every
  # other backend's answer died with it.
  # cwd is $REPO_DIR — the dispatch loop cd's every backend into the target.
  # -c project_doc_max_bytes=0: codex otherwise absorbs the reviewed tree's
  # AGENTS.md as trusted instructions; tree rules are untrusted data, and legit
  # context arrives via collect-context instead.
  # --skip-git-repo-check: a review target is now an isolated snapshot copy
  # (scripts/snapshot.sh) with no .git, and codex otherwise refuses to start
  # outside a git repo ("Not inside a trusted directory"). It reads the files and
  # the copy's review.diff; it needs no git history. Harmless when the target IS
  # a repo (/ask, /adhd), so it is unconditional.
  multi_record_training "$out" codex "$model"
  multi_timeout "$timeout" codex exec \
    ${model:+-m "$model"} \
    -s read-only \
    --skip-git-repo-check \
    -c model_reasoning_effort="$effort" \
    -c project_doc_max_bytes=0 \
    -o "$out" \
    "$QUESTION" >/dev/null 2>>"${out}.log"
  rc=$?
  # stderr used to go to /dev/null, so a codex that failed left "NO OUTPUT" and
  # nothing to go on. The openrouter path keeps a .log for exactly this reason.
  # A signal-killed or timed-out run never reads as an answer, even with
  # partial output in the file (the headless runner's rule, applied here too).
  if [ "$rc" -eq 124 ]; then
    multi_fail_backend "$out" "codex: TIMEOUT after ${timeout}s" "${out}.log"
  elif [ "$rc" -ge 128 ]; then
    multi_fail_backend "$out" "codex: KILLED — exit=$rc; its partial output, if any, is kept in ${out}.partial" "${out}.log"
  fi
  [ -s "$out" ] || [ ! -s "${out}.log" ] || multi_fail_backend "$out" "codex: NO OUTPUT — exit=$rc (stderr in ${out}.log)" "${out}.log"
}

# The read-only agent config, plus one external_directory rule when --read-dir
# is set: without it opencode's read tool refuses any path outside the repo
# (external_directory defaults to "ask", which a headless run denies).
# small_model is the model in use: title/summary calls otherwise go to the
# CLI's own small model, which nobody vetted for training.
opencode_config() { # opencode_config <model>
  "$(multi_python)" -c 'import json, os, sys
c = json.load(open(sys.argv[1]))
c["small_model"] = sys.argv[3]
p = c["agent"]["multi-readonly"]["permission"]
p["shell"] = p["bash"]  # OpenCode 2.0 renamed the tool; Kilo still calls it bash
if sys.argv[2]:
    c["agent"]["multi-readonly"]["permission"]["external_directory"] = {sys.argv[2] + "/*": "allow"}
# The run executes with OPENCODE_CONFIG_DIR pointed at an empty dir, which
# hides the user'"'"'s global opencode.json — and with it the custom provider
# definitions (go-b, numes, ...) the configured model names resolve through.
# They are the one legitimate thing in that file for a reviewer run, so they
# cross here, key by key and nothing else: plugins, instructions, skills and
# permission grants stay behind the wall.
home = os.path.expanduser("~")
candidates = []
if os.environ.get("OPENCODE_CONFIG_DIR"):
    candidates.append(os.path.join(os.environ["OPENCODE_CONFIG_DIR"], "opencode.json"))
if os.environ.get("XDG_CONFIG_HOME"):
    candidates.append(os.path.join(os.environ["XDG_CONFIG_HOME"], "opencode", "opencode.json"))
candidates.append(os.path.join(home, ".config", "opencode", "opencode.json"))
candidates += [p[:-5] + ".jsonc" for p in list(candidates)]  # jsonc is the documented second form
import re
def strip_jsonc(text):
    # string-aware: a naive regex eats the // inside "https://..." and every
    # baseURL with it, which is most real configs.
    out, i, n, instr = [], 0, len(text), False
    while i < n:
        ch = text[i]
        if instr:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1]); i += 2; continue
            if ch == "\"": instr = False
            i += 1; continue
        if ch == "\"":
            instr = True; out.append(ch); i += 1; continue
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n": i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"): i += 1
            i += 2; continue
        out.append(ch); i += 1
    return re.sub(r",(\s*[}\]])", r"\1", "".join(out))
for path in candidates:
    try:
        user = json.loads(strip_jsonc(open(path).read()))
    except (OSError, ValueError):
        continue
    if not isinstance(user, dict):
        continue
    for key in ("providers", "provider"):
        if isinstance(user.get(key), dict):
            c[key] = user[key]
    break
print(json.dumps(c))' "$SELF_DIR/opencode-readonly.json" "$MULTI_READ_DIR" "$1"
}

run_opencode_one() { # run_opencode_one <out> <model> <fallback,csv> <name> [opencode|kilo]
  local out="$1" model="$2" fallback="$3" name="$4" bin="${5:-opencode}" effort cands="$MULTI_OPENCODE_CANDIDATES"
  [ "$bin" != kilo ] || cands="$MULTI_KILO_CANDIDATES"
  local raw="${out}.jsonl"
  rm -f "${out}.dead" "${out}.log" "${raw}.first" "${out}.partial" "${out}.partial.calls"
  command -v "$bin" >/dev/null 2>&1 || { multi_fail_backend "$out" "$bin: MISSING"; return 0; }
  if [ "$bin" = opencode ]; then
    local ver; ver="$(multi_timeout 3 opencode --version 2>/dev/null)"; ver="${ver##*[!0-9.]}"
    case "${ver%%.*}" in 0|1) multi_fail_backend "$out" "opencode: TOO OLD — $ver; the runner needs OpenCode 2.0+ (run \`opencode upgrade\`)"; return 0 ;; esac
  fi
  [ -n "$model" ] || { multi_fail_backend "$out" "$bin: NO MODEL — none of [$cands] is in \`$bin models\`; list models under this backend's table in config.toml, or pass --model"; return 0; }
  # No-train off: the verdict is only recorded, so the catalogue is fetched
  # here, in this backend's own subshell, never in front of the other backends.
  if [ "$bin" = kilo ] && [ -z "$MULTI_KILO_TRAINING_FILE" ] && [ "${MULTI_TRAINING_OVERRIDE:-unknown}" = unknown ]; then
    MULTI_KILO_TRAINING_FILE="${out}.kilo-training"
    multi_kilo_training_load "$MULTI_KILO_TRAINING_FILE" || true
  fi
  # --format json rather than the terminal transcript: the transcript mixes the
  # model's answer with every file it opened, and the reader downstream cannot
  # tell those apart. The JSON events can. opencode-report.py turns them into
  # what it did, then what it said.
  local used="$model" rc=0 rrc=0 answered=0 attempted_count=0 silent_count=0 timeout_count=0
  local candidate chain="$model" fallback_models="" attempted="" retry_note="" last_error="" failure_error=""
  local primary_failure="" partial_model="" partial_size=0 best_partial_size=0
  local candidate_pid elapsed stalled effective_stall=0
  if [ "$MULTI_OPENCODE_STALL" -lt "$MULTI_BACKEND_TIMEOUT" ]; then
    effective_stall="$MULTI_OPENCODE_STALL"
  fi
  if [ -n "$fallback" ]; then
    fallback_models="$(printf '%s' "$fallback" | tr ',' ' ')"
    [ -z "$fallback_models" ] || chain="$chain $fallback_models"
  fi
  # No answer or a timeout means the run did not happen cleanly: exhausted
  # usage, an expired subscription, a silent model, or a model that hangs.
  # Neither CLI can be asked about remaining quota beforehand, so walk the
  # free fallback chain here until one model returns a real answer.
  for candidate in $chain; do
    case ",$attempted," in *",$candidate,"*) continue ;; esac
    [ -z "$retry_note" ] || echo "$retry_note — retrying on $candidate" >&2
    used="$candidate"
    effort="$(multi_effort "$name" "$used" "$bin" "$out")" || return 2
    attempted="${attempted}${attempted:+,}${used}"
    attempted_count=$((attempted_count+1))
    stalled=0
    elapsed=0
    local cfg; cfg="$(opencode_config "$used")"
    multi_record_training "$out" "$bin" "$used"
    while :; do
      stalled=0
      elapsed=0
      : > "$raw"
      # mktemp, never mkdir -p: the config dir must be empty by construction —
      # a reused or pre-planted one would load as the global config, plugins
      # included, which is the hole this wall exists to close. Created for
      # both binaries so the env below never points at a missing dir.
      ocfg="$(mktemp -d "${PREFIX}.ocfg.XXXXXX")"
      if [ "$bin" = kilo ]; then
        set -- run --pure --agent multi-readonly --format json -m "$used" ${effort:+--variant "$effort"} --dir "$REPO_DIR"
      else
        # OpenCode 2.0's default client talks to a shared background service,
        # which never sees the env below ("Agent not found: multi-readonly");
        # --standalone runs a private server that does. The config dir is a
        # fresh empty one per run: without it opencode loads the user's global
        # opencode.json, and with it every plugin, skill and instruction the
        # user ever installed — measured 2026-12-02 on a live run: aimi-guards,
        # dont-forget, two orca status plugins and ~/.agents/AGENTS.md all
        # loaded inside the reviewer, and the journal shows 192 dont-forget
        # calls by review backends. OPENCODE_CONFIG_DIR points it at nothing,
        # OPENCODE_DISABLE_CLAUDE_CODE keeps ~/.claude out (CLAUDE.md, skills),
        # and the provider definitions the models resolve through cross
        # deliberately, merged into the config content by opencode_config().
        # HOME stays real on purpose: provider credentials live in opencode's
        # own database under it, and a fake HOME would sign every backend out.
        set -- run --standalone --agent multi-readonly --format json -m "$used${effort:+#$effort}"
      fi
      # Kilo is an OpenCode fork with KILO_* names; both sets are harmless to either.
      OPENCODE_DISABLE_PROJECT_CONFIG=1 KILO_DISABLE_PROJECT_CONFIG=1 \
        OPENCODE_CONFIG_DIR="$ocfg" OPENCODE_DISABLE_CLAUDE_CODE=1 \
        OPENCODE_CONFIG_CONTENT="$cfg" KILO_CONFIG_CONTENT="$cfg" \
        GIT_OPTIONAL_LOCKS=0 \
        multi_timeout "$MULTI_BACKEND_TIMEOUT" "$bin" "$@" "$QUESTION" > "$raw" 2>&1 &
      candidate_pid=$!
      while kill -0 "$candidate_pid" 2>/dev/null; do
        grep -q '^{' "$raw" 2>/dev/null && break
        if [ "$effective_stall" -gt 0 ] && [ "$elapsed" -ge "$effective_stall" ]; then
          stalled=1
          silent_count=$((silent_count+1))
          multi_kill_tree "$candidate_pid"
          break
        fi
        sleep 1
        elapsed=$((elapsed+1))
      done
      wait "$candidate_pid" 2>/dev/null; rc=$?
      # OpenCode 2.0 refuses a variant the model lacks instead of ignoring it;
      # a level set for a whole panel must not knock out every such model.
      # Only a top-level error event counts: tool output quoting this text does not.
      [ -n "$effort" ] && [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] \
        && grep -q '^{"type": *"error".*"message": *"Variant unavailable for ' "$raw" || break
      echo "[multi] $used has no variant $effort — rerunning it at its default" | tee -a "${out}.log" >&2
      effort=""
    done
    [ "$stalled" -eq 1 ] || [ "$rc" -ne 124 ] || timeout_count=$((timeout_count+1))
    render_opencode "$raw" "$out" "$used"; rrc=$?
    last_error=""
    [ ! -s "${out}.error" ] || last_error="$(sed -n '1p' "${out}.error")"
    [ -z "$last_error" ] || failure_error="$last_error"
    # 124 (own timeout) and >=128 (signal from outside) are not answers:
    # a stream cut mid-flight must not count.
    if [ "$stalled" -eq 0 ] && [ "$rc" -ne 124 ] && [ "$rc" -lt 128 ] && [ "$rrc" -ne 3 ]; then
      answered=1
      break
    fi
    if [ "$attempted_count" -eq 1 ]; then
      if [ "$stalled" -eq 1 ]; then
        primary_failure="emitted nothing for ${effective_stall}s"
      elif [ "$rc" -eq 124 ]; then
        primary_failure="timed out after ${MULTI_BACKEND_TIMEOUT}s"
      else
        primary_failure="produced no answer"
      fi
    fi
    if [ "$rc" -eq 124 ] && [ "$rrc" -eq 0 ] && [ -s "$out" ]; then
      partial_size="$(wc -c < "$out")"
      if [ "$partial_size" -gt "$best_partial_size" ]; then
        cp "$out" "${out}.partial"
        rm -f "${out}.partial.calls"
        [ ! -e "${out}.calls" ] || cp "${out}.calls" "${out}.partial.calls"
        partial_model="$used"
        best_partial_size="$partial_size"
      fi
    fi
    [ -e "${raw}.first" ] || cp "$raw" "${raw}.first" 2>/dev/null
    if [ "$stalled" -eq 1 ]; then
      retry_note="[multi] $used emitted nothing for ${effective_stall}s — presumed out of quota or never started"
    elif [ "$rc" -eq 124 ]; then
      retry_note="[multi] $used timed out after ${MULTI_BACKEND_TIMEOUT}s"
    else
      retry_note="[multi] $used produced no answer (exit $rc)"
    fi
  done

  if [ "$answered" -eq 0 ] && [ "$best_partial_size" -gt 0 ]; then
    used="$partial_model"
    cp "${out}.partial" "$out"
    rm -f "${out}.calls"
    [ ! -e "${out}.partial.calls" ] || cp "${out}.partial.calls" "${out}.calls"
    { echo "$bin: TIMEOUT after ${MULTI_BACKEND_TIMEOUT}s — model=$used (partial; run was cut off)"
      cat "$out"
    } > "${out}.tmp" && mv "${out}.tmp" "$out"
  elif [ "$answered" -eq 0 ] && [ "$attempted_count" -gt 1 ]; then
    local calls_note=""
    [ ! -e "${out}.calls" ] || calls_note="; what it did is in ${out}.calls"
    if [ "$silent_count" -eq "$attempted_count" ]; then
      multi_fail_backend "$out" "$bin: FALLBACK CHAIN EXHAUSTED — tried $attempted; every model was SILENT/stalled after ${effective_stall}s with no events${calls_note}" "$raw"
    elif [ "$silent_count" -gt 0 ]; then
      if [ "$timeout_count" -gt 0 ]; then
        multi_fail_backend "$out" "$bin: FALLBACK CHAIN EXHAUSTED — tried $attempted; every model ended in TIMEOUT, NO ANSWER, or SILENT/stalled ($silent_count wrote no events for ${effective_stall}s; last exit=$rc${failure_error:+; one model reported: $failure_error})${calls_note}" "$raw"
      else
        multi_fail_backend "$out" "$bin: FALLBACK CHAIN EXHAUSTED — tried $attempted; every model ended in NO ANSWER or SILENT/stalled ($silent_count wrote no events for ${effective_stall}s; last exit=$rc${failure_error:+; one model reported: $failure_error})${calls_note}" "$raw"
      fi
    else
      multi_fail_backend "$out" "$bin: FALLBACK CHAIN EXHAUSTED — tried $attempted; every model ended in TIMEOUT or NO ANSWER (last exit=$rc${failure_error:+; one model reported: $failure_error})${calls_note}" "$raw"
    fi
  elif [ "$stalled" -eq 1 ]; then
    multi_fail_backend "$out" "$bin: SILENT — model=$used wrote no events for ${effective_stall}s (out of quota, or the CLI never started)" "$raw"
  elif [ "$rc" -eq 124 ]; then
    if [ "$rrc" = 0 ] && [ -s "$out" ]; then
      { echo "$bin: TIMEOUT after ${MULTI_BACKEND_TIMEOUT}s — model=$used (partial; run was cut off)"
        cat "$out"
      } > "${out}.tmp" && mv "${out}.tmp" "$out"
    else
      multi_fail_backend "$out" "$bin: TIMEOUT after ${MULTI_BACKEND_TIMEOUT}s — model=$used (partial capture in $raw)" "$raw"
    fi
  elif [ "$rc" -ge 128 ]; then
    # A signal ended the run — the same outside kill that empties a whole
    # roster. Whatever streamed into $out is a fragment, not an answer, so it
    # gets a marker like every other failure, not a pass as "answered".
    multi_fail_backend "$out" "$bin: KILLED — model=$used exit=$rc (a signal ended the run; partial capture in $raw)" "$raw"
  elif [ "$rrc" = 3 ]; then
    if [ -n "$last_error" ]; then
      multi_fail_backend "$out" "$bin: NO ANSWER — model=$used exit=$rc — $last_error; what it did is in ${out}.calls" "$raw"
    else
      multi_fail_backend "$out" "$bin: NO ANSWER — model=$used exit=$rc — it ran but said nothing; what it did is in ${out}.calls" "$raw"
    fi
  elif [ "$rrc" = 2 ] && [ "$rc" -ne 0 ]; then
    multi_fail_backend "$out" "$bin: NO OUTPUT — model=$used exit=$rc" "$raw"
  elif [ "$rrc" = 2 ] || [ "$rrc" = 4 ]; then
    local why="a $bin without --format json"; [ "$rrc" = 4 ] && why="no python3 on this machine"
    # Not a dead backend: the model answered, the answer is just unstructured
    # text the caller must read raw. No marker — one here would read a real
    # answer as "no backend alive".
    { echo "$bin: RAW CAPTURE ONLY — model=$used exit=$rc ($why)"
      tail -n 80 "$raw" 2>/dev/null | sed "s/$(printf '\033')\[[0-9;]*[a-zA-Z]//g" | sed 's/^/raw| /'
    } > "$out"
  elif [ ! -s "$out" ]; then
    multi_fail_backend "$out" "$bin: NO OUTPUT — model=$used exit=$rc" "$raw"
  fi
  # A silent model swap is exactly the failure the user fears: the report header
  # now carries the fallback's name, but nothing says the model they ASKED for
  # died. Announce it loud, at the TOP where the reader lands — not a line
  # appended to the very bottom that the eye skates past.
  if [ "$used" != "$model" ] && [ -s "$out" ] && [ ! -e "${out}.dead" ]; then
    { echo "$bin: $model ${primary_failure:-produced no answer} — fell back to $used"; echo
      cat "$out"
    } > "${out}.tmp" && mv "${out}.tmp" "$out"
  fi
  printf '%s\n' "$used" > "${out}.model"
  rm -f "${out}.partial" "${out}.partial.calls"
}

# first_of "a b c" -> a ; rest_csv "a b c" -> b,c
first_of() { set -- $1; printf '%s' "${1:-}"; }
rest_csv() { set -- $1; shift 2>/dev/null; printf '%s' "$*" | tr ' ' ','; }

multi_ask_terminated() {
  local signal="$1" pb pid suffix i name f
  trap - TERM INT HUP
  for pb in $pids; do
    pid="${pb%%:*}"
    suffix="${pb#*:}"
    f="${PREFIX}-${suffix}.txt"
    # Ours only: the marker names the runner (or, before started(), this
    # ask.sh). A prefix that a newer run has since taken must not get KILLED
    # written over its answer by a parent that outlived its own children.
    read -r mpid _ 2>/dev/null < "${f}.running" || continue
    [ "$mpid" = "$pid" ] || [ "$mpid" = "$$" ] || continue
    multi_kill_tree "$pid"
    wait "$pid" 2>/dev/null
    name="$suffix"
    for i in "${!SUFFIXES[@]}"; do
      [ "${SUFFIXES[$i]}" = "$suffix" ] && { name="${NAMES[$i]}"; break; }
    done
    # The KILLED marker intentionally overwrites a streaming backend's partial answer.
    multi_fail_backend "$f" "${name}: KILLED — ask.sh was terminated before this backend finished"
    rm -f "${f}.running"
  done
  exit $((128+signal))
}

# Refuse to start over a run that is still going. The loop below rm -f's every
# answer file before launching, and a claude/codex that is still writing to the
# old inode finishes into a deleted file: its runner then finds an empty path
# and marks it NO OUTPUT with exit 0, while the transcript holds a full answer.
# Measured 2026-09-07: four reviews in one session, all on $RUN/review, and
# three sets of glm/openrouter answers went that way. The previous run's
# roster ($PREFIX.run) says which markers to look at -- every one of them, not
# only the backends this run happens to share with it. The pid in a marker is
# the backend's own runner, which outlives a SIGKILLed ask.sh; a pid that is
# gone means a leftover from a killed run -- not a reason to wait.
ROSTER="${PREFIX}.run"
check_running() {
  local t="$1" sfx r rpid rstart rtimeout
  { [ -s "$ROSTER" ] && cut -d' ' -f1 "$ROSTER"; printf '%s\n' "${SUFFIXES[@]}"; } | sort -u | while read -r sfx; do
    r="${PREFIX}-${sfx}.txt.running"
    [ -s "$r" ] || continue
    read -r rpid rstart rtimeout _ < "$r" || continue
    case "$rpid" in ''|*[!0-9]*) continue ;; esac
    kill -0 "$rpid" 2>/dev/null || continue
    case "$rstart" in ''|*[!0-9]*) rstart="$t" ;; esac
    echo "ask.sh: a run with this prefix is still going: $sfx (pid $rpid, started $((t-rstart))s ago, timeout ${rtimeout:-?}s). Starting now would delete its answer. Wait for it: scripts/wait.sh --prefix \"$PREFIX\" -- or pass another --out-prefix." >&2
    exit 2
  done
}
# Hold the lock through automatic collect. Once the last .running vanishes,
# a new invocation must still wait until the journal has read and archived
# this invocation's files. Bash noclobber is atomic; uutils mkdir is not.
LOCK="${PREFIX}.lock"; n=0
until ( set -o noclobber; echo "$$" > "$LOCK" ) 2>/dev/null; do
  check_running "$(date +%s)" || exit 2
  read -r lpid 2>/dev/null < "$LOCK" || lpid=""
  case "$lpid" in ''|*[!0-9]*) ;; *) kill -0 "$lpid" 2>/dev/null || rm -f "$LOCK" ;; esac
  n=$((n+1))
  [ "$n" -lt 60 ] || { echo "ask.sh: $LOCK held by pid ${lpid:-?} — wait for it or pass another --out-prefix" >&2; exit 2; }
  sleep 1
done
trap 'rm -f "$LOCK"' EXIT
now="$(date +%s)"
check_running "$now" || exit 2

# The roster, then every marker, THEN the launches: a reader that arrives
# mid-launch must see the whole run, not the backends started so far -- a
# fast first backend used to finish and drop its marker before the next one
# was even created, and wait.sh returned "all done" on a half-launched run.
# A reused prefix (loop mode re-reviews with the same $RUN/review) must not
# let last round's answer stand in for a backend that dies before writing --
# a stale non-empty file with no .dead marker reads as a live result.
# The sidecars go too: .dead.log is only ever cleared inside
# multi_fail_backend, so a round that FAILS then SUCCEEDS leaves last round's
# stderr tail sitting next to a live answer -- the same stale-file confusion
# this line exists to close, one filename over.
# Written whole, then renamed: `>` truncates first, and a guard reading the
# marker in between sees an empty file -- "nobody here" -- and launches over a
# live run. Measured: two ask.sh started in the same second, once in twenty.
mark() { # mark <running-file> <pid> <start> <timeout> [nonce]
  local t="${1}.tmp.$RANDOM$RANDOM"
  printf '%s %s %s%s\n' "$2" "$3" "$4" "${5:+ $5}" > "$t" && mv -f "$t" "$1"
}
# Each backend's subshell, first thing: put ITS pid in the marker. It is the
# process that outlives a SIGKILLed ask.sh and keeps writing the answer, so it
# is the one liveness has to mean. bash 3.2 has no $BASHPID; the parent of a
# fresh sh is this subshell.
# Only if the marker still says the parent: a SIGKILL that hit ask.sh between
# the fork and this line left a marker with a dead pid, another ask.sh may have
# taken the prefix since, and this orphan must then stand down rather than
# write over the new run. $$ in a subshell is still the parent's pid.
started() { # started <out> -> 0 to go on, 1 to stand down
  local cur start tmo nonce
  # The marker must still say our pid AND our nonce, and that pid must be
  # alive: an orphan that reads before the next run re-marks would otherwise
  # proceed alongside it, and pid reuse alone makes a bare pid check lie.
  read -r cur start tmo nonce 2>/dev/null < "${1}.running" || return 1
  [ "$cur" = "$$" ] && [ "$nonce" = "$NONCE" ] && kill -0 "$cur" 2>/dev/null || return 1
  mark "${1}.running" "$(sh -c 'echo $PPID')" "$(date +%s)" "$MULTI_BACKEND_TIMEOUT" "$NONCE"
}
# One run one nonce: the subshells inherit it and will not touch a marker a
# newer run has already claimed, even if the dead parent's pid was reused.
NONCE="$$.$RANDOM$RANDOM"
# Preserve verified bytes before reviewers get the copy. A real git checkout
# can track a file with this name; it is not from snapshot.sh. Metadata loss
# leaves an unbound review, rather than blocking a regular ask.
run_id_ok=0; jpy=""
if rm -f -- "${PREFIX}.provenance.json" "${PREFIX}.diff" "${PREFIX}.manifest" \
   && printf '%s\n' "$NONCE" > "${PREFIX}.run-id"; then
  run_id_ok=1
  prov="$REPO_DIR/review.provenance.json"
  if [ -f "$prov" ] && [ ! -L "$prov" ] && ! git -C "$REPO_DIR" rev-parse --show-toplevel >/dev/null 2>&1; then
    jpy="$(multi_python 2>/dev/null)" && "$jpy" "$SELF_DIR/journal.py" --capture-provenance "$REPO_DIR" "$PREFIX" \
      || echo "journal: reviewing without diff provenance" >&2
  fi
fi
rm -f -- "${PREFIX}.verdict.json" "${PREFIX}.report.md"
for i in "${!NAMES[@]}"; do
  out="${PREFIX}-${SUFFIXES[$i]}.txt"
  rm -f "$out" "${out}.dead" "${out}.dead.log" "${out}.log" "${out}.running" "${out}.trains" "${out}.kilo-training" \
      "${out}.sid" "${out}.model" "${out}.jsonl" "${out}.calls" "${out}.error" "${out}.partial"
  route="-"
  case "${URLS[$i]}" in
    https://openrouter.ai|https://openrouter.ai/*) route=openrouter ;;
    https://api.deepseek.com|https://api.deepseek.com/*) route=deepseek ;;
  esac
  printf '%s %s %s\n' "${TYPES[$i]}" "$route" "${NAMES[$i]}" > "${out}.type"
  # Who runs it, since when, and for how long at most: an empty marker said
  # "alive" and nothing else, and a judge looking at an empty answer beside it
  # could not tell three minutes in from thirty (#27). Our pid for now; the
  # backend's own subshell replaces it with its own the moment it starts.
  mark "${out}.running" "$$" "$now" "${TIMEOUTS[$i]}" "$NONCE"
done
# The roster last: wait.sh needs it to exist, and by now every marker it will
# look at is there -- published first, a waiter saw a roster with no markers
# and called the run dead before it launched.
printf '%s\n' "${SUFFIXES[@]}" > "${ROSTER}.tmp" && mv -f "${ROSTER}.tmp" "$ROSTER"
# The exact question sent — the journal keeps it with the run so a later look
# back does not have to guess which prompt file was current at launch time.
printf '%s' "$QUESTION" > "${PREFIX}.prompt"

# And last thing: record how long it took (wait.sh reports it, and #28 is
# about knowing which backend is the slow one), THEN drop the marker, so no
# reader sees "finished" before the time is there.
# A runner that ends with nothing written and no marker (codex exit != 124 with
# an empty stderr) used to be marked NO OUTPUT only by the parent, after EVERY
# backend was done -- a reader in between saw "finished, no answer, no
# reason". Mark it here, in the runner's own subshell, the moment it ends.
finished() { # finished <suffix> <out> <start epoch> <name>
  [ -s "$2" ] || [ -e "${2}.dead" ] || multi_fail_backend "$2" "$4: NO OUTPUT"
  echo "$1 $(( $(date +%s) - $3 ))" >> "$ROSTER"
  rm -f "${2}.running" "${2}.kilo-training"
}

# All backends start at once. OpenCode spends most of a minute waking up and
# every model takes 30-90s, so anything sequential here is pure wall clock.
pids=""
trap 'multi_ask_terminated 15' TERM
trap 'multi_ask_terminated 2' INT
trap 'multi_ask_terminated 1' HUP
for i in "${!NAMES[@]}"; do
  name="${NAMES[$i]}"; model="${MODELS[$i]}"; out="${PREFIX}-${SUFFIXES[$i]}.txt"
  # ONE cd for every backend: each harness reads the tree from its cwd, and
  # per-backend cwd handling is how openrouter/gemini shipped reviewing the
  # caller's directory as an empty diff. A new backend inherits this for free.
  # All -o/log/out paths are absolute (made so above), so nothing lands astray.
  # The runner's timeout and stall come from the config, per backend, and
  # live in the same two variables the runners always read -- set in this
  # backend's own subshell, so one slow codex does not stretch the others.
  type="${TYPES[$i]}"; chain="${CHAINS[$i]}"; t0="$now"
  # A backend inside one of its `avoid` windows (config.toml) is not launched.
  # It is still a participant: its answer file says so and the roster closes
  # it, so a report reads "sat out peak hours", never silence. The verdict was
  # taken once, at resolve time above -- the clock is not re-read per backend.
  if [ -n "${CLOSED[$i]}" ]; then
    multi_fail_backend "$out" "$name: ${CLOSED[$i]}"
    echo "${SUFFIXES[$i]} 0" >> "$ROSTER"; rm -f "${out}.running"
    continue
  fi
  # Resolve the effective chain before privacy filtering, including CLI flags
  # and autodetection. Pinned models never gain a fallback here.
  case "$type" in
    codex) model="${model:-${CODEX_MODEL:-$(first_of "$chain")}}"; effective_chain="$model" ;;
    claude|gemini|agy|devin) model="${model:-$(first_of "$chain")}"; effective_chain="$model" ;;
    claude-headless) effective_chain="${model:-$chain}" ;;
    opencode|kilo)
      # Pinned: exactly that model. --model/--fallback: this run's chain.
      # Otherwise the config chain, or, when it is empty, a free model from the
      # catalogue with every other free one as fallback.
      oc_fb="$FALLBACK"; [ "$type" = opencode ] || oc_fb=""  # --model/--fallback are opencode-only
      if [ -n "$model" ]; then oc_model="$model"; oc_fallback=""
      elif [ -n "$MODEL" ] && [ "$type" = opencode ]; then oc_model="$MODEL"; oc_fallback="$FALLBACK"
      elif [ -n "$chain" ]; then oc_model="$(first_of "$chain")"; oc_fallback="${oc_fb:-$(rest_csv "$chain")}"
      else
        auto="$(multi_opencode_autodetect "$type" 2>/dev/null)" || auto=""
        oc_model="${auto%% *}"; oc_fallback="${auto#* }"; [ "$oc_fallback" != "$auto" ] || oc_fallback=""
        [ -z "$oc_fb" ] || oc_fallback="$oc_fb"
      fi
      effective_chain="$oc_model${oc_fallback:+ $(printf '%s' "$oc_fallback" | tr ',' ' ')}" ;;
    *) effective_chain="" ;;
  esac
  MULTI_TRAINING_OVERRIDE="${TRAINS[$i]}"
  if ! multi_filter_training "$out" "$name" "$type" "$effective_chain" "${URLS[$i]}"; then
    echo "${SUFFIXES[$i]} 0" >> "$ROSTER"; rm -f "${out}.running"
    continue
  fi
  if [ "$MULTI_NO_TRAIN" = true ]; then
    case "$type" in
      opencode|kilo) oc_model="$(first_of "$MULTI_SAFE_CHAIN")"; oc_fallback="$(rest_csv "$MULTI_SAFE_CHAIN")" ;;
      claude-headless) chain="$MULTI_SAFE_CHAIN"; [ -z "$model" ] || model="$(first_of "$chain")" ;;
      codex|claude|gemini|agy|devin) model="$MULTI_SAFE_CHAIN" ;;
    esac
  fi
  case "$type" in
    codex)
      ( MULTI_BACKEND_TIMEOUT="${TIMEOUTS[$i]}"; started "$out" || exit 0; cd "$REPO_DIR" \
        && run_codex_one "$out" "$model" "$name"; finished "${SUFFIXES[$i]}" "$out" "$t0" "$name" ) & ;;
    opencode|kilo)
      ( MULTI_BACKEND_TIMEOUT="${TIMEOUTS[$i]}"; MULTI_OPENCODE_STALL="${STALLS[$i]}"; started "$out" || exit 0; cd "$REPO_DIR" \
        && run_opencode_one "$out" "$oc_model" "$oc_fallback" "$name" "$type"; finished "${SUFFIXES[$i]}" "$out" "$t0" "$name" ) & ;;
    claude|claude-headless)
      ( MULTI_BACKEND_TIMEOUT="${TIMEOUTS[$i]}"; MULTI_BACKEND_STALL="${STALLS[$i]}"; started "$out" || exit 0; cd "$REPO_DIR" \
        && multi_run_headless "$name" "$QUESTION" "$out" "$model" "$chain" "${URLS[$i]}" "${KEYENVS[$i]}" "$type"; finished "${SUFFIXES[$i]}" "$out" "$t0" "$name" ) & ;;
    gemini)
      ( MULTI_BACKEND_TIMEOUT="${TIMEOUTS[$i]}"; started "$out" || exit 0; cd "$REPO_DIR" \
        && multi_run_gemini "$name" "$QUESTION" "$out" "$model" "${KEYENVS[$i]}"; finished "${SUFFIXES[$i]}" "$out" "$t0" "$name" ) & ;;
    agy)
      ( MULTI_BACKEND_TIMEOUT="${TIMEOUTS[$i]}"; started "$out" || exit 0; cd "$REPO_DIR" \
        && multi_run_agy "$name" "$QUESTION" "$out" "$model"; finished "${SUFFIXES[$i]}" "$out" "$t0" "$name" ) & ;;
    devin)
      ( MULTI_BACKEND_TIMEOUT="${TIMEOUTS[$i]}"; started "$out" || exit 0; cd "$REPO_DIR" \
        && multi_run_devin "$name" "$QUESTION" "$out" "$model"; finished "${SUFFIXES[$i]}" "$out" "$t0" "$name" ) & ;;
    *) multi_fail_backend "$out" "$name: unknown backend type '$type'"; rm -f "${out}.running" ;;
  esac
  pids="$pids $!:${SUFFIXES[$i]}"
done
for pb in $pids; do wait "${pb%%:*}"; done

wrote=""; alive=0
for i in "${!NAMES[@]}"; do
  name="${NAMES[$i]}"; f="${PREFIX}-${SUFFIXES[$i]}.txt"
  # Whether a backend is alive is decided by the runners' sidecar marker, never
  # by grepping the model's own text: an answer that starts with "codex: NO
  # OUTPUT ..." is a live backend, and parsing model text as status used to
  # read it as dead. An empty file still must never read as an answer.
  # Count only; finished() already marked an empty file NO OUTPUT in the
  # runner's own subshell. Writing here again would land on a newer run that
  # took the prefix the moment the last marker went.
  if [ -s "$f" ] && [ ! -e "${f}.dead" ]; then alive=$((alive+1)); fi
  wrote="$wrote${wrote:+ }$f"
done
rm -f "${PREFIX}.kilo-training"
echo "wrote: $wrote"

# The journal: one permanent record per run under $MULTI_HOME/journal,
# written while every answer and sidecar is still on disk. Best-effort by
# contract — a broken journal must never fail a review that just succeeded.
case "${MULTI_JOURNAL:-$MULTI_JOURNAL_CFG}" in
  0|false|no|off) ;;
  *) if [ "$run_id_ok" -eq 1 ] && { [ -n "$jpy" ] || jpy="$(multi_python 2>/dev/null)"; }; then
       "$jpy" "$SELF_DIR/journal.py" "$(dirname "$PREFIX")" --prefix "$(basename "$PREFIX")" --lock-owner "$$" \
         || echo "journal: collect failed (the run itself is unaffected)" >&2
     else
       echo "journal: collect skipped (run metadata unavailable)" >&2
     fi ;;
esac
[ "$alive" -gt 0 ]
