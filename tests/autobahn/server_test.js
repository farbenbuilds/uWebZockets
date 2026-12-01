// Adapted from denoland/fastwebsockets autobahn/server-test.js.

import {
  agent_name,
  autobahn_testsuite_docker,
  merge_report,
  parse_baseline,
  verify_baseline,
} from "./baseline.mjs";

const test_directory = decodeURIComponent(
  new URL(".", import.meta.url).pathname,
);
const repository_directory = decodeURIComponent(
  new URL("../..", import.meta.url).pathname,
);
const reports_directory = decodeURIComponent(
  new URL("./reports", import.meta.url).pathname,
);
const baseline_path = `${test_directory}/baseline.json`;
const source_config_path = `${test_directory}/fuzzingclient.json`;
const report_path = `${reports_directory}/servers/index.json`;
const server_binary = `${repository_directory}/zig-out/bin/autobahn_server`;
const case_batches = [
  ["1.*", "2.*", "3.*", "4.*", "5.*", "6.*", "7.*", "9.*", "10.*", "11.*"],
  ["12.1.*"],
  ["12.2.*"],
  ["12.3.*"],
  ["12.4.*"],
  ["12.5.*"],
  ["13.1.*"],
  ["13.2.*"],
  ["13.3.*"],
  ["13.4.*"],
  ["13.5.*"],
  ["13.6.*"],
  ["13.7.*"],
];

const expected_baseline = parse_baseline(
  JSON.parse(await Deno.readTextFile(baseline_path)),
);

await reset_reports();
const reports_owner = await Deno.stat(reports_directory);
const docker_user = container_user(reports_owner);

const agent_report = await run_testsuite();

const classifications = verify_baseline(agent_report, expected_baseline);
const results = Object.values(agent_report);

console.log(JSON.stringify(results, null, 2));
console.log(
  `%c${results.length} / ${expected_baseline.totals.total} cases match the baseline`,
  "color: green",
);
console.log(`protocol: ${classifications.protocol}`);
console.log(`close: ${classifications.close}`);

async function reset_reports() {
  await reset_directory(reports_directory);
}

async function reset_directory(path) {
  try {
    await Deno.remove(path, { recursive: true });
  } catch (error) {
    if (!(error instanceof Deno.errors.NotFound)) throw error;
  }
  await Deno.mkdir(path, { recursive: true });
}

async function run_testsuite() {
  const source_config = JSON.parse(
    await Deno.readTextFile(source_config_path),
  );
  const combined_report = Object.create(null);

  for (const [index, cases] of case_batches.entries()) {
    const batch_name = `batch-${index + 1}`;
    const batch_directory = `${reports_directory}/${batch_name}`;
    const config_path = `${reports_directory}/${batch_name}.json`;
    const batch_config = { ...source_config, cases };
    await Deno.writeTextFile(
      config_path,
      `${JSON.stringify(batch_config, null, 2)}\n`,
    );
    await reset_directory(batch_directory);

    const config_mount = `${config_path}:/fuzzingclient.json:ro`;
    const reports_mount = `${batch_directory}:/reports`;
    await run_batch(batch_name, batch_directory, config_mount, reports_mount);

    const batch_report_path = `${batch_directory}/servers/index.json`;
    const report = JSON.parse(await Deno.readTextFile(batch_report_path));
    merge_report(combined_report, report, `Autobahn ${batch_name} report`);
  }

  await Deno.mkdir(`${reports_directory}/servers`, { recursive: true });
  await Deno.writeTextFile(
    report_path,
    `${JSON.stringify({ [agent_name]: combined_report }, null, 2)}\n`,
  );
  return combined_report;
}

async function run_batch(
  batch_name,
  batch_directory,
  config_mount,
  reports_mount,
) {
  const maximum_attempts = 2;

  for (let attempt = 1; attempt <= maximum_attempts; attempt += 1) {
    if (attempt > 1) await reset_directory(batch_directory);

    const server = start_server();
    let status;
    try {
      await wait_for_server(server);

      const docker = new Deno.Command("docker", {
        args: [
          "run",
          "--name",
          `fuzzingserver-${batch_name}-${attempt}`,
          "--user",
          docker_user,
          "--volume",
          config_mount,
          "--volume",
          reports_mount,
          "--workdir",
          "/",
          "--net=host",
          "--rm",
          autobahn_testsuite_docker,
          "wstest",
          "-m",
          "fuzzingclient",
          "-s",
          "/fuzzingclient.json",
        ],
        cwd: test_directory,
        stdin: "null",
        stdout: "inherit",
        stderr: "inherit",
      }).spawn();
      status = await docker.status;
    } finally {
      await stop_server(server);
    }

    if (status.success) return;

    if (status.code !== 137 || attempt === maximum_attempts) {
      throw new Error(
        `Autobahn ${batch_name} container failed with ${
          describe_status(status)
        }`,
      );
    }

    console.warn(
      `Autobahn ${batch_name} container was killed; restarting the server and retrying once`,
    );
  }
}

function start_server() {
  const process = new Deno.Command(server_binary, {
    cwd: repository_directory,
    stdin: "null",
    stdout: "inherit",
    stderr: "inherit",
  }).spawn();
  const server = { process, status: null, done: null };
  server.done = process.status.then((status) => {
    server.status = status;
    return status;
  });
  return server;
}

async function wait_for_server(server) {
  for (let attempt = 0; attempt < 100; attempt += 1) {
    if (server.status != null) {
      throw new Error(
        `Autobahn server exited before readiness with ${
          describe_status(server.status)
        }`,
      );
    }

    try {
      const connection = await Deno.connect({
        hostname: "127.0.0.1",
        port: 9001,
      });
      connection.close();
      return;
    } catch (error) {
      // A previous batch can reset the probe while its listener is draining.
      if (
        !(error instanceof Deno.errors.ConnectionRefused) &&
        !(error instanceof Deno.errors.ConnectionReset)
      ) throw error;
    }

    await new Promise((resolve) => setTimeout(resolve, 100));
  }

  throw new Error("Autobahn server did not become ready");
}

async function stop_server(server) {
  if (server.status != null) return;

  try {
    server.process.kill("SIGTERM");
  } catch {
    // The child may have exited between the state check and the signal.
  }

  let timeout_id;
  const stopped = await Promise.race([
    server.done.then(() => true),
    new Promise((resolve) => {
      timeout_id = setTimeout(() => resolve(false), 5000);
    }),
  ]);
  clearTimeout(timeout_id);

  if (!stopped) {
    try {
      server.process.kill("SIGKILL");
    } catch {
      // The child may have exited between the timeout and the signal.
    }
  }

  await server.done;
}

function describe_status(status) {
  if (status.signal != null) return `signal ${status.signal}`;
  return `exit code ${status.code}`;
}

function container_user(file_info) {
  if (file_info.uid == null || file_info.gid == null) {
    throw new Error("Autobahn runner requires POSIX file ownership");
  }
  return `${file_info.uid}:${file_info.gid}`;
}
