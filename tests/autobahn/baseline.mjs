export const agent_name = "uWebZockets";
export const autobahn_testsuite_docker =
  "crossbario/autobahn-testsuite:0.8.2@sha256:519915fb568b04c9383f70a1c405ae3ff44ab9e35835b085239c258b6fac3074";

export function merge_report(combined_report, document, label) {
  const report = require_record(document, label);
  if (!Object.hasOwn(report, agent_name)) {
    throw new Error(`${label} does not contain agent ${agent_name}`);
  }

  const agent_report = require_record(
    report[agent_name],
    `${label} for agent ${agent_name}`,
  );
  for (const [case_id, result] of Object.entries(agent_report)) {
    if (Object.hasOwn(combined_report, case_id)) {
      throw new Error(`Autobahn batches repeat case ${case_id}`);
    }

    combined_report[case_id] = result;
  }
}

export function parse_baseline(document) {
  require_record(document, "Autobahn baseline");

  if (document.schema_version !== 1) {
    throw new Error("Autobahn baseline has an unsupported schema version");
  }

  const suite = require_record(document.suite, "Autobahn baseline suite");
  if (suite.image !== autobahn_testsuite_docker) {
    throw new Error("Autobahn baseline does not match the pinned Docker image");
  }

  const totals = read_totals(document.totals);
  const default_outcome = read_outcome(
    document.default_outcome,
    "default outcome",
  );
  const overrides = require_record(
    document.outcome_overrides,
    "Autobahn baseline outcome overrides",
  );
  const case_ranges = document.case_ranges;
  if (!Array.isArray(case_ranges)) {
    throw new Error("Autobahn baseline case_ranges must be an array");
  }

  const cases = new Map();
  for (const [index, value] of case_ranges.entries()) {
    const label = `case_ranges[${index}]`;
    const range = require_record(value, label);
    const prefix = range.prefix;
    if (
      typeof prefix !== "string" ||
      !/^[1-9][0-9]*(?:\.[1-9][0-9]*)*$/.test(prefix)
    ) {
      throw new Error(`Autobahn baseline ${label} has an invalid prefix`);
    }

    const first = read_positive_integer(range.first, `${label}.first`);
    const last = read_positive_integer(range.last, `${label}.last`);
    if (last < first) {
      throw new Error(`Autobahn baseline ${label} is reversed`);
    }

    for (let number = first; number <= last; number += 1) {
      const case_id = `${prefix}.${number}`;
      if (cases.has(case_id)) {
        throw new Error(`Autobahn baseline repeats case ${case_id}`);
      }
      cases.set(case_id, default_outcome);
    }
  }

  for (const [case_id, value] of Object.entries(overrides)) {
    if (!cases.has(case_id)) {
      throw new Error(`Autobahn baseline overrides unknown case ${case_id}`);
    }
    cases.set(case_id, read_outcome(value, `case ${case_id}`));
  }

  if (cases.size !== totals.total) {
    throw new Error(
      `Autobahn baseline declares ${totals.total} cases but expands to ${cases.size}`,
    );
  }

  const expected_results = [...cases.values()];
  verify_classifications(
    "protocol",
    classification_counts(expected_results, "behavior"),
    totals,
  );
  verify_classifications(
    "close",
    classification_counts(expected_results, "behaviorClose"),
    totals,
  );

  return Object.freeze({ cases, totals });
}

function classification_counts(results, field) {
  const counts = Object.create(null);

  for (const outcome of results) {
    if (outcome == null || typeof outcome !== "object") {
      throw new Error("Autobahn report contains a malformed outcome");
    }

    const classification = outcome[field];
    if (typeof classification !== "string") {
      throw new Error(`Autobahn outcome is missing ${field}`);
    }

    counts[classification] = (counts[classification] ?? 0) + 1;
  }

  return counts;
}

