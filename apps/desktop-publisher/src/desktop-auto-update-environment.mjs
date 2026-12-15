/** Resolve the Desktop auto-update channel and its Tencent COS destination. */

import { valid } from 'semver'

/** Environment variable that selects the Desktop update deployment. */
export const DESKTOP_AUTO_UPDATE_ENV = 'DSH_DESKTOP_AUTO_UPDATE_ENV'

/**
 * Resolve the channel embedded in the installer; omitted local settings default to stable.
 * @param {NodeJS.ProcessEnv} env Packaging or upload settings.
 * @returns {'nightly' | 'stable' | 'develop'} Validated channel.
 */
export function resolveDesktopUpdateChannel(env) {
  const channel = env.DSH_DESKTOP_UPDATE_CHANNEL || 'stable'
  if (channel !== 'nightly' && channel !== 'stable' && channel !== 'develop') throw new Error('desktop auto-update: invalid update channel')
  return channel
}

const UPDATE_ENVIRONMENTS = {
  test: {
    originEnvName: 'DOWNLOAD_TEST_ORIGIN',
    fixedOrigin: undefined,
    bucketEnvName: 'DOWNLOAD_TEST_COS_BUCKET',
    secretIdEnvName: 'DOWNLOAD_TEST_COS_SECRET_ID',
    secretKeyEnvName: 'DOWNLOAD_TEST_COS_SECRET_KEY',
  },
  production: {
    fixedOrigin: 'https://download.deepseek.com',
    originEnvName: 'DOWNLOAD_PROD_ORIGIN',
    bucketEnvName: 'DOWNLOAD_PROD_COS_BUCKET',
    secretIdEnvName: 'DOWNLOAD_PROD_COS_SECRET_ID',
    secretKeyEnvName: 'DOWNLOAD_PROD_COS_SECRET_KEY',
  },
}

const UPDATE_TARGETS = new Set(['mac-arm64', 'mac-x64', 'win-x64'])

/**
 * Name the fixed installer object shared by uploading and cache refresh.
 * @param {'mac-arm64' | 'mac-x64' | 'win-x64'} target Supported Desktop target.
 * @returns {string} Fixed download filename.
 */
export function desktopLatestInstallerFilename(target) {
  if (!UPDATE_TARGETS.has(target)) throw new Error(`desktop upload: unsupported target ${target}`)
  const windows = target === 'win-x64'
  return `dsh-latest-${windows ? 'windows' : 'macos'}-${target === 'mac-arm64' ? 'arm64' : 'x64'}.${windows ? 'exe' : 'dmg'}`
}

/**
 * Resolve the production website installer URL shared by approval, upload and purge.
 * @param {'mac-arm64' | 'mac-x64' | 'win-x64'} target Supported Desktop target.
 * @returns {string} Fixed production download URL.
 */
export function desktopWebsiteInstallerUrl(target) {
  return `${UPDATE_ENVIRONMENTS.production.fixedOrigin}/desktop/${desktopLatestInstallerFilename(target)}`
}

/**
 * Resolve the update deployment, defaulting local release work to test.
 * @param {NodeJS.ProcessEnv} env - Packaging or upload environment.
 * @returns {'test' | 'production'} Validated deployment name.
 */
export function resolveDesktopAutoUpdateEnvironment(env) {
  const value = env[DESKTOP_AUTO_UPDATE_ENV]?.trim() || 'test'
  if (value !== 'test' && value !== 'production') {
    throw new Error(`desktop auto-update: ${DESKTOP_AUTO_UPDATE_ENV} must be "test" or "production"`)
  }
  return value
}

/**
 * Resolve one supported platform and architecture to its update directory.
 * @param {NodeJS.Platform} platform - Target Node.js platform.
 * @param {string} arch - Target Node.js architecture.
 * @returns {'mac-arm64' | 'mac-x64' | 'win-x64' | 'linux-x64'} Update target directory.
 */
export function resolveDesktopAutoUpdateTarget(platform, arch) {
  const os = platform === 'darwin' ? 'mac' : platform === 'win32' ? 'win' : platform
  const target = `${os}-${arch}`
  if (target !== 'linux-x64' && !UPDATE_TARGETS.has(target)) {
    throw new Error(`desktop auto-update: unsupported target ${target}`)
  }
  return target
}

/**
 * Return the local completion record filename for one packaged target.
 * @param {'mac-arm64' | 'mac-x64' | 'win-x64' | 'linux-x64'} target - Supported release target.
 * @returns {string} Filename stored beside electron-builder artifacts.
 */
