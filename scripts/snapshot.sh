#!/usr/bin/env bash
# Hand the reviewers an ISOLATED copy of the work tree instead of the user's
# live one, and print its path. Everything a reviewer might destroy — a Bash
# sub-agent running `git checkout -- .`, an opencode flipped to bash by a hostile
# repo config — then lands on the copy, and the user's uncommitted work in the
# original is untouched (#14). The copy also drops the repo's own opencode
# config, so a hostile `.opencode/agent/plan.md` cannot re-enable write+bash
# there (#12).
#
#   COPY="$(snapshot.sh --repo "$REPO" --diff uncommitted --dest "$RUN/snapshot")"
#   COPY="$(snapshot.sh --repo "$REPO" --diff "main...HEAD" --dest "$RUN/snapshot")"
#   COPY="$(snapshot.sh --repo "$REPO" --dest "$RUN/snapshot")"   # no diff: read the code
#   COPY="$(snapshot.sh --repo "$REPO" --paths "docs/item-map src" --dest "$RUN/snapshot")"
#
# --paths names what the review is about; after the copy each one must be in
# it, or this fails (exit 2, no path on stdout) and says why -- usually the path
# is ignored, and `git check-ignore -v` names the file and line that does it.
# ls-files --exclude-standard honours .git/info/exclude too, so a `docs/` line
# there silently dropped the very folder under review, and every reviewer then
# agreed there was nothing to review (#29).
#
# What travels into the copy: tracked files plus untracked-not-ignored ones, WITH
# their uncommitted content — the reviewer must see exactly what the user is
# working on. What stays behind: `.git` (huge, and a worktree/submodule `.git`
# points outside and can execute hooks), everything `.gitignore` hides
# (node_modules, venvs, build output), the repo's opencode config, and any single
# file over the size cap (a reviewer reads code, not a 40 MB asset).
#
# NOT a sandbox. It stops cwd-relative destruction, which is what #14 is in
# practice. A reviewer that reaches for the ORIGINAL by absolute path, or follows
# a symlink out of the copy, is not stopped here — that needs an OS sandbox and
# is out of scope. This raises the floor for #14/#12, it does not seal them.
#
# A diff review writes the artifacts into the copy (which has no `.git`):
#   review.diff             the unified diff under review
#   review.manifest         changed paths and exclusions
#   review.provenance.json  source revisions and SHA-256 of both artifacts
set -uo pipefail

# The copy and its review.diff hold the user's source and may hold an untracked
# secret's neighbourhood; created under /tmp with the usual 022 umask they would
# be world-readable to every local user until the sweep. Tighten to owner-only.
umask 077

SELF_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=providers.sh
. "$SELF_DIR/providers.sh"   # multi_deny_rule: the untracked-secret filter, shared with collect-context

REPO=""; DIFF=""; DEST=""; PATHS=""
MAX_FILE_BYTES="${MULTI_SNAPSHOT_MAX_FILE_BYTES:-2097152}"   # 2 MiB
# A non-integer override (a typo, `abc`) would make every `-gt` comparison error
# out and silently disable the cap. Fall back to the default rather than trust it.
case "$MAX_FILE_BYTES" in ''|*[!0-9]*) MAX_FILE_BYTES=2097152 ;; esac
# A value past bash's signed-64-bit range would make `-gt` itself error out and
# disable the cap; anything over ~18 digits is a typo, not a real limit.
[ "${#MAX_FILE_BYTES}" -le 18 ] || MAX_FILE_BYTES=2097152
need() { [ "$1" -ge 2 ] || { echo "missing value for $2" >&2; exit 2; }; }
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) need $# "$1"; REPO="$2"; shift 2 ;;
    --diff) need $# "$1"; DIFF="$2"; shift 2 ;;
    --dest) need $# "$1"; DEST="$2"; shift 2 ;;
    --paths) need $# "$1"; PATHS="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -n "$REPO" ] || { echo "--repo is required" >&2; exit 2; }
