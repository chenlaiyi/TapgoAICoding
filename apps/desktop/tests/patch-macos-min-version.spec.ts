/** Verify compiling macOS-12-compatible `node-addon-require-builtin` with Electron 43.9.1 support. */

import { execFileSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { afterEach, expect, it } from 'vitest'
import { matchingArchitecture } from '../scripts/native-package-builds.mjs'
import { buildMacOSRequireBuiltin, buildWindowsRequireBuiltin } from '../scripts/patch-macos-min-version.ts'

const roots: string[] = []
afterEach(() => {
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true })
})

it.skipIf(process.platform !== 'darwin')('compiles node-addon-require-builtin for macOS 12.0', { timeout: 60_000 }, async () => {
  const root = mkdtempSync(join(tmpdir(), 'dsh-macos-narb-'))
  roots.push(root)
  const arch = process.arch === 'arm64' ? 'arm64' : 'x64'
  const pkgName = `node-addon-require-builtin-darwin-${arch}`
  const destination = join(root, 'node_modules', pkgName, 'prebuilt', `darwin-${arch}-napi-v9.node`)
  mkdirSync(join(root, 'node_modules', pkgName, 'prebuilt'), { recursive: true })
  writeFileSync(destination, '')

  await buildMacOSRequireBuiltin(root, arch, join(root, 'downloads'), '12.0')

  const buildInfo = execFileSync('/usr/bin/vtool', ['-show-build', destination], { encoding: 'utf8' })
  expect(buildInfo).toMatch(/^\s*minos\s+12\.0\s*$/mu)
})

it.skipIf(process.platform !== 'win32')('compiles node-addon-require-builtin for Windows', { timeout: 120_000 }, async () => {
  const root = mkdtempSync(join(tmpdir(), 'dsh-win-narb-'))
  roots.push(root)
  const arch = process.arch === 'arm64' ? 'arm64' : 'x64'
  const pkgName = `node-addon-require-builtin-win32-${arch}-msvc`
  const destination = join(root, 'node_modules', pkgName, 'prebuilt', `win32-${arch}-msvc-napi-v9.node`)
  mkdirSync(join(root, 'node_modules', pkgName, 'prebuilt'), { recursive: true })
  writeFileSync(destination, '')

  await buildWindowsRequireBuiltin(root, arch, join(root, 'downloads'))

  expect(matchingArchitecture(readFileSync(destination), { platform: 'win32', arch })).toBe(true)
})
