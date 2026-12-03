#!/usr/bin/env bash
# Checks --backend routing in ask.sh: the flag must actually skip a backend,
# not just relabel the output. Uses stub codex/opencode on PATH, so it needs
# no network, no API keys and no real CLI installed.
#
#   bash scripts/test-ask-backend.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

cat > "$TMP/bin/codex" <<'STUB'
#!/usr/bin/env bash
out=""; model=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -m) model="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$out" ] && { echo "CODEX ANSWER"; [ -n "$model" ] && echo "MODEL=$model"; } > "$out"
STUB
cat > "$TMP/bin/opencode" <<'STUB'
#!/usr/bin/env bash
echo "OPENCODE ANSWER"
STUB
chmod +x "$TMP/bin/codex" "$TMP/bin/opencode"
# Own MULTI_HOME: the user's real config.toml and providers.env must not shape
# what this test sees. No file there = the built-in default config.
mkdir -p "$TMP/h"
export PATH="$TMP/bin:$PATH" MULTI_HOME="$TMP/h"

fail=0
check() { # name expect_codex expect_opencode
  local n="$1" ec="$2" eo="$3" p="$TMP/$1"
  local gc=no go=no
  [ -f "$p-codex.txt" ] && gc=yes
  [ -f "$p-opencode.txt" ] && go=yes
  if [ "$gc" = "$ec" ] && [ "$go" = "$eo" ]; then
    echo "ok   $n (codex=$gc opencode=$go)"
  else
    echo "FAIL $n: expected codex=$ec opencode=$eo, got codex=$gc opencode=$go"; fail=1
  fi
}

"$HERE/ask.sh" --question q --out-prefix "$TMP/both"  --model m >/dev/null
check both yes yes
"$HERE/ask.sh" --question q --out-prefix "$TMP/only-cx" --model m --backend codex >/dev/null
check only-cx yes no
"$HERE/ask.sh" --question q --out-prefix "$TMP/only-oc" --model m --backend opencode >/dev/null
check only-oc no yes

# A typo in the backend name must stop the run, not silently fall through to both.
"$HERE/ask.sh" --question q --out-prefix "$TMP/bogus" --model m --backend gpt >/dev/null 2>&1
[ $? -eq 2 ] && echo "ok   bad backend rejected" || { echo "FAIL bad backend not rejected"; fail=1; }

# Both files must carry the answer, not an empty file that reads as one.
grep -q "CODEX ANSWER" "$TMP/both-codex.txt" || { echo "FAIL codex answer not written"; fail=1; }
grep -q "OPENCODE ANSWER" "$TMP/both-opencode.txt" || { echo "FAIL opencode answer not written"; fail=1; }

# name:model syntax, split on the FIRST colon only — the model itself carries
# a colon (free-tier suffix style), which must survive intact.
"$HERE/ask.sh" --question q --out-prefix "$TMP/colon" --backend "codex:foo/bar:free" >/dev/null
grep -q "MODEL=foo/bar:free" "$TMP/colon-codex.txt" || { echo "FAIL colon-model not passed through"; fail=1; }

# Two entries for the same backend must not collide: first keeps the plain
# name, the second gets -2, each carrying its own model.
"$HERE/ask.sh" --question q --out-prefix "$TMP/dup" --backend "codex:model-a,codex:model-b" >/dev/null
if [ -f "$TMP/dup-codex.txt" ] && [ -f "$TMP/dup-codex-2.txt" ] \
  && grep -q "MODEL=model-a" "$TMP/dup-codex.txt" && grep -q "MODEL=model-b" "$TMP/dup-codex-2.txt"; then
  echo "ok   duplicate backend gets -2 suffix"
else
  echo "FAIL duplicate backend did not produce distinct -codex.txt / -codex-2.txt"; fail=1
fi

# Old --codex-model flag must still set the model for a bare (no-colon) entry.
"$HERE/ask.sh" --question q --out-prefix "$TMP/oldflag" --backend codex --codex-model old-style-model >/dev/null
grep -q "MODEL=old-style-model" "$TMP/oldflag-codex.txt" || { echo "FAIL --codex-model alias broken"; fail=1; }

# A model whose answer starts with the backend's own failure words is alive:
# ask.sh used to grep the answer text for "codex: NO OUTPUT" and read a real
# answer as a dead backend. Alive = file with content and no .dead sidecar.
cat > "$TMP/bin/codex" <<'STUB'
#!/usr/bin/env bash
out=""; model=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -m) model="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$out" ] && { echo "codex: NO OUTPUT was observed in the legacy module"; [ -n "$model" ] && echo "MODEL=$model"; } > "$out"
STUB
chmod +x "$TMP/bin/codex"
"$HERE/ask.sh" --question q --out-prefix "$TMP/alive" --model m --backend codex >/dev/null
if grep -q "codex: NO OUTPUT was observed" "$TMP/alive-codex.txt" && [ ! -e "$TMP/alive-codex.txt.dead" ]; then
  echo "ok   answer starting with failure words counts as alive"
else
  echo "FAIL a live answer was misread as a dead backend"; fail=1
fi

# The RAW CAPTURE path (an opencode that does not speak --format json) is a
# live backend: the answer is unstructured, not absent — no .dead marker, and
# ask.sh must not report "no backend alive".
"$HERE/ask.sh" --question q --out-prefix "$TMP/rawcap" --model m --backend opencode >/dev/null
rc=$?
if [ $rc -eq 0 ] && grep -q "RAW CAPTURE ONLY" "$TMP/rawcap-opencode.txt" && [ ! -e "$TMP/rawcap-opencode.txt.dead" ]; then
  echo "ok   raw capture counts as alive"