export function verify_baseline(report, baseline) {
  const actual_ids = Object.keys(report);
  const expected_ids = [...baseline.cases.keys()];
  const missing = expected_ids.filter((case_id) =>
    !Object.hasOwn(report, case_id)
  );
  const extra = actual_ids.filter((case_id) => !baseline.cases.has(case_id));

  if (missing.length !== 0 || extra.length !== 0) {
    throw new Error(
      `Autobahn case set mismatch: missing ${describe_cases(missing)}; ` +
        `extra ${describe_cases(extra)}`,
    );
  }

  const mismatches = [];
  for (const case_id of expected_ids) {
    const actual = require_record(
      report[case_id],
      `Autobahn outcome for case ${case_id}`,
    );
    const expected = baseline.cases.get(case_id);

    for (const field of ["behavior", "behaviorClose"]) {
      if (actual[field] === expected[field]) continue;
      mismatches.push(
        `${case_id}.${field}: expected ${expected[field]}, got ${
          actual[field]
        }`,
      );
    }
  }

  if (mismatches.length !== 0) {
    throw new Error(
      `Autobahn per-case baseline mismatch: ${describe_mismatches(mismatches)}`,
    );
  }

  const results = Object.values(report);
  const protocol_counts = classification_counts(results, "behavior");
  const close_counts = classification_counts(results, "behaviorClose");
  verify_classifications("protocol", protocol_counts, baseline.totals);
  verify_classifications("close", close_counts, baseline.totals);

  return {
    protocol: describe_counts(protocol_counts),
    close: describe_counts(close_counts),
  };
}

function verify_classifications(label, counts, totals) {
  const ok = counts.OK ?? 0;
  const informational = counts.INFORMATIONAL ?? 0;
  const other = Object.entries(counts)
    .filter(([name]) => name !== "OK" && name !== "INFORMATIONAL")
    .reduce((sum, [, count]) => sum + count, 0);

  if (
    ok === totals.ok &&
    informational === totals.informational &&
    other === 0
  ) return;

  throw new Error(
    `Autobahn ${label} baseline mismatch: ${describe_counts(counts)}`,
  );
}

function read_totals(value) {
  const totals = require_record(value, "Autobahn baseline totals");
  const total = read_positive_integer(totals.total, "totals.total");
  const ok = read_nonnegative_integer(totals.ok, "totals.ok");
  const informational = read_nonnegative_integer(
    totals.informational,
    "totals.informational",
  );

  if (ok + informational !== total) {
    throw new Error("Autobahn baseline totals do not add up");
  }

  return Object.freeze({ total, ok, informational });
}

function read_outcome(value, label) {
  const outcome = require_record(value, `Autobahn baseline ${label}`);
  const behavior = read_classification(outcome.behavior, `${label}.behavior`);
  const behavior_close = read_classification(
    outcome.behaviorClose,
    `${label}.behaviorClose`,
  );

  return Object.freeze({ behavior, behaviorClose: behavior_close });
}

function read_classification(value, label) {
  if (value === "OK" || value === "INFORMATIONAL") return value;
  throw new Error(`Autobahn baseline ${label} has an invalid classification`);
}

function read_positive_integer(value, label) {
  const result = read_nonnegative_integer(value, label);
  if (result !== 0) return result;
  throw new Error(`Autobahn baseline ${label} must be positive`);
}

function read_nonnegative_integer(value, label) {
  if (Number.isSafeInteger(value) && value >= 0) return value;
  throw new Error(`Autobahn baseline ${label} must be a nonnegative integer`);
}

function require_record(value, label) {
  if (value != null && typeof value === "object" && !Array.isArray(value)) {
    return value;
  }
  throw new Error(`${label} must be an object`);
}

function describe_cases(case_ids) {
  if (case_ids.length === 0) return "none";

  const limit = 12;
  const sorted = case_ids.toSorted((left, right) =>
    left.localeCompare(right, "en", { numeric: true })
  );
  const suffix = sorted.length > limit
    ? `, and ${sorted.length - limit} more`
    : "";
  return `${sorted.slice(0, limit).join(", ")}${suffix}`;
}

function describe_mismatches(mismatches) {
  const limit = 12;
  const suffix = mismatches.length > limit
    ? `; and ${mismatches.length - limit} more`
    : "";
  return `${mismatches.slice(0, limit).join("; ")}${suffix}`;
}

function describe_counts(counts) {
  return Object.entries(counts)
    .sort(([left], [right]) => left.localeCompare(right))
    .map(([name, count]) => `${count} ${name}`)
    .join(", ");
}
