#!/usr/bin/env python3
"""Read milestone reports from a Claude worker's native transcript."""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile

from worker_reports import REPORT_KINDS, kind_of, report_kind, report_text, shown_report

NON_CLAUDE = ("codex", "agy")


def transcript_events(worker, strict=False):
    identity = worker.get("claudeSession") or {}
    if "transcript" not in identity:
        return
    transcript = Path(identity["transcript"])
    if transcript.name != f"{identity['id']}.jsonl":
        raise ValueError("Claude worker's transcript identity changed")
    if not transcript.exists():
        return
    with transcript.open() as file:
        for line in file:
            try:
                event = json.loads(line)
            except json.JSONDecodeError:
                if not line.endswith("\n") and not strict:
                    break
                raise ValueError(f"its transcript {transcript} ends in a record that is not complete JSON")
            if event.get("sessionId") != identity["id"] or event.get("isSidechain", False):
                continue
            yield event


def instant(value):
    return datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))

def legacy_launch_matches(worker):
    if not worker.get("spawner"):
        return False
    brief = f'You are a worker the Anderton session "{worker["spawner"]}" started for the task above, in {worker["dir"]}.'
    started = instant(worker["startedAt"])
    # Older tmux launches wrote the record after starting the client in the new window.
    if worker.get("launcher") == "tmux":
        started -= datetime.timedelta(minutes=1)
    for event in transcript_events(worker):
        if event.get("type") != "user":
            continue
        content = event.get("message", {}).get("content")
        if isinstance(content, str):
            return (event.get("cwd") == worker["dir"] and instant(event["timestamp"]) >= started
                    and brief in content.splitlines())
    return False


def native_report_cutoff(worker, claim):
    if claim.get("provider") not in NON_CLAUDE or worker.get("spawnerProvider", "claude") != "claude":
        return None
    previous = claim.get("claudeReportPreviousHolder") or {}
    if "spawnerScope" in worker:
        if worker["spawnerScope"] != claim.get("scope"):
            return None
    elif not previous.get("sessionId") or worker.get("spawnerSession") != previous["sessionId"]:
        return None
    report_since = claim.get("claudeReportSince") or claim.get("claimedAt")
    return instant(report_since) if report_since else None


def legacy_worker_transcript(worker, home, cutoff):
    matches = []
    for path in (home / "projects").glob("*/*.jsonl"):
        if not re.fullmatch(r"[a-zA-Z0-9-]+", path.stem):
            continue
        identity = {"id": path.stem, "transcript": str(path)}
        try:
            if path.stat().st_mtime + 1 >= cutoff.timestamp() and legacy_launch_matches({**worker, "claudeSession": identity}):
                matches.append(identity)
        except (OSError, KeyError, TypeError, ValueError):
            continue
    return matches[0] if len(matches) == 1 else None


def route_path(routes, session, tool_id):
    if not all(isinstance(value, str) and re.fullmatch(r"[a-zA-Z0-9_-]+", value) for value in (session, tool_id)):
        raise ValueError("Invalid native route identity")
    return routes / session / f"{tool_id}.json"


def route_receipt(worker, claim, to, text):
    if not isinstance(to, str) or not isinstance(text, str):
        raise ValueError("Invalid native report")
    return {
        "worker": worker["name"], "root": claim["root"], "scope": claim.get("scope"),
        "to": to, "digest": hashlib.sha256(text.encode()).hexdigest(),
    }


def record_native_route(worker, claim, routes, hook):
    if claim.get("provider") not in NON_CLAUDE or hook.get("hook_event_name") != "PreToolUse":
        raise ValueError("Native route requires a Codex or agy owner and a SendMessage attempt")
    path = route_path(routes, hook["session_id"], hook["tool_use_id"])
    payload = route_receipt(worker, claim, hook["tool_input"]["to"], hook["tool_input"]["message"])
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump(payload, file)
            file.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def routed_native_report(worker, claim, routes, tool, to, text):
    if routes is None or claim.get("provider") not in NON_CLAUDE:
        return False
    try:
        path = route_path(routes, worker["claudeSession"]["id"], tool)
        return json.loads(path.read_text()) == route_receipt(worker, claim, to, text)
    except FileNotFoundError:
        return False


