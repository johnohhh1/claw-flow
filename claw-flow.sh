#!/usr/bin/env bash
# claw-flow.sh — Main CLI for Claw-Flow model router + swarm orchestrator
# Usage: claw-flow <command> [args]
#
# Commands:
#   route    <task> [--tier N]     Route a task to optimal model
#   swarm    <task>                Decompose and dispatch across agents
#   status                        Show swarm and routing status
#   stats                         Detailed routing statistics
#   log      [count]              Recent routing log
#   memory   <sub> [args]         Shared state management
#   stalls                        Detect and handle stalled tasks
#   reset    --confirm            Wipe blackboard (start fresh)
#   init                          Initialize/reinitialize blackboard
#   help                          Show this help

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
VERSION="0.2.0"

# Source libs
source "${SKILL_DIR}/lib/classify.sh"
source "${SKILL_DIR}/lib/dispatch.sh"
source "${SKILL_DIR}/lib/memory-bridge.sh"
source "${SKILL_DIR}/lib/monitor.sh"
source "${SKILL_DIR}/lib/topologies.sh"
source "${SKILL_DIR}/lib/consensus.sh"
source "${SKILL_DIR}/lib/learner.sh"
source "${SKILL_DIR}/lib/gateway.sh"
source "${SKILL_DIR}/router.sh"

show_banner() {
    echo "🦞 Claw-Flow v${VERSION}"
    echo "   Model Router + Swarm Orchestrator for OpenClaw"
    echo ""
}

show_help() {
    show_banner
    echo "Usage: claw-flow <command> [args]"
    echo ""
    echo "Routing:"
    echo "  route <task> [--tier auto|0|1|2] [--agent name] [--consensus]"
    echo "                         Route a task to optimal model backend"
    echo "  classify <task>        Show which tier a task would route to"
    echo ""
    echo "Swarm:"
    echo "  swarm <task> [--topology hierarchical|ring|mesh|star]"
    echo "                         Decompose task and dispatch to agents"
    echo "  spawn <agent> <task>   Spawn an agent session via gateway WS"
    echo "  status                 Show active tasks and system health"
    echo "  stalls                 Detect and auto-escalate stalled tasks"
    echo ""
    echo "Analytics:"
    echo "  stats                  Detailed routing statistics"
    echo "  log [count]            Recent routing decisions (default: 20)"
    echo "  learn                  Analyze routing history for improvements"
    echo "  learn --apply          Auto-add suggested keywords to config"
    echo "  learn --report         Generate routing efficiency report"
    echo ""
    echo "Memory:"
    echo "  memory set <k> <v>     Set shared state key"
    echo "  memory get <k>         Get shared state value"
    echo "  memory list [cat]      List shared state (optional category filter)"
    echo "  memory delete <k>      Delete shared state key"
    echo "  memory sync            Sync blackboard → MEMORY.md"
    echo "  memory purge           Remove expired entries"
    echo ""
    echo "Gateway:"
    echo "  gateway status         Check gateway WS connectivity"
    echo ""
    echo "Admin:"
    echo "  init                   Initialize blackboard database"
    echo "  reset --confirm        Wipe all data and reinitialize"
    echo "  version                Show version"
    echo ""
    echo "Tiers:"
    echo "  0 = Local Ollama (free, fast, limited)"
    echo "  1 = Cloud budget (kimi, glm, qwen — cheap)"
    echo "  2 = Premium (Codex, Claude — expensive, best)"
    echo ""
}

