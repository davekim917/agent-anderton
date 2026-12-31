#!/usr/bin/env python3
"""Internal structured SQLite handoff backend for Anderton roles (stdlib only).

Invoked by handoff.sh, claim.sh, and session-lib.sh, which enforce holder auth
and hold the repository lock around writes.
"""

import argparse
import datetime
import errno
import json
import os
import re
import sqlite3
import stat
import sys
import time
from urllib.parse import quote

SCHEMA_VERSION = "1"
VALID_KINDS = ("work", "decision", "job", "script")
ACTIVE_STATUSES = ("open", "blocked")
CLOSED_STATUSES = ("done", "dropped")
KIND_ORDER_SQL = (
    "CASE kind WHEN 'work' THEN 0 WHEN 'decision' THEN 1 "
    "WHEN 'job' THEN 2 WHEN 'script' THEN 3 ELSE 4 END"
)
SLUG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$")
BUSY_TIMEOUT_MS = 5000
WRITE_RETRIES = 10
RETRY_BASE_SLEEP_S = 0.05

SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS items (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL CHECK(kind IN ('work','decision','job','script')),
    status TEXT NOT NULL CHECK(status IN ('open','blocked','done','dropped')),
    title TEXT NOT NULL,
    waiting_on TEXT,
    owner TEXT,
    parent_id TEXT,
    body TEXT NOT NULL DEFAULT '',
    expires_at TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    closed_at TEXT
);
CREATE TABLE IF NOT EXISTS events (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    item_id TEXT,
    at TEXT NOT NULL,
    actor_claim_id TEXT,
    op TEXT NOT NULL,
    detail TEXT NOT NULL
);
"""


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def mtime_utc(path):
    return datetime.datetime.fromtimestamp(
        os.path.getmtime(os.path.realpath(path)), datetime.timezone.utc
    ).strftime("%Y-%m-%dT%H:%M:%SZ")


def validate_slug(value):
    if not SLUG_RE.fullmatch(value):
        raise ValueError(
            f"Invalid item id {value!r}; use 1-128 chars of A-Z, a-z, 0-9, '.', '_', ':', '-', starting with alphanumeric."
        )
    return value


def validate_iso_timestamp(value):
    if value == "":
        return None
    try:
        parsed = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as error:
        raise ValueError(f"Invalid ISO-8601 timestamp {value!r}: {error}") from error
    if parsed.tzinfo is None:
        raise ValueError(f"Timestamp {value!r} must include a timezone offset or trailing 'Z'.")
    return value


def path_is_regular_file(path):
    # Every use of a path here resolves it first: the system refuses a ".." after a directory that does not exist, so
    # a store made at the resolved path would otherwise read as absent.
    try:
        st = os.stat(os.path.realpath(path))
    except FileNotFoundError:
        return False
    except OSError as error:
        if error.errno == errno.ENOENT:
            return False
        raise
    if stat.S_ISREG(st.st_mode):
        return True
    raise OSError(errno.EINVAL, f"Not a regular file: {path}")


def tighten_permissions(db_path):
    db_path = os.path.realpath(db_path)
    for suffix in ("", "-wal", "-shm"):
        target = f"{db_path}{suffix}"
        try:
            os.stat(target)
        except FileNotFoundError:
            continue
        except OSError as error:
            if error.errno == errno.ENOENT:
                continue
            raise
        os.chmod(target, 0o600)
        mode = stat.S_IMODE(os.stat(target).st_mode)
        if mode != 0o600:
            raise PermissionError(f"Expected 0600 on {target}, got {oct(mode)}.")


def is_locked_error(error):
    text = str(error).lower()
    return "locked" in text or "busy" in text


def open_rw(db_path):
    os.umask(0o077)
    db_path = os.path.realpath(db_path)
    os.makedirs(os.path.dirname(db_path), mode=0o700, exist_ok=True)
    # Fail before opening or mutating WAL state if an existing file cannot be locked down to 0600.
    tighten_permissions(db_path)
    conn = sqlite3.connect(db_path, timeout=BUSY_TIMEOUT_MS / 1000.0, isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.execute(f"PRAGMA busy_timeout = {BUSY_TIMEOUT_MS}")
    for attempt in range(WRITE_RETRIES):
        try:
            conn.execute("PRAGMA journal_mode = WAL")
            break
        except sqlite3.OperationalError as error:
            if not is_locked_error(error) or attempt + 1 >= WRITE_RETRIES:
                conn.close()
                raise
            time.sleep(RETRY_BASE_SLEEP_S * (attempt + 1))
    try:
        tighten_permissions(db_path)
    except BaseException:
        conn.close()
        raise
    return conn


def open_ro(db_path):
    quoted = quote(os.path.realpath(db_path), safe="/")
    conn = sqlite3.connect(
        f"file:{quoted}?mode=ro", uri=True, timeout=BUSY_TIMEOUT_MS / 1000.0, isolation_level=None
    )
    conn.row_factory = sqlite3.Row
    try:
        conn.execute(f"PRAGMA busy_timeout = {BUSY_TIMEOUT_MS}")
        conn.execute("PRAGMA query_only = ON")
        return conn
    except BaseException:
        conn.close()
        raise


def run_read_tx(conn, fn):
    for attempt in range(WRITE_RETRIES):
        try:
            conn.execute("BEGIN")
            break
        except sqlite3.OperationalError as error:
            if not is_locked_error(error) or attempt + 1 >= WRITE_RETRIES:
                raise
            time.sleep(RETRY_BASE_SLEEP_S * (attempt + 1))
    try:
        result = fn(conn)
        conn.execute("COMMIT")
        return result
    except BaseException:
        try:
            conn.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise


def run_write_tx(conn, fn):
    for attempt in range(WRITE_RETRIES):
        try:
            conn.execute("BEGIN IMMEDIATE")
        except sqlite3.OperationalError as error:
            if not is_locked_error(error) or attempt + 1 >= WRITE_RETRIES:
                raise
            time.sleep(RETRY_BASE_SLEEP_S * (attempt + 1))
            continue
        try:
            result = fn(conn)
            conn.execute("COMMIT")
            return result
        except BaseException:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise


def set_meta(conn, key, value):
    conn.execute(
        "INSERT INTO meta (key, value) VALUES (?, ?) "
        "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        (key, value),
    )


def get_meta_map(conn):
    return {row["key"]: row["value"] for row in conn.execute("SELECT key, value FROM meta")}


def ensure_schema_and_meta(conn, role=None, root=None, scope=None, legacy_md=None, claim_id=None):
    now = utc_now()
    # Execute DDL statement-by-statement so we stay inside the explicit BEGIN IMMEDIATE transaction.
    for statement in SCHEMA_SQL.strip().split(";"):
        sql = statement.strip()
        if sql:
            conn.execute(sql)
    existing = get_meta_map(conn)
    first_init = "schema_version" not in existing
    set_meta(conn, "schema_version", SCHEMA_VERSION)
    if role is not None and role != "":
        set_meta(conn, "role", role)
    if root is not None and root != "":
        set_meta(conn, "root", root)
    if scope is not None:
        set_meta(conn, "scope", scope)
    if "updated_at" not in existing:
        set_meta(conn, "updated_at", now)
    if first_init:
        recorded_legacy = None
        if legacy_md and path_is_regular_file(legacy_md):
            recorded_legacy = legacy_md
            set_meta(conn, "legacy_md_path", legacy_md)
        detail = {"schema_version": SCHEMA_VERSION}
        if recorded_legacy:
            detail["legacy_md_path"] = recorded_legacy
        conn.execute(
            "INSERT INTO events (item_id, at, actor_claim_id, op, detail) VALUES (?, ?, ?, ?, ?)",
            (None, now, claim_id or None, "init", json.dumps(detail, sort_keys=True)),
        )


def legacy_banner_text(meta):
    legacy_path = meta.get("legacy_md_path", "")
    legacy_acked = meta.get("legacy_acked_at", "")
    if legacy_path and not legacy_acked:
        return (
            f"Legacy handoff file (read-only): {legacy_path}. "
            "Migrate active items with handoff.sh upsert, then run handoff.sh ack-legacy."
        )
    return ""


def fetch_snapshot(conn):
    def read(c):
        meta = get_meta_map(c)
        active = list(
            c.execute(
                f"""
                SELECT id, kind, status, title, waiting_on, owner, parent_id, body, expires_at, created_at, updated_at
                FROM items
                WHERE status IN ('open', 'blocked')
                ORDER BY CASE status WHEN 'blocked' THEN 0 ELSE 1 END,
                         {KIND_ORDER_SQL},
                         updated_at DESC,
                         id ASC
                """
            )
        )
        counts = {"done": 0, "dropped": 0}
        for row in c.execute(
            "SELECT status, COUNT(*) AS n FROM items WHERE status IN ('done', 'dropped') GROUP BY status"
        ):
            counts[row["status"]] = int(row["n"])
        return meta, active, counts["done"], counts["dropped"]

    return run_read_tx(conn, read)


def item_to_dict(row):
    return {
        "id": row["id"],
        "kind": row["kind"],
        "status": row["status"],
        "title": row["title"],
        "waiting_on": row["waiting_on"],
        "owner": row["owner"],
        "parent_id": row["parent_id"],
        "body": row["body"],
        "expires_at": row["expires_at"],
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
    }


def format_item_text(item):
    lines = [f"- [{item['status']}] {item['id']} ({item['kind']}): {item['title']}"]
    extras = []
    if item["waiting_on"]:
        extras.append(f"waiting on: {item['waiting_on']}")
    if item["owner"]:
        extras.append(f"owner: {item['owner']}")
    if item["parent_id"]:
        extras.append(f"parent: {item['parent_id']}")
    if item["expires_at"]:
        extras.append(f"expires: {item['expires_at']}")
    if extras:
        lines.append("  " + "; ".join(extras))
    if item["body"]:
        body_one_line = " ".join(item["body"].splitlines())
        if len(body_one_line) > 240:
            body_one_line = body_one_line[:237] + "..."
        lines.append(f"  {body_one_line}")
    return "\n".join(lines)


def compact_item_text(item, max_title=120):
    title = " ".join(item["title"].splitlines())
    if len(title) > max_title:
        title = title[: max(1, max_title - 3)] + "..."
    return f"- [{item['status']}] {item['id']} ({item['kind']}): {title}"


def utf8_len(text):
    return len(text.encode("utf-8"))


def render_show_text(db_path, meta, active_dicts, done_count, dropped_count, max_bytes):
    open_count = sum(1 for item in active_dicts if item["status"] == "open")
    blocked_count = sum(1 for item in active_dicts if item["status"] == "blocked")
    closed_count = done_count + dropped_count
    role = meta.get("role") or "Anderton"
    updated_at = meta.get("updated_at") or "unknown"

    header_lines = [
        f"Handoff DB: {db_path} ({open_count} open, {blocked_count} blocked; updated {updated_at})",
        f"Role: {role}",
    ]
    banner = legacy_banner_text(meta)
    if banner:
        header_lines.append(banner)

    def make_output(shown_lines, omitted):
        lines = list(header_lines)
        if shown_lines:
            lines.append("")
            lines.extend(shown_lines)
        elif omitted == 0:
            lines.append("")
            lines.append("(no active items)")
        lines.append("")
        if omitted > 0:
            lines.append(
                f"{omitted} more active item(s) omitted (limit {max_bytes} bytes). "
                "Run handoff.sh export for full active view."
            )
        lines.append(
            f"Closed: {closed_count} item(s) ({done_count} done, {dropped_count} dropped). "
            "History: handoff.sh log"
        )
        return "\n".join(lines) + "\n"

    shown = []
    for item in active_dicts:
        # Reserve space using the remaining unexamined count so the footer never overflows when shrinking.
        worst_omitted = len(active_dicts) - len(shown)
        full_line = format_item_text(item)
        if utf8_len(make_output(shown + [full_line], max(0, worst_omitted - 1))) <= max_bytes:
            shown.append(full_line)
            continue
        compact = compact_item_text(item)
        if utf8_len(make_output(shown + [compact], max(0, worst_omitted - 1))) <= max_bytes:
            shown.append(compact)
            continue
        # Skip oversized item so smaller subsequent items can still appear.

    result = make_output(shown, len(active_dicts) - len(shown))
    if utf8_len(result) <= max_bytes:
        return result
    # Extreme tiny max_bytes: preserve mandatory notices intact (banner + closed/log footer), or error if they do not fit.
    closed_footer = (
        f"Closed: {closed_count} item(s) ({done_count} done, {dropped_count} dropped). "
        "History: handoff.sh log"
    )
    prefix = [banner] if banner else []
    mandatory_only = "\n".join(prefix + [closed_footer]) + "\n"
    candidates = []
    if active_dicts:
        candidates.append(
            "\n".join(
                prefix + [f"{len(active_dicts)} active item(s) omitted (limit {max_bytes} bytes).", closed_footer]
            )
            + "\n"
        )
        candidates.append("\n".join(prefix + [f"Omitted: {len(active_dicts)} active.", closed_footer]) + "\n")
    candidates.append(mandatory_only)
    for candidate in candidates:
        if utf8_len(candidate) <= max_bytes:
            return candidate
    raise ValueError(
        f"--max-bytes {max_bytes} is too small to fit mandatory handoff notices "
        f"({utf8_len(mandatory_only)} bytes required)."
    )


def render_show_json(db_path, meta, active_dicts, done_count, dropped_count, max_bytes):
    open_count = sum(1 for item in active_dicts if item["status"] == "open")
    blocked_count = sum(1 for item in active_dicts if item["status"] == "blocked")
    closed_count = done_count + dropped_count
    banner = legacy_banner_text(meta)

    def dump(items, omitted):
        payload = {
            "db": db_path,
            "role": meta.get("role") or "",
            "updated_at": meta.get("updated_at") or "unknown",
            "legacy_md_path": meta.get("legacy_md_path") or None,
            "legacy_acked_at": meta.get("legacy_acked_at") or None,
            "active_count": len(active_dicts),
            "open_count": open_count,
            "blocked_count": blocked_count,
            "shown_count": len(items),
            "omitted_count": omitted,
            "closed_count": closed_count,
            "done_count": done_count,
            "dropped_count": dropped_count,
            "log_command": "handoff.sh log",
            "items": items,
        }
        if banner:
            payload["legacy_banner"] = banner
        return json.dumps(payload, separators=(",", ":"), ensure_ascii=False) + "\n"

    kept = []
    for item in active_dicts:
        worst_omitted = len(active_dicts) - len(kept)
        if utf8_len(dump(kept + [item], max(0, worst_omitted - 1))) <= max_bytes:
            kept.append(item)
        # Skip oversized item so smaller subsequent items can still fit.

    result = dump(kept, len(active_dicts) - len(kept))
    if utf8_len(result) <= max_bytes:
        return result
    minimal_payload = {
        "omitted_count": len(active_dicts),
        "closed_count": closed_count,
        "log_command": "handoff.sh log",
        "items": [],
    }
    if banner:
        minimal_payload["legacy_banner"] = banner
    minimal = json.dumps(minimal_payload, separators=(",", ":"), ensure_ascii=False) + "\n"
    if utf8_len(minimal) <= max_bytes:
        return minimal
    raise ValueError(f"--max-bytes {max_bytes} is too small to encode valid JSON output.")


def render_export_md(db_path, meta, active_dicts, done_count, dropped_count):
    role = meta.get("role") or "Anderton"
    updated_at = meta.get("updated_at") or "unknown"
    closed_count = done_count + dropped_count
    lines = [f"# Handoff: {role}", "", f"Updated: {updated_at}  ", f"Store: `{db_path}`"]
    banner = legacy_banner_text(meta)
    if banner:
        lines.extend(["", f"> {banner}"])

    sections = (
        ("work", "## Open work"),
        ("decision", "## Decisions and constraints"),
        ("job", "## Running or scheduled jobs"),
        ("script", "## Helper scripts"),
    )
    for kind, heading in sections:
        lines.extend(["", heading])
        group = [item for item in active_dicts if item["kind"] == kind]
        if not group:
            lines.append("")
            lines.append("_(none)_")
            continue
        lines.append("")
        for item in group:
            lines.append(f"### `{item['id']}` [{item['status']}] — {item['title']}")
            meta_parts = []
            if item["waiting_on"]:
                meta_parts.append(f"waiting on: {item['waiting_on']}")
            if item["owner"]:
                meta_parts.append(f"owner: {item['owner']}")
            if item["parent_id"]:
                meta_parts.append(f"parent: {item['parent_id']}")
            if item["expires_at"]:
                meta_parts.append(f"expires: {item['expires_at']}")
            if meta_parts:
                lines.append("- " + "; ".join(meta_parts))
            if item["body"]:
                lines.append("")
                lines.append(item["body"])
            lines.append("")

    lines.extend(
        [
            "---",
            f"Closed: {closed_count} item(s) ({done_count} done, {dropped_count} dropped). "
            "History: `handoff.sh log`",
        ]
    )
    return "\n".join(lines).rstrip() + "\n"


def cmd_init(args):
    conn = open_rw(args.db)
    try:
        run_write_tx(
            conn,
            lambda c: ensure_schema_and_meta(
                c,
                role=args.role,
                root=args.root,
                scope=args.scope,
                legacy_md=args.legacy_md,
                claim_id=args.claim_id,
            ),
        )
    finally:
        conn.close()
    tighten_permissions(args.db)
    return 0


def cmd_status(args):
    if path_is_regular_file(args.db):
        conn = open_ro(args.db)
        try:
            def read(c):
                meta = get_meta_map(c)
                counts = {"open": 0, "blocked": 0}
                for row in c.execute(
                    "SELECT status, COUNT(*) AS n FROM items WHERE status IN ('open', 'blocked') GROUP BY status"
                ):
                    counts[row["status"]] = int(row["n"])
                return meta, counts

            meta, counts = run_read_tx(conn, read)
        finally:
            conn.close()
        updated = meta.get("updated_at") or "unknown"
        print(
            f"Handoff DB: {args.db} ({counts['open']} open, {counts['blocked']} blocked; updated {updated})."
        )
        return 0
    if args.legacy_md and path_is_regular_file(args.legacy_md):
        print(f"Handoff file: {args.legacy_md} (last changed {mtime_utc(args.legacy_md)}).")
        return 0
    print(f"Handoff DB: {args.db} (not initialized).")
    return 0


def cmd_show(args):
    if args.max_bytes < 1:
        raise ValueError("--max-bytes must be a positive integer.")
    if not path_is_regular_file(args.db):
        meta = {"role": "", "updated_at": "unknown"}
        if args.legacy_md and path_is_regular_file(args.legacy_md):
            meta["legacy_md_path"] = args.legacy_md
        active_dicts, done_count, dropped_count = [], 0, 0
    else:
        conn = open_ro(args.db)
        try:
            meta, active_rows, done_count, dropped_count = fetch_snapshot(conn)
        finally:
            conn.close()
        active_dicts = [item_to_dict(row) for row in active_rows]
    if args.json:
        sys.stdout.write(
            render_show_json(args.db, meta, active_dicts, done_count, dropped_count, args.max_bytes)
        )
    else:
        sys.stdout.write(
            render_show_text(args.db, meta, active_dicts, done_count, dropped_count, args.max_bytes)
        )
    return 0


def cmd_export(args):
    if not path_is_regular_file(args.db):
        meta = {"role": "", "updated_at": "unknown"}
        if args.legacy_md and path_is_regular_file(args.legacy_md):
            meta["legacy_md_path"] = args.legacy_md
        active_dicts, done_count, dropped_count = [], 0, 0
    else:
        conn = open_ro(args.db)
        try:
            meta, active_rows, done_count, dropped_count = fetch_snapshot(conn)
        finally:
            conn.close()
        active_dicts = [item_to_dict(row) for row in active_rows]
    sys.stdout.write(render_export_md(args.db, meta, active_dicts, done_count, dropped_count))
    return 0


def cmd_upsert(args):
    item_id = validate_slug(args.id)
    title = args.title.strip()
    if not title:
        raise ValueError("--title must not be empty.")
    expires_at = validate_iso_timestamp(args.expires_at) if args.expires_at is not None else None
    if args.parent is not None and args.parent != "":
        validate_slug(args.parent)

    conn = open_rw(args.db)
    try:
        def op(c):
            ensure_schema_and_meta(
                c,
                role=args.role,
                root=args.root,
                scope=args.scope,
                legacy_md=args.legacy_md,
                claim_id=args.claim_id,
            )
            now = utc_now()
            existing = c.execute("SELECT * FROM items WHERE id = ?", (item_id,)).fetchone()
            if existing is None:
                action = "create"
                status = args.status or "open"
                waiting_on = (args.waiting_on or None) if args.waiting_on is not None else None
                owner = (args.owner or None) if args.owner is not None else None
                parent_id = (args.parent or None) if args.parent is not None else None
                body = args.body if args.body is not None else ""
                expires_value = expires_at
                created_at = now
            else:
                action = "update"
                if args.status is not None:
                    status = args.status
                elif existing["status"] in ACTIVE_STATUSES:
                    status = existing["status"]
                else:
                    status = "open"
                waiting_on = existing["waiting_on"] if args.waiting_on is None else (args.waiting_on or None)
                owner = existing["owner"] if args.owner is None else (args.owner or None)
                parent_id = existing["parent_id"] if args.parent is None else (args.parent or None)
                body = existing["body"] if args.body is None else args.body
                if args.expires_at is None:
                    expires_value = existing["expires_at"]
                else:
                    expires_value = expires_at
                created_at = existing["created_at"]

            c.execute(
                """
                INSERT INTO items (
                    id, kind, status, title, waiting_on, owner, parent_id, body,
                    expires_at, created_at, updated_at, closed_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
                ON CONFLICT(id) DO UPDATE SET
                    kind = excluded.kind,
                    status = excluded.status,
                    title = excluded.title,
                    waiting_on = excluded.waiting_on,
                    owner = excluded.owner,
                    parent_id = excluded.parent_id,
                    body = excluded.body,
                    expires_at = excluded.expires_at,
                    updated_at = excluded.updated_at,
                    closed_at = NULL
                """,
                (
                    item_id,
                    args.kind,
                    status,
                    title,
                    waiting_on,
                    owner,
                    parent_id,
                    body,
                    expires_value,
                    created_at,
                    now,
                ),
            )
            detail = {
                "action": action,
                "kind": args.kind,
                "status": status,
                "title": title,
                "waiting_on": waiting_on,
                "owner": owner,
                "parent_id": parent_id,
                "expires_at": expires_value,
            }
            if body:
                detail["body"] = body
            c.execute(
                "INSERT INTO events (item_id, at, actor_claim_id, op, detail) VALUES (?, ?, ?, ?, ?)",
                (item_id, now, args.claim_id or None, "upsert", json.dumps(detail, sort_keys=True)),
            )
            set_meta(c, "updated_at", now)
            return action, status

        action, status = run_write_tx(conn, op)
    finally:
        conn.close()
    tighten_permissions(args.db)
    print(f"{action}: {item_id} ({args.kind}, {status})")
    return 0


def cmd_close(args):
    item_id = validate_slug(args.id)
    if not path_is_regular_file(args.db):
        raise ValueError(f"Handoff DB {args.db} does not exist.")
    conn = open_rw(args.db)
    try:
        def op(c):
            existing = c.execute("SELECT id, status FROM items WHERE id = ?", (item_id,)).fetchone()
            if existing is None:
                raise ValueError(f"Item {item_id!r} not found.")
            now = utc_now()
            c.execute(
                "UPDATE items SET status = ?, updated_at = ?, closed_at = ? WHERE id = ?",
                (args.status, now, now, item_id),
            )
            detail = {"previous_status": existing["status"], "status": args.status}
            if args.note:
                detail["note"] = args.note
            c.execute(
                "INSERT INTO events (item_id, at, actor_claim_id, op, detail) VALUES (?, ?, ?, ?, ?)",
                (item_id, now, args.claim_id or None, "close", json.dumps(detail, sort_keys=True)),
            )
            set_meta(c, "updated_at", now)

        run_write_tx(conn, op)
    finally:
        conn.close()
    tighten_permissions(args.db)
    print(f"closed: {item_id} ({args.status})")
    return 0


def cmd_log(args):
    if args.limit < 1:
        raise ValueError("--limit must be a positive integer.")
    if not path_is_regular_file(args.db):
        if args.json:
            print("[]")
        else:
            print("No events.")
        return 0
    conn = open_ro(args.db)
    try:
        def read(c):
            if args.item:
                return list(
                    c.execute(
                        "SELECT seq, item_id, at, actor_claim_id, op, detail FROM events "
                        "WHERE item_id = ? ORDER BY seq DESC LIMIT ?",
                        (args.item, args.limit),
                    )
                )
            return list(
                c.execute(
                    "SELECT seq, item_id, at, actor_claim_id, op, detail FROM events "
                    "ORDER BY seq DESC LIMIT ?",
                    (args.limit,),
                )
            )

        rows = run_read_tx(conn, read)
    finally:
        conn.close()
    if args.json:
        print(json.dumps([dict(row) for row in rows], separators=(",", ":"), ensure_ascii=False))
        return 0
    if not rows:
        print("No events.")
        return 0
    for row in rows:
        target = row["item_id"] or "-"
        actor = f" claim={row['actor_claim_id']}" if row["actor_claim_id"] else ""
        print(f"{row['seq']}\t{row['at']}\t{row['op']}\t{target}{actor}\t{row['detail']}")
    return 0


def cmd_ack_legacy(args):
    if not path_is_regular_file(args.db):
        raise ValueError(f"Handoff DB {args.db} does not exist.")
    conn = open_rw(args.db)
    try:
        def op(c):
            meta = get_meta_map(c)
            legacy_path = meta.get("legacy_md_path", "")
            if not legacy_path:
                return "no legacy handoff file recorded"
            if meta.get("legacy_acked_at"):
                return f"already acknowledged at {meta['legacy_acked_at']}"
            now = utc_now()
            set_meta(c, "legacy_acked_at", now)
            set_meta(c, "updated_at", now)
            c.execute(
                "INSERT INTO events (item_id, at, actor_claim_id, op, detail) VALUES (?, ?, ?, ?, ?)",
                (
                    None,
                    now,
                    args.claim_id or None,
                    "ack-legacy",
                    json.dumps({"legacy_md_path": legacy_path}, sort_keys=True),
                ),
            )
            return f"acknowledged legacy handoff file: {legacy_path}"

        message = run_write_tx(conn, op)
    finally:
        conn.close()
    tighten_permissions(args.db)
    print(message)
    return 0


def build_parser():
    parser = argparse.ArgumentParser(description="Structured SQLite handoff store for Anderton roles.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_init = sub.add_parser("init")
    p_init.add_argument("--db", required=True)
    p_init.add_argument("--role", required=True)
    p_init.add_argument("--root", required=True)
    p_init.add_argument("--scope", default="")
    p_init.add_argument("--legacy-md", default="")
    p_init.add_argument("--claim-id", default="")
    p_init.set_defaults(func=cmd_init)

    p_status = sub.add_parser("status")
    p_status.add_argument("--db", required=True)
    p_status.add_argument("--legacy-md", default="")
    p_status.set_defaults(func=cmd_status)

    p_show = sub.add_parser("show")
    p_show.add_argument("--db", required=True)
    p_show.add_argument("--legacy-md", default="")
    p_show.add_argument("--json", action="store_true")
    p_show.add_argument("--max-bytes", type=int, default=8192)
    p_show.set_defaults(func=cmd_show)

    p_export = sub.add_parser("export")
    p_export.add_argument("--db", required=True)
    p_export.add_argument("--legacy-md", default="")
    p_export.set_defaults(func=cmd_export)

    p_upsert = sub.add_parser("upsert")
    p_upsert.add_argument("--db", required=True)
    p_upsert.add_argument("--role", default="")
    p_upsert.add_argument("--root", default="")
    p_upsert.add_argument("--scope", default="")
    p_upsert.add_argument("--legacy-md", default="")
    p_upsert.add_argument("--claim-id", default="")
    p_upsert.add_argument("--id", required=True)
    p_upsert.add_argument("--kind", required=True, choices=VALID_KINDS)
    p_upsert.add_argument("--title", required=True)
    p_upsert.add_argument("--status", choices=ACTIVE_STATUSES, default=None)
    p_upsert.add_argument("--waiting-on", default=None)
    p_upsert.add_argument("--owner", default=None)
    p_upsert.add_argument("--parent", default=None)
    p_upsert.add_argument("--body", default=None)
    p_upsert.add_argument("--expires-at", default=None)
    p_upsert.set_defaults(func=cmd_upsert)

    p_close = sub.add_parser("close")
    p_close.add_argument("--db", required=True)
    p_close.add_argument("--claim-id", default="")
    p_close.add_argument("id")
    p_close.add_argument("--status", choices=CLOSED_STATUSES, default="done")
    p_close.add_argument("--note", default="")
    p_close.set_defaults(func=cmd_close)

    p_log = sub.add_parser("log")
    p_log.add_argument("--db", required=True)
    p_log.add_argument("--item", default="")
    p_log.add_argument("--limit", type=int, default=20)
    p_log.add_argument("--json", action="store_true")
    p_log.set_defaults(func=cmd_log)

    p_ack = sub.add_parser("ack-legacy")
    p_ack.add_argument("--db", required=True)
    p_ack.add_argument("--claim-id", default="")
    p_ack.set_defaults(func=cmd_ack_legacy)

    return parser


def main():
    os.umask(0o077)
    parser = build_parser()
    args = parser.parse_args()
    try:
        return args.func(args)
    except (ValueError, sqlite3.Error, OSError) as error:
        print(f"handoff.py: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
