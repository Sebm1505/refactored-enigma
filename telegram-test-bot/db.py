#!/usr/bin/env python3
"""SQLite and CSV helper for the Bash Telegram test bot."""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import re
import sqlite3
import sys
import unicodedata
from contextlib import contextmanager
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Any, Iterable

REQUIRED_HEADERS = [
    "test_id", "test_title", "question_id", "type", "prompt",
    "option_a", "option_b", "option_c", "option_d", "ideal_answer",
    "accepted_answers", "grading_mode", "points", "explanation", "active",
]
SUPPORTED_TYPES = {"mcq", "tf", "short", "numeric"}
SUPPORTED_MODES = {
    "exact", "contains_all", "any_of", "contains", "regex",
    "numeric_exact", "numeric_tolerance", "none",
}


def emit(payload: Any) -> None:
    print(json.dumps(payload, ensure_ascii=False, separators=(",", ":")))


def connect(db_path: str) -> sqlite3.Connection:
    con = sqlite3.connect(db_path, timeout=30)
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA foreign_keys=ON")
    con.execute("PRAGMA journal_mode=WAL")
    con.execute("PRAGMA busy_timeout=30000")
    return con


@contextmanager
def transaction(con: sqlite3.Connection):
    con.execute("BEGIN IMMEDIATE")
    try:
        yield
    except Exception:
        con.rollback()
        raise
    else:
        con.commit()


def rowdict(row: sqlite3.Row | None) -> dict[str, Any] | None:
    return dict(row) if row is not None else None


def init_db(db_path: str, schema_path: str) -> None:
    Path(db_path).parent.mkdir(parents=True, exist_ok=True)
    schema = Path(schema_path).read_text(encoding="utf-8")
    with connect(db_path) as con:
        con.executescript(schema)
    emit({"ok": True, "db": db_path})


def parse_bool(value: str) -> int:
    return 0 if str(value).strip().lower() in {"0", "false", "no", "off", ""} else 1


def parse_points(value: str, row_number: int) -> float:
    try:
        points = float(value or "1")
    except ValueError as exc:
        raise ValueError(f"Row {row_number}: points must be numeric") from exc
    if points < 0:
        raise ValueError(f"Row {row_number}: points cannot be negative")
    return points


def validate_question(row: dict[str, str], row_number: int) -> None:
    for key in ("test_id", "test_title", "question_id", "type", "prompt", "grading_mode"):
        if not (row.get(key) or "").strip():
            raise ValueError(f"Row {row_number}: {key} is required")

    qtype = row["type"].strip().lower()
    mode = row["grading_mode"].strip().lower()
    if qtype not in SUPPORTED_TYPES:
        raise ValueError(
            f"Row {row_number}: unsupported type '{qtype}'. "
            f"Supported: {', '.join(sorted(SUPPORTED_TYPES))}"
        )
    if mode not in SUPPORTED_MODES:
        raise ValueError(
            f"Row {row_number}: unsupported grading_mode '{mode}'. "
            f"Supported: {', '.join(sorted(SUPPORTED_MODES))}"
        )

    if qtype in {"mcq", "tf"}:
        options = [row.get(f"option_{x}", "").strip() for x in "abcd"]
        if len([x for x in options if x]) < 2:
            raise ValueError(f"Row {row_number}: {qtype} requires at least two options")
        ideal = (row.get("ideal_answer") or "").strip().upper()
        valid_letters = {letter for letter, option in zip("ABCD", options) if option}
        if ideal not in valid_letters:
            raise ValueError(
                f"Row {row_number}: ideal_answer must be one of {sorted(valid_letters)}"
            )