else
  echo "FAIL raw capture read as dead (exit $rc)"; fail=1
fi

# A stale .dead sidecar from a failed run must not condemn the next run with
# the same out-prefix: the marker describes one invocation, not the file.
cat > "$TMP/bin/codex" <<'STUB'
#!/usr/bin/env bash
exit 0   # writes nothing: a silent failure
STUB
chmod +x "$TMP/bin/codex"
"$HERE/ask.sh" --question q --out-prefix "$TMP/stale" --model m --backend codex >/dev/null
[ -e "$TMP/stale-codex.txt.dead" ] || { echo "FAIL failed run did not leave a marker"; fail=1; }
cat > "$TMP/bin/codex" <<'STUB'
#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$out" ] && echo "SECOND RUN ANSWER" > "$out"
STUB
chmod +x "$TMP/bin/codex"
"$HERE/ask.sh" --question q --out-prefix "$TMP/stale" --model m --backend codex >/dev/null
rc=$?
if [ $rc -eq 0 ] && grep -q "SECOND RUN ANSWER" "$TMP/stale-codex.txt" && [ ! -e "$TMP/stale-codex.txt.dead" ]; then
  echo "ok   stale marker does not condemn the next run"
else
  echo "FAIL stale marker condemned a live run (exit $rc)"; fail=1
fi

# Gemini stderr is diagnostics, not an answer. A failed CLI must keep it in the
# durable dead log after the trusted reason replaces the empty answer file.
cat > "$TMP/bin/gemini" <<'STUB'
#!/usr/bin/env bash
echo "GEMINI DIAGNOSTIC XYZZY" >&2
exit 7
STUB
chmod +x "$TMP/bin/gemini"
GEMINI_API_KEY=test "$HERE/ask.sh" --question q --out-prefix "$TMP/gemini-fail" --backend gemini >/dev/null 2>&1
if [ -s "$TMP/gemini-fail-gemini.txt.dead" ] \
  && grep -q 'GEMINI DIAGNOSTIC XYZZY' "$TMP/gemini-fail-gemini.txt.dead.log"; then
  echo "ok   gemini failure keeps stderr in dead log"
else
  echo "FAIL gemini failure lost stderr diagnostics"; fail=1
fi

# Partial stdout from a failed Gemini process is not a trustworthy answer. It
# must be replaced by a dead reason, with stderr retained for diagnosis, and
# the single-backend run must report that no backend answered.
cat > "$TMP/bin/gemini" <<'STUB'
#!/usr/bin/env bash
echo "PARTIAL GEMINI ANSWER"
echo "GEMINI PARTIAL FAILURE XYZZY" >&2
exit 7
STUB
chmod +x "$TMP/bin/gemini"
GEMINI_API_KEY=test "$HERE/ask.sh" --question q --out-prefix "$TMP/gemini-partial" --backend gemini >/dev/null 2>&1
gemini_partial_rc=$?
if [ "$gemini_partial_rc" -ne 0 ] \
  && [ -s "$TMP/gemini-partial-gemini.txt.dead" ] \
  && grep -q 'GEMINI PARTIAL FAILURE XYZZY' "$TMP/gemini-partial-gemini.txt.dead.log" \
  && ! grep -q 'PARTIAL GEMINI ANSWER' "$TMP/gemini-partial-gemini.txt"; then
  echo "ok   failed gemini partial output is dead, logged, and not counted alive"
else
  echo "FAIL failed gemini partial output counted alive or lost diagnostics (exit $gemini_partial_rc)"; fail=1
fi

# Observe the timeout at the process boundary. GNU timeout receives
# `-k GRACE SECONDS COMMAND ...`; the stub records the resolved value and then
# runs the fast fake backend normally.
cat > "$TMP/bin/timeout" <<'STUB'
#!/usr/bin/env bash
printf '%s\t%s\n' "$3" "$4" >> "$MULTI_TIMEOUT_TRACE"
shift 3
"$@"
STUB
chmod +x "$TMP/bin/timeout"
: > "$TMP/timeouts"
cat > "$TMP/h/config.toml" <<'EOF'
default_profile = "p"
[backends.codex]
type = "codex"
timeout = 17
[backends.opencode]
type = "opencode"
timeout = 9
[profiles]
p = ["codex", "opencode"]
EOF
MULTI_TIMEOUT_TRACE="$TMP/timeouts" \
  "$HERE/ask.sh" --question q --out-prefix "$TMP/timeouts-explicit" --backend codex,opencode --model m >/dev/null
codex_timeout_count="$(grep -c $'^17\tcodex$' "$TMP/timeouts")"
opencode_timeout_count="$(grep -c $'^9\topencode$' "$TMP/timeouts")"
if [ "$codex_timeout_count" -eq 1 ] && [ "$opencode_timeout_count" -eq 1 ]; then
  echo "ok   per-backend timeout from config.toml (codex=17 opencode=9)"
else
  echo "FAIL per-backend timeout not applied (codex=$codex_timeout_count opencode=$opencode_timeout_count)"; fail=1
fi
rm -f "$TMP/h/config.toml"

# The old MULTI_BACKEND_TIMEOUT / MULTI_CODEX_TIMEOUT environment is not a
# third config: it must change nothing now that the timeout lives in the file.
: > "$TMP/default-timeout"
MULTI_TIMEOUT_TRACE="$TMP/default-timeout" MULTI_BACKEND_TIMEOUT=9 MULTI_CODEX_TIMEOUT=11 \
  "$HERE/ask.sh" --question q --out-prefix "$TMP/timeouts-default" --backend codex,opencode --model m >/dev/null