def reports_and_replies(worker, claim=None, routes=None):
    turn = None
    cutoff = native_report_cutoff(worker, claim) if claim else None
    previous = (claim or {}).get("claudeReportPreviousHolder") or {}
    old_pid = previous.get("pid") if worker.get("spawnerSession") == previous.get("sessionId") else None
    earlier_sends = {}
    delivered = set()
    for event in transcript_events(worker):
        if event.get("type") == "user" and not event.get("isMeta"):
            content = event.get("message", {}).get("content", "")
            if isinstance(content, str) or (isinstance(content, list) and
                                            any(block["type"] != "tool_result" for block in content)):
                turn = event.get("uuid")
                earlier_sends.clear()
                delivered.clear()
            result = event.get("toolUseResult")
            if (cutoff is not None and earlier_sends and isinstance(content, list) and isinstance(result, dict)
                and result.get("success") is True and instant(event["timestamp"]) < cutoff):
                for block in content:
                    tool_id = block.get("tool_use_id")
                    if tool_id in earlier_sends and not block.get("is_error"):
                        delivered.add(earlier_sends[tool_id])
        if event.get("type") != "assistant":
            continue
        message = event["message"]
        event_id, timestamp = event["uuid"], event["timestamp"]
        if message.get("stop_reason") == "end_turn":
            text = "\n".join(block["text"] for block in message["content"] if block["type"] == "text")
            yield event_id, timestamp, text, False, turn, report_text(text) not in delivered
        for block in message["content"]:
            if block["type"] != "tool_use" or block.get("name") != "SendMessage":
                continue
            args = block.get("input", {})
            to, text = args.get("to"), args.get("message")
            if not isinstance(to, str) or not isinstance(text, str):
                continue
            if old_pid and cutoff is not None and instant(timestamp) < cutoff and to.startswith("uds:") and to.endswith(f"/{old_pid}.sock"):
                earlier_sends[block["id"]] = report_text(text)
            routed = routed_native_report(worker, claim, routes, block["id"], to, text)
            yield f'{event_id}:{block["id"]}', timestamp, text, True, turn, routed


def sweep(worker, claim, routes):
    for identity in worker.get("claudePreviousSessions", []):
        if Path(identity["transcript"]).is_file():
            sweep_transcript({**worker, "claudeSession": identity}, claim, routes)
    sweep_transcript(worker, claim, routes)


def sweep_transcript(worker, claim, routes):
    identity = worker.get("claudeSession") or {}
    if "id" not in identity:
        return
    bookmark = f"claude-{identity['id']}.json"
    previous = Path(os.environ["ANDERTON_PROBE_STATE"]) / bookmark
    stage = Path(os.environ["ANDERTON_PROBE_STAGE"]) / bookmark
    checkpoint = json.loads(previous.read_text()) if previous.exists() else None
    passed_checkpoint = checkpoint is None
    started = instant(worker["startedAt"])
    latest = checkpoint
    native = set()
    last_turn = None
    for event_id, timestamp, text, sent, turn, eligible in reports_and_replies(worker, claim, routes):
        if turn != last_turn:
            native.clear()
            last_turn = turn
        if event_id == checkpoint:
            passed_checkpoint = True
        if timestamp and instant(timestamp) < started:
            continue
        if not eligible:
            continue
        text = report_text(text)
        duplicate = text in native
        if sent and kind_of(text):
            native.add(text)
        if event_id == checkpoint:
            continue
        if not passed_checkpoint:
            continue
        latest = event_id
        if kind_of(text) and not duplicate:
            print(f"{worker['name']} (Claude {identity['id']}) report:\n{shown_report(text, worker['name'])}")
    if not passed_checkpoint:
        raise ValueError("Claude transcript no longer contains its report bookmark")
    if latest is not None and latest != checkpoint:
        stage.write_text(json.dumps(latest) + "\n")


def transcript_contains_notice(worker, marker):
    for event in transcript_events(worker):
        if event.get("type") == "queue-operation" and event.get("operation") == "enqueue":
            if marker in str(event.get("content", "")):
                return True
        if event.get("type") != "user" or (event.get("origin") or {}).get("kind") != "task-notification":
            continue
        content = event.get("message", {}).get("content", "")
        if isinstance(content, str) and marker in content:
            return True
    return False


def acknowledged(worker):
    direction = worker.get("claudeDirection") or {}
    return (bool(direction.get("attemptedAt"))
            and transcript_contains_notice(worker, f"Direction {direction['id']} from your Anderton."))


# Claude Code wraps a cross-session message so when the transcript entry carries no origin.
WRAPPED_PEER = re.compile(r'^Another Claude session sent a message:\s*<cross-session-message from="(?P<sender>[^"]*)"'
                          r'(?: from-name="(?P<name>[^"]*)")?[^>]*>\s*(?P<body>[\s\S]*?)(?:</cross-session-message>|$)')
# What Claude Code writes as a user entry without a person having written it: a shell command's output (its input line
# is the person's), the marker an interruption leaves, a deferred tool's load.
INJECTED = ("<bash-stdout>", "<bash-stderr>", "<local-command-stdout>", "<local-command-stderr>", "<local-command-caveat>",
            "[Request interrupted by user", "Tool loaded.")
# A sub-agent's hand-back and an agent-team teammate's message are the worker's own helpers answering it.
DELEGATED = re.compile(r"^(Another Claude session sent a message:\s*)?<(agent-message|teammate-message)[ >]")
# The wrappers waiting.sh also strips before it judges a user entry a person's.
HARNESS_WRAPPER = re.compile(r"<(?P<t>task-notification|system|system-reminder|local-command-stdout|local-command-caveat)>"
                             r"[\s\S]*?</(?P=t)>")
