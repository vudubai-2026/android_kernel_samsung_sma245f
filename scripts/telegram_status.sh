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
    args+=(-d "parse_mode=HTML" -d "disable_web_page_preview=true")
    telegram_request sendMessage "${args[@]}"
}

format_status() {
    local jobs_json="$1"
    local elapsed="$2"
    python3 - "$jobs_json" "$elapsed" <<'PY'
import html
import json
import sys

jobs = json.loads(sys.argv[1]).get("jobs", [])
elapsed = max(0, int(sys.argv[2]))
builds = [job for job in jobs if job.get("name", "").startswith("Build / ")]
if not builds:
    print("0\nChưa có build job nào được khởi chạy.")
    raise SystemExit

weights = {
    "Checkout repository": 2,
    "Resolve build variant": 1,
    "Install build dependencies": 5,
    "Install optional Telegram upload dependency": 1,
    "Fetch latest compatible SUSFS patches": 3,
    "Show runner CPU count": 1,
    "Make build script executable": 1,
    "Restore compiler cache": 2,
    "Build kernel": 70,
    "Build Image": 5,
    "Compute release title": 1,
    "Set release tag": 1,
    "Extract boot image for direct download": 2,
    "Compress build output for Telegram": 1,
    "Upload build output as Artifacts": 2,
    "Create GitHub Release and Upload Assets": 2,
    "Get commit annotation/message": 1,
    "Send to Telegram": 1,
    "Upload failure details": 1,
}
progresses = []
details = []
for job in builds:
    variant = html.escape(job["name"].removeprefix("Build / "))
    conclusion = job.get("conclusion") or ""
    if job.get("status") == "completed" and conclusion in ("success", "failure", "cancelled", "skipped", "timed_out", "action_required"):
        progress = 100.0
        icons = {"success": "✅", "failure": "❌", "cancelled": "⏹️", "skipped": "⏭️", "timed_out": "⏱️"}
        state = f"{icons.get(conclusion, '⚠️')} {html.escape(conclusion)}"
    else:
        steps = job.get("steps") or []
        total_weight = sum(weights.get(step.get("name"), 1) for step in steps)
        done_weight = sum(
            weights.get(step.get("name"), 1)
            for step in steps
            if step.get("status") == "completed"
        )
        active_step = next((step for step in steps
                            if step.get("status") == "in_progress"), None)
        active = active_step.get("name") if active_step else None
        active_weight = weights.get(active, 1) if active else 0
        progress = 100.0 * (done_weight + active_weight * 0.5) / total_weight if total_weight else 0.0
        state = f"🏗️ {html.escape(active)}" if active else "⌛ Đang chờ runner"
        started = active_step.get("started_at") if active_step else None
        if active == "Build kernel" and started:
            from datetime import datetime, timezone
            start_time = datetime.fromisoformat(started.replace("Z", "+00:00"))
            build_minutes = max(0, int((datetime.now(timezone.utc) - start_time).total_seconds() // 60))
            state += f" <i>({build_minutes} phút)</i>"
    progresses.append(progress)
    details.append(f"• <b>{variant}:</b> {state}")

average = sum(progresses) / len(progresses)
filled = round(average / 10)
bar = "█" * filled + "░" * (10 - filled)
elapsed_text = f"{elapsed // 3600:02d}:{(elapsed % 3600) // 60:02d}:{elapsed % 60:02d}"
completed = sum(job.get("status") == "completed" for job in builds)
print(f"{average:.0f}")
print(
    "<b>🚀 Kernel build đang chạy</b>\n"
    f"<code>[{bar}] {average:.0f}%</code> · {completed}/{len(builds)} biến thể hoàn tất\n"
    f"⏱ Thời gian: <code>{elapsed_text}</code>\n\n"
    + "\n".join(details)
    + "\n\n<i>Tiến độ ước tính theo các bước Actions; không phải phần trăm compiler.</i>"
)
PY
}

fetch_jobs() {
    local response
    if ! response="$(curl --fail --silent --show-error --max-time 30 \
        --header "Authorization: Bearer $GITHUB_TOKEN" \
        --header "Accept: application/vnd.github+json" \
        "$RUN_API_URL")"; then
        echo "::error::Could not read build status from the GitHub Actions API."
        return 1
    fi
    printf '%s' "$response"
}

echo "::notice title=Telegram status bot::Listening for /status in the configured chat."
jobs="$(fetch_jobs)"
elapsed=$(( $(date +%s) - RUN_STARTED_EPOCH ))
formatted_status="$(format_status "$jobs" "$elapsed")"
status_text="${formatted_status#*$'\n'}"
send_response="$(send_message "$status_text")"
PROGRESS_MESSAGE_ID="$(jq -r '.result.message_id' <<< "$send_response")"
LAST_PROGRESS_TEXT="$status_text"
LAST_PROGRESS_UPDATE="$(date +%s)"

while true; do
    if ! updates="$(telegram_request getUpdates \
        -d "offset=$OFFSET" \
        -d "timeout=5" \
        --data-urlencode 'allowed_updates=["message","channel_post"]')"; then
        echo "::warning title=Telegram polling::getUpdates temporarily unavailable; retrying heartbeat loop."
        sleep 5
    fi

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
            jobs="$(fetch_jobs)"
            elapsed=$(( $(date +%s) - RUN_STARTED_EPOCH ))
            formatted_status="$(format_status "$jobs" "$elapsed")"
            summary="${formatted_status#*$'\n'}"
            send_message "<a href=\"${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}\">🔗 Mở build log</a>
$summary" >/dev/null
        elif [[ "$message_text" =~ ^/help(@[A-Za-z0-9_]+)?([[:space:]]|$) ]]; then
            send_message "Lệnh Telegram: <code>/status</code> — xem thanh tiến trình và trạng thái từng biến thể." >/dev/null
        fi
    done < <(jq -c '.result[]?' <<< "$updates")

    jobs="$(fetch_jobs)"
    elapsed=$(( $(date +%s) - RUN_STARTED_EPOCH ))
    formatted_status="$(format_status "$jobs" "$elapsed")"
    status_text="${formatted_status#*$'\n'}"
    now="$(date +%s)"
    if [[ "$status_text" != "$LAST_PROGRESS_TEXT" ]] || (( now - LAST_PROGRESS_UPDATE >= 10 )); then
        if ! telegram_request editMessageText \
            -d "chat_id=$CHAT_ID" \
            -d "message_id=$PROGRESS_MESSAGE_ID" \
            --data-urlencode "text=$status_text" \
            -d "parse_mode=HTML" \
            -d "disable_web_page_preview=true" >/dev/null; then
            echo "::warning title=Telegram progress::Could not edit progress; retrying on the next heartbeat."
        else
            LAST_PROGRESS_TEXT="$status_text"
            LAST_PROGRESS_UPDATE="$now"
        fi
    fi

    all_builds_done="$(jq -r '[.jobs[] | select(.name | startswith("Build / "))] as $builds | (($builds | length) > 0 and all($builds[]; .status == "completed"))' <<< "$jobs")"
    if [[ "$all_builds_done" == "true" ]]; then
        echo "::notice title=Telegram status bot::All build jobs completed; status polling stopped."
        exit 0
    fi
done
