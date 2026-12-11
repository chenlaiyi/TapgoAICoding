/** Build macOS-12 and Windows `node-addon-require-builtin` native addons supporting Electron 43.9.1. */

import { execFileSync } from 'node:child_process'
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { basename, dirname, join, resolve } from 'node:path'
import { x as extractTar } from 'tar'
import { downloadPrimaryRuntimeAsset } from '../../../scripts/primary-runtime/prepare.ts'
import { matchingArchitecture, nativeBuildEnvironment } from './native-package-builds.mjs'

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

async function stageRequireBuiltinSources(
  staging: string,
  cacheDirectory: string,
): Promise<{ nativeRoot: string; nodeAddonApiRoot: string }> {
  const [narbArchive, nodeAddonApiArchive] = await Promise.all([
    downloadPrimaryRuntimeAsset(NARB_ARCHIVE_URL, NARB_ARCHIVE_SHA256, cacheDirectory),
    downloadPrimaryRuntimeAsset(NODE_ADDON_API_URL, NODE_ADDON_API_SHA256, cacheDirectory),
  ])
  const narbRoot = join(staging, 'narb')
  const nodeAddonApiRoot = join(staging, 'node-addon-api')
  mkdirSync(narbRoot, { recursive: true })
  mkdirSync(nodeAddonApiRoot, { recursive: true })
  await extractTar({ file: narbArchive, cwd: narbRoot, strip: 1 })
  await extractTar({ file: nodeAddonApiArchive, cwd: nodeAddonApiRoot, strip: 1 })
  const nativeRoot = join(narbRoot, 'packages', 'native')
  patchElectronProfiles(join(nativeRoot, 'src', 'runtime_context', 'runtime_profile.cc'))
  return { nativeRoot, nodeAddonApiRoot }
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
  const staging = mkdtempSync(join(tmpdir(), 'dsh-narb-build-'))
  try {
    const { nativeRoot, nodeAddonApiRoot } = await stageRequireBuiltinSources(staging, cacheDirectory)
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

/**
 * Compile `node-addon-require-builtin` from pinned upstream sources on Windows with MSVC and
 * Electron 43.9.1 fingerprint support, replacing the upstream prebuilt binary.
 * @param runtimeRoot - Materialized Desktop DSH runtime directory.
 * @param arch - Target Windows CPU architecture.
 * @param cacheDirectory - SHA-256 download cache directory.
 * @returns Resolves once the replacement binary is compiled, architecture-checked, and installed.
 */
export async function buildWindowsRequireBuiltin(
  runtimeRoot: string,
  arch: 'arm64' | 'x64',
  cacheDirectory: string,
): Promise<void> {
  if (process.platform !== 'win32') return
  const destination = join(
    runtimeRoot,
    'node_modules',
    `node-addon-require-builtin-win32-${arch}-msvc`,
    'prebuilt',
    `win32-${arch}-msvc-napi-v9.node`,
  )
  if (!existsSync(destination)) {
    throw new Error(`desktop runtime: missing prebuilt binary ${destination}`)
  }
  const environment = nativeBuildEnvironment(arch)
  const headers = environment.DSH_NODE_API_HEADERS
    ?? dirname(createRequire(import.meta.url).resolve('node-api-headers/package.json'))
  const delayLoadSource = resolve(import.meta.dirname, '..', 'native', 'shared-texture', 'win-delay-load.cc')
  const staging = mkdtempSync(join(tmpdir(), 'dsh-narb-win-build-'))
  try {
    const { nativeRoot, nodeAddonApiRoot } = await stageRequireBuiltinSources(staging, cacheDirectory)
    const library = join(staging, 'node.lib')
    execFileSync('lib.exe', [
      '/nologo',
      `/def:${join(headers, 'def', 'node_api.def')}`,
      '/name:node.exe',
      `/machine:${arch}`,
      `/out:${library}`,
    ], { stdio: 'inherit', env: environment, windowsHide: true })
    // Sources in src/runtime_context and src/runtime_probe share basenames (e.g. helper.cc, platform.cc);
    // compile each directory group into its own object folder so MSVC does not overwrite outputs.
    const groups = new Map<string, string[]>()
    for (const source of NARB_NAPI_SOURCES) {
      const directory = dirname(source)
      const list = groups.get(directory) ?? []
      list.push(source)
      groups.set(directory, list)
    }
    const stubInclude = join(staging, 'include')
    mkdirSync(stubInclude, { recursive: true })
    // native_types.cc includes <node_version.h> unconditionally, though NARB_BACKEND=1 (N-API) does not read any macro from it.
    writeFileSync(join(stubInclude, 'node_version.h'), '#pragma once\n')
    const commonCompileFlags = [
      '/nologo', '/c', '/O2', '/EHsc', '/MD', '/std:c++17',
      `/I${join(headers, 'include')}`,
      `/I${nodeAddonApiRoot}`,
      `/I${stubInclude}`,
      '/DNAPI_VERSION=9',
      '/DNODE_ADDON_API_DISABLE_CPP_EXCEPTIONS',
      '/DNARB_BACKEND=1',
      '/DNARB_PRODUCT=1',
    ]
    const objectFiles: string[] = []
    for (const [directory, sources] of groups) {
      const objDir = join(staging, 'obj', directory.replaceAll('/', '-'))
      mkdirSync(objDir, { recursive: true })
      execFileSync('cl.exe', [
        ...commonCompileFlags,
        `/Fo${objDir}\\`,
        ...sources.map(source => join(nativeRoot, source)),
      ], { stdio: 'inherit', env: environment, windowsHide: true })
      for (const source of sources) {
        objectFiles.push(join(objDir, `${basename(source, '.cc')}.obj`))
      }
    }
    const delayObjDir = join(staging, 'obj', 'delay')
    mkdirSync(delayObjDir, { recursive: true })
    execFileSync('cl.exe', [
      '/nologo', '/c', '/O2', '/EHsc', '/MD', '/std:c++17',
      `/Fo${delayObjDir}\\`,
      delayLoadSource,
    ], { stdio: 'inherit', env: environment, windowsHide: true })
    objectFiles.push(join(delayObjDir, 'win-delay-load.obj'))

    const output = join(staging, `win32-${arch}-msvc-napi-v9.node`)
    execFileSync('cl.exe', [
      '/nologo', '/LD', '/MD',
      ...objectFiles,
      '/link',
      '/DELAYLOAD:node.exe',
      'delayimp.lib',
      library,
      `/IMPLIB:${join(staging, 'require_builtin.lib')}`,
      `/OUT:${output}`,
    ], { stdio: 'inherit', env: environment, windowsHide: true })
    if (!matchingArchitecture(readFileSync(output), { platform: 'win32', arch })) {
      throw new Error(`desktop runtime: compiled ${output} does not match win32-${arch}`)
    }
    copyFileSync(output, destination)
  } finally {
    rmSync(staging, { recursive: true, force: true })
  }
}
