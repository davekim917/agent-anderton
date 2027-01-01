#!/usr/bin/env python3
"""The two settings an Anderton needs in a Codex home's config.toml: [features] hooks, and its handoff directory in
[sandbox_workspace_write] writable_roots.

usage: codex_config.py listed <config.toml> <directory>
         prints the entry to add; exits 0 when it is there and the directory is writable, 1 when it is not there,
         2 when that cannot be told, 3 when it is there and the directory is not writable
       codex_config.py setup <config.toml> <directory>
         makes the directory and adds what is missing; codex-hooks.sh setup runs it
"""

import copy
import json
import os
import re
import stat
import sys
import tempfile

try:
    import tomllib
except ImportError:
    tomllib = None

HEADER = r"^[ \t]*\[[ \t]*%s[ \t]*\][ \t]*(?:#[^\r\n]*)?(?=\r?\n|\Z)"


def entry(directory):
    return "[sandbox_workspace_write]\nwritable_roots = [%s]" % json.dumps(directory, ensure_ascii=False)


def fail(config, directory, reason):
    sys.exit(
        "codex-hooks: %s %s Nothing was changed. Add these yourself, keeping any writable_roots already there:\n"
        "[features]\nhooks = true\n\n%s" % (config, reason, entry(directory))
    )


def covers(root, directory, home):
    """Whether Codex would let a command write in directory because of root, which it reads relative to its home."""
    if root == "~" or root.startswith("~/"):
        root = os.path.expanduser("~") + root[1:]
    # Codex drops a ".." from a root before it follows any symbolic link, so abspath comes first.
    root = os.path.realpath(os.path.abspath(os.path.join(home, root)))
    return os.path.commonpath([root, os.path.realpath(directory)]) == root


def roots_in(settings):
    table = settings.get("sandbox_workspace_write", {})
    roots = table.get("writable_roots", []) if isinstance(table, dict) else None
    return roots if isinstance(roots, list) and all(isinstance(root, str) for root in roots) else None


def listed(config, directory):
    if not os.path.isfile(config):
        return False
    with open(config, encoding="utf-8", newline="") as source:
        text = source.read()
    roots = roots_in(tomllib.loads(text)) or []
    return any(covers(root, directory, os.path.dirname(config)) for root in roots)


def with_table(text, eol, table, line):
    """Text with line under [table]: after each header that could be the table's, then as a new table at the end."""
    for match in re.finditer(HEADER % table, text, re.M):
        yield text[: match.end()] + eol + line + text[match.end() :]
    gap = "" if not text else eol if text.endswith("\n") else eol * 2
    yield "%s%s[%s]%s%s%s" % (text, gap, table, eol, line, eol)


def with_hooks(text, eol):
    for match in re.finditer(r"^([ \t]*hooks[ \t]*=[ \t]*)false\b", text, re.M):
        yield text[: match.start()] + match.group(1) + "true" + text[match.end() :]
    yield from with_table(text, eol, "features", "hooks = true")


def with_root(text, eol, item):
    for match in re.finditer(r"^[ \t]*writable_roots[ \t]*=[ \t]*\[", text, re.M):
        rest = text[match.end() :]
        own_line = re.match(r"[ \t]*\r?\n([ \t]*)(\]?)", rest)
        if own_line:
            added = eol + ("  " if own_line.group(2) else own_line.group(1)) + item + ","
        elif re.match(r"[ \t]*\]", rest):
            added = item
        else:
            added = item + ("," if rest[:1].isspace() else ", ")
        yield text[: match.end()] + added + rest
    yield from with_table(text, eol, "sandbox_workspace_write", "writable_roots = [%s]" % item)


def edited(candidates, wanted):
    """The first candidate that parses to exactly the wanted settings, so no edit can land in a string or drop a value."""
    for text in candidates:
        try:
            if tomllib.loads(text) == wanted:
                return text
        except tomllib.TOMLDecodeError:
            pass
    return None


def refusal(path, error):
    """Why os.makedirs failed on path: it says only that a link to nowhere, or one in a loop, exists."""
    try:
        os.stat(path)
        return "is not a directory"
    except FileNotFoundError:
        return "could not be created (%s)" % error.strerror
    except OSError as reason:
        return "could not be created (%s)" % reason.strerror


