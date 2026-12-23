"""How a worker's report reads, whichever runtime wrote it: claude-worker.py and codex-worker.py share this."""

import re

REPORT_KINDS = ("RESULT", "QUESTION", "BLOCKED", "ANSWER")


def report_text(text):
    # A rule line opening the message is formatting; any other line break ends what the kind can open with, so a fenced
    # block's first line is never one. "**RESULT**: x" reads as "**RESULT:** x" does.
    text = re.sub(r"\A-{3,}[ \t]*\r?\n\s*", "", text.strip()).lstrip(" \t*_#>`-")
    return re.sub(r"\A([A-Z]+)([*_`]+):", r"\1:\2", text)


def kind_of(text, kinds=REPORT_KINDS):
    """The kind report_text's output opens with, when text follows it (formatting alone is none), else None."""
    match = re.match(rf"({'|'.join(kinds)}):[\s*_#>`~-]*[^\s*_#>`~-]", text)
    return match.group(1) if match else None


def report_kind(text, kinds=REPORT_KINDS):
    """The kind a message opens with, normalized once: the parser report-gate.sh, the sweeps and the scans share."""
    return kind_of(report_text(text), kinds)
