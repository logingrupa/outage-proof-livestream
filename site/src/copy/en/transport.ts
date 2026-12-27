import type { TransportCopy } from '../types'

export const transport: TransportCopy = {
  heading: 'Choosing a transport',
  lead: 'Three ways to get bytes from the church PC to the relay. Only one of them knows what arrived.',
  rows: [
    {
      transport: 'confirmed',
      status: 'For new installs',
      notes:
        'The relay confirms every byte it has stored, and the dashboard shows it. Runs through an ssh tunnel, so the relay port is never open to the internet. Tested on our own machines, not yet used in a real service.',
    },
    {
      transport: 'tcp',
      status: 'Older',
      notes:
        'ffmpeg pushes over plain TCP. It has carried our real services. It cannot tell what reached the relay, and the dashboard says so.',
    },
    {
      transport: 'srt',
      status: 'Older, advanced',
      notes:
        'Rides UDP and needs a libsrt-enabled ffmpeg on both ends, with transtype=file on both. A mismatch is rejected at handshake. It has the same blind spot as tcp.',
    },
  ],
  defaultReason:
    'With tcp and srt, a byte counts as sent when it leaves the church PC, even if it never arrives. With confirmed, it counts only after the relay has written it to disk. The PC and the relay must use the same transport. An existing install without a RELAY_PROTOCOL line stays on tcp until you update its relay and add RELAY_PROTOCOL=confirmed.',
}
