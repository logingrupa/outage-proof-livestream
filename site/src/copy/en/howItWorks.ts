import type { HowItWorksCopy } from '../types'

export const howItWorks: HowItWorksCopy = {
  heading: 'The disk file is the buffer',
  lead: 'No cloud, no queue, no magic -- just a file that never stops growing.',
  paragraphs: [
    'OBS writes the service to a local .ts file and never talks to the network itself. A small pusher service tails that growing file and sends it on to your relay.',
    'The relay confirms every byte once it is stored on its own disk, and only confirmed bytes count as sent. After a dropped connection the relay says how much it has, and the pusher continues from that byte, faster than realtime, until it has caught up.',
    'The relay holds about four minutes of video before YouTube starts. While that buffer lasts, viewers do not notice an outage. If the outage is longer, YouTube freezes and then continues from where it stopped.',
    'Nothing is ever skipped, and nothing is ever reordered. The pusher reads the file in consecutive byte order, and the relay stores it as an identical copy.',
  ],
  flowNodes: [
    {
      id: 'obs',
      label: 'OBS',
      description: 'Records the service, never touches the network.',
      emphasised: false,
    },
    {
      id: 'local-file',
      label: 'local .ts file',
      description: 'The buffer. Keeps growing no matter what breaks downstream.',
      emphasised: true,
    },
    {
      id: 'pusher',
      label: 'pusher',
      description: 'Reads the file from the first byte the relay does not have yet.',
      emphasised: false,
    },
    {
      id: 'transport',
      label: 'ssh tunnel',
      description: 'Carries the bytes to the relay, and the confirmations back.',
      emphasised: false,
    },
    {
      id: 'relay',
      label: 'relay VPS',
      description: 'Stores the recording, confirms it, and feeds YouTube about four minutes later.',
      emphasised: false,
    },
    {
      id: 'youtube',
      label: 'YouTube',
      description: 'One to four channels. Your viewers watch here.',
      emphasised: false,
    },
  ],
}
