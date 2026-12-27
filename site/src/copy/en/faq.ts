import type { FaqCopy } from '../types'

export const faq: FaqCopy = {
  heading: 'Questions a volunteer actually asks',
  lead: 'Straight answers, no jargon.',
  items: [
    {
      question: 'What happens if the internet dies mid-service?',
      answer:
        'Nothing is lost. OBS keeps recording to the local .ts file on the church PC the whole time, because it never depends on the network. Once the connection is back, the relay says which bytes it already has, and the pusher sends the rest faster than realtime.',
    },
    {
      question: 'Will the viewer see a gap in the stream?',
      answer:
        'Not while the relay still has video to play. It holds about four minutes, and in our test a 30-second outage with a 40-second buffer left the output unbroken: 2250 of 2250 frames arrived, and the longest pause was 0.7 seconds. If an outage outlasts the buffer, YouTube freezes and then continues from where it stopped. If the connection between the relay and YouTube fails, viewers may see a short repeat.',
    },
    {
      question: 'Do I need a special router or a bonded internet connection?',
      answer:
        'No. The relay is a Debian or Ubuntu VPS with a public IP. The stream travels through an ssh tunnel that the church PC opens, so nothing has to be opened on your router. Your upload does have to be clearly faster than your recording bitrate, or the stream cannot catch up after an outage.',
    },
    {
      question: 'What does this cost?',
      answer:
        'The software itself is free and stays free -- it is licensed under the AGPL-3.0, so there is no licence fee and no lock-in. The only ongoing cost is whatever you already pay for an Ubuntu VPS with a public IP to run the relay.',
    },
    {
      question: 'Is my YouTube stream key safe?',
      answer:
        'Your stream key lives only in a chmod-600 environment file on your own VPS, set by you during setup. It is never committed to this repository and never sent anywhere except from your relay to YouTube.',
    },
    {
      question: 'What if the church PC reboots mid-week or before a service?',
      answer:
        'install.ps1 registers a Windows Scheduled Task that starts the supervisor automatically at boot. It comes up idle and streams nothing until an operator explicitly presses Start on the dashboard, so a reboot never starts an unattended stream by itself.',
    },
    {
      question: 'How do I know it is actually working?',
      answer:
        'Once the pusher is running, a live status dashboard is served at http://localhost:8787 -- plain HTML and JS, no build step, served by the supervisor on the church PC. It says whether YouTube is playing, how much video is safe on the relay, and how long viewers would notice nothing if the internet dropped now. When the relay has not confirmed anything for 3 seconds, nothing on the page is green.',
    },
    {
      question: 'Is this a polished, supported product?',
      answer:
        'No. It is church tooling from one deployment, not a polished product. The confirmed transport described here is new: it passed our tests, and it has not carried a real service yet. The older transport has carried our own services. The project assumes a specific workflow (OBS records to disk, a pusher tails that file, a VPS relay fans out to YouTube) and it has sharp edges. Read the code before you trust it with a service you cannot afford to lose.',
    },
  ],
}
