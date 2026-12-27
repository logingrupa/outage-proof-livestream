// Watches one running dashboard and takes a PNG when each state really appears:
//   node scripts/captureDashboardRun.mjs <dashboard url> <output directory>
// One browser session for the whole run, because the page itself collects the speed graph.
// Started by tools/capture-dashboard-shots.ps1, which causes the states.
import { writeFileSync } from 'node:fs'
import path from 'node:path'
import { withHeadlessSession } from './checks/_headlessSession.mjs'

const VIEWPORT = { width: 840, height: 1400, deviceScaleFactor: 2, mobile: false }
const POLL_MILLISECONDS = 200
const STATE_TIMEOUT_MILLISECONDS = 15 * 60_000

// In the order in which the run produces them. `sections` is how many of the page's bands,
// counted from the top, belong in the picture.
const SHOTS = [
  { name: 'streaming', headline: 'YouTube is OK', minimumUnsent: 0, sections: 3 },
  { name: 'internet-down', headline: 'Internet is down', minimumUnsent: 65, sections: 4 },
  { name: 'catching-up', headline: 'Internet is back', minimumUnsent: 0, sections: 4, delaySeconds: 25 },
  { name: 'finished', headline: 'Finished. Everything was sent and played.', minimumUnsent: 0, sections: 2 },
]

const READ_PAGE = `(() => {
  const clock = document.querySelector('#tape-waiting strong').textContent
  const [minutes, seconds] = clock ? clock.split(':').map(Number) : [0, 0]
  return { headline: document.querySelector('#headline').textContent, unsent: minutes * 60 + seconds }
})()`

const wait = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds))

async function waitForShot(session, shot) {
  const deadline = Date.now() + STATE_TIMEOUT_MILLISECONDS
  for (;;) {
    const page = await session.evaluate(READ_PAGE)
    if (page.headline.startsWith(shot.headline) && page.unsent >= shot.minimumUnsent) return
    if (Date.now() > deadline) throw new Error(`"${shot.headline}" never appeared; the page says "${page.headline}"`)
    await wait(POLL_MILLISECONDS)
  }
}

// Centres of the things a hotspot can point at, in percent of the picture.
function readAnchors(sections) {
  return `(() => {
    const bands = [...document.querySelectorAll('.band')].slice(0, ${sections})
    const height = Math.ceil(bands.at(-1).getBoundingClientRect().bottom)
    const names = ['#headline', '#headline-detail', '#tape-safe', '#tape-waiting', '#path-chain', '#path-channels', '[data-action=finish]', '[data-action=skip]', '#graph']
    const anchors = names.map((name) => {
      const box = document.querySelector(name).getBoundingClientRect()
      const percent = (value, whole) => Math.round((value / whole) * 1000) / 10
      return [name, percent(box.x + box.width / 2, innerWidth), percent(box.y + box.height / 2, height)]
    })
    return { height, anchors, text: document.querySelector('main').innerText.split('More:')[0] }
  })()`
}

async function takeShot(session, shot, outputDirectory) {
  const page = await session.evaluate(readAnchors(shot.sections))
  const clip = { x: 0, y: 0, width: VIEWPORT.width, height: page.height, scale: 1 }
  const { data } = await session.send('Page.captureScreenshot', { format: 'png', clip })
  writeFileSync(path.join(outputDirectory, `${shot.name}.json`), JSON.stringify(page, null, 2))
  writeFileSync(path.join(outputDirectory, `${shot.name}.png`), Buffer.from(data, 'base64'))
  console.log(`${shot.name}: ${page.height} px high`)
}

const [url, outputDirectory] = process.argv.slice(2)
if (!outputDirectory) throw new Error('usage: captureDashboardRun.mjs <dashboard url> <output directory>')

await withHeadlessSession(url, async (session) => {
  await session.send('Emulation.setDeviceMetricsOverride', VIEWPORT)
  for (const shot of SHOTS) {
    await waitForShot(session, shot)
    await wait((shot.delaySeconds ?? 2) * 1000)
    await takeShot(session, shot, outputDirectory)
  }
})
