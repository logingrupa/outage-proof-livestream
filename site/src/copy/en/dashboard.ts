import type { DashboardCopy } from '../types'
import { dashboardShots } from './dashboardShots.ts'

// D-05/noFabricatedProof: the screenshots come from a test run on one PC and say so
// (tools/capture-dashboard-shots.ps1). The chart and the figures describe ONE real service on
// the previous version, never an average, a rate, or a guarantee.
export const dashboard: DashboardCopy = {
  heading: 'What the operator sees',
  lead: 'These screens come from a test run on one PC. The dashboard, the pusher and the relay receiver are the real programs. The recording is a generated test picture, and nothing went to YouTube: a small stand-in played the part of the YouTube readers.',
  caption: 'Test run on one PC. Hover, tap or focus a dot to read what it shows.',
  shots: dashboardShots,
  chart: {
    heading: 'One real service, on the previous version',
    lead: 'Thirteen minutes of our own Sunday service on 2026-08-16, drawn from the delay readings the pusher wrote to its log. It ran on the version before confirmed delivery. The upload got worse, the backlog grew, and then it drained.',
    delayLegend: 'delay behind live',
    sendLegend: 'upload rate',
    peakAnnotation: 'worst point',
    recoveredAnnotation: 'back in band',
    caption:
      'One service, 2026-08-16, previous version. The vertical axis starts at zero.',
  },
  figures: {
    heading: 'The same service in numbers',
    lead: 'Read from the state file and logs of the previous version. There, "sent" means that the bytes left the church PC. The relay did not confirm them.',
    items: [
      {
        id: 'duration',
        label: 'Session duration',
        detail: 'Start to clean finish, unattended.',
      },
      {
        id: 'delivered',
        label: 'Recorded and sent',
        detail: 'The size of the recording.',
      },
      {
        id: 'undelivered',
        label: 'Unsent at finish',
        detail: 'What was left on the church PC.',
      },
      { id: 'sent', label: 'Sent', detail: 'Share of the recording that left the church PC.' },
      {
        id: 'peakBehind',
        label: 'Worst point behind live',
        detail: 'How far the backlog grew before it drained.',
      },
      {
        id: 'outages',
        label: 'Connection recoveries',
        detail: 'Times the upload path dropped and resumed by itself.',
      },
    ],
  },
}