SOCKET_PID = re.compile(r"^uds:.*/(\d+)\.sock$")
# The notice worker.sh's direction reaches a Claude worker as.
ANDERTON_DIRECTION = re.compile(r"Direction \S+ from your Anderton\.")


class Unreadable(ValueError):
    pass


def first_line(text):
    for line in text.splitlines():
        line = line.strip()
        if line:
            return line[:200]
    return "(no text)"


def entry_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(block.get("text", "") for block in content
                         if isinstance(block, dict) and block.get("type") == "text")
    return ""


class Anderton:
    """The worker's own Anderton, as its record knows it: the name it reports to, and the processes the record's
    spawner session ran as, or the sessions that have held its claim since (names is what they were called). A message
    counts as its own only by the sending process Claude Code verified, never by a display name."""

    def __init__(self, name, processes, names=()):
        self.name = name
        self.names = {called for called in (name, *names) if called}
        self.processes = {str(pid): start for pid, start in processes if pid}

    def sent(self, pid, start):
        if not pid or str(pid) not in self.processes:
            return False
        known = self.processes[str(pid)]
        return known is None or start is None or str(known) == str(start)

    def addressed(self, to):
        if not isinstance(to, str):
            return False
        if to in self.names:
            return True
        match = SOCKET_PID.match(to)
        return bool(match and match.group(1) in self.processes)


def inbound_message(origin, text, meta, anderton, launch, include_anderton=False):
    """(sender, text) for a message someone other than the worker's own Anderton sent it, else None; with
    include_anderton, the Anderton's own messages and directions too. Where the entry came from decides first: a
    person's entry counts whatever it says, except the launch brief itself."""
    kind = origin.get("kind")
    if kind == "human":
        if launch.pop("brief", None) and launch["line"] in text.splitlines():
            return None
        return "the user", text
    if kind == "task-notification" and include_anderton:
        direction = ANDERTON_DIRECTION.search(text)
        return (anderton.name or "its Anderton", text[direction.start():]) if direction else None
    if kind in {"task-notification", "auto-continuation"}:
        return None
    bare = HARNESS_WRAPPER.sub("", text).strip()
    if DELEGATED.match(bare):
        return None
    if kind == "peer":
        if origin.get("handback"):
            return None
        body = origin.get("body")
        if not isinstance(body, str):
            wrapped = WRAPPED_PEER.match(text.strip())
            body = wrapped.group("body") if wrapped else text
        if anderton.sent(origin.get("verifiedPeerPid"), origin.get("verifiedPeerProcStart")):
            return (anderton.name or "its Anderton", body) if include_anderton else None
        return origin.get("name") or origin.get("from") or "another session", body
    if kind is not None:
        return None if meta else (f"an unrecognised {kind} entry", text)
    if meta or not bare or bare.startswith(INJECTED):
        return None
    if launch.pop("brief", None) and launch["line"] in text.splitlines():
        return None
    wrapped = WRAPPED_PEER.match(bare)
    if wrapped:
        # No origin: Claude Code verified no sender, so not even the Anderton's name in it is taken on trust.
        return wrapped.group("name") or wrapped.group("sender"), wrapped.group("body")
    return "the user", text


def replayed(seen, event, text):
    """True for a message Claude Code appended again under a new entry id: it keeps the time it first arrived."""
    key = (event.get("timestamp"), text)
    if key in seen["messages"]:
        return True
    seen["messages"].add(key)
    return False


def delivered(event, block):
    """True only on evidence the send arrived: SendMessage's result says success."""
    if block.get("is_error"):
        return False
    result = event.get("toolUseResult")
    if isinstance(result, dict) and "success" in result:
        return result["success"] is True
    content = json.dumps(block.get("content"))
    if re.search(r'\\*"success\\*"\s*:\s*false', content):
        return False
    return bool(re.search(r'\\*"success\\*"\s*:\s*true', content))


