"""The path the system would open for a name: handoff.py and codex_config.py share this."""

import errno
import os
import stat


def resolve(path):
    """path with symbolic links and ".." followed as the system follows them, where its last parts may not exist yet.

    os.path.realpath drops a ".." after a file or a missing directory, where the system refuses the path. This raises
    what the system would.
    """
    current = os.path.realpath(os.sep if os.path.isabs(path) else os.getcwd())
    missing = False
    for part in path.split(os.sep):
        if part in ("", os.curdir):
            continue
        if missing:
            if part == os.pardir:
                raise FileNotFoundError(errno.ENOENT, os.strerror(errno.ENOENT), path)
            current = os.path.join(current, part)
            continue
        if not stat.S_ISDIR(os.stat(current).st_mode):
            raise NotADirectoryError(errno.ENOTDIR, os.strerror(errno.ENOTDIR), path)
        if part == os.pardir:
            current = os.path.dirname(current)
            continue
        current = os.path.join(current, part)
        try:
            os.lstat(current)
        except FileNotFoundError:
            missing = True
            continue
        # A link to nothing stays as it is: the system may still create its target.
        if os.path.exists(current):
            current = os.path.realpath(current)
    return current
