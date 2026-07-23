#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$ROOT_DIR/config.env}"
SCHEMA_FILE="$ROOT_DIR/schema.sql"
DB_HELPER="$ROOT_DIR/db.py"

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

fail() {
    log "ERROR: $*"
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || fail "Missing dependency: $1"
}

resolve_path() {
    local value="$1"
    if [[ "$value" == /* ]]; then
        printf '%s' "$value"
    else
        printf '%s' "$ROOT_DIR/${value#./}"
    fi
}

load_config() {
    [[ -f "$CONFIG_FILE" ]] || fail "Missing $CONFIG_FILE. Run ./setup.sh first."
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"

    : "${BOT_TOKEN:?BOT_TOKEN is required in config.env}"
    DB_PATH="$(resolve_path "${DB_PATH:-data/test_results.db}")"
    QUESTION_BANK="$(resolve_path "${QUESTION_BANK:-question_bank.csv}")"
    ADMIN_IDS="${ADMIN_IDS:-}"
    PASS_PERCENT="${PASS_PERCENT:-50}"
    SHOW_FEEDBACK="${SHOW_FEEDBACK:-1}"
    AUTO_IMPORT="${AUTO_IMPORT:-1}"
    API_BASE="https://api.telegram.org/bot${BOT_TOKEN}"
}

load_paths_without_token() {
    local configured_db="data/test_results.db"
    local configured_bank="question_bank.csv"
    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck source=/dev/null
        source "$CONFIG_FILE"
        configured_db="${DB_PATH:-$configured_db}"
        configured_bank="${QUESTION_BANK:-$configured_bank}"
    fi
    DB_PATH="$(resolve_path "$configured_db")"
    QUESTION_BANK="$(resolve_path "$configured_bank")"
}

db_call() {
    python3 "$DB_HELPER" --db "$DB_PATH" "$@"
}

initialize_database() {
    mkdir -p "$(dirname -- "$DB_PATH")" "$ROOT_DIR/exports" "$ROOT_DIR/logs"
    db_call init --schema "$SCHEMA_FILE" >/dev/null
}

import_question_bank() {
    [[ -f "$QUESTION_BANK" ]] || fail "Question bank not found: $QUESTION_BANK"
    local result
    if ! result=$(db_call import-bank --csv "$QUESTION_BANK"); then
        log "$result"
        return 1
    fi
    log "Question bank loaded: $(jq -r '[.tests[] | "\(.test_id) (\(.question_count) questions)"] | join(", ")' <<<"$result")"
}

tg_json() {
    local method="$1"
    local payload="$2"
    curl --silent --show-error --fail-with-body \
        --connect-timeout 15 --max-time 45 --retry 3 --retry-delay 2 \
        -H 'Content-Type: application/json' \
        -d "$payload" \
        "$API_BASE/$method"
}

send_message() {
    local chat_id="$1"
    local text="$2"
    local reply_markup="${3:-}"
    local payload

    if [[ -n "$reply_markup" ]]; then
        payload=$(jq -nc \
            --argjson chat_id "$chat_id" \
            --arg text "$text" \
            --argjson reply_markup "$reply_markup" \
            '{chat_id:$chat_id,text:$text,reply_markup:$reply_markup,disable_web_page_preview:true}')
    else
        payload=$(jq -nc \
            --argjson chat_id "$chat_id" \
            --arg text "$text" \
            '{chat_id:$chat_id,text:$text,disable_web_page_preview:true}')
    fi

    tg_json sendMessage "$payload" >/dev/null || log "Failed to send message to $chat_id"
}

answer_callback() {
    local callback_id="$1"
    local text="${2:-}"
    local payload
    payload=$(jq -nc --arg callback_query_id "$callback_id" --arg text "$text" \
        '{callback_query_id:$callback_query_id,text:$text}')
    tg_json answerCallbackQuery "$payload" >/dev/null || true
}

remove_inline_keyboard() {
    local chat_id="$1"
    local message_id="$2"
    local payload
    payload=$(jq -nc --argjson chat_id "$chat_id" --argjson message_id "$message_id" \
        '{chat_id:$chat_id,message_id:$message_id,reply_markup:{inline_keyboard:[]}}')
    tg_json editMessageReplyMarkup "$payload" >/dev/null || true
}

send_document() {
    local chat_id="$1"
    local path="$2"
    local caption="$3"
    curl --silent --show-error --fail-with-body \
        --connect-timeout 15 --max-time 120 --retry 2 \
        -F "chat_id=$chat_id" \
        -F "document=@$path" \
        -F "caption=$caption" \
        "$API_BASE/sendDocument" >/dev/null
}

is_admin() {
    local user_id="$1"
    local id
    IFS=',' read -r -a ids <<<"$ADMIN_IDS"
    for id in "${ids[@]:-}"; do
        id="${id//[[:space:]]/}"
        [[ -n "$id" && "$id" == "$user_id" ]] && return 0
    done
    return 1
}

upsert_participant() {
    local user_id="$1" chat_id="$2" username="$3" first_name="$4" last_name="$5"
    db_call upsert-participant \
        --user-id "$user_id" --chat-id "$chat_id" \
        --username "$username" --first-name "$first_name" --last-name "$last_name" \
        >/dev/null || log "Could not update participant $user_id"
}

format_number() {
    local value="$1"
    python3 - "$value" <<'PY'
import sys
n = float(sys.argv[1])
print(int(n) if n.is_integer() else f"{n:g}")
PY
}

show_tests() {
    local chat_id="$1"
    local tests text
    if ! tests=$(db_call list-tests); then
        send_message "$chat_id" "I could not read the test list."
        return
    fi
    if [[ $(jq 'length' <<<"$tests") -eq 0 ]]; then
        send_message "$chat_id" "No active tests are available."
        return
    fi

    text="Available tests:"
    while IFS= read -r row; do
        local test_id title count points
        test_id=$(jq -r '.test_id' <<<"$row")
        title=$(jq -r '.title' <<<"$row")
        count=$(jq -r '.question_count' <<<"$row")
        points=$(jq -r '.max_points' <<<"$row")
        text+=$'\n\n'"$test_id — $title"$'\n'"$count questions, $(format_number "$points") points"$'\n'"Start: /start $test_id"
    done < <(jq -c '.[]' <<<"$tests")
    send_message "$chat_id" "$text"
}

send_help() {
    local chat_id="$1"
    send_message "$chat_id" "Commands:
/tests — list available tests
/start TEST_ID — start or resume a test
/status — show your current progress
/register YOUR_ID — save a student or employee ID
/cancel — cancel your current attempt
/whoami — show your Telegram user ID
/help — show this help

Complete tests in a private chat with this bot."
}

send_question() {
    local chat_id="$1" user_id="$2" attempt_id="$3"
    local q status total index points question_text qtype markup option letter lower callback

    if ! q=$(db_call current-question --attempt-id "$attempt_id" --user-id "$user_id"); then
        send_message "$chat_id" "I could not load the next question. Send /status to resume."
        return
    fi

    if [[ $(jq -r '.complete' <<<"$q") == "true" ]]; then
        return
    fi

    status=$(db_call status --user-id "$user_id")
    total=$(jq -r '.question_count' <<<"$status")
    index=$(( $(jq -r '.current_position' <<<"$q") + 1 ))
    points=$(format_number "$(jq -r '.points' <<<"$q")")
    qtype=$(jq -r '.type' <<<"$q")
    question_text="Question $index of $total — $points point(s)"$'\n\n'"$(jq -r '.prompt' <<<"$q")"

    if [[ "$qtype" == "mcq" || "$qtype" == "tf" ]]; then
        markup='[]'
        for letter in A B C D; do
            lower=$(tr '[:upper:]' '[:lower:]' <<<"$letter")
            option=$(jq -r --arg key "option_$lower" '.[$key] // ""' <<<"$q")
            [[ -z "$option" ]] && continue
            callback="ans:${attempt_id}:$(jq -r '.current_position' <<<"$q"):${letter}"
            markup=$(jq -nc \
                --argjson existing "$markup" \
                --arg text "$letter. $option" \
                --arg data "$callback" \
                '$existing + [[{text:$text,callback_data:$data}]]')
        done
        markup=$(jq -nc --argjson keyboard "$markup" '{inline_keyboard:$keyboard}')
        send_message "$chat_id" "$question_text" "$markup"
    else
        question_text+=$'\n\n'"Reply to this message with your answer."
        send_message "$chat_id" "$question_text"
    fi
}

send_feedback_and_continue() {
    local chat_id="$1" user_id="$2" result="$3"
    local complete correct feedback explanation correct_answer awarded possible score max_score pct attempt_id pass_label

    complete=$(jq -r '.complete' <<<"$result")
    correct=$(jq -r '.is_correct' <<<"$result")
    awarded=$(format_number "$(jq -r '.points_awarded' <<<"$result")")
    possible=$(format_number "$(jq -r '.possible_points' <<<"$result")")
    explanation=$(jq -r '.explanation // ""' <<<"$result")
    correct_answer=$(jq -r '.correct_answer // ""' <<<"$result")
    attempt_id=$(jq -r '.attempt_id' <<<"$result")

    if [[ "$SHOW_FEEDBACK" == "1" ]]; then
        if [[ "$correct" == "true" ]]; then
            feedback="Correct. +$awarded/$possible point(s)."
        elif [[ "$correct" == "false" ]]; then
            feedback="Incorrect. +$awarded/$possible point(s)."
            [[ -n "$correct_answer" ]] && feedback+=$'\n'"Correct answer: $correct_answer"
        else
            feedback="Answer recorded."
        fi
        [[ -n "$explanation" ]] && feedback+=$'\n'"$explanation"
        send_message "$chat_id" "$feedback"
    fi

    if [[ "$complete" == "true" ]]; then
        score=$(format_number "$(jq -r '.score' <<<"$result")")
        max_score=$(format_number "$(jq -r '.max_score' <<<"$result")")
        pct=$(jq -r '.percentage' <<<"$result")
        if python3 - "$pct" "$PASS_PERCENT" <<'PY'
import sys
raise SystemExit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)
PY
        then
            pass_label="Pass"
        else
            pass_label="Not passed"
        fi
        send_message "$chat_id" "Test complete.

Score: $score/$max_score
Percentage: $pct%
Result: $pass_label"
    else
        send_question "$chat_id" "$user_id" "$attempt_id"
    fi
}

start_test() {
    local chat_id="$1" user_id="$2" test_id="$3"
    local result attempt_id resumed title
    if ! result=$(db_call start-attempt --user-id "$user_id" --test-id "$test_id"); then
        send_message "$chat_id" "$(jq -r '.error // "Could not start the test."' <<<"$result" 2>/dev/null || echo 'Could not start the test.')"
        return
    fi
    attempt_id=$(jq -r '.attempt_id' <<<"$result")
    resumed=$(jq -r '.resumed' <<<"$result")
    title=$(jq -r '.title // .test_id' <<<"$result")
    if [[ "$resumed" == "true" ]]; then
        send_message "$chat_id" "Resuming your active test: $(jq -r '.test_id' <<<"$result")."
    else
        send_message "$chat_id" "Starting: $title
Attempt: $(jq -r '.attempt_number' <<<"$result")

Your answers and score will be recorded."
    fi
    send_question "$chat_id" "$user_id" "$attempt_id"
}

handle_text_answer() {
    local chat_id="$1" user_id="$2" text="$3"
    local status attempt_id q qtype position result
    if ! status=$(db_call status --user-id "$user_id"); then
        send_message "$chat_id" "I could not read your test status."
        return
    fi
    if [[ $(jq -r '.active' <<<"$status") != "true" ]]; then
        send_message "$chat_id" "You do not have an active test. Send /tests to begin."
        return
    fi
    attempt_id=$(jq -r '.attempt_id' <<<"$status")
    q=$(db_call current-question --attempt-id "$attempt_id" --user-id "$user_id")
    qtype=$(jq -r '.type' <<<"$q")
    position=$(jq -r '.current_position' <<<"$q")

    if [[ "$qtype" == "mcq" || "$qtype" == "tf" ]]; then
        send_message "$chat_id" "Please select one of the answer buttons."
        return
    fi

    if ! result=$(db_call record-answer \
        --attempt-id "$attempt_id" --user-id "$user_id" \
        --position "$position" --answer "$text"); then
        send_message "$chat_id" "$(jq -r '.error // "Could not record that answer."' <<<"$result" 2>/dev/null || echo 'Could not record that answer.')"
        return
    fi
    send_feedback_and_continue "$chat_id" "$user_id" "$result"
}

admin_summary() {
    local chat_id="$1" test_id="$2" result
    if ! result=$(db_call summary --test-id "$test_id"); then
        send_message "$chat_id" "Could not produce the summary."
        return
    fi
    send_message "$chat_id" "Results for $test_id:
Completed attempts: $(jq -r '.completed_attempts' <<<"$result")
Unique participants: $(jq -r '.participants' <<<"$result")
In progress: $(jq -r '.in_progress' <<<"$result")
Average: $(jq -r '.average_percentage // "—"' <<<"$result")%
Minimum: $(jq -r '.minimum_percentage // "—"' <<<"$result")%
Maximum: $(jq -r '.maximum_percentage // "—"' <<<"$result")%"
}

admin_export() {
    local chat_id="$1" test_id="$2" kind="$3" stamp path result
    stamp=$(date '+%Y%m%d_%H%M%S')
    if [[ "$kind" == "responses" ]]; then
        path="$ROOT_DIR/exports/${test_id}_responses_${stamp}.csv"
        if ! result=$(db_call export-responses --test-id "$test_id" --output "$path"); then
            send_message "$chat_id" "Could not export detailed responses."
            return
        fi
        send_document "$chat_id" "$path" "Detailed responses for $test_id" || send_message "$chat_id" "The report was created but could not be sent."
    else
        path="$ROOT_DIR/exports/${test_id}_results_${stamp}.csv"
        if ! result=$(db_call export-summary --test-id "$test_id" --output "$path"); then
            send_message "$chat_id" "Could not export results."
            return
        fi
        send_document "$chat_id" "$path" "Results for $test_id" || send_message "$chat_id" "The report was created but could not be sent."
    fi
}

process_message() {
    local update="$1"
    local chat_id user_id username first_name last_name chat_type text first command argument result status
    chat_id=$(jq -r '.message.chat.id' <<<"$update")
    chat_type=$(jq -r '.message.chat.type' <<<"$update")
    user_id=$(jq -r '.message.from.id' <<<"$update")
    username=$(jq -r '.message.from.username // ""' <<<"$update")
    first_name=$(jq -r '.message.from.first_name // ""' <<<"$update")
    last_name=$(jq -r '.message.from.last_name // ""' <<<"$update")
    text=$(jq -r '.message.text // ""' <<<"$update")

    upsert_participant "$user_id" "$chat_id" "$username" "$first_name" "$last_name"

    if [[ "$chat_type" != "private" ]]; then
        send_message "$chat_id" "Please open a private chat with me to take a test."
        return
    fi
    [[ -z "$text" ]] && return

    if [[ "$text" == /* ]]; then
        first=${text%%[[:space:]]*}
        command=${first%%@*}
        argument=${text#"$first"}
        argument="${argument#${argument%%[![:space:]]*}}"

        case "$command" in
            /start)
                if [[ -n "$argument" ]]; then
                    start_test "$chat_id" "$user_id" "$argument"
                else
                    send_help "$chat_id"
                    show_tests "$chat_id"
                fi
                ;;
            /tests)
                show_tests "$chat_id"
                ;;
            /help)
                send_help "$chat_id"
                ;;
            /whoami)
                send_message "$chat_id" "Your Telegram user ID is: $user_id"
                ;;
            /register)
                if [[ -z "$argument" ]]; then
                    send_message "$chat_id" "Usage: /register YOUR_STUDENT_OR_EMPLOYEE_ID"
                elif result=$(db_call register --user-id "$user_id" --participant-code "$argument"); then
                    send_message "$chat_id" "Your participant ID has been saved as: $argument"
                else
                    send_message "$chat_id" "Could not save that participant ID."
                fi
                ;;
            /status)
                status=$(db_call status --user-id "$user_id")
                if [[ $(jq -r '.active' <<<"$status") == "true" ]]; then
                    send_message "$chat_id" "Active test: $(jq -r '.test_id' <<<"$status")
Progress: $(jq -r '.current_position' <<<"$status")/$(jq -r '.question_count' <<<"$status") answered
Current score: $(format_number "$(jq -r '.score' <<<"$status")")/$(format_number "$(jq -r '.max_score' <<<"$status")")"
                    send_question "$chat_id" "$user_id" "$(jq -r '.attempt_id' <<<"$status")"
                else
                    send_message "$chat_id" "You do not have an active test. Send /tests to begin."
                fi
                ;;
            /cancel)
                result=$(db_call cancel --user-id "$user_id")
                if [[ $(jq -r '.cancelled' <<<"$result") -gt 0 ]]; then
                    send_message "$chat_id" "Your active attempt has been cancelled."
                else
                    send_message "$chat_id" "You do not have an active attempt."
                fi
                ;;
            /summary|/results)
                if ! is_admin "$user_id"; then
                    send_message "$chat_id" "This command is restricted to administrators."
                elif [[ -z "$argument" ]]; then
                    send_message "$chat_id" "Usage: /summary TEST_ID"
                else
                    admin_summary "$chat_id" "$argument"
                fi
                ;;
            /export)
                if ! is_admin "$user_id"; then
                    send_message "$chat_id" "This command is restricted to administrators."
                elif [[ -z "$argument" ]]; then
                    send_message "$chat_id" "Usage: /export TEST_ID"
                else
                    admin_export "$chat_id" "$argument" "summary"
                fi
                ;;
            /exportresponses)
                if ! is_admin "$user_id"; then
                    send_message "$chat_id" "This command is restricted to administrators."
                elif [[ -z "$argument" ]]; then
                    send_message "$chat_id" "Usage: /exportresponses TEST_ID"
                else
                    admin_export "$chat_id" "$argument" "responses"
                fi
                ;;
            /reload)
                if ! is_admin "$user_id"; then
                    send_message "$chat_id" "This command is restricted to administrators."
                elif import_question_bank; then
                    send_message "$chat_id" "The question bank has been reloaded successfully."
                else
                    send_message "$chat_id" "The question bank could not be reloaded. Check the server log."
                fi
                ;;
            *)
                send_help "$chat_id"
                ;;
        esac
    else
        handle_text_answer "$chat_id" "$user_id" "$text"
    fi
}

process_callback() {
    local update="$1"
    local callback_id data user_id chat_id message_id username first_name last_name attempt_id position answer result
    callback_id=$(jq -r '.callback_query.id' <<<"$update")
    data=$(jq -r '.callback_query.data // ""' <<<"$update")
    user_id=$(jq -r '.callback_query.from.id' <<<"$update")
    chat_id=$(jq -r '.callback_query.message.chat.id' <<<"$update")
    message_id=$(jq -r '.callback_query.message.message_id' <<<"$update")
    username=$(jq -r '.callback_query.from.username // ""' <<<"$update")
    first_name=$(jq -r '.callback_query.from.first_name // ""' <<<"$update")
    last_name=$(jq -r '.callback_query.from.last_name // ""' <<<"$update")

    upsert_participant "$user_id" "$chat_id" "$username" "$first_name" "$last_name"
    answer_callback "$callback_id" "Answer received"

    if [[ "$data" =~ ^ans:([0-9]+):([0-9]+):([A-D])$ ]]; then
        attempt_id="${BASH_REMATCH[1]}"
        position="${BASH_REMATCH[2]}"
        answer="${BASH_REMATCH[3]}"
        if ! result=$(db_call record-answer \
            --attempt-id "$attempt_id" --user-id "$user_id" \
            --position "$position" --answer "$answer"); then
            send_message "$chat_id" "$(jq -r '.error // "That answer could not be recorded."' <<<"$result" 2>/dev/null || echo 'That answer could not be recorded.')"
            return
        fi
        remove_inline_keyboard "$chat_id" "$message_id"
        send_feedback_and_continue "$chat_id" "$user_id" "$result"
    else
        send_message "$chat_id" "That button is no longer valid. Send /status to continue."
    fi
}

process_update() {
    local update="$1"
    if jq -e '.callback_query' >/dev/null <<<"$update"; then
        process_callback "$update"
    elif jq -e '.message' >/dev/null <<<"$update"; then
        process_message "$update"
    fi
}

set_commands() {
    local commands payload
    commands='[
      {"command":"tests","description":"List available tests"},
      {"command":"start","description":"Start or resume a test"},
      {"command":"status","description":"Show current progress"},
      {"command":"register","description":"Save your participant ID"},
      {"command":"cancel","description":"Cancel the active attempt"},
      {"command":"whoami","description":"Show your Telegram user ID"},
      {"command":"help","description":"Show instructions"}
    ]'
    payload=$(jq -nc --argjson commands "$commands" '{commands:$commands}')
    tg_json setMyCommands "$payload" >/dev/null
    log "Telegram commands configured"
}

run_bot() {
    local identity offset payload response update_id next_offset
    identity=$(tg_json getMe '{}') || fail "Could not connect to Telegram. Check BOT_TOKEN and internet access."
    [[ $(jq -r '.ok' <<<"$identity") == "true" ]] || fail "Telegram rejected the bot token."
    log "Connected as @$(jq -r '.result.username' <<<"$identity")"

    tg_json deleteWebhook '{"drop_pending_updates":false}' >/dev/null \
        || log "Could not remove an existing webhook"
    set_commands || log "Could not configure command menu"
    offset=$(db_call get-state --key update_offset --default 0 | jq -r '.value')
    trap 'log "Bot stopped"; exit 0' INT TERM

    while true; do
        payload=$(jq -nc \
            --argjson offset "$offset" \
            '{offset:$offset,timeout:25,allowed_updates:["message","callback_query"]}')
        if ! response=$(tg_json getUpdates "$payload"); then
            log "getUpdates failed; retrying"
            sleep 3
            continue
        fi
        if [[ $(jq -r '.ok' <<<"$response") != "true" ]]; then
            log "Telegram API error: $(jq -c '.description // .' <<<"$response")"
            sleep 3
            continue
        fi

        while IFS= read -r update; do
            [[ -z "$update" ]] && continue
            update_id=$(jq -r '.update_id' <<<"$update")
            process_update "$update" || log "Failed to process update $update_id"
            next_offset=$((update_id + 1))
            db_call set-state --key update_offset --value "$next_offset" >/dev/null
            offset="$next_offset"
        done < <(jq -c '.result[]' <<<"$response")
    done
}

main() {
    local mode="${1:-run}"
    require_command bash
    require_command python3
    require_command curl
    require_command jq

    case "$mode" in
        init|validate)
            load_paths_without_token
            initialize_database
            import_question_bank
            ;;
        import)
            load_paths_without_token
            initialize_database
            import_question_bank
            ;;
        run)
            load_config
            initialize_database
            if [[ "$AUTO_IMPORT" == "1" ]]; then
                import_question_bank
            fi
            run_bot
            ;;
        set-commands)
            load_config
            set_commands
            ;;
        *)
            printf 'Usage: %s [run|init|validate|import|set-commands]\n' "$0" >&2
            exit 2
            ;;
    esac
}

main "$@"
