#!/usr/bin/env bash
#
# Distil a Claude Code session transcript down to the conversation itself.
#
#   distill-transcript.sh <transcript.jsonl> [out.md]
#
# Prints `turns=<n> bytes=<n> src_bytes=<n> out=<path>`; writes the markdown to
# [out.md], defaulting to a temp file keyed by the transcript's basename.
#
# WHY. A transcript is mostly not conversation. Measured on a real design session:
# 1.71 MB raw, of which ~336 KB thinking, ~265 KB tool results, ~137 KB tool-call
# parameters and ~190 KB harness bookkeeping (attachments, mode/system entries) —
# leaving ~138 KB of actual dialogue. Anything that reads a transcript to answer
# "what did they decide" pays 12x for evidence it does not need, and a long design
# session blows a size cap precisely when the check matters most.
#
# WHAT IT KEEPS. Every non-blank `text` block (and bare-string content) from every
# `user` / `assistant` entry, in order, labelled by role. Also the places the
# user speaks outside a text block: feedback typed when rejecting a tool call, AskUserQuestion (the questions with their
# options, and the answer as `USER DECISION`, paired by tool_use id because the
# answer's wording varies) and a message typed mid-turn (a `queued_command`
# attachment with a human origin). Nothing else: a compaction summary only
# restates earlier turns (as if the user said them), so it is kept only when it is
# the sole record. The
# contract that matters is that NO spoken turn is dropped: a verifier that silently
# never read a decision, then reports ALIGNED, is worse than no verifier.
#
# WHY THINKING IS DROPPED — deliberate, not an oversight, even though it is the
# single largest category. It is reasoning the user never saw, and it contains
# positions worked through and discarded before speaking. Feeding it to a
# decisions-verifier invites mismatches against things that were never decided.
# The spoken text is the record.
#
# Fails loud: a missing argument or unreadable file exits non-zero. A malformed
# JSONL line is skipped (transcripts can be truncated mid-write), never fatal.

set -u

die() { printf 'distill-transcript: %s\n' "$1" >&2; exit 1; }

[ "$#" -ge 1 ] || die "usage: distill-transcript.sh <transcript.jsonl> [out.md]"
src="$1"
[ -r "$src" ] || die "cannot read transcript: $src"

if [ "$#" -ge 2 ]; then
    out="$2"
else
    out="${TMPDIR:-/tmp}/distilled-$(basename "$src" .jsonl).md"
fi

command -v python3 >/dev/null 2>&1 || die "python3 is required"

SRC="$src" OUT="$out" python3 <<'PY'
import json, os, re, sys

src, out = os.environ["SRC"], os.environ["OUT"]


def texts(content):
    """Every text block in a content field, whichever shape it takes."""
    if isinstance(content, str):
        return [content]
    if isinstance(content, list):
        return [b.get("text", "") for b in content
                if isinstance(b, dict) and b.get("type") == "text"]
    return []


def asked(block):
    """An AskUserQuestion call as readable text: each question and its options."""
    try:
        lines = []
        for q in block["input"]["questions"]:
            lines.append("[AskUserQuestion] %s" % q.get("question", ""))
            lines += ["  - %s: %s" % (o.get("label", ""), o.get("description", ""))
                      for o in q.get("options") or []]
        return "\n".join(lines)
    except (AttributeError, KeyError, TypeError):   # malformed call: keep it raw
        return "[AskUserQuestion] %s" % json.dumps(block.get("input"))


REJECTED = ("The user doesn't want to proceed with this tool use",
            "Permission for this tool use was denied")


def feedback(block):
    """What the user typed when rejecting a tool call, else ''."""
    text = "\n".join(texts(block.get("content")))
    if not (block.get("is_error") and text.startswith(REJECTED)):
        return ""
    parts = re.split(r"[Tt]he user said:", text, maxsplit=1)
    return parts[1].strip() if len(parts) > 1 else ""


turns = 0
asks = set()                                  # AskUserQuestion tool_use ids


def emit(label, parts):
    global turns
    body = "\n".join(t for t in parts if t.strip())
    if body.strip():                          # else tool-result-only turn: no conversation
        turns += 1
        w.write("\n\n=== %s ===\n%s\n" % (label, body.rstrip()))


try:
    with open(src, errors="replace") as fh, open(out, "w") as w:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                entry = json.loads(line)
            except Exception:
                continue                      # truncated / malformed line: skip, never fatal
            role = entry.get("type")
            if role == "attachment":
                att = entry.get("attachment") or {}
                if (att.get("type") == "queued_command"
                        and (att.get("origin") or {}).get("kind") == "human"):
                    emit("USER", texts(att.get("prompt")))
                continue
            if role not in ("user", "assistant"):
                continue                      # system, mode, bookkeeping
            if entry.get("isCompactSummary") and turns:
                continue                      # restates turns already written
            msg = entry.get("message")
            if not isinstance(msg, dict):
                continue
            content = msg.get("content")
            said, decided, unanswered = texts(content), [], []
            for b in content if isinstance(content, list) else []:
                if not isinstance(b, dict):
                    continue
                if b.get("type") == "tool_use" and b.get("name") == "AskUserQuestion":
                    asks.add(b.get("id"))
                    said.append(asked(b))
                elif b.get("type") == "tool_result":
                    typed = feedback(b)
                    if typed:
                        said.append(typed)
                    elif b.get("tool_use_id") in asks:
                        answer = texts(b.get("content"))
                        silent = b.get("is_error") or "".join(answer).startswith("No response after")
                        (unanswered if silent else decided).extend(answer)
            emit("USER DECISION (AskUserQuestion)", decided)
            emit("ASKUSERQUESTION NOT ANSWERED", unanswered)
            emit(role.upper(), said)
except OSError as e:
    sys.stderr.write("distill-transcript: %s\n" % e)
    sys.exit(1)

print("turns=%d bytes=%d src_bytes=%d out=%s"
      % (turns, os.path.getsize(out), os.path.getsize(src), out))
PY
