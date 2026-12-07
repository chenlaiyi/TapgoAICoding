/** Signed Desktop resources used by the native computer-use worker. */
import { release } from 'node:os'
import { join } from 'node:path'

/** Darwin 22 corresponds to macOS 13 Ventura, the minimum OS for prebuilt Cua Driver binaries. */
const MIN_DARWIN_MAJOR_FOR_CUA_WORKER = 22

/** Trusted startup values passed to the profile through the Host environment. */
export interface DesktopNativeCuaWorker {
  readonly binaryPath: string
  readonly hostBundleId: string
  readonly restoration: { readonly helperPath: string }
}

function supportsMacOSNativeCuaWorker(kernelRelease: string): boolean {
  const major = Number.parseInt(kernelRelease, 10)
  return Number.isNaN(major) || major >= MIN_DARWIN_MAJOR_FOR_CUA_WORKER
}

/**
 * Resolve the packaged macOS worker without replacing custom driver policy.
 * @param platform - Application process platform.
 * @param packaged - Whether Electron runs a packaged application.
 * @param resources - Signed application resources directory.
 * @param manifest - Installed package metadata.
 * @param environment - Login-shell environment inherited by the Host.
 * @param kernelRelease - Darwin kernel release string; defaults to the running OS.
 * @returns Worker configuration, or undefined for development, unsupported macOS versions, other platforms, or custom driver configuration.
 */
export function resolveDesktopNativeCuaWorker(
  platform: NodeJS.Platform,
  packaged: boolean,
  resources: string,
  manifest: unknown,
  environment: NodeJS.ProcessEnv,
  kernelRelease: string = release(),
): DesktopNativeCuaWorker | undefined {
  if (platform !== 'darwin' || !supportsMacOSNativeCuaWorker(kernelRelease) || !packaged
    || Object.keys(environment).some(key => key.startsWith('CUA_DRIVER_'))) return undefined
  if (manifest === null || typeof manifest !== 'object' || !('dshDesktopAppId' in manifest)
    || typeof manifest.dshDesktopAppId !== 'string' || !/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/u.test(manifest.dshDesktopAppId)) {
    throw new Error('desktop native computer use: missing or invalid packaged application identifier')
  }
  return { binaryPath: join(resources, 'runtime', 'cua-driver', 'cua-driver'), hostBundleId: manifest.dshDesktopAppId,
    restoration: { helperPath: join(resources, 'runtime', 'cua-driver', 'interaction-lease') } }
}
