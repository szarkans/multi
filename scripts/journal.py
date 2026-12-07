#!/usr/bin/env python3
"""The run journal: one permanent record per ask.sh run, kept across /tmp sweeps.

    journal.py <run-dir> [--prefix NAME]   archive a run and upsert its index row
    journal.py --stats [--journal DIR]     per-model scoreboard from the index
    journal.py --path                      where the journal lives
    journal.py --reparse                   re-extract findings of archived answers
                                           with the current parser, rewrite the index

Why it exists: a run's files sit in /tmp/multi and are swept after a week, so
"which model actually earns its place" could never be answered from history.
The journal keeps two things per run:

    $JOURNAL/<run>__<prefix>[__<diff_sha256>]/   the run's files (answers,
                                sidecars, prompt, diffs, reports), excluding
                                snapshot trees and live markers
    $JOURNAL/index.jsonl        one JSON object per (run_dir, prefix, diff_sha256)
                                with reviewer results and available provenance

ask.sh collects best-effort after the reviewers finish; the review skill
collects again after judging. The same key updates the row and its archive;
a different diff keeps its own row and archive. Legacy runs have a null hash.

Token sources differ per backend, and the record says which one was used:
  opencode/kilo     <out>.jsonl step_finish events (input/output/reasoning/
                    cache read+write, cost)
  codex             "tokens used\nN" in <out>.log — a single total only
  claude-headless   the child's Claude Code transcript, found via <out>.sid:
                    per-message usage summed over distinct message ids
  gemini/agy/devin  nothing is reported — tokens stay null, honestly
"""
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
import time

INDEX = "index.jsonl"

# The roster's own files plus every per-backend answer and sidecar a run can
# leave. *.running and *.lock are transient state, never archived; snapshot
# dirs and .kilo-training are skipped by shape (dirs, and the name).
SHARED_FILES = ("copy-path", "ctx.md", "ask.log")
PROVENANCE = "review.provenance.json"
PROVENANCE_FIELDS = ("repo", "head_sha", "base_sha", "tip_sha", "diff_sha256", "manifest_sha256")
ARBITRATION_FIELDS = ("confirmed_high", "corroborated_medium", "single_medium", "dismissed")


def journal_dir():
    d = os.environ.get("MULTI_JOURNAL_DIR")
    if d:
        return d
    home = os.environ.get("MULTI_HOME") or os.path.join(
        os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "multi")
    return os.path.join(home, "journal")


def transcript_bases():
    # claude-headless children write under the isolated child-home; a
    # login-mode "claude" backend writes under the CLAUDE_CONFIG_DIR the
    # runner pins it to — MULTI_LOGIN_CLAUDE_HOME, default ~/.claude. Honor
    # the same override here, or the tokens never reach the journal.
    yield os.path.join(child_home(), "projects")
    yield os.path.join(
        os.environ.get("MULTI_LOGIN_CLAUDE_HOME")
        or os.path.join(os.path.expanduser("~"), ".claude"), "projects")


def child_home():
    h = os.environ.get("MULTI_CHILD_HOME")
    if h:
        return h
    home = os.environ.get("MULTI_HOME") or os.path.join(
        os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "multi")
    return os.path.join(home, "child-home")