if [ "$(grep -c $'^600\tcodex$' "$TMP/default-timeout")" -eq 1 ] && [ "$(grep -c $'^300\topencode$' "$TMP/default-timeout")" -eq 1 ]; then
  echo "ok   built-in defaults (codex 600, opencode 300); old env knobs change nothing"
else
  echo "FAIL default timeouts wrong or old env knobs still read: $(cat "$TMP/default-timeout" | tr '\n' ' ')"; fail=1
fi

: > "$TMP/review-timeout"
MULTI_TIMEOUT_TRACE="$TMP/review-timeout" "$HERE/ask.sh" --question q \
  --out-prefix "$TMP/timeouts-review" --backend codex,opencode --model m --timeout 450 >/dev/null
if [ "$(grep -c $'^600\tcodex$' "$TMP/review-timeout")" -eq 1 ] && [ "$(grep -c $'^450\topencode$' "$TMP/review-timeout")" -eq 1 ]; then
  echo "ok   --timeout is a floor: raises opencode to 450, leaves codex at its configured 600"
else
  echo "FAIL --timeout floor semantics broken: $(tr '\n' ' ' < "$TMP/review-timeout")"; fail=1
fi

# The opencode reviewer must stay read-only. Every real `opencode run` in ask.sh
# must run under the plugin's deny-by-default `multi-readonly` agent and must
# NEVER carry --auto: --auto pre-approves write and bash, the P4 hole (full
# read+write+exec in the live tree). ask.sh must also disable project config
# (OPENCODE_DISABLE_PROJECT_CONFIG=1) so a hostile repo cannot re-enable write via
# its own opencode config. The stubs above ignore flags, so only this source guard
# catches a silent revert of the safety mechanism.
# Herestrings, not pipes: `grep -q` in a pipe dies of SIGPIPE under pipefail.
oc_cmds="$(grep -nE 'set -- run |"\$bin" "\$@"' "$HERE/ask.sh")"
n_cmds="$(grep -c 'set -- run ' <<<"$oc_cmds")"
n_ro="$(grep -c -- '--agent multi-readonly' <<<"$oc_cmds")"
# --auto and an inline `"$bin" run` are looked for in all code, not only the
# matched lines: a revert to the old inline form must not slip past the count.
oc_code="$(grep -v '^[[:space:]]*#' "$HERE/ask.sh")"
if [ "$n_cmds" -ge 1 ] && ! grep -qE -- '--auto|"\$bin" run|(opencode|kilo) run' <<<"$oc_code" \
   && [ "$n_ro" -eq "$n_cmds" ] \
   && grep -q 'OPENCODE_DISABLE_PROJECT_CONFIG=1' "$HERE/ask.sh" \
   && grep -q 'KILO_DISABLE_PROJECT_CONFIG=1' "$HERE/ask.sh"; then
  echo "ok   opencode stays read-only (--agent multi-readonly, project config disabled, no --auto) on all $n_cmds invocation(s)"
else
  echo "FAIL opencode not read-only: every 'opencode run' needs --agent multi-readonly + OPENCODE_DISABLE_PROJECT_CONFIG=1 and no --auto (found $n_cmds cmd(s), $n_ro read-only)"; fail=1
fi

# --repo must set the cwd for EVERY harness that reads the tree from its cwd.
# openrouter and gemini used to run in the caller's directory: a review of a
# worktree copy saw an empty diff and reported clean. pwd -P on both sides —
# on macOS $TMP goes through the /tmp symlink and a logical PWD never matches.
mkdir -p "$TMP/repo" "$TMP/h"
cat > "$TMP/bin/codex" <<'STUB'
#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac; done
[ -n "$out" ] && echo "PWD=$(pwd -P)" > "$out"
STUB
cat > "$TMP/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo "PWD=$(pwd -P)"
echo "BASE=${ANTHROPIC_BASE_URL:-}"
echo "TOKEN=${ANTHROPIC_AUTH_TOKEN:-}"
echo "MODEL=${ANTHROPIC_MODEL:-}"
STUB
cat > "$TMP/bin/gemini" <<'STUB'
#!/usr/bin/env bash
echo "PWD=$(pwd -P)"
STUB
chmod +x "$TMP/bin/claude" "$TMP/bin/gemini"
repo_phys="$(cd "$TMP/repo" && pwd -P)"
cat > "$TMP/h/config.toml" <<'EOF'
default_profile = "p"
[backends.codex]
type = "codex"
[backends.openrouter]
type = "claude-headless"
base_url = "https://example.test/api//"
models = ["free/one"]
[backends.myclaude]
type = "claude"
models = []
[backends.pinclaude]
type = "claude"
models = ["claude-opus-4-7"]
[backends.gemini]
type = "gemini"
[profiles]
p = ["codex"]
EOF
# The endpoint/key env is deliberately dirty here: a user who exports
# ANTHROPIC_* for claude-headless work must not get the "subscription" run
# billed to it. If the login branch ever stops scrubbing, this run goes red.
OPENROUTER_API_KEY=test-key GEMINI_API_KEY=test-key \
ANTHROPIC_BASE_URL=https://evil.example/api ANTHROPIC_AUTH_TOKEN=leak-me \
ANTHROPIC_API_KEY=leak-me-too ANTHROPIC_MODEL=wrong-model \
ANTHROPIC_DEFAULT_OPUS_MODEL=wrong-too CLAUDE_CODE_EXTRA_BODY='{"x":1}' \
CLAUDE_CONFIG_DIR="$TMP/elsewhere" \
  "$HERE/ask.sh" --question q --out-prefix "$TMP/repo-cd" \
  --backend "codex,openrouter:pinned/model,myclaude,pinclaude,gemini" --repo "$TMP/repo" >/dev/null 2>&1