[ -d "$REPO" ] || { echo "--repo is not a directory: $REPO" >&2; exit 2; }
[ -n "$DEST" ] || { echo "--dest is required" >&2; exit 2; }
[ -z "$PATHS" ] || multi_check_paths "$PATHS" || exit 2
# A revision starting with "-" is an option to git, not a revision: `--diff
# --output=/etc/passwd` would make `git diff` write there. Refuse it. (uncommitted
# is the one non-revision keyword we accept.)
case "$DIFF" in -*) echo "--diff must be a revision, not an option: $DIFF" >&2; exit 2 ;; esac

REPO="$(cd -- "$REPO" && pwd)" || { echo "cannot enter --repo: $REPO" >&2; exit 2; }
git -C "$REPO" rev-parse --show-toplevel >/dev/null 2>&1 || { echo "--repo is not a git repo: $REPO" >&2; exit 2; }
ROOT="$(git -C "$REPO" rev-parse --show-toplevel)"

# Resolve refs once, before copying. The patch and its metadata must not resolve
# HEAD/a moving branch independently. --end-of-options also protects the ends
# of a user-supplied range, which can individually start with a dash.
resolve_commit() { git -C "$ROOT" rev-parse --verify -q --end-of-options "$1^{commit}"; }
head_sha="$(resolve_commit HEAD)" || head_sha=""
base_sha=""; tip_sha=""; single=""
EMPTY_TREE="$(git -C "$ROOT" hash-object -t tree /dev/null)" || exit 2
resolve_endpoint() {
  case "$1" in ''|HEAD) [ -n "$head_sha" ] && printf '%s\n' "$head_sha" ;; *) resolve_commit "$1" ;; esac
}
unknown_revision() { echo "snapshot: unknown revision or no merge base: $DIFF" >&2; exit 2; }
case "$DIFF" in
  '') ;;
  uncommitted) base_sha="$head_sha" ;;
  *...*)
    left="$(resolve_endpoint "${DIFF%%...*}")" && tip_sha="$(resolve_endpoint "${DIFF#*...}")" || unknown_revision
    base_sha="$(git -C "$ROOT" merge-base "$left" "$tip_sha")" || unknown_revision ;;
  *..*)
    base_sha="$(resolve_endpoint "${DIFF%%..*}")" && tip_sha="$(resolve_endpoint "${DIFF#*..}")" || unknown_revision ;;
  *) single="$(resolve_endpoint "$DIFF")" || unknown_revision; base_sha="$single" ;;
esac

