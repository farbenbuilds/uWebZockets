CREATE TABLE public.uwz_job_schedules (
    name text PRIMARY KEY CHECK (octet_length(name) BETWEEN 1 AND 64),
    next_ms bigint NOT NULL CHECK (next_ms >= 0)
);

CREATE TABLE public.uwz_jobs (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY CHECK (id > 0),
    kind text NOT NULL CHECK (octet_length(kind) BETWEEN 1 AND 64),
    payload bytea NOT NULL CHECK (octet_length(payload) <= 4096),
    state text NOT NULL DEFAULT 'queued'
        CHECK (state IN ('queued', 'leased', 'completed', 'dead', 'canceled')),
    max_attempts smallint NOT NULL CHECK (max_attempts BETWEEN 1 AND 255),
    attempts smallint NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND max_attempts),
    run_at bigint NOT NULL CHECK (run_at >= 0),
    leased_until bigint CHECK (leased_until > 0),
    lease_owner bigint CHECK (lease_owner > 0),
    last_error text CHECK (last_error IN
        ('handler', 'timeout', 'unknown_kind', 'lease_expired', 'shutdown', 'replaced', 'invalid_row')),
    created_at bigint NOT NULL CHECK (created_at >= 0),
    updated_at bigint NOT NULL CHECK (updated_at >= 0),
    idempotency_key text UNIQUE CHECK (octet_length(idempotency_key) BETWEEN 1 AND 128),
    schedule_name text REFERENCES public.uwz_job_schedules(name),
    scheduled_at bigint CHECK (scheduled_at >= 0),
    UNIQUE (schedule_name, scheduled_at),
    CHECK ((schedule_name IS NULL) = (scheduled_at IS NULL)),
    CHECK ((state = 'leased') = (leased_until IS NOT NULL)),
    CHECK ((state = 'leased') = (lease_owner IS NOT NULL)),
    CHECK (state <> 'leased' OR attempts > 0),
    CHECK (state <> 'queued' OR attempts < max_attempts)
);

CREATE INDEX uwz_jobs_claim ON public.uwz_jobs (run_at, id)
    WHERE state = 'queued' AND schedule_name IS NULL;
CREATE INDEX uwz_jobs_expiry ON public.uwz_jobs (leased_until, id) WHERE state = 'leased';
CREATE INDEX uwz_jobs_age ON public.uwz_jobs (created_at) WHERE state = 'queued';
CREATE INDEX uwz_jobs_overlap ON public.uwz_jobs (schedule_name, scheduled_at)
    WHERE schedule_name IS NOT NULL AND state IN ('queued', 'leased');
