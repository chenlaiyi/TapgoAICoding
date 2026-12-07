/** Build macOS-12-compatible `node-addon-require-builtin` native addons supporting Electron 43.9.1. */

import { execFileSync } from 'node:child_process'
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { x as extractTar } from 'tar'
import { downloadPrimaryRuntimeAsset } from '../../../scripts/primary-runtime/prepare.ts'

const NARB_COMMIT = 'a58d3599a2e551d7d706d1ff796c9fd4bbaff63c'
const NARB_ARCHIVE_URL = `https://codeload.github.com/deepseek-ai/dsh-node-addon-require-builtin/tar.gz/${NARB_COMMIT}`
const NARB_ARCHIVE_SHA256 = '286616f15e4f12013988e45ad27a69b4968a9f059c8bd351e412505230577948'

const NODE_ADDON_API_URL = 'https://registry.npmjs.org/node-addon-api/-/node-addon-api-8.9.2.tgz'
const NODE_ADDON_API_SHA256 = '4cd65698541b19a33f798f1dc25c02c6ed1c9d7749b8824b1a1ccecdd197c8ea'

const NARB_NAPI_SOURCES = [
  'src/node_api_addon.cc',
  'src/debug_trace.cc',
  'src/native_types.cc',
  'src/runtime_symbol.cc',
  'src/runtime_context/helper.cc',
  'src/runtime_context/platform.cc',
  'src/runtime_context/darwin_arm64.cc',
  'src/runtime_context/darwin_x64.cc',
  'src/runtime_context/linux_arm64.cc',
  'src/runtime_context/linux_x64.cc',
  'src/runtime_context/win32_arm64.cc',
  'src/runtime_context/win32_ia32.cc',
  'src/runtime_context/win32_x64.cc',
  'src/runtime_context/embedder_data.cc',
  'src/runtime_context/runtime_profile.cc',
  'src/runtime_context/runtime_profile_napi.cc',
  'src/runtime_compat_napi.cc',
  'src/runtime_probe/helper.cc',
  'src/runtime_probe/platform.cc',
  'src/runtime_probe/getter_decoder.cc',
  'src/runtime_probe/posix.cc',
  'src/runtime_probe/win32_common.cc',
  'src/runtime_probe/darwin_arm64.cc',
  'src/runtime_probe/darwin_x64.cc',
  'src/runtime_probe/linux_arm64.cc',
  'src/runtime_probe/linux_x64.cc',
  'src/runtime_probe/win32_arm64.cc',
  'src/runtime_probe/win32_ia32.cc',
  'src/runtime_probe/win32_x64.cc',
  'src/require_builtin_probe.cc',
] as const

const EXTRA_ELECTRON_PROFILES = `    {"43.8.13", 24, 22, 3, "15.0.245.31-electron.0",
     "electron-43.8 tagged default=0"},
    {"43.9.1", 24, 23, 0, "15.0.245.31-electron.0",
     "electron-43.9 tagged default=0"},`

function patchElectronProfiles(profileSourcePath: string): void {
  const source = readFileSync(profileSourcePath, 'utf8')
  const countTarget = 'constexpr std::array<ElectronProfileSpec, 4> kElectronProfiles = {{'
  const entryTarget = '    {"43.0.0", 24, 17, 0, "15.0.245.13-electron.0",\n     "electron-43 tagged default=0"},'
  if (!source.includes(countTarget) || !source.includes(entryTarget)) {
    throw new Error('desktop runtime: pinned dsh-node-addon-require-builtin runtime_profile.cc changed')
  }
  const patched = source
    .replace(countTarget, 'constexpr std::array<ElectronProfileSpec, 6> kElectronProfiles = {{')
    .replace(entryTarget, `${entryTarget}\n${EXTRA_ELECTRON_PROFILES}`)
  writeFileSync(profileSourcePath, patched, 'utf8')
}

function readMachOMinOS(path: string): string {
  const output = execFileSync('/usr/bin/vtool', ['-show-build', path], { encoding: 'utf8' })
  const minos = /^\s*minos\s+(\d+\.\d+(?:\.\d+)?)\s*$/mu.exec(output)?.[1]
  if (minos === undefined) {
    throw new Error(`desktop runtime: unable to read Mach-O minos for ${path}`)
  }
  return minos
}