def scan_inbound(events, anderton, launch, final_replies_report, held, seen, role_sends=frozenset(), kinds=("RESULT",),
                 include_anderton=False, report=None, any_send=False):
    """Walks one transcript in order, keeping in held the messages that arrived since the worker's last report: a message
    it delivered to its Anderton, or under a Codex Anderton, which reads its final replies, a reply, either one of kinds
    (a RESULT: unless told otherwise). A question, a block or an answer is not one: the worker is not done. Nor is a
    send report-gate.sh recorded in role_sends, made while the session held an Anderton role: that is one Anderton's
    message to another. When report is a dict, the last report is kept in it: its time, kind and first line.
    An entry, or a tool call, Claude Code appends again (a resumed or forked session) counts once, where it first
    appeared. With any_send, the worker's last tagged line decides by its sending alone, whoever it went to and whether
    or not it arrived (report-gate.sh holds one for an Anderton that reads transcripts)."""
    sends = {}
    latest = None
    for event in events:
        if event.get("uuid"):
            if event["uuid"] in seen["entries"]:
                continue
            seen["entries"].add(event["uuid"])
        latest = event.get("timestamp") or latest
        kind = event.get("type")
        if kind == "assistant":
            message = event.get("message") or {}
            for block in message.get("content") or []:
                if block.get("type") == "tool_use" and block.get("name") == "SendMessage":
                    if block.get("id") in seen["tools"]:
                        continue
                    seen["tools"].add(block.get("id"))
                    args = block.get("input") or {}
                    if block.get("id") not in role_sends and isinstance(args.get("message"), str) and \
                            report_kind(args["message"]) and (any_send or anderton.addressed(args.get("to"))):
                        if any_send:
                            note_report(report, event, args["message"], kinds, held)
                        else:
                            sends[block.get("id")] = args["message"]
            reply = entry_text(message.get("content"))
            if final_replies_report and message.get("stop_reason") == "end_turn" and report_kind(reply):
                note_report(report, event, reply, kinds, held)
            continue
        if kind == "queue-operation" and include_anderton:
            # A direction queued for the worker's next turn is sent to it even before that turn reads it.
            queued = str(event.get("content", ""))
            direction = ANDERTON_DIRECTION.search(queued) if event.get("operation") == "enqueue" else None
            found = (anderton.name or "its Anderton", queued[direction.start():]) if direction else None
        elif kind == "attachment":
            attachment = event.get("attachment") or {}
            if attachment.get("type") != "queued_command":
                continue
            prompt = attachment.get("prompt")
            text = prompt if isinstance(prompt, str) else entry_text(prompt)
            if replayed(seen, event, text):
                continue
            found = inbound_message(attachment.get("origin") or {}, text, False, anderton, launch, include_anderton)
        elif kind == "user":
            content = (event.get("message") or {}).get("content", "")
            if isinstance(content, list):
                for block in content:
                    if not isinstance(block, dict) or block.get("type") != "tool_result":
                        continue
                    sent = sends.pop(block.get("tool_use_id"), None)
                    if sent and delivered(event, block):
                        note_report(report, event, sent, kinds, held)
                if all(isinstance(block, dict) and block.get("type") == "tool_result" for block in content):
                    continue
            if event.get("isCompactSummary") or replayed(seen, event, entry_text(content)):
                continue
            found = inbound_message(event.get("origin") or {}, entry_text(content), bool(event.get("isMeta")), anderton, launch,
                                    include_anderton)
        else:
            continue
        if found:
            held.append({"at": event.get("timestamp"), "from": found[0], "line": first_line(found[1])})
    return latest


def open_items(text):
    """What a RESULT: says is still open, from its last Open: line on, or None when it does not say."""
    raw = text.splitlines()
    lines = [line.strip().lstrip("*_#>`-+ ").replace("**", "") for line in raw]
    starts = [number for number, line in enumerate(lines) if re.match(r"open\s*:", line, re.IGNORECASE)]
    if not starts:
        return None
    first, after = lines[starts[-1]].partition(":")[2].strip(), range(starts[-1] + 1, len(lines))
    if re.fullmatch(r"none\.?", first, re.IGNORECASE):
        # A closing line may follow; a list item says otherwise.
        return [lines[number] for number in after if re.match(r"\s*([-+*•]|\d+[.)])\s", raw[number])]
    items = [line for line in [first, *(lines[number] for number in after)] if line]
    return [] if len(items) == 1 and re.fullmatch(r"none\.?", items[0], re.IGNORECASE) else items or None


def note_report(report, event, text, kinds, held):
    """A report of one of kinds ends what held keeps, and becomes the last report; any other (a question, a block)
    leaves the worker waiting, so it has no last report until its next one."""
    kind = report_kind(text)
    if report is not None and kind == "RESULT":
        report["open"] = {"items": open_items(text)}
    if kind in kinds:
        held.clear()
        if report is not None:
            report.update({"at": event.get("timestamp"), "kind": kind, "line": first_line(report_text(text))})
    elif report is not None:
        for key in ("at", "kind", "line"):
            report.pop(key, None)


def worker_identities(worker, home):
    identities = list(worker.get("claudePreviousSessions") or [])
    if worker.get("claudeSession"):
        identities.append(worker["claudeSession"])
    # An adopted session was started by nobody here: its record names it as it was then.
    launch = worker.get("claudeLaunchId") or (worker.get("sessionId") if worker.get("adopted") else None)
    if not identities and launch:
        if not re.fullmatch(r"[a-zA-Z0-9-]+", launch):
            raise Unreadable("the record's launch id is not a session id")
        found = sorted((home / "projects").glob(f"*/{launch}.jsonl"))
        identities = [{"id": launch, "transcript": str(path)} for path in found[:1]] if len(found) == 1 else []
    if not identities and worker.get("dir") and worker.get("spawner"):
        # A record from before launch ids: the one transcript whose brief names this worker and its worktree.
        legacy = {"startedAt": "1970-01-01T00:00:00Z", **worker}
        found = legacy_worker_transcript(legacy, home, instant(legacy["startedAt"]))
        identities = [found] if found else []
    if not identities:
        raise Unreadable("its record names no transcript, and none was found for its launch")
    for identity in identities:
        if not identity.get("id") or not identity.get("transcript"):
            raise Unreadable("its record names a session without its transcript")
        if not Path(identity["transcript"]).is_file():
            raise Unreadable(f"its transcript {identity['transcript']} is missing")
    return identities


