import {
  mkdir,
  readFile as read_file,
  writeFile as write_file,
} from "node:fs/promises";
import { dirname } from "node:path";
import { argv } from "node:process";

import {
  agent_name,
  merge_report,
  parse_baseline,
  verify_baseline,
} from "./baseline.mjs";

const report_paths = argv.slice(2);
let output_path;
if (report_paths[0] === "--output") {
  output_path = report_paths[1];
  report_paths.splice(0, 2);
}
if (report_paths.length === 0) {
  throw new Error(
    "Usage: node tests/autobahn/verify_report.mjs [--output <merged-index>] <index-path> [<index-path> ...]",
  );
}

const baseline_url = new URL("./baseline.json", import.meta.url);
const baseline = parse_baseline(
  JSON.parse(await read_file(baseline_url, "utf8")),
);
const combined_report = Object.create(null);

for (const path of report_paths) {
  const report = JSON.parse(await read_file(path, "utf8"));
  merge_report(combined_report, report, `Autobahn report ${path}`);
}

if (output_path !== undefined) {
  await mkdir(dirname(output_path), { recursive: true });
  const merged_report = { [agent_name]: combined_report };
  await write_file(output_path, `${JSON.stringify(merged_report, null, 2)}\n`);
}

const classifications = verify_baseline(combined_report, baseline);
const report_case_count = Object.keys(combined_report).length;
console.log(
  `${report_case_count} / ${baseline.totals.total} cases match the baseline`,
);
console.log(`protocol: ${classifications.protocol}`);
console.log(`close: ${classifications.close}`);