def import_bank(db_path: str, csv_path: str) -> None:
    source = Path(csv_path)
    raw = source.read_bytes()
    version_hash = hashlib.sha256(raw).hexdigest()

    with source.open("r", encoding="utf-8-sig", newline="") as handle:
        reader = csv.DictReader(handle)
        if reader.fieldnames != REQUIRED_HEADERS:
            raise ValueError(
                "CSV headers do not match the required format.\n"
                f"Expected: {','.join(REQUIRED_HEADERS)}\n"
                f"Found: {','.join(reader.fieldnames or [])}"
            )
        rows = []
        positions: dict[str, int] = {}
        seen: set[tuple[str, str]] = set()
        for row_number, row in enumerate(reader, start=2):
            if not any((value or "").strip() for value in row.values()):
                continue
            row = {key: (value or "").strip() for key, value in row.items()}
            row["type"] = row["type"].lower()
            row["grading_mode"] = row["grading_mode"].lower()
            validate_question(row, row_number)
            key = (row["test_id"], row["question_id"])
            if key in seen:
                raise ValueError(f"Row {row_number}: duplicate test_id/question_id {key}")
            seen.add(key)
            positions[row["test_id"]] = positions.get(row["test_id"], 0) + 1
            row["position"] = positions[row["test_id"]]
            row["points_value"] = parse_points(row["points"], row_number)
            row["active_value"] = parse_bool(row["active"])
            rows.append(row)

    if not rows:
        raise ValueError("The question bank contains no questions")

    tests: dict[str, dict[str, Any]] = {}
    for row in rows:
        test = tests.setdefault(
            row["test_id"],
            {"title": row["test_title"], "question_count": 0, "max_points": 0.0},
        )
        if test["title"] != row["test_title"]:
            raise ValueError(f"Test {row['test_id']} has inconsistent titles")
        if row["active_value"]:
            test["question_count"] += 1
            test["max_points"] += row["points_value"]

    with connect(db_path) as con, transaction(con):
        placeholders = ",".join("?" for _ in tests)
        con.execute(
            f"DELETE FROM tests WHERE test_id NOT IN ({placeholders})",
            tuple(tests),
        )
        for test_id, meta in tests.items():
            con.execute(
                """
                INSERT OR IGNORE INTO test_versions
                (test_id, version_hash, title, question_count, max_points)
                VALUES (?, ?, ?, ?, ?)
                """,
                (test_id, version_hash, meta["title"], meta["question_count"], meta["max_points"]),
            )
            con.execute(
                """
                INSERT INTO tests(test_id, title, current_version, updated_at)
                VALUES (?, ?, ?, CURRENT_TIMESTAMP)
                ON CONFLICT(test_id) DO UPDATE SET
                    title=excluded.title,
                    current_version=excluded.current_version,
                    updated_at=CURRENT_TIMESTAMP
                """,
                (test_id, meta["title"], version_hash),
            )

        for row in rows:
            con.execute(
                """
                INSERT OR IGNORE INTO questions(
                    test_id, version_hash, question_id, position, type, prompt,
                    option_a, option_b, option_c, option_d, ideal_answer,
                    accepted_answers, grading_mode, points, explanation, active
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    row["test_id"], version_hash, row["question_id"], row["position"],
                    row["type"], row["prompt"], row["option_a"], row["option_b"],
                    row["option_c"], row["option_d"], row["ideal_answer"],
                    row["accepted_answers"], row["grading_mode"], row["points_value"],
                    row["explanation"], row["active_value"],
                ),
            )

    emit({
        "ok": True,
        "version_hash": version_hash,
        "tests": [
            {"test_id": test_id, **meta} for test_id, meta in sorted(tests.items())
        ],
    })


def upsert_participant(db_path: str, args: argparse.Namespace) -> None:
    with connect(db_path) as con:
        con.execute(
            """
            INSERT INTO participants(user_id, chat_id, username, first_name, last_name)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(user_id) DO UPDATE SET
                chat_id=excluded.chat_id,
                username=excluded.username,
                first_name=excluded.first_name,
                last_name=excluded.last_name,
                last_seen_at=CURRENT_TIMESTAMP
            """,
            (args.user_id, args.chat_id, args.username, args.first_name, args.last_name),
        )
        con.commit()
    emit({"ok": True})


def register_participant(db_path: str, user_id: int, participant_code: str) -> None:
    participant_code = participant_code.strip()
    if not participant_code:
        raise ValueError("Participant code cannot be blank")
    with connect(db_path) as con:
        cur = con.execute(
            "UPDATE participants SET participant_code=?, last_seen_at=CURRENT_TIMESTAMP WHERE user_id=?",
            (participant_code, user_id),
        )
        con.commit()
        if cur.rowcount != 1:
            raise ValueError("Participant not found; send /start first")
    emit({"ok": True, "participant_code": participant_code})


def list_tests(db_path: str) -> None:
    with connect(db_path) as con:
        rows = con.execute(
            """
            SELECT t.test_id, t.title, v.question_count, v.max_points, t.updated_at
            FROM tests t
            JOIN test_versions v
              ON v.test_id=t.test_id AND v.version_hash=t.current_version
            WHERE v.question_count > 0
            ORDER BY t.test_id
            """
        ).fetchall()
    emit([dict(row) for row in rows])


def active_attempt(con: sqlite3.Connection, user_id: int) -> sqlite3.Row | None:
    return con.execute(
        "SELECT * FROM attempts WHERE user_id=? AND status='in_progress' ORDER BY attempt_id DESC LIMIT 1",
        (user_id,),
    ).fetchone()


def start_attempt(db_path: str, user_id: int, test_id: str) -> None:
    with connect(db_path) as con, transaction(con):
        existing = active_attempt(con, user_id)
        if existing is not None:
            payload = dict(existing)
            payload.update({"ok": True, "resumed": True})
            emit(payload)
            return

        test = con.execute(
            """
            SELECT t.test_id, t.title, t.current_version, v.question_count, v.max_points
            FROM tests t
            JOIN test_versions v
              ON v.test_id=t.test_id AND v.version_hash=t.current_version
            WHERE t.test_id=?
            """,
            (test_id,),
        ).fetchone()
        if test is None:
            raise ValueError(f"Unknown test_id: {test_id}")
        if test["question_count"] < 1:
            raise ValueError(f"Test {test_id} has no active questions")

        attempt_number = con.execute(
            "SELECT COALESCE(MAX(attempt_number),0)+1 FROM attempts WHERE user_id=? AND test_id=?",
            (user_id, test_id),
        ).fetchone()[0]
        cur = con.execute(
            """
            INSERT INTO attempts(
                test_id, version_hash, user_id, attempt_number, max_score
            ) VALUES (?, ?, ?, ?, ?)
            """,
            (test_id, test["current_version"], user_id, attempt_number, test["max_points"]),
        )
        attempt_id = cur.lastrowid
        row = con.execute("SELECT * FROM attempts WHERE attempt_id=?", (attempt_id,)).fetchone()
        payload = dict(row)
        payload.update({"ok": True, "resumed": False, "title": test["title"], "question_count": test["question_count"]})
    emit(payload)


def get_status(db_path: str, user_id: int) -> None:
    with connect(db_path) as con:
        row = active_attempt(con, user_id)
        if row is None:
            emit({"ok": True, "active": False})
            return
        count = con.execute(
            "SELECT COUNT(*) FROM questions WHERE test_id=? AND version_hash=? AND active=1",
            (row["test_id"], row["version_hash"]),
        ).fetchone()[0]
        payload = dict(row)
        payload.update({"ok": True, "active": True, "question_count": count})
    emit(payload)


def current_question_from_attempt(con: sqlite3.Connection, attempt: sqlite3.Row) -> sqlite3.Row | None:
    return con.execute(
        """
        SELECT * FROM questions
        WHERE test_id=? AND version_hash=? AND active=1
        ORDER BY position
        LIMIT 1 OFFSET ?
        """,
        (attempt["test_id"], attempt["version_hash"], attempt["current_position"]),
    ).fetchone()


def current_question(db_path: str, attempt_id: int, user_id: int | None) -> None:
    with connect(db_path) as con:
        if user_id is None:
            attempt = con.execute("SELECT * FROM attempts WHERE attempt_id=?", (attempt_id,)).fetchone()
        else:
            attempt = con.execute(
                "SELECT * FROM attempts WHERE attempt_id=? AND user_id=?",
                (attempt_id, user_id),
            ).fetchone()
        if attempt is None:
            raise ValueError("Attempt not found")
        if attempt["status"] != "in_progress":
            emit({"ok": True, "complete": True, **dict(attempt)})
            return
        q = current_question_from_attempt(con, attempt)
        if q is None:
            emit({"ok": True, "complete": True, **dict(attempt)})
            return
        payload = dict(q)
        payload.update({
            "ok": True,
            "complete": False,
            "attempt_id": attempt["attempt_id"],
            "current_position": attempt["current_position"],
        })
    emit(payload)


def normalize_text(value: str) -> str:
    value = unicodedata.normalize("NFKC", value or "").casefold().strip()
    value = re.sub(r"\s+", " ", value)
    value = value.strip(" \t\r\n.,;:!?\"'`“”‘’()[]{}")
    return value


def split_nonempty(value: str, delimiter: str) -> list[str]:
    return [part.strip() for part in (value or "").split(delimiter) if part.strip()]


def decimal_value(value: str) -> Decimal:
    cleaned = re.sub(r"[^0-9eE+\-.]", "", value or "")
    return Decimal(cleaned)


def grade(question: sqlite3.Row, submitted: str) -> tuple[int | None, float, str]:
    qtype = question["type"]
    mode = question["grading_mode"]
    points = float(question["points"])
    normalized = normalize_text(submitted)

    if mode == "none":
        return None, 0.0, normalized

    if qtype in {"mcq", "tf"}:
        correct = submitted.strip().upper() == (question["ideal_answer"] or "").strip().upper()
        return int(correct), points if correct else 0.0, normalized

    accepted = question["accepted_answers"] or ""
    ideal = question["ideal_answer"] or ""
    correct = False

    if mode == "exact":
        candidates = split_nonempty(accepted, "|") or [ideal]
        correct = normalized in {normalize_text(candidate) for candidate in candidates}
    elif mode == "any_of":
        candidates = split_nonempty(accepted, "|") or [ideal]
        correct = normalized in {normalize_text(candidate) for candidate in candidates}
    elif mode == "contains":
        candidates = split_nonempty(accepted, "|") or [ideal]
        correct = any(normalize_text(candidate) in normalized for candidate in candidates)
    elif mode == "contains_all":
        terms = split_nonempty(accepted, ";") or split_nonempty(ideal, ";")
        correct = bool(terms) and all(normalize_text(term) in normalized for term in terms)
    elif mode == "regex":
        pattern = accepted or ideal
        correct = bool(pattern) and re.search(pattern, submitted, flags=re.IGNORECASE) is not None
    elif mode == "numeric_exact":
        try:
            correct = decimal_value(submitted) == decimal_value(ideal)
        except InvalidOperation:
            correct = False
    elif mode == "numeric_tolerance":
        try:
            parts = split_nonempty(accepted, ";")
            target = Decimal(parts[0]) if parts else decimal_value(ideal)
            tolerance = Decimal(parts[1]) if len(parts) > 1 else Decimal("0")
            correct = abs(decimal_value(submitted) - target) <= tolerance
        except (InvalidOperation, IndexError):
            correct = False
    else:
        raise ValueError(f"Unsupported grading mode: {mode}")

    return int(correct), points if correct else 0.0, normalized


def correct_answer_display(question: sqlite3.Row) -> str:
    ideal = (question["ideal_answer"] or "").strip()
    if question["type"] in {"mcq", "tf"} and ideal in "ABCD":
        option = question[f"option_{ideal.lower()}"] or ""
        return f"{ideal}. {option}" if option else ideal
    return ideal or question["accepted_answers"] or ""


def record_answer(db_path: str, attempt_id: int, user_id: int, position: int, submitted: str) -> None:
    with connect(db_path) as con, transaction(con):
        attempt = con.execute(
            "SELECT * FROM attempts WHERE attempt_id=? AND user_id=?",
            (attempt_id, user_id),
        ).fetchone()
        if attempt is None:
            raise ValueError("This answer does not belong to your attempt")
        if attempt["status"] != "in_progress":
            raise ValueError("This attempt is already complete")
        if attempt["current_position"] != position:
            raise ValueError("That question is no longer active")

        question = current_question_from_attempt(con, attempt)
        if question is None:
            raise ValueError("No active question was found")

        is_correct, points_awarded, normalized = grade(question, submitted)
        con.execute(
            """
            INSERT INTO responses(
                attempt_id, question_id, submitted_answer, normalized_answer,
                is_correct, points_awarded
            ) VALUES (?, ?, ?, ?, ?, ?)
            """,
            (
                attempt_id, question["question_id"], submitted, normalized,
                is_correct, points_awarded,
            ),
        )

        new_position = attempt["current_position"] + 1
        new_score = float(attempt["score"]) + points_awarded
        question_count = con.execute(
            "SELECT COUNT(*) FROM questions WHERE test_id=? AND version_hash=? AND active=1",
            (attempt["test_id"], attempt["version_hash"]),
        ).fetchone()[0]
        complete = new_position >= question_count
        percentage = round((new_score / float(attempt["max_score"]) * 100), 2) if attempt["max_score"] else 0.0

        if complete:
            con.execute(
                """
                UPDATE attempts SET current_position=?, score=?, percentage=?,
                    status='completed', completed_at=CURRENT_TIMESTAMP
                WHERE attempt_id=?
                """,
                (new_position, new_score, percentage, attempt_id),
            )
        else:
            con.execute(
                "UPDATE attempts SET current_position=?, score=? WHERE attempt_id=?",
                (new_position, new_score, attempt_id),
            )

        payload = {
            "ok": True,
            "attempt_id": attempt_id,
            "question_id": question["question_id"],
            "is_correct": None if is_correct is None else bool(is_correct),
            "points_awarded": points_awarded,
            "possible_points": float(question["points"]),
            "correct_answer": correct_answer_display(question),
            "explanation": question["explanation"] or "",
            "complete": complete,
            "score": new_score,
            "max_score": float(attempt["max_score"]),
            "percentage": percentage if complete else None,
            "next_position": new_position,
        }
    emit(payload)


def cancel_attempt(db_path: str, user_id: int) -> None:
    with connect(db_path) as con:
        cur = con.execute(
            """
            UPDATE attempts SET status='cancelled', completed_at=CURRENT_TIMESTAMP
            WHERE user_id=? AND status='in_progress'
            """,
            (user_id,),
        )
        con.commit()
    emit({"ok": True, "cancelled": cur.rowcount})


def get_state(db_path: str, key: str, default: str = "0") -> None:
    with connect(db_path) as con:
        row = con.execute("SELECT value FROM bot_state WHERE key=?", (key,)).fetchone()
    emit({"ok": True, "key": key, "value": row["value"] if row else default})


def set_state(db_path: str, key: str, value: str) -> None:
    with connect(db_path) as con:
        con.execute(
            """
            INSERT INTO bot_state(key,value) VALUES (?,?)
            ON CONFLICT(key) DO UPDATE SET value=excluded.value
            """,
            (key, value),
        )
        con.commit()
    emit({"ok": True})


def summary(db_path: str, test_id: str) -> None:
    with connect(db_path) as con:
        row = con.execute(
            """
            SELECT
                COUNT(*) AS completed_attempts,
                COUNT(DISTINCT user_id) AS participants,
                ROUND(AVG(percentage),2) AS average_percentage,
                ROUND(MIN(percentage),2) AS minimum_percentage,
                ROUND(MAX(percentage),2) AS maximum_percentage
            FROM attempts
            WHERE test_id=? AND status='completed'
            """,
            (test_id,),
        ).fetchone()
        in_progress = con.execute(
            "SELECT COUNT(*) FROM attempts WHERE test_id=? AND status='in_progress'",
            (test_id,),
        ).fetchone()[0]
    payload = dict(row)
    payload.update({"ok": True, "test_id": test_id, "in_progress": in_progress})
    emit(payload)


def export_summary(db_path: str, test_id: str, output: str) -> None:
    Path(output).parent.mkdir(parents=True, exist_ok=True)
    with connect(db_path) as con:
        rows = con.execute(
            """
            SELECT
                a.attempt_id, a.test_id, a.version_hash, a.attempt_number,
                p.participant_code, p.user_id AS telegram_user_id,
                p.username, p.first_name, p.last_name,
                a.score, a.max_score, a.percentage, a.status,
                a.started_at, a.completed_at,
                CASE WHEN a.completed_at IS NOT NULL THEN
                    ROUND((julianday(a.completed_at)-julianday(a.started_at))*24*60,2)
                END AS duration_minutes
            FROM attempts a
            JOIN participants p ON p.user_id=a.user_id
            WHERE a.test_id=?
            ORDER BY a.started_at, a.attempt_id
            """,
            (test_id,),
        ).fetchall()
    fieldnames = [
        "attempt_id", "test_id", "version_hash", "attempt_number",
        "participant_code", "telegram_user_id", "username", "first_name",
        "last_name", "score", "max_score", "percentage", "status",
        "started_at", "completed_at", "duration_minutes",
    ]
    with open(output, "w", encoding="utf-8-sig", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(dict(row) for row in rows)
    emit({"ok": True, "path": output, "rows": len(rows)})


def export_responses(db_path: str, test_id: str, output: str) -> None:
    Path(output).parent.mkdir(parents=True, exist_ok=True)
    with connect(db_path) as con:
        rows = con.execute(
            """
            SELECT
                r.response_id, r.attempt_id, a.test_id, a.attempt_number,
                p.participant_code, p.user_id AS telegram_user_id,
                p.username, p.first_name, p.last_name,
                r.question_id, q.prompt, r.submitted_answer,
                r.is_correct, r.points_awarded, q.points AS possible_points,
                r.answered_at
            FROM responses r
            JOIN attempts a ON a.attempt_id=r.attempt_id
            JOIN participants p ON p.user_id=a.user_id
            JOIN questions q
              ON q.test_id=a.test_id AND q.version_hash=a.version_hash
             AND q.question_id=r.question_id
            WHERE a.test_id=?
            ORDER BY a.attempt_id, q.position
            """,
            (test_id,),
        ).fetchall()
    fieldnames = [
        "response_id", "attempt_id", "test_id", "attempt_number",
        "participant_code", "telegram_user_id", "username", "first_name",
        "last_name", "question_id", "prompt", "submitted_answer",
        "is_correct", "points_awarded", "possible_points", "answered_at",
    ]
    with open(output, "w", encoding="utf-8-sig", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(dict(row) for row in rows)
    emit({"ok": True, "path": output, "rows": len(rows)})


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser()
    p.add_argument("--db", required=True)
    sub = p.add_subparsers(dest="command", required=True)

    x = sub.add_parser("init")
    x.add_argument("--schema", required=True)

    x = sub.add_parser("import-bank")
    x.add_argument("--csv", required=True)

    x = sub.add_parser("upsert-participant")
    x.add_argument("--user-id", type=int, required=True)
    x.add_argument("--chat-id", type=int, required=True)
    x.add_argument("--username", default="")
    x.add_argument("--first-name", default="")
    x.add_argument("--last-name", default="")

    x = sub.add_parser("register")
    x.add_argument("--user-id", type=int, required=True)
    x.add_argument("--participant-code", required=True)

    sub.add_parser("list-tests")

    x = sub.add_parser("start-attempt")
    x.add_argument("--user-id", type=int, required=True)
    x.add_argument("--test-id", required=True)

    x = sub.add_parser("status")
    x.add_argument("--user-id", type=int, required=True)

    x = sub.add_parser("current-question")
    x.add_argument("--attempt-id", type=int, required=True)
    x.add_argument("--user-id", type=int)

    x = sub.add_parser("record-answer")
    x.add_argument("--attempt-id", type=int, required=True)
    x.add_argument("--user-id", type=int, required=True)
    x.add_argument("--position", type=int, required=True)
    x.add_argument("--answer", required=True)

    x = sub.add_parser("cancel")
    x.add_argument("--user-id", type=int, required=True)

    x = sub.add_parser("get-state")
    x.add_argument("--key", required=True)
    x.add_argument("--default", default="0")

    x = sub.add_parser("set-state")
    x.add_argument("--key", required=True)
    x.add_argument("--value", required=True)

    x = sub.add_parser("summary")
    x.add_argument("--test-id", required=True)

    x = sub.add_parser("export-summary")
    x.add_argument("--test-id", required=True)
    x.add_argument("--output", required=True)

    x = sub.add_parser("export-responses")
    x.add_argument("--test-id", required=True)
    x.add_argument("--output", required=True)
    return p


def main() -> int:
    args = parser().parse_args()
    try:
        if args.command == "init":
            init_db(args.db, args.schema)
        elif args.command == "import-bank":
            import_bank(args.db, args.csv)
        elif args.command == "upsert-participant":
            upsert_participant(args.db, args)
        elif args.command == "register":
            register_participant(args.db, args.user_id, args.participant_code)
        elif args.command == "list-tests":
            list_tests(args.db)
        elif args.command == "start-attempt":
            start_attempt(args.db, args.user_id, args.test_id)
        elif args.command == "status":
            get_status(args.db, args.user_id)
        elif args.command == "current-question":
            current_question(args.db, args.attempt_id, args.user_id)
        elif args.command == "record-answer":
            record_answer(args.db, args.attempt_id, args.user_id, args.position, args.answer)
        elif args.command == "cancel":
            cancel_attempt(args.db, args.user_id)
        elif args.command == "get-state":
            get_state(args.db, args.key, args.default)
        elif args.command == "set-state":
            set_state(args.db, args.key, args.value)
        elif args.command == "summary":
            summary(args.db, args.test_id)
        elif args.command == "export-summary":
            export_summary(args.db, args.test_id, args.output)
        elif args.command == "export-responses":
            export_responses(args.db, args.test_id, args.output)
        else:
            raise ValueError("Unknown command")
        return 0
    except (ValueError, sqlite3.Error, OSError, re.error) as exc:
        emit({"ok": False, "error": str(exc)})
        return 1


if __name__ == "__main__":
    sys.exit(main())