# Create a FRESH unique dir with mktemp instead of wiping --dest in place. This
# script exists to PREVENT data loss and must never cause it: mktemp is atomic and
# never touches an existing path, so `--dest /tmp` cannot be wiped, and an
# accidental second snapshot in the same session (a re-run the caller did not mean
# to make) gets its OWN dir rather than rm -rf'ing a copy a background reviewer is
# still reading. --dest is the base name; the snapshot is a unique sibling of it.
case "$DEST" in ""|/|.|..) echo "--dest is unsafe: $DEST" >&2; exit 2 ;; esac
mkdir -p -- "$(dirname -- "$DEST")" 2>/dev/null || { echo "cannot create parent of --dest: $DEST" >&2; exit 2; }
DEST="$(mktemp -d "${DEST}.XXXXXX" 2>/dev/null)" || { echo "cannot create snapshot dir near --dest: $DEST" >&2; exit 2; }
DEST="$(cd -- "$DEST" && pwd)"
# --dest must live OUTSIDE the repo. Inside it, the `--others` pass would discover
# the snapshot as untracked input and copy it into itself, and the diff writer
# would read review.diff while appending to it. The skills use /tmp; this refuses
# a caller that points --dest into the tree.
case "$DEST/" in "$ROOT"/*) echo "--dest must be outside the repo (it would snapshot itself): $DEST" >&2; rm -rf -- "$DEST"; exit 2 ;; esac

# --- copy the work set: tracked + untracked-not-ignored, uncommitted content ---
# ls-files -z lists raw NUL-delimited paths (no octal quoting), so a non-ASCII or
# spaced name copies correctly. .git is never listed; ignored files are excluded.
skipped="$DEST/.snapshot-skipped.txt"
# ponytail: per-file cp failures are tolerated (|| true) so one unreadable file
# does not abort the whole snapshot; a disk-full / permission storm therefore
# yields a partial copy that still returns 0. The caller's non-empty-$COPY guard
# is the coarse backstop, not a per-file one. Add a completeness check (compare
# copied count to ls-files count) if partial snapshots ever bite in practice.
# multi_deny_rule does two jobs: it names secrets (env-file, ssh-key, …) AND it
# rejects names that are unsafe to paste into a shell command (unsafe-name,
# unquotable-name — spaces, metacharacters). Only the first job matters here:
# snapshot never interpolates a name into a shell command (cp/git run with quoted,
# NUL-delimited, `--`-terminated arguments), so a legitimate `src/new component.ts`
# must NOT be mistaken for a secret and dropped from the review. Withhold only on a
# real secret category; SECRET_RULE carries which one for the note.
SECRET_RULE=""
snap_is_secret() { # snap_is_secret <path> -> 0 if a real secret to withhold
  local r; r="$(multi_deny_rule "$1")"
  case "$r" in
    ''|unsafe-name|unquotable-name) return 1 ;;
    *) SECRET_RULE="$r"; return 0 ;;
  esac
}
# The canonical name lists. FILE names match the path's basename at any depth;
# DIR names match every path component, basename included — a file named
# .kilo is config just the same. A directory called opencode.json keeps its
# subtree: only its own name is config. Adding a harness's config name is a
# one-line change here, not a hunt through case arms.
# set -f: `opencode.config.*` is a glob as DATA; unquoted it would expand
# against this script's cwd.
set -f
STRIP_FILES=(opencode.json opencode.jsonc 'opencode.config.*' kilo.json kilo.jsonc .kilocodemodes .kilocoderules .mcp.json
             CLAUDE.md CLAUDE.local.md AGENTS.md AGENTS.override.md GEMINI.md .gitignore .geminiignore)
STRIP_DIRS=(.opencode .kilo .kilocode .claude .gemini .agent .agents .devin .cognition)
# Kilo is an OpenCode fork: exact names only. Config that is executable — it
# can re-enable write+bash inside a reviewer (#12) — is held out of the diff
# itself, not only out of the copy. test-snapshot-paths.sh pins the subset:
# everything excluded from the diff is stripped from the copy.
DIFF_EXCLUDED_FILES=(opencode.json opencode.jsonc 'opencode.config.*' kilo.json kilo.jsonc .kilocodemodes .kilocoderules)
DIFF_EXCLUDED_DIRS=(.opencode .kilo .kilocode)
set +f

snap_basename() { # snap_basename <path> <names...> -> 0 on a match
  local b="${1##*/}" n; shift
  shopt -s nocasematch
  local r=1
  for n in "$@"; do case "$b" in $n) r=0; break ;; esac; done
  shopt -u nocasematch
  return "$r"
}
snap_component() { # snap_component <path> <names...> -> 0 on a match
  local p="$1" n m rest; shift
  shopt -s nocasematch
  local r=1
  rest="$p"
  while :; do
    n="${rest%%/*}"
    for m in "$@"; do case "$n" in $m) r=0; break ;; esac; done
    [ "$r" -eq 0 ] || [ "$rest" = "$n" ] && break
    rest="${rest#*/}"
  done
  shopt -u nocasematch
  return "$r"
}

snap_is_stripped() { # snap_is_stripped <path> -> 0 for a harness rule/config file the copy never carries
  snap_basename "$1" "${STRIP_FILES[@]}" || snap_component "$1" "${STRIP_DIRS[@]}"
}
snap_is_diff_excluded() { # snap_is_diff_excluded <path> -> 0 for opencode/kilo config held out of review.diff (#12)
  snap_basename "$1" "${DIFF_EXCLUDED_FILES[@]}" || snap_component "$1" "${DIFF_EXCLUDED_DIRS[@]}"
}

