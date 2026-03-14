# 🦞 Claw-Flow

**Model Router + Swarm Orchestrator for OpenClaw**

Route tasks to the cheapest capable AI model. Decompose complex work
across specialized agents. Track everything in a shared blackboard.

```
Any Channel ──> OpenClaw Gateway
                     │
                     └── Your Agent (orchestrator)
                           │
                           └── Claw-Flow Router
                                 ├── Tier 0: Local Ollama (free, fast)
                                 ├── Tier 1: Cloud Budget (kimi, glm, qwen)
                                 └── Tier 2: Premium (Codex, Claude)
```

## Why

Running everything through a premium model is expensive and slow.
Most tasks don't need it. Claw-Flow classifies each task and routes
to the cheapest tier that can handle it:

- **Simple extraction / Q&A** → local Ollama ($0, <2s)
- **Summarization / drafting** → budget cloud (cheap, 3-8s)
- **Complex reasoning / code gen** → premium API (expensive, best quality)
- **Sensitive / OPSEC work** → local ONLY (no cloud telemetry)

## ⚠️ Read Before Deploying

**This tool has full shell access and stores config in plaintext.**

Read [SECURITY.md](SECURITY.md) before deploying. Seriously.
It was built for single-operator use behind Tailscale.
If you're on a shared machine or public server, harden first.

## Quick Start

```bash
# 1. Clone into your OpenClaw skills directory
git clone https://github.com/johnohhh1/claw-flow.git \
    ~/.openclaw/skills/claw-flow

# 2. Initialize the blackboard database
bash ~/.openclaw/skills/claw-flow/init-blackboard.sh

# 3. Copy config template and add your models
cp ~/.openclaw/skills/claw-flow/config.json.example \
   ~/.openclaw/skills/claw-flow/config.json
# Edit config.json with your Ollama URL, model names, etc.

# 4. Add to PATH (or symlink)
ln -sf ~/.openclaw/skills/claw-flow/claw-flow.sh \
       ~/.local/bin/claw-flow

# 5. Enable in OpenClaw
# Add to skills.entries in ~/.openclaw/openclaw.json:
#   "claw-flow": { "enabled": true }

# 6. Verify
claw-flow status
```

## Usage

### Route a task
```bash
# Auto-classify and dispatch
claw-flow route "Summarize the meeting notes from yesterday"

# Force a specific tier
claw-flow route "Analyze the authentication bypass in the login flow" --tier 2

# See what tier a task would get without dispatching
claw-flow classify "What day is it"
# → Tier: 0 — Local (Ollama)

claw-flow classify "Write a Python FastAPI endpoint for user auth"
# → Tier: 2 — Premium (Codex/Claude)
```

### Swarm decomposition
```bash
# Auto-decompose a complex task across your agents
claw-flow swarm "Build a dashboard with user analytics and real-time charts"
# 🧠 Asking model to decompose...
# 📦 Got 4 subtasks:
#   ├── [T2:premium] Design system architecture → architect
#   ├── [T2:premium] Implement API endpoints → backend-eng
#   ├── [T1:cloud] Build dashboard UI → frontend-qa
#   ├── [T1:cloud] Write API documentation → documenter

# Sequential pipeline — each step feeds the next
claw-flow swarm "Research OAuth2 then implement it then write tests" --topology ring

# Parallel A/B — all agents tackle the same task, results compared
claw-flow swarm "Design the best landing page" --topology mesh

# Hub-spoke — independent workers, one coordinator merges results
claw-flow swarm "Build a REST API with frontend and docs" --topology star
```

### Shared memory
```bash
# Store state that any agent can read
claw-flow memory set "deploy-target" "staging-east-1" main "infra"
claw-flow memory list
claw-flow memory sync    # Write to OpenClaw's MEMORY.md
```

### Consensus routing
```bash
# Multi-model voting on tier classification (heuristic + 2 models vote)
claw-flow route "ambiguous task" --tier auto --consensus
# 🗳️  Vote: heuristic=1, kimi-k2.5:cloud=1, glm-5:cloud=1 → Tier 1
```

### Learning from history
```bash
claw-flow learn            # Analyze routing patterns, suggest keyword improvements
claw-flow learn --apply    # Auto-add suggested keywords to config.json
claw-flow learn --report   # Generate routing-report.md with full stats
```

### Monitoring
```bash
claw-flow status          # Active tasks, routing stats, backend health
claw-flow stats           # Detailed routing analytics
claw-flow log 20          # Recent routing decisions
claw-flow stalls          # Detect stuck tasks (auto-escalates)
```

