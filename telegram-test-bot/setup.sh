#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

for command in bash python3 curl jq; do
    command -v "$command" >/dev/null 2>&1 || {
        echo "Missing dependency: $command" >&2
        echo "On Ubuntu/WSL: sudo apt update && sudo apt install -y python3 curl jq" >&2
        exit 1
    }
done

if [[ ! -f config.env ]]; then
    read -r -p 'Telegram bot token from @BotFather: ' bot_token
    read -r -p 'Your Telegram numerical user ID (may be left blank initially): ' admin_id
    read -r -p 'Pass percentage [50]: ' pass_percent
    pass_percent="${pass_percent:-50}"

    {
        printf 'BOT_TOKEN=%q\n' "$bot_token"
        printf 'ADMIN_IDS=%q\n' "$admin_id"
        printf 'DB_PATH=%q\n' './data/test_results.db'
        printf 'QUESTION_BANK=%q\n' './question_bank.csv'
        printf 'PASS_PERCENT=%q\n' "$pass_percent"
        printf 'SHOW_FEEDBACK=%q\n' '1'
        printf 'AUTO_IMPORT=%q\n' '1'
    } > config.env
    chmod 600 config.env
    echo 'Created config.env.'
else
    echo 'config.env already exists; it was not overwritten.'
fi

./bot.sh validate

echo
echo 'Setup complete.'
echo 'Run the bot with: ./bot.sh run'
echo 'Keep that terminal open, or install it as a system service using the supplied example.'