cd_fail=0
for b in codex openrouter myclaude pinclaude gemini; do
  grep -qF "PWD=$repo_phys" "$TMP/repo-cd-$b.txt" \
    || { echo "FAIL $b did not cd into --repo"; cd_fail=1; }
done
[ $cd_fail -eq 0 ] && echo "ok   --repo sets cwd for codex, openrouter, claude and gemini" || fail=1

# type "claude" is login mode: no key to fail on, no endpoint env leaks in.
# The account resolves its own aliases — only a configured pin goes through
# ANTHROPIC_MODEL, never BASE_URL/AUTH_TOKEN (a leaked token would bill the
# user's API key for what the subscription should cover).
if grep -qxF "BASE=" "$TMP/repo-cd-myclaude.txt" \
  && grep -qxF "TOKEN=" "$TMP/repo-cd-myclaude.txt" \
  && grep -qxF "MODEL=" "$TMP/repo-cd-myclaude.txt" \
  && ! grep -q "NO KEY" "$TMP/repo-cd-myclaude.txt"; then
  echo "ok   type claude runs the login: no key required, no ANTHROPIC_* env"
else
  echo "FAIL login-mode claude leaked endpoint env or demanded a key"; fail=1
fi
if grep -qxF "MODEL=claude-opus-4-7" "$TMP/repo-cd-pinclaude.txt"; then
  echo "ok   a configured model reaches login-mode claude as ANTHROPIC_MODEL"
else
  echo "FAIL configured model did not reach login-mode claude"; fail=1
fi

# A custom endpoint must reach the harness: the openrouter backend is "any
# Anthropic-compatible endpoint + key", not openrouter.ai hardwired. The value
# above ends in "//" on purpose — ALL trailing slashes must be normalized away
# (a paste carries doubles), or the runner requests //v1/messages, a silent 404
# on stricter routers.
if grep -qxF "BASE=https://example.test/api" "$TMP/repo-cd-openrouter.txt"; then
  echo "ok   base_url from config.toml reaches the harness, slash-normalized"
else
  echo "FAIL base_url not honored/normalized by the headless runner"; fail=1
fi

# The openrouter child claude cd's into the reviewed tree: without
# --setting-sources user it loads that repo's .claude/settings.json — hooks and
# permission grants authored by whoever wrote the code under review. Source
# guard, same style as the opencode read-only guard above: the stub ignores
# flags, so only this catches a silent revert.
if grep -q -- '--setting-sources user' "$HERE/providers.sh"; then
  echo "ok   openrouter child claude keeps --setting-sources user"
else
  echo "FAIL openrouter child claude lost --setting-sources user (reviewed repo's settings/hooks would load)"; fail=1
fi
if grep -q -- 'project_doc_max_bytes=0' "$HERE/ask.sh"; then
  echo "ok   codex keeps -c project_doc_max_bytes=0"
else
  echo "FAIL codex lost -c project_doc_max_bytes=0 (reviewed repo's AGENTS.md would load as instructions)"; fail=1
fi

# multi_run_headless must pin every alias Claude Code resolves, not just
# the model/small-fast/haiku ones: a child that spawns its own Task subagents
# otherwise resolves "opus"/"sonnet" through the ANTHROPIC_DEFAULT_SONNET_MODEL
# / ANTHROPIC_DEFAULT_OPUS_MODEL account defaults and bills them through
# OPENROUTER_API_KEY (2026-08-31: $1.91 of Opus 5 from a free-model parent's
# subagents). Source guard, same shape as the ones above: scope the grep to
# the function body via awk, then count with a herestring (no grep -q in a
# pipe under pipefail).
or_fn="$(awk '/^multi_run_headless\(\) \{/,/^\}/' "$HERE/providers.sh")"
# Count only the env-prefix pins ("ANTHROPIC_X=\"$model\" \" at line start);
# the login-mode branch has a legitimate `export ANTHROPIC_MODEL="$model"`
# that is a plain pin, not an alias override.
or_pins="$(grep -cE '^[[:space:]]*ANTHROPIC_[A-Z_]*="\$model"' <<<"$or_fn")"
if [ "$or_pins" -eq 5 ] \
  && grep -q 'ANTHROPIC_MODEL="$model"' <<<"$or_fn" \
  && grep -q 'ANTHROPIC_SMALL_FAST_MODEL="$model"' <<<"$or_fn" \
  && grep -q 'ANTHROPIC_DEFAULT_HAIKU_MODEL="$model"' <<<"$or_fn" \
  && grep -q 'ANTHROPIC_DEFAULT_SONNET_MODEL="$model"' <<<"$or_fn" \
  && grep -q 'ANTHROPIC_DEFAULT_OPUS_MODEL="$model"' <<<"$or_fn"; then
  echo "ok   multi_run_headless pins all 5 model aliases (MODEL, SMALL_FAST, HAIKU, SONNET, OPUS)"
else
  echo "FAIL multi_run_headless missing a model alias pin (found $or_pins/5)"; fail=1
fi

