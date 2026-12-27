import type { DashboardShot } from '../types'

// Every number in these texts can be read in the picture. Hotspot positions come from the JSON
// files that tools/capture-dashboard-shots.ps1 writes next to the pictures.
export const dashboardShots: DashboardShot[] = [
  {
    id: 'catchingUp',
    title: 'Catching up after an outage',
    blurb: 'The line was cut for 75 seconds and is back. The missed part is sent faster than the recording grows.',
    imageAlt:
      'Dashboard in a test run: "Internet is back. Catching up." 1:03 still has to be sent, 2:44 is safe on the VPS, both YouTube channels are sending, and the speed graph shows a striped gap of 1:15.',
    hotspots: [
      {
        xPercent: 46.2,
        yPercent: 22.6,
        label: 'Video that is safe on the relay',
        title: 'Safe on the VPS',
        sentence: 'The relay has confirmed this much video that YouTube has not played yet. Viewers are covered for that long.',
      },
      {
        xPercent: 86,
        yPercent: 22.6,
        label: 'Video that is still only on this PC',
        title: 'Still on this PC',
        sentence: 'Recorded during the outage and not confirmed yet. It shrinks until the PC has caught up.',
      },
      {
        xPercent: 85,
        yPercent: 82.7,
        label: 'The outage in the speed graph',
        title: 'The outage',
        sentence: 'Striped: nothing was confirmed. The dashed line shows that the recording went on.',
      },
    ],
  },
  {
    id: 'streaming',
    title: 'Everything is fine',
    blurb: 'The normal picture during a service, and the answer to the question an operator has: what if the internet drops now?',
    imageAlt:
      'Dashboard in a test run: "YouTube is OK. Nothing is lost. If the internet drops now, viewers notice nothing for 3:45." Every part of the chain is confirmed.',
    hotspots: [
      {
        xPercent: 74,
        yPercent: 12.7,
        label: 'How long viewers would notice nothing',
        title: 'The cover you have right now',
        sentence: 'If the internet dropped at this moment, YouTube could keep playing for 3:45.',
      },
      {
        xPercent: 31.2,
        yPercent: 52.7,
        label: 'Every step from the PC to YouTube',
        title: 'Where it breaks',
        sentence: 'Each step has its own answer. Nothing is green unless the relay confirmed something in the last 3 seconds.',
      },
      {
        xPercent: 38,
        yPercent: 83.9,
        label: 'What Finish would do',
        title: 'The cost before the click',
        sentence: 'Every button says what viewers would miss. Finish plays everything and then stops.',
      },
    ],
  },
  {
    id: 'internetDown',
    title: 'The internet is down',
    blurb: 'The line is cut. The relay still has video to play, and the page counts down to the moment viewers would notice.',
    imageAlt:
      'Dashboard in a test run: "Internet is down. YouTube should keep playing." Viewers notice in about 2:40, and 1:07 of recording is only on this PC. Nothing on the page is green.',
    hotspots: [
      {
        xPercent: 55.7,
        yPercent: 12.9,
        label: 'Time until viewers notice',
        title: 'The countdown',
        sentence: 'The buffer that is left on the relay. If the internet returns before it reaches zero, viewers see nothing.',
      },
      {
        xPercent: 78.2,
        yPercent: 36.2,
        label: 'What is known about YouTube',
        title: 'It says "was"',
        sentence: 'Without a connection nobody can see YouTube from here, so the page only says what it last knew.',
      },
    ],
  },
  {
    id: 'finished',
    title: 'Finished',
    blurb: 'Everything was confirmed and the buffer has run empty. In this test run the YouTube part was played by a stand-in. The recording and the relay’s copy had the same SHA-256.',
    imageAlt:
      'Dashboard at the end of a test run: "Finished. Everything was sent and played." 0:00 is left on the VPS and on this PC, and both channels are finished.',
    hotspots: [
      {
        xPercent: 55.7,
        yPercent: 85.7,
        label: 'The relay confirmed the whole recording',
        title: 'All confirmed',
        sentence: 'This appears only when the relay has every byte and both channels report an empty buffer.',
      },
    ],
  },
]
