#!/usr/bin/env bash
# gateway.sh — OpenClaw Gateway WebSocket client for session spawning
# Connects to gateway WS, authenticates, spawns agent sessions, sends tasks

set -euo pipefail

SKILL_DIR="${SKILL_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}"
CONFIG="${SKILL_DIR}/config.json"
DB="${SKILL_DIR}/blackboard.db"
OPENCLAW_CONFIG="${HOME}/.openclaw/openclaw.json"
OPENCLAW_NODE_MODULES="${HOME}/.npm-global/lib/node_modules/openclaw/node_modules"

# Gateway defaults
# Read gateway port from openclaw.json, fallback to 28443
_GATEWAY_PORT=$(jq -r '.gateway.port // 28443' "$OPENCLAW_CONFIG" 2>/dev/null)
GATEWAY_WS_URL="${GATEWAY_WS_URL:-ws://127.0.0.1:${_GATEWAY_PORT}}"

# Get gateway auth token from openclaw.json
_get_gateway_token() {
    jq -r '.gateway.auth.token // empty' "$OPENCLAW_CONFIG" 2>/dev/null
}

# sessions_spawn()
# Connects to gateway WS, creates a session, patches subagent fields,
# sends the task message, returns the session key.
#
# Usage: sessions_spawn <parent_session_key> <agent_id> <task_text> [channel]
# Returns: JSON { "ok": true, "sessionKey": "...", "agentId": "..." }
#      or: JSON { "ok": false, "error": "..." }
sessions_spawn() {
    local parent_key="$1"
    local agent_id="$2"
    local task_text="$3"
    local channel="${4:-webchat}"

    local token
    token=$(_get_gateway_token)
    if [[ -z "$token" ]]; then
        echo '{"ok":false,"error":"No gateway auth token found in openclaw.json"}'
        return 1
    fi

    # Use node with OpenClaw's bundled ws module for WS protocol handling
    GATEWAY_WS_URL="$GATEWAY_WS_URL" NODE_PATH="$OPENCLAW_NODE_MODULES" node -e "
const WebSocket = require('ws');

const WS_URL  = process.env.GATEWAY_WS_URL;
const TOKEN   = $(jq -n --arg t "$token" '$t');
const PARENT  = $(jq -n --arg p "$parent_key" '$p');
const AGENT   = $(jq -n --arg a "$agent_id" '$a');
const TASK    = $(jq -n --arg t "$task_text" '$t');
const CHANNEL = $(jq -n --arg c "$channel" '$c');

let reqCounter = 0;
function genId(prefix) { return prefix + '-' + (++reqCounter) + '-' + Date.now(); }
function genIdempotencyKey() { return Date.now() + '-' + Math.random().toString(36).slice(2, 10); }

const ws = new WebSocket(WS_URL);
const pending = new Map();

function send(method, params, timeoutMs) {
    timeoutMs = timeoutMs || 15000;
    return new Promise((resolve, reject) => {
        const id = genId('req');
        pending.set(id, { resolve, reject });
        ws.send(JSON.stringify({ type: 'req', id, method, params }));
        setTimeout(() => {
            if (pending.has(id)) {
                pending.delete(id);
                reject(new Error('timeout waiting for ' + method));
            }
        }, timeoutMs);
    });
}

function fail(msg) {
    console.log(JSON.stringify({ ok: false, error: msg }));
    try { ws.close(); } catch(_) {}
    process.exit(1);
}

ws.on('error', (err) => fail('ws error: ' + err.message));

ws.on('message', (raw) => {
    let frame;
    try { frame = JSON.parse(raw.toString()); } catch(_) { return; }

    if (frame.type === 'res') {
        const p = pending.get(frame.id);
        if (p) {
            pending.delete(frame.id);
            if (frame.ok) p.resolve(frame.payload || {});
            else {
                const raw = frame.error || frame.payload || 'request failed';
                const errMsg = (typeof raw === 'string') ? raw
                    : (raw.message || raw.code || JSON.stringify(raw));
                p.reject(new Error(String(errMsg)));
            }
        }
        return;
    }

    if (frame.type === 'event' && frame.event === 'connect.challenge') {
        // Respond to challenge with auth
        send('connect', {
            minProtocol: 3,
            maxProtocol: 3,
            client: {
                id: 'gateway-client',
                version: '0.2.0',
                platform: 'linux',
                mode: 'node'
            },
            role: 'operator',
            scopes: ['operator.read', 'operator.write', 'operator.admin'],
            caps: [],
            commands: [],
            permissions: {},
            auth: { token: TOKEN }
        }).then(async () => {
            try {
                await doSpawn();
            } catch(e) {
                fail(e.message);
            }
        }).catch((e) => {
            const msg = (e instanceof Error) ? e.message : (typeof e === 'object' ? JSON.stringify(e) : String(e));
            fail('auth failed: ' + msg);
        });
    }
});

async function doSpawn() {
    // Step 1: Generate session key (gateway creates session lazily on first chat.send)
    const sessionKey = 'subagent:' + AGENT + ':claw-flow-' + Date.now();

    // Step 2: Patch session with subagent fields (creates the session record)
    try {
        await send('sessions.patch', {
            key: sessionKey,
            label: AGENT + '-' + Date.now(),
            spawnedBy: PARENT,
            spawnDepth: 1,
            subagentRole: 'leaf',
            subagentControlScope: 'none'
        });
    } catch(e) {
        fail('sessions.patch failed: ' + (e.message || e));
        return;
    }

    // Step 3: Send the task message (fire-and-forget — response streams as events)
    // Use a short timeout; the gateway accepts quickly, AI generates async
    try {
        await send('chat.send', {
            sessionKey: sessionKey,
            message: TASK,
            idempotencyKey: genIdempotencyKey(),
            deliver: false
        }, 20000);
    } catch(e) {
        // Timeout is acceptable — chat.send may not reply until AI is done
        // If it's a validation/auth error it would have come back fast
        const errStr = (e.message || String(e));
        if (!errStr.includes('timeout')) {
            fail('chat.send failed: ' + errStr);
            return;
        }
        // Timeout means the message was accepted but AI is still generating
    }

    // Success — the agent is now running
    console.log(JSON.stringify({
        ok: true,
        sessionKey: sessionKey,
        agentId: AGENT,
        parentKey: PARENT,
        channel: CHANNEL
    }));
    ws.close();
    process.exit(0);
}

// Timeout the entire operation after 45s
setTimeout(() => fail('overall timeout'), 45000);
" 2>/dev/null
    return ${PIPESTATUS[0]:-$?}
}