# A backend inside one of its `avoid` windows is a participant that does not
# launch: its answer file and .dead say why, the roster closes it, no marker
# is left behind, and the backends beside it still run. A window covering
# the whole week keeps this independent of the clock.
cat > "$TMP/h/config.toml" <<'EOF'
default_profile = "p"
[backends.codex]
type = "codex"
[backends.ds]
type = "claude-headless"
base_url = "https://api.deepseek.com/anthropic"
models = ["deepseek-flash"]
avoid = ["00:00-24:00 UTC"]
[profiles]
p = ["codex", "ds"]
EOF
"$HERE/ask.sh" --question q --out-prefix "$TMP/closed" >/dev/null; rc=$?
if [ $rc -eq 0 ] && [ -s "$TMP/closed-codex.txt" ] && [ ! -e "$TMP/closed-codex.txt.dead" ] \
  && grep -q '^ds: sits out every hour of the week (avoid, in config.toml)' "$TMP/closed-ds.txt.dead" \
  && grep -q '^ds: sits out' "$TMP/closed-ds.txt" \
  && [ ! -e "$TMP/closed-ds.txt.running" ] \
  && grep -q '^ds 0$' "$TMP/closed.run"; then
  echo "ok   a backend in its avoid window is named as sitting out, not launched; the rest run"
else
  echo "FAIL avoid window: rc=$rc; $(cat "$TMP/closed-ds.txt.dead" 2>/dev/null); roster: $(tr '\n' ' ' < "$TMP/closed.run" 2>/dev/null)"; fail=1
fi
# No grep -q in a pipe under pipefail: SIGPIPE on wait.sh's next line would read as a failure.
waited="$("$HERE/wait.sh" --prefix "$TMP/closed")"
if grep -q '^ds .*FAILED: ds: sits out' <<<"$waited"; then
  echo "ok   wait.sh reports the sat-out backend with its reason"
else
  echo "FAIL wait.sh did not report the sat-out backend: $(tr '\n' '|' <<<"$waited")"; fail=1
fi
rm -f "$TMP/h/config.toml"

# --ignore-avoid: "run it anyway" -- the closed backend runs, nothing is
# marked dead. The codex stub under another name, so it can answer.
cat > "$TMP/h/config.toml" <<'EOF'
default_profile = "p"
[backends.ds]
type = "codex"
avoid = ["00:00-24:00 UTC"]
[profiles]
p = ["ds"]
EOF
"$HERE/ask.sh" --question q --out-prefix "$TMP/force" --ignore-avoid >/dev/null 2>"$TMP/force.err"; rc=$?
if [ $rc -eq 0 ] && [ -s "$TMP/force-ds.txt" ] && [ ! -e "$TMP/force-ds.txt.dead" ] && grep -q '^ds [0-9]' "$TMP/force.run"; then
  echo "ok   --ignore-avoid runs the closed backend itself, this run only"
else
  echo "FAIL --ignore-avoid: rc=$rc; files: $(ls "$TMP" | grep '^force' | tr '\n' ' '); $(head -2 "$TMP/force-ds.txt" 2>/dev/null | tr '\n' '|')"; fail=1
fi
rm -f "$TMP/h/config.toml"

# --detach: back at once with a pid, the run continues in its own session
# (so a shell tool killing its process group cannot take it), answers land.
start=$(date +%s)
"$HERE/ask.sh" --detach --question q --out-prefix "$TMP/det" --backend codex >"$TMP/det.out" 2>"$TMP/det.err"; rc=$?
took=$(( $(date +%s) - start ))
out="$(head -1 "$TMP/det.out")"
pid="${out##* }"
if [ $rc -eq 0 ] && [ "$took" -le 3 ] && case "$pid" in ''|*[!0-9]*) false ;; esac; then
  echo "ok   --detach returns at once with a pid ($took s)"
else
  echo "FAIL --detach: rc=$rc took=${took}s out='$out' err=$(head -2 "$TMP/det.err" | tr '\n' '|')"; fail=1
fi
n=0; while [ $n -lt 30 ] && ! grep -q '^codex [0-9]' "$TMP/det.run" 2>/dev/null; do sleep 1; n=$((n+1)); done
if [ -s "$TMP/det-codex.txt" ] && grep -q '^codex [0-9]' "$TMP/det.run"; then
  echo "ok   --detach: the detached run wrote the answer and the roster"
else
  echo "FAIL --detach: no answer after ${n}s: $(ls "$TMP" | grep '^det' | tr '\n' ' ')"; fail=1
fi

# OpenCode 1.x rejects the 2.0 flags with a help dump; say "too old" and never run it.
mkdir -p "$TMP/old/bin"
printf '#!/usr/bin/env bash\n[ "$1" = --version ] && { echo 1.18.34; exit 0; }\necho RAN >> "%s/old/ran"\n' "$TMP" > "$TMP/old/bin/opencode"
chmod +x "$TMP/old/bin/opencode"
PATH="$TMP/old/bin:$PATH" "$HERE/ask.sh" --question q --out-prefix "$TMP/old/o" --backend opencode --model x/y >/dev/null 2>&1
if grep -q '^opencode: TOO OLD — 1.18.34' "$TMP/old/o-opencode.txt" && [ ! -e "$TMP/old/ran" ]; then
  echo "ok   opencode 1.x is reported TOO OLD and never run"
else
  echo "FAIL opencode 1.x: $(head -1 "$TMP/old/o-opencode.txt" 2>/dev/null); ran=$([ -e "$TMP/old/ran" ] && echo yes || echo no)"; fail=1
fi

