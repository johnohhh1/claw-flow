#!/usr/bin/env bash
# learner.sh — Learn from routing history to improve classification
# Analyzes escalation patterns and suggests keyword updates

set -euo pipefail

SKILL_DIR="${SKILL_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}"
CONFIG="${SKILL_DIR}/config.json"
DB="${SKILL_DIR}/blackboard.db"

# Stopwords to exclude from keyword extraction
STOPWORDS="the a an and or to for of in on is it this that with from are was were be been has have had do does did will would could should may might can not no but if at by"

# Extract frequent keywords from escalated task summaries
_extract_keywords() {
    sqlite3 "$DB" "SELECT task_summary FROM routing_log WHERE escalated=1;" 2>/dev/null | \
        tr '[:upper:]' '[:lower:]' | \
        tr -cs '[:alpha:]' '\n' | \
        grep -vwF -f <(echo "$STOPWORDS" | tr ' ' '\n') 2>/dev/null | \
        sort | uniq -c | sort -rn | head -20
}

# Get existing always_tier2 keywords from config
_get_existing_keywords() {
    jq -r '.router.always_tier2[]' "$CONFIG" 2>/dev/null
}

# learn_analyze()
# Read-only analysis of routing history
learn_analyze() {
    echo "🦞 Claw-Flow Learning Analysis"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # 1. Escalation patterns
    local escalation_count
    escalation_count=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log WHERE escalated=1;" 2>/dev/null || echo "0")
    echo "📈 Escalation Patterns:"
    echo "   Total escalations: ${escalation_count}"
    echo ""

    if [[ "$escalation_count" -gt 0 ]]; then
        echo "   Recent escalated tasks:"
        sqlite3 -separator ' | ' "$DB" \
            "SELECT task_summary, classified_tier, actual_tier
             FROM routing_log WHERE escalated = 1
             ORDER BY created_at DESC LIMIT 10;" 2>/dev/null | \
            while IFS= read -r line; do
                echo "     ${line}"
            done
        echo ""
    fi

    # 2. Tier mismatches
    local mismatch_count
    mismatch_count=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log WHERE classified_tier != actual_tier;" 2>/dev/null || echo "0")
    echo "⚠️  Tier Mismatches (classified != actual): ${mismatch_count}"
    if [[ "$mismatch_count" -gt 0 ]]; then
        sqlite3 -separator ' | ' "$DB" \
            "SELECT task_summary, classified_tier as 'from', actual_tier as 'to'
             FROM routing_log WHERE classified_tier != actual_tier
             ORDER BY created_at DESC LIMIT 10;" 2>/dev/null | \
            while IFS= read -r line; do
                echo "     ${line}"
            done
    fi
    echo ""

    # 3. Latency by tier
    echo "⏱️  Average Latency by Tier:"
    sqlite3 -separator ' | ' "$DB" \
        "SELECT classified_tier as tier, ROUND(AVG(latency_ms)) as avg_ms, COUNT(*) as count
         FROM routing_log GROUP BY classified_tier
         ORDER BY classified_tier;" 2>/dev/null | \
        while IFS= read -r line; do
            echo "     Tier ${line}"
        done
    echo ""

    # 4. Accuracy stats
    local total_routes
    total_routes=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log;" 2>/dev/null || echo "0")
    local correct_routes
    correct_routes=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log WHERE classified_tier = actual_tier;" 2>/dev/null || echo "0")

    if [[ "$total_routes" -gt 0 ]]; then
        local accuracy
        accuracy=$(echo "scale=1; $correct_routes * 100 / $total_routes" | bc 2>/dev/null || echo "N/A")
        echo "🎯 Classifier Accuracy: ${accuracy}% (${correct_routes}/${total_routes} correct)"
    else
        echo "🎯 Classifier Accuracy: N/A (no routing data)"
    fi
    echo ""

    # 5. Suggested keywords
    echo "💡 Suggested Keywords for always_tier2:"
    local existing_keywords
    existing_keywords=$(_get_existing_keywords)
    local suggestions=""

    if [[ "$escalation_count" -gt 0 ]]; then
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            local count word
            count=$(echo "$line" | awk '{print $1}')
            word=$(echo "$line" | awk '{print $2}')
            [[ -z "$word" || ${#word} -lt 4 ]] && continue
            # Check if already in always_tier2
            if ! echo "$existing_keywords" | grep -qiw "$word"; then
                echo "     ${word} (appeared ${count}x in escalated tasks)"
                suggestions="${suggestions}${word}\n"
            fi
        done < <(_extract_keywords)
    fi
    [[ -z "$suggestions" ]] && echo "     (none — classifier seems well-tuned)"
    echo ""

    # 6. Cost savings estimate
    echo "💰 Cost Analysis:"
    local tier2_count
    tier2_count=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log WHERE actual_tier=2;" 2>/dev/null || echo "0")
    local tier1_count
    tier1_count=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log WHERE actual_tier=1;" 2>/dev/null || echo "0")
    local tier0_count
    tier0_count=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log WHERE actual_tier=0;" 2>/dev/null || echo "0")
    echo "     Tier 0 (free):    ${tier0_count} calls"
    echo "     Tier 1 (budget):  ${tier1_count} calls"
    echo "     Tier 2 (premium): ${tier2_count} calls"
    if [[ "$total_routes" -gt 0 ]]; then
        local saved
        saved=$(echo "scale=0; ($tier0_count + $tier1_count) * 100 / $total_routes" | bc 2>/dev/null || echo "N/A")
        echo "     ${saved}% of tasks routed to cheaper tiers"
    fi
    echo ""
}

# learn_apply()
# Add suggested keywords to config.json
learn_apply() {
    local escalation_count
    escalation_count=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log WHERE escalated=1;" 2>/dev/null || echo "0")

    if [[ "$escalation_count" -eq 0 ]]; then
        echo "✅ No escalation data to learn from."
        return 0
    fi

    local existing_keywords
    existing_keywords=$(_get_existing_keywords)
    local new_keywords=()

    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        local count word
        count=$(echo "$line" | awk '{print $1}')
        word=$(echo "$line" | awk '{print $2}')
        [[ -z "$word" || ${#word} -lt 4 ]] && continue
        [[ "$count" -lt 2 ]] && continue  # Only add if appears 2+ times
        if ! echo "$existing_keywords" | grep -qiw "$word"; then
            new_keywords+=("$word")
        fi
    done < <(_extract_keywords)

    if [[ ${#new_keywords[@]} -eq 0 ]]; then
        echo "✅ No new keywords to add — classifier is well-tuned."
        return 0
    fi

    echo "📝 Adding ${#new_keywords[@]} keywords to always_tier2:"
    for kw in "${new_keywords[@]}"; do
        echo "     + ${kw}"
    done

    # Update config.json using jq
    local tmpfile
    tmpfile=$(mktemp)
    local jq_filter='.router.always_tier2'
    for kw in "${new_keywords[@]}"; do
        jq_filter="${jq_filter} + [\"${kw}\"]"
    done

    jq ".router.always_tier2 = (${jq_filter} | unique)" "$CONFIG" > "$tmpfile" && \
        mv "$tmpfile" "$CONFIG"

    log_event "learner" "system" "keywords_added" "added: ${new_keywords[*]}"

    echo ""
    echo "✅ Config updated. New always_tier2 list:"
    jq -r '.router.always_tier2[]' "$CONFIG" | while read -r kw; do
        echo "     - ${kw}"
    done
}

# learn_report()
# Generate full routing efficiency report as markdown
learn_report() {
    local report_file="${SKILL_DIR}/routing-report.md"
    local timestamp
    timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    local total_routes
    total_routes=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log;" 2>/dev/null || echo "0")
    local correct_routes
    correct_routes=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log WHERE classified_tier = actual_tier;" 2>/dev/null || echo "0")
    local escalation_count
    escalation_count=$(sqlite3 "$DB" "SELECT COUNT(*) FROM routing_log WHERE escalated=1;" 2>/dev/null || echo "0")

    local accuracy="N/A"
    local escalation_rate="N/A"
    if [[ "$total_routes" -gt 0 ]]; then
        accuracy=$(echo "scale=1; $correct_routes * 100 / $total_routes" | bc 2>/dev/null || echo "N/A")
        escalation_rate=$(echo "scale=1; $escalation_count * 100 / $total_routes" | bc 2>/dev/null || echo "N/A")
    fi

    cat > "$report_file" <<REPORT
# Claw-Flow Routing Efficiency Report

Generated: ${timestamp}

## Summary

| Metric | Value |
|--------|-------|
| Total routes | ${total_routes} |
| Classifier accuracy | ${accuracy}% |
| Escalation rate | ${escalation_rate}% |
| Total escalations | ${escalation_count} |

## Routes by Tier

$(sqlite3 -header -separator ' | ' "$DB" \
    "SELECT classified_tier as Tier, COUNT(*) as Count,
            ROUND(AVG(latency_ms)) as 'Avg Latency (ms)',
            SUM(tokens_in + tokens_out) as 'Total Tokens'
     FROM routing_log GROUP BY classified_tier ORDER BY classified_tier;" 2>/dev/null || echo "No data")

## Routes by Model

$(sqlite3 -header -separator ' | ' "$DB" \
    "SELECT model_used as Model, COUNT(*) as Count,
            ROUND(AVG(latency_ms)) as 'Avg Latency (ms)',
            SUM(escalated) as Escalations
     FROM routing_log GROUP BY model_used ORDER BY Count DESC;" 2>/dev/null || echo "No data")

## Top Escalation Patterns

$(sqlite3 -separator ' | ' "$DB" \
    "SELECT task_summary, classified_tier, actual_tier, escalation_reason
     FROM routing_log WHERE escalated=1
     ORDER BY created_at DESC LIMIT 20;" 2>/dev/null || echo "No escalations")

## Keyword Coverage

Current always_tier2 keywords:
$(jq -r '.router.always_tier2[]' "$CONFIG" 2>/dev/null | while read -r kw; do echo "- ${kw}"; done)

Current always_local keywords:
$(jq -r '.router.always_local[]' "$CONFIG" 2>/dev/null | while read -r kw; do echo "- ${kw}"; done)

---
*Generated by claw-flow v0.2 learner*
REPORT

    echo "📊 Report saved to: ${report_file}"
}

# CLI dispatcher
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    cmd="${1:-analyze}"
    shift || true

    case "$cmd" in
        analyze)  learn_analyze ;;
        apply)    learn_apply ;;
        report)   learn_report ;;
        *)
            echo "Usage: learner.sh {analyze|apply|report}"
            ;;
    esac
fi