### Admin
```bash
claw-flow init            # (Re)initialize blackboard
claw-flow reset --confirm # Wipe all data
claw-flow version
```

## Tier System

| Tier | Provider | Cost | Latency | Use For |
|------|----------|------|---------|---------|
| 0 | Local Ollama | Free | <2s | Classification, extraction, template fill, OPSEC tasks |
| 1 | Cloud Budget | Low | 3-8s | Summarization, drafting, code review |
| 2 | Premium API | High | 5-15s | Complex reasoning, security analysis, code gen, vision |

The classifier uses keyword matching, complexity signals, and
input length to pick the cheapest capable tier. Configure
`always_tier2` and `always_local` keyword lists in `config.json`
to match your workflow. Tasks matching `always_local` never
leave your machine.

## Use Cases

Claw-Flow is a general-purpose routing layer. Some examples:

- **Dev workflows** — Route code gen to premium, linting to local, PR summaries to budget
- **Red team / security** — Keep recon on local (OPSEC), analysis on premium
- **Ops automation** — Triage emails locally, escalate complex parsing to cloud
- **Research** — Decompose a literature review across agents, each hitting the right model
- **Content pipelines** — Draft with budget, refine with premium, publish locally
- **IoT / edge** — Route from low-power devices through tiered inference

## Configuration

All routing behavior is controlled by `config.json`. Key sections:

- **`router.always_tier2`** — Keywords that always route to premium
  (e.g., `"security"`, `"compliance"`, `"vulnerability"`)
- **`router.always_local`** — Keywords that never leave your machine
  (e.g., `"recon"`, `"enumerate"`, `"fingerprint"`)
- **`models.tier0/1/2`** — Provider, URL, model list, timeouts per tier
- **`router.consensus_enabled`** — Enable multi-model voting globally
- **`router.consensus_models`** — Models used for consensus voting
- **`swarm.agents`** — Default tier and preferred models per agent (8 types)
- **`swarm.auto_escalate_on_timeout`** — Auto-bump tier on stalls

See `config.json.example` for the full template.

## Integration with Other Skills

Source the router in any OpenClaw skill:

```bash
source ~/.openclaw/skills/claw-flow/router.sh

# Route with auto-classification
result=$(claw_route "your task here" --tier auto)

# Force a tier
result=$(claw_route "sensitive recon task" --tier 0 --agent research)

# Pipe through stdin
echo "summarize this doc" | claw_route_stdin --tier 1
```

## File Structure

```
~/.openclaw/skills/claw-flow/
├── README.md             # This file
├── SKILL.md              # OpenClaw skill definition (loaded into agent context)
├── SECURITY.md           # Security assessment — read this
├── config.json           # Model tiers, routing rules, swarm settings
├── config.json.example   # Template config (no real keys)
├── claw-flow.sh          # Main CLI (15 commands)
├── router.sh             # Source-able wrapper for other skills
├── init-blackboard.sh    # SQLite schema + migrations
├── blackboard.db         # Task/routing/memory database (created by init)
├── claw-flow.log         # Routing decision log
└── lib/
    ├── classify.sh       # Task → tier classification heuristics
    ├── consensus.sh      # Multi-model voting for ambiguous routing
    ├── dispatch.sh       # Model API dispatcher + agent fallback mapping
    ├── learner.sh        # Routing history analysis + keyword suggestions
    ├── memory-bridge.sh  # Shared state CRUD + MEMORY.md sync
    ├── monitor.sh        # Status, stats, stall detection + agent icons
    └── topologies.sh     # Swarm topologies (ring, mesh, star)
```

## Dependencies

- **bash** 4.0+
- **sqlite3** (CLI)
- **jq** (JSON processing)
- **curl** (API calls)
- **python3** (JSON extraction in swarm decomposer)
- **OpenClaw** (agent runtime — [openclaw.ai](https://openclaw.ai))
- **Ollama** (local/cloud model serving — [ollama.com](https://ollama.com))

## Inspired By

- [Ruflo](https://github.com/ruvnet/ruflo) (formerly claude-flow) — 
  swarm orchestration, blackboard pattern, shared memory architecture
- [agentic-flow](https://github.com/ruvnet/agentic-flow) — 
  model-switching abstraction for Claude Code

## License

MIT

## Author

JohnO ([@johnohhh1](https://github.com/johnohhh1))