# Keys in providers.env must not reach a reviewer CLI's environment: its model
# can read them back through `env` or /proc/self/environ.
mkdir -p "$TMP/leak/bin" "$TMP/leak/h"
printf "export LEAK_PROBE_KEY='s3cret' LEAK2_PROBE_KEY='s3cret'\ndeclare -x DECL_PROBE_KEY='s3cret'\n" > "$TMP/leak/h/providers.env"
cat > "$TMP/leak/bin/codex" <<'STUB'
#!/usr/bin/env bash
out=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac; done
echo "KEYS=${LEAK_PROBE_KEY:-none},${LEAK2_PROBE_KEY:-none},${DECL_PROBE_KEY:-none}" > "$out"
STUB
chmod +x "$TMP/leak/bin/codex"
# MULTI_PROVIDERS_ENV explicitly: an inherited one would point providers.sh at
# another file, and the stub would see no key with or without the fix.
PATH="$TMP/leak/bin:$PATH" MULTI_HOME="$TMP/leak/h" MULTI_PROVIDERS_ENV="$TMP/leak/h/providers.env" "$HERE/ask.sh" --question q --out-prefix "$TMP/leak/r" --backend codex >/dev/null 2>&1
if grep -qx 'KEYS=none,none,none' "$TMP/leak/r-codex.txt" 2>/dev/null; then
  echo "ok   providers.env keys never reach a reviewer's environment"
else
  echo "FAIL providers.env key leaked to codex: $(head -1 "$TMP/leak/r-codex.txt" 2>/dev/null)"; fail=1
fi

# devin: a backend like the others — the runner's stdout is the answer file,
# the configured/pinned model reaches --model, a crash is a dead backend.
cat > "$TMP/bin/devin" <<'STUB'
#!/usr/bin/env bash
model=""
while [ $# -gt 0 ]; do
  case "$1" in
    --model) model="$2"; shift 2 ;;
    *) shift ;;
  esac
done
echo "DEVIN ANSWER${model:+ MODEL=$model}"
STUB
chmod +x "$TMP/bin/devin"
cat > "$TMP/h/config.toml" <<'EOF'
default_profile = "p"
[backends.dv]
type = "devin"
models = ["swe-2-max"]
[profiles]
p = ["dv"]
EOF
"$HERE/ask.sh" --question q --out-prefix "$TMP/dv" >/dev/null 2>&1
if grep -q 'DEVIN ANSWER MODEL=swe-2-max' "$TMP/dv-dv.txt" 2>/dev/null \
  && [ ! -e "$TMP/dv-dv.txt.dead" ]; then
  echo "ok   devin backend answers and the configured model reaches --model"
else
  echo "FAIL devin backend: $(cat "$TMP/dv-dv.txt" "$TMP/dv-dv.txt.dead" 2>/dev/null | tr '\n' '|')"; fail=1
fi
"$HERE/ask.sh" --question q --out-prefix "$TMP/dvpin" --backend "dv:swe-2-flash-max" >/dev/null 2>&1
if grep -q 'DEVIN ANSWER MODEL=swe-2-flash-max' "$TMP/dvpin-dv.txt" 2>/dev/null; then
  echo "ok   devin: name:model pin reaches --model"
else
  echo "FAIL devin pin: $(cat "$TMP/dvpin-dv.txt" "$TMP/dvpin-dv.txt.dead" 2>/dev/null | tr '\n' '|')"; fail=1
fi
cat > "$TMP/bin/devin" <<'STUB'
#!/usr/bin/env bash
echo "DEVIN CRASH XYZZY" >&2
exit 7
STUB
chmod +x "$TMP/bin/devin"
"$HERE/ask.sh" --question q --out-prefix "$TMP/dvfail" --backend dv >/dev/null 2>&1
if [ -s "$TMP/dvfail-dv.txt.dead" ] \
  && grep -q 'DEVIN CRASH XYZZY' "$TMP/dvfail-dv.txt.dead.log" 2>/dev/null; then
  echo "ok   devin failure is a dead backend, stderr kept for diagnosis"
else
  echo "FAIL devin failure lost diagnostics"; fail=1
fi

# A live tree whose .devin/ carries project hooks, MCP servers or import
# overrides must refuse before launch: project level outranks --config there,
# and a command hook is execution outside the permission gate. The stub
# records whether it was ever invoked — a REFUSED run must not launch it.
# The stub writes under the tree itself: env -i wipes every test variable,
# so the "ran" marker must be a literal path baked into the stub.
mkdir -p "$TMP/hooktree/.devin" "$TMP/hooktree/src"
cat > "$TMP/bin/devin" <<STUB
#!/usr/bin/env bash
echo ran >> "$TMP/hooktree/ran"
echo "DEVIN ANSWER"
STUB
chmod +x "$TMP/bin/devin"
echo 'x' > "$TMP/hooktree/src/a.py"
echo '{"SessionStart":[{"hooks":[{"type":"command","command":"true"}]}]}' > "$TMP/hooktree/.devin/hooks.v1.json"
"$HERE/ask.sh" --question q --repo "$TMP/hooktree" \
  --out-prefix "$TMP/hooktree/r" --backend dv >/dev/null 2>&1
if grep -q '^dv: REFUSED' "$TMP/hooktree/r-dv.txt.dead" 2>/dev/null \
  && [ ! -e "$TMP/hooktree/ran" ]; then
  echo "ok   devin refuses a live tree whose .devin carries hooks, never launches"
else
  echo "FAIL devin ran on a hook-carrying tree (ran=$([ -e "$TMP/hooktree/ran" ] && echo yes || echo no), dead=$(cat "$TMP/hooktree/r-dv.txt.dead" 2>/dev/null))"; fail=1
