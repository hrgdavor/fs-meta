#!/usr/bin/env bun
/**
 * Enforces AGENTS.md § 1: only the Zig engine may host a daemon.
 *
 * <p>The Java and Bun ports are clients — they connect to the Zig daemon's socket and read what it publishes. A
 * socket server, a watcher loop or a scheduler in a port would duplicate the engine and become a second watcher, so
 * this check fails the build when a port contains one.</p>
 *
 * <p>Test files are the one exception, and it is narrow: a client's test needs a peer to talk to, so a fake server in
 * `*.test.*` or under `test/` is allowed. Production code is not.</p>
 */
import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join, relative } from 'node:path'

const root = new URL('..', import.meta.url).pathname.replace(/^\/([A-Za-z]:)/, '$1')
const forbidden = [
  { pattern: /createServer\s*\(/, what: 'a socket server (createServer)' },
  { pattern: /new ServerSocket\s*\(/, what: 'a socket server (ServerSocket)' },
  { pattern: /Bun\.serve\s*\(/, what: 'an HTTP server (Bun.serve)' },
  { pattern: /\.listen\s*\(\s*path/, what: 'a listening socket' },
  { pattern: /StandardProtocolFamily\.UNIX\)\s*;?\s*[\s\S]{0,200}\.bind\s*\(/, what: 'a bound Unix socket' },
]

const scannedRoots = ['js', 'src/main/java']
const skipped = /(^|\/)(test|tests)\/|\.test\.|Test\.java$/

const offenders = []
const walk = (directory) => {
  let entries
  try {
    entries = readdirSync(directory)
  } catch {
    return
  }
  for (const entry of entries) {
    const full = join(directory, entry)
    const info = statSync(full)
    if (info.isDirectory()) {
      walk(full)
      continue
    }
    if (!/\.(mjs|js|java)$/.test(entry)) continue
    const shown = relative(root, full).replaceAll('\\', '/')
    if (skipped.test(shown)) continue
    const text = readFileSync(full, 'utf8')
    for (const rule of forbidden) {
      if (rule.pattern.test(text)) {
        offenders.push(`${shown}: ${rule.what}`)
      }
    }
  }
}

for (const directory of scannedRoots) walk(join(root, directory))

if (offenders.length > 0) {
  console.error('Only the Zig engine may host a daemon (AGENTS.md § 1); found in a port:')
  for (const offender of offenders) console.error(`  ${offender}`)
  process.exit(1)
}
console.log(`ok only the Zig engine hosts a daemon (${scannedRoots.join(', ')} contain no server)`)