def anderton_of(worker, home):
    """The processes the record's spawner session ran as, from Claude Code's registry of sessions, and those of every
    session that has held the claim it started this worker under, which its conversation took along as it moved."""
    processes, names = [], []
    claim_id = worker.get("spawnerClaimId")
    for path in (home / "anderton").glob("*.json") if claim_id else ():
        try:
            claim = json.loads(path.read_text())
            if claim.get("claimId") == claim_id:
                for holder in [*(claim.get("heldBefore") or []), claim]:
                    processes.append((holder.get("pid"), holder.get("procStart")))
                    names.append(holder.get("name"))
        except (OSError, ValueError, AttributeError):
            continue
    spawner_session = worker.get("spawnerSession")
    if spawner_session:
        for entry in (home / "sessions").glob("*.json"):
            try:
                registered = json.loads(entry.read_text())
            except (OSError, ValueError):
                continue
            if registered.get("sessionId") == spawner_session:
                processes.append((registered.get("pid") or entry.stem, registered.get("procStart")))
    return Anderton(worker.get("spawner"), processes, names)


def reviewed_instant(value):
    """The instant a --reviewed-through value names: ISO-8601 with a zone, and not in the future."""
    if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d(:\d\d(\.\d+)?)?(Z|[+-]\d\d:\d\d)", value or ""):
        raise ValueError(f"--reviewed-through takes an ISO-8601 time with its zone, such as 2026-01-31T14:05:00Z, not '{value}'")
    at = instant(value)
    if at > datetime.datetime.now(datetime.timezone.utc):
        raise ValueError(f"--reviewed-through {value} is in the future: it can only confirm what has already arrived")
    return at


def unreviewed(held, through, latest):
    """The held messages after through. One without a time takes the transcript's latest, so a review through then
    covers it."""
    kept = []
    for message in held:
        message["at"] = message["at"] or latest
        if through is None or message["at"] is None or instant(message["at"]) > through:
            kept.append(message)
    return kept


def role_sends(home, session):
    """The SendMessage tool ids report-gate.sh recorded for session as sent while it held an Anderton role."""
    folder = home / "anderton" / "role-sends" / session
    return frozenset(path.name for path in folder.iterdir()) if folder.is_dir() else frozenset()


def inbound_since_report(worker, home, through):
    anderton = anderton_of(worker, home)
    launch = {"brief": True, "line": f'You are a worker the Anderton session "{worker.get("spawner")}" started for the task '
                                     f'above, in {worker.get("dir")}.'}
    final_replies_report = worker.get("reportTransport") == "transcript" or worker.get("spawnerProvider") in NON_CLAUDE
    held = []
    seen = {"entries": set(), "tools": set(), "messages": set()}
    latest = None
    for identity in worker_identities(worker, home):
        latest = scan_inbound(transcript_events({**worker, "claudeSession": identity}, strict=True), anderton, launch,
                              final_replies_report, held, seen, role_sends(home, identity["id"])) or latest
    return unreviewed(held, through, latest)

def finished_state(worker, home):
    """The worker's last RESULT: or ANSWER: to its Anderton, what its last RESULT: left open (null without one), the
    messages anyone sent it since that report (its Anderton included), and the time of its transcripts' newest entry."""
    anderton = anderton_of(worker, home)
    launch = {"brief": True, "line": f'You are a worker the Anderton session "{worker.get("spawner")}" started for the task '
                                     f'above, in {worker.get("dir")}.'}
    # A final reply counts as well as a send: an Anderton that took the worker over may read its final replies.
    final_replies_report = True
    held, report = [], {}
    seen = {"entries": set(), "tools": set(), "messages": set()}
    latest = None
    for identity in worker_identities(worker, home):
        latest = scan_inbound(transcript_events({**worker, "claudeSession": identity}, strict=True), anderton, launch,
                              final_replies_report, held, seen, role_sends(home, identity["id"]), ("RESULT", "ANSWER"),
                              True, report, True) or latest
    left_open = report.pop("open", None)
    return {"report": report or None, "open": left_open, "after": held, "latest": latest}

def cached_finished_state(record, home, cache_in, cache_out):
    """finished_state, reused from cache_in while the record, its transcripts and its Anderton's processes are unchanged:
    the watch asks every minute, and a long transcript takes seconds to read."""
    raw = record.read_bytes()
    worker = json.loads(raw)
    stats = []
    for identity in worker_identities(worker, home):
        info = Path(identity["transcript"]).stat()
        stats.append([identity["transcript"], info.st_mtime_ns, info.st_size])
    anderton = anderton_of(worker, home)
    signature = hashlib.sha256(json.dumps([raw.decode("utf-8", "replace"), stats, anderton.processes, sorted(anderton.names)],
                                          default=str).encode()).hexdigest()
    if cache_in:
        try:
            cached = json.loads(cache_in.read_text())
            if cached.get("signature") == signature and "open" in (cached.get("state") or {}):
                return cached["state"]
        except (OSError, ValueError, AttributeError):
            pass
    state = finished_state(worker, home)
    if cache_out:
        cache_out.write_text(json.dumps({"signature": signature, "state": state}) + "\n")
    return state


