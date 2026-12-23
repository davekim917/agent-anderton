"""How a worker's report reads, whichever runtime wrote it: claude-worker.py and codex-worker.py share this."""

import re

REPORT_KINDS = ("RESULT", "QUESTION", "BLOCKED", "ANSWER")
# What one report may take of a wake, which several can share and watch.sh caps in bytes too.
SHOWN_BYTES = 4000


def report_text(text):
    # A rule line opening the message is formatting; any other line break ends what the kind can open with, so a fenced
    # block's first line is never one. "**RESULT**: x" reads as "**RESULT:** x" does. A quote ("> RESULT: x") is someone
    # else's report, not one.
    text = re.sub(r"\A-{3,}[ \t]*\r?\n\s*", "", text.strip()).lstrip(" \t*_#`-")
    return re.sub(r"\A([A-Z]+)([*_`]+):", r"\1:\2", text)


def kind_of(text, kinds=REPORT_KINDS):
    """The kind report_text's output opens with, when text follows it (formatting alone is none), else None."""
    match = re.match(rf"({'|'.join(kinds)}):[\s*_#>`~-]*[^\s*_#>`~-]", text)
    return match.group(1) if match else None


def report_kind(text, kinds=REPORT_KINDS):
    """The kind a message opens with, normalized once: the parser report-gate.sh, the sweeps and the scans share."""
    return kind_of(report_text(text), kinds)


def shown_report(text, worker):
    whole = text.encode("utf-8", "replace")
    if len(whole) <= SHOWN_BYTES:
        return text
    return f"{whole[:SHOWN_BYTES].decode('utf-8', 'ignore')}\n(cut; worker.sh output {worker} prints all of it)"
