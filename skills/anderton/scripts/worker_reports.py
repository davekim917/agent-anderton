"""How a worker's report reads, whichever runtime wrote it: claude-worker.py and codex-worker.py share this."""

import re

REPORT_KINDS = ("RESULT", "QUESTION", "BLOCKED", "ANSWER")
# What the Anderton is shown of a report when it arrives.
SHOWN_CHARACTERS = 2000


def report_text(text):
    # A rule line opening the message is formatting; any other line break ends what the kind can open with, so a fenced
    # block's first line is never one.
    return re.sub(r"\A-{3,}[ \t]*\r?\n\s*", "", text.strip()).lstrip(" \t*_#>`-")


def kind_of(text, kinds=REPORT_KINDS):
    """The kind report_text's output opens with, when text follows it (formatting alone is none), else None."""
    match = re.match(rf"({'|'.join(kinds)}):[\s*_#>`~-]*[^\s*_#>`~-]", text)
    return match.group(1) if match else None


def report_kind(text, kinds=REPORT_KINDS):
    """The kind a message opens with, normalized once: the parser report-gate.sh, the sweeps and the scans share."""
    return kind_of(report_text(text), kinds)


def shown_report(text, worker):
    """The report as its Anderton first sees it: a long one is cut, and says so."""
    if len(text) <= SHOWN_CHARACTERS:
        return text
    return (f"{text[:SHOWN_CHARACTERS]}\n(cut: {len(text) - SHOWN_CHARACTERS} more characters; "
            f"worker.sh output {worker} prints the worker's latest report whole)")
