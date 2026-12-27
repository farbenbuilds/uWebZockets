//! Resolve every required column at startup without reading the queue.
pub fn probe(comptime prefix: []const u8) []const u8 {
    return "SELECT NOT EXISTS (" ++
        "SELECT id,kind,payload,state,attempts,max_attempts,run_at,leased_until," ++
        "lease_owner,last_error,created_at,updated_at,idempotency_key,schedule_name,scheduled_at " ++
        "FROM " ++ prefix ++ "uwz_jobs WHERE 1=0) AND NOT EXISTS (" ++
        "SELECT name,next_ms FROM " ++ prefix ++ "uwz_job_schedules WHERE 1=0)";
}