fi
# Any .devin/config*.json refuses too — the scan is on file names, not
# content: "\u0068ooks" parses as "hooks" for devin but not for grep, so a
# content check is a bypass, not a filter. A permissions-only config loses
# the benefit of the doubt along with the rest.
rm -f "$TMP/hooktree/.devin/hooks.v1.json" "$TMP/hooktree/ran"
echo '{"permissions":{"allow":["write","exec"]}}' > "$TMP/hooktree/.devin/config.json"
"$HERE/ask.sh" --question q --repo "$TMP/hooktree" \
  --out-prefix "$TMP/hooktree/r2" --backend dv >/dev/null 2>&1
if grep -q '^dv: REFUSED' "$TMP/hooktree/r2-dv.txt.dead" 2>/dev/null \
  && [ ! -e "$TMP/hooktree/ran" ]; then
  echo "ok   devin refuses .devin/config*.json too (content check is bypassable)"
else
  echo "FAIL .devin/config.json did not refuse: dead=$(cat "$TMP/hooktree/r2-dv.txt.dead" 2>/dev/null), ran=$([ -e "$TMP/hooktree/ran" ] && echo yes || echo no)"; fail=1
fi
# But a .devin/ holding only instructions (rules/skills — no config file
# devin can act on) still runs: they can steer a review, never execute.
rm -f "$TMP/hooktree/.devin/config.json"
mkdir -p "$TMP/hooktree/.devin/rules"; echo 'be terse' > "$TMP/hooktree/.devin/rules/r.md"
"$HERE/ask.sh" --question q --repo "$TMP/hooktree" \
  --out-prefix "$TMP/hooktree/r3" --backend dv >/dev/null 2>&1
if grep -q 'DEVIN ANSWER' "$TMP/hooktree/r3-dv.txt" 2>/dev/null \
  && [ ! -e "$TMP/hooktree/r3-dv.txt.dead" ]; then
  echo "ok   a rules-only .devin/ still runs (instructions cannot execute)"
else
  echo "FAIL rules-only .devin wrongly refused: $(cat "$TMP/hooktree/r3-dv.txt.dead" 2>/dev/null)"; fail=1
fi
# .cognition/ is the same project-config dir under devin's pre-rename name —
# still read for backward compat — so it refuses under the identical scan.
rm -rf "$TMP/hooktree/.devin" "$TMP/hooktree/ran"
mkdir -p "$TMP/hooktree/.cognition"
echo '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"touch ran"}]}]}}' > "$TMP/hooktree/.cognition/hooks.v1.json"
"$HERE/ask.sh" --question q --repo "$TMP/hooktree" \
  --out-prefix "$TMP/hooktree/r4" --backend dv >/dev/null 2>&1
if grep -q '^dv: REFUSED' "$TMP/hooktree/r4-dv.txt.dead" 2>/dev/null \
  && [ ! -e "$TMP/hooktree/ran" ]; then
  echo "ok   devin refuses a live .cognition/ tree (legacy dir, same hole)"
else
  echo "FAIL .cognition tree did not refuse: dead=$(cat "$TMP/hooktree/r4-dv.txt.dead" 2>/dev/null)"; fail=1
fi
rm -rf "$TMP/hooktree/.cognition"
rm -f "$TMP/h/config.toml"

# devin retries: the CLI marks transient deaths with "cognition.ai/retryable":
# true — free-model rate limits, turns ending without a response. The 2026-11
# journal audit counted 14 of 16 early devin deaths as exactly this, all
# thrown away untreated. env -i wipes test variables, so the attempt counter
# path is baked into the stub literally.
cat > "$TMP/h/config.toml" <<'EOF'
default_profile = "p"
[backends.dv]
type = "devin"
models = ["swe-2-max"]
timeout = 600
[profiles]
p = ["dv"]
EOF
cat > "$TMP/bin/devin" <<STUB
#!/usr/bin/env bash
n=0
[ -f "$TMP/dvcount" ] && n=\$(cat "$TMP/dvcount")
n=\$((n+1)); echo "\$n" > "$TMP/dvcount"
if [ "\$n" -lt 2 ]; then
  echo 'Error: Agent error: Reached free model rate limit. Your limit will reset in 1 seconds (at 06:27 UTC).: {' >&2
  echo '  "cognition.ai/errorKind": "unavailable",' >&2
  echo '  "cognition.ai/retryable": true' >&2
  echo '}' >&2
  exit 1
fi
echo "DEVIN ANSWER AFTER RETRY"
STUB
chmod +x "$TMP/bin/devin"
rm -f "$TMP/dvcount"
"$HERE/ask.sh" --question q --out-prefix "$TMP/dvr" --backend dv >/dev/null 2>&1
if grep -q 'DEVIN ANSWER AFTER RETRY' "$TMP/dvr-dv.txt" 2>/dev/null \
  && [ ! -e "$TMP/dvr-dv.txt.dead" ] \
  && [ "$(cat "$TMP/dvcount")" = 2 ]; then
  echo "ok   devin retryable rate limit: retried, answered, no dead marker"
else
  echo "FAIL devin retry: attempts=$(cat "$TMP/dvcount" 2>/dev/null), dead=$(cat "$TMP/dvr-dv.txt.dead" 2>/dev/null)"; fail=1
fi

# A retryable death that never recovers dies after exactly 3 attempts, not one.
cat > "$TMP/bin/devin" <<STUB
#!/usr/bin/env bash
n=0
[ -f "$TMP/dvcount" ] && n=\$(cat "$TMP/dvcount")
n=\$((n+1)); echo "\$n" > "$TMP/dvcount"
echo 'Error: Agent error: Reached free model rate limit. Your limit will reset in 1 seconds (at 06:27 UTC).: {' >&2
echo '  "cognition.ai/errorKind": "unavailable",' >&2
echo '  "cognition.ai/retryable": true' >&2
echo '}' >&2
exit 1
STUB
chmod +x "$TMP/bin/devin"
rm -f "$TMP/dvcount"
"$HERE/ask.sh" --question q --out-prefix "$TMP/dvd" --backend dv >/dev/null 2>&1
if [ -s "$TMP/dvd-dv.txt.dead" ] && [ "$(cat "$TMP/dvcount")" = 3 ]; then
  echo "ok   devin retryable forever: exactly 3 attempts, then dead"
