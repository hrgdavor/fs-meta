#!/usr/bin/env bun
// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//
// The daemon client's tests. The server is fake and speaks the documented frames;
// the trio in the bootstrap test is real, written by `publish`, so the baseline +
// replay path is exercised end to end rather than with a hand-built map.
//
//   bun test js/daemon.test.mjs

import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, test } from 'node:test';

import {
  CHANGE_ADDED,
  CHANGE_CHANGED,
  CHANGE_DELETED,
  KIND,
  canonicalPath,
  findRootForPath,
  frame,
  helloPayload,
  namesForRoot,
  parseEntry,
  queryNames,
  readRoots,
  replayNames,
  rootsConfigPath,
  subscribePayload,
  subscribeV2Payload,
  subscribeV3Payload,
  buildStartedPayload,
  buildDonePayload,
  parseStageBatchStart,
  parseStageBatchEnd,
  appBatchStartPayload,
  appBatchFilePayload,
  appBatchEndPayload,
  clientInfoPayload,
  defaultClientPid,
  supportsClientInfo,
  CLIENT_INFO_MAX_NAME,
  CLIENT_NAME,
  StageClient,
  queryPayload,
  querySocket,
  queryMatch,
  queryFind,
  queryChanged,
  queryReconcile,
  PROTOCOL,
  PROTOCOL_QUERY,
} from './daemon.mjs';
import { publish, scanTree } from './fsmeta.mjs';

const temporary = [];
function tempDir(prefix = 'fsmeta-daemon-') {
  const directory = mkdtempSync(join(tmpdir(), prefix));
  temporary.push(directory);
  return directory;
}
process.on('exit', () => {
  for (const directory of temporary) rmSync(directory, { recursive: true, force: true });
});

/** A transport path: named pipe on Windows, Unix socket elsewhere. */
function socketPath(name) {
  if (process.platform === 'win32') return `\\\\.\\pipe\\${name}-${process.pid}-${Date.now()}`;
  return join(tempDir('fsmeta-daemon-socket-'), `${name}.sock`);
}

/** The 64-byte entry a fake daemon sends. */
function entryBytes(name, flags) {
  const nameBytes = Buffer.from(name, 'utf8');
  const buffer = Buffer.alloc(64 + nameBytes.length);
  buffer.writeUInt32LE(nameBytes.length, 40);
  buffer.writeUInt32LE(flags, 44);
  nameBytes.copy(buffer, 64);
  return buffer;
}

function startBatch(number, parent) {
  const payload = Buffer.alloc(24);
  payload.writeBigUInt64LE(BigInt(number), 0);
  payload.writeBigUInt64LE(BigInt(parent), 8);
  payload.writeBigUInt64LE(0n, 16);
  return payload;
}

function endBatch(number, added, changed, deleted) {
  const payload = Buffer.alloc(40);
  payload.writeBigUInt64LE(BigInt(number), 0);
  payload.writeBigUInt64LE(BigInt(added), 8);
  payload.writeBigUInt64LE(BigInt(changed), 16);
  payload.writeBigUInt64LE(BigInt(deleted), 24);
  payload.writeBigUInt64LE(0n, 32);
  return payload;
}

function errorFrame(code, detail) {
  const message = Buffer.from(detail, 'utf8');
  const payload = Buffer.alloc(2 + message.length);
  payload.writeUInt16LE(code, 0);
  message.copy(payload, 2);
  return frame(KIND.ERROR, payload);
}

/** The 40-byte `QUERY_END` payload: the count, the three split counts and the generation. */
function queryEnd(count, added, changed, deleted, generation) {
  const payload = Buffer.alloc(40);
  payload.writeBigUInt64LE(BigInt(count), 0);
  payload.writeBigUInt64LE(BigInt(added), 8);
  payload.writeBigUInt64LE(BigInt(changed), 16);
  payload.writeBigUInt64LE(BigInt(deleted), 24);
  payload.writeBigUInt64LE(BigInt(generation), 32);
  return payload;
}

/** The include patterns of a SUBSCRIBE payload. */
function includePatterns(payload) {
  const count = payload.readUInt16LE(8);
  const patterns = [];
  let position = 10;
  for (let index = 0; index < count; index += 1) {
    const length = payload.readUInt16LE(position);
    position += 2;
    patterns.push(payload.subarray(position, position + length).toString('utf8'));
    position += length;
  }
  return patterns;
}

/**
 * A fake daemon. `onSubscribe(socket, payload)` runs after the client's
 * SUBSCRIBE; `onQuery(socket, payload)` after its QUERY; `generation` is the
 * head named in the HELLO.
 */