# Swarm decomposition — auto-decompose via model, create subtasks, assign agents
cmd_swarm() {
    local task="$1"
    shift || true

    # Parse --topology flag
    local topology="hierarchical"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --topology) topology="$2"; shift 2 ;;
            *) shift ;;
        esac
    done

    # Validate topology
    case "$topology" in
        hierarchical|ring|mesh|star) ;;
        *) echo "ERROR: Unknown topology '$topology' (use: hierarchical, ring, mesh, star)" >&2; return 1 ;;
    esac

    show_banner
    echo "📋 Decomposing task: ${task:0:80}..."
    echo "🔗 Topology: ${topology}"
    echo ""

    # Create parent task
    local parent_id
    parent_id="swarm-$(date +%Y%m%d-%H%M%S)-$(head -c 3 /dev/urandom | xxd -p)"

    sqlite3 "$DB" "INSERT INTO tasks
        (id, title, status, assigned_agent, model_tier, topology)
        VALUES ('$parent_id',
                '$(echo "$task" | head -c 200 | sed "s/'/''/g")',
                'running', 'red-orchestrator', 2, '$topology');"

    log_event "$parent_id" "red-orchestrator" "swarm_start" "topology=$topology task=$task"

    # Mesh topology doesn't need decomposition — duplicates the task across agents
    if [[ "$topology" == "mesh" ]]; then
        echo "🧠 Mesh topology: dispatching same task to all agents..."
        echo ""
        local mesh_count
        mesh_count=$(topology_mesh "$parent_id" "$task")
        echo ""
        echo "🔀 Swarm ${parent_id} ready with ${mesh_count} tasks (mesh)"
        echo ""
        sqlite3 -header -column "$DB" \
            "SELECT id, title, assigned_agent as agent, model_tier as tier, status, depends_on
             FROM tasks WHERE parent_id='$parent_id' ORDER BY id;"
        echo ""
        echo "Monitor: claw-flow status"
        return 0
    fi

    # ─── AUTO-DECOMPOSE via Tier 1 model ───
    local decompose_prompt="You are a task decomposer for a multi-agent AI system.
Break this task into 2-6 atomic subtasks. For each subtask, assign ONE agent.

Available agents:
- backend-eng: API routes, database, server logic, DevOps, scripting
- frontend-qa: UI components, CSS, accessibility, testing, docs
- research: Investigation, data analysis, complex reasoning
- architect: System design, component relationships, tech decisions
- tester: Test creation, validation, coverage, edge cases
- reviewer: Code review, PR quality, best practices enforcement
- optimizer: Performance analysis, bottleneck detection, refactoring
- documenter: Documentation, READMEs, API docs, runbooks, comments