def read(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def read_lines(path):
    return read(path).splitlines()


def json_object(path):
    try:
        obj = json.loads(read(path))
    except ValueError:
        return None
    return obj if isinstance(obj, dict) else None


def provenance_at(path):
    if os.path.islink(path):
        return {}
    obj = json_object(path) or {}
    fields = {k: obj.get(k) if isinstance(obj.get(k), str) else None
              for k in (*PROVENANCE_FIELDS, "diff_cmd")}
    for key in PROVENANCE_FIELDS[1:]:
        value = fields[key]
        pattern = r"[0-9a-fA-F]{64}" if key.endswith("sha256") else r"(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})"
        fields[key] = value.lower() if value and re.fullmatch(pattern, value) else None
    return fields if fields["diff_sha256"] else {}


def read_provenance(run_dir, prefix, run_id):
    # Once ask.sh has assigned a run ID, only its own validated sidecar can
    # bind the reviewers. For legacy/manual runs, a shared pointer is only
    # unambiguous in a directory with one roster.
    path = prefix + ".provenance.json"
    if run_id or os.path.lexists(path):
        return provenance_at(path)
    if sum(name.endswith(".run") for name in os.listdir(run_dir)) != 1:
        return {}
    path = os.path.join(run_dir, PROVENANCE)
    if os.path.lexists(path):
        return provenance_at(path)
    copy = read(os.path.join(run_dir, "copy-path")).rstrip("\r\n")
    return provenance_at(os.path.join(run_dir, copy, PROVENANCE)) if copy else {}


def capture_provenance(copy, prefix):
    """Freeze and verify the exact snapshot artifacts before launching reviewers."""
    obj = provenance_at(os.path.join(copy, PROVENANCE))
    if not obj:
        raise ValueError("bad snapshot provenance")
    with tempfile.TemporaryDirectory(dir=os.path.dirname(prefix)) as temp:
        for name in ("diff", "manifest"):
            src = os.path.join(copy, "review." + name)
            if os.path.islink(src) or not os.path.isfile(src):
                raise ValueError("missing regular snapshot artifact: " + name)
            dest = os.path.join(temp, name)
            shutil.copyfile(src, dest)
            digest = hashlib.sha256()
            with open(dest, "rb") as f:
                for chunk in iter(lambda: f.read(65536), b""):
                    digest.update(chunk)
            if digest.hexdigest() != obj.get(name + "_sha256"):
                raise ValueError("snapshot artifact hash mismatch: " + name)
        with open(os.path.join(temp, "provenance.json"), "w", encoding="utf-8") as f:
            json.dump(obj, f, ensure_ascii=True)
            f.write("\n")
        for name in ("diff", "manifest", "provenance.json"):
            source = os.path.join(temp, name)
            os.chmod(source, 0o600)
            os.replace(source, prefix + "." + name)


def answer_bytes(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return b""


def roster(prefix_path):
    """<prefix>.run -> (ordered suffixes, {suffix: seconds})."""
    names, secs = [], {}
    for line in read_lines(prefix_path + ".run"):
        f = line.split()
        if len(f) == 1 and f[0] not in names:
            names.append(f[0])
        elif len(f) >= 2 and f[1].isdigit():
            secs[f[0]] = int(f[1])
    return names, secs


def pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except (ValueError, OSError):
        return False


def backend_status(out):
    """ok / failed / running / absent + the reason line when there is one."""
    dead = out + ".dead"
    if os.path.exists(dead):
        reason = next((l for l in read_lines(dead) if l.strip()), "")
        return "failed", reason or None
    running = out + ".running"
    if os.path.exists(running):
        f = read(running).split()
        if f and pid_alive(f[0]):
            return "running", None
        return "failed", "ended without an answer and without a marker (killed mid-run?)"
    if os.path.exists(out) and os.path.getsize(out) > 0:
        return "ok", None
    return "absent", None


# --- model actually run -------------------------------------------------
# A pinned or first-choice model is what was configured; the interesting
# number belongs to what answered. Sources, strongest first.
def model_used(txt, log, name):
    m = re.search(r"— fell back to (\S+)", txt)
    if m:
        return m.group(1)
    m = re.search(r"^## (\S+) — \d+ tool call", txt, re.M)  # opencode report header
    if m:
        return m.group(1)
    m = re.search(r"^\[multi\] answered by \S+ model (\S+)", txt, re.M)  # headless success tail
    if m:
        return m.group(1)
    cand = None
    for m in re.finditer(r"^\[multi\] (\S+) model (\S+)", log, re.M):
        if m.group(1) == name or name in (m.group(1),):
            cand = m.group(2)
    return cand


# Model identity wins over transport: an Anthropic model served by OpenRouter
# is still Anthropic; Claude Code against an unknown router is not Anthropic.
MODEL_FAMILIES = (
    ("openai", r"(?:openai|gpt|chatgpt|codex|o[1345])(?=[-/:.]|$)"),
    ("anthropic", r"(?:anthropic|claude|sonnet|opus|haiku)(?=[-/:.]|$)"),
    ("google", r"(?:google|gemini|gemma)(?=[-/:.]|$)"),
    ("deepseek", r"deepseek(?=[-/:.]|$)"),
    ("devin", r"(?:devin|swe-2)(?=[-/:.]|$)"),
    ("hy4", r"(?:hy4|hunyuan)(?=[-/:.]|$)"),
    ("amazon", r"(?:amazon(?:-bedrock)?|nova|ergo)(?=[-/:.]|$)"),
)
NATIVE_FAMILIES = {"codex": "openai", "claude": "anthropic", "gemini": "google", "devin": "devin"}
FAMILIES = {family for family, _ in MODEL_FAMILIES} | {"openrouter", "other"}


def model_family(model, name, backend_type=None, route=None):
    # Scan from the leaf first (model ID, then its namespaces). Provider IDs
    # such as go-b and numes say nothing about the actual model weights.
    if route == "deepseek":  # this endpoint accepts claude-* aliases for its own model
        return "deepseek"
    ident = (model or "").lower()
    for part in reversed(ident.split("/")):
        for family, stem in MODEL_FAMILIES:
            if re.match(stem, part):
                return family
    name = name.lower().split("-")[0] if not name.lower().startswith("claude-headless") else "claude-headless"
    if backend_type in NATIVE_FAMILIES or not backend_type and name in NATIVE_FAMILIES:
        return NATIVE_FAMILIES[backend_type or name]
    if not ident or ident == "<default>":
        if name in FAMILIES:
            return name
    if route == "openrouter" or name == "openrouter" or ident.startswith("openrouter/"):
        return "openrouter"
    return "other"


# --- tokens per backend type --------------------------------------------
def tokens_opencode(raw_path):
    """Sum step_finish events in an opencode/kilo --format json capture."""
    t = {"input": 0, "output": 0, "reasoning": 0, "cache_read": 0, "cache_write": 0}
    cost, calls, seen = 0.0, 0, set()
    try:
        for line in open(raw_path, "r", encoding="utf-8", errors="replace"):
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            part = ev.get("part") or {}
            if ev.get("type") == "step_finish" and part.get("id") not in seen:
                seen.add(part.get("id"))
                tk = part.get("tokens") or {}
                t["input"] += tk.get("input") or 0
                t["output"] += tk.get("output") or 0
                t["reasoning"] += tk.get("reasoning") or 0
                cache = tk.get("cache") or {}
                t["cache_read"] += cache.get("read") or 0
                t["cache_write"] += cache.get("write") or 0
                c = part.get("cost")
                if isinstance(c, (int, float)):
                    cost += c
            elif ev.get("type") == "tool_use":
                calls += 1
    except OSError:
        return None, None, 0
    if not seen and not calls:
        return None, None, 0
    return t, round(cost, 6), calls


def tokens_codex(log):
    m = re.search(r"tokens used\s*\n\s*([\d,]+)", log)
    if not m:
        m = re.search(r"tokens used[^\d]*([\d,]+)", log)
    return {"total": int(m.group(1).replace(",", ""))} if m else None


def tokens_headless(out):
    """The child claude transcript, found through the sid sidecar, carries
    full per-message usage. Entries repeat on stream flushes, so dedupe on
    message.id before summing."""
    sid = read(out + ".sid").strip()
    if not sid:
        return None
    path = None
    for base in transcript_bases():
        try:
            dirs = os.listdir(base)
        except OSError:
            continue
        for d in dirs:
            p = os.path.join(base, d, sid + ".jsonl")
            if os.path.isfile(p):
                path = p
                break
        if path:
            break
    if not path:
        return None
    t = {"input": 0, "output": 0, "reasoning": 0, "cache_read": 0, "cache_write": 0}
    seen = set()
    for line in read_lines(path):
        if '"usage"' not in line:
            continue
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        msg = ev.get("message") or {}
        u = msg.get("usage")
        if not isinstance(u, dict):
            continue
        mid = msg.get("id") or ev.get("uuid")
        if mid in seen:
            continue
        seen.add(mid)
        t["input"] += u.get("input_tokens") or 0
        t["output"] += u.get("output_tokens") or 0
        t["cache_read"] += u.get("cache_read_input_tokens") or 0
        t["cache_write"] += u.get("cache_creation_input_tokens") or 0
        det = u.get("output_tokens_details") or {}
        t["reasoning"] += det.get("thinking_tokens") or 0
    return t if seen else None


# Strict prefixes only: a bullet, a number, a bracketed author tag, or the
# literal "FILE:" some models copy out of the prompt template. The old regex
# accepted ANY token plus whitespace as an "author tag" — so when a finding
# line was wrapped or spaced inside the path ("install.s h:32"), the tag group
# ate the real path prefix and the capture became a truncated tail ("h").
# The path itself must contain a dot or a slash: no capture can ever be a
# bare letter again, at the price of missing extensionless files (Makefile).
FINDING = re.compile(
    r"^\s{0,6}(?:[-*•]\s+)?(?:\d+[.)]\s+)?(?:\[[^\s\]|\[]{1,40}\]\s+)?"  # bullet / number / [author]
    r"(?:FILE:\s*)?"                                        # literal template copy
    r"`?((?=[A-Za-z0-9_./\-]*[./])[A-Za-z0-9_./\-]+):(\d+)`?\s*\|\s*"    # file:line |
    r"(CRITICAL|HIGH|MEDIUM|LOW)\b[^|]*\|\s*(.+)$", re.I | re.M)


def findings(txt):
    """Parse unified-format findings out of an answer. For opencode reports
    only the '## Answer' section is the model's text; everything above it is
    the tool-call list, which can quote finding-shaped lines from files."""
    m = re.search(r"^## Answer\s*$", txt, re.M)
    if m:
        txt = txt[m.end():]
    out = []
    for fm in FINDING.finditer(txt):
        sev = fm.group(3).upper()
        claim = re.sub(r"\s+", " ", fm.group(4)).strip()
        # Drop our own service lines before they count as findings.
        if claim.startswith("[multi]"):
            continue
        out.append({"file": fm.group(1), "line": int(fm.group(2)),
                    "severity": sev, "claim": claim[:400]})
    return out


def trains(path):
    rows = []
    for line in read_lines(path):
        f = line.split(None, 1)
        if len(f) == 2 and f[0] in ("yes", "no", "unknown"):
            rows.append({"model": f[1].strip(), "verdict": f[0]})
    return rows


def collect_backend(run_dir, prefix, suffix, secs):
    out = os.path.join(run_dir, "%s-%s.txt" % (prefix, suffix))
    raw, log = answer_bytes(out), read(out + ".log")
    txt = raw.decode("utf-8", errors="replace")
    status, reason = backend_status(out)
    # The suffix is the backend's CONFIG name (openrouter, my-router...), not
    # its type — so token sources are tried by the artifacts they leave:
    # a .jsonl capture means an opencode-family runner, a .sid means a
    # claude-headless child transcript, "tokens used" in stderr means codex.
    # gemini/agy/devin leave none of those and their tokens stay null.
    kind = read(out + ".type").split()
    backend_type = kind[0] if kind else None
    route = kind[1] if len(kind) > 1 else None
    name = kind[2] if len(kind) > 2 else re.sub(r"-\d+$", "", suffix)
    if backend_type:
        # New runs have runner-owned identity, not a string scraped from model
        # prose (which can quote another model's header or a fallback banner).
        model = read(out + ".model").strip() or model_used("", log, name)
    else:
        model = model_used(txt, log, name)
    tokens, cost, calls = None, None, None
    if os.path.isfile(out + ".jsonl"):
        tokens, cost, calls = tokens_opencode(out + ".jsonl")
    if tokens is None:
        tokens = tokens_codex(log)
    if tokens is None:
        tokens = tokens_headless(out)
    if model is None and not backend_type:
        m = re.search(r"^\[multi\] \S+ model (\S+)", log, re.M)
        model = m.group(1) if m else None
    if tokens is not None and "total" not in tokens:
        tokens["total"] = sum(v for v in tokens.values() if isinstance(v, int))
    found = findings(txt) if status == "ok" else []
    tr = trains(out + ".trains")
    attempted = []
    for row in tr:
        if row["model"] not in attempted:
            attempted.append(row["model"])
    if not attempted and model:
        attempted = [model]
    return {
        "suffix": suffix, "backend": name, "model": model, "attempted": attempted,
        "family": model_family(model, name, backend_type, route),
        "answer_sha256": hashlib.sha256(raw).hexdigest() if status == "ok" and raw else None,
        "status": status, "reason": reason, "seconds": secs.get(suffix),
        "tokens": tokens, "cost": cost, "calls": calls,
        "trains": tr, "findings": found, "findings_count": len(found),
    }


def archive(run_dir, prefix, names, dest, provenance, judge_files, prompt_file):
    """Copy the run's files into the journal. Files only — snapshot dirs and
    other tree copies are reproducible and huge, and stay behind."""
    os.makedirs(dest, exist_ok=True)
    copied = []
    base = os.path.basename(prefix)
    answers = {"%s-%s.txt" % (base, suffix) for suffix in names}
    sidecars = tuple(a + "." for a in answers)
    for name in sorted(os.listdir(run_dir)):
        src = os.path.join(run_dir, name)
        if not os.path.isfile(src) or os.path.islink(src):
            continue
        if name in {"verdict.json", "report.md", base + ".verdict.json", base + ".report.md"}:
            if name not in judge_files:
                continue
        elif name in (PROVENANCE, base + ".provenance.json"):
            continue  # copied in canonical form below
        elif name in SHARED_FILES or src == prompt_file:
            pass
        elif name.startswith(base + ".") or name in answers or name.startswith(sidecars):
            if name.endswith((".running", ".lock", ".kilo-training")) or ".tmp" in name:
                continue
        else:
            continue
        shutil.copy2(src, os.path.join(dest, name))
        copied.append(name)
    if provenance:
        with open(os.path.join(dest, PROVENANCE), "w", encoding="utf-8") as f:
            json.dump(provenance, f, ensure_ascii=True)
            f.write("\n")
        copied.append(PROVENANCE)
    # The claude-headless transcripts belong to the run too — copy each .sid's
    # file next to the answers so the archive survives child-home cleanup.
    for name in list(copied):
        if not name.endswith(".sid"):
            continue
        sid = read(os.path.join(dest, name)).strip()
        if not sid:
            continue
        for base in transcript_bases():
            try:
                dirs = os.listdir(base)
            except OSError:
                continue
            found = False
            for d in dirs:
                p = os.path.join(base, d, sid + ".jsonl")
                if os.path.isfile(p):
                    shutil.copy2(p, os.path.join(dest, name[:-4] + ".transcript.jsonl"))
                    copied.append(name[:-4] + ".transcript.jsonl")
                    found = True
                    break
            if found:
                break
    # This directory may already hold a previous collection of the same key.
    # Keep the archive's inventory in sync (notably a rejected stale verdict).
    for name in set(os.listdir(dest)) - set(copied):
        if name in (PROVENANCE, "verdict.json", "report.md") or name.startswith(base + ".") or (
            name.startswith(base + "-") and ".txt" in name
        ):
            path = os.path.join(dest, name)
            if os.path.islink(path) or os.path.isfile(path):
                os.unlink(path)
    return sorted(copied)


def author_name(author):
    return author.strip().strip("[]").lower() if isinstance(author, str) else ""


def author_backend(backends, author, legacy=False):
    a = author_name(author)
    if not a:
        return None
    for b in backends:
        if b["suffix"].lower() == a:
            return b
    matches = [b for b in backends if b["backend"].lower() == a
               or (b.get("model") or "").lower() == a
               or (b.get("model") or "").lower().endswith("/" + a)]
    if not matches and legacy:
        matches = [b for b in backends if a in (b.get("model") or "").lower()]
    return matches[0] if len(matches) == 1 else None


def merge_verdict(backends, verdict):
    """Attach legacy verdict buckets to backend findings for --stats."""
    if not isinstance(verdict, dict) or not isinstance(verdict.get("findings"), list):
        return
    for b in backends:
        b["buckets"] = {}
    for vf_item in verdict["findings"]:
        if not isinstance(vf_item, dict):
            continue
        bucket = str(vf_item.get("bucket") or "").lower()
        b = author_backend(backends, vf_item.get("author"), legacy=not verdict.get("run_id"))
        if b is None or bucket not in ("corroborated", "verified", "minor", "dropped", "disagreed"):
            continue
        b["buckets"][bucket] = b["buckets"].get(bucket, 0) + 1
        # Mark the matching parsed finding, so a reader can trace it.
        for f in b.get("findings") or []:
            if f.get("bucket"):
                continue
            same_file = (f.get("file") or "").split("/")[-1] == str(vf_item.get("file") or "").split("/")[-1]
            if same_file and f.get("line") == vf_item.get("line"):
                f["bucket"] = bucket
                break
    for b in backends:
        if not b["buckets"]:
            b.pop("buckets")


def has_arbitration(verdict):
    return (type(verdict.get("round")) is int and verdict["round"] >= 1
            and isinstance(verdict.get("findings"), list))


def summarize_verdict(backends, verdict):
    # The judge groups claims by mechanism, not file/line. Keep those decisions,
    # but compute independence here from the recorded answering model families.
    for key in ARBITRATION_FIELDS:
        verdict.pop(key, None)  # only the collector may supply these counts
    if not has_arbitration(verdict):
        return  # legacy inventories have no machine-readable arbitration summary
    findings = verdict["findings"]
    roles = {"role:" + name for name in ("correctness", "security", "design", "execution")}
    known = FAMILIES - {"openrouter", "other"}
    host = verdict.get("host_family")
    groups, dismissed = {}, []
    severity = {"LOW": 0, "MEDIUM": 1, "HIGH": 2, "CRITICAL": 3}
    for item in findings:
        if not isinstance(item, dict) or type(item.get("n")) is not int:
            continue
        bucket = str(item.get("bucket") or "").lower()
        if bucket == "dropped":
            reason = item.get("reason")
            dismissed.append({"n": item["n"], "reason": reason if isinstance(reason, str) else None})
        if bucket not in ("verified", "corroborated"):
            continue
        group = item.get("group", item["n"])
        if type(group) is not int:
            continue
        author = author_name(item.get("author"))
        if author in roles:
            family = host
        elif author == "role:ponytail":
            family = None  # a verified lens finding can be real, but never independent
        else:
            b = author_backend(backends, author)
            if not b or not b.get("answer_sha256"):
                continue
            family = b["family"]
        level = severity.get(str(item.get("severity")).upper(), 0)
        g = groups.setdefault(group, {"level": level, "families": set()})
        g["level"] = max(g["level"], level)
        if isinstance(family, str) and family in known:
            g["families"].add(family)
    verdict.update(confirmed_high=0, corroborated_medium=0, single_medium=0, dismissed=dismissed)
    for g in groups.values():
        if g["level"] >= severity["HIGH"]:
            verdict["confirmed_high"] += 1
        elif g["level"] == severity["MEDIUM"]:
            key = "corroborated_medium" if len(g["families"]) >= 2 else "single_medium"
            verdict[key] += 1


def collect(run_dir, prefix, jdir):
    prefix_name = os.path.basename(prefix)
    names, secs = roster(prefix)
    if not names:
        return None
    base = os.path.basename(run_dir.rstrip("/"))
    session_id, _, slug = base.partition("--")
    # The prompt the backends were actually sent: the copy ask.sh writes, then
    # the skill's prompt file, then any single *.prompt.md in the run dir.
    prompt_file = prefix + ".prompt"
    if not os.path.isfile(prompt_file):
        cand = os.path.join(run_dir, prefix_name + ".prompt.md")
        if os.path.isfile(cand):
            prompt_file = cand
        else:
            md = [f for f in os.listdir(run_dir) if f.endswith(".prompt.md")]
            prompt_file = os.path.join(run_dir, md[0]) if len(md) == 1 else None
    prompt = read(prompt_file) if prompt_file else None
    run_id = read(prefix + ".run-id").strip() or None
    provenance = read_provenance(run_dir, prefix, run_id)
    digest = provenance.get("diff_sha256")
    dest = os.path.join(jdir, "%s__%s%s" % (base, prefix_name, "__" + digest if digest else ""))
    backends = [collect_backend(run_dir, prefix_name, s, secs) for s in names]
    # The judge's verdict, when the review skill wrote one: fold each finding's
    # bucket into the backend that raised it so --stats can score precision,
    # not just volume. Matching is by author (a backend suffix or the model it
    # ran) plus file+line — a loose join, because the judge rewrites claims.
    vfile, report = prefix_name + ".verdict.json", prefix_name + ".report.md"
    if not run_id and not os.path.lexists(os.path.join(run_dir, vfile)):
        vfile, report = "verdict.json", "report.md"
    verdict = json_object(os.path.join(run_dir, vfile))
    # The patch and the launched roster both matter: two reviews of the same
    # bytes may use different prompts or reviewers.
    if verdict is not None and ((verdict.get("diff_sha256"), verdict.get("run_id")) != (digest, run_id)
                                or (run_id and not has_arbitration(verdict))):
        verdict = None
    judge_files = (vfile, report) if verdict is not None else (report,) if not (digest or run_id) else ()
    files = archive(run_dir, prefix, names, dest, provenance, judge_files, prompt_file)
    if verdict is not None:
        merge_verdict(backends, verdict)
        summarize_verdict(backends, verdict)
    row = {
        "v": 1, "ts": int(time.time()),
        "session": {"id": session_id, "slug": slug},
        "run_dir": run_dir, "prefix": prefix_name, "run_id": run_id,
        "prompt": prompt, "prompt_file": os.path.basename(prompt_file) if prompt_file else None,
        "archive": os.path.relpath(dest, jdir),
        "backends": backends,
        "verdict": verdict,
        "judge_report": report if report in files else None,
        "files": files,
        **{key: provenance.get(key) for key in PROVENANCE_FIELDS},
    }
    return row


def upsert(jdir, row):
    """Re-collecting the same patch updates only that row (legacy hash: null)."""
    path = os.path.join(jdir, INDEX)
    os.makedirs(jdir, exist_ok=True)
    lock_path = os.path.join(jdir, ".lock")
    with open(lock_path, "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        rows = []
        key = (row["run_dir"], row["prefix"], row["diff_sha256"])
        if os.path.isfile(path):
            for line in read_lines(path):
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                if isinstance(r, dict) and (r.get("run_dir"), r.get("prefix"), r.get("diff_sha256")) == key:
                    continue
                rows.append(line)
        rows.append(json.dumps(row, ensure_ascii=False))
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write("\n".join(rows) + "\n")
        os.replace(tmp, path)
        fcntl.flock(lock, fcntl.LOCK_UN)


def median(xs):
    xs = sorted(x for x in xs if isinstance(x, (int, float)))
    n = len(xs)
    return xs[n // 2] if n % 2 else (xs[n // 2 - 1] + xs[n // 2]) / 2 if n else None


def fmt_tokens(t):
    if not t:
        return "-"
    inp = t.get("input"); out = t.get("output"); tot = t.get("total")
    if inp is None and out is None:
        return "%s tot" % _k(tot)
    hit = (t.get("cache_read") or 0)
    base = (t.get("input") or 0) + hit
    pct = " %d%%hit" % (100 * hit / base) if base else ""
    return "%s/%s%s" % (_k(inp), _k(out), pct)


def _k(n):
    if not isinstance(n, (int, float)):
        return "?"
    return "%.1fk" % (n / 1000) if n >= 1000 else str(int(n))


def stats(jdir):
    path = os.path.join(jdir, INDEX)
    if not os.path.isfile(path):
        print("no journal yet: %s" % path)
        return 0
    per = {}
    for line in read_lines(path):
        try:
            row = json.loads(line)
        except ValueError:
            continue
        for b in row.get("backends") or []:
            key = b.get("model") or "%s ?" % b.get("backend")
            e = per.setdefault(key, {"runs": 0, "ok": 0, "fail": 0, "secs": [],
                                     "tokens": [], "find": [], "trains": set(),
                                     "backends": set(), "cost": 0.0, "cost_n": 0,
                                     "cfm": 0, "drp": 0})
            e["runs"] += 1
            e["backends"].add(b.get("backend") or "?")
            bk = b.get("buckets") or {}
            cfm = sum(bk.get(k, 0) for k in ("corroborated", "verified", "minor"))
            drp = sum(bk.get(k, 0) for k in ("dropped", "disagreed"))
            e["cfm"] += cfm; e["drp"] += drp
            if b.get("status") == "ok":
                e["ok"] += 1
                e["find"].append(b.get("findings_count") or 0)
            elif b.get("status") == "failed":
                e["fail"] += 1
            if isinstance(b.get("seconds"), (int, float)):
                e["secs"].append(b["seconds"])
            if b.get("tokens"):
                e["tokens"].append(b["tokens"])
            if isinstance(b.get("cost"), (int, float)):
                e["cost"] += b["cost"]; e["cost_n"] += 1
            for t in b.get("trains") or []:
                e["trains"].add(t.get("verdict"))
    print("%-46s %5s %4s %5s %6s %14s %8s %10s %9s" % (
        "model", "runs", "ok", "fail", "med_s", "tokens in/out", "find/run",
        "cfm/drp", "trains"))
    for model, e in sorted(per.items(), key=lambda kv: -kv[1]["runs"]):
        s = median(e["secs"])
        tok = None
        if e["tokens"]:
            tok = {"input": median([t.get("input") for t in e["tokens"]]),
                   "output": median([t.get("output") for t in e["tokens"]]),
                   "cache_read": median([t.get("cache_read") for t in e["tokens"]]),
                   "total": median([t.get("total") for t in e["tokens"]])}
        fr = median(e["find"])
        tot = e["cfm"] + e["drp"]
        print("%-46s %5d %4d %5d %6s %14s %8s %10s %9s" % (
            model[:46], e["runs"], e["ok"], e["fail"],
            "%ds" % s if s is not None else "-",
            fmt_tokens(tok),
            ("%.1f" % fr) if fr is not None else "-",
            ("%d/%d %d%%" % (e["cfm"], e["drp"], 100 * e["cfm"] / tot)) if tot else "-",
            "/".join(sorted(e["trains"])) or "-"))
    print("\n%d journal rows, index: %s" % (
        sum(1 for l in read_lines(path) if l.strip()), path))
    print("runs that ended 'failed' count toward fail; 'running' rows are unfinished and not counted as either.")
    return 0


def reparse(jdir):
    """Re-extract findings of every archived answer with the CURRENT parser
    and rewrite the index rows in place. Exists because rows were once written
    by a parser that truncated paths to one letter, and some were parsed from
    answer files a newer run later overwrote — the archive is the best truth
    left. Verdict buckets are re-merged afterwards so the judge's annotations
    survive. Rows whose archived answer is gone keep their findings as they
    are — guessing would be worse than stale."""
    path = os.path.join(jdir, INDEX)
    if not os.path.isfile(path):
        print("no journal yet: %s" % path)
        return 0
    # The whole read-modify-write sits under the same .lock upsert() takes:
    # ask.sh collects into the journal at the end of every run, and a collect
    # finishing mid-reparse must not be overwritten by the older snapshot of
    # the index this rewrite carries.
    lock_path = os.path.join(jdir, ".lock")
    with open(lock_path, "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return _reparse_locked(jdir, path)


def _reparse_locked(jdir, path):
    rows, changed_rows, changed_findings, missing = [], 0, 0, 0
    for line in read_lines(path):
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except ValueError:
            continue
        arch = row.get("archive")
        prefix = row.get("prefix")
        dirty = False
        for b in row.get("backends") or []:
            if b.get("status") != "ok":
                continue
            apath = os.path.join(jdir, arch or "", "%s-%s.txt" % (prefix, b.get("suffix")))
            if not arch or not os.path.isfile(apath):
                missing += 1
                continue
            new = findings(read(apath))
            old = [{"file": f.get("file"), "line": f.get("line"),
                    "severity": f.get("severity"), "claim": f.get("claim")}
                   for f in b.get("findings") or []]
            if new != old:
                changed_findings += abs(len(new) - len(old)) or 1
                b["findings"] = new
                b["findings_count"] = len(new)
                dirty = True
        backs = row.get("backends") or []
        if row.get("verdict"):
            # merge_verdict never overwrites a finding's existing bucket, so
            # the stale ones have to go before the re-merge — they were joined
            # against the pre-reparse findings.
            for b in backs:
                for f in b.get("findings") or []:
                    f.pop("bucket", None)
            merge_verdict(backs, row["verdict"])
        if dirty:
            changed_rows += 1
        rows.append(json.dumps(row, ensure_ascii=False))
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(rows) + "\n")
    os.replace(tmp, path)
    print("reparse: %d rows rewritten, %d of them changed (%d findings affected), %d archived answers missing" % (
        len(rows), changed_rows, changed_findings, missing))
    return 0


@contextmanager
def prefix_lock(prefix, owner):
    # Same atomic noclobber lock as ask.sh. The launching process already holds
    # it during automatic collect; a manual collector owns it through upsert.
    lock = prefix + ".lock"
    if owner:
        if read(lock).strip() != owner or not pid_alive(owner):
            raise ValueError("ask.sh no longer owns " + lock)
        yield
        return
    fd = os.open(lock, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    try:
        with os.fdopen(fd, "w") as f:
            print(os.getpid(), file=f)
        yield
    finally:
        os.unlink(lock)


def main(argv):
    args = argv[1:]
    jdir = journal_dir()
    if "--journal" in args:
        i = args.index("--journal")
        jdir = args[i + 1]
        del args[i:i + 2]
    if not args or args[0] in ("-h", "--help"):
        print(__doc__)
        return 0
    if args[0] == "--path":
        print(jdir)
        return 0
    if args[0] == "--stats":
        return stats(jdir)
    if args[0] == "--reparse":
        return reparse(jdir)
    if args[0] == "--capture-provenance":  # ask.sh internal, while holding the prefix lock
        try:
            capture_provenance(*args[1:])
        except (OSError, ValueError, TypeError) as e:
            print("journal: provenance unavailable: %s" % e, file=sys.stderr)
            return 2
        return 0
    run_dir = os.path.abspath(args[0])
    prefix_only = None
    if "--prefix" in args:
        i = args.index("--prefix")
        prefix_only = args[i + 1]
    if not os.path.isdir(run_dir):
        sys.stderr.write("journal.py: not a run dir: %s\n" % run_dir)
        return 2
    prefixes = [prefix_only] if prefix_only else \
        [f[:-4] for f in os.listdir(run_dir) if f.endswith(".run")]
    owner = args[args.index("--lock-owner") + 1] if prefix_only and "--lock-owner" in args else None
    n = rc = 0
    for p in prefixes:
        prefix = os.path.join(run_dir, p)
        try:
            with prefix_lock(prefix, owner):
                row = collect(run_dir, prefix, jdir)
                if row is not None:
                    upsert(jdir, row)
                    n += 1
        except (OSError, ValueError) as e:
            print("journal: %s: %s" % (p, e), file=sys.stderr)
            rc = 2
    print("journal: %d run(s) recorded -> %s" % (n, jdir))
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
