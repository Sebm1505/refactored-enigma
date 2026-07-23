#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
DB="$TMP_DIR/test.db"

python3 "$ROOT_DIR/db.py" --db "$DB" init --schema "$ROOT_DIR/schema.sql" >/dev/null
python3 "$ROOT_DIR/db.py" --db "$DB" import-bank --csv "$ROOT_DIR/question_bank.csv" >/dev/null
python3 "$ROOT_DIR/db.py" --db "$DB" upsert-participant \
    --user-id 1001 --chat-id 1001 --username test_user \
    --first-name Test --last-name Participant >/dev/null

attempt=$(python3 "$ROOT_DIR/db.py" --db "$DB" start-attempt --user-id 1001 --test-id demo101)
attempt_id=$(jq -r '.attempt_id' <<<"$attempt")

python3 "$ROOT_DIR/db.py" --db "$DB" record-answer --attempt-id "$attempt_id" --user-id 1001 --position 0 --answer C >/dev/null
python3 "$ROOT_DIR/db.py" --db "$DB" record-answer --attempt-id "$attempt_id" --user-id 1001 --position 1 --answer A >/dev/null
python3 "$ROOT_DIR/db.py" --db "$DB" record-answer --attempt-id "$attempt_id" --user-id 1001 --position 2 --answer 'Photo Synthesis.' >/dev/null
result=$(python3 "$ROOT_DIR/db.py" --db "$DB" record-answer --attempt-id "$attempt_id" --user-id 1001 --position 3 --answer 'oxygen and carbon dioxide')

[[ $(jq -r '.complete' <<<"$result") == true ]]
[[ $(jq -r '.percentage' <<<"$result") == 100.0 ]]

python3 "$ROOT_DIR/db.py" --db "$DB" export-summary --test-id demo101 --output "$TMP_DIR/results.csv" >/dev/null
python3 "$ROOT_DIR/db.py" --db "$DB" export-responses --test-id demo101 --output "$TMP_DIR/responses.csv" >/dev/null
[[ $(wc -l < "$TMP_DIR/results.csv") -eq 2 ]]
[[ $(wc -l < "$TMP_DIR/responses.csv") -eq 5 ]]

echo 'Self-test passed: import, four answers, grading, completion and exports.'
