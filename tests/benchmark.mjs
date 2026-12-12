// node tests/benchmark.mjs ./original ./htmlpopup-arm64 (requires a macOS desktop)
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';

const binaries = process.argv.slice(2);
assert.equal(binaries.length, 2);
const words = readFileSync('/usr/share/dict/words', 'utf8');
const finish = '<script>app.finish("ok")</script>';
const lines = '<!--\n' + 'x\n'.repeat(4_000_000) + '-->' + finish;
const read = `<script>(async () => {
    const start = performance.now();
    for (let i = 0; i < 10; ++i) {
        const text = await app.readFile('/usr/share/dict/words');
        if (text.length !== ${words.length}) throw Error('short read');
    }
    app.finish(String(performance.now() - start));
})().catch(e => app.finish(String(e)))</script>`;

for (const [label, html] of [['launch to exit', finish], ['4M-line stdin to exit', lines], ['10 JS file reads', read]]) {
    const samples = [[], []];
    for (let round = 0; round < 6; round++) {
        for (const i of round % 2 ? [1, 0] : [0, 1]) {
            const start = performance.now();
            const result = spawnSync(binaries[i], html === lines ? ['-'] : [html], {
                input: html === lines ? html : undefined, encoding: 'utf8', timeout: 20000
            });
            const elapsed = performance.now() - start;
            assert.equal(result.status, 0, result.error?.message ?? result.stderr);
            if (html !== read) assert.equal(result.stdout, 'ok\n');
            const ms = html === read ? Number(result.stdout) : elapsed;
            assert.ok(ms > 0, result.stdout);
            if (round) samples[i].push(ms);
        }
    }
    const [before, after] = samples.map(times => times.sort((a, b) => a - b)[2]);
    console.log(`${label}: ${before.toFixed(1)} → ${after.toFixed(1)} ms (${(before / after).toFixed(2)}x)`);
}

// Measure the forwarding process separately from the time to render the next page.
for (const binary of binaries) {
    const args = ['--keep-alive', '--id', randomUUID()];
    const server = createServer((_, response) => response.end('ready')).listen(0, '127.0.0.1');
    await once(server, 'listening');
    const url = `http://127.0.0.1:${server.address().port}/`;
    const owner = spawn(binary, [...args, url], { timeout: 15000 });
    const exit = once(owner, 'exit');
    let output = '';
    owner.stdout.on('data', chunk => output += chunk);
    try {
        const times = [];
        for (let i = 0; i < 7; ++i) {
            await once(server, 'request', { signal: AbortSignal.timeout(5000) });
            const start = performance.now();
            const result = spawnSync(binary, [...args, '--env.value', 'ok',
                i === 6 ? '<script>app.finish(env.value)</script>' : url + i], { timeout: 5000 });
            times.push(performance.now() - start);
            assert.equal(result.status, 0);
        }
        assert.equal((await exit)[0], 0);
        assert.equal(output, 'ok\n');
        console.log(`${binary} keep-alive forwarding: ${times.sort((a,b) => a-b)[3].toFixed(1)} ms`);
    } finally {
        server.close();
        owner.kill();
    }
}
