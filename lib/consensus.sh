#!/usr/bin/env bash
# consensus.sh — Majority-vote classification for ambiguous routing
# Uses multiple models to vote on tier assignment

set -euo pipefail

SKILL_DIR="${SKILL_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}"
CONFIG="${SKILL_DIR}/config.json"
DB="${SKILL_DIR}/blackboard.db"

# Ask a model to classify a task tier (returns 0, 1, or 2)
_model_classify() {
    local model="$1"
    local task_text="$2"
    local base_url
    base_url=$(jq -r '.models.tier1.base_url // "http://127.0.0.1:11434"' "$CONFIG")

    local classify_prompt="You are a task classifier. Classify the following task into one tier:
- Tier 0: Simple extraction, classification, factual Q&A, template fill
- Tier 1: Summarization, drafting, code review, moderate reasoning
- Tier 2: Complex reasoning, code generation, security analysis, vision

Respond with ONLY the number: 0, 1, or 2

Task: ${task_text}"

    local raw_response
    raw_response=$(curl -s --max-time 30 "${base_url}/api/generate" \
        -d "$(jq -n --arg model "$model" --arg prompt "$classify_prompt" \
            '{model: $model, prompt: $prompt, stream: false, options: {num_predict: 64, temperature: 0.1}}')" \
        2>/dev/null)

    local response_text
    response_text=$(echo "$raw_response" | jq -r '.response // empty')
    if [[ -z "$response_text" ]]; then
        response_text=$(echo "$raw_response" | jq -r '.thinking // empty')
    fi

    # Extract just the tier number
    local tier
    tier=$(echo "$response_text" | grep -oE '[012]' | head -1)
    echo "${tier:-1}"
}

# consensus_classify()
# Multi-model voting for tier classification
# Returns: tier number, prints vote details to stderr
consensus_classify() {
    local task_text="$1"

    # Step 1: Heuristic classification
    local tier_a
    tier_a=$(classify_task "$task_text")

    # Step 2: Ask first consensus model
    local models
    models=$(jq -r '.router.consensus_models // [] | .[]' "$CONFIG" 2>/dev/null)
    local model_list=()
    while IFS= read -r m; do
        [[ -n "$m" ]] && model_list+=("$m")
    done <<< "$models"

    # Fallback to tier1 models if no consensus models configured
    if [[ ${#model_list[@]} -eq 0 ]]; then
        while IFS= read -r m; do
            [[ -n "$m" ]] && model_list+=("$m")
        done < <(jq -r '.models.tier1.models[]' "$CONFIG" 2>/dev/null)
    fi

    if [[ ${#model_list[@]} -eq 0 ]]; then
        echo >&2 "⚠️  No models available for consensus, using heuristic only"
        echo "$tier_a"
        return
    fi

    local tier_b
    tier_b=$(_model_classify "${model_list[0]}" "$task_text")

    # Step 3: If they agree, consensus reached
    if [[ "$tier_a" == "$tier_b" ]]; then
        echo >&2 "🗳️  Vote: heuristic=${tier_a}, ${model_list[0]}=${tier_b} → Tier ${tier_a} (unanimous)"
        log_routing "$task_text" "$tier_a" "$tier_a" "consensus" 0 0 0 0
        sqlite3 "$DB" "UPDATE routing_log SET escalation_reason='consensus: heuristic=${tier_a} ${model_list[0]}=${tier_b} unanimous' WHERE id=(SELECT MAX(id) FROM routing_log);" 2>/dev/null
        echo "$tier_a"
        return
    fi

    # Step 4: Disagreement — ask a second model (or same model again if only one available)
    local model_c="${model_list[1]:-${model_list[0]}}"
    local tier_c
    tier_c=$(_model_classify "$model_c" "$task_text")

    # Step 5: Majority vote
    local final_tier
    if [[ "$tier_a" == "$tier_b" ]]; then
        final_tier="$tier_a"
    elif [[ "$tier_a" == "$tier_c" ]]; then
        final_tier="$tier_a"
    elif [[ "$tier_b" == "$tier_c" ]]; then
        final_tier="$tier_b"
    else
        # All three disagree — take the highest (safest)
        final_tier="$tier_a"
        [[ "$tier_b" -gt "$final_tier" ]] && final_tier="$tier_b"
        [[ "$tier_c" -gt "$final_tier" ]] && final_tier="$tier_c"
    fi

    echo >&2 "🗳️  Vote: heuristic=${tier_a}, ${model_list[0]}=${tier_b}, ${model_c}=${tier_c} → Tier ${final_tier} (majority)"

    log_routing "$task_text" "$tier_a" "$final_tier" "consensus" 0 0 0 0
    sqlite3 "$DB" "UPDATE routing_log SET escalation_reason='consensus: heuristic=${tier_a} ${model_list[0]}=${tier_b} ${model_c}=${tier_c} → ${final_tier}' WHERE id=(SELECT MAX(id) FROM routing_log);" 2>/dev/null

    echo "$final_tier"
}

# consensus_decide()
# Multi-agent decision making on a question
consensus_decide() {
    local task_id="$1"
    local question="$2"
    shift 2
    local agent_ids=("$@")

    local base_url
    base_url=$(jq -r '.models.tier1.base_url // "http://127.0.0.1:11434"' "$CONFIG")
    local model
    model=$(jq -r '.models.tier1.models[0]' "$CONFIG")

    # Collect responses from each agent
    local responses=""
    local i=0
    for agent_id in "${agent_ids[@]}"; do
        local raw_response
        raw_response=$(curl -s --max-time 60 "${base_url}/api/generate" \
            -d "$(jq -n --arg model "$model" --arg prompt "$question" \
                '{model: $model, prompt: $prompt, stream: false, options: {num_predict: 1024, temperature: 0.3}}')" \
            2>/dev/null)

        local resp_text
        resp_text=$(echo "$raw_response" | jq -r '.response // empty')
        [[ -z "$resp_text" ]] && resp_text=$(echo "$raw_response" | jq -r '.thinking // empty')

        responses="${responses}\n--- Agent: ${agent_id} ---\n${resp_text}\n"
        i=$((i + 1))
    done

    # Synthesize responses
    local synth_prompt="Given these ${i} responses to the question \"${question}\", what is the consensus?

${responses}

Return JSON: {\"decision\": \"the consensus answer\", \"confidence\": 0.0-1.0, \"dissent\": \"any notable disagreements or empty string\"}"

    local synth_response
    synth_response=$(curl -s --max-time 60 "${base_url}/api/generate" \
        -d "$(jq -n --arg model "$model" --arg prompt "$synth_prompt" \
            '{model: $model, prompt: $prompt, stream: false, options: {num_predict: 1024, temperature: 0.2}}')" \
        2>/dev/null)

    local result_text
    result_text=$(echo "$synth_response" | jq -r '.response // empty')
    [[ -z "$result_text" ]] && result_text=$(echo "$synth_response" | jq -r '.thinking // empty')

    # Store in shared_state
    sqlite3 "$DB" "INSERT OR REPLACE INTO shared_state
        (key, value, agent_id, category, updated_at)
        VALUES ('consensus_${task_id}',
                '$(echo "$result_text" | head -c 2000 | sed "s/'/''/g")',
                'consensus', 'consensus', datetime('now'));" 2>/dev/null

    log_event "$task_id" "consensus" "consensus_reached" "$result_text"

    echo "$result_text"
}

# If called directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "consensus.sh — source this file, don't run directly"
    echo "Available: consensus_classify, consensus_decide"
fi
