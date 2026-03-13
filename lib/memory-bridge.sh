#!/usr/bin/env bash
# memory-bridge.sh — Sync between claw-flow blackboard and OpenClaw memory
# Keeps shared state accessible across agent boundaries

set -euo pipefail

SKILL_DIR="${SKILL_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}"
CONFIG="${SKILL_DIR}/config.json"
DB="${SKILL_DIR}/blackboard.db"
MEMORY_MD=$(jq -r '.blackboard.memory_md_path' "$CONFIG" 2>/dev/null)

# Set a shared state key
memory_set() {
    local key="$1"
    local value="$2"
    local agent="${3:-main}"
    local category="${4:-general}"

    sqlite3 "$DB" "INSERT OR REPLACE INTO shared_state 
        (key, value, agent_id, category, updated_at)
        VALUES ('$key', 
                '$(echo "$value" | sed "s/'/''/g")',
                '$agent', '$category', datetime('now'));"

    echo "✅ Set: $key"
}

# Get a shared state value
memory_get() {
    local key="$1"
    sqlite3 "$DB" "SELECT value FROM shared_state WHERE key='$key';" 2>/dev/null
}

# List all shared state keys
memory_list() {
    local category="${1:-}"
    if [[ -n "$category" ]]; then
        sqlite3 -header -column "$DB" \
            "SELECT key, agent_id, category, updated_at FROM shared_state WHERE category='$category' ORDER BY updated_at DESC;"
    else
        sqlite3 -header -column "$DB" \
            "SELECT key, agent_id, category, updated_at FROM shared_state ORDER BY updated_at DESC;"
    fi
}

# Delete a shared state key
memory_delete() {
    local key="$1"
    sqlite3 "$DB" "DELETE FROM shared_state WHERE key='$key';"
    echo "🗑️  Deleted: $key"
}

# Sync blackboard highlights to MEMORY.md
memory_sync() {
    if [[ -z "$MEMORY_MD" || "$MEMORY_MD" == "null" ]]; then
        echo "ERROR: memory_md_path not configured" >&2
        return 1
    fi

    local sync_marker="<!-- CLAW-FLOW SYNC -->"
    local sync_end="<!-- /CLAW-FLOW SYNC -->"
    local timestamp
    timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    # Build the sync block from shared_state
    local sync_block=""
    sync_block+="${sync_marker}\n"
    sync_block+="## 🦞 Claw-Flow Shared State\n"
    sync_block+="_Last synced: ${timestamp}_\n\n"

    # Pull all shared state entries grouped by category
    local categories
    categories=$(sqlite3 "$DB" "SELECT DISTINCT category FROM shared_state ORDER BY category;")

    while IFS= read -r cat; do
        [[ -z "$cat" ]] && continue
        sync_block+="### ${cat}\n"
        local entries
        entries=$(sqlite3 -separator '|' "$DB" \
            "SELECT key, value, agent_id, updated_at FROM shared_state 
             WHERE category='$cat' ORDER BY updated_at DESC LIMIT 50;")
        while IFS='|' read -r key value agent updated; do
            [[ -z "$key" ]] && continue
            sync_block+="- **${key}** (${agent}, ${updated}): ${value}\n"
        done <<< "$entries"
        sync_block+="\n"
    done <<< "$categories"
    # Add recent task completions
    local recent_tasks
    recent_tasks=$(sqlite3 -separator '|' "$DB" \
        "SELECT id, title, assigned_agent, status, completed_at 
         FROM tasks WHERE status='completed' 
         ORDER BY completed_at DESC LIMIT 10;")

    if [[ -n "$recent_tasks" ]]; then
        sync_block+="### Recent Completed Tasks\n"
        while IFS='|' read -r tid title agent status completed; do
            [[ -z "$tid" ]] && continue
            sync_block+="- ✅ ${title} (${agent}, ${completed})\n"
        done <<< "$recent_tasks"
        sync_block+="\n"
    fi

    sync_block+="${sync_end}"

    # Replace or append sync block in MEMORY.md
    if [[ -f "$MEMORY_MD" ]]; then
        if grep -q "$sync_marker" "$MEMORY_MD"; then
            # Replace existing block
            local tmpfile
            tmpfile=$(mktemp)
            sed "/${sync_marker}/,/${sync_end}/d" "$MEMORY_MD" > "$tmpfile"
            echo -e "\n${sync_block}" >> "$tmpfile"
            mv "$tmpfile" "$MEMORY_MD"
        else
            # Append new block
            echo -e "\n${sync_block}" >> "$MEMORY_MD"
        fi
    else
        echo -e "${sync_block}" > "$MEMORY_MD"
    fi

    local count
    count=$(sqlite3 "$DB" "SELECT COUNT(*) FROM shared_state;")
    echo "✅ Synced ${count} entries to ${MEMORY_MD}"
}

# Purge old entries beyond retention period
memory_purge() {
    local retention_days
    retention_days=$(jq -r '.blackboard.retention_days // 30' "$CONFIG")

    local deleted
    deleted=$(sqlite3 "$DB" "DELETE FROM shared_state 
        WHERE updated_at < datetime('now', '-${retention_days} days');
        SELECT changes();")
    echo "🗑️  Purged ${deleted} expired entries (>${retention_days} days old)"

    # Also purge old routing logs
    local routing_deleted
    routing_deleted=$(sqlite3 "$DB" "DELETE FROM routing_log 
        WHERE created_at < datetime('now', '-${retention_days} days');
        SELECT changes();")
    echo "🗑️  Purged ${routing_deleted} old routing log entries"
}

# CLI dispatcher
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    cmd="${1:-help}"
    shift || true

    case "$cmd" in
        set)
            [[ $# -lt 2 ]] && { echo "Usage: memory-bridge.sh set <key> <value> [agent] [category]" >&2; exit 1; }
            memory_set "$1" "$2" "${3:-main}" "${4:-general}"
            ;;
        get)
            [[ $# -lt 1 ]] && { echo "Usage: memory-bridge.sh get <key>" >&2; exit 1; }
            memory_get "$1"
            ;;
        list)
            memory_list "${1:-}"
            ;;
        delete)
            [[ $# -lt 1 ]] && { echo "Usage: memory-bridge.sh delete <key>" >&2; exit 1; }
            memory_delete "$1"
            ;;
        sync)
            memory_sync
            ;;
        purge)
            memory_purge
            ;;
        *)
            echo "Usage: memory-bridge.sh {set|get|list|delete|sync|purge}"
            ;;
    esac
fi
