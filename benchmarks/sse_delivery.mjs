import { execFileSync, spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { closeSync, mkdirSync, openSync, readFileSync, readdirSync, readlinkSync, writeFileSync } from 'node:fs';
import { connect as connect_h2 } from 'node:http2';
import { request } from 'node:https';
import { connect } from 'node:net';
import { availableParallelism, cpus, release } from 'node:os';
import { join, resolve } from 'node:path';
import { hrtime } from 'node:process';
import { setTimeout as delay } from 'node:timers/promises';
import { isMainThread, parentPort, Worker, workerData } from 'node:worker_threads';

const subscriber_count = 64;
const events_per_second = 1000;
const warmup_events = 2 * events_per_second;
const sample_events = 10 * events_per_second;
const sample_count = 3;
const total_events = warmup_events + sample_count * sample_events;
const payload_bytes = 64;
const record_bytes = 'data: '.length + payload_bytes + '\n\n'.length;
const record_pattern = /^data: (\d{20}) (\d{8}) [\x20-\x7e]{34}\n\n$/;
const latency_limit_ns = 1_000_000;
const cadence_tolerance = 0.01;
const loopback = '127.0.0.1';

function consume_records(state, subscriber, chunk) {
    // On Linux, Node's libuv clock and the publisher both use CLOCK_MONOTONIC.
    const received = hrtime.bigint();
    let pending = subscriber.pending + chunk.toString('latin1');
    const started = Atomics.load(state.started, 0) === 1;
    while (pending.length >= record_bytes) {
        const record = pending.slice(0, record_bytes).match(record_pattern);
        if (!record || !started) throw new Error('Unexpected SSE payload');
        const sequence = Number(record[2]);
        if (sequence !== subscriber.next || sequence >= total_events) {
            throw new Error(`Expected event ${subscriber.next}, received ${sequence}`);
        }
        const published = BigInt(record[1]);
        if (received < published) throw new Error(`Publication ${sequence} is ahead of the receiver clock`);
        if (state.counts[sequence] !== 0 && state.published[sequence] !== published) {
            throw new Error(`Subscribers received different publication timestamps for event ${sequence}`);
        }
        state.published[sequence] = published;
        state.last_received[sequence] = received;
        state.last_subscriber[sequence] = subscriber.index;
        state.counts[sequence] += 1;
        subscriber.next += 1;
        pending = pending.slice(record_bytes);
    }
    subscriber.pending = pending;
}

function observe_stream(state, subscriber, stream, complete) {
    let ended = false;
    stream.on('data', (chunk) => {
        try {
            consume_records(state, subscriber, chunk);
        } catch (error) {
            subscriber.fail(error.message);
        }
    });
    stream.on('error', (error) => subscriber.fail(error.message));
    stream.on('end', () => {
        if (!complete() || subscriber.next !== total_events || subscriber.pending.length !== 0) {
            subscriber.fail(`Stream ended at ${subscriber.next} of ${total_events} complete events`);
            return;
        }
        ended = true;
        subscriber.done.resolve();
    });
    stream.on('close', () => {
        if (!ended) subscriber.fail(`Stream disconnected at event ${subscriber.next}`);
    });
}

function subscribe(config, state, index, fail) {
    const ready = Promise.withResolvers();
    const done = Promise.withResolvers();
    const subscriber = {
        index,
        done,
        next: 0,
        pending: '',
        fail: (message) => fail(new Error(`Subscriber ${index}: ${message}`)),
    };
    const headers = (status, content_type, negotiated) => {
        if (status !== 200 || content_type !== 'text/event-stream' || negotiated !== config.alpn) {
            subscriber.fail(`Unexpected response ${status}, ${content_type}, ALPN ${negotiated}`);
            return;
        }
        ready.resolve();
    };

    if (config.protocol === 'h2') {
        const session = connect_h2(config.origin, config.tls);
        const stream = session.request({ ':path': '/events' });
        session.on('error', (error) => subscriber.fail(error.message));
        stream.on('response', (fields) => headers(fields[':status'], fields['content-type'], session.alpnProtocol));
        observe_stream(state, subscriber, stream, () => stream.rstCode === 0);
        return { ready: ready.promise, done: done.promise, stop: () => session.destroy() };
    }

    const outgoing = request(`${config.origin}/events`, { ...config.tls, ALPNProtocols: ['http/1.1'], agent: false }, (response) => {
        headers(response.statusCode, response.headers['content-type'], response.socket.alpnProtocol);
        observe_stream(state, subscriber, response, () => response.complete);
    });
    outgoing.on('error', (error) => subscriber.fail(error.message));
    outgoing.end();
    return { ready: ready.promise, done: done.promise, stop: () => outgoing.destroy() };
}

async function wait_for_listener(port, signal) {
    while (!signal.aborted) {
        const accepting = await new Promise((resolve_probe) => {
            const socket = connect({ host: loopback, port });
            const finish = (result) => {
                socket.destroy();
                resolve_probe(result);
            };
            socket.once('connect', () => finish(true));
            socket.once('error', () => finish(false));
            socket.setTimeout(250, () => finish(false));
        });
        if (accepting) return;
        await delay(50, undefined, { signal });
    }
    signal.throwIfAborted();
}

function start_publication(config, signal) {
    return new Promise((resolve_start, reject) => {
        const outgoing = request(`${config.origin}/start`, {
            ...config.tls,
            ALPNProtocols: ['http/1.1'],
            agent: false,
            method: 'POST',
            headers: { 'content-length': '0' },
            signal,
        }, (response) => {
            response.on('error', reject);
            response.on('end', () => {
                if (response.statusCode !== 200 || !response.complete) {
                    reject(new Error(`Publication failed with HTTP ${response.statusCode}`));
                    return;
                }
                resolve_start();
            });
            response.resume();
        });
        outgoing.on('error', reject);
        outgoing.end();
    });
}

function poll_backends(pid) {
    const descriptors = `/proc/${pid}/fd`;
    const backends = new Set();
    for (const fd of readdirSync(descriptors)) {
        let target;
        try {
            target = readlinkSync(join(descriptors, fd));
        } catch (error) {
            if (error.code === 'ENOENT') continue;
            throw error;
        }
        if (target === 'anon_inode:[eventpoll]') backends.add('epoll');
        if (target === 'anon_inode:[io_uring]') backends.add('io_uring');
    }
    if (backends.size === 0) throw new Error('The server has no observable Linux I/O backend');
    return [...backends];
}

function cpu_affinity(pid) {
    return readFileSync(`/proc/${pid}/status`, 'utf8').match(/^Cpus_allowed_list:\s*(.+)$/m)?.[1];
}

function timing_arrays(Storage) {
    return {
        published: new BigUint64Array(new Storage(total_events * BigUint64Array.BYTES_PER_ELEMENT)),
        last_received: new BigUint64Array(new Storage(total_events * BigUint64Array.BYTES_PER_ELEMENT)),
        last_subscriber: new Uint8Array(new Storage(total_events)),
        counts: new Uint8Array(new Storage(total_events)),
    };
}

async function receive_group({ config, state, first, count }) {
    config.tls.ca = Buffer.from(config.tls.ca);
    const sessions = [];
    const failure = Promise.withResolvers();
    const run = async () => {
        for (let offset = 0; offset < count; offset += 1) {
            sessions.push(subscribe(config, state, first + offset, failure.reject));
        }
        await Promise.all(sessions.map((session) => session.ready));
        parentPort.postMessage({ result: 'ready' });
        await Promise.all(sessions.map((session) => session.done));
    };
    try {
        await Promise.race([run(), failure.promise]);
        parentPort.postMessage({ result: 'done' });
    } catch (error) {
        parentPort.postMessage({ result: 'failed', message: error.message });
    } finally {
        for (const session of sessions) session.stop();
    }
}

function start_receiver(config, started, first, count, reject) {
    const state = { started, ...timing_arrays(SharedArrayBuffer) };
    const worker = new Worker(new URL(import.meta.url), { workerData: { config, state, first, count } });
    const ready = Promise.withResolvers();
    const done = Promise.withResolvers();
    let finished = false;
    worker.on('message', ({ result, message }) => {
        switch (result) {
        case 'ready':
            ready.resolve();
            break;
        case 'done':
            finished = true;
            done.resolve();
            break;
        case 'failed':
            reject(new Error(message));
            break;
        }
    });
    worker.on('error', reject);
    worker.on('exit', (code) => {
        if (!finished) reject(new Error(`Receiver for subscriber ${first} exited (${code})`));
    });
    return { worker, state, ready: ready.promise, done: done.promise };
}

function merge_timings(state, receivers) {
    let timestamp_conflict;
    for (const receiver of receivers) {
        const source = receiver.state;
        for (let sequence = 0; sequence < total_events; sequence += 1) {
            if (source.counts[sequence] === 0) continue;
            const published = source.published[sequence];
            if (state.counts[sequence] !== 0 && state.published[sequence] !== published) {
                timestamp_conflict ??= sequence;
            }
            state.counts[sequence] += source.counts[sequence];
            if (source.last_received[sequence] < state.last_received[sequence]) continue;
            state.published[sequence] = published;
            state.last_received[sequence] = source.last_received[sequence];
            state.last_subscriber[sequence] = source.last_subscriber[sequence];
        }
    }
    if (timestamp_conflict !== undefined) {
        throw new Error(`Subscribers received different publication timestamps for event ${timestamp_conflict}`);
    }
}

async function collect(config, state, child, metadata) {
    const receivers = [];
    const started = new Int32Array(new SharedArrayBuffer(Int32Array.BYTES_PER_ELEMENT));
    const failure = Promise.withResolvers();
    const controller = new AbortController();
    const startup_timeout = setTimeout(() => failure.reject(new Error('Timed out establishing TLS streams')), 10_000);
    let delivery_timeout;
    child.once('error', failure.reject);
    child.once('exit', (code, signal) => failure.reject(new Error(`Server exited (${code ?? signal})`)));

    const run = async () => {
        await wait_for_listener(config.port, controller.signal);
        metadata.backend_descriptors = poll_backends(child.pid);
        metadata.server_cpu_affinity = cpu_affinity(child.pid);
        const per_receiver = subscriber_count / metadata.receiver_workers;
        for (let index = 0; index < metadata.receiver_workers; index += 1) {
            receivers.push(start_receiver(config, started, index * per_receiver, per_receiver, failure.reject));
        }
        await Promise.all(receivers.map((receiver) => receiver.ready));
        clearTimeout(startup_timeout);
        delivery_timeout = setTimeout(() => failure.reject(new Error('Timed out receiving complete event streams')), 45_000);
        Atomics.store(started, 0, 1);
        await start_publication(config, controller.signal);
        await Promise.all(receivers.map((receiver) => receiver.done));
    };
    try {
        await Promise.race([run(), failure.promise]);
    } finally {
        clearTimeout(startup_timeout);
        clearTimeout(delivery_timeout);
        controller.abort();
        await Promise.all(receivers.map((receiver) => receiver.worker.terminate()));
        merge_timings(state, receivers);
    }
}

function summarize(state) {
    for (let sequence = 0; sequence < total_events; sequence += 1) {
        if (state.counts[sequence] !== subscriber_count) throw new Error(`Missing deliveries at event ${sequence}`);
        if (sequence > 0 && state.published[sequence] <= state.published[sequence - 1]) {
            throw new Error(`Publication timestamps went backward at event ${sequence}`);
        }
    }
    return Array.from({ length: sample_count }, (_, sample) => {
        const first = warmup_events + sample * sample_events;
        const last = first + sample_events - 1;
        const span_ns = Number(state.published[last] - state.published[first]);
        const latencies = Array.from({ length: sample_events }, (_, offset) => {
            const sequence = first + offset;
            return Number(state.last_received[sequence] - state.published[sequence]);
        });
        latencies.sort((left, right) => left - right);
        return {
            sample: sample + 1,
            first,
            last,
            publication_span_ns: span_ns,
            broadcasts_per_second: (sample_events - 1) * 1e9 / span_ns,
            p99_ns: latencies[Math.ceil(sample_events * 0.99) - 1],
        };
    });
}

function retain_timings(prefix, state) {
    const rows = ['sequence,published_ns,last_received_ns,latency_ns,received_subscribers,last_subscriber'];
    for (let sequence = 0; sequence < total_events; sequence += 1) {
        if (state.counts[sequence] === 0) {
            rows.push(`${sequence},,,,0,`);
            continue;
        }
        const published = state.published[sequence];
        const received = state.last_received[sequence];
        rows.push(`${sequence},${published},${received},${received - published},${state.counts[sequence]},${state.last_subscriber[sequence]}`);
    }
    writeFileSync(`${prefix}-timings.csv`, `${rows.join('\n')}\n`, { flag: 'wx' });
}

function verify_cadence(metadata) {
    const warmup_ns = warmup_events * 1e9 / events_per_second;
    if (Math.abs(metadata.warmup_span_ns / warmup_ns - 1) > cadence_tolerance) {
        throw new Error('Warm-up duration differs from two seconds by more than 1%');
    }
    if (metadata.samples.some((sample) =>
        Math.abs(sample.broadcasts_per_second / events_per_second - 1) > cadence_tolerance)) {
        throw new Error('A sample departed from 1,000 broadcasts per second by more than 1%');
    }
}

async function main() {
    const [protocol, server, port_arg, cert, key, output, extra] = process.argv.slice(2);
    const port = Number(port_arg);
    if (!['h1', 'h2'].includes(protocol) || !server || !cert || !key || !output || extra !== undefined ||
        !Number.isInteger(port) || port < 1 || port > 65535) {
        throw new Error('Usage: node benchmarks/sse_delivery.mjs h1|h2 SERVER PORT CERT KEY OUTPUT_DIR');
    }
    if (process.platform !== 'linux') throw new Error('The benchmark requires Linux CLOCK_MONOTONIC');
    const receiver_workers = Number(process.env.SSE_RECEIVERS ?? 8);
    if (receiver_workers !== 1 && receiver_workers !== 8) throw new Error('SSE_RECEIVERS must be 1 or 8');
    const executable = resolve(server);
    const toolchain = process.env.SSE_ZIG || 'zig';
    const command_output = (command, args) => execFileSync(command, args, { encoding: 'utf8' }).trim();
    const metadata = {
        protocol,
        linux_kernel: release(),
        machine: process.arch,
        cpu_model: cpus()[0]?.model,
        cpu_affinity: cpu_affinity('self'),
        logical_cpus_available: availableParallelism(),
        toolchain: command_output(toolchain, ['version']),
        base_commit: command_output('git', ['rev-parse', 'HEAD']),
        worktree: command_output('git', ['status', '--porcelain']),
        server_sha256: createHash('sha256').update(readFileSync(executable)).digest('hex'),
        client: process.versions,
        workers: 1,
        receiver_workers,
        subscriber_count,
        payload_bytes,
        events_per_second,
        warmup_events,
        sample_events,
        latency_limit_ns,
        cadence_tolerance,
    };
    const config = {
        protocol,
        alpn: protocol === 'h1' ? 'http/1.1' : 'h2',
        port,
        origin: `https://${loopback}:${port}`,
        tls: { ca: readFileSync(cert), servername: 'localhost' },
    };
    const state = timing_arrays(ArrayBuffer);
    mkdirSync(output, { recursive: true });
    const prefix = join(output, protocol);
    const log = openSync(`${prefix}-server.log`, 'wx');
    const server_cpus = process.env.SSE_SERVER_CPUS;
    const server_args = [loopback, String(port), cert, key];
    const child = server_cpus ?
        spawn('taskset', ['-c', server_cpus, executable, ...server_args], { stdio: ['ignore', log, log] }) :
        spawn(executable, server_args, { stdio: ['ignore', log, log] });
    closeSync(log);

    try {
        await collect(config, state, child, metadata);
        metadata.samples = summarize(state);
        metadata.warmup_span_ns = Number(state.published[warmup_events] - state.published[0]);
        for (const sample of metadata.samples) {
            console.log(`Sample ${sample.sample} p99 ${sample.p99_ns} ns at ${sample.broadcasts_per_second.toFixed(2)} broadcasts/s`);
        }
        if (metadata.samples.some((sample) => sample.p99_ns >= latency_limit_ns)) {
            throw new Error('At least one sample reached or exceeded 1 ms p99');
        }
        verify_cadence(metadata);
        metadata.passed = true;
    } catch (error) {
        metadata.passed = false;
        metadata.failure = error.message;
        throw error;
    } finally {
        if (child.pid !== undefined && child.exitCode === null && child.signalCode === null) {
            const stopped = once(child, 'exit');
            child.kill('SIGTERM');
            const kill_timeout = setTimeout(() => child.kill('SIGKILL'), 5000);
            await stopped.finally(() => clearTimeout(kill_timeout));
        }
        retain_timings(prefix, state);
        writeFileSync(`${prefix}-metadata.json`, `${JSON.stringify(metadata, null, 2)}\n`, { flag: 'wx' });
    }
}

if (isMainThread) {
    main().catch((error) => {
        console.error(error.message);
        process.exitCode = 1;
    });
} else {
    await receive_group(workerData);
}