def setup(config, named):
    home = os.path.dirname(config)
    directory = os.path.realpath(named)
    for managed in (config, os.path.join(home, "hooks.json")):
        for follow in (os.path.abspath, os.path.realpath):
            if os.path.commonpath([follow(managed), follow(named)]) == follow(managed):
                sys.exit(
                    "codex-hooks: the handoff directory %s is, or is under, %s, a file setup manages. Nothing was "
                    "changed. Set ANDERTON_HANDOFF_DIR to a directory of its own." % (named, managed)
                )
    if tomllib is None:
        fail(config, directory, "can be edited safely only with Python 3.11 or later (tomllib), and python3 is %d.%d."
             % sys.version_info[:2])
    mode, before = 0o600, b""
    try:
        found = os.lstat(config)
    except FileNotFoundError:
        found = None
    if found:
        if stat.S_ISLNK(found.st_mode):
            fail(config, directory, "is a symbolic link; codex-hooks will not write through it.")
        if not stat.S_ISREG(found.st_mode):
            fail(config, directory, "is not a regular file.")
        mode = stat.S_IMODE(found.st_mode)
        with open(config, "rb") as source:
            before = source.read()
    try:
        text = before.decode("utf-8")
        settings = tomllib.loads(text)
    except ValueError as error:
        fail(config, directory, "is not valid TOML (%s)." % error)
    eol = "\r\n" if "\r\n" in text else "\n"
    done = []

    features = settings.get("features", {})
    if not isinstance(features, dict) or not isinstance(features.get("hooks", False), bool):
        fail(config, directory, "has a [features] hooks that is not true or false.")
    if not features.get("hooks", False):
        settings = copy.deepcopy(settings)
        settings.setdefault("features", {})["hooks"] = True
        text = edited(with_hooks(text, eol), settings)
        if text is None:
            fail(config, directory, "sets [features] in a form this cannot edit.")
        done.append("Set [features] hooks = true%s in %s." % (" (it was false)" if "hooks" in features else "", config))

    roots = roots_in(settings)
    if roots is None:
        fail(config, directory, "has a [sandbox_workspace_write] writable_roots that is not a list of paths.")
    if not any(covers(root, directory, home) for root in roots):
        settings = copy.deepcopy(settings)
        settings.setdefault("sandbox_workspace_write", {})["writable_roots"] = [directory] + roots
        text = edited(with_root(text, eol, json.dumps(directory, ensure_ascii=False)), settings)
        if text is None:
            fail(config, directory, "sets [sandbox_workspace_write] in a form this cannot edit.")
        done.append("Added %s to [sandbox_workspace_write] writable_roots in %s." % (directory, config))

    # Codex's sandbox can make a directory writable only where there is one, so nothing is written without it. It is made
    # by the name given, so a name the system refuses is refused here, whatever realpath made of it.
    umask = os.umask(0o077)
    needed = named
    try:
        os.makedirs(needed, exist_ok=True)
        if not os.access(named, os.W_OK | os.X_OK):
            fail(config, directory, "was not edited, since %s is not writable." % named)
        needed = home
        os.makedirs(needed, exist_ok=True)
    except OSError as error:
        fail(config, directory, "was not edited, since %s %s." % (needed, refusal(needed, error)))
    finally:
        os.umask(umask)
    if os.path.realpath(named) != directory:
        fail(config, directory, "was not edited, since %s led elsewhere once it was made; rerun it." % named)

    if done:
        handle, temporary = tempfile.mkstemp(prefix=".config.toml.", dir=home)
        try:
            with os.fdopen(handle, "wb") as target:
                target.write(text.encode("utf-8"))
                os.fchmod(target.fileno(), mode)
                target.flush()
                os.fsync(target.fileno())
            now = b""
            if os.path.lexists(config):
                with open(config, "rb") as source:
                    now = source.read()
            if now != before or os.path.islink(config):
                fail(config, directory, "changed while setup ran; rerun it.")
            os.replace(temporary, config)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    print("\n".join(done) or "%s already enables hooks and lists %s in writable_roots." % (config, directory))
    if "default_permissions" in settings:
        print(
            "Note: %s sets default_permissions, and Codex ignores [sandbox_workspace_write] under a named permission "
            "profile: give that profile write access to %s too." % (config, directory)
        )


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("listed", "setup"):
        print(__doc__, file=sys.stderr)
        return 2
    for path in sys.argv[2:]:
        # Python, SQLite, Codex and the system disagree on where ".." leads after a link, a file or a missing directory.
        if os.pardir in path.split(os.sep):
            print('codex-hooks: %s holds "..", which is refused here. Nothing was changed.' % path, file=sys.stderr)
            return 1 if sys.argv[1] == "setup" else 2
    config, named = os.path.join(os.getcwd(), sys.argv[2]), sys.argv[3]
    directory = os.path.realpath(named)
    if sys.argv[1] == "setup":
        try:
            setup(config, named)
        except OSError as error:
            fail(config, directory, "could not be edited (%s)." % error)
        return 0
    print(entry(directory))
    if tomllib is None:
        return 2
    try:
        if not listed(config, directory):
            return 1
        return 0 if os.path.isdir(named) and os.access(named, os.W_OK | os.X_OK) else 3
    except (OSError, ValueError):
        return 2


if __name__ == "__main__":
    sys.exit(main())
