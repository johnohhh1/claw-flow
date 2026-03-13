# 🦞 Claw-Flow

**Model Router + Swarm Orchestrator for OpenClaw**

Route tasks to the cheapest capable AI model. Decompose complex work
across specialized agents. Track everything in a shared blackboard.

```
Telegram/Web ──> OpenClaw Gateway
                     │
                     └── Red (orchestrator)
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

- **Simple extraction** → local Ollama ($0, <2s)
- **Summarization** → budget cloud (cheap, 3-8s)
- **Complex reasoning** → premium API (expensive, best quality)
- **Red team recon** → local ONLY (no cloud telemetry, OPSEC)

## ⚠️ Read Before Deploying

**This tool has full shell access and stores config in plaintext.**

Read [SECURITY.md](SECURITY.md) before deploying. Seriously.
It was built for a single-operator box behind Tailscale.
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
claw-flow route "Summarize the HotSchedules log from yesterday"

# Force a specific tier
claw-flow route "Parse Allen's P6 feedback" --tier 2

# See what tier a task would get
claw-flow classify "What day is it"
# → Tier: 0 — Local (Ollama)
```

### Swarm decomposition
```bash
# Auto-decompose a complex task into subtasks
claw-flow swarm "Build a KPI dashboard with sales and labor charts"
# 🧠 Asking kimi-k2.5:cloud to decompose...
# 📦 Got 3 subtasks:
#   ├── [T0:local] Research KPI methodology → research
#   ├── [T2:premium] Implement API endpoints → backend-eng
#   ├── [T2:premium] Build dashboard UI → frontend-qa
```

### Shared memory
```bash
claw-flow memory set "p6-deadline" "Due Thursday 5pm CT" main "deadlines"
claw-flow memory list
claw-flow memory sync    # Write to OpenClaw's MEMORY.md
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
| 0 | Local Ollama | Free | <2s | Classification, extraction, template fill, recon |
| 1 | Cloud Budget | Low | 3-8s | Summarization, drafting, code review |
| 2 | Premium API | High | 5-15s | Complex reasoning, security analysis, vision |

The classifier uses keyword matching, complexity signals, and
input length to pick the cheapest capable tier. Tasks matching
`always_tier2` keywords (configurable) skip classification.
Tasks matching `always_local` never leave your machine.

## File Structure

```
~/.openclaw/skills/claw-flow/
├── README.md             # This file
├── SKILL.md              # OpenClaw skill definition (loaded into agent context)
├── SECURITY.md           # Security assessment — read this
├── config.json           # Model tiers, routing rules, swarm settings
├── config.json.example   # Template config (no real keys)
├── claw-flow.sh          # Main CLI (12 commands)
├── router.sh             # Source-able wrapper for other skills
├── init-blackboard.sh    # SQLite schema initializer
├── blackboard.db         # Task/routing/memory database (created by init)
├── claw-flow.log         # Routing decision log
└── lib/
    ├── classify.sh       # Task → tier classification heuristics
    ├── dispatch.sh       # Model API dispatcher + blackboard logging
    ├── memory-bridge.sh  # Shared state CRUD + MEMORY.md sync
    └── monitor.sh        # Status, stats, stall detection
```

## Integration with Other Skills

### Daily Brief (included)

A routed version of the daily brief is at:
`~/.openclaw/skills/daily-brief/brief-routed.sh`

It generates a **routing manifest** that tells Red which tier to use
for each brief section:
- Calendar → T0 (structured data, local)
- HotSchedules logs → T1 (extraction, budget cloud)
- Allen Woods emails → T2 (always premium, highest urgency)
- Attachments → T2 (vision models required)

### Custom Skills

Source the router in any OpenClaw skill:

```bash
# In your skill's script:
source ~/.openclaw/skills/claw-flow/router.sh

# Route with auto-classification
result=$(claw_route "your task here" --tier auto)

# Or force a tier
result=$(claw_route "sensitive task" --tier 0 --agent research)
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

Built on Parrot OS with Claude. Tested in production at Chili's #605.
