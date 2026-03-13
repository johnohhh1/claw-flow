---
name: claw-flow
description: "Intelligent model router and swarm coordinator for OpenClaw. 
Routes tasks to optimal model backends (Ollama local, Claude API, Kimi, Codex) 
based on complexity, cost, and latency. Spawns coordinated sub-agent swarms 
with shared memory blackboard. Use when: (1) A task needs multi-model routing, 
(2) Complex work should be decomposed across agents, (3) Cost-sensitive inference 
with tiered model fallback, (4) Orchestrating parallel agent workflows."
---

# Claw-Flow: Model Router + Swarm Orchestrator

## What This Does

Three capabilities, one skill:

1. **MODEL ROUTER** — Classifies incoming tasks by complexity and routes
   to the cheapest capable model. Simple classification/extraction → local
   Ollama. Complex reasoning/analysis → Claude API. Code generation → Codex.
   Long-context/frontend → Kimi. Saves money, keeps quality where it matters.

2. **SWARM COORDINATOR** — Decomposes multi-step tasks into a work plan,
   spawns sub-agents with role assignments, and tracks completion through
   a shared SQLite blackboard. Inspired by Ruflo/claude-flow architecture.

3. **MEMORY BRIDGE** — Maintains a unified memory layer that both OpenClaw's
   native memory and the swarm blackboard can read/write. Prevents agents
   from losing context across routing boundaries.

## Model Tier Configuration

Models are organized into tiers by capability and cost:

### Tier 0 — Local (Free, Fast, Limited)
- **Provider**: Ollama @ `http://127.0.0.1:11434`
- **Models**: Whatever's pulled locally (llama3, qwen2, mistral, etc.)
- **Use for**: Classification, extraction, simple Q&A, template fill
- **Latency**: <2s typical
- **Cost**: $0 (your electricity)

### Tier 1 — Cloud Budget (Cheap, Good Enough)
- **Provider**: Ollama cloud-proxy models
- **Models**: `kimi-k2.5:cloud`, `glm-5:cloud`, `qwen3.5:397b-cloud`
- **Use for**: Summarization, moderate reasoning, drafting, code review
- **Latency**: 3-8s typical
- **Cost**: Low (per-token cloud pricing)

### Tier 2 — Cloud Premium (Expensive, Best Quality)
- **Provider**: OpenAI Codex / Claude API
- **Models**: `gpt-5.3-codex`, `gpt-5.4-codex`, `claude-opus-4-6`
- **Use for**: Complex multi-step reasoning, security analysis, 
  parsing Allen's emails, anything where being wrong costs you
- **Latency**: 5-15s typical
- **Cost**: High (premium API pricing)

## Routing Rules

The router classifies each incoming task and picks the cheapest tier 
that can handle it. Override with explicit tier request.

### Classification Heuristics

| Signal | Tier | Reason |
|--------|------|--------|
| Short factual Q&A, <50 tokens expected | 0 | Local handles fine |
| Template fill, form completion | 0 | Pattern matching, no reasoning |
| Email triage, sender classification | 0-1 | Simple NER + rules |
| Summarize document <4k tokens | 1 | Budget cloud is fine |
| Draft message, rewrite text | 1 | Good enough quality |
| Code review, linting suggestions | 1 | Kimi/Qwen handle well |
| Multi-step reasoning, planning | 2 | Needs premium chain-of-thought |
| Allen Woods email parsing | 2 | **Always Tier 2** — too important |
| Security analysis, red team work | 2 | Needs deep reasoning |
| Anything user flags as "important" | 2 | Respect explicit override |
| Image analysis, attachment reading | 2 | Vision models (Kimi/Claude) |
| Unknown / ambiguous | 1 | Default to budget, escalate if fails |

### Escalation Logic

If a Tier 0/1 response looks wrong or incomplete:
1. Log the failure to `.learnings/ERRORS.md`
2. Re-route to next tier up
3. Compare outputs — if Tier N+1 is substantially better, 
   update the routing rule for that task class

## Swarm Coordinator

### Architecture

Inspired by Ruflo v3.5's blackboard pattern. The coordinator 
decomposes work, assigns to agents, and tracks via shared state.

```
Red (Orchestrator)
 └── claw-flow router
      ├── Task Decomposer (breaks work into steps)
      ├── Agent Dispatcher (assigns steps to subagents)
      │    ├── backend-eng → Codex/Claude
      │    ├── frontend-qa → Kimi/Codex
      │    └── research → Claude/Kimi
      ├── Blackboard (SQLite shared state)
      └── Completion Tracker (monitors, escalates stalls)
```

### Blackboard Schema