async function fakeDaemon({ generation = 0n, protocol = undefined, onSubscribe = () => {}, onQuery = () => {} }) {
  const path = socketPath('daemon');
  const subscribes = [];
  const queries = [];
  const hellos = [];
  const control = [];
  const clientInfos = [];
  const server = createServer((socket) => {
    let buffered = Buffer.alloc(0);
    let greeted = false;
    socket.on('data', (chunk) => {
      buffered = Buffer.concat([buffered, chunk]);
      while (buffered.length >= 8) {
        const kind = buffered.readUInt16LE(0);
        const length = buffered.readUInt32LE(4);
        if (buffered.length < 8 + length) return;
        const payload = buffered.subarray(8, 8 + length);
        buffered = buffered.subarray(8 + length);

        if (kind === KIND.HELLO && !greeted) {
          greeted = true;
          hellos.push(payload);
          socket.write(frame(KIND.HELLO, helloPayload({ role: 0, generation, protocol })));
        } else if (kind === KIND.CLIENT_INFO) {
          clientInfos.push(payload);
        } else if (kind === KIND.SUBSCRIBE) {
          subscribes.push(payload);
          onSubscribe(socket, payload);
        } else if (kind === KIND.SUBSCRIBE_V3) {
          subscribes.push(payload);
          onSubscribe(socket, payload, kind);
        } else if (kind === KIND.QUERY) {
          queries.push(payload);
          onQuery(socket, payload);
        } else if (kind === KIND.BUILD_STARTED || kind === KIND.BUILD_DONE ||
          kind === KIND.APP_BATCH_START || kind === KIND.APP_BATCH_FILE || kind === KIND.APP_BATCH_END) {
          control.push({ kind, payload });
        }
      }
    });
    socket.on('error', () => {});
  });

  await new Promise((resolveListener, reject) => {
    server.once('error', reject);
    server.listen(path, resolveListener);
  });

  return {
    path,
    subscribes,
    queries,
    hellos,
    control,
    clientInfos,
    close: () => new Promise((resolveListener) => server.close(resolveListener)),
  };
}

/** A small project with a real trio at generation 1. */
function publishedRoot() {
  const root = tempDir('fsmeta-daemon-root-');
  mkdirSync(join(root, '.git'));
  mkdirSync(join(root, 'docs'));
  writeFileSync(join(root, 'README.md'), '# readme\n');
  writeFileSync(join(root, 'docs', 'guide.md'), '# guide\n');
  writeFileSync(join(root, 'notes.txt'), 'not markdown\n');
  publish(join(root, '.fs-meta'), scanTree(root));
  return root;
}

function rootsDocument(root, socket) {
  return JSON.stringify({
    version: 1,
    roots: [{ id: 'a1b2c3d4', root: canonicalPath(root), socket, mode: 'auto', idle_timeout_ms: 300000 }],
  });
}

function configFor(root, socket) {
  const configPath = join(tempDir('fsmeta-daemon-config-'), 'roots.json');
  writeFileSync(configPath, rootsDocument(root, socket));
  return configPath;
}

describe('roots.json', () => {
  test('the config path follows FSMETA_CONFIG_HOME, then XDG_CONFIG_HOME', () => {
    assert.equal(rootsConfigPath({ FSMETA_CONFIG_HOME: 'C:\\cfg', XDG_CONFIG_HOME: 'C:\\xdg' }),
      join('C:\\cfg', 'fsmeta', 'roots.json'));
    assert.equal(rootsConfigPath({ XDG_CONFIG_HOME: '/xdg' }), join('/xdg', 'fsmeta', 'roots.json'));
  });

  test('a missing or malformed document is null, not an error', () => {
    const directory = tempDir();
    assert.equal(readRoots(join(directory, 'missing.json')), null);
    writeFileSync(join(directory, 'bad.json'), '{nope', 'utf8');
    assert.equal(readRoots(join(directory, 'bad.json')), null);
    writeFileSync(join(directory, 'no-roots.json'), JSON.stringify({ version: 1 }), 'utf8');
    assert.equal(readRoots(join(directory, 'no-roots.json')), null);
  });

  test('the longest served root containing the directory wins', () => {
    const parent = tempDir();
    const child = join(parent, 'packages', 'app');
    const other = join(parent, 'other');
    mkdirSync(child, { recursive: true });
    mkdirSync(other, { recursive: true });
    const document = {
      roots: [
        { root: parent, socket: join(parent, 'parent.sock') },
        { root: child, socket: join(child, 'child.sock') },
        { root: other, socket: join(other, 'other.sock') },
      ],
    };
    assert.equal(findRootForPath(child, { document }).socket, join(child, 'child.sock'));
    assert.equal(findRootForPath(join(parent, 'other', 'deep'), { document }).socket, join(other, 'other.sock'));
    assert.equal(findRootForPath(tempDir(), { document }), null);
  });
});