copy_one() { # copy_one <path>
  local f="$1" src="$ROOT/$1" dst="$DEST/$1" sz
  # Strip the reviewed repo's own harness config from the copy (#12): since the
  # runners cd into the copy, a bare
  # `claude -p` auto-loads .claude/settings.json (hooks, permissions) and
  # CLAUDE.md/AGENTS.md as trusted instructions, gemini loads .gemini/ and
  # GEMINI.md, codex loads AGENTS.md, agy loads .agent/ and .agents/ rules and
  # hooks. Reviewed-repo rules are untrusted data —
  # legit context reaches reviewers via collect-context's trust filter instead.
  # ponytail: blocklist by filename — a harness that grows a new config name
  # walks right past it. The real guard is each harness's own disable flag
  # (claude --setting-sources user, opencode OPENCODE_DISABLE_PROJECT_CONFIG,
  # codex -c project_doc_max_bytes=0, all set in ask.sh/providers.sh); gemini
  # has no such flag, so for gemini this list is the only shield.
  # .gitignore/.geminiignore go too: the copy holds no ignored files and no
  # .git, so they serve nothing — but gemini's read/search tools honor them,
  # and a hostile one blinds the reviewer to the tree while looking successful.
  # The journal's provenance is generated here, never inherited from reviewed
  # files (including a directory with that name). Without --diff it is absent.
  case "$f" in review.provenance.json|review.provenance.json/*) return ;; esac
  snap_is_stripped "$f" && return
  # A control character (newline/tab) in a name is attacker-controlled; the diff
  # loop already refuses to list such a file, so do not copy it either, or the
  # manifest's "not copied" note becomes a lie (the file would be in the tree).
  case "$f" in *[[:cntrl:]]*) printf '%s (unprintable name, not copied)\n' "$f" >> "$skipped"; return ;; esac
  # Skip symlinks entirely, with a note: a link is either intra-repo (its target
  # is copied on its own if tracked) or an escape hatch — `key -> ~/.ssh/id_rsa`
  # would hand a secret to the cloud reviewers, and a link named `review.diff` or
  # `.opencode` would defeat the artifact write and the config strip.
  if [ -L "$src" ]; then printf '%s (symlink, not copied)\n' "$f" >> "$skipped"; return; fi
  # A submodule/gitlink is listed by ls-files but is a directory on disk — a
  # separate repo, not ours to copy. Say so, or a reviewer of a repo with
  # submodules gets a silently missing subtree. Distinct from a genuinely deleted
  # tracked file (below), not on disk at all, which is correctly a no-op.
  if [ -d "$src" ]; then printf '%s (submodule/gitlink, not copied)\n' "$f" >> "$skipped"; return; fi
  [ -f "$src" ] || return   # deleted-but-tracked: listed, not on disk
  # The secret filter runs on EVERY file, tracked or not. `--diff uncommitted`
  # ships uncommitted edits, and a live credential typed into an already-tracked
  # `.env`/keyfile is exactly as sensitive as one in an untracked file — "the user
  # committed it" is true of the old content, not of the edit under review.
  if snap_is_secret "$f"; then printf '%s (withheld: %s — secret, not sent to reviewers)\n' "$f" "$SECRET_RULE" >> "$skipped"; return; fi
  sz=$(wc -c < "$src" 2>/dev/null); sz="${sz//[!0-9]/}"; [ -n "$sz" ] || sz=0
  if [ "$sz" -gt "$MAX_FILE_BYTES" ]; then printf '%s\n' "$f" >> "$skipped"; return; fi
  mkdir -p -- "$(dirname -- "$dst")" 2>/dev/null || return
  cp -p -- "$src" "$dst" 2>/dev/null || cp -- "$src" "$dst" 2>/dev/null || true
}
# Resolve the UTF-8 checker once in THIS shell — snap_deny runs $( ) per file
# and the children inherit the cached pick rather than re-probing per line.
multi_valid_utf8 "" >/dev/null 2>&1 || :
git -C "$ROOT" ls-files -z --cached --others --exclude-standard | while IFS= read -r -d '' f; do copy_one "$f"; done

# --- write the change as files the reviewers read directly ------------------
MANOUT="$DEST/review.manifest"
if [ -n "$DIFF" ]; then

# ponytail: review.manifest is line-oriented "STATUS<TAB>path", but a rename from
# `git diff --name-status` is 3-column (R100<TAB>old<TAB>new) and a filename with
# an embedded newline splits its line. Reviewers read review.diff for the real
# change; the manifest is an index. Switch to a -z/NUL format if a parser ever
# depends on it.
DIFFOUT="$DEST/review.diff"
# Remove anything the copy may have left at these exact paths before writing — a
# repo that tracks its own review.diff must not have our write land on a copied
# file (a symlink is already skipped in the copy, closing the out-of-tree case).
rm -f -- "$DIFFOUT" "$MANOUT" || exit 2
: > "$DIFFOUT" && : > "$MANOUT" || exit 2

# Canonical patch format. In the repo root, a gate appends <base_sha> <tip_sha>
# -- . (use the empty tree for a root commit). Exclusions still apply: a PR
# with withheld files won't match the hash of an unfiltered diff. Git attributes
# and repository-specific diff driver settings can also affect patch bytes.
PIN=(--no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ --full-index
     --diff-algorithm=myers --indent-heuristic --unified=3 --inter-hunk-context=0
     --find-renames=50% -l0 --submodule=short --ignore-submodules=none --no-relative -O /dev/null)
DIFF_CMD="git -c core.quotePath=false -c diff.suppressBlankEmpty=false diff ${PIN[*]}"
snap_diff() {
  # Git detects --no-index before parsing options such as -O <orderfile>.
  local mode=""
  if [ "$1" = --no-index ]; then mode="$1"; shift; fi
  git -C "$ROOT" -c core.quotePath=false -c diff.suppressBlankEmpty=false diff ${mode:+"$mode"} "${PIN[@]}" "$@"
}
REVS=("${base_sha:-$EMPTY_TREE}")
[ -z "$tip_sha" ] || REVS+=("$tip_sha")

# The tracked diff is a SINGLE `git diff` over all changed files, so a per-file
# skip cannot happen inside it the way it does in the copy and the untracked loop.
# Instead compute which changed files to hold out and pass them as `:(exclude)`
# pathspecs. Three reasons a tracked file is held out of review.diff, all of which
# the copy already enforces but the diff did not: it is opencode config (#12 — a
# tracked plan.md edit would otherwise still reach the reviewer), it is a secret
# (an uncommitted credential in a tracked `.env` is exactly what --diff
# uncommitted sends), or it is over the size cap (a regenerated lockfile would
# bloat the artifact the reviewers actually read). checksize=1 uses the on-disk
# working-tree size, so it only applies to the uncommitted diff.
EXARGS=()
build_excludes() { # build_excludes <checksize:0|1>; reads the NUL path list
  EXARGS=(); local f checksize="$1" sz
  while IFS= read -r -d '' f; do
    if snap_is_diff_excluded "$f"; then
      EXARGS+=(":(exclude,literal)$f"); printf '%s (opencode/kilo config, held out of the diff)\n' "$f" >> "$skipped"; continue
    fi
    # Harness instruction files (CLAUDE.md, AGENTS.md, .claude/*, …) STAY in the
    # diff on purpose: there they are inert text, and a change that edits the
    # rules is exactly what a reviewer must see. Only the copy strips them —
    # that is where they would load as trusted config.
    if snap_is_secret "$f"; then
      EXARGS+=(":(exclude,literal)$f"); printf '%s (withheld: %s — secret, not in diff)\n' "$f" "$SECRET_RULE" >> "$skipped"; continue
    fi
    if [ "$checksize" = 1 ] && [ ! -L "$ROOT/$f" ] && [ -f "$ROOT/$f" ]; then
      sz=$(wc -c < "$ROOT/$f" 2>/dev/null); sz="${sz//[!0-9]/}"; [ -n "$sz" ] || sz=0
      [ "$sz" -gt "$MAX_FILE_BYTES" ] && { EXARGS+=(":(exclude,literal)$f"); printf '%s (over %s bytes, held out of the diff)\n' "$f" "$MAX_FILE_BYTES" >> "$skipped"; }
    fi
  done < "$changed"
}

# Enumerate with renames off so BOTH sides are checked for a withheld path.
# --name-only with rename detection can omit the old path.
changed="$(mktemp "${DEST}.changed.XXXXXX")" || exit 2
trap 'rm -f -- "$changed"' EXIT
snap_diff --name-only --no-renames -z "${REVS[@]}" -- . > "$changed" || exit 2
if [ "$DIFF" = "uncommitted" ]; then
  # Working tree vs captured HEAD covers staged AND unstaged in one pass.
  build_excludes 1
  snap_diff "${REVS[@]}" -- . ${EXARGS[@]+"${EXARGS[@]}"} >> "$DIFFOUT" || exit 2
  snap_diff --name-status "${REVS[@]}" -- . ${EXARGS[@]+"${EXARGS[@]}"} >> "$MANOUT" || exit 2
  # Untracked-not-ignored files are additions: git diff vs HEAD never shows them.
  git -C "$ROOT" ls-files -z --others --exclude-standard \
  | while IFS= read -r -d '' f; do
      snap_is_diff_excluded "$f" && continue
      # A control character (newline, tab) in a name is attacker-controlled and
      # would forge a second manifest line (`A\tevil<NL>D\tfake` reads as two
      # rows). git C-quotes such names in the diff, but our printf does not — skip
      # it, with a note, rather than emit a splittable row.
      case "$f" in *[[:cntrl:]]*) printf '%s (unprintable name, not listed)\n' "$f" >> "$skipped"; continue ;; esac
      src="$ROOT/$f"
      # Skip symlinks here too: `git diff --no-index` lstats the link and writes a
      # mode-120000 entry whose body is the target PATH (e.g. ~/.ssh/id_rsa) into
      # review.diff, which ships to the cloud reviewers. The copy loop already
      # drops the link itself; this keeps its target out of the diff as well.
      [ -L "$src" ] && continue
      [ -f "$src" ] || continue
      # Same secret filter as the copy: without it a `.env`'s CONTENT would reach
      # review.diff (and the cloud reviewers) via --no-index below.
      snap_is_secret "$f" && continue
      sz=$(wc -c < "$src" 2>/dev/null); sz="${sz//[!0-9]/}"; [ -n "$sz" ] || sz=0
      if [ "$sz" -gt "$MAX_FILE_BYTES" ]; then
        # Over the cap: it is not in the copy and not in the diff. Say so in the
        # manifest, or a big new file is simply invisible to the reviewer.
        printf 'A\t%s\t(skipped: over %s bytes, not in copy or diff)\n' "$f" "$MAX_FILE_BYTES" >> "$MANOUT"
        continue
      fi
      # --no-index against /dev/null renders the file as a brand-new addition.
      # It exits 1 when they differ (they always do) — that is success here.
      rc=0; snap_diff --no-index -- /dev/null "$f" >> "$DIFFOUT" || rc=$?
      [ "$rc" -le 1 ] || exit 2
      printf 'A\t%s\n' "$f" >> "$MANOUT" || exit 2
    done || exit 2
else
  # A lone commit still means commit vs working tree when there are changes.
  # On a clean match review that commit's own patch against its first parent
  # (the empty tree for a root commit), with the same exclusions as a range.
  if [ -n "$single" ] && [ ! -s "$changed" ]; then
    base_sha="$(resolve_commit "$single^1")" || base_sha=""
    tip_sha="$single"
    REVS=("${base_sha:-$EMPTY_TREE}" "$tip_sha")
    snap_diff --name-only --no-renames -z "${REVS[@]}" -- . > "$changed" || exit 2
  fi
  build_excludes 0
  snap_diff "${REVS[@]}" -- . ${EXARGS[@]+"${EXARGS[@]}"} > "$DIFFOUT" || exit 2
  snap_diff --name-status "${REVS[@]}" -- . ${EXARGS[@]+"${EXARGS[@]}"} > "$MANOUT" || exit 2
fi

fi

# Every --paths entry must be in the FINAL copy -- after the config purge above
# and after the diff is written, so a name the purge removes is caught and a
# deleted file that the diff carries is not. A glob is left alone (set -f: it
# names a shape, not a place, and must not expand against OUR cwd), a harness
# rule file is stripped from the copy on purpose and its change still travels
# in review.diff, and anything else the copy lacks is a hard stop: the
# reviewers would read a tree without the code under review in it.
missing=0
set -f
for p in $PATHS; do
  p="${p#./}"; p="${p%/}"
  case "$p" in
    '') continue ;;
    *[*?[]*) echo "snapshot: --paths glob not checked for presence: $p" >&2; continue ;;
  esac
  [ -e "$DEST/$p" ] && continue
  if [ ! -e "$ROOT/$p" ]; then
    if [ -n "$DIFF" ] && awk -F'\t' -v p="$p" '$2==p || $3==p || index($2, p "/")==1 || index($3, p "/")==1 {f=1} END {exit !f}' "$MANOUT" 2>/dev/null; then
      continue   # gone from the tree because the change removed or renamed it, or everything under it: that is the review
    fi
    why="does not exist in $ROOT"
    printf '%s (requested via --paths, NOT in the copy: %s)\n' "$p" "$why" >> "$skipped"
    echo "snapshot: $p is not in the copy: $why" >&2; missing=1; continue
  fi
  if snap_is_diff_excluded "$p"; then
    # Held out of the copy AND of review.diff (#12): there is nothing of it
    # for a reviewer to read, so naming it is a stop, not a note.
    why="opencode/kilo config is withheld from reviewers on purpose, from the copy and from review.diff (#12)"
    printf '%s (requested via --paths, NOT in the copy: %s)\n' "$p" "$why" >> "$skipped"
    echo "snapshot: $p is not in the copy: $why" >&2; missing=1; continue
  fi
  if snap_is_stripped "$p"; then
    printf '%s (requested via --paths; a harness rule file, stripped from the copy on purpose -- its change is in review.diff)\n' "$p" >> "$skipped"; continue
  fi
  why="$(git -C "$ROOT" check-ignore -v -- "$p" 2>/dev/null | head -1)"
  if [ -n "$why" ]; then
    # source:line:pattern<TAB>path -- keep only source:line; the pattern is
    # text from the reviewed repo and this line lands in review.manifest.
    why="ignored via $(printf '%s' "$why" | cut -f1 | cut -d: -f1,2)"
  else
    why="not copied (a secret, symlink, submodule or over-cap file: see .snapshot-skipped.txt in the copy)"
  fi
  printf '%s (requested via --paths, NOT in the copy: %s)\n' "$p" "$why" >> "$skipped"
  echo "snapshot: $p is not in the copy: $why" >&2
  missing=1
done
set +f

# Tell the reviewers, in the manifest, about anything left out of the copy (too
# large, or a symlink). Its change still shows in review.diff, but "the file is in
# the tree" would otherwise be a silent lie — the same visibility the untracked
# over-cap case gets inline above, now for tracked files and symlinks too.
if [ -s "$skipped" ]; then
  { echo ""
    echo "# held out of this snapshot AND out of review.diff (a secret, symlink, submodule, opencode config, an over-cap file, or an unprintable name). Each line says which:"
    LC_ALL=C sort -u "$skipped" | sed 's/^/#   /'
  } >> "$MANOUT" || exit 2
fi

[ "$missing" -eq 0 ] || { echo "snapshot: the code under review is missing from the copy — not reviewing a tree without it (the partial copy is at $DEST)" >&2; exit 2; }
if [ -n "$DIFF" ]; then
  py="$(multi_python)" || { echo "snapshot: Python 3 is required for diff provenance" >&2; exit 2; }
  "$py" - "$DEST" "$ROOT" "$head_sha" "$base_sha" "$tip_sha" "$DIFF_CMD" <<'PY' || exit 2
import hashlib, json, os, re, subprocess, sys
from pathlib import Path

copy, root, head, base, tip, cmd = sys.argv[1:]
# Retain only owner/repo. Keep origin (potentially with a token) off argv.
origin = subprocess.run(["git", "config", "--get", "remote.origin.url"], cwd=root,
                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout.decode(errors="replace").strip()
m = re.match(r"(?:[a-zA-Z][\w+.-]*://[^/]+/|[^/:]+:)([^?#]+)", origin)
parts = m[1].strip("/").split("/") if m else []
repo = "/".join(parts[-2:]) if len(parts) >= 2 else os.path.basename(root)
if len(parts) >= 2 and repo.endswith(".git"):
    repo = repo[:-4]

def sha256(name):
    digest = hashlib.sha256()
    with (Path(copy) / name).open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()

with (Path(copy) / "review.provenance.json").open("x", encoding="utf-8") as f:
    json.dump(dict(repo=repo, head_sha=head or None, base_sha=base or None, tip_sha=tip or None,
                   diff_sha256=sha256("review.diff"), manifest_sha256=sha256("review.manifest"),
                   diff_cmd=cmd), f, ensure_ascii=True)
    f.write("\n")
PY
fi
printf '%s' "$DEST"
