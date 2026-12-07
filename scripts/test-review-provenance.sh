#!/usr/bin/env bash
# Snapshot -> ask -> journal -> re-collect, with a stub backend and no network.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export MULTI_HOME="$TMP/home" MULTI_JOURNAL=1 MULTI_JOURNAL_DIR="$TMP/journal"
REPO="$TMP/checkout"; RUN="$TMP/session--provenance"; PREFIX="$RUN/review"
mkdir -p "$REPO" "$RUN" "$MULTI_HOME" "$TMP/bin"
export PATH="$TMP/bin:$PATH"

git -C "$REPO" init -q
git -C "$REPO" config user.name test
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config commit.gpgsign false
git -C "$REPO" remote add origin git@github.com:example/reviewed.git
printf '{"repo":"not-trusted"}\n' > "$REPO/review.provenance.json"
printf 'top\nold\n\nend\n' > "$REPO/main.py"
git -C "$REPO" add .
git -C "$REPO" commit -qm base
BASE="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" branch upstream
printf 'upstream only\n' > "$REPO/upstream.py"
git -C "$REPO" add upstream.py
git -C "$REPO" commit -qm upstream
git -C "$REPO" branch -f upstream HEAD
git -C "$REPO" checkout -q --detach "$BASE"
printf 'top\nnew\n\nend\n' > "$REPO/main.py"
git -C "$REPO" commit -qam reviewed
HEAD_SHA="$(git -C "$REPO" rev-parse HEAD)"
snapshot() { "$HERE/snapshot.sh" --repo "$REPO" --dest "$RUN/snapshot" "$@"; }
FIRST="$(snapshot --diff upstream...HEAD)"
WHOLE="$(snapshot)"
[ -d "$WHOLE" ]
[ ! -e "$WHOLE/review.provenance.json" ]

# Deliberately hostile formatting settings: the pinned command wins, instead
# of changing the bytes of a clean committed patch rendered by a gate.
git -C "$REPO" config diff.noprefix true
git -C "$REPO" config diff.mnemonicPrefix true
git -C "$REPO" config diff.algorithm histogram
git -C "$REPO" config diff.context 0
git -C "$REPO" config diff.suppressBlankEmpty true
git -C "$REPO" config color.diff always
git -C "$REPO" config diff.external false
git -C "$REPO" config core.abbrev 5
COPY="$(snapshot --diff upstream...HEAD)"
TWO_DOT="$(snapshot --diff upstream..HEAD)"
python3 - "$REPO" "$BASE" "$HEAD_SHA" "$FIRST" "$COPY" "$TWO_DOT" <<'PY'
import hashlib, json, shlex, subprocess, sys
from pathlib import Path
repo, base, head, first, copy, two_dot = sys.argv[1:]
pin = ('git -c core.quotePath=false -c diff.suppressBlankEmpty=false diff --no-ext-diff --no-textconv '
       '--no-color --src-prefix=a/ --dst-prefix=b/ --full-index --diff-algorithm=myers --indent-heuristic '
       '--unified=3 --inter-hunk-context=0 --find-renames=50% -l0 --submodule=short '
       '--ignore-submodules=none --no-relative -O /dev/null')
def sha(data):
    return hashlib.sha256(data).hexdigest()
expected = subprocess.check_output(shlex.split(pin) + [base, head, '--', '.'], cwd=repo)
assert b'diff --git a/main.py b/main.py' in expected and b'upstream.py' not in expected
for path in map(Path, (first, copy)):
    assert (path / 'review.diff').read_bytes() == expected
    assert json.loads((path / 'review.provenance.json').read_text()) == dict(
        repo='example/reviewed', head_sha=head, base_sha=base, tip_sha=head, diff_sha256=sha(expected),
        manifest_sha256=sha((path / 'review.manifest').read_bytes()), diff_cmd=pin)
p = Path(two_dot)
assert json.loads((p / 'review.provenance.json').read_text())['base_sha'] != base
assert b'deleted file mode' in (p / 'review.diff').read_bytes()
print('ok   remote repo, merge-base and two-dot, hashes, pinned command, no-diff forgery excluded')
PY

cat > "$MULTI_HOME/config.toml" <<'TOML'
default_profile = "default"
[backends.aliased]
type = "codex"
[profiles]
default = ["aliased"]
TOML
cat > "$TMP/bin/codex" <<'STUB'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in -o) out="$2"; shift ;; *) last="$1" ;; esac
  shift
done
# Includes a forged model header and CRLF: model identity comes from the
# runner, and answer_sha256 hashes the archived file's bytes verbatim.
printf 'main.py:2 | HIGH | stub finding (%s)\r\n— fell back to google/gemini-fake\r\n' "$last" > "$out"
STUB
chmod +x "$TMP/bin/codex"