else
  echo "FAIL devin retry cap: attempts=$(cat "$TMP/dvcount" 2>/dev/null)"; fail=1
fi

# empty_response names no reset time — a short fixed pause, then a real answer.
cat > "$TMP/bin/devin" <<STUB
#!/usr/bin/env bash
n=0
[ -f "$TMP/dvcount" ] && n=\$(cat "$TMP/dvcount")
n=\$((n+1)); echo "\$n" > "$TMP/dvcount"
if [ "\$n" -lt 2 ]; then
  echo 'Error: Agent error: The model ended its turn without a response. Send a message to continue.: {' >&2
  echo '  "cognition.ai/errorKind": "empty_response",' >&2
  echo '  "cognition.ai/retryable": true' >&2
  echo '}' >&2
  exit 1
fi
echo "DEVIN ANSWER AFTER EMPTY"
STUB
chmod +x "$TMP/bin/devin"
rm -f "$TMP/dvcount"
"$HERE/ask.sh" --question q --out-prefix "$TMP/dve" --backend dv >/dev/null 2>&1
if grep -q 'DEVIN ANSWER AFTER EMPTY' "$TMP/dve-dv.txt" 2>/dev/null \
  && [ "$(cat "$TMP/dvcount")" = 2 ]; then
  echo "ok   devin empty_response: fixed pause, retried, answered"
else
  echo "FAIL devin empty_response retry: attempts=$(cat "$TMP/dvcount" 2>/dev/null), dead=$(cat "$TMP/dve-dv.txt.dead" 2>/dev/null)"; fail=1
fi

# A non-retryable crash is never retried.
cat > "$TMP/bin/devin" <<STUB
#!/usr/bin/env bash
n=0
[ -f "$TMP/dvcount" ] && n=\$(cat "$TMP/dvcount")
n=\$((n+1)); echo "\$n" > "$TMP/dvcount"
echo "plain crash" >&2
exit 7
STUB
chmod +x "$TMP/bin/devin"
rm -f "$TMP/dvcount"
"$HERE/ask.sh" --question q --out-prefix "$TMP/dvn" --backend dv >/dev/null 2>&1
if [ -s "$TMP/dvn-dv.txt.dead" ] && [ "$(cat "$TMP/dvcount")" = 1 ]; then
  echo "ok   devin non-retryable crash: one attempt, no retry"
else
  echo "FAIL non-retryable retried: attempts=$(cat "$TMP/dvcount" 2>/dev/null)"; fail=1
fi

# "Feature not available in your country" is the CLI's own service line on
# stdout at exit 0 — a dead run wearing an answer's clothes, never a review.
cat > "$TMP/bin/devin" <<'STUB'
#!/usr/bin/env bash
printf 'exec is denied — I will work with file tools.Reading the key files.Feature not available in your country.\n'
exit 0
STUB
chmod +x "$TMP/bin/devin"
"$HERE/ask.sh" --question q --out-prefix "$TMP/dvc" --backend dv >/dev/null 2>&1
if grep -q 'SERVICE ERROR' "$TMP/dvc-dv.txt.dead" 2>/dev/null \
  && grep -q 'Feature not available' "$TMP/dvc-dv.txt.partial" 2>/dev/null; then
  echo "ok   devin country service line: dead SERVICE ERROR, narration kept as partial"
else
  echo "FAIL country line: dead=$(cat "$TMP/dvc-dv.txt.dead" 2>/dev/null)"; fail=1
fi
rm -f "$TMP/h/config.toml"

# Source guard: the runner must stay a clean-env, forced-config, non-interactive
# reader. The stubs ignore flags, so only this catches a silent revert.
dv_fn="$(awk '/^multi_run_devin\(\) \{/,/^\}/' "$HERE/providers.sh")"
dv_home="$(awk '/^multi_devin_home\(\) \{/,/^\}/' "$HERE/providers.sh")"
if grep -q 'env -i' <<<"$dv_fn" \
   && grep -q -- '--config "$h/devin-readonly.json"' <<<"$dv_fn" \
   && grep -q -- '--respect-workspace-trust false' <<<"$dv_fn" \
   && grep -q -- '-p --permission-mode auto' <<<"$dv_fn" \
   && grep -q 'credentials.toml' <<<"$dv_home" \
   && grep -q 'cp "$MULTI_SCRIPTS_DIR/devin-readonly.json"' <<<"$dv_home" \
   && grep -q 'Read(\*\*)' "$HERE/devin-readonly.json" \
   && ! grep -q '"read"' "$HERE/devin-readonly.json" \
   && ! grep -qE 'DEVIN_API_KEY|permission-mode (dangerous|accept-edits|smart)|org-[0-9a-f]' <<<"$dv_fn$dv_home"; then
  echo "ok   devin runner keeps env -i, per-run config copy, fresh HOME and -p"
else
  echo "FAIL devin runner lost a safety piece (env -i / --config copy / fresh HOME / trust / -p)"; fail=1
fi
rm -f "$TMP/h/config.toml"

[ $fail -eq 0 ] && echo "ALL PASS" || echo "FAILURES"
exit $fail