The blackboard is a SQLite database at:
`~/.openclaw/skills/claw-flow/blackboard.db`

```sql
CREATE TABLE IF NOT EXISTS tasks (
    id TEXT PRIMARY KEY,
    parent_id TEXT,
    title TEXT NOT NULL,
    description TEXT,
    assigned_agent TEXT,
    model_tier INTEGER DEFAULT 1,
    status TEXT DEFAULT 'pending',
    created_at TEXT DEFAULT (datetime('now')),
    updated_at TEXT DEFAULT (datetime('now')),
    result TEXT,
    error TEXT
);

CREATE TABLE IF NOT EXISTS shared_state (
    key TEXT PRIMARY KEY,
    value TEXT,
    agent_id TEXT,
    updated_at TEXT DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id TEXT,
    agent_id TEXT,
    event_type TEXT,
    payload TEXT,
    created_at TEXT DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS routing_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task_summary TEXT,
    classified_tier INTEGER,
    actual_tier INTEGER,
    model_used TEXT,
    tokens_in INTEGER,
    tokens_out INTEGER,
    latency_ms INTEGER,
    quality_score REAL,
    created_at TEXT DEFAULT (datetime('now'))
);
```

### Task Lifecycle

1. **DECOMPOSE** — Break incoming request into atomic tasks
2. **CLASSIFY** — Route each task to optimal model tier
3. **DISPATCH** — Assign to available agent (or spawn new)
4. **EXECUTE** — Agent runs task, writes result to blackboard
5. **VERIFY** — Check result quality, escalate tier if needed
6. **MERGE** — Combine sub-task results into final output
7. **LOG** — Record routing decision + outcome for learning

### Spawning Sub-agents

Use OpenClaw's native sub-agent system:

```bash
# List available agents
openclaw agents list

# Send task to specific agent
openclaw sessions send --to backend-eng "Implement the API endpoint for /api/v1/tasks"

# Spawn a new session for parallel work
openclaw sessions spawn --agent research "Analyze the security implications of multi-model routing"
```

### Monitoring

```bash
# Check blackboard status
sqlite3 ~/.openclaw/skills/claw-flow/blackboard.db \
  "SELECT id, title, assigned_agent, status FROM tasks ORDER BY created_at DESC LIMIT 10;"

# Check routing efficiency
sqlite3 ~/.openclaw/skills/claw-flow/blackboard.db \
  "SELECT model_used, COUNT(*), AVG(latency_ms), AVG(quality_score) FROM routing_log GROUP BY model_used;"
```

## Memory Bridge

### Problem
OpenClaw has its own memory system (`memory/main.sqlite` + workspace MEMORY.md).
The swarm blackboard is separate. Agents lose context crossing boundaries.

### Solution
Claw-flow maintains a sync layer:

1. **On task completion** — Key findings written to both blackboard 
   `shared_state` AND OpenClaw's `MEMORY.md`
2. **On session start** — Agent loads relevant blackboard entries 
   into its context alongside workspace memory
3. **Cross-agent queries** — Any agent can query the blackboard 
   for another agent's findings without loading their full session

### Memory Commands

```bash
# Write to shared state (accessible by all agents)
claw-flow memory set "allen-deadline-p6" "P6 schedule due Thursday 5pm CT"

# Read from shared state
claw-flow memory get "allen-deadline-p6"

# List all shared state keys
claw-flow memory list

# Sync blackboard highlights to MEMORY.md
claw-flow memory sync
```

## Usage Examples

### Daily Brief with Tiered Routing
When Red runs the daily-brief skill:
1. **Email fetch** → Tier 0 (local, just API calls)
2. **Sender classification** → Tier 0 (pattern match @brinker.com, @hotschedules.com)
3. **Allen Woods emails** → Tier 2 (always premium, parse for deadlines + action items)
4. **HotSchedules log summary** → Tier 1 (budget cloud, straightforward extraction)
5. **Attachment reading** → Tier 2 (vision model required)
6. **Brief assembly** → Tier 1 (template fill with extracted data)

### Multi-Agent Code Project
User asks Red to build a feature:
1. Red decomposes into: API design, backend impl, frontend UI, tests
2. Claw-flow routes API design → research agent (Tier 2, needs reasoning)
3. Backend impl → backend-eng agent (Tier 2, Codex for code gen)
4. Frontend UI → frontend-qa agent (Tier 1, Kimi for styling)
5. Tests → backend-eng agent (Tier 1, template-heavy)
6. Blackboard tracks all 4 tasks, merges when complete