describe('frames', () => {
  test('SUBSCRIBE carries from_batch and the include/exclude patterns', () => {
    const payload = subscribePayload({ fromBatch: 7n, include: ['*.[mM][dD]'], exclude: ['draft.md'] });
    assert.equal(payload.readBigUInt64LE(0), 7n);
    assert.equal(payload.readUInt16LE(8), 1);
    assert.equal(payload.readUInt16LE(10), 10);
    assert.equal(payload.subarray(12, 22).toString('utf8'), '*.[mM][dD]');
    assert.equal(payload.readUInt16LE(22), 1);
    assert.equal(payload.readUInt16LE(24), 8);
    assert.equal(payload.subarray(26, 34).toString('utf8'), 'draft.md');
  });

  test('SUBSCRIBE_V3 carries the stage cursor and BUILD_* payloads round-trip', () => {
    const payload = subscribeV3Payload({
      fromBatch: 9n,
      fromStageBatch: 4n,
      stage: 2,
      builder: true,
      include: ['*.jar'],
      exclude: [],
    });
    assert.equal(payload.readBigUInt64LE(0), 9n);
    assert.equal(payload.readBigUInt64LE(8), 4n);
    assert.equal(payload.readUInt16LE(16), 2);
    assert.equal(payload.readUInt16LE(18), 1);
    assert.equal(payload.readUInt16LE(20), 1);
    assert.equal(payload.readUInt16LE(22), 5);
    assert.equal(payload.subarray(24, 29).toString('utf8'), '*.jar');

    const v2 = subscribeV2Payload({ fromBatch: 8n, stage: 2, builder: false, include: [], exclude: [] });
    assert.equal(v2.readBigUInt64LE(0), 8n);
    assert.equal(v2.readUInt16LE(8), 2);
    assert.equal(v2.readUInt16LE(10), 0);
    assert.equal(v2.readUInt16LE(12), 0);

    assert.equal(buildStartedPayload(9n).readBigUInt64LE(0), 9n);
    const done = buildDonePayload(9n, 1);
    assert.equal(done.readBigUInt64LE(0), 9n);
    assert.equal(done.readUInt8(8), 1);

    const start = Buffer.alloc(26);
    start.writeUInt16LE(1, 0);
    start.writeBigUInt64LE(4n, 2);
    start.writeBigUInt64LE(3n, 10);
    start.writeBigUInt64LE(99n, 18);
    assert.deepEqual(parseStageBatchStart(start), { stage: 1, generation: 4n, parent: 3n, startedNs: 99n });

    const end = Buffer.alloc(43);
    end.writeUInt16LE(1, 0);
    end.writeBigUInt64LE(4n, 2);
    end.writeBigUInt64LE(2n, 10);
    end.writeBigUInt64LE(1n, 18);
    end.writeBigUInt64LE(0n, 26);
    end.writeUInt8(0, 42);
    assert.equal(parseStageBatchEnd(end).added, 2n);
    assert.equal(parseStageBatchEnd(end).status, 0);
  });

  test('CLIENT_INFO carries a pid and two bounded strings', () => {
    const payload = clientInfoPayload({ pid: 4321, name: 'fsmeta-cli', version: '1.2.3' });
    assert.equal(payload.readUInt32LE(0), 4321);
    const nameLength = payload.readUInt16LE(4);
    assert.equal(payload.subarray(6, 6 + nameLength).toString('utf8'), 'fsmeta-cli');
    const versionAt = 6 + nameLength;
    const versionLength = payload.readUInt16LE(versionAt);
    assert.equal(payload.subarray(versionAt + 2, versionAt + 2 + versionLength).toString('utf8'), '1.2.3');

    // A label that does not fit is cut, never refused: the identity must not be the reason a subscription fails.
    const long = clientInfoPayload({ name: 'x'.repeat(200) });
    assert.equal(long.readUInt16LE(4), CLIENT_INFO_MAX_NAME);

    // The default identity names this library and this process, so an unconfigured client is still attributable.
    const byDefault = clientInfoPayload();
    assert.equal(byDefault.readUInt32LE(0), defaultClientPid());
    assert.equal(byDefault.subarray(6, 6 + byDefault.readUInt16LE(4)).toString('utf8'), CLIENT_NAME);

    // The gate is the *server's* minor: 0x0107 has no CLIENT_INFO, and a different major is a different protocol.
    assert.equal(supportsClientInfo(0x0108), true);
    assert.equal(supportsClientInfo(0x010a), true);
    assert.equal(supportsClientInfo(0x0107), false);
    assert.equal(supportsClientInfo(0x0208), false);
  });

  test('StageClient names itself only to a daemon that can read CLIENT_INFO', async () => {
    const modern = await fakeDaemon({ generation: 0n });
    const named = await StageClient.connect(modern.path, {
      fromBatch: 0n,
      client: { name: 'jcodebuddy-watch', version: '0.4.2', pid: 999 },
    });
    try {
      await new Promise((resolve) => setTimeout(resolve, 30));
      assert.equal(modern.clientInfos.length, 1);
      const info = modern.clientInfos[0];
      assert.equal(info.readUInt32LE(0), 999);
      const nameLength = info.readUInt16LE(4);
      assert.equal(info.subarray(6, 6 + nameLength).toString('utf8'), 'jcodebuddy-watch');
      const versionAt = 6 + nameLength;
      const versionLength = info.readUInt16LE(versionAt);
      assert.equal(info.subarray(versionAt + 2, versionAt + 2 + versionLength).toString('utf8'), '0.4.2');
    } finally {
      named.close();
      await modern.close();
    }

    // A 0x0107 daemon does not get the frame: it would end the connection on a kind it does not know.
    const old = await fakeDaemon({ generation: 0n, protocol: 0x0107 });
    const silent = await StageClient.connect(old.path, { fromBatch: 0n });
    try {
      await new Promise((resolve) => setTimeout(resolve, 30));
      assert.equal(old.clientInfos.length, 0);
    } finally {
      silent.close();
      await old.close();
    }
  });

  test('StageClient consumes STAGE_READY and the stage batch, and sends BUILD_*', async () => {
    const daemon = await fakeDaemon({
      generation: 4n,
      onSubscribe(socket, payload, kind) {
        assert.equal(kind, KIND.SUBSCRIBE_V3);
        assert.equal(payload.readBigUInt64LE(0), 3n);
        assert.equal(payload.readBigUInt64LE(8), 2n);
        assert.equal(payload.readUInt16LE(16), 1);
        assert.equal(payload.readUInt16LE(18), 1); // builder
        const ready = Buffer.alloc(18);
        ready.writeUInt16LE(1, 0);
        ready.writeBigUInt64LE(4n, 2);
        ready.writeBigUInt64LE(3n, 10);
        socket.write(frame(KIND.STAGE_READY, ready));
        const start = Buffer.alloc(26);
        start.writeUInt16LE(1, 0);
        start.writeBigUInt64LE(2n, 2);
        start.writeBigUInt64LE(1n, 10);
        socket.write(frame(KIND.STAGE_BATCH_START, start));
        socket.write(frame(KIND.STAGE_CHANGE_ENTRY, entryBytes('build/classes/A.class', CHANGE_ADDED | 0x02)));
        const end = Buffer.alloc(43);
        end.writeUInt16LE(1, 0);
        end.writeBigUInt64LE(2n, 2);
        end.writeBigUInt64LE(1n, 10);
        socket.write(frame(KIND.STAGE_BATCH_END, end));
      },
    });
    const client = await StageClient.connect(daemon.path, {
      stage: 1,
      builder: true,
      fromBatch: 3n,
      fromStageBatch: 2n,
    });
    try {
      assert.deepEqual(await client.nextEvent(1000), {
        type: 'stage_ready',
        stage: 1,
        headBatch: 4n,
        releasedThrough: 3n,
      });
      assert.deepEqual(await client.nextEvent(1000), {
        type: 'stage_batch_start',
        stage: 1,
        generation: 2n,
        parent: 1n,
        startedNs: 0n,
      });
      assert.deepEqual(await client.nextEvent(1000), {
        type: 'stage_change',
        stage: 1,
        name: 'build/classes/A.class',
        flags: CHANGE_ADDED | 0x02,
      });
      const end = await client.nextEvent(1000);
      assert.equal(end.type, 'stage_batch_end');
      assert.equal(end.generation, 2n);
      assert.equal(end.added, 1n);
      client.sendBuildStarted(2n);
      client.sendBuildDone(2n, 0);
      await new Promise(resolve => setTimeout(resolve, 20));
      assert.equal(daemon.control.length, 2);
      assert.equal(daemon.control[0].kind, KIND.BUILD_STARTED);
      assert.equal(daemon.control[1].kind, KIND.BUILD_DONE);
    } finally {
      client.close();
      await daemon.close();
    }
  });

  test('APP_BATCH_* payloads round-trip and StageClient sends them', async () => {
    const start = appBatchStartPayload({ batchId: 7n, stage: 1, startedNs: 99n });
    assert.equal(start.length, 20);
    assert.equal(start.readBigUInt64LE(0), 7n);
    assert.equal(start.readUInt16LE(8), 1);
    assert.equal(start.readUInt16LE(10), 0);
    assert.equal(start.readBigUInt64LE(12), 99n);

    const upsert = appBatchFilePayload({ batchId: 7n, name: 'build/classes/A$Inner.class' });
    assert.equal(upsert.readBigUInt64LE(0), 7n);
    assert.equal(upsert.readUInt8(8), 0);
    assert.equal(upsert.readUInt16LE(9), 'build/classes/A$Inner.class'.length);
    assert.equal(upsert.subarray(11).toString('utf8'), 'build/classes/A$Inner.class');

    const removal = appBatchFilePayload({ batchId: 7n, name: 'build/classes/Old.class', change: 'delete' });
    assert.equal(removal.readUInt8(8), 1);
    assert.equal(appBatchEndPayload({ batchId: 7n }).readUInt8(8), 0);
    assert.equal(appBatchEndPayload({ batchId: 7n, status: 'failed' }).readUInt8(8), 1);
    assert.throws(() => appBatchFilePayload({ batchId: 7n, name: 'x', change: 'rename' }), /unknown app batch change/);

    const daemon = await fakeDaemon({ generation: 0n, onSubscribe() {} });
    const client = await StageClient.connect(daemon.path, { stage: 0, fromBatch: 0n });
    try {
      client.startAppBatch(7n, 1, 99n);
      client.appBatchFile(7n, 'build/classes/A.class');
      client.endAppBatch(7n, 'ok');
      await new Promise(resolve => setTimeout(resolve, 20));
      assert.deepEqual(daemon.control.map(item => item.kind), [
        KIND.APP_BATCH_START,
        KIND.APP_BATCH_FILE,
        KIND.APP_BATCH_END,
      ]);
      assert.equal(daemon.control[0].payload.readBigUInt64LE(0), 7n);
      assert.equal(daemon.control[1].payload.subarray(11).toString('utf8'), 'build/classes/A.class');
      assert.equal(daemon.control[2].payload.readUInt8(8), 0);
    } finally {
      client.close();
      await daemon.close();
    }
  });

  test('parseEntry reads flags and name, and rejects a short payload', () => {
    assert.deepEqual(parseEntry(entryBytes('docs/a.md', CHANGE_CHANGED | 0x02)), {
      name: 'docs/a.md',
      flags: CHANGE_CHANGED | 0x02,
    });
    assert.throws(() => parseEntry(Buffer.alloc(10)), /short CHANGE_ENTRY/);
  });

  test('QUERY carries the command, flags, strings and the reconcile filter', () => {
    // The wire contract moved to 0x0109 when QUERY arrived; the client's own greeting must say so.
    assert.equal(PROTOCOL, 0x0109);
    assert.equal(PROTOCOL_QUERY, 0x0109);

    const match = queryPayload({ command: 0, pattern: '*.md', since: '1h', json: true });
    assert.equal(match.length, 24 + 4 + 2);
    assert.equal(match.readUInt8(0), 0);
    assert.equal(match.readUInt8(1), 1); // json
    assert.equal(match.readUInt16LE(2), 4);
    assert.equal(match.readUInt16LE(4), 2);
    assert.equal(match.readUInt16LE(6), 0); // reserved
    assert.equal(match.readBigUInt64LE(8), 0n);
    assert.equal(match.readBigUInt64LE(16), 0n);
    assert.equal(match.subarray(24, 28).toString('utf8'), '*.md');
    assert.equal(match.subarray(28).toString('utf8'), '1h');

    const find = queryPayload({ command: 0, pattern: '**/*.ts', pathsOnly: true });
    assert.equal(find.readUInt8(1), 2); // paths_only

    const changed = queryPayload({ command: 1, since: '2d' });
    assert.equal(changed.readUInt8(0), 1);
    assert.equal(changed.readUInt16LE(2), 0);
    assert.equal(changed.subarray(24).toString('utf8'), '2d');

    const reconcile = queryPayload({ command: 2, from: 7n, to: 9n, include: ['src/**'], exclude: ['*.tmp'] });
    assert.equal(reconcile.readUInt8(0), 2);
    assert.equal(reconcile.readBigUInt64LE(8), 7n);
    assert.equal(reconcile.readBigUInt64LE(16), 9n);
    assert.equal(reconcile.readUInt16LE(24), 1);
    assert.equal(reconcile.readUInt16LE(26), 6);
    assert.equal(reconcile.subarray(28, 34).toString('utf8'), 'src/**');
    assert.equal(reconcile.readUInt16LE(34), 1);
    assert.equal(reconcile.readUInt16LE(36), 5);
    assert.equal(reconcile.subarray(38).toString('utf8'), '*.tmp');

    // A reconcile with no patterns omits the section: empty is the pass-all form.
    assert.equal(queryPayload({ command: 2 }).length, 24);

    // The server's refusals are caught before a frame goes out, so a misuse is a clear local error.
    assert.throws(() => queryPayload({ command: 3 }), /command must be 0 \(match\), 1 \(changed\) or 2 \(reconcile\)/);
    assert.throws(() => queryPayload({ command: 1, since: '1h', pathsOnly: true }), /pathsOnly is a match\/find flag/);
    assert.throws(() => queryPayload({ command: 0, pattern: '*', from: 2n }), /from\/to are reconcile-only/);
    assert.throws(() => queryPayload({ command: 1, since: '1h', pattern: '*.md' }), /carries no pattern/);
    assert.throws(() => queryPayload({ command: 2, since: '1h' }), /not since/);
    assert.throws(() => queryPayload({ command: 0, pattern: '*', include: ['*.md'] }), /include\/exclude are reconcile-only/);
  });
});

