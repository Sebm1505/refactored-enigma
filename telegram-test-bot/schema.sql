PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;

CREATE TABLE IF NOT EXISTS participants (
    user_id          INTEGER PRIMARY KEY,
    chat_id          INTEGER NOT NULL,
    username         TEXT,
    first_name       TEXT,
    last_name        TEXT,
    participant_code TEXT,
    first_seen_at    TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
    last_seen_at     TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS tests (
    test_id          TEXT PRIMARY KEY,
    title            TEXT NOT NULL,
    current_version  TEXT NOT NULL,
    updated_at       TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS test_versions (
    test_id          TEXT NOT NULL,
    version_hash     TEXT NOT NULL,
    title            TEXT NOT NULL,
    imported_at      TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
    question_count   INTEGER NOT NULL,
    max_points       REAL NOT NULL,
    PRIMARY KEY (test_id, version_hash)
);

CREATE TABLE IF NOT EXISTS questions (
    test_id          TEXT NOT NULL,
    version_hash     TEXT NOT NULL,
    question_id      TEXT NOT NULL,
    position         INTEGER NOT NULL,
    type             TEXT NOT NULL,
    prompt           TEXT NOT NULL,
    option_a         TEXT,
    option_b         TEXT,
    option_c         TEXT,
    option_d         TEXT,
    ideal_answer     TEXT,
    accepted_answers TEXT,
    grading_mode     TEXT NOT NULL,
    points           REAL NOT NULL DEFAULT 1,
    explanation      TEXT,
    active           INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY (test_id, version_hash, question_id),
    UNIQUE (test_id, version_hash, position)
);

CREATE TABLE IF NOT EXISTS attempts (
    attempt_id       INTEGER PRIMARY KEY AUTOINCREMENT,
    test_id          TEXT NOT NULL,
    version_hash     TEXT NOT NULL,
    user_id          INTEGER NOT NULL,
    attempt_number   INTEGER NOT NULL,
    started_at       TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
    completed_at     TEXT,
    status           TEXT NOT NULL DEFAULT 'in_progress',
    current_position INTEGER NOT NULL DEFAULT 0,
    score            REAL NOT NULL DEFAULT 0,
    max_score        REAL NOT NULL,
    percentage       REAL,
    FOREIGN KEY (user_id) REFERENCES participants(user_id)
);

CREATE UNIQUE INDEX IF NOT EXISTS one_active_attempt_per_user
ON attempts(user_id) WHERE status = 'in_progress';

CREATE INDEX IF NOT EXISTS attempts_test_user_idx
ON attempts(test_id, user_id, attempt_number);

CREATE TABLE IF NOT EXISTS responses (
    response_id      INTEGER PRIMARY KEY AUTOINCREMENT,
    attempt_id       INTEGER NOT NULL,
    question_id      TEXT NOT NULL,
    submitted_answer TEXT NOT NULL,
    normalized_answer TEXT,
    is_correct       INTEGER,
    points_awarded   REAL NOT NULL DEFAULT 0,
    answered_at      TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
    FOREIGN KEY (attempt_id) REFERENCES attempts(attempt_id),
    UNIQUE (attempt_id, question_id)
);

CREATE TABLE IF NOT EXISTS bot_state (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
