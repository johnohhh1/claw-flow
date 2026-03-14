#!/usr/bin/env bash
# router.sh — Source-able routing wrapper for other OpenClaw skills
# Usage in other skills:
#   source ~/.openclaw/skills/claw-flow/router.sh
#   result=$(claw_route "analyze the security report" --tier auto)
#   result=$(claw_route "classify this sender" --tier 0)

CLAW_FLOW_DIR="${CLAW_FLOW_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)}"

# Source dependencies
source "${CLAW_FLOW_DIR}/lib/classify.sh"
source "${CLAW_FLOW_DIR}/lib/dispatch.sh"

# Main routing function — classify then dispatch
# Usage: claw_route "task text" [--tier auto|0|1|2] [--agent name] [--context label]
claw_route() {
    local task_text="$1"
    shift || true

    local tier="auto"
    local agent="main"
    local context=""
    local use_consensus=false

    # Parse optional flags
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --tier)      tier="$2"; shift 2 ;;
            --agent)     agent="$2"; shift 2 ;;
            --context)   context="$2"; shift 2 ;;
            --consensus) use_consensus=true; shift ;;
            *) echo "Unknown flag: $1" >&2; shift ;;
        esac
    done

    # Auto-classify if tier not specified
    if [[ "$tier" == "auto" ]]; then
        # Check if consensus is enabled globally or via flag
        local consensus_enabled
        consensus_enabled=$(jq -r '.router.consensus_enabled // false' "$config" 2>/dev/null)
        if [[ "$use_consensus" == "true" || "$consensus_enabled" == "true" ]]; then
            tier=$(consensus_classify "$task_text")
        else
            tier=$(classify_task "$task_text" "$context")
        fi
    fi

    # Validate tier
    if [[ ! "$tier" =~ ^[012]$ ]]; then
        echo "ERROR: Invalid tier '$tier' (must be 0, 1, or 2)" >&2
        return 1
    fi

    # Log the routing decision
    local config="${CLAW_FLOW_DIR}/config.json"
    local verbose
    verbose=$(jq -r '.logging.verbose // false' "$config" 2>/dev/null)
    if [[ "$verbose" == "true" ]]; then
        echo "[claw-flow] Routing to Tier ${tier} (agent=${agent})" >&2
    fi

    # Log to file
    local log_file
    log_file=$(jq -r '.logging.log_file // "/dev/null"' "$config" 2>/dev/null)
    echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] ROUTE tier=${tier} agent=${agent} task=\"${task_text:0:100}\"" \
        >> "$log_file" 2>/dev/null || true

    # Dispatch
    dispatch_task "$task_text" "$tier" "$agent"
}

# Quick route for piping
# echo "summarize this" | claw_route_stdin --tier 1
claw_route_stdin() {
    local task_text
    task_text=$(cat)
    claw_route "$task_text" "$@"
}

# If called directly (not sourced)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    if [[ $# -lt 1 ]]; then
        echo "Usage: router.sh <task_text> [--tier auto|0|1|2] [--agent name]" >&2
        echo ""
        echo "Or source it in your skill:"
        echo "  source ~/.openclaw/skills/claw-flow/router.sh"
        echo "  claw_route \"your task here\" --tier auto"
        exit 1
    fi
    claw_route "$@"
fi
