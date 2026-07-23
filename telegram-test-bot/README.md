# Telegram Test Bot — Bash + SQLite

This package turns `question_bank.csv` into a Telegram test bot that automatically:

- sends multiple-choice, true/false, short-answer and numeric questions;
- grades supported answers immediately;
- records Telegram user information, optional participant IDs, attempts and every response;
- calculates scores, percentages and pass/fail results;
- supports many participants through one bot process;
- exports summary results and question-level responses as CSV;
- versions every imported question bank so old attempts remain tied to the questions they actually received.

The Telegram interaction loop is Bash. Python's standard library is used only for robust CSV parsing, SQLite transactions and answer grading.

## Included files

| File | Purpose |
|---|---|
| `bot.sh` | Telegram long-polling bot and commands |
| `db.py` | SQLite, CSV import, grading and exports |
| `schema.sql` | Database structure |
| `setup.sh` | Interactive first-time setup |
| `question_bank.csv` | Bot-ready sample question bank |
| `question_bank_editor.xlsx` | Excel editor with dropdowns and field guidance |
| `config.example.env` | Configuration example |
| `self_test.sh` | Offline functional test; no Telegram token required |
| `telegram-test-bot.service.example` | Optional Linux/WSL service template |

## Requirements

Recommended environment: Ubuntu, Linux, or Ubuntu under Windows Subsystem for Linux (WSL).

```bash
sudo apt update
sudo apt install -y bash python3 curl jq unzip
```

No third-party Python packages and no `sqlite3` command-line program are required. Python includes the SQLite library used by this project.

## 1. Create the Telegram bot

1. Open Telegram and message `@BotFather`.
2. Send `/newbot` and follow the instructions.
3. Copy the private bot token. Do not share or commit it.

Official Telegram bot introduction:
https://core.telegram.org/bots

## 2. Configure and run

Extract the package, enter its directory and run:

```bash
chmod +x setup.sh bot.sh self_test.sh
./setup.sh
./bot.sh run
```

`setup.sh` asks for:

- the BotFather token;
- your Telegram numerical user ID, which may initially be left blank;
- the passing percentage.

Keep the terminal open while the bot is running.

### Finding your administrator ID

If you did not know your numerical user ID during setup:

1. Start the bot with `./bot.sh run`.
2. Send `/whoami` to the bot.
3. Stop the bot with `Ctrl+C`.
4. Open `config.env` and place the number in `ADMIN_IDS`.
5. Run `./bot.sh run` again.

Multiple administrators can be comma-separated:

```bash
ADMIN_IDS='1491531944'
```

## 3. Participant workflow

A participant opens a private conversation with the bot and sends:

```text
/tests
/start demo101
```

Optionally, participants can attach a student or employee ID to their Telegram account:

```text
/register S1234567A
```

Multiple-choice and true/false questions use inline buttons. Short and numeric answers are sent as normal messages. Each answer is recorded against the Telegram numerical user ID and the active attempt.

## 4. Administrator commands

| Command | Purpose |
|---|---|
| `/summary TEST_ID` | Completed attempts, participants and score statistics |
| `/results TEST_ID` | Alias of `/summary` |
| `/export TEST_ID` | Send a participant-level CSV report |
| `/exportresponses TEST_ID` | Send a question-level response CSV report |
| `/reload` | Validate and import the current `question_bank.csv` |

General participant commands are `/tests`, `/start`, `/status`, `/register`, `/cancel`, `/whoami` and `/help`.

## 5. Updating the question bank

1. Edit `question_bank_editor.xlsx`.
2. Export only the **Question Bank** worksheet as a UTF-8 CSV.
3. Name it `question_bank.csv` and replace the file beside `bot.sh`.
4. Send `/reload` as an administrator, or restart the bot.

Every distinct CSV receives a SHA-256 version. Existing attempts continue using their original version, while new attempts use the current version.

### Required columns

```text
test_id,test_title,question_id,type,prompt,option_a,option_b,option_c,option_d,ideal_answer,accepted_answers,grading_mode,points,explanation,active
```

### Supported question types

| Type | Behaviour |
|---|---|
| `mcq` | Two to four answer buttons; `ideal_answer` is `A`, `B`, `C` or `D` |
| `tf` | Normally True/False in options A and B |
| `short` | Typed text answer |
| `numeric` | Typed numerical answer |

### Supported grading modes

| Mode | Configuration |
|---|---|
| `exact` | Case-insensitive normalized match; alternatives separated with `|` |
| `contains_all` | All required terms must occur; terms separated with `;` |
| `any_of` | Any complete accepted answer separated with `|` |
| `contains` | At least one listed phrase must occur |
| `regex` | Pattern in `accepted_answers`, falling back to `ideal_answer` |
| `numeric_exact` | Parsed number equals `ideal_answer` |
| `numeric_tolerance` | `accepted_answers` uses `target;tolerance`, e.g. `9.81;0.05` |
| `none` | Record the response but award no automatic points |

## 6. Reports

`/export TEST_ID` contains one row per attempt, including:

- participant code;
- Telegram user ID, username and name;
- attempt number and question-bank version;
- score, maximum score and percentage;
- status, timestamps and duration.

`/exportresponses TEST_ID` contains one row per response, including the prompt, submitted answer, correctness and awarded points.

Generated files also remain in the `exports` directory.

## 7. Offline self-test

Before connecting Telegram, run:

```bash
./self_test.sh
```

It creates a temporary database, imports the supplied bank, simulates one complete attempt, verifies the 100% score and tests both exports.

## 8. Running continuously

For a permanent Linux installation, copy and edit the supplied service file:

```bash
sudo cp telegram-test-bot.service.example /etc/systemd/system/telegram-test-bot.service
sudo nano /etc/systemd/system/telegram-test-bot.service
sudo systemctl daemon-reload
sudo systemctl enable --now telegram-test-bot
sudo systemctl status telegram-test-bot
```

Set the correct full project path and Linux username before enabling it.

## Privacy and operational notes

The bot stores participant identity details, answers, scores and timestamps in `data/test_results.db`. Protect the directory, restrict administrator IDs, keep the bot token private and retain data only as long as required.

A suitable notice before participation is:

> This bot records your Telegram user ID, displayed name, optional participant ID, submitted answers, score, attempt times and completion status for test administration and progress tracking.

For Singapore deployments, review the Personal Data Protection Commission's current guidance:
https://www.pdpc.gov.sg/overview-of-pdpa/the-legislation/personal-data-protection-act

## Telegram implementation sources

- Telegram Bot API, including `getUpdates`, `sendMessage`, inline keyboards, callback queries and document uploads: https://core.telegram.org/bots/api
- Telegram bot creation and BotFather introduction: https://core.telegram.org/bots

The bot uses non-anonymous inline button callbacks rather than native anonymous polls, making each selection directly attributable to the participant who pressed the button.
