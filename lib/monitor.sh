#!/usr/bin/env bash
# monitor.sh — Swarm status, health checks, stall detection
# Shows what's running, what's stuck, and routing efficiency

set -euo pipefail

SKILL_DIR="${SKILL_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}"
CONFIG="${SKILL_DIR}/config.json"
DB="${SKILL_DIR}/blackboard.db"

# Agent type icons
agent_icon() {
    case "$1" in
        backend-eng)  echo "⚙️" ;;
        frontend-qa)  echo "🎨" ;;
        research)     echo "🔍" ;;
        architect)    echo "🏗️" ;;
        tester)       echo "🧪" ;;
        reviewer)     echo "👁️" ;;
        optimizer)    echo "⚡" ;;
        documenter)   echo "📝" ;;
        *)            echo "🤖" ;;
    esac
}

# Check if blackboard exists
check_db() {
    if [[ ! -f "$DB" ]]; then
        echo "❌ Blackboard not initialized. Run: bash init-blackboard.sh" >&2
        return 1
    fi
}

# Full status overview
show_status() {
    check_db || return 1

    echo "🦞 Claw-Flow Status"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # Task counts by status
    echo "📋 Tasks:"
    sqlite3 -separator ' | ' "$DB" \
        "SELECT status, COUNT(*) as count FROM tasks GROUP BY status ORDER BY 
         CASE status WHEN 'running' THEN 1 WHEN 'pending' THEN 2 
         WHEN 'escalating' THEN 3 WHEN 'completed' THEN 4 
         WHEN 'failed' THEN 5 ELSE 6 END;" 2>/dev/null || echo "  (none)"
    echo ""

    # Active tasks detail
    local active
    active=$(sqlite3 -separator '|' "$DB" \
        "SELECT id, title, assigned_agent, model_tier, 
                CAST((julianday('now') - julianday(created_at)) * 86400 AS INTEGER) as age_secs
         FROM tasks WHERE status IN ('running', 'pending', 'escalating')
         ORDER BY created_at;" 2>/dev/null)

    if [[ -n "$active" ]]; then
        echo "⚡ Active Tasks:"
        while IFS='|' read -r id title agent tier age; do
            [[ -z "$id" ]] && continue
            local age_str=""
            if [[ "$age" -gt 3600 ]]; then
                age_str="$((age / 3600))h $((age % 3600 / 60))m ⚠️ STALE"
            elif [[ "$age" -gt 60 ]]; then
                age_str="$((age / 60))m $((age % 60))s"
            else
                age_str="${age}s"
            fi
            local icon
            icon=$(agent_icon "$agent")
            echo "  ├── [T${tier}] ${title:0:50} → ${icon} ${agent} (${age_str})"
        done <<< "$active"
        echo ""
    fi
    # Routing stats
    echo "📊 Routing Stats (last 24h):"
    sqlite3 -header -column "$DB" \
        "SELECT model_used as model, 
                COUNT(*) as calls,
                ROUND(AVG(latency_ms)) as avg_ms,
                SUM(tokens_in + tokens_out) as tokens,
                SUM(escalated) as escalations
         FROM routing_log 
         WHERE created_at > datetime('now', '-1 day')
         GROUP BY model_used
         ORDER BY calls DESC;" 2>/dev/null || echo "  (no routing data yet)"
    echo ""

    # Shared state summary
    local state_count
    state_count=$(sqlite3 "$DB" "SELECT COUNT(*) FROM shared_state;" 2>/dev/null || echo "0")
    echo "🧠 Shared State: ${state_count} entries"
    echo ""

    # Ollama connectivity check
    echo "🔌 Model Backend Status:"
    local ollama_url
    ollama_url=$(jq -r '.models.tier0.base_url // "http://127.0.0.1:11434"' "$CONFIG")
    if curl -s --max-time 2 "${ollama_url}/api/tags" >/dev/null 2>&1; then
        local model_count
        model_count=$(curl -s "${ollama_url}/api/tags" | jq '.models | length' 2>/dev/null || echo "?")
        echo "  ├── Ollama (${ollama_url}): ✅ Online (${model_count} models)"
    else
        echo "  ├── Ollama (${ollama_url}): ❌ Offline"
    fi
    echo "  ├── Tier 1 (cloud-proxy): via Ollama config"
    echo "  ├── Tier 2 (premium): OpenAI Codex / Claude API"
    # Gateway connectivity
    local gw_port
    gw_port=$(jq -r '.gateway.port // 28443' "${HOME}/.openclaw/openclaw.json" 2>/dev/null)
    local gw_url="${GATEWAY_WS_URL:-ws://127.0.0.1:${gw_port}}"
    local gw_host
    gw_host=$(echo "$gw_url" | sed 's|ws://||' | sed 's|wss://||')
    if curl -s --max-time 2 "http://${gw_host}" >/dev/null 2>&1; then
        echo "  └── Gateway (${gw_url}): ✅ Online (agent spawning enabled)"
    else
        echo "  └── Gateway (${gw_url}): ⚠️ Offline (spawn unavailable)"
    fi
    echo ""
}

# Show detailed routing stats
show_stats() {
    check_db || return 1

    echo "🦞 Claw-Flow Routing Statistics"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    echo "📊 All-Time by Model:"
    sqlite3 -header -column "$DB" \
        "SELECT * FROM v_routing_stats;" 2>/dev/null || echo "  (no data)"
    echo ""

    echo "📈 Last 7 Days by Tier:"
    sqlite3 -header -column "$DB" \
        "SELECT classified_tier as tier,
                COUNT(*) as total,
                SUM(CASE WHEN escalated=1 THEN 1 ELSE 0 END) as escalated,
                ROUND(AVG(latency_ms)) as avg_ms,
                SUM(tokens_in + tokens_out) as total_tokens
         FROM routing_log
         WHERE created_at > datetime('now', '-7 days')
         GROUP BY classified_tier
         ORDER BY tier;" 2>/dev/null || echo "  (no data)"
    echo ""

    echo "⚠️  Escalation Report:"
    sqlite3 -header -column "$DB" \
        "SELECT task_summary, classified_tier as from_tier, 
                actual_tier as to_tier, escalation_reason, created_at
         FROM routing_log 
         WHERE escalated = 1
         ORDER BY created_at DESC LIMIT 10;" 2>/dev/null || echo "  (no escalations)"
    echo ""
}

# Detect stalled tasks
detect_stalls() {
    check_db || return 1

    local timeout_ms
    timeout_ms=$(jq -r '.swarm.task_timeout_ms // 300000' "$CONFIG")
    local timeout_secs=$((timeout_ms / 1000))

    local stalled
    stalled=$(sqlite3 -separator '|' "$DB" \
        "SELECT id, title, assigned_agent, model_tier, created_at
         FROM tasks 
         WHERE status IN ('running', 'pending')
         AND (julianday('now') - julianday(created_at)) * 86400 > $timeout_secs
         ORDER BY created_at;" 2>/dev/null)

    if [[ -n "$stalled" ]]; then
        echo "🚨 Stalled Tasks (>${timeout_secs}s):"
        while IFS='|' read -r id title agent tier created; do
            [[ -z "$id" ]] && continue
            echo "  ├── ${id}: ${title:0:50} → ${agent} [T${tier}] since ${created}"

            # Auto-escalate if configured
            local auto_escalate
            auto_escalate=$(jq -r '.swarm.auto_escalate_on_timeout // false' "$CONFIG")
            if [[ "$auto_escalate" == "true" && "$tier" -lt 2 ]]; then
                local new_tier=$((tier + 1))
                sqlite3 "$DB" "UPDATE tasks SET model_tier=$new_tier, 
                    status='escalating', updated_at=datetime('now')
                    WHERE id='$id';"
                echo "  │   └── ⬆️  Auto-escalated to Tier ${new_tier}"
            fi
        done <<< "$stalled"
    else
        echo "✅ No stalled tasks"
    fi
}

# Show recent routing log
show_log() {
    check_db || return 1
    local limit="${1:-20}"

    echo "🦞 Recent Routing Log (last ${limit}):"
    sqlite3 -header -column "$DB" \
        "SELECT id, task_summary, classified_tier as c_tier, 
                actual_tier as a_tier, model_used, latency_ms,
                tokens_out, escalated as esc, created_at
         FROM routing_log 
         ORDER BY id DESC LIMIT $limit;"
}

# CLI dispatcher
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    cmd="${1:-status}"
    shift || true

    case "$cmd" in
        status)   show_status ;;
        stats)    show_stats ;;
        stalls)   detect_stalls ;;
        log)      show_log "${1:-20}" ;;
        *)
            echo "Usage: monitor.sh {status|stats|stalls|log [count]}"
            ;;
    esac
fi
