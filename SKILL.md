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
   to the cheapest capable model. Simple extraction → local Ollama.
   Complex reasoning → Claude/Codex. Summarization → budget cloud.
   Saves money, keeps quality where it matters.

2. **SWARM COORDINATOR** — Decomposes multi-step tasks into a work plan,
   spawns sub-agents with role assignments, and tracks completion through
   a shared SQLite blackboard. Inspired by Ruflo/claude-flow architecture.

3. **MEMORY BRIDGE** — Maintains a unified memory layer that both OpenClaw's
   native memory and the swarm blackboard can read/write. Prevents agents
   from losing context across routing boundaries.

## Model Tier Configuration

### Tier 0 — Local (Free, Fast, Limited)
- **Provider**: Ollama @ `http://127.0.0.1:11434`
- **Use for**: Classification, extraction, simple Q&A, template fill
- **Latency**: <2s | **Cost**: $0

### Tier 1 — Cloud Budget (Cheap, Good Enough)
- **Provider**: Ollama cloud-proxy or equivalent
- **Use for**: Summarization, drafting, code review, moderate reasoning
- **Latency**: 3-8s | **Cost**: Low

### Tier 2 — Cloud Premium (Expensive, Best Quality)
- **Provider**: OpenAI / Anthropic / your premium API
- **Use for**: Complex reasoning, security analysis, code gen, vision
- **Latency**: 5-15s | **Cost**: High

## Routing Rules

The router classifies each task and picks the cheapest tier that
can handle it. Override with `--tier N`.

### Classification Heuristics

| Signal | Tier | Reason |
|--------|------|--------|
| Short factual Q&A | 0 | Local handles fine |
| Template fill, form completion | 0 | Pattern matching |
| Sender/entity classification | 0-1 | Simple NER + rules |
| Summarize document | 1 | Budget cloud is fine |
| Draft/rewrite text | 1 | Good enough quality |
| Code review, linting | 1 | Budget models handle well |
| Multi-step reasoning, planning | 2 | Needs premium CoT |
| Security analysis, red team | 2 | Needs deep reasoning |
| Code generation | 2 | Needs premium for quality |
| Image/vision tasks | 2 | Vision models required |
| `always_tier2` keyword match | 2 | Configurable override |
| `always_local` keyword match | 0 | Never leaves machine |
| Unknown / ambiguous | 1 | Default, escalate if fails |

### Escalation Logic

If a Tier 0/1 response fails or looks incomplete:
1. Log the failure to the routing log
2. Re-route to next tier up
3. Record escalation for pattern learning

## Swarm Coordinator

### Architecture

```
Orchestrator Agent
 └── claw-flow router
      ├── Task Decomposer (breaks work into steps)
      ├── Topology Engine (hierarchical/ring/mesh/star)
      ├── Agent Dispatcher (assigns to 8 agent types)
      │    ├── backend-eng → Codex/Claude
      │    ├── frontend-qa → Kimi/budget
      │    ├── research → Claude/premium
      │    ├── architect → Codex/Claude
      │    ├── tester → Kimi/budget
      │    ├── reviewer → Codex/Claude
      │    ├── optimizer → Kimi/budget
      │    └── documenter → Kimi/budget
      ├── Consensus Voter (multi-model tier voting)
      ├── Blackboard (SQLite shared state)
      ├── Completion Tracker (monitors, escalates)
      └── Learner (routing history analysis)
```

### Topologies

| Topology | Pattern | Use For |
|----------|---------|---------|
| hierarchical | Red dispatches down (default) | Standard task decomposition |
| ring | A→B→C sequential pipeline | research → draft → review → publish |
| mesh | All agents work same task in parallel | A/B testing, consensus gathering |
| star | Independent workers + hub synthesis | Divide-and-conquer with merge step |

### Task Lifecycle

1. **DECOMPOSE** — Break incoming request into atomic tasks
2. **CLASSIFY** — Route each task to optimal model tier
3. **DISPATCH** — Assign to available agent (or spawn new)
4. **EXECUTE** — Agent runs task, writes result to blackboard
5. **VERIFY** — Check result quality, escalate tier if needed
6. **MERGE** — Combine sub-task results into final output
7. **LOG** — Record routing decision + outcome for learning

## Memory Bridge

Claw-flow syncs between the blackboard and OpenClaw's MEMORY.md:

1. **On task completion** — Key findings → shared_state + MEMORY.md
2. **On session start** — Agent loads relevant blackboard entries
3. **Cross-agent queries** — Any agent can read another's findings

```bash
claw-flow memory set "deploy-status" "staging deployed v2.1" main "infra"
claw-flow memory get "deploy-status"
claw-flow memory list
claw-flow memory sync    # Blackboard → MEMORY.md
claw-flow memory purge   # Remove expired entries
```

## Usage Examples

### Multi-Agent Code Project
1. Decompose into: API design, backend impl, frontend UI, tests
2. Route API design → research agent (Tier 2, needs reasoning)
3. Backend impl → backend-eng agent (Tier 2, code gen)
4. Frontend UI → frontend-qa agent (Tier 1, styling)
5. Tests → backend-eng agent (Tier 1, template-heavy)
6. Blackboard tracks all tasks, merges when complete

### Red Team Assessment
1. Reconnaissance → Tier 0 (local, no API trail, OPSEC)
2. Vulnerability analysis → Tier 2 (deep reasoning)
3. Report generation → Tier 1 (template + findings)

### Content Pipeline
1. Research/gather → Tier 1 (budget cloud summarization)
2. Draft → Tier 1 (budget cloud is fine for first pass)
3. Refine/edit → Tier 2 (premium for polish)
4. Publish → Tier 0 (local template fill)

### Ops Automation
1. Triage incoming messages → Tier 0 (local classification)
2. Extract action items → Tier 1 (budget extraction)
3. Priority items → Tier 2 (always premium for critical parsing)
4. Assemble report → Tier 1 (template fill)

## CLI

```bash
claw-flow route <task> [--tier auto|0|1|2] [--agent name] [--consensus]
claw-flow classify <task>
claw-flow swarm <task> [--topology hierarchical|ring|mesh|star]
claw-flow status
claw-flow stats
claw-flow log [count]
claw-flow stalls
claw-flow learn [--apply|--report]
claw-flow memory {set|get|list|delete|sync|purge}
claw-flow init
claw-flow reset --confirm
claw-flow version
```

## Integration with Other Skills

Source the router in any OpenClaw skill script:

```bash
source ~/.openclaw/skills/claw-flow/router.sh
result=$(claw_route "your task here" --tier auto)
result=$(claw_route "sensitive task" --tier 0 --agent research)
result=$(claw_route "ambiguous task" --tier auto --consensus)
```

### Learning Loop

The `learn` command analyzes routing history to improve classification:
- Identifies escalation patterns and tier mismatches
- Suggests new keywords for `always_tier2` / `always_local`
- Reports classifier accuracy and cost savings
- `--apply` auto-updates `config.json` with suggestions

## Security Notes

- **Tier 0 is air-gapped from cloud** — local Ollama only
- **API keys never cross tier boundaries** — each tier has its own auth
- **Routing log is local only** — never synced to cloud
- **`always_local` tasks never leave your machine** — opt-in to cloud
- **Blackboard is local SQLite** — no network exposure
- **See SECURITY.md** for full risk assessment

## What This Doesn't Do

- No automatic model fine-tuning
- No cross-machine swarm coordination (single host only)
- No billing management — track your own API spend
- Not a replacement for thinking — it routes, you decide