# Old index entry with no provenance keys at all remains readable and will
# coexist with new diff rows for the same (run_dir, prefix).
mkdir -p "$MULTI_JOURNAL_DIR"
printf '{"v":1,"run_dir":"%s","prefix":"review","backends":[]}\n' "$RUN" > "$MULTI_JOURNAL_DIR/index.jsonl"
printf '%s\n' "$COPY" > "$RUN/copy-path"
ask() { "$HERE/ask.sh" "$@" > "$RUN/ask.log" 2>&1 || { cat "$RUN/ask.log"; exit 1; }; }
ask --repo "$COPY" --question q --out-prefix "$PREFIX"
cp "$COPY/review.provenance.json" "$TMP/first.json"
printf 'null\n' > "$COPY/review.provenance.json" # mutate the copy after launch
printf 'deep\nrouter-2\nunknown\nempty\n' >> "$PREFIX.run"
printf 'opencode\n' > "$PREFIX-deep.txt.type"
printf 'opencode-go/deepseek-v4.1-flash\n' > "$PREFIX-deep.txt.model"
printf 'claude-headless deepseek router-2\n' > "$PREFIX-router-2.txt.type"
printf '[multi] router-2 model claude-sonnet-4-6\n' > "$PREFIX-router-2.txt.log"
printf 'openrouter/auto\n' > "$PREFIX-unknown.txt.model"
printf 'opencode\n' > "$PREFIX-unknown.txt.type"
for suffix in deep router-2 unknown; do printf 'main.py:2 | MEDIUM | claim\n' > "$PREFIX-$suffix.txt"; done
: > "$PREFIX-empty.txt"

python3 - "$TMP/first.json" "$PREFIX.verdict.json" "$PREFIX.run-id" <<'PY'
import json, sys
from pathlib import Path
digest = json.loads(Path(sys.argv[1]).read_text())['diff_sha256']
def f(n, group, author, level, bucket, **extra):
    return dict(n=n, group=group, author=author, file='main.py', line=2,
                severity=level, bucket=bucket, **extra)
run_id = Path(sys.argv[3]).read_text().strip()
Path(sys.argv[2]).write_text(json.dumps(dict(round=1, run_id=run_id, diff_sha256=digest, host_family='anthropic', findings=[
    f(1, 1, 'aliased', 'HIGH', 'corroborated'), f(2, 1, 'role:correctness', 'HIGH', 'corroborated'),
    f(3, 3, 'deep', 'MEDIUM', 'corroborated'), f(4, 3, 'router-2', 'MEDIUM', 'corroborated'),
    f(5, 3, 'unknown', 'MEDIUM', 'corroborated'), f(6, 6, 'aliased', 'MEDIUM', 'corroborated'),
    f(7, 6, 'deep', 'MEDIUM', 'corroborated'), f(8, 8, 'deep', 'MEDIUM', 'dropped', reason='pre-existing'),
    f(9, 9, 'missing-backend', 'HIGH', 'verified'), f(10, 10, 'empty', 'HIGH', 'verified')],
    corroborated_medium=999))) # journal derives the count, not the judge's assertion
PY
printf 'Round one report\n' > "$PREFIX.report.md"
"$HERE/journal.py" "$RUN" --prefix review >/dev/null
cp "$PREFIX.verdict.json" "$TMP/stale-verdict.json"

# Reuse the same prefix for a changed patch; do not overwrite the old archive.
printf 'new patch\n' >> "$REPO/main.py"
git -C "$REPO" commit -qam changed
NEXT="$(snapshot --diff upstream...HEAD)"
ask --repo "$NEXT" --question q2 --out-prefix "$PREFIX"
cp "$TMP/stale-verdict.json" "$PREFIX.verdict.json"
"$HERE/journal.py" "$RUN" --prefix review >/dev/null # stale verdict can't bind