export function desktopBuildRecordFilename(target) {
  if (target !== 'linux-x64' && !UPDATE_TARGETS.has(target)) {
    throw new Error(`desktop auto-update: unsupported target ${target}`)
  }
  return `${target}-release.json`
}

/**
 * Return the electron-builder channel metadata filename for an application version.
 * @param {string} version - Desktop semantic version.
 * @param {NodeJS.Platform} platform - Target platform.
 * @param {'nightly' | 'stable' | 'develop'} channel - Selected channel; omitted means stable.
 * @returns {string} Channel metadata filename emitted for the target.
 */
export function desktopUpdateMetadataFilename(version, platform, channel = 'stable') {
  if (valid(version) === null) {
    throw new Error(`desktop auto-update: invalid Desktop version ${JSON.stringify(version)}`)
  }
  if (platform !== 'darwin' && platform !== 'win32' && platform !== 'linux') {
    throw new Error(`desktop auto-update: unsupported metadata platform ${platform}`)
  }
  resolveDesktopUpdateChannel({ DSH_DESKTOP_UPDATE_CHANNEL: channel })
  return `${channel}${{ darwin: '-mac', linux: '-linux', win32: '' }[platform]}.yml`
}

/**
 * Read one required release setting without accepting whitespace-only values.
 * @param {NodeJS.ProcessEnv} env - Packaging or upload environment.
 * @param {string} name - Environment variable to read.
 * @returns {string} Trimmed setting.
 */
export function requiredEnvironmentValue(env, name) {
  const value = env[name]?.trim()
  if (value === undefined || value === '') {
    throw new Error(`desktop auto-update: ${name} must be set to a non-empty value`)
  }
  return value
}

/**
 * Normalize an HTTPS origin and reject paths or credentials.
 * @param {string} value - Candidate origin.
 * @param {string} name - Environment variable used in diagnostics.
 * @returns {string} Normalized HTTPS origin without a trailing slash.
 */
function httpsOrigin(value, name) {
  let parsed
  try {
    parsed = new URL(value)
  }
  catch {
    throw new Error(`desktop auto-update: ${name} must be an absolute HTTPS origin`)
  }
  if (parsed.protocol !== 'https:'
    || parsed.username !== ''
    || parsed.password !== ''
    || parsed.pathname !== '/'
    || parsed.search !== ''
    || parsed.hash !== '') {
    throw new Error(`desktop auto-update: ${name} must be an absolute HTTPS origin without a path, credentials, query, or fragment`)
  }
  return parsed.origin
}

/**
 * Normalize a stable HTTPS directory that serves electron-updater metadata and archives.
 * @param {string} value - Feed directory.
 * @param {string} name - Environment variable used in diagnostics.
 * @returns {string} Directory URL with one trailing slash.
 */
function httpsFeedDirectory(value, name) {
  let parsed
  try { parsed = new URL(value) }
  catch { throw new Error(`desktop auto-update: ${name} must be an absolute HTTPS directory URL`) }
  if (parsed.protocol !== 'https:' || parsed.username !== '' || parsed.password !== ''
    || parsed.search !== '' || parsed.hash !== '' || parsed.pathname === '/') {
    throw new Error(`desktop auto-update: ${name} must be an HTTPS directory URL without credentials, query, or fragment`)
  }
  return `${parsed.origin}${parsed.pathname.replace(/\/+$/u, '')}/`
}

function targetProductionFeedEnvName(target) {
  return `DOWNLOAD_PROD_FEED_URL_${target.toUpperCase().replace('-', '_')}`
}

function resolveProductionFeedSetting(env, target) {
  const targetName = targetProductionFeedEnvName(target)
  const targetValue = env[targetName]?.trim()
  if (targetValue !== undefined && targetValue !== '') return { name: targetName, value: targetValue }
  const sharedValue = env.DOWNLOAD_PROD_FEED_URL?.trim()
  if (sharedValue !== undefined && sharedValue !== '') return { name: 'DOWNLOAD_PROD_FEED_URL', value: sharedValue }
  return undefined
}

/**
 * Resolve the public updater URL and object prefixes for one release target.
 *
 * Production uses the fixed DeepSeek download origin, accepts `DOWNLOAD_PROD_ORIGIN` as a Tapgo compatibility
 * override, and switches to a stable release-asset directory when `DOWNLOAD_PROD_FEED_URL` or its target-specific
 * variant (`DOWNLOAD_PROD_FEED_URL_MAC_X64`, etc.) is set.
 * @param {NodeJS.ProcessEnv} env - Packaging or upload environment.
 * @param {NodeJS.Platform} platform - Target Node.js platform.
 * @param {string} arch - Target Node.js architecture.
 * @returns {{ environment: 'test' | 'production', channel: 'nightly' | 'stable' | 'develop', target: 'mac-arm64' | 'mac-x64' | 'win-x64' | 'linux-x64', origin: string, publicUrl: string, keyPrefix: string, binaryKeyPrefix: string }} Resolved updater configuration.
 * @throws {Error} When the selected deployment has no valid HTTPS origin, a release-asset feed is misconfigured, or the test deployment lacks a 32-character lowercase hexadecimal release ID.
 */
