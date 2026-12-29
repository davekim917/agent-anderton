#!/usr/bin/env python3
"""Cross-runtime PreToolUse command guard driven by $CLAUDE_CONFIG_DIR/anderton/guards.json.

Evaluates shell tool calls from Claude Code, Codex and agy against user-local guard rules
and delegates role verification to check-claim.sh (single canonical claim matcher).
Python 3 stdlib only. Never emits an approval decision; only passes through or denies.
"""

from __future__ import annotations

import json
import os
import posixpath
import re
import shlex
import subprocess
import sys
from pathlib import Path
from typing import Any


SCRIPTS_DIR = Path(__file__).resolve().parent
CHECK_CLAIM = SCRIPTS_DIR / "check-claim.sh"

CODEX_SHELL_TOOLS = frozenset({"bash", "exec_command", "local_shell_call", "shell", "shell_command"})
SHELL_INTERPRETERS = frozenset({"sh", "bash", "zsh", "dash", "ksh"})
DOT_SOURCERS = frozenset({".", "source"})
SCRIPT_INTERPRETERS = frozenset({"python", "python3", "node", "bun", "tsx", "ruby", "perl"})
SHELL_KEYWORDS = frozenset({"!", "{", "then", "else", "do", "if", "elif", "while", "until"})

SUDO_VALUE_FLAGS = frozenset({"-u", "-g", "-h", "-p", "-r", "-t", "-C", "-D", "-R", "-T", "-U"})
ENV_VALUE_FLAGS = frozenset({"-u", "-C", "-S"})
SHELL_VALUE_FLAGS = frozenset({"-o", "+o", "-O", "+O", "--rcfile", "--init-file"})
TIMEOUT_VALUE_FLAGS = frozenset({"-k", "-s", "--kill-after", "--signal"})
INTERPRETER_INLINE_FLAGS = frozenset({"-c", "-e", "-m", "--eval", "--print", "-p"})
INTERPRETER_VALUE_FLAGS = frozenset({"-W", "-X", "-r", "--require", "--import", "--loader", "--preload", "-I"})

# Flags that always take a separate following argument in CLI tools like gh/git.
KNOWN_VALUE_FLAGS = frozenset({
    "-R", "--repo", "-H", "--hostname", "-C", "-c", "-f", "--file",
    "--git-dir", "--work-tree", "--namespace", "--config-env",
    "-b", "--base", "-t", "--title", "-F", "--body-file", "--body",
    "--head", "--author", "--match-head-commit", "--subject",
})

ENV_ASSIGN_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", re.DOTALL)
PYTHON_VER_RE = re.compile(r"^python3\.\d+$")
SLUG_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
HEREDOC_DELIM_STOP = frozenset(" \t\r\n;&|()<>")


class ConfigError(Exception):
    """Raised when guards.json is unreadable, malformed, or violates the schema."""


class PayloadError(Exception):
    """Raised when hook stdin JSON is malformed."""


def emit_pass(runtime: str) -> int:
    if runtime in ("codex", "agy"):
        sys.stdout.write("{}\n")
    return 0


def emit_deny(runtime: str, reason: str) -> int:
    clean = " ".join(reason.splitlines()).strip()
    if runtime == "claude":
        sys.stderr.write(clean + "\n")
        return 2
    if runtime == "codex":
        payload = {
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": clean,
            }
        }
        sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
        return 0
    if runtime == "agy":
        payload = {"decision": "deny", "reason": clean}
        sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
        return 0
    sys.stderr.write(clean + "\n")
    return 2


def guards_config_path() -> str:
    claude_dir = os.environ.get("CLAUDE_CONFIG_DIR")
    if not claude_dir:
        claude_dir = os.path.join(os.path.expanduser("~"), ".claude")
    return os.path.join(claude_dir, "anderton", "guards.json")


def normalize_slug(raw: str) -> str | None:
    text = raw.strip()
    if not text:
        return None
    for prefix in ("https://github.com/", "http://github.com/", "ssh://git@github.com/", "git@github.com:"):
        if text.lower().startswith(prefix):
            text = text[len(prefix):]
            break
    if text.lower().endswith(".git"):
        text = text[:-4]
    text = text.strip("/")
    if not SLUG_RE.match(text):
        return None
    return text.lower()


def _strict_object_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for key, value in pairs:
        if key in out:
            raise ValueError(f"duplicate key '{key}'")
        out[key] = value
    return out