### Red Team Assessment
1. Reconnaissance tasks → Tier 0 (local, no API trail)
2. Vulnerability analysis → Tier 2 (deep reasoning required)
3. Report generation → Tier 1 (template + findings)
4. **OPSEC note**: Sensitive recon stays on Tier 0/local ONLY

## Configuration

### Config File: `~/.openclaw/skills/claw-flow/config.json`

```json
{
  "router": {
    "default_tier": 1,
    "always_tier2": ["allen_woods", "security", "red_team"],
    "always_local": ["recon", "classification", "template_fill"],
    "escalation_enabled": true,
    "max_escalations": 2
  },
  "models": {
    "tier0": {
      "provider": "ollama",
      "base_url": "http://127.0.0.1:11434",
      "models": ["llama3.3:8b", "qwen2.5:7b", "mistral:7b"],
      "timeout_ms": 30000
    },
    "tier1": {
      "provider": "ollama-cloud",
      "models": ["kimi-k2.5:cloud", "glm-5:cloud", "qwen3.5:397b-cloud"],
      "timeout_ms": 60000
    },
    "tier2": {
      "provider": "openai-codex",
      "models": ["gpt-5.3-codex", "gpt-5.4-codex"],
      "timeout_ms": 120000,
      "fallback_provider": "anthropic",
      "fallback_models": ["claude-opus-4-6"]
    }
  },
  "blackboard": {
    "db_path": "~/.openclaw/skills/claw-flow/blackboard.db",
    "sync_to_memory": true,
    "retention_days": 30
  },
  "swarm": {
    "max_concurrent_agents": 4,
    "task_timeout_ms": 300000,
    "auto_escalate_on_timeout": true
  }
}
```

## CLI Interface

The skill exposes bash commands via OpenClaw's exec system:

```bash
# Route a task explicitly
claw-flow route "Summarize this email" --tier auto

# Force a specific tier
claw-flow route "Parse Allen's P6 feedback" --tier 2

# Decompose and dispatch a complex task
claw-flow swarm "Build a KPI dashboard with sales and labor charts"

# Check swarm status
claw-flow status

# View routing statistics
claw-flow stats

# Show routing log
claw-flow log --last 20

# Flush blackboard (reset)
claw-flow reset --confirm
```

## Integration with Existing Skills

### daily-brief + claw-flow
The daily-brief skill can call claw-flow for tiered routing:

```bash
# In brief.sh, wrap model calls through the router
source ~/.openclaw/skills/claw-flow/router.sh

# Instead of direct model call:
#   openclaw ask "summarize this email"
# Use:
#   claw_route "summarize this email" --context "hotschedules_log"

# Allen's emails always get premium treatment:
#   claw_route "parse deadlines from Allen" --tier 2
```

### self-improving-agent + claw-flow
Routing decisions feed the learning loop:
- Every tier escalation logs to `.learnings/ERRORS.md`
- Quality score drops trigger routing rule updates
- New task patterns get classified and added to heuristics

### hexstrike-ai + claw-flow
Red team tasks get special routing:
- Recon → Tier 0 ONLY (local, no cloud telemetry)
- Analysis → Tier 2 (needs deep reasoning)
- Exploit drafts → Tier 0 local + manual review gate

## Installation

```bash
# Already installed if you're reading this.
# Enable in openclaw.json:
openclaw skills enable claw-flow

# Initialize the blackboard database:
bash ~/.openclaw/skills/claw-flow/init-blackboard.sh

# Verify:
claw-flow status
```

## File Structure
```
~/.openclaw/skills/claw-flow/
├── SKILL.md              # This file
├── config.json           # Tier config, model mappings, thresholds
├── router.sh             # Bash router — classifies and dispatches
├── init-blackboard.sh    # Creates SQLite schema
├── blackboard.db         # SQLite shared state (created by init)
├── claw-flow.sh          # Main CLI entry point
└── lib/
    ├── classify.sh       # Task classification heuristics
    ├── dispatch.sh       # Agent/model dispatcher
    ├── memory-bridge.sh  # Sync between blackboard and MEMORY.md
    └── monitor.sh        # Swarm status and health checks
```

## Security Notes

- **Tier 0 is air-gapped from cloud** — local Ollama only, no API calls
- **API keys never cross tier boundaries** — each tier uses its own auth
- **Routing log is local only** — never synced to cloud or shared
- **Red team tasks default to Tier 0** — opt-in to cloud, not opt-out
- **Blackboard is local SQLite** — no network exposure

## What This Doesn't Do

- No automatic model fine-tuning (yet)
- No cross-machine swarm coordination (single host only)
- No billing management — track your own API spend
- No guaranteed SLA on model availability
- Not a replacement for thinking — it routes, you decide