describe('querySocket', () => {
  test('a match sends its pattern, since and json flag, and resolves the QUERY_JSON document', async () => {
    const daemon = await fakeDaemon({
      generation: 9n,
      onQuery(socket, payload) {
        const expected = Buffer.alloc(24 + 4 + 2);
        expected.writeUInt8(0, 0);
        expected.writeUInt8(1, 1);
        expected.writeUInt16LE(4, 2);
        expected.writeUInt16LE(2, 4);
        expected.writeUInt16LE(0, 6);
        expected.writeBigUInt64LE(0n, 8);
        expected.writeBigUInt64LE(0n, 16);
        expected.write('*.md', 24, 'utf8');
        expected.write('1h', 28, 'utf8');
        assert.deepEqual(payload, expected, 'the QUERY payload is exactly the documented layout');
        socket.write(frame(KIND.QUERY_JSON, Buffer.from('[{"name":"a.md"}]\n', 'utf8')));
      },
    });
    try {
      const result = await queryMatch(daemon.path, '*.md', { since: '1h', json: true, timeoutMs: 5000 });
      assert.equal(result.document, '[{"name":"a.md"}]\n');
      assert.deepEqual(result.rows, []);
      assert.equal(result.end, null);
      assert.equal(daemon.queries.length, 1);
      assert.equal(daemon.hellos.length, 1);
      assert.equal(daemon.hellos[0].readUInt16LE(0), 0x0109, 'the client greets with the query protocol');
      assert.equal(daemon.subscribes.length, 0, 'a query never subscribes');
    } finally {
      await daemon.close();
    }
  });

  test('a reconcile carries from/to and the include filter, and applies its rows at QUERY_END', async () => {
    const daemon = await fakeDaemon({
      generation: 9n,
      onQuery(socket, payload) {
        const expected = Buffer.alloc(24 + 2 + 2 + 6 + 2);
        expected.writeUInt8(2, 0);
        expected.writeUInt8(0, 1);
        expected.writeUInt16LE(0, 2);
        expected.writeUInt16LE(0, 4);
        expected.writeUInt16LE(0, 6);
        expected.writeBigUInt64LE(7n, 8);
        expected.writeBigUInt64LE(9n, 16);
        expected.writeUInt16LE(1, 24);
        expected.writeUInt16LE(6, 26);
        expected.write('src/**', 28, 'utf8');
        expected.writeUInt16LE(0, 34);
        assert.deepEqual(payload, expected);
        socket.write(frame(KIND.QUERY_ENTRY, entryBytes('src/a.ts', CHANGE_ADDED | 0x02)));
        socket.write(frame(KIND.QUERY_ENTRY, entryBytes('src/b.ts', CHANGE_CHANGED | 0x02)));
        socket.write(frame(KIND.QUERY_ENTRY, entryBytes('src/gone.ts', CHANGE_DELETED | 0x02)));
        socket.write(frame(KIND.QUERY_END, queryEnd(3, 1, 1, 1, 9n)));
      },
    });
    try {
      const result = await queryReconcile(
        daemon.path,
        { from: 7n, to: 9n, include: ['src/**'] },
        { timeoutMs: 5000 },
      );
      assert.deepEqual(result.rows, [
        { name: 'src/a.ts', entry: { flags: CHANGE_ADDED | 0x02, name: 'src/a.ts' } },
        { name: 'src/b.ts', entry: { flags: CHANGE_CHANGED | 0x02, name: 'src/b.ts' } },
        { name: 'src/gone.ts', entry: { flags: CHANGE_DELETED | 0x02, name: 'src/gone.ts' } },
      ]);
      assert.deepEqual(result.end, { count: 3n, added: 1n, changed: 1n, deleted: 1n, generation: 9n });
      assert.equal(result.document, null);
    } finally {
      await daemon.close();
    }
  });

  test('an ERROR frame rejects with its word as the code', async () => {
    const daemon = await fakeDaemon({
      generation: 9n,
      onQuery(socket, payload) {
        assert.equal(payload.readUInt8(0), 2);
        assert.equal(payload.readBigUInt64LE(8), 0n);
        assert.equal(payload.length, 24);
        socket.write(errorFrame(2, 'batches start at 7, so generation 0 cannot be reconciled from'));
      },
    });
    try {
      await assert.rejects(queryReconcile(daemon.path, {}, { timeoutMs: 5000 }), (error) => {
        assert.equal(error.code, 'batch-too-old');
        assert.match(error.message, /\(batch-too-old\)/);
        assert.equal(error.reachable, true);
        return true;
      });
    } finally {
      await daemon.close();
    }
  });

  test('find sets paths_only, and an empty typed answer resolves at QUERY_END', async () => {
    const daemon = await fakeDaemon({
      generation: 9n,
      onQuery(socket, payload) {
        assert.equal(payload.readUInt8(0), 0);
        assert.equal(payload.readUInt8(1), 2);
        assert.equal(payload.subarray(24).toString('utf8'), '**/*.ts');
        socket.write(frame(KIND.QUERY_END, queryEnd(0, 0, 0, 0, 9n)));
      },
    });
    try {
      const result = await queryFind(daemon.path, '**/*.ts', { timeoutMs: 5000 });
      assert.deepEqual(result.rows, []);
      assert.equal(result.end.count, 0n);
      assert.equal(result.end.generation, 9n);
      assert.equal(result.document, null);
    } finally {
      await daemon.close();
    }
  });

  test('a connection that ends before QUERY_END applies nothing', async () => {
    const daemon = await fakeDaemon({
      generation: 9n,
      onQuery(socket, payload) {
        assert.equal(payload.readUInt8(0), 1);
        assert.equal(payload.subarray(24).toString('utf8'), '2d');
        socket.write(frame(KIND.QUERY_ENTRY, entryBytes('a.md', CHANGE_ADDED | 0x02)));
        socket.end();
      },
    });
    try {
      await assert.rejects(queryChanged(daemon.path, '2d', { timeoutMs: 5000 }),
        /daemon closed the connection before the query answer finished/);
    } finally {
      await daemon.close();
    }
  });

  test('a raw payload is sent as-is, and a too-short one is refused locally', async () => {
    const daemon = await fakeDaemon({
      generation: 9n,
      onQuery(socket, payload) {
        assert.equal(payload.readUInt8(0), 1);
        assert.equal(payload.subarray(24).toString('utf8'), '30m');
        socket.write(frame(KIND.QUERY_END, queryEnd(0, 0, 0, 0, 9n)));
      },
    });
    try {
      const result = await querySocket(daemon.path, queryPayload({ command: 1, since: '30m' }), { timeoutMs: 5000 });
      assert.equal(result.rows.length, 0);
      assert.equal(result.end.count, 0n);
      await assert.rejects(querySocket(daemon.path, Buffer.alloc(3)), /at least 24 bytes/);
    } finally {
      await daemon.close();
    }
  });

  test('an unreachable socket rejects with reachable false', async () => {
    await assert.rejects(queryMatch(socketPath('missing'), '*', { timeoutMs: 1000 }), (error) => {
      assert.equal(error.reachable, false);
      return true;
    });
  });
});

