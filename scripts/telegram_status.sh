#!/usr/bin/env bash
set -euo pipefail

if [[ -z "${BOT_TOKEN:-}" || -z "${CHAT_ID:-}" ]]; then
    echo "Telegram status polling skipped: bot token or target chat is not configured."
    exit 0
fi

API_URL="https://api.telegram.org/bot${BOT_TOKEN}"
REPOSITORY_API_URL="${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}"
RUN_API_URL="${REPOSITORY_API_URL}/actions/runs/${GITHUB_RUN_ID}/jobs?per_page=100"
RUN_METADATA_URL="${REPOSITORY_API_URL}/actions/runs/${GITHUB_RUN_ID}"
if ! RUN_METADATA="$(curl --fail --silent --show-error --max-time 30 \
    --header "Authorization: Bearer $GITHUB_TOKEN" \
    --header "Accept: application/vnd.github+json" \
    "$RUN_METADATA_URL")"; then
    echo "::error::Could not read build run metadata from the GitHub Actions API."
    exit 1
fi
RUN_STARTED_AT="$(jq -r '.run_started_at // .created_at' <<< "$RUN_METADATA")"
RUN_STARTED_EPOCH="$(date -u -d "$RUN_STARTED_AT" +%s)"
OFFSET=0

telegram_request() {
    local method="$1"
    shift
    local response
    if ! response="$(curl --fail --silent --show-error --max-time 30 \
        --request POST "$API_URL/$method" "$@" 2>/dev/null)"; then
        echo "::error::Telegram API request failed ($method). Check bot connectivity and credentials."
        return 1
    fi
    if ! jq -e '.ok == true' >/dev/null <<< "$response"; then
        echo "::error::Telegram API rejected request ($method): $(jq -r '.description // "unknown error"' <<< "$response")"
        return 1
    fi
    printf '%s' "$response"
}

send_message() {
    local text="$1"
    local args=(-d "chat_id=$CHAT_ID" --data-urlencode "text=$text")
    if [[ -n "${MESSAGE_THREAD_ID:-}" ]]; then
        args+=(-d "message_thread_id=$MESSAGE_THREAD_ID")
    fi
    telegram_request sendMessage "${args[@]}" >/dev/null
}

format_status() {
    local jobs_json="$1"
    python3 - "$jobs_json" <<'PY'
import json
import sys

jobs = json.loads(sys.argv[1]).get("jobs", [])
builds = [job for job in jobs if job.get("name", "").startswith("Build / ")]
if not builds:
    print("Chưa có build job nào được khởi chạy.")
    raise SystemExit

progresses = []
details = []
for job in builds:
    variant = job["name"].removeprefix("Build / ")
    if job.get("status") == "completed":
        progress = 100.0
        state = job.get("conclusion") or "completed"
    else:
        steps = job.get("steps") or []
        total = len(steps)
        done = sum(step.get("status") == "completed" for step in steps)
        active = next((step.get("name") for step in steps
                       if step.get("status") == "in_progress"), None)
        progress = 100.0 * (done + (0.5 if active else 0)) / total if total else 0.0
        state = active or job.get("status", "queued")
    progresses.append(progress)
    details.append(f"{variant}: {state}")

average = sum(progresses) / len(progresses)
print(f"Tiến độ ước tính: {average:.0f}% ({sum(p == 100 for p in progresses)}/{len(builds)} biến thể xong)")
print("\n".join(details))
PY
}

echo "::notice title=Telegram status bot::Listening for /status in the configured chat."

while true; do
    updates="$(telegram_request getUpdates \
        -d "offset=$OFFSET" \
        -d "timeout=20" \
        --data-urlencode 'allowed_updates=["message","channel_post"]')"

    while IFS= read -r update; do
        [[ -n "$update" ]] || continue
        update_id="$(jq -r '.update_id' <<< "$update")"
        OFFSET=$((update_id + 1))

        payload="$(jq -c '.message // .channel_post // empty' <<< "$update")"
        [[ -n "$payload" ]] || continue
        message_chat="$(jq -r '.chat.id | tostring' <<< "$payload")"
        [[ "$message_chat" == "$CHAT_ID" ]] || continue
        message_date="$(jq -r '.date // 0' <<< "$payload")"
        (( message_date >= RUN_STARTED_EPOCH )) || continue
        message_text="$(jq -r '.text // empty' <<< "$payload")"

        if [[ "$message_text" =~ ^/status(@[A-Za-z0-9_]+)?([[:space:]]|$) ]]; then
            jobs="$(curl --fail --silent --show-error --max-time 30 \
                --header "Authorization: Bearer $GITHUB_TOKEN" \
                --header "Accept: application/vnd.github+json" \
                "$RUN_API_URL")" || {
                echo "::error::Could not read build status from the GitHub Actions API."
                exit 1
            }
            summary="$(format_status "$jobs")"
            send_message "Kernel build status
Run: ${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}
$summary"
        elif [[ "$message_text" =~ ^/help(@[A-Za-z0-9_]+)?([[:space:]]|$) ]]; then
            send_message "Available command: /status — show variant status and estimated progress for the active build."
        fi
    done < <(jq -c '.result[]?' <<< "$updates")

    jobs="$(curl --fail --silent --show-error --max-time 30 \
        --header "Authorization: Bearer $GITHUB_TOKEN" \
        --header "Accept: application/vnd.github+json" \
        "$RUN_API_URL")" || {
        echo "::error::Could not read build status from the GitHub Actions API."
        exit 1
    }
    all_builds_done="$(jq -r '[.jobs[] | select(.name | startswith("Build / "))] as $builds | (($builds | length) > 0 and all($builds[]; .status == "completed"))' <<< "$jobs")"
    if [[ "$all_builds_done" == "true" ]]; then
        echo "::notice title=Telegram status bot::All build jobs completed; status polling stopped."
        exit 0
    fi
done