TURN_END = re.compile(rb'"stop_reason"\s*:\s*"(?:end_turn|stop_sequence)"|\[Request interrupted')
TURN_ENTRY = re.compile(rb'"type"\s*:\s*"(?:user|assistant)"')
META_ENTRY = re.compile(rb'"isMeta"\s*:\s*true')
# The watch shows a probe's first 6,000 bytes: the notices of one run stay well inside that.
NOTICE_BUDGET = 5000


def turn_ended(line):
    """True when a transcript line ends its turn: a final reply rather than a tool call, or an interruption."""
    if not TURN_END.search(line):
        return False
    try:
        entry = json.loads(line)
    except ValueError:
        return False
    message = entry.get("message") if isinstance(entry, dict) else None
    if not isinstance(message, dict):
        return False
    content = message.get("content")
    blocks = [block for block in content if isinstance(block, dict)] if isinstance(content, list) else []
    if entry.get("type") == "assistant":
        return (message.get("stop_reason") in ("end_turn", "stop_sequence")
                and not any(block.get("type") == "tool_use" for block in blocks))
    if entry.get("type") == "user":
        text = content if isinstance(content, str) else " ".join(
            str(block.get("text", "")) for block in blocks if block.get("type") == "text")
        return text.lstrip().startswith("[Request interrupted")
    return False


def turn_entry(line):
    """The timestamp of a line that can open a turn: a user or assistant entry that is not harness metadata."""
    if not opens_turn(line):
        return None
    try:
        entry = json.loads(line)
    except ValueError:
        return None
    if not isinstance(entry, dict) or entry.get("type") not in ("user", "assistant") or entry.get("isMeta"):
        return None
    stamp = entry.get("timestamp")
    return stamp if isinstance(stamp, str) and stamp else None


def opens_turn(line):
    return bool(TURN_ENTRY.search(line)) and not META_ENTRY.search(line)


def current_run_start(path):
    """When the turn a sub-agent transcript is in now started, or None when its last turn has ended. Read from the end
    and only as far back as the last turn's end, so a long transcript costs a long current turn at most. Quotes inside
    a JSON string are escaped, so the byte patterns match only an entry's own fields."""
    with open(path, "rb") as handle:
        handle.seek(0, os.SEEK_END)
        position, tail, earliest = handle.tell(), b"", None
        while True:
            if position == 0:
                lines, tail = [tail], b""
            else:
                step = min(position, 1 << 20)
                position -= step
                handle.seek(position)
                lines = (handle.read(step) + tail).split(b"\n")
                tail = lines.pop(0)
            for line in reversed(lines):
                if not line.strip():
                    continue
                if turn_ended(line):
                    return turn_entry(earliest) if earliest else None
                if opens_turn(line) and turn_entry(line):
                    earliest = line
            if position == 0 and not tail:
                break
    return turn_entry(earliest) if earliest else None


