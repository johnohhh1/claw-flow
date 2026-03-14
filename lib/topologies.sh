#!/usr/bin/env bash
# topologies.sh — Swarm topology implementations (ring, mesh, star)
# Determines how subtasks relate to each other

set -euo pipefail

SKILL_DIR="${SKILL_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}"
DB="${SKILL_DIR}/blackboard.db"

# topology_ring()
# Sequential pipeline: each task depends on the previous one
# Output of task N feeds as input to task N+1
topology_ring() {
    local parent_id="$1"
    local json_array="$2"

    local count
    count=$(echo "$json_array" | jq 'length')
    local prev_id=""

    local i=0
    while [[ $i -lt $count ]]; do
        local sub_title sub_agent sub_tier sub_id depends
        sub_title=$(echo "$json_array" | jq -r ".[$i].title")
        sub_agent=$(echo "$json_array" | jq -r ".[$i].agent // \"backend-eng\"")
        sub_id="${parent_id}-sub${i}"

        sub_tier=$(classify_task "$sub_title")

        depends="$prev_id"
        local status="pending"
        # First task in ring can start immediately
        if [[ $i -eq 0 ]]; then
            depends=""
        fi

        sqlite3 "$DB" "INSERT INTO tasks
            (id, parent_id, title, assigned_agent, model_tier, status, topology, depends_on)
            VALUES ('$sub_id', '$parent_id',
                    '$(echo "$sub_title" | sed "s/'/''/g")',
                    '$sub_agent', $sub_tier, '$status', 'ring',
                    '$(echo "$depends" | sed "s/'/''/g")');"

        log_event "$sub_id" "$sub_agent" "subtask_created" "parent=$parent_id tier=$sub_tier topology=ring depends_on=$depends"

        local tier_label
        case "$sub_tier" in
            0) tier_label="T0:local" ;;
            1) tier_label="T1:cloud" ;;
            2) tier_label="T2:premium" ;;
        esac

        local dep_info=""
        [[ -n "$depends" ]] && dep_info=" (waits for ${depends})"
        echo "  ├── [$tier_label] $sub_title → $sub_agent${dep_info}"

        prev_id="$sub_id"
        i=$((i + 1))
    done

    echo "$count"
}

# topology_mesh()
# Parallel competing: same task dispatched to all available agents
# Results collected and synthesized at the end
topology_mesh() {
    local parent_id="$1"
    local task_text="$2"

    # Get available agents from config
    local agents
    agents=$(jq -r '.swarm.agents | keys[]' "$CONFIG" 2>/dev/null)
    local agent_count=0
    local agent_ids=""

    while IFS= read -r agent; do
        [[ -z "$agent" ]] && continue
        local sub_id="${parent_id}-mesh${agent_count}"

        local sub_tier
        sub_tier=$(classify_task "$task_text")

        sqlite3 "$DB" "INSERT INTO tasks
            (id, parent_id, title, assigned_agent, model_tier, status, topology)
            VALUES ('$sub_id', '$parent_id',
                    '$(echo "$task_text" | head -c 200 | sed "s/'/''/g")',
                    '$agent', $sub_tier, 'pending', 'mesh');"

        log_event "$sub_id" "$agent" "subtask_created" "parent=$parent_id tier=$sub_tier topology=mesh"

        local tier_label
        case "$sub_tier" in
            0) tier_label="T0:local" ;;
            1) tier_label="T1:cloud" ;;
            2) tier_label="T2:premium" ;;
        esac

        echo "  ├── [$tier_label] $task_text → $agent (parallel)"

        if [[ -n "$agent_ids" ]]; then
            agent_ids="${agent_ids},${sub_id}"
        else
            agent_ids="$sub_id"
        fi
        agent_count=$((agent_count + 1))
    done <<< "$agents"

    # Create synthesis task that depends on all mesh tasks
    local synth_id="${parent_id}-synthesis"
    sqlite3 "$DB" "INSERT INTO tasks
        (id, parent_id, title, assigned_agent, model_tier, status, topology, depends_on)
        VALUES ('$synth_id', '$parent_id',
                'Synthesize and compare results from all agents',
                'research', 2, 'pending', 'mesh',
                '$agent_ids');"

    log_event "$synth_id" "research" "subtask_created" "parent=$parent_id topology=mesh type=synthesis depends_on=$agent_ids"

    echo "  └── [T2:premium] Synthesis task → research (waits for all)"

    echo "$((agent_count + 1))"
}

# topology_star()
# Hub-spoke: independent subtasks + hub synthesis at the end
# Workers don't know about each other, hub sees everything
topology_star() {
    local parent_id="$1"
    local json_array="$2"

    local count
    count=$(echo "$json_array" | jq 'length')
    local all_ids=""

    local i=0
    while [[ $i -lt $count ]]; do
        local sub_title sub_agent sub_tier sub_id
        sub_title=$(echo "$json_array" | jq -r ".[$i].title")
        sub_agent=$(echo "$json_array" | jq -r ".[$i].agent // \"backend-eng\"")
        sub_id="${parent_id}-sub${i}"

        sub_tier=$(classify_task "$sub_title")

        # All subtasks are independent (no depends_on)
        sqlite3 "$DB" "INSERT INTO tasks
            (id, parent_id, title, assigned_agent, model_tier, status, topology)
            VALUES ('$sub_id', '$parent_id',
                    '$(echo "$sub_title" | sed "s/'/''/g")',
                    '$sub_agent', $sub_tier, 'pending', 'star');"

        log_event "$sub_id" "$sub_agent" "subtask_created" "parent=$parent_id tier=$sub_tier topology=star"

        local tier_label
        case "$sub_tier" in
            0) tier_label="T0:local" ;;
            1) tier_label="T1:cloud" ;;
            2) tier_label="T2:premium" ;;
        esac

        echo "  ├── [$tier_label] $sub_title → $sub_agent (independent)"

        if [[ -n "$all_ids" ]]; then
            all_ids="${all_ids},${sub_id}"
        else
            all_ids="$sub_id"
        fi
        i=$((i + 1))
    done

    # Create hub synthesis task that depends on ALL subtasks
    local hub_id="${parent_id}-hub"
    sqlite3 "$DB" "INSERT INTO tasks
        (id, parent_id, title, assigned_agent, model_tier, status, topology, depends_on)
        VALUES ('$hub_id', '$parent_id',
                'Hub synthesis: merge and integrate all results',
                'research', 2, 'pending', 'star',
                '$all_ids');"

    log_event "$hub_id" "research" "subtask_created" "parent=$parent_id topology=star type=hub depends_on=$all_ids"

    echo "  └── [T2:premium] Hub synthesis → research (waits for all)"

    echo "$((count + 1))"
}

# If called directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "topologies.sh — source this file, don't run directly"
    echo "Available: topology_ring, topology_mesh, topology_star"
fi
