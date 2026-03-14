#!/usr/bin/env bash
# dispatch.sh — Routes tasks to the right model/agent based on tier
# Logs all routing decisions to the blackboard

set -euo pipefail

SKILL_DIR="${SKILL_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}"
CONFIG="${SKILL_DIR}/config.json"
DB="${SKILL_DIR}/blackboard.db"

# Map agent type to closest available agent if not configured
resolve_agent() {
    local agent="$1"
    # Check if agent exists in config
    if jq -e ".swarm.agents[\"$agent\"]" "$CONFIG" >/dev/null 2>&1; then
        echo "$agent"
        return
    fi
    # Fallback mappings for unconfigured agent types
    case "$agent" in
        architect)   echo "research" ;;
        tester)      echo "frontend-qa" ;;
        reviewer)    echo "research" ;;
        optimizer)   echo "backend-eng" ;;
        documenter)  echo "frontend-qa" ;;
        *)           echo "backend-eng" ;;
    esac
}

# Generate a task ID
gen_task_id() {
    echo "task-$(date +%Y%m%d-%H%M%S)-$(head -c 4 /dev/urandom | xxd -p)"
}

# Get the first available model for a tier
get_model_for_tier() {
    local tier="$1"
    local tier_key="tier${tier}"
    jq -r ".models.${tier_key}.models[0] // empty" "$CONFIG"
}

# Get provider for a tier
get_provider_for_tier() {
    local tier="$1"
    local tier_key="tier${tier}"
    jq -r ".models.${tier_key}.provider // empty" "$CONFIG"
}

# Get base URL for a tier
get_base_url_for_tier() {
    local tier="$1"
    local tier_key="tier${tier}"
    jq -r ".models.${tier_key}.base_url // empty" "$CONFIG"
}

# Dispatch to Ollama (Tier 0 and Tier 1)
dispatch_ollama() {
    local model="$1"
    local prompt="$2"
    local base_url
    base_url=$(jq -r '.models.tier0.base_url' "$CONFIG")
    local max_tokens="${3:-2048}"

    local start_ms
    start_ms=$(date +%s%3N)

    local response
    response=$(curl -s --max-time 60 "${base_url}/api/generate" \
        -d "{
            \"model\": \"${model}\",
            \"prompt\": \"${prompt}\",
            \"stream\": false,
            \"options\": {
                \"num_predict\": ${max_tokens}
            }
        }" 2>/dev/null)

    local end_ms
    end_ms=$(date +%s%3N)
    local latency=$((end_ms - start_ms))
    local text
    text=$(echo "$response" | jq -r '.response // empty')
    local eval_count
    eval_count=$(echo "$response" | jq -r '.eval_count // 0')

    # Return JSON with result metadata
    jq -n \
        --arg text "$text" \
        --arg model "$model" \
        --argjson latency "$latency" \
        --argjson tokens_out "${eval_count:-0}" \
        '{text: $text, model: $model, latency_ms: $latency, tokens_out: $tokens_out}'
}

# Log routing decision to blackboard
log_routing() {
    local task_summary="$1"
    local classified_tier="$2"
    local actual_tier="$3"
    local model_used="$4"
    local tokens_in="${5:-0}"
    local tokens_out="${6:-0}"
    local latency_ms="${7:-0}"
    local escalated="${8:-0}"

    sqlite3 "$DB" "INSERT INTO routing_log 
        (task_summary, classified_tier, actual_tier, model_used,
         tokens_in, tokens_out, latency_ms, escalated)
        VALUES 
        ('$(echo "$task_summary" | sed "s/'/''/g")', $classified_tier, $actual_tier,
         '$model_used', $tokens_in, $tokens_out, $latency_ms, $escalated);" 2>/dev/null
}

# Log event to events table
log_event() {
    local task_id="$1"
    local agent_id="${2:-main}"
    local event_type="$3"
    local payload="${4:-}"

    sqlite3 "$DB" "INSERT INTO events 
        (task_id, agent_id, event_type, payload)
        VALUES ('$task_id', '$agent_id', '$event_type', 
                '$(echo "$payload" | sed "s/'/''/g")');" 2>/dev/null
}

# Main dispatch function
dispatch_task() {
    local task_text="$1"
    local tier="$2"
    local agent="${3:-main}"
    local task_id
    task_id=$(gen_task_id)

    local model
    model=$(get_model_for_tier "$tier")
    local provider
    provider=$(get_provider_for_tier "$tier")

    if [[ -z "$model" ]]; then
        echo "ERROR: No model configured for tier $tier" >&2
        return 1
    fi

    # Record task in blackboard
    sqlite3 "$DB" "INSERT INTO tasks 
        (id, title, assigned_agent, model_tier, model_used, status)
        VALUES ('$task_id', 
                '$(echo "$task_text" | head -c 200 | sed "s/'/''/g")',
                '$agent', $tier, '$provider/$model', 'running');" 2>/dev/null

    log_event "$task_id" "$agent" "dispatch" "tier=$tier model=$provider/$model"

    # Dispatch based on provider type
    local result
    case "$provider" in
        ollama|ollama-cloud)
            result=$(dispatch_ollama "$model" "$task_text")
            ;;
        openai-codex|anthropic)
            # For premium tiers, delegate to OpenClaw's native model handling
            # This passes through to the configured provider in openclaw.json
            result=$(jq -n --arg t "$task_text" --arg m "$provider/$model" \
                '{text: "DELEGATE_TO_OPENCLAW", model: $m, task: $t}')
            ;;
        *)
            echo "ERROR: Unknown provider $provider" >&2
            return 1
            ;;
    esac

    local text latency_ms tokens_out
    text=$(echo "$result" | jq -r '.text // empty')
    latency_ms=$(echo "$result" | jq -r '.latency_ms // 0')
    tokens_out=$(echo "$result" | jq -r '.tokens_out // 0')

    # Update task in blackboard
    sqlite3 "$DB" "UPDATE tasks SET 
        status = 'completed',
        completed_at = datetime('now'),
        updated_at = datetime('now'),
        result = '$(echo "$text" | head -c 5000 | sed "s/'/''/g")',
        latency_ms = $latency_ms,
        tokens_out = $tokens_out
        WHERE id = '$task_id';" 2>/dev/null

    # Log routing decision
    log_routing "$task_text" "$tier" "$tier" "$provider/$model" 0 "$tokens_out" "$latency_ms" 0
    log_event "$task_id" "$agent" "completed" "latency=${latency_ms}ms tokens=${tokens_out}"

    # Output result
    echo "$text"
}

# If called directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    if [[ $# -lt 2 ]]; then
        echo "Usage: dispatch.sh <task_text> <tier> [agent]" >&2
        exit 1
    fi
    dispatch_task "$1" "$2" "${3:-main}"
fi