Respond ONLY with a JSON array. No explanation. Example:
[{\"title\":\"Design the system architecture\",\"agent\":\"architect\"},{\"title\":\"Implement API endpoints\",\"agent\":\"backend-eng\"},{\"title\":\"Write unit tests\",\"agent\":\"tester\"},{\"title\":\"Write API documentation\",\"agent\":\"documenter\"}]

Task to decompose: ${task}"

    local ollama_url
    ollama_url=$(jq -r '.models.tier1.base_url // "http://127.0.0.1:11434"' "$CONFIG")
    local model
    model=$(jq -r '.models.tier1.models[0]' "$CONFIG")

    echo "🧠 Asking ${model} to decompose..."

    local raw_response
    raw_response=$(curl -s --max-time 90 "${ollama_url}/api/generate" \
        -d "$(jq -n --arg model "$model" --arg prompt "$decompose_prompt" \
            '{model: $model, prompt: $prompt, stream: false, options: {num_predict: 4096, temperature: 0.3}}')" \
        2>/dev/null)

    local response_text
    response_text=$(echo "$raw_response" | jq -r '.response // empty')

    # Fallback: some thinking models put content in .thinking instead of .response
    if [[ -z "$response_text" ]]; then
        response_text=$(echo "$raw_response" | jq -r '.thinking // empty')
    fi

    # Extract JSON array from response (handles markdown fencing, thinking text, etc.)
    local json_array
    json_array=$(echo "$response_text" | python3 -c "
import sys, json, re
text = sys.stdin.read()
# Strip markdown code fences
text = re.sub(r'\`\`\`json\s*', '', text)
text = re.sub(r'\`\`\`\s*', '', text)
# Find first JSON array in text
match = re.search(r'\[[\s\S]*?\](?=\s*$|\s*[^,\]\}\w])', text)
if not match:
    # Try greedy: find outermost [ ... ]
    start = text.find('[')
    end = text.rfind(']')
    if start >= 0 and end > start:
        candidate = text[start:end+1]
        try:
            json.loads(candidate)
            print(candidate)
            sys.exit(0)
        except: pass
    sys.exit(1)
try:
    parsed = json.loads(match.group())
    print(json.dumps(parsed))
except:
    # Greedy fallback
    start = text.find('[')
    end = text.rfind(']')
    if start >= 0 and end > start:
        try:
            parsed = json.loads(text[start:end+1])
            print(json.dumps(parsed))
            sys.exit(0)
        except: pass
    sys.exit(1)
" 2>/dev/null)

    if [[ -z "$json_array" ]] || ! echo "$json_array" | jq empty 2>/dev/null; then
        echo "⚠️  Auto-decompose returned invalid JSON. Falling back to manual mode."
        echo ""
        echo "Raw response:"
        echo "$response_text" | head -20
        echo ""
        echo "Manually create subtasks with:"
        echo "  claw-flow route \"subtask description\" --agent backend-eng"
        return 0
    fi

    # Dispatch based on topology
    local count
    case "$topology" in
        ring)
            echo "📦 Ring topology — sequential pipeline:"
            echo ""
            count=$(topology_ring "$parent_id" "$json_array")
            ;;
        star)
            echo "📦 Star topology — hub-spoke:"
            echo ""
            count=$(topology_star "$parent_id" "$json_array")
            ;;
        hierarchical|*)
            # Original hierarchical behavior
            count=$(echo "$json_array" | jq 'length')
            echo "📦 Got ${count} subtasks:"
            echo ""

            local i=0
            while [[ $i -lt $count ]]; do
                local sub_title sub_agent sub_tier sub_id
                sub_title=$(echo "$json_array" | jq -r ".[$i].title")
                sub_agent=$(echo "$json_array" | jq -r ".[$i].agent // \"backend-eng\"")
                sub_id="${parent_id}-sub${i}"

                sub_tier=$(classify_task "$sub_title")

                sqlite3 "$DB" "INSERT INTO tasks
                    (id, parent_id, title, assigned_agent, model_tier, status, topology)
                    VALUES ('$sub_id', '$parent_id',
                            '$(echo "$sub_title" | sed "s/'/''/g")',
                            '$sub_agent', $sub_tier, 'pending', 'hierarchical');"

                log_event "$sub_id" "$sub_agent" "subtask_created" "parent=$parent_id tier=$sub_tier"

                local tier_label
                case "$sub_tier" in
                    0) tier_label="T0:local" ;;
                    1) tier_label="T1:cloud" ;;
                    2) tier_label="T2:premium" ;;
                esac

                echo "  ├── [$tier_label] $sub_title → $sub_agent"
                i=$((i + 1))
            done
            ;;
    esac

    echo ""
    echo "🔀 Swarm ${parent_id} ready with ${count} subtasks (${topology})"
    echo ""
    echo "Execute all pending subtasks:"
    echo "  for each: claw-flow route \"<title>\" --tier <N> --agent <name>"
    echo ""
    echo "Or let Red handle dispatch by reading the blackboard:"
    sqlite3 -header -column "$DB" \
        "SELECT id, title, assigned_agent as agent, model_tier as tier, status, depends_on
         FROM tasks WHERE parent_id='$parent_id' ORDER BY id;"
    echo ""
    echo "Monitor: claw-flow status"
}

# Reset / wipe blackboard
cmd_reset() {
    if [[ "${1:-}" != "--confirm" ]]; then
        echo "⚠️  This will DELETE all tasks, routing logs, and shared state."
        echo "Run with --confirm to proceed."
        return 1
    fi

    rm -f "$DB"
    bash "${SKILL_DIR}/init-blackboard.sh"
    echo ""
    echo "🗑️  Blackboard wiped and reinitialized."
}

