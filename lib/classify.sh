#!/usr/bin/env bash
# classify.sh — Task classification heuristics for model routing
# Returns tier number (0, 1, or 2) to stdout

set -euo pipefail

SKILL_DIR="${SKILL_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}"
CONFIG="${SKILL_DIR}/config.json"

classify_task() {
    local task_text="$1"
    local context="${2:-}"
    local task_lower
    task_lower="$(echo "$task_text" | tr '[:upper:]' '[:lower:]')"

    # --- ALWAYS TIER 2 (premium) ---
    local always_t2
    always_t2=$(jq -r '.router.always_tier2[]' "$CONFIG" 2>/dev/null)
    while IFS= read -r keyword; do
        if [[ -n "$keyword" ]] && echo "$task_lower" | grep -qi "$keyword"; then
            echo "2"
            return 0
        fi
    done <<< "$always_t2"

    # --- ALWAYS TIER 0 (local) ---
    local always_local
    always_local=$(jq -r '.router.always_local[]' "$CONFIG" 2>/dev/null)
    while IFS= read -r keyword; do
        if [[ -n "$keyword" ]] && echo "$task_lower" | grep -qi "$keyword"; then
            echo "0"
            return 0
        fi
    done <<< "$always_local"

    # --- HEURISTIC CLASSIFICATION ---

    # Vision/image tasks → Tier 2
    if echo "$task_lower" | grep -qiE "image|attachment|screenshot|photo|vision|read.*png|read.*jpg|read.*pdf"; then
        echo "2"
        return 0
    fi

    # Complex reasoning signals → Tier 2
    if echo "$task_lower" | grep -qiE "analyze|investigate|compare.*and|why does|explain why|debug|architect|design system|security audit|pentest"; then
        echo "2"
        return 0
    fi

    # Code generation → Tier 2
    if echo "$task_lower" | grep -qiE "write.*(code|function|script|endpoint|api|module|class|component|handler|route)|implement|build.*(api|endpoint|app|server|service)|create.*(endpoint|api|function|component|app)|refactor|fix.*bug|deploy|migrate"; then
        echo "2"
        return 0
    fi

    # Language-specific tasks → Tier 2 (if they mention a lang, they want code)
    if echo "$task_lower" | grep -qiE "(python|javascript|typescript|rust|golang|bash|node\.?js|react|fastapi|nextjs|django|flask).*(endpoint|function|script|api|app|server|component|hook)"; then
        echo "2"
        return 0
    fi

    # Summarization, drafting → Tier 1
    if echo "$task_lower" | grep -qiE "summarize|draft|rewrite|rephrase|outline|format|list|schedule|brief"; then
        echo "1"
        return 0
    fi

    # Simple extraction, classification → Tier 0
    if echo "$task_lower" | grep -qiE "extract|classify|categorize|count|which|what is|who is|true or false|yes or no"; then
        echo "0"
        return 0
    fi

    # Short input likely = simple task → Tier 0
    local word_count
    word_count=$(echo "$task_text" | wc -w)
    if [[ "$word_count" -lt 15 ]]; then
        echo "0"
        return 0
    fi

    # Default to configured tier
    local default_tier
    default_tier=$(jq -r '.router.default_tier // 1' "$CONFIG")
    echo "$default_tier"
    return 0
}

# If called directly (not sourced)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    if [[ $# -lt 1 ]]; then
        echo "Usage: classify.sh <task_text> [context]" >&2
        exit 1
    fi
    classify_task "$1" "${2:-}"
fi