describe('START_BATCH compatibility', () => {
  test('accepts the older 16-byte START_BATCH as well as the 24-byte one', async () => {
    const shortStart = Buffer.alloc(16);
    shortStart.writeBigUInt64LE(1n, 0);
    shortStart.writeBigUInt64LE(0n, 8);
    const daemon = await fakeDaemon({
      generation: 1n,
      onSubscribe(socket) {
        socket.write(frame(KIND.START_BATCH, shortStart));
        socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('a.md', CHANGE_ADDED | 0x02)));
        socket.write(frame(KIND.END_BATCH, endBatch(1, 1, 0, 0)));
      },
    });

    try {
      const result = await replayNames(daemon.path, { timeoutMs: 5000 });
      assert.deepEqual([...result.names.keys()], ['a.md'],
        'a daemon that predates started_ns must still be readable');
      assert.equal(result.head, 1n);
    } finally {
      await daemon.close();
    }
  });
});

describe('replayNames', () => {
  test('collects additions, changes and deletions across replay batches', async () => {
    const daemon = await fakeDaemon({
      generation: 3n,
      onSubscribe(socket) {
        socket.write(frame(KIND.START_BATCH, startBatch(1, 0)));
        socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('a.md', CHANGE_ADDED | 0x02)));
        socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('dir/', CHANGE_ADDED | 0x04)));
        socket.write(frame(KIND.END_BATCH, endBatch(1, 2, 0, 0)));

        socket.write(frame(KIND.START_BATCH, startBatch(2, 1)));
        socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('b.md', CHANGE_ADDED | 0x02)));
        socket.write(frame(KIND.END_BATCH, endBatch(2, 1, 0, 0)));

        socket.write(frame(KIND.START_BATCH, startBatch(3, 2)));
        socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('a.md', CHANGE_CHANGED | 0x02)));
        socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('b.md', CHANGE_DELETED | 0x02)));
        socket.write(frame(KIND.END_BATCH, endBatch(3, 0, 1, 1)));
      },
    });

    try {
      const result = await replayNames(daemon.path, { timeoutMs: 5000 });
      assert.deepEqual([...result.names.keys()].sort(), ['a.md']);
      assert.equal(result.head, 3n);
      assert.equal(daemon.subscribes.length, 1);
      assert.equal(daemon.subscribes[0].readBigUInt64LE(0), 0n);
    } finally {
      await daemon.close();
    }
  });

  test('a baseline plus a replay applies only the batches after its generation', async () => {
    const baseline = new Map([['old.md', 0x02], ['gone.md', 0x02]]);
    const daemon = await fakeDaemon({
      generation: 2n,
      onSubscribe(socket) {
        socket.write(frame(KIND.START_BATCH, startBatch(2, 1)));
        socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('new.md', CHANGE_ADDED | 0x02)));
        socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('gone.md', CHANGE_DELETED | 0x02)));
        socket.write(frame(KIND.END_BATCH, endBatch(2, 1, 0, 1)));
      },
    });

    try {
      const result = await replayNames(daemon.path, { fromBatch: 1n, baseline, timeoutMs: 5000 });
      assert.deepEqual([...result.names.keys()].sort(), ['new.md', 'old.md']);
      assert.equal(daemon.subscribes[0].readBigUInt64LE(0), 1n);
    } finally {
      await daemon.close();
    }
  });

  test('no retained batch resolves immediately, and an ERROR carries its word', async () => {
    const empty = await fakeDaemon({ generation: 0n, onSubscribe() {} });
    try {
      assert.deepEqual(await queryNames(empty.path, { timeoutMs: 5000 }), []);
    } finally {
      await empty.close();
    }

    const refused = await fakeDaemon({
      generation: 9n,
      onSubscribe(socket) {
        socket.write(errorFrame(2, 'batch-too-old: batches start at 7'));
      },
    });
    try {
      await assert.rejects(replayNames(refused.path, { timeoutMs: 5000 }), (error) => {
        assert.equal(error.code, 'batch-too-old');
        assert.equal(error.reachable, true);
        return true;
      });
    } finally {
      await refused.close();
    }
  });

  test('an unreachable socket rejects with reachable false', async () => {
    await assert.rejects(replayNames(socketPath('missing'), { timeoutMs: 1000 }), (error) => {
      assert.equal(error.reachable, false);
      return true;
    });
  });
});