# Classify only (no dispatch)
cmd_classify() {
    local task="$1"
    local tier
    tier=$(classify_task "$task")
    local tier_name
    case "$tier" in
        0) tier_name="Local (Ollama)" ;;
        1) tier_name="Cloud Budget (Kimi/GLM/Qwen)" ;;
        2) tier_name="Premium (Codex/Claude)" ;;
        *) tier_name="Unknown" ;;
    esac
    echo "Task: ${task:0:80}"
    echo "Tier: ${tier} — ${tier_name}"
}

# ─── MAIN DISPATCHER ───
cmd="${1:-help}"
shift || true

case "$cmd" in
    route)
        [[ $# -lt 1 ]] && { echo "Usage: claw-flow route <task> [--tier N]" >&2; exit 1; }
        claw_route "$@"
        ;;
    classify)
        [[ $# -lt 1 ]] && { echo "Usage: claw-flow classify <task>" >&2; exit 1; }
        cmd_classify "$1"
        ;;
    swarm)
        [[ $# -lt 1 ]] && { echo "Usage: claw-flow swarm <task> [--topology hierarchical|ring|mesh|star]" >&2; exit 1; }
        cmd_swarm "$@"
        ;;
    spawn)
        [[ $# -lt 2 ]] && { echo "Usage: claw-flow spawn <agent_id> <task>" >&2; exit 1; }
        show_banner
        echo "🚀 Spawning agent session: $1"
        echo "📋 Task: ${2:0:80}..."
        echo ""
        _spawn_key=""
        if _spawn_key=$(dispatch_to_agent "$1" "$2"); then
            echo "✅ Session spawned: ${_spawn_key}"
            echo ""
            echo "Monitor: claw-flow status"
        else
            echo "❌ Spawn failed. Check gateway connectivity:"
            echo "   claw-flow gateway status"
        fi
        ;;
    gateway)
        case "${1:-status}" in
            status) gateway_status ;;
            *) echo "Usage: claw-flow gateway status" ;;
        esac
        ;;
    status)
        show_status
        ;;
    stats)
        show_stats
        ;;
    stalls)
        detect_stalls
        ;;
    log)
        show_log "${1:-20}"
        ;;
    learn)
        case "${1:-}" in
            --apply)  learn_apply ;;
            --report) learn_report ;;
            *)        learn_analyze ;;
        esac
        ;;
    memory)
        subcmd="${1:-help}"
        shift || true
        case "$subcmd" in
            set)
                [[ $# -lt 2 ]] && { echo "Usage: claw-flow memory set <key> <value> [agent] [category]" >&2; exit 1; }
                memory_set "$1" "$2" "${3:-main}" "${4:-general}"
                ;;
            get)
                [[ $# -lt 1 ]] && { echo "Usage: claw-flow memory get <key>" >&2; exit 1; }
                memory_get "$1"
                ;;
            list)
                memory_list "${1:-}"
                ;;
            delete)
                [[ $# -lt 1 ]] && { echo "Usage: claw-flow memory delete <key>" >&2; exit 1; }
                memory_delete "$1"
                ;;
            sync)
                memory_sync
                ;;
            purge)
                memory_purge
                ;;
            *)
                echo "Usage: claw-flow memory {set|get|list|delete|sync|purge}"
                ;;
        esac
        ;;
    init)
        bash "${SKILL_DIR}/init-blackboard.sh"
        ;;
    reset)
        cmd_reset "${1:-}"
        ;;
    version)
        echo "claw-flow v${VERSION}"
        ;;
    help|--help|-h)
        show_help
        ;;
    *)
        echo "Unknown command: $cmd" >&2
        echo "Run 'claw-flow help' for usage." >&2
        exit 1
        ;;
esac
