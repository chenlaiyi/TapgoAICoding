/** Build the signed-app-only native observation and restoration executable. */
import { execFile } from 'node:child_process'
import { mkdir } from 'node:fs/promises'
import { join } from 'node:path'
import { promisify } from 'node:util'
import { fileURLToPath } from 'node:url'

/**
 * Compile a native helper matching the target Desktop architecture and minimum macOS version.
 * @param destination - Runtime directory signed before the parent application.
 * @param arch - Target CPU, independent of the build host.
 * @param minimumVersion - Minimum macOS version declared by Electron.
 * @returns After compilation and permission-free decision checks complete.
 */
export async function prepareInteractionHelper(
  destination: string,
  arch: 'arm64' | 'x64',
  minimumVersion = '12.0',
): Promise<void> {
  if (!/^\d+\.\d+(?:\.\d+)?$/u.test(minimumVersion)) {
    throw new Error('desktop interaction helper: a valid macOS minimum version is required')
  }
  await mkdir(destination, { recursive: true })
  const binary = join(destination, 'interaction-lease')
  const cpu = arch === 'x64' ? 'x86_64' : 'arm64'
  const target = `${cpu}-apple-macos${minimumVersion}`
  await promisify(execFile)('/usr/bin/swiftc', ['-O', '-parse-as-library', '-target', target,
    fileURLToPath(new URL('../native/InteractionLease.swift', import.meta.url)),
    fileURLToPath(new URL('../native/InteractionInput.swift', import.meta.url)),
    fileURLToPath(new URL('../native/InteractionFocus.swift', import.meta.url)), '-o', binary])
  await promisify(execFile)(binary, ['--self-test'])
}
