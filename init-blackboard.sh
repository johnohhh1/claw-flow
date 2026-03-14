#!/usr/bin/env bash
# init-blackboard.sh — Initialize claw-flow SQLite blackboard
# Run once after install, safe to re-run (uses IF NOT EXISTS)

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "$0")" && pwd)"
DB_PATH="${SKILL_DIR}/blackboard.db"

echo "🦞 Claw-Flow: Initializing blackboard at ${DB_PATH}"

sqlite3 "${DB_PATH}" <<'SQL'
-- Task tracking
CREATE TABLE IF NOT EXISTS tasks (
    id TEXT PRIMARY KEY,
    parent_id TEXT,
    title TEXT NOT NULL,
    description TEXT,
    assigned_agent TEXT,
    model_tier INTEGER DEFAULT 1,
    model_used TEXT,
    status TEXT DEFAULT 'pending',
    priority TEXT DEFAULT 'medium',
    created_at TEXT DEFAULT (datetime('now')),
    updated_at TEXT DEFAULT (datetime('now')),
    completed_at TEXT,
    result TEXT,
    error TEXT,
    tokens_in INTEGER DEFAULT 0,
    tokens_out INTEGER DEFAULT 0,
    latency_ms INTEGER DEFAULT 0
);

-- Shared state blackboard (key-value, any agent can read/write)
CREATE TABLE IF NOT EXISTS shared_state (
    key TEXT PRIMARY KEY,
    value TEXT,
    agent_id TEXT,
    category TEXT DEFAULT 'general',
    updated_at TEXT DEFAULT (datetime('now'))
);

-- Event log (append-only audit trail)
CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id TEXT,
    agent_id TEXT,
    event_type TEXT NOT NULL,
    payload TEXT,
    created_at TEXT DEFAULT (datetime('now'))
);

-- Routing decisions log (for learning loop)
CREATE TABLE IF NOT EXISTS routing_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task_summary TEXT,
    classified_tier INTEGER,
    actual_tier INTEGER,
    model_used TEXT,
    escalated INTEGER DEFAULT 0,
    escalation_reason TEXT,
    tokens_in INTEGER DEFAULT 0,
    tokens_out INTEGER DEFAULT 0,
    latency_ms INTEGER DEFAULT 0,
    quality_score REAL,
    created_at TEXT DEFAULT (datetime('now'))
);

-- Indexes for common queries
CREATE INDEX IF NOT EXISTS idx_tasks_status ON tasks(status);
CREATE INDEX IF NOT EXISTS idx_tasks_agent ON tasks(assigned_agent);
CREATE INDEX IF NOT EXISTS idx_events_task ON events(task_id);
CREATE INDEX IF NOT EXISTS idx_events_type ON events(event_type);
CREATE INDEX IF NOT EXISTS idx_routing_model ON routing_log(model_used);
CREATE INDEX IF NOT EXISTS idx_routing_tier ON routing_log(classified_tier);
CREATE INDEX IF NOT EXISTS idx_shared_category ON shared_state(category);

-- Views for quick status checks
CREATE VIEW IF NOT EXISTS v_active_tasks AS
    SELECT id, title, assigned_agent, model_tier, status,
           created_at, updated_at
    FROM tasks
    WHERE status IN ('pending', 'running', 'escalating')
    ORDER BY created_at DESC;

CREATE VIEW IF NOT EXISTS v_routing_stats AS
    SELECT model_used,
           COUNT(*) as total_calls,
           AVG(latency_ms) as avg_latency,
           AVG(quality_score) as avg_quality,
           SUM(tokens_in + tokens_out) as total_tokens,
           SUM(escalated) as escalation_count
    FROM routing_log
    GROUP BY model_used;

SQL

# ─── MIGRATIONS (safe to re-run) ───
# v0.2: Add depends_on and topology columns to tasks
if ! sqlite3 "${DB_PATH}" "PRAGMA table_info(tasks);" | grep -q 'depends_on'; then
    sqlite3 "${DB_PATH}" "ALTER TABLE tasks ADD COLUMN depends_on TEXT;"
    echo "  ↳ Added depends_on column to tasks"
fi
if ! sqlite3 "${DB_PATH}" "PRAGMA table_info(tasks);" | grep -q 'topology'; then
    sqlite3 "${DB_PATH}" "ALTER TABLE tasks ADD COLUMN topology TEXT DEFAULT 'hierarchical';"
    echo "  ↳ Added topology column to tasks"
fi

echo "✅ Blackboard initialized: ${DB_PATH}"
echo ""
echo "Tables created:"
sqlite3 "${DB_PATH}" ".tables"
echo ""
echo "Quick check:"
sqlite3 "${DB_PATH}" "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;"
echo ""
echo "🦞 Ready to route. Run: claw-flow status"
