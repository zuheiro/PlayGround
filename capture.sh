#!/usr/bin/env bash
set -Eeuo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CAPTURE_URL="${CAPTURE_URL:?Set CAPTURE_URL to the exact preview URL.}"
CAPTURE_DIR="${CAPTURE_DIR:?Set CAPTURE_DIR to an evidence directory outside the project.}"
RUNTIME_DIR="${RUNTIME_DIR:?RUNTIME_DIR must point to the installed preview runtime.}"
run() { /usr/bin/time -p "$@"; }

run env PROJECT_DIR="$PROJECT_DIR" CAPTURE_DIR="$CAPTURE_DIR" CAPTURE_URL="$CAPTURE_URL" node -e 'const fs=require("node:fs"),path=require("node:path");const project=path.resolve(process.env.PROJECT_DIR),out=path.resolve(process.env.CAPTURE_DIR),url=new URL(process.env.CAPTURE_URL);if(!["http:","https:"].includes(url.protocol))throw Error("CAPTURE_URL must use HTTP or HTTPS");if(out===project||out.startsWith(project+path.sep))throw Error("CAPTURE_DIR must be outside the project source tree");fs.mkdirSync(out,{recursive:true})'

run env PROJECT_DIR="$PROJECT_DIR" CAPTURE_URL="$CAPTURE_URL" CAPTURE_DIR="$CAPTURE_DIR" RUNTIME_DIR="$RUNTIME_DIR" node --input-type=module <<'NODE'
import { createRequire } from 'node:module'
import { readFileSync } from 'node:fs'
import { join, resolve, sep } from 'node:path'

const output = resolve(process.env.CAPTURE_DIR)
const project = resolve(process.env.PROJECT_DIR)
const target = process.env.CAPTURE_URL
const runtime = join(process.env.HOME, '.local/share/omgithub-playwright')
const require = createRequire(join(runtime, 'package.json'))
const transient = error => Object.assign(error, { exitCode: 75 })
let browser

try {
  const { chromium } = require('playwright')
  const configPath = join(runtime, process.platform === 'darwin' ? 'metal.json' : 'linux.json')
  const config = JSON.parse(readFileSync(configPath, 'utf8'))
  if (process.platform === 'linux') process.env.DISPLAY ||= ':' + readFileSync(join(runtime, 'display'), 'utf8').trim()
  browser = await chromium.launch({ ...config.browser.launchOptions, timeout: 30000 }).catch(transient)

  for (const [name, width, height] of [['desktop', 1280, 800], ['mobile', 390, 844]]) {
    const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 1, isMobile: name === 'mobile', hasTouch: name === 'mobile' }).catch(transient)
    page.setDefaultTimeout(20000)
    const faults = []
    page.on('pageerror', error => faults.push(`page error: ${error.message}`))
    page.on('response', response => {
      try {
        if (response.status() >= 400 && new URL(response.url()).origin === new URL(target).origin) {
          faults.push(`HTTP ${response.status()} for ${response.url()}`)
        }
      } catch {}
    })

    let response
    try { response = await page.goto(target, { waitUntil: 'load', timeout: 45000 }) }
    catch (error) { throw transient(error) }
    if (!response?.ok()) {
      const status = response?.status()
      throw Object.assign(new Error(`Preview returned HTTP ${status ?? 'no response'}: ${target}`), {
        exitCode: !status || [408, 429, 500, 502, 503, 504].includes(status) ? 75 : 1,
      })
    }

    // Missing visible game content is an application/rendering defect, not a tunnel retry.
    const canvas = page.locator('#game')
    await canvas.waitFor({ state: 'visible', timeout: 15000 })
    await page.waitForFunction(() => document.fonts.status === 'loaded', { timeout: 10000 })
    const start = page.getByRole('button', { name: 'START', exact: true })
    if (await start.isVisible().catch(() => false)) await start.click()
    await page.waitForFunction(() => {
      const canvas = document.querySelector('#game')
      if (!canvas || canvas.width < 2 || canvas.height < 2) return false
      const context = canvas.getContext('2d')
      if (!context) return false
      const image = context.getImageData(0, 0, canvas.width, canvas.height).data
      const colors = new Set()
      for (let i = 0; i < image.length; i += 4 * 160) colors.add(`${image[i]},${image[i + 1]},${image[i + 2]}`)
      return colors.size > 5
    }, { timeout: 10000 })
    await page.waitForTimeout(600)
    await page.screenshot({ path: join(output, `final-${name}.png`), fullPage: false, timeout: 30000 }).catch(error => {
      if (error.name === 'TimeoutError' || !browser.isConnected()) throw transient(error)
      throw error
    })
    await page.close()
    console.log(`Captured ${name} (${width}x${height}) from ${target}`)
    if (faults.length) throw new Error(`Rendered app errors: ${faults.join('; ')}`)
  }
} catch (error) {
  console.error(error)
  process.exitCode = error.exitCode || 1
} finally {
  if (browser) await browser.close().catch(error => { console.error(error); process.exitCode ||= 75 })
}
NODE