describe('namesForRoot', () => {
  test('bootstraps from the trio, then applies the replay after its generation', async () => {
    const root = publishedRoot();
    const daemon = await fakeDaemon({
      generation: 2n,
      onSubscribe(socket, payload) {
        // The trio is generation 1, so the client must ask for batches after 1
        // rather than replaying from 0.
        if (payload.readBigUInt64LE(0) === 1n) {
          socket.write(frame(KIND.START_BATCH, startBatch(2, 1)));
          socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('NEW.md', CHANGE_ADDED | 0x02)));
          socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('docs/guide.md', CHANGE_DELETED | 0x02)));
          socket.write(frame(KIND.END_BATCH, endBatch(2, 1, 0, 1)));
        } else {
          socket.write(errorFrame(2, 'batch-too-old: the baseline was not used'));
        }
      },
    });

    try {
      const configPath = configFor(root, daemon.path);
      const result = await namesForRoot(root, { configPath, include: ['*.md'] });
      assert.ok(result);
      assert.equal(result.source, 'trio+replay');
      assert.equal(result.generation, 2n);
      assert.deepEqual(result.names, ['NEW.md', 'README.md']);
      assert.equal(daemon.subscribes[0].readBigUInt64LE(0), 1n);
      assert.deepEqual(includePatterns(daemon.subscribes[0]), ['*.md']);

      // Exclude wins over include, and the trio baseline is filtered too.
      const excluded = await namesForRoot(root, { configPath, include: ['*.md'], exclude: ['NEW.md'] });
      assert.deepEqual(excluded.names, ['README.md']);
    } finally {
      await daemon.close();
    }
  });

  test('a trio-only answer is returned when the daemon head equals its generation', async () => {
    const root = publishedRoot();
    const daemon = await fakeDaemon({ generation: 1n, onSubscribe() {} });
    try {
      const configPath = configFor(root, daemon.path);
      const result = await namesForRoot(root, { configPath });
      assert.equal(result.source, 'trio');
      assert.deepEqual(result.names, ['README.md', 'docs/guide.md', 'notes.txt']);
    } finally {
      await daemon.close();
    }
  });

  test('without a trio the replay starts at 0, and an old window is a null answer', async () => {
    const root = tempDir();
    mkdirSync(join(root, '.git'));

    const replayed = await fakeDaemon({
      generation: 1n,
      onSubscribe(socket, payload) {
        assert.equal(payload.readBigUInt64LE(0), 0n);
        socket.write(frame(KIND.START_BATCH, startBatch(1, 0)));
        socket.write(frame(KIND.CHANGE_ENTRY, entryBytes('README.md', CHANGE_ADDED | 0x02)));
        socket.write(frame(KIND.END_BATCH, endBatch(1, 1, 0, 0)));
      },
    });
    try {
      const configPath = configFor(root, replayed.path);
      const result = await namesForRoot(root, { configPath });
      assert.equal(result.source, 'replay');
      assert.deepEqual(result.names, ['README.md']);
    } finally {
      await replayed.close();
    }

    const pruned = await fakeDaemon({
      generation: 9n,
      onSubscribe(socket) {
        socket.write(errorFrame(2, 'batch-too-old: batches start at 7'));
      },
    });
    try {
      const configPath = configFor(root, pruned.path);
      assert.equal(await namesForRoot(root, { configPath }), null);
    } finally {
      await pruned.close();
    }
  });

  test('include/exclude use the daemon filter semantics', async () => {
    const root = tempDir();
    mkdirSync(join(root, '.git'));
    const daemon = await fakeDaemon({
      generation: 1n,
      onSubscribe(socket) {
        socket.write(frame(KIND.START_BATCH, startBatch(1, 0)));
        for (const name of ['README.md', 'UPPER.MD', 'notes.txt', 'docs/guide.md', 'other/docs/guide.md']) {
          socket.write(frame(KIND.CHANGE_ENTRY, entryBytes(name, CHANGE_ADDED | 0x02)));
        }
        socket.write(frame(KIND.END_BATCH, endBatch(1, 5, 0, 0)));
      },
    });

    try {
      const configPath = configFor(root, daemon.path);

      // A pattern without `/` is a basename, matched at any depth. Matching is
      // case-sensitive, as git's is.
      const basename = await namesForRoot(root, { configPath, include: ['*.md'] });
      assert.deepEqual(basename.names, ['README.md', 'docs/guide.md', 'other/docs/guide.md']);

      // The character class is how a caller asks for `.md` in any case.
      const anyCase = await namesForRoot(root, { configPath, include: ['*.[mM][dD]'] });
      assert.deepEqual(anyCase.names, ['README.md', 'UPPER.MD', 'docs/guide.md', 'other/docs/guide.md']);

      // A pattern with `/` is anchored to the root.
      const anchored = await namesForRoot(root, { configPath, include: ['docs/*.md'] });
      assert.deepEqual(anchored.names, ['docs/guide.md']);

      // Exclude wins, and a `**` pattern reaches any depth.
      const excluded = await namesForRoot(root, {
        configPath,
        include: ['*.md'],
        exclude: ['**/other/**'],
      });
      assert.deepEqual(excluded.names, ['README.md', 'docs/guide.md']);
    } finally {
      await daemon.close();
    }
  });

  test('no daemon, an unreachable socket, or a baseline ahead of the daemon is null', async () => {
    assert.equal(await namesForRoot(tempDir(), { configPath: join(tempDir(), 'missing.json') }), null);

    const root = publishedRoot();
    const unreachable = await fakeDaemon({ generation: 1n, onSubscribe() {} });
    const path = unreachable.path;
    await unreachable.close();
    assert.equal(await namesForRoot(root, { configPath: configFor(root, path) }), null);

    const behind = await fakeDaemon({ generation: 0n, onSubscribe() {} });
    try {
      // The trio is generation 1; a daemon whose head is 0 cannot replay from it.
      assert.equal(await namesForRoot(root, { configPath: configFor(root, behind.path) }), null);
    } finally {
      await behind.close();
    }
  });
});