export function resolveDesktopAutoUpdateConfig(env, platform, arch) {
  const channel = resolveDesktopUpdateChannel(env)
  const environment = resolveDesktopAutoUpdateEnvironment(env)
  const target = resolveDesktopAutoUpdateTarget(platform, arch)
  const deployment = UPDATE_ENVIRONMENTS[environment]
  const releaseFeed = resolveProductionFeedSetting(env, target)
  if (releaseFeed !== undefined) {
    if (environment !== 'production' || env.DOWNLOAD_PROD_ORIGIN?.trim()) {
      throw new Error(`desktop auto-update: ${releaseFeed.name} requires production without DOWNLOAD_PROD_ORIGIN`)
    }
    const publicUrl = httpsFeedDirectory(releaseFeed.value, releaseFeed.name)
    return { environment, channel, target, origin: new URL(publicUrl).origin,
      keyPrefix: `dsh-desk/feeds/${target}`, binaryKeyPrefix: `dsh-desk/bin/${target}`, publicUrl }
  }
  const { fixedOrigin, originEnvName } = deployment
  const originOverride = originEnvName === undefined ? undefined : env[originEnvName]?.trim()
  let origin = fixedOrigin
  if (originOverride !== undefined && originOverride !== '') {
    origin = httpsOrigin(originOverride, originEnvName)
  }
  else if (origin === undefined) {
    if (originEnvName === undefined) throw new Error('desktop auto-update: selected deployment has no origin')
    origin = httpsOrigin(requiredEnvironmentValue(env, originEnvName), originEnvName)
  }
  let releasePrefix = 'dsh-desk'
  if (environment === 'test') {
    const releaseId = requiredEnvironmentValue(env, 'DOWNLOAD_TEST_RELEASE_ID')
    if (!/^[a-f0-9]{32}$/u.test(releaseId)) {
      throw new Error('desktop auto-update: DOWNLOAD_TEST_RELEASE_ID must contain 32 lowercase hexadecimal characters')
    }
    releasePrefix += `/${releaseId}`
  }
  const keyPrefix = `${releasePrefix}/feeds/${target}`
  return {
    environment,
    channel,
    target,
    origin,
    keyPrefix,
    binaryKeyPrefix: `${releasePrefix}/bin/${target}${channel === 'nightly' ? '' : `/${channel}`}`,
    publicUrl: `${origin}/${keyPrefix}/`,
  }
}

/**
 * Resolve the public updater URL and private COS destination for one upload target.
 * @param {NodeJS.ProcessEnv} env - Upload environment.
 * @param {NodeJS.Platform} platform - Target Node.js platform.
 * @param {string} arch - Target Node.js architecture.
 * @returns {{ environment: 'test' | 'production', channel: 'nightly' | 'stable' | 'develop', target: 'mac-arm64' | 'mac-x64' | 'win-x64' | 'linux-x64', origin: string, publicUrl: string, keyPrefix: string, binaryKeyPrefix: string, bucket: string, secretIdEnvName: string, secretKeyEnvName: string }} Resolved upload configuration.
 * @throws {Error} When the selected deployment lacks a bucket or valid updater configuration.
 */
export function resolveDesktopUploadConfig(env, platform, arch) {
  const target = resolveDesktopAutoUpdateTarget(platform, arch)
  if (resolveProductionFeedSetting(env, target) !== undefined) {
    throw new Error('desktop auto-update: release-asset feeds require publication through the release host')
  }
  const update = resolveDesktopAutoUpdateConfig(env, platform, arch)
  if (update.target === 'linux-x64' && (update.channel !== 'nightly' || update.environment !== 'test')) throw /* plain-error: The packaging CLI reports invalid publication settings and exits. */ new Error(`desktop upload: unsupported target ${update.target} outside the test nightly feed`)
  const deployment = UPDATE_ENVIRONMENTS[update.environment]
  return {
    ...update,
    bucket: requiredEnvironmentValue(env, deployment.bucketEnvName),
    secretIdEnvName: deployment.secretIdEnvName,
    secretKeyEnvName: deployment.secretKeyEnvName,
  }
}