/**
 * Compile `node-addon-require-builtin` from pinned upstream sources with `-mmacosx-version-min=12.0`
 * and Electron 43.9.1 fingerprint support, replacing the upstream macOS-15-only prebuilt binary.
 * @param runtimeRoot - Materialized Desktop DSH runtime directory.
 * @param arch - Target macOS CPU architecture.
 * @param cacheDirectory - SHA-256 download cache directory.
 * @param minimumVersion - Target minimum macOS deployment version (default `12.0`).
 * @returns Resolves once the replacement binary is compiled and verified.
 */
export async function buildMacOSRequireBuiltin(
  runtimeRoot: string,
  arch: 'arm64' | 'x64',
  cacheDirectory: string,
  minimumVersion = '12.0',
): Promise<void> {
  if (process.platform !== 'darwin') return
  if (!/^\d+\.\d+(?:\.\d+)?$/u.test(minimumVersion)) {
    throw new Error(`desktop runtime: invalid macOS minimum version ${minimumVersion}`)
  }
  const destination = join(
    runtimeRoot,
    'node_modules',
    `node-addon-require-builtin-darwin-${arch}`,
    'prebuilt',
    `darwin-${arch}-napi-v9.node`,
  )
  if (!existsSync(destination)) {
    throw new Error(`desktop runtime: missing prebuilt binary ${destination}`)
  }
  const nodeApiHeaders = join(dirname(createRequire(import.meta.url).resolve('node-api-headers/package.json')), 'include')
  const nodeInclude = resolve(dirname(process.execPath), '..', 'include', 'node')
  const includeFlags = [`-I${nodeApiHeaders}`, ...(existsSync(nodeInclude) ? [`-I${nodeInclude}`] : [])]
  const [narbArchive, nodeAddonApiArchive] = await Promise.all([
    downloadPrimaryRuntimeAsset(NARB_ARCHIVE_URL, NARB_ARCHIVE_SHA256, cacheDirectory),
    downloadPrimaryRuntimeAsset(NODE_ADDON_API_URL, NODE_ADDON_API_SHA256, cacheDirectory),
  ])
  const staging = mkdtempSync(join(tmpdir(), 'dsh-narb-build-'))
  try {
    const narbRoot = join(staging, 'narb')
    const nodeAddonApiRoot = join(staging, 'node-addon-api')
    mkdirSync(narbRoot, { recursive: true })
    mkdirSync(nodeAddonApiRoot, { recursive: true })
    await extractTar({ file: narbArchive, cwd: narbRoot, strip: 1 })
    await extractTar({ file: nodeAddonApiArchive, cwd: nodeAddonApiRoot, strip: 1 })
    const nativeRoot = join(narbRoot, 'packages', 'native')
    patchElectronProfiles(join(nativeRoot, 'src', 'runtime_context', 'runtime_profile.cc'))
    const output = join(staging, `darwin-${arch}-napi-v9.node`)
    const cpu = arch === 'x64' ? 'x86_64' : 'arm64'
    execFileSync('clang++', [
      '-arch', cpu,
      `-mmacosx-version-min=${minimumVersion}`,
      '-std=c++17',
      '-O2',
      '-fPIC',
      '-fno-exceptions',
      '-fvisibility=hidden',
      '-Wall',
      '-Wextra',
      '-Wno-unused-parameter',
      '-Wno-cast-function-type-mismatch',
      '-DNAPI_VERSION=9',
      '-DNODE_ADDON_API_DISABLE_CPP_EXCEPTIONS',
      '-DNARB_BACKEND=1',
      '-DNARB_PRODUCT=1',
      ...includeFlags,
      `-I${nodeAddonApiRoot}`,
      '-shared',
      '-undefined', 'dynamic_lookup',
      ...NARB_NAPI_SOURCES.map(source => join(nativeRoot, source)),
      '-o', output,
    ], { stdio: 'inherit' })
    execFileSync('/usr/bin/codesign', ['--force', '--sign', '-', output], { stdio: 'inherit' })
    const builtMinOS = readMachOMinOS(output)
    if (builtMinOS !== minimumVersion) {
      throw new Error(`desktop runtime: expected minos ${minimumVersion} for ${output}, found ${builtMinOS}`)
    }
    copyFileSync(output, destination)
  } finally {
    rmSync(staging, { recursive: true, force: true })
  }
}
