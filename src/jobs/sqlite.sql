CREATE TABLE uwz_job_schedules (
    name TEXT PRIMARY KEY CHECK (length(CAST(name AS BLOB)) BETWEEN 1 AND 64
                                 AND instr(CAST(name AS BLOB), X'00') = 0),
    next_ms INTEGER NOT NULL CHECK (next_ms >= 0),
    head_id INTEGER,
    due_ms INTEGER
) STRICT;
CREATE INDEX uwz_schedules_due ON uwz_job_schedules(due_ms, head_id) WHERE due_ms IS NOT NULL;

CREATE TABLE uwz_jobs (
    id INTEGER PRIMARY KEY AUTOINCREMENT CHECK (id > 0),
    kind TEXT NOT NULL CHECK (length(CAST(kind AS BLOB)) BETWEEN 1 AND 64
                              AND instr(CAST(kind AS BLOB), X'00') = 0),
    payload BLOB NOT NULL CHECK (length(payload) <= 4096),
    state TEXT NOT NULL DEFAULT 'queued'
        CHECK (state IN ('queued','leased','completed','dead','canceled')),
    attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND max_attempts),
    max_attempts INTEGER NOT NULL CHECK (max_attempts BETWEEN 1 AND 255),
    run_at INTEGER NOT NULL CHECK (run_at >= 0),
    leased_until INTEGER CHECK (leased_until > 0),
    lease_owner INTEGER CHECK (lease_owner > 0),
    last_error TEXT CHECK (last_error IN
        ('handler','timeout','unknown_kind','lease_expired','shutdown','replaced','invalid_row')),
    created_at INTEGER NOT NULL CHECK (created_at >= 0),
    updated_at INTEGER NOT NULL CHECK (updated_at >= 0),
    idempotency_key TEXT UNIQUE CHECK (length(CAST(idempotency_key AS BLOB)) BETWEEN 1 AND 128
                                       AND instr(CAST(idempotency_key AS BLOB), X'00') = 0),
    schedule_name TEXT REFERENCES uwz_job_schedules(name),
    scheduled_at INTEGER CHECK (scheduled_at >= 0),
    UNIQUE (schedule_name, scheduled_at),
    CHECK ((schedule_name IS NULL) = (scheduled_at IS NULL)),
    CHECK ((state = 'leased') = (leased_until IS NOT NULL)),
    CHECK ((state = 'leased') = (lease_owner IS NOT NULL)),
    CHECK (state <> 'leased' OR attempts > 0),
    CHECK (state <> 'queued' OR attempts < max_attempts)
) STRICT;

CREATE INDEX uwz_jobs_claim ON uwz_jobs(run_at, id)
    WHERE state = 'queued' AND schedule_name IS NULL;
CREATE INDEX uwz_jobs_expiry ON uwz_jobs(leased_until, id) WHERE state = 'leased';
CREATE INDEX uwz_jobs_active_ticks ON uwz_jobs(schedule_name, scheduled_at)
    WHERE state IN ('queued','leased');
CREATE INDEX uwz_jobs_age ON uwz_jobs(created_at) WHERE state = 'queued';

-- Leases and schedule heads refer to this identity, including its rowid aliases.
CREATE TRIGGER uwz_job_identity BEFORE UPDATE ON uwz_jobs WHEN NEW.id <> OLD.id
BEGIN
    SELECT RAISE(ABORT, 'immutable job id');
END;

-- A leased head hides all later occurrences. Refresh only the affected
-- schedule, so a claim never scans historical cursors or blocked jobs.
CREATE VIEW uwz_active_ticks AS
    SELECT schedule_name, scheduled_at, id, CASE WHEN state='queued' THEN run_at END AS due_ms
    FROM uwz_jobs INDEXED BY uwz_jobs_active_ticks WHERE state IN ('queued','leased');
CREATE TRIGGER uwz_tick_added AFTER INSERT ON uwz_jobs WHEN NEW.schedule_name IS NOT NULL
BEGIN
    UPDATE uwz_job_schedules SET (head_id, due_ms) = (
        SELECT id, due_ms FROM uwz_active_ticks WHERE schedule_name=NEW.schedule_name
        ORDER BY scheduled_at LIMIT 1
    ) WHERE name=NEW.schedule_name;
END;
CREATE TRIGGER uwz_tick_removed AFTER DELETE ON uwz_jobs WHEN OLD.schedule_name IS NOT NULL
BEGIN
    UPDATE uwz_job_schedules SET (head_id, due_ms) = (
        SELECT id, due_ms FROM uwz_active_ticks WHERE schedule_name=OLD.schedule_name
        ORDER BY scheduled_at LIMIT 1
    ) WHERE name=OLD.schedule_name;
END;
CREATE TRIGGER uwz_tick_moved AFTER UPDATE OF state, run_at, schedule_name, scheduled_at ON uwz_jobs
WHEN OLD.schedule_name IS NOT NULL OR NEW.schedule_name IS NOT NULL
BEGIN
    UPDATE uwz_job_schedules SET (head_id, due_ms) = (
        SELECT id, due_ms FROM uwz_active_ticks WHERE schedule_name=uwz_job_schedules.name
        ORDER BY scheduled_at LIMIT 1
    ) WHERE name IN (OLD.schedule_name, NEW.schedule_name);
END;

-- SQLite already serializes writes. Keep the count in that transaction so
-- a metrics poll cannot exhaust the VM budget scanning a large queue.
CREATE TABLE uwz_job_depth (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    depth INTEGER NOT NULL CHECK (depth >= 0)
) STRICT;
INSERT INTO uwz_job_depth VALUES (1, 0);
CREATE TRIGGER uwz_job_added AFTER INSERT ON uwz_jobs WHEN NEW.state = 'queued'
BEGIN
    UPDATE uwz_job_depth SET depth = depth + 1;
END;
CREATE TRIGGER uwz_job_removed AFTER DELETE ON uwz_jobs WHEN OLD.state = 'queued'
BEGIN
    UPDATE uwz_job_depth SET depth = depth - 1;
END;
CREATE TRIGGER uwz_job_moved AFTER UPDATE OF state ON uwz_jobs
WHEN (OLD.state = 'queued') <> (NEW.state = 'queued')
BEGIN
    UPDATE uwz_job_depth SET depth = depth + CASE WHEN NEW.state = 'queued' THEN 1 ELSE -1 END;
END;