class GitResolver:
    """Memoizes canonical repository roots and worktree toplevels via git rev-parse."""

    def __init__(self) -> None:
        self._root_cache: dict[str, str] = {}
        self._top_cache: dict[str, str | None] = {}

    def _nearest_existing_dir(self, path: str) -> str | None:
        cur = os.path.realpath(path)
        while True:
            if os.path.isdir(cur):
                return cur
            parent = os.path.dirname(cur)
            if parent == cur:
                return None
            cur = parent

    def canonical_repo_root(self, path: str) -> str:
        real = os.path.realpath(path)
        if real in self._root_cache:
            return self._root_cache[real]
        target = real if os.path.isdir(real) else None
        if target is None:
            self._root_cache[real] = real
            return real
        resolved = self._git_common_root(target) or real
        self._root_cache[real] = resolved
        return resolved

    def canonical_repo_root_for_file(self, file_path: str) -> str | None:
        parent = self._nearest_existing_dir(os.path.dirname(file_path))
        if parent is None:
            return None
        return self.canonical_repo_root(parent)

    def toplevel(self, path: str) -> str | None:
        real = os.path.realpath(path)
        if real in self._top_cache:
            return self._top_cache[real]
        target = real if os.path.isdir(real) else self._nearest_existing_dir(real)
        if target is None:
            self._top_cache[real] = None
            return None
        try:
            proc = subprocess.run(
                ["git", "-C", target, "rev-parse", "--show-toplevel"],
                capture_output=True,
                text=True,
                timeout=5,
                check=False,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                top = os.path.realpath(proc.stdout.strip())
                self._top_cache[real] = top
                return top
        except (OSError, subprocess.SubprocessError):
            pass
        self._top_cache[real] = None
        return None

    def _git_common_root(self, directory: str) -> str | None:
        try:
            proc = subprocess.run(
                ["git", "-C", directory, "rev-parse", "--path-format=absolute", "--git-common-dir"],
                capture_output=True,
                text=True,
                timeout=5,
                check=False,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                common = proc.stdout.strip()
                if not os.path.isabs(common):
                    common = os.path.join(directory, common)
                common = os.path.realpath(common)
                if os.path.basename(common) == ".git":
                    return os.path.dirname(common)
                return common
        except (OSError, subprocess.SubprocessError):
            pass
        top = self.toplevel(directory)
        return top


def load_config(config_path: str, resolver: GitResolver) -> dict[str, dict[str, Any]] | None:
    if not os.path.lexists(config_path):
        return None
    try:
        with open(config_path, "r", encoding="utf-8") as handle:
            raw_text = handle.read()
        data = json.loads(raw_text, object_pairs_hook=_strict_object_pairs)
    except (OSError, UnicodeDecodeError, ValueError) as exc:
        raise ConfigError(f"Invalid Anderton guard config at {config_path}: {exc}") from exc

    if not isinstance(data, dict):
        raise ConfigError(f"Invalid Anderton guard config at {config_path}: top-level value must be an object.")
    unknown_top = set(data.keys()) - {"repos"}
    if unknown_top:
        names = ", ".join(sorted(unknown_top))
        raise ConfigError(f"Invalid Anderton guard config at {config_path}: unknown top-level key(s): {names}.")
    repos_raw = data.get("repos")
    if not isinstance(repos_raw, dict):
        raise ConfigError(f"Invalid Anderton guard config at {config_path}: 'repos' must be an object.")

    repos: dict[str, dict[str, Any]] = {}
    for raw_path, entry in repos_raw.items():
        if not isinstance(raw_path, str) or not raw_path.startswith("/"):
            raise ConfigError(
                f"Invalid Anderton guard config at {config_path}: repo key {raw_path!r} must be an absolute path."
            )
        if not isinstance(entry, dict):
            raise ConfigError(
                f"Invalid Anderton guard config at {config_path}: repo entry for {raw_path!r} must be an object."
            )
        unknown_repo = set(entry.keys()) - {"remotes", "rules"}
        if unknown_repo:
            names = ", ".join(sorted(unknown_repo))
            raise ConfigError(
                f"Invalid Anderton guard config at {config_path}: unknown key(s) in repo {raw_path!r}: {names}."
            )

        remotes: set[str] = set()
        if "remotes" in entry:
            raw_remotes = entry["remotes"]
            if not isinstance(raw_remotes, list):
                raise ConfigError(
                    f"Invalid Anderton guard config at {config_path}: 'remotes' for {raw_path!r} must be a list."
                )
            for item in raw_remotes:
                if not isinstance(item, str):
                    raise ConfigError(
                        f"Invalid Anderton guard config at {config_path}: remote in {raw_path!r} must be a string."
                    )
                slug = normalize_slug(item)
                if slug is None:
                    raise ConfigError(
                        f"Invalid Anderton guard config at {config_path}: invalid remote slug {item!r} in {raw_path!r}."
                    )
                remotes.add(slug)

        raw_rules = entry.get("rules")
        if not isinstance(raw_rules, list):
            raise ConfigError(
                f"Invalid Anderton guard config at {config_path}: 'rules' for {raw_path!r} must be a list."
            )

        rules: list[dict[str, Any]] = []
        for idx, rule in enumerate(raw_rules):
            if not isinstance(rule, dict):
                raise ConfigError(
                    f"Invalid Anderton guard config at {config_path}: rule #{idx} for {raw_path!r} must be an object."
                )
            unknown_rule = set(rule.keys()) - {"name", "scope", "commands"}
            if unknown_rule:
                names = ", ".join(sorted(unknown_rule))
                raise ConfigError(
                    f"Invalid Anderton guard config at {config_path}: unknown key(s) in rule #{idx} of {raw_path!r}: {names}."
                )
            name = rule.get("name")
            if not isinstance(name, str) or not name.strip():
                raise ConfigError(
                    f"Invalid Anderton guard config at {config_path}: rule #{idx} for {raw_path!r} needs a non-empty 'name'."
                )
            scope = rule.get("scope", "repository")
            if scope not in ("repository", "any"):
                raise ConfigError(
                    f"Invalid Anderton guard config at {config_path}: rule {name!r} has invalid scope {scope!r} (expected 'repository' or 'any')."
                )
            commands_raw = rule.get("commands")
            if not isinstance(commands_raw, list) or not commands_raw:
                raise ConfigError(
                    f"Invalid Anderton guard config at {config_path}: rule {name!r} needs a non-empty 'commands' list."
                )
            parsed_patterns: list[list[str]] = []
            for pattern in commands_raw:
                if not isinstance(pattern, str) or not pattern.strip():
                    raise ConfigError(
                        f"Invalid Anderton guard config at {config_path}: command pattern in rule {name!r} must be a non-empty string."
                    )
                try:
                    tokens = shlex.split(pattern)
                except ValueError as exc:
                    raise ConfigError(
                        f"Invalid Anderton guard config at {config_path}: invalid command pattern {pattern!r} in rule {name!r}: {exc}."
                    ) from exc
                if not tokens:
                    raise ConfigError(
                        f"Invalid Anderton guard config at {config_path}: empty command pattern in rule {name!r}."
                    )
                parsed_patterns.append(tokens)
            rules.append({"name": name.strip(), "scope": scope, "patterns": parsed_patterns})

        canonical = resolver.canonical_repo_root(raw_path)
        if canonical in repos:
            repos[canonical]["remotes"].update(remotes)
            repos[canonical]["rules"].extend(rules)
        else:
            repos[canonical] = {"remotes": remotes, "rules": rules}

    return repos


def _text(value: Any) -> str | None:
    return value if isinstance(value, str) and value else None


def _resolve_cwd(base_cwd: str | None, override_cwd: str | None) -> str:
    fallback = base_cwd or os.getcwd()
    if not override_cwd:
        return fallback
    if os.path.isabs(override_cwd):
        return override_cwd
    return os.path.normpath(os.path.join(fallback, override_cwd))


def extract_tool_call(runtime: str, payload: dict[str, Any]) -> tuple[str | None, str, tuple[str, str] | None]:
    """Return (command_text_or_None, cwd, optional_session_hint_flag_pair).

    Returns command_text=None when the payload is for a non-shell tool that must pass through.
    """
    payload_cwd = _text(payload.get("cwd"))

    if runtime == "claude":
        tool_name = _text(payload.get("tool_name"))
        if tool_name is not None and tool_name != "Bash":
            return None, payload_cwd or os.getcwd(), None
        tool_input = payload.get("tool_input")
        cmd = _text(tool_input.get("command")) if isinstance(tool_input, dict) else None
        sid = _text(payload.get("session_id"))
        hint = ("--claude-session", sid) if sid else None
        return cmd, payload_cwd or os.getcwd(), hint

    if runtime == "codex":
        tool_name = _text(payload.get("tool_name"))
        if tool_name is not None and tool_name.lower() not in CODEX_SHELL_TOOLS:
            return None, payload_cwd or os.getcwd(), None
        cmd: str | None = None
        override_cwd: str | None = None
        containers: list[dict[str, Any]] = []
        for key in ("tool_input", "input"):
            val = payload.get(key)
            if isinstance(val, dict):
                containers.append(val)
        containers.append(payload)
        for box in containers:
            if override_cwd is None and box is not payload:
                override_cwd = _text(box.get("workdir")) or _text(box.get("cwd"))
            if cmd is None:
                for field in ("command", "cmd"):
                    candidate = box.get(field)
                    if isinstance(candidate, str) and candidate:
                        cmd = candidate
                        break
                    if isinstance(candidate, list) and candidate and all(isinstance(x, str) for x in candidate):
                        cmd = shlex.join(candidate)
                        break
        sid = _text(payload.get("session_id")) or _text(payload.get("sessionId"))
        if sid is None and isinstance(payload.get("session"), dict):
            sess = payload["session"]
            sid = _text(sess.get("id")) or _text(sess.get("session_id"))
        hint = ("--codex-session", sid) if sid else None
        return cmd, _resolve_cwd(payload_cwd, override_cwd), hint

    if runtime == "agy":
        tool_call = payload.get("toolCall")
        if not isinstance(tool_call, dict) or tool_call.get("name") != "run_command":
            return None, payload_cwd or os.getcwd(), None
        args = tool_call.get("args")
        cmd = _text(args.get("CommandLine")) if isinstance(args, dict) else None
        override_cwd = _text(args.get("Cwd")) if isinstance(args, dict) else None
        conv = _text(payload.get("conversationId"))
        hint = ("--agy-conversation", conv) if conv else None
        return cmd, _resolve_cwd(payload_cwd, override_cwd), hint

    return None, payload_cwd or os.getcwd(), None


def _parse_heredoc_delim(line: str, pos: int) -> tuple[str | None, bool, int]:
    """Parse a POSIX shell heredoc delimiter word starting at '<<' in line[pos:]."""
    n = len(line)
    j = pos + 2
    strip_tabs = False
    if j < n and line[j] == "-":
        strip_tabs = True
        j += 1
    while j < n and line[j] in (" ", "\t"):
        j += 1
    if j >= n or line[j] in HEREDOC_DELIM_STOP:
        return None, strip_tabs, pos + 2

    buf: list[str] = []
    in_single = False
    in_double = False
    while j < n:
        ch = line[j]
        if in_single:
            if ch == "'":
                in_single = False
            else:
                buf.append(ch)
            j += 1
            continue
        if in_double:
            if ch == "\\" and j + 1 < n and line[j + 1] in ('"', "\\", "$", "`"):
                buf.append(line[j + 1])
                j += 2
                continue
            if ch == '"':
                in_double = False
            else:
                buf.append(ch)
            j += 1
            continue
        if ch in HEREDOC_DELIM_STOP:
            break
        if ch == "\\" and j + 1 < n:
            buf.append(line[j + 1])
            j += 2
            continue
        if ch == "'":
            in_single = True
            j += 1
            continue
        if ch == '"':
            in_double = True
            j += 1
            continue
        buf.append(ch)
        j += 1

    if in_single or in_double or not buf:
        return None, strip_tabs, j
    return "".join(buf), strip_tabs, j


def _strip_heredocs(command: str) -> str:
    """Blank heredoc body lines so quoted/data text never breaks shlex or false-matches."""
    lines = command.splitlines()
    out: list[str] = []
    pending: list[tuple[str, bool]] = []
    in_single = False
    in_double = False
    arith_depth = 0
    arith_parens = 0
    for line in lines:
        if pending:
            delim, strip_tabs = pending[0]
            candidate = line.lstrip("\t") if strip_tabs else line
            if candidate == delim:
                pending.pop(0)
            out.append("")
            continue
        out.append(line)
        # Scan outside quotes and $(( ... )) arithmetic expansion for << / <<- (never <<<).
        escaped = False
        in_word = in_single or in_double or arith_depth > 0
        i = 0
        n = len(line)
        while i < n:
            ch = line[i]
            if escaped:
                escaped = False
                in_word = True
                i += 1
                continue
            if ch == "\\" and not in_single:
                escaped = True
                in_word = True
                i += 1
                continue
            if ch == "'" and not in_double and arith_depth == 0:
                in_single = not in_single
                in_word = True
                i += 1
                continue
            if ch == '"' and not in_single and arith_depth == 0:
                in_double = not in_double
                in_word = True
                i += 1
                continue
            if not in_single and not in_double:
                if arith_depth == 0 and ch == "#" and not in_word:
                    break
                if line[i : i + 3] == "$((":
                    arith_depth += 1
                    in_word = True
                    i += 3
                    continue
                if arith_depth > 0:
                    if ch == "(":
                        arith_parens += 1
                        i += 1
                        continue
                    if ch == ")":
                        if arith_parens > 0:
                            arith_parens -= 1
                            i += 1
                            continue
                        if i + 1 < n and line[i + 1] == ")":
                            arith_depth -= 1
                            i += 2
                            continue
                    i += 1
                    continue
                if ch == "<" and i + 1 < n and line[i + 1] == "<":
                    if i + 2 < n and line[i + 2] == "<":
                        in_word = False
                        i += 3
                        continue
                    delim, strip_tabs, end_idx = _parse_heredoc_delim(line, i)
                    if delim:
                        pending.append((delim, strip_tabs))
                    in_word = False
                    i = end_idx
                    continue
                if ch in (" ", "\t", "\r", ";", "&", "|", "(", ")"):
                    in_word = False
                else:
                    in_word = True
            i += 1
    return "\n".join(out)


def _normalize_ansi_c_quotes(command: str) -> str:
    """Replace bash $'...' ANSI-C strings (outside quotes/comments) with plain POSIX single-quoted strings."""
    out: list[str] = []
    in_single = False
    in_double = False
    in_word = False
    i = 0
    n = len(command)
    while i < n:
        ch = command[i]
        if in_single:
            out.append(ch)
            if ch == "'":
                in_single = False
            i += 1
            continue
        if in_double:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(command[i + 1])
                i += 2
                continue
            if ch == '"':
                in_double = False
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            out.append(ch)
            out.append(command[i + 1])
            in_word = True
            i += 2
            continue
        if ch == "#" and not in_word:
            while i < n and command[i] != "\n":
                out.append(command[i])
                i += 1
            continue
        if ch == "$'"[0] and i + 1 < n and command[i + 1] == "'":
            j = i + 2
            buf: list[str] = []
            closed = False
            while j < n:
                c = command[j]
                if c == "\\" and j + 1 < n:
                    nxt = command[j + 1]
                    buf.append({"n": "\n", "t": "\t", "r": "\r", "'": "'", "\\": "\\"}.get(nxt, nxt))
                    j += 2
                    continue
                if c == "'":
                    closed = True
                    j += 1
                    break
                buf.append(c)
                j += 1
            if closed:
                out.append(shlex.quote("".join(buf)))
                in_word = True
                i = j
                continue
        if ch == "'":
            in_single = True
            in_word = True
        elif ch == '"':
            in_double = True
            in_word = True
        elif ch in (" ", "\t", "\r", "\n", ";", "&", "|", "(", ")"):
            in_word = False
        else:
            in_word = True
        out.append(ch)
        i += 1
    return "".join(out)


def _tokenize_stream(command: str) -> list[tuple[str, Any]]:
    """Split a shell command into ('OP', op) and ('SEG', tokens) items."""
    cleaned = _normalize_ansi_c_quotes(_strip_heredocs(command))
    try:
        return _shlex_stream(cleaned)
    except ValueError:
        # Fallback line-by-line so one unclosed quote does not hide commands on other lines.
        items: list[tuple[str, Any]] = []
        for line in cleaned.splitlines():
            if not line.strip():
                continue
            try:
                items.extend(_shlex_stream(line))
            except ValueError:
                continue
            items.append(("OP", "\n"))
        return items


def _shlex_stream(text: str) -> list[tuple[str, Any]]:
    """Quote-aware POSIX shell tokenizer preserving whether punctuation was quoted/escaped."""
    items: list[tuple[str, Any]] = []
    current_seg: list[str] = []
    buf: list[str] = []
    in_word = False
    in_single = False
    in_double = False
    arith_depth = 0
    arith_parens = 0
    i = 0
    n = len(text)

    def flush_word() -> None:
        nonlocal in_word
        if in_word:
            current_seg.append("".join(buf))
            buf.clear()
            in_word = False

    def flush_seg() -> None:
        flush_word()
        if current_seg:
            items.append(("SEG", list(current_seg)))
            current_seg.clear()

    while i < n:
        ch = text[i]
        if in_single:
            if ch == "'":
                in_single = False
            else:
                buf.append(ch)
            i += 1
            continue
        if in_double:
            if ch == "\\" and i + 1 < n:
                nxt = text[i + 1]
                if nxt == "\n":
                    i += 2
                    continue
                if nxt in ('"', "\\", "$", "`"):
                    buf.append(nxt)
                    i += 2
                    continue
                buf.append(ch)
                i += 1
                continue
            if ch == '"':
                in_double = False
            else:
                buf.append(ch)
            i += 1
            continue

        # Outside quotes: keep $(( ... )) arithmetic expansion intact inside the current word.
        if text[i : i + 3] == "$((":
            arith_depth += 1
            buf.append("$((")
            in_word = True
            i += 3
            continue
        if arith_depth > 0:
            if ch == "(":
                arith_parens += 1
                buf.append(ch)
                i += 1
                continue
            if ch == ")":
                if arith_parens > 0:
                    arith_parens -= 1
                    buf.append(ch)
                    i += 1
                    continue
                if i + 1 < n and text[i + 1] == ")":
                    arith_depth -= 1
                    buf.append("))")
                    i += 2
                    continue
            buf.append(ch)
            i += 1
            continue

        # Outside quotes.
        if ch == "\\" and i + 1 < n:
            nxt = text[i + 1]
            if nxt == "\n":
                i += 2
                continue
            buf.append(nxt)
            in_word = True
            i += 2
            continue
        if ch == "'":
            in_single = True
            in_word = True
            i += 1
            continue
        if ch == '"':
            in_double = True
            in_word = True
            i += 1
            continue
        if ch == "#" and not in_word:
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch in (" ", "\t", "\r"):
            flush_word()
            i += 1
            continue
        if ch in (";", "&", "|", "(", ")", "\n"):
            flush_seg()
            if ch in ("(", ")", "\n"):
                items.append(("OP", ch))
                i += 1
                continue
            if i + 1 < n and text[i : i + 2] in ("&&", "||", ";;", ";&", "|&"):
                items.append(("OP", text[i : i + 2]))
                i += 2
                continue
            items.append(("OP", ch))
            i += 1
            continue
        buf.append(ch)
        in_word = True
        i += 1

    if in_single or in_double:
        raise ValueError("No closing quotation")
    flush_seg()
    return items


def _resolve_dir_arg(cwd: str, target: str) -> str:
    expanded = os.path.expanduser(target)
    if os.path.isabs(expanded):
        return os.path.normpath(expanded)
    return os.path.normpath(os.path.join(cwd, expanded))


def _unwrap_prefixes(
    tokens: list[str],
    base_cwd: str,
    inherited_env: dict[str, str | None],
) -> tuple[list[str], str, dict[str, str | None], bool]:
    """Strip shell keywords, VAR=val, env, sudo, command, exec, time, nohup, timeout.

    Returns (remaining_tokens, effective_cwd, effective_env, is_env_only_assignment).
    """
    idx = 0
    n = len(tokens)
    cwd = base_cwd
    env_map: dict[str, str | None] = dict(inherited_env)
    saw_wrapper = False
    assigned_bare = False

    while idx < n:
        tok = tokens[idx]
        if tok.startswith("#"):
            return [], cwd, env_map, False
        if tok in SHELL_KEYWORDS:
            idx += 1
            continue
        assign = ENV_ASSIGN_RE.match(tok)
        if assign:
            env_map[assign.group(1)] = assign.group(2)
            if not saw_wrapper:
                assigned_bare = True
            idx += 1
            continue
        base = os.path.basename(tok)
        if base == "env":
            saw_wrapper = True
            idx += 1
            while idx < n:
                t = tokens[idx]
                if t == "--":
                    idx += 1
                    break
                if t in ("-i", "-", "--ignore-environment"):
                    env_map.clear()
                    env_map["REPO"] = None
                    env_map["GH_REPO"] = None
                    idx += 1
                    continue
                if t in ("-u", "--unset") and idx + 1 < n:
                    env_map[tokens[idx + 1]] = None
                    idx += 2
                    continue
                if t.startswith("--unset="):
                    env_map[t.split("=", 1)[1]] = None
                    idx += 1
                    continue
                if t.startswith("-u") and len(t) > 2:
                    env_map[t[2:]] = None
                    idx += 1
                    continue
                if t in ("-C", "--chdir") and idx + 1 < n:
                    cwd = _resolve_dir_arg(cwd, tokens[idx + 1])
                    idx += 2
                    continue
                if t.startswith("--chdir="):
                    cwd = _resolve_dir_arg(cwd, t.split("=", 1)[1])
                    idx += 1
                    continue
                if t.startswith("-C") and len(t) > 2:
                    cwd = _resolve_dir_arg(cwd, t[2:])
                    idx += 1
                    continue
                if t in ENV_VALUE_FLAGS and idx + 1 < n:
                    idx += 2
                    continue
                if t.startswith("-"):
                    idx += 1
                    continue
                m = ENV_ASSIGN_RE.match(t)
                if m:
                    env_map[m.group(1)] = m.group(2)
                    idx += 1
                    continue
                break
            continue
        if base == "sudo":
            saw_wrapper = True
            idx += 1
            while idx < n:
                t = tokens[idx]
                if t == "--":
                    idx += 1
                    break
                if t in ("-D", "--chdir") and idx + 1 < n:
                    cwd = _resolve_dir_arg(cwd, tokens[idx + 1])
                    idx += 2
                    continue
                if t.startswith("--chdir="):
                    cwd = _resolve_dir_arg(cwd, t.split("=", 1)[1])
                    idx += 1
                    continue
                if t in SUDO_VALUE_FLAGS and idx + 1 < n:
                    idx += 2
                    continue
                if t.startswith("-"):
                    idx += 1
                    continue
                m = ENV_ASSIGN_RE.match(t)
                if m:
                    env_map[m.group(1)] = m.group(2)
                    idx += 1
                    continue
                break
            continue
        if base == "command":
            saw_wrapper = True
            idx += 1
            query_only = False
            while idx < n:
                t = tokens[idx]
                if t == "--":
                    idx += 1
                    break
                if t in ("-v", "-V"):
                    query_only = True
                    idx += 1
                    continue
                if t.startswith("-"):
                    idx += 1
                    continue
                break
            if query_only:
                return [], cwd, env_map, False
            continue
        if base in ("exec", "nohup", "time", "builtin"):
            saw_wrapper = True
            idx += 1
            while idx < n and tokens[idx].startswith("-"):
                if tokens[idx] == "--":
                    idx += 1
                    break
                if base == "exec" and tokens[idx] == "-a" and idx + 1 < n:
                    idx += 2
                    continue
                idx += 1
            continue
        if base == "nice":
            saw_wrapper = True
            idx += 1
            while idx < n and tokens[idx].startswith("-"):
                if tokens[idx] == "--":
                    idx += 1
                    break
                if tokens[idx] == "-n" and idx + 1 < n:
                    idx += 2
                    continue
                idx += 1
            continue
        if base == "timeout":
            saw_wrapper = True
            idx += 1
            while idx < n and tokens[idx].startswith("-"):
                if tokens[idx] == "--":
                    idx += 1
                    break
                if tokens[idx] in TIMEOUT_VALUE_FLAGS and idx + 1 < n:
                    idx += 2
                    continue
                idx += 1
            if idx < n:
                idx += 1  # duration operand
            continue
        break

    if idx >= n:
        return [], cwd, env_map, (not saw_wrapper and assigned_bare)
    return tokens[idx:], cwd, env_map, False


def _extract_cd_target(tokens: list[str], cwd: str) -> str | None:
    if not tokens:
        return None
    base = os.path.basename(tokens[0])
    if base not in ("cd", "pushd"):
        return None
    idx = 1
    while idx < len(tokens):
        tok = tokens[idx]
        if tok == "--":
            idx += 1
            break
        if tok.startswith("-") and tok != "-":
            idx += 1
            continue
        break
    if idx >= len(tokens):
        return os.path.expanduser("~") if base == "cd" else None
    target = tokens[idx]
    if target == "-":
        return None
    return _resolve_dir_arg(cwd, target)


def _handle_shell_or_interpreter(
    tokens: list[str],
) -> tuple[str | None, list[str]]:
    """Return (nested_shell_command_or_None, effective_command_tokens)."""
    if not tokens:
        return None, []
    exe = os.path.basename(tokens[0])

    if exe in DOT_SOURCERS:
        idx = 1
        if idx < len(tokens) and tokens[idx] == "--":
            idx += 1
        if idx < len(tokens):
            return None, tokens[idx:]
        return None, tokens

    if exe in SHELL_INTERPRETERS:
        idx = 1
        saw_c = False
        while idx < len(tokens):
            tok = tokens[idx]
            if tok == "--":
                idx += 1
                break
            if tok in SHELL_VALUE_FLAGS and idx + 1 < len(tokens):
                idx += 2
                continue
            if tok.startswith("--"):
                idx += 1
                continue
            if (tok.startswith("-") or tok.startswith("+")) and len(tok) > 1:
                if tok.startswith("-") and "c" in tok[1:]:
                    saw_c = True
                idx += 1
                continue
            break
        if saw_c:
            if idx < len(tokens):
                return tokens[idx], []
            return None, []
        if idx < len(tokens):
            return None, tokens[idx:]
        return None, []

    if exe in SCRIPT_INTERPRETERS or PYTHON_VER_RE.match(exe):
        idx = 1
        while idx < len(tokens):
            tok = tokens[idx]
            if tok == "--":
                idx += 1
                break
            if tok in INTERPRETER_INLINE_FLAGS:
                return None, tokens
            if tok in INTERPRETER_VALUE_FLAGS and idx + 1 < len(tokens):
                idx += 2
                continue
            if tok.startswith("-"):
                idx += 1
                continue
            break
        if idx < len(tokens) and "/" in tokens[idx]:
            return None, tokens[idx:]
        return None, tokens

    return None, tokens


def _prev_non_nl_op(stream: list[tuple[str, Any]], idx: int) -> str | None:
    k = idx - 1
    while k >= 0 and stream[k] == ("OP", "\n"):
        k -= 1
    if k >= 0 and stream[k][0] == "OP":
        return stream[k][1]
    return None


def _matching_brace_close(stream: list[tuple[str, Any]], open_idx: int) -> int | None:
    depth = 0
    for k in range(open_idx, len(stream)):
        kind, value = stream[k]
        if kind != "SEG" or not value:
            continue
        if value[0] == "{":
            depth += 1
        elif value[0] == "}":
            depth -= 1
            if depth == 0:
                return k
    return None


def collect_invocations(
    command: str,
    initial_cwd: str,
    initial_env: dict[str, str | None] | None = None,
    depth: int = 0,
) -> list[tuple[list[str], str, dict[str, str | None]]]:
    """Collect (cmd_tokens, effective_cwd, effective_env) invocations from a shell string."""
    invocations: list[tuple[list[str], str, dict[str, str | None]]] = []
    cwd = initial_cwd
    shell_env: dict[str, str | None] = dict(initial_env or {})
    cwd_stack: list[str] = []
    env_stack: list[dict[str, str | None]] = []
    brace_stack: list[tuple[bool, str, dict[str, str | None]]] = []

    stream = _tokenize_stream(command)
    stream_len = len(stream)
    for idx, (kind, value) in enumerate(stream):
        if kind == "OP":
            if value == "(":
                cwd_stack.append(cwd)
                env_stack.append(dict(shell_env))
            elif value == ")":
                if cwd_stack:
                    cwd = cwd_stack.pop()
                if env_stack:
                    shell_env = env_stack.pop()
            continue

        # Track brace-group { ... } stages that belong to a pipeline (| / |&) or background (&)
        # so their cd/export/unset mutations restore when the closing } ends the stage.
        seg_tokens = value
        entered_brace = False
        if seg_tokens and seg_tokens[0] == "{":
            entered_brace = True
            close_idx = _matching_brace_close(stream, idx)
            prev_op = _prev_non_nl_op(stream, idx)
            close_next_op = (
                stream[close_idx + 1][1]
                if close_idx is not None and close_idx + 1 < stream_len and stream[close_idx + 1][0] == "OP"
                else None
            )
            brace_isolated = (prev_op in ("|", "|&")) or (close_next_op in ("|", "|&", "&"))
            brace_stack.append((brace_isolated, cwd, dict(shell_env)))
            seg_tokens = seg_tokens[1:]
            if not seg_tokens:
                continue
        elif seg_tokens and seg_tokens[0] == "}":
            if brace_stack:
                was_isolated, saved_cwd, saved_env = brace_stack.pop()
                if was_isolated:
                    cwd = saved_cwd
                    shell_env = saved_env
            continue

        # Pipeline stages (| / |&, including newline after |) and backgrounded commands (&)
        # execute in subshells, so their cd/env/unset mutations must not leak to sibling or subsequent commands.
        prev_is_pipe = (not entered_brace) and (_prev_non_nl_op(stream, idx) in ("|", "|&"))
        next_is_pipe = idx + 1 < stream_len and stream[idx + 1][0] == "OP" and stream[idx + 1][1] in ("|", "|&")
        next_is_bg = idx + 1 < stream_len and stream[idx + 1] == ("OP", "&")
        isolated = prev_is_pipe or next_is_pipe or next_is_bg

        tokens, seg_cwd, seg_env, env_only = _unwrap_prefixes(seg_tokens, cwd, shell_env)
        if env_only:
            if not isolated:
                shell_env.update(seg_env)
            continue
        if not tokens:
            continue

        base = os.path.basename(tokens[0])
        if base in ("export", "declare", "typeset"):
            if not isolated:
                for arg in tokens[1:]:
                    if arg.startswith("-"):
                        continue
                    m = ENV_ASSIGN_RE.match(arg)
                    if m:
                        shell_env[m.group(1)] = m.group(2)
            continue

        if base == "unset":
            if not isolated:
                unset_funcs = False
                for arg in tokens[1:]:
                    if arg == "--":
                        continue
                    if arg.startswith("-"):
                        if "f" in arg[1:]:
                            unset_funcs = True
                        continue
                    if not unset_funcs:
                        shell_env[arg] = None
            continue

        cd_target = _extract_cd_target(tokens, seg_cwd)
        if cd_target is not None:
            if not isolated:
                cwd = cd_target
            continue

        nested, effective_tokens = _handle_shell_or_interpreter(tokens)
        if nested is not None:
            if depth < 2:
                invocations.extend(collect_invocations(nested, seg_cwd, seg_env, depth + 1))
            continue
        if effective_tokens:
            invocations.append((effective_tokens, seg_cwd, seg_env))

    return invocations


def extract_explicit_slugs(tokens: list[str], seg_env: dict[str, str | None]) -> set[str]:
    cli_slug: str | None = None
    i = 1
    n = len(tokens)
    while i < n:
        tok = tokens[i]
        if tok == "--":
            break
        if tok in ("--repo", "-R") and i + 1 < n:
            slug = normalize_slug(tokens[i + 1])
            if slug:
                cli_slug = slug
            i += 2
            continue
        if tok.startswith("--repo="):
            slug = normalize_slug(tok.split("=", 1)[1])
            if slug:
                cli_slug = slug
        elif tok.startswith("-R="):
            slug = normalize_slug(tok.split("=", 1)[1])
            if slug:
                cli_slug = slug
        elif tok.startswith("-R") and len(tok) > 2 and "/" in tok:
            slug = normalize_slug(tok[2:])
            if slug:
                cli_slug = slug
        i += 1

    # Explicit -R / --repo flags take precedence over environment variables (GH_REPO / REPO).
    if cli_slug is not None:
        return {cli_slug}

    exe = os.path.basename(tokens[0]) if tokens else ""
    var_order = ("GH_REPO", "REPO") if exe == "gh" else ("REPO", "GH_REPO")
    for var in var_order:
        if var in seg_env:
            val = seg_env[var]
        else:
            val = os.environ.get(var)
        if val:
            slug = normalize_slug(val)
            if slug:
                return {slug}
    return set()


def extract_git_target_dir(tokens: list[str], base_cwd: str) -> str | None:
    """Resolve chained git -C / --git-dir options to one final effective repository directory.

    --work-tree overrides only the working tree and never changes git repository identity.
    """
    if not tokens or os.path.basename(tokens[0]) != "git":
        return None
    cur = base_cwd
    saw_c = False
    git_dir: str | None = None
    i = 1
    n = len(tokens)
    while i < n:
        tok = tokens[i]
        if tok == "--":
            break
        if tok == "-C" and i + 1 < n:
            cur = _resolve_dir_arg(cur, tokens[i + 1])
            saw_c = True
            i += 2
            continue
        if tok.startswith("-C") and len(tok) > 2:
            cur = _resolve_dir_arg(cur, tok[2:])
            saw_c = True
            i += 1
            continue
        if tok == "--git-dir" and i + 1 < n:
            git_dir = _resolve_dir_arg(cur, tokens[i + 1])
            i += 2
            continue
        if tok.startswith("--git-dir="):
            git_dir = _resolve_dir_arg(cur, tok.split("=", 1)[1])
            i += 1
            continue
        if tok == "--work-tree" and i + 1 < n:
            i += 2
            continue
        if tok.startswith("--work-tree="):
            i += 1
            continue
        if tok in ("-c", "--config-env", "--namespace") and i + 1 < n:
            i += 2
            continue
        if tok.startswith("-"):
            i += 1
            continue
        break  # reached git subcommand

    if git_dir is not None:
        return git_dir
    if saw_c:
        return cur
    return None


def _subtokens_match(cmd_tokens: list[str], pat_tokens: list[str]) -> bool:
    p_idx = 1
    i = 1
    n = len(cmd_tokens)
    after_double_dash = False
    while i < n and p_idx < len(pat_tokens):
        tok = cmd_tokens[i]
        if not after_double_dash and tok == "--":
            after_double_dash = True
            i += 1
            continue
        if not after_double_dash and tok.startswith("-") and tok != "-":
            if "=" in tok:
                i += 1
                continue
            if tok in KNOWN_VALUE_FLAGS:
                i += 2
                continue
            if i + 1 < n and not cmd_tokens[i + 1].startswith("-") and cmd_tokens[i + 1] != pat_tokens[p_idx]:
                i += 2
                continue
            i += 1
            continue
        if tok == pat_tokens[p_idx]:
            p_idx += 1
            i += 1
        else:
            return False
    return p_idx == len(pat_tokens)


def pattern_matches(
    pattern: list[str],
    cmd_tokens: list[str],
    effective_cwd: str,
    repo_root: str,
    resolver: GitResolver,
) -> bool:
    if not pattern or not cmd_tokens:
        return False
    p0 = pattern[0]
    c0 = cmd_tokens[0]

    if "/" in p0:
        if "/" not in c0:
            return False
        resolved_c0 = os.path.realpath(c0 if os.path.isabs(c0) else os.path.join(effective_cwd, c0))
        norm_p0 = posixpath.normpath(p0)
        candidates: set[str] = set()
        if os.path.isabs(p0):
            candidates.add(os.path.realpath(p0))
        else:
            candidates.add(os.path.realpath(os.path.join(repo_root, norm_p0)))
            cwd_top = resolver.toplevel(effective_cwd)
            if cwd_top and resolver.canonical_repo_root(cwd_top) == repo_root:
                candidates.add(os.path.realpath(os.path.join(cwd_top, norm_p0)))
            script_top = resolver.toplevel(os.path.dirname(resolved_c0))
            if script_top and resolver.canonical_repo_root(script_top) == repo_root:
                candidates.add(os.path.realpath(os.path.join(script_top, norm_p0)))
        if resolved_c0 not in candidates:
            return False
        return _subtokens_match(cmd_tokens, pattern)

    if os.path.basename(c0) != p0:
        return False
    return _subtokens_match(cmd_tokens, pattern)


def _repo_from_script_path(
    script_token: str,
    effective_cwd: str,
    repos: dict[str, dict[str, Any]],
    resolver: GitResolver,
) -> str | None:
    if "/" not in script_token:
        return None
    resolved = os.path.realpath(script_token if os.path.isabs(script_token) else os.path.join(effective_cwd, script_token))
    git_root = resolver.canonical_repo_root_for_file(resolved)
    if git_root and git_root in repos:
        return git_root
    best: str | None = None
    for repo_root in repos:
        prefix = repo_root.rstrip("/") + "/"
        if resolved == repo_root or resolved.startswith(prefix):
            if best is None or len(repo_root) > len(best):
                best = repo_root
    return best


def find_matching_rules(
    command: str,
    initial_cwd: str,
    repos: dict[str, dict[str, Any]],
    resolver: GitResolver,
) -> list[tuple[str, dict[str, Any]]]:
    matches: list[tuple[str, dict[str, Any]]] = []
    seen: set[tuple[str, str, str]] = set()

    for cmd_tokens, seg_cwd, seg_env in collect_invocations(command, initial_cwd):
        explicit_slugs = extract_explicit_slugs(cmd_tokens, seg_env)
        target_repos: list[str] = []

        # 1. Explicit remote slugs (--repo, -R, REPO=, GH_REPO=).
        if explicit_slugs:
            for repo_root, cfg in repos.items():
                if cfg["remotes"] & explicit_slugs:
                    if repo_root not in target_repos:
                        target_repos.append(repo_root)

        # 2. Direct path-based script invocation targeting a guarded repo.
        script_repo = _repo_from_script_path(cmd_tokens[0], seg_cwd, repos, resolver)
        if script_repo and script_repo not in target_repos:
            target_repos.append(script_repo)

        # 3. git -C / --git-dir / --work-tree overrides the repo target (final dir only, not cwd).
        git_target = extract_git_target_dir(cmd_tokens, seg_cwd)
        if git_target is not None:
            groot = resolver.canonical_repo_root(git_target)
            if groot in repos and groot not in target_repos:
                target_repos.append(groot)
        else:
            # 4. Effective working directory (linked worktrees resolve to canonical main repo).
            cwd_root = resolver.canonical_repo_root(seg_cwd)
            if cwd_root in repos and cwd_root not in target_repos:
                # If the command explicitly named a remote slug and this repo declares remotes
                # that do not include it, do not treat the command as targeting this repo via cwd.
                if not explicit_slugs or not repos[cwd_root]["remotes"] or (repos[cwd_root]["remotes"] & explicit_slugs):
                    target_repos.append(cwd_root)

        for repo_root in target_repos:
            for rule in repos[repo_root]["rules"]:
                key = (repo_root, rule["name"], rule["scope"])
                if key in seen:
                    continue
                if any(pattern_matches(pat, cmd_tokens, seg_cwd, repo_root, resolver) for pat in rule["patterns"]):
                    seen.add(key)
                    matches.append((repo_root, rule))

    return matches


def run_check_claim(repo_root: str, scope: str, session_hint: tuple[str, str] | None) -> tuple[bool, str]:
    if not CHECK_CLAIM.is_file():
        return False, f"check-claim.sh is missing at {CHECK_CLAIM}"
    cmd = ["/bin/bash", str(CHECK_CLAIM), "--scope", scope, "--root", repo_root]
    if session_hint:
        cmd.extend(session_hint)
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=10, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        return False, f"check-claim.sh failed to run: {exc}"
    if proc.returncode == 0:
        return True, ""
    detail = (proc.stderr or proc.stdout).strip()
    if not detail:
        detail = f"check-claim.sh exited with status {proc.returncode}"
    return False, detail


def evaluate(runtime: str, raw_stdin: str) -> tuple[bool, str | None]:
    """Return (permitted, deny_reason)."""
    if not raw_stdin.strip():
        return True, None
    try:
        payload = json.loads(raw_stdin)
        if not isinstance(payload, dict):
            raise PayloadError("hook input must be a JSON object")
    except (ValueError, PayloadError) as exc:
        return False, f"Anderton command guard failed closed: invalid hook payload ({exc})."

    command, cwd, session_hint = extract_tool_call(runtime, payload)
    if not command:
        return True, None

    resolver = GitResolver()
    config_path = guards_config_path()
    try:
        repos = load_config(config_path, resolver)
    except ConfigError as exc:
        return False, str(exc)
    if not repos:
        return True, None

    matches = find_matching_rules(command, cwd, repos, resolver)
    if not matches:
        return True, None

    claim_cache: dict[tuple[str, str], tuple[bool, str]] = {}
    for repo_root, rule in matches:
        cache_key = (repo_root, rule["scope"])
        if cache_key not in claim_cache:
            claim_cache[cache_key] = run_check_claim(repo_root, rule["scope"], session_hint)
        ok, detail = claim_cache[cache_key]
        if not ok:
            reason = (
                f"Blocked by Anderton command guard (rule '{rule['name']}', scope '{rule['scope']}', "
                f"repo '{repo_root}'): {detail}"
            )
            return False, reason

    return True, None


def main(argv: list[str]) -> int:
    if len(argv) != 3 or argv[1] != "--runtime" or argv[2] not in ("claude", "codex", "agy"):
        sys.stderr.write("usage: command_guard.py --runtime claude|codex|agy\n")
        return 2
    runtime = argv[2]
    try:
        raw_stdin = sys.stdin.read()
        permitted, reason = evaluate(runtime, raw_stdin)
    except Exception as exc:
        return emit_deny(runtime, f"Anderton command guard failed closed: {exc}")
    if permitted:
        return emit_pass(runtime)
    return emit_deny(runtime, reason or "Blocked by Anderton command guard.")


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