# dispatch_to_agent()
# High-level function: spawn an agent session and send it a task.
# Logs everything to the blackboard.
#
# Usage: dispatch_to_agent <agent_id> <task_text> [parent_session_key]
# Returns: session key on stdout, or empty on failure
dispatch_to_agent() {
    local agent_id="$1"
    local task_text="$2"
    local parent_key="${3:-claw-flow-$(date +%s)}"

    # Resolve agent type to closest available if needed
    local resolved_agent
    resolved_agent=$(resolve_agent "$agent_id")

    local task_id
    task_id=$(gen_task_id)

    # Record dispatch attempt in blackboard
    sqlite3 "$DB" "INSERT INTO tasks
        (id, title, assigned_agent, model_tier, status)
        VALUES ('$task_id',
                '$(echo "$task_text" | head -c 200 | sed "s/'/''/g")',
                '$resolved_agent', -1, 'spawning');" 2>/dev/null

    log_event "$task_id" "$resolved_agent" "agent_spawn_start" "parent=$parent_key"

    local start_ms
    start_ms=$(date +%s%3N)

    # Call the gateway
    local result
    result=$(sessions_spawn "$parent_key" "$resolved_agent" "$task_text")

    local end_ms
    end_ms=$(date +%s%3N)
    local latency=$((end_ms - start_ms))

    local ok session_key error_msg
    ok=$(echo "$result" | jq -r '.ok // false')
    session_key=$(echo "$result" | jq -r '.sessionKey // empty')
    error_msg=$(echo "$result" | jq -r '.error // empty')

    if [[ "$ok" == "true" && -n "$session_key" ]]; then
        # Update task with session info
        sqlite3 "$DB" "UPDATE tasks SET
            status = 'running',
            model_used = 'gateway/${resolved_agent}',
            latency_ms = $latency,
            result = 'session:${session_key}',
            updated_at = datetime('now')
            WHERE id = '$task_id';" 2>/dev/null

        log_event "$task_id" "$resolved_agent" "agent_spawned" \
            "session=$session_key latency=${latency}ms"

        log_routing "$task_text" -1 -1 "gateway/$resolved_agent" 0 0 "$latency" 0

        echo "$session_key"
        return 0
    else
        # Log failure
        sqlite3 "$DB" "UPDATE tasks SET
            status = 'failed',
            error = '$(echo "$error_msg" | sed "s/'/''/g")',
            latency_ms = $latency,
            updated_at = datetime('now')
            WHERE id = '$task_id';" 2>/dev/null

        log_event "$task_id" "$resolved_agent" "agent_spawn_failed" \
            "error=$error_msg latency=${latency}ms"

        echo "" >&2
        echo "ERROR: Failed to spawn ${resolved_agent}: ${error_msg}" >&2
        return 1
    fi
}

# Check gateway connectivity
gateway_status() {
    local token
    token=$(_get_gateway_token)
    if [[ -z "$token" ]]; then
        echo "❌ No gateway auth token in openclaw.json"
        return 1
    fi

    # Quick HTTP health check on the gateway port
    local gw_host
    gw_host=$(echo "$GATEWAY_WS_URL" | sed 's|ws://||' | sed 's|wss://||')
    local http_url="http://${gw_host}"

    if curl -s --max-time 2 "$http_url" >/dev/null 2>&1; then
        echo "✅ Gateway reachable at ${GATEWAY_WS_URL}"
        echo "   Auth token: ${token:0:8}..."
    else
        echo "❌ Gateway unreachable at ${GATEWAY_WS_URL}"
    fi
}

# If called directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "${1:-help}" in
        spawn)
            [[ $# -lt 4 ]] && { echo "Usage: gateway.sh spawn <parent_key> <agent_id> <task>" >&2; exit 1; }
            sessions_spawn "$2" "$3" "$4"
            ;;
        dispatch)
            [[ $# -lt 3 ]] && { echo "Usage: gateway.sh dispatch <agent_id> <task>" >&2; exit 1; }
            dispatch_to_agent "$2" "$3"
            ;;
        status)
            gateway_status
            ;;
        *)
            echo "Usage: gateway.sh {spawn|dispatch|status}"
            echo ""
            echo "  spawn <parent_key> <agent_id> <task>  — Raw session spawn via gateway WS"
            echo "  dispatch <agent_id> <task>             — Spawn + log to blackboard"
            echo "  status                                 — Check gateway connectivity"
            ;;
    esac
fi
