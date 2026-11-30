/** Real Web profile, scripted model and browser: recommendations edit the draft and wait for explicit send. */
import { mkdtemp, mkdir, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { chromium } from 'playwright'
import { expect, it, onTestFinished } from 'vitest'
import type {} from '@deepseek-ai/dsh-next-prompts/types'
import type { SessionEvent } from '@deepseek-ai/dsh-session'
import type { StreamChunk } from '@deepseek-ai/dsh-llm'
import { launchWebScaffold } from './scaffold.ts'
import { connectFreshWorkspace, newEnglishPage } from './support.ts'

function response(text: string): StreamChunk[] {
  return [
    { type: 'block-start', index: 0, blockType: 'text' },
    { type: 'text-delta', index: 0, text },
    { type: 'block-end', index: 0, block: { type: 'text', text } },
    { type: 'finish', reason: { kind: 'stop' } },
  ]
}

it.each([false, true])('recovers a transient recommendation failure and waits for confirmation (mobile=%s)', async (mobile) => {
  const dir = await mkdtemp(join(tmpdir(), 'dsh-next-prompts-'))
  onTestFinished(() => rm(dir, { recursive: true, force: true }))
  const override = join(dir, 'replay.override.json')
  const prompts = ['Implement the recommended SQLite option and explain how concurrent writes preserve all data during a rolling upgrade.', 'Compare migration costs'] as const
  await writeFile(override, JSON.stringify([
    { kind: 'chunks', chunks: response('SQLite fits this local application. The alternative is a hosted database.') },
    { kind: 'chunks', chunks: [{ type: 'finish', reason: { kind: 'error', failure: { code: 'SERVER', message: 'Temporary recommendation failure' } } }] },
    { kind: 'chunks', chunks: response(JSON.stringify(prompts)) },
    { kind: 'chunks', chunks: response('Here is the implementation plan.') },
    { kind: 'chunks', chunks: response('[]') },
  ]))
  const scaffold = await launchWebScaffold({ nextPrompts: true, replayFixture: join(dir, 'override-only.jsonl'), replayOverride: override })
  onTestFinished(() => scaffold.close())
  const executablePath = process.env.DSH_PLAYWRIGHT_EXECUTABLE_PATH
  const browser = await chromium.launch(executablePath === undefined ? {} : { executablePath })
  onTestFinished(() => browser.close())
  const events: SessionEvent[] = []
  scaffold.ctx.on('session/event', (_session, event) => { events.push(event) })
  const page = mobile ? await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true,
    locale: 'en-US', userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_6 like Mac OS X) AppleWebKit/605.1.15 Version/18.6 Mobile/15E148 Safari/604.1' })
    : await newEnglishPage(browser, 900)
  await page.goto(scaffold.authenticatedUrl)
  await connectFreshWorkspace(page, scaffold.workspaceCwd, 'recommendation-test')
  const composer = page.locator('[data-composer-input][contenteditable="true"]')
  await composer.fill('Compare SQLite and a hosted database for this local application.')
  if (mobile) await page.getByRole('button', { name: 'Send message', exact: true }).tap()
  else await composer.press('Enter')
  if (mobile) {
    const group = page.getByRole('group', { name: 'Suggested next prompts' })
    await group.waitFor()
    expect(await group.getByRole('button').count()).toBe(2)
    expect(events.filter(event => event.type === 'session/next-prompts-request')).toHaveLength(2)
    await composer.fill('Keep my existing draft.')
    const suggestion = group.getByRole('button', { name: prompts[0], exact: true })
    await suggestion.tap()
    expect(await composer.innerText()).toBe(`Keep my existing draft.\n\n${prompts[0]}`)
    expect(await composer.evaluate(element => element.contains(document.activeElement))).toBe(true)
    expect(events.filter(event => event.type === 'user/message' && event.data.source.kind === 'user')).toHaveLength(1)
    await mkdir('output/playwright', { recursive: true })
    await page.screenshot({ path: 'output/playwright/next-prompts-mobile.png' })
    await page.reload()
    await group.waitFor()
    expect(await composer.innerText()).toBe(`Keep my existing draft.\n\n${prompts[0]}`)
    await page.getByRole('button', { name: 'Send message', exact: true }).tap()
    await expect.poll(() => events.filter(event => event.type === 'session/next-prompts-result').length).toBe(2)
    expect(events.filter(event => event.type === 'user/message' && event.data.source.kind === 'user')).toHaveLength(2)
    await expect.poll(() => group.count()).toBe(0)
    await page.reload()
    await expect.poll(() => group.count()).toBe(0)
    expect(events.filter(event => event.type === 'session/next-prompts-request')).toHaveLength(3)
    return
  }

  const inline = page.locator('[data-composer-placeholder] [data-composer-tab-accept]')
  await inline.waitFor()
  expect(await page.getByRole('group', { name: 'Suggested next prompts' }).count()).toBe(0)
  expect(await inline.getAttribute('data-composer-tab-accept')).toBe(prompts[0])
  expect(await inline.locator('kbd').textContent()).toBe('Press Tab to accept')
  expect(events.filter(event => event.type === 'session/next-prompts-request')).toHaveLength(2)
  await mkdir('output/playwright', { recursive: true })
  await page.screenshot({ path: 'output/playwright/next-prompts-light.png' })
  await page.emulateMedia({ colorScheme: 'dark' })
  await page.screenshot({ path: 'output/playwright/next-prompts-dark.png' })
  await page.getByRole('button', { name: 'Collapse sidebar', exact: true }).click()
  await page.setViewportSize({ width: 390, height: 844 })
  await expect.poll(() => page.getByRole('dialog', { name: 'Navigation', exact: true }).count()).toBe(0)
  await expect.poll(async () => {
    const hintBox = await inline.locator('kbd').boundingBox()
    const cardBox = await page.locator('[data-composer-card]').boundingBox()
    return hintBox !== null && cardBox !== null
      && hintBox.x >= cardBox.x
      && hintBox.x + hintBox.width <= cardBox.x + cardBox.width
  }).toBe(true)
  await page.screenshot({ path: 'output/playwright/next-prompts-narrow.png' })

  // Typing hides the inline suggestion; clearing restores it; Tab accepts without sending and keeps focus.
  await composer.click()
  await page.keyboard.type('Draft')
  await expect.poll(() => inline.count()).toBe(0)
  await page.keyboard.press('ControlOrMeta+KeyA')
  await page.keyboard.press('Backspace')
  await inline.waitFor()
  await composer.press('Tab')
  await expect.poll(() => composer.innerText()).toBe(prompts[0])
  expect(await inline.count()).toBe(0)
  expect(await composer.evaluate(element => element.contains(document.activeElement))).toBe(true)
  expect(events.filter(event => event.type === 'user/message' && event.data.source.kind === 'user')).toHaveLength(1)

  await page.reload()
  await expect.poll(() => composer.innerText()).toBe(prompts[0])
  expect(events.filter(event => event.type === 'session/next-prompts-request')).toHaveLength(2)
  await composer.press('Enter')
  await expect.poll(() => events.filter(event => event.type === 'session/next-prompts-result').length).toBe(2)
  expect(events.filter(event => event.type === 'user/message' && event.data.source.kind === 'user')).toHaveLength(2)
  await expect.poll(() => inline.count()).toBe(0)
  await page.reload()
  await expect.poll(() => inline.count()).toBe(0)
  expect(events.filter(event => event.type === 'session/next-prompts-request')).toHaveLength(3)
})