def long_subagents(directory, limit, state, stage, now=None):
    """Prints each sub-agent of a session that has been in one turn for limit seconds or more, once per turn: a turn
    told is bookmarked in state, and staged for it when it is new. Only as many notices as fit NOTICE_BUDGET a run, so
    every one staged reaches the holder's wake; the rest are told on a later run. A transcript left unwritten for an hour is read as a sub-agent that
    ended without a final entry (a crash, or a session that exited), not one at work. One that cannot be read is
    skipped, never the rest."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    spent = 0
    for path in sorted(Path(directory).glob("agent-*.jsonl")):
        try:
            if now.timestamp() - path.stat().st_mtime > 3600:
                continue
            try:
                meta = json.loads(path.with_suffix(".meta.json").read_text())
            except (OSError, ValueError):
                meta = {}
            if not isinstance(meta, dict):
                meta = {}
            if meta.get("finished") is True:
                continue
            started = current_run_start(path)
            if not started:
                continue
            seconds = (now - instant(started)).total_seconds()
            if seconds < limit:
                continue
            bookmark = path.stem
            told = state / bookmark if state else None
            if told and told.is_file() and told.read_text().strip() == started:
                continue
        except (OSError, ValueError, TypeError, AttributeError):
            continue
        # A sidecar's JSON can carry an unpaired surrogate, which UTF-8 cannot encode.
        name = str(meta.get("name") or meta.get("description") or bookmark)[:120].encode("utf-8", "replace").decode("utf-8")
        notice = (f'Sub-agent "{name}" has run {int(seconds // 60)} minutes in this session, since {started}. Let it'
                  " finish its current change, then send the rest of its work to a spawn.sh worker.")
        if spent + len(notice.encode()) + 1 > NOTICE_BUDGET:
            continue
        spent += len(notice.encode()) + 1
        print(notice)
        if stage:
            (stage / bookmark).write_text(started + "\n")


def continued_in(path):
    """The session a transcript's conversation went on in and when it was moved, or None. Claude Code writes that record
    as it moves a conversation into the background; /fork, which leaves it where it is, writes none. A user or assistant
    entry after it says that the conversation was used here again since. A line that cannot be read raises ValueError."""
    with open(path, "rb") as handle:
        handle.seek(0, os.SEEK_END)
        position, tail = handle.tell(), b""
        while position or tail:
            step = min(position, 1 << 16)
            position -= step
            handle.seek(position)
            lines = (handle.read(step) + tail).split(b"\n")
            tail = lines.pop(0) if position else b""
            for line in reversed(lines):
                if not line.strip():
                    continue
                entry = json.loads(line)
                kind = entry.get("type") if isinstance(entry, dict) else None
                if kind in ("user", "assistant"):
                    return None
                # A copied transcript brings the records of the one it was copied from.
                if kind == "continued-in" and entry.get("sessionId") == Path(path).stem:
                    return entry["continuedInSessionId"], entry["timestamp"]
    return None


def moves_after(claim):
    """The time a move must be later than to take this claim along. One an earlier version made says only in which second."""
    return instant(claim["movesAfter"]) if claim.get("movesAfter") else instant(claim["claimedAt"]) + datetime.timedelta(seconds=1)


def continuation(home, held, session, since):
    """When the conversation of session held, over as many moves as it made and the first of them after since, was moved
    into session, where it still is; None when it was not, has moved on from there, or that cannot be told."""
    name, seen, moved, first = held, {held}, None, None
    try:
        while True:
            if not re.fullmatch(r"[A-Za-z0-9-]+", name):
                return None
            found = list((home / "projects").glob(f"*/{name}.jsonl"))
            if len(found) > 1:
                return None
            onward = continued_in(found[0]) if found else None
            if not onward:
                return moved if name == session and moved and first > since else None
            name, moved = onward
            first = first or instant(moved)
            if name in seen:
                return None
            seen.add(name)
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return None


def continued_claims(home, session, claims):
    """Those of the claim files whose holder's conversation went on in session. The registry names the session its process
    runs now, which after /clear is not the one the claim records."""
    for path in claims:
        try:
            claim = json.loads(path.read_text())
            held = {claim.get("sessionId")}
            entry = home / "sessions" / f"{claim.get('pid')}.json"
            if entry.is_file():
                held.add(json.loads(entry.read_text()).get("sessionId"))
            since = moves_after(claim)
            if any(continuation(home, name, session, since) for name in held if name and name != session):
                yield path
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue


def brief_taken(worker, home):
    """Whether the brief spawn.sh sent is a prompt in a transcript of the session it started or one that followed it
    (/clear), whatever arrived before it. The Anderton's name in the brief is not compared: another can take the worker
    over."""
    recorded = [*(worker.get("claudePreviousSessions") or []), worker.get("claudeSession") or {}]
    # The launch first: nearly every brief is there, near the top.
    ids = dict.fromkeys([worker["claudeLaunchId"], *(session["id"] for session in recorded if session.get("id"))])
    if not all(re.fullmatch(r"[a-zA-Z0-9-]+", name) for name in ids):
        raise ValueError("the record names something that is not a session id")
    opens, ends = 'You are a worker the Anderton session "', f'" started for the task above, in {worker["dir"]}.'
    for name in ids:
        for path in (home / "projects").glob(f"*/{name}.jsonl"):
            for event in transcript_events({"claudeSession": {"id": name, "transcript": str(path)}}):
                # A prompt sent while a turn runs is queued first, and an attachment once that turn reads it.
                content = {"user": (event.get("message") or {}).get("content"),
                           "attachment": (event.get("attachment") or {}).get("prompt"),
                           "queue-operation": event.get("operation") == "enqueue" and event.get("content")}.get(event.get("type"))
                if any(line.startswith(opens) and line.endswith(ends) for line in entry_text(content).splitlines()):
                    return True
    return False


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("output", "acknowledged"):
        commands.add_parser(name).add_argument("record", type=Path)
    scan = commands.add_parser("sweep")
    scan.add_argument("record", type=Path)
    scan.add_argument("--claim", type=Path)
    scan.add_argument("--legacy-home", type=Path)
    route = commands.add_parser("record-native-route")
    route.add_argument("record", type=Path)
    route.add_argument("claim", type=Path)
    legacy = commands.add_parser("legacy-launch-matches")
    legacy.add_argument("record", type=Path)
    legacy.add_argument("transcript", type=Path)
    peer = commands.add_parser("peer-received")
    peer.add_argument("transcript", type=Path)
    peer.add_argument("session")
    peer.add_argument("peer")
    inbound = commands.add_parser("inbound-since-report")
    inbound.add_argument("record", type=Path)
    inbound.add_argument("--home", type=Path, required=True)
    inbound.add_argument("--reviewed-through")
    finished = commands.add_parser("finished-state")
    finished.add_argument("record", type=Path)
    finished.add_argument("--home", type=Path, required=True)
    finished.add_argument("--cache-in", type=Path)
    finished.add_argument("--cache-out", type=Path)
    taken = commands.add_parser("brief-taken")
    taken.add_argument("record", type=Path)
    taken.add_argument("--home", type=Path, required=True)
    continues = commands.add_parser("continuation")
    continues.add_argument("home", type=Path)
    continues.add_argument("claim", type=Path)
    continues.add_argument("held")
    continues.add_argument("session")
    claims = commands.add_parser("continued-claims")
    claims.add_argument("home", type=Path)
    claims.add_argument("session")
    claims.add_argument("claims", type=Path, nargs="*")
    reviewed = commands.add_parser("reviewed-time")
    reviewed.add_argument("value")
    long = commands.add_parser("long-subagents")
    long.add_argument("directory", type=Path)
    long.add_argument("limit", type=int)
    commands.add_parser("open-items")
    kind = commands.add_parser("report-kind")
    kind.add_argument("kinds", nargs="?", default="|".join(REPORT_KINDS))
    args = parser.parse_args()
    if args.command == "report-kind":
        kinds = args.kinds.split("|")
        if not all(re.fullmatch(r"[A-Z]+", name) for name in kinds):
            raise ValueError("kinds are upper-case words joined by |")
        text = report_text(sys.stdin.read())
        found = kind_of(text, tuple(kinds))
        if found:
            print(found)
            return 0
        # 4: a kind with nothing after it, which is no report.
        return 4 if re.match(rf"({'|'.join(kinds)}):", text) else 3
    if args.command == "open-items":
        text = sys.stdin.read()
        print(json.dumps({"items": open_items(text)} if text.strip() else None))
        return 0
    if args.command == "long-subagents":
        state, stage = (os.environ.get(name) for name in ("ANDERTON_PROBE_STATE", "ANDERTON_PROBE_STAGE"))
        long_subagents(args.directory, args.limit, Path(state) if state else None, Path(stage) if stage else None)
        return 0
    if args.command == "continuation":
        moved = continuation(args.home, args.held, args.session, moves_after(json.loads(args.claim.read_text())))
        if not moved:
            return 3
        print(moved)
        return 0
    if args.command == "continued-claims":
        for path in continued_claims(args.home, args.session, args.claims):
            print(path)
        return 0
    if args.command == "reviewed-time":
        reviewed_instant(args.value)
        return 0
    if args.command == "inbound-since-report":
        through = reviewed_instant(args.reviewed_through) if args.reviewed_through else None
        worker = json.loads(args.record.read_text())
        held = inbound_since_report(worker, args.home, through)
        print(json.dumps({"messages": held}))
        return 4 if held else 0
    if args.command == "finished-state":
        print(json.dumps(cached_finished_state(args.record, args.home, args.cache_in, args.cache_out)))
        return 0
    if args.command == "peer-received":
        worker = {"claudeSession": {"id": args.session, "transcript": str(args.transcript)}}
        return 0 if transcript_contains_notice(worker, f"Peer message {args.peer} from Anderton ") else 3
    worker = json.loads(args.record.read_text())
    if args.command == "record-native-route":
        claim = json.loads(args.claim.read_text())
        record_native_route(worker, claim, args.claim.parent / "reports/routes", json.load(sys.stdin))
        return 0
    if args.command == "legacy-launch-matches":
        worker["claudeSession"] = {"id": args.transcript.stem, "transcript": str(args.transcript)}
        return 0 if legacy_launch_matches(worker) else 3
    if args.command == "brief-taken":
        return 0 if brief_taken(worker, args.home) else 3
    if args.command == "acknowledged":
        return 0 if acknowledged(worker) else 3
    if args.command == "sweep":
        claim = json.loads(args.claim.read_text()) if args.claim else {}
        if args.legacy_home:
            if claim.get("provider") not in NON_CLAUDE:
                return 0
            cutoff = native_report_cutoff(worker, claim) or instant(worker["startedAt"])
            identity = legacy_worker_transcript(worker, args.legacy_home, cutoff)
            if not identity:
                return 0
            worker["claudeSession"] = identity
        sweep(worker, claim, args.claim.parent / "reports/routes" if args.claim else None)
    else:
        # What the newest turn sent with SendMessage, which its final reply need not repeat, then that reply.
        last, messages, newest = None, [], None
        for _, _, text, sent, turn, _ in reports_and_replies(worker):
            if turn != newest:
                messages, newest = [], turn
            if sent:
                messages.append(text)
                last = None
            else:
                last = text
        if last is None and not messages:
            raise ValueError("No verified final reply for this Claude worker")
        for text in messages:
            print(f"Claude session {worker['claudeSession']['id']} sent:\n{text}")
        if last is not None:
            print(f"Claude session {worker['claudeSession']['id']} final reply:\n{last}")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, KeyError, ValueError, TypeError) as error:
        print(f"Claude worker: {error}", file=sys.stderr)
        sys.exit(1)
