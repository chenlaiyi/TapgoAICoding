/** Packaged worker selection preserves custom native driver policy. */
import { expect, it } from 'vitest'
import { resolveDesktopNativeCuaWorker } from '../src/native-cua-worker.ts'

it('selects the signed packaged resource using the installed application identity', () => {
  expect(resolveDesktopNativeCuaWorker('darwin', true, '/App/Resources', { dshDesktopAppId: 'com.example.desktop' }, {}, '22.0.0'))
    .toEqual({ binaryPath: '/App/Resources/runtime/cua-driver/cua-driver', hostBundleId: 'com.example.desktop', restoration: { helperPath: '/App/Resources/runtime/cua-driver/interaction-lease' } })
})

it.each([
  ['win32', true, {}, '10.0.0'],
  ['darwin', false, {}, '24.0.0'],
  ['darwin', true, { CUA_DRIVER_PERMISSION_MODE: 'bounded' }, '24.0.0'],
  ['darwin', true, {}, '21.6.0'],
] as const)('keeps the existing runtime for %s packaged=%s environment=%j release=%s', (platform, packaged, environment, kernelRelease) => {
  expect(resolveDesktopNativeCuaWorker(platform, packaged, '/App/Resources', {}, environment, kernelRelease)).toBeUndefined()
})

it.each([{}, { dshDesktopAppId: '' }, { dshDesktopAppId: 'invalid/id' }])('rejects invalid packaged identity %j', (manifest) => {
  expect(() => resolveDesktopNativeCuaWorker('darwin', true, '/App/Resources', manifest, {}, '22.0.0')).toThrow('application identifier')
})