python3 - "$MULTI_JOURNAL_DIR" "$TMP/first.json" "$NEXT/review.provenance.json" <<'PY'
import hashlib, json, sys
from pathlib import Path
journal = Path(sys.argv[1])
old, one, two = map(json.loads, (journal / 'index.jsonl').read_text().splitlines())
assert 'diff_sha256' not in old and old['v'] == 1
assert one['archive'] != two['archive']
assert one['backends'][0]['answer_sha256'] != two['backends'][0]['answer_sha256']
for row, path in zip((one, two), sys.argv[2:]):
    prov = json.loads(Path(path).read_text())
    copied = json.loads((journal / row['archive'] / 'review.provenance.json').read_text())
    assert prov == copied
    assert all(row[k] == v for k, v in prov.items() if k != 'diff_cmd')
    for artifact in ('diff', 'manifest'):
        data = (journal / row['archive'] / ('review.' + artifact)).read_bytes()
        assert hashlib.sha256(data).hexdigest() == row[artifact + '_sha256']
    answer = (journal / row['archive'] / 'review-aliased.txt').read_bytes()
    assert row['backends'][0]['answer_sha256'] == hashlib.sha256(answer).hexdigest()
    assert row['backends'][0]['family'] == 'openai'
backends = {b['suffix']: b for b in one['backends']}
assert backends['deep']['family'] == backends['router-2']['family'] == 'deepseek'
assert backends['router-2']['model'] == 'claude-sonnet-4-6'
assert backends['unknown']['family'] == 'openrouter'
assert backends['empty']['answer_sha256'] is None
v = one['verdict']
assert (v['round'], v['confirmed_high'], v['corroborated_medium'], v['single_medium']) == (1, 1, 1, 1), v
assert v['dismissed'] == [{'n': 8, 'reason': 'pre-existing'}] and backends['deep']['buckets']['dropped'] == 1
assert one['judge_report'] == 'review.report.md' and two['verdict'] is None
assert two['judge_report'] is None and 'review.verdict.json' not in two['files']
print('ok   ask captures provenance, journal binds verdict and backend identities, older diff and legacy row survive')
PY

# Match the patch but replay a verdict from a prior invocation of this prefix.
python3 - "$NEXT/review.provenance.json" "$PREFIX.run-id" "$TMP/round2.json" <<'PY'
import json, sys
from pathlib import Path
provenance, run_id, verdict = map(Path, sys.argv[1:])
verdict.write_text(json.dumps(dict(round=2, diff_sha256=json.loads(provenance.read_text())['diff_sha256'],
                                  run_id=run_id.read_text().strip(), findings=[])))
PY
cp "$TMP/round2.json" "$PREFIX.verdict.json"
"$HERE/journal.py" "$RUN" --prefix review >/dev/null
python3 - "$MULTI_JOURNAL_DIR/index.jsonl" <<'PY'
import json, sys
row = json.loads(list(open(sys.argv[1]))[-1])
assert row['verdict']['round'] == 2 and row['verdict']['confirmed_high'] == 0
PY
ask --repo "$NEXT" --question q3 --out-prefix "$PREFIX"
cp "$TMP/round2.json" "$PREFIX.verdict.json"
"$HERE/journal.py" "$RUN" --prefix review >/dev/null
python3 - "$MULTI_JOURNAL_DIR" <<'PY'
import json, sys
from pathlib import Path
j = Path(sys.argv[1]); rows = list(map(json.loads, (j / 'index.jsonl').read_text().splitlines()))
assert len(rows) == 3 and rows[-1]['prompt'] == 'q3' and rows[-1]['verdict'] is None
assert not (j / rows[-1]['archive'] / 'review.verdict.json').exists()
print('ok   same-hash stale verdict rejected and removed from the updated archive')
PY

# Standalone collectors may read a run-local record or the old copy-path.
for mode in direct pointer; do
  d="$TMP/$mode"; mkdir -p "$d"
  printf 'test\n' > "$d/review.run"
  case "$mode" in
    direct) cp "$TMP/first.json" "$d/review.provenance.json" ;;
    pointer) printf '%s\n' "$NEXT" > "$d/copy-path" ;;
  esac
  "$HERE/journal.py" "$d" >/dev/null
done
ask --repo "$REPO" --question q4 --out-prefix "$RUN/plain"
BROKEN="$(snapshot --diff upstream...HEAD)"
printf 'altered after snapshot\n' >> "$BROKEN/review.diff"
ask --repo "$BROKEN" --question q5 --out-prefix "$RUN/tampered"
grep -q 'artifact hash mismatch: diff' "$RUN/ask.log"
python3 - "$MULTI_JOURNAL_DIR/index.jsonl" <<'PY'
import json, sys
rows = list(map(json.loads, open(sys.argv[1])))
assert rows[-4]['diff_sha256'] and rows[-3]['diff_sha256']
for row in rows[-2:]:
    assert row['backends'][0]['status'] == 'ok'
    assert all(row[k] is None for k in ('repo', 'diff_sha256', 'manifest_sha256', 'head_sha', 'base_sha', 'tip_sha'))
print('ok   standalone provenance, no cross-prefix borrowing, tampered diff runs without provenance')
PY

echo 'ALL PASS'
