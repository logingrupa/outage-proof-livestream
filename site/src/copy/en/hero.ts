import type { HeroCopy } from '../types'

// Locked verbatim (D-04) -- implement character for character, including the
// double hyphen. Do not convert it to an em dash.
export const hero: HeroCopy = {
  headline: 'Keep your church livestream on air when the internet drops',
  subheadline:
    'OBS records to a file on disk and never touches the network. This service pushes that file to your relay -- and when the connection dies, it picks up from the exact byte and catches up faster than realtime. Short outages stay invisible to your viewers, and your recording stays complete.',
  primaryCallToAction: {
    label: 'Get it running',
    href: '#quickstart',
  },
  ctaMicrocopy: 'Two setups below: one on the church PC, one on your relay. No bonded WAN or special router required.',
  secondaryCallToAction: {
    label: 'View source',
    href: 'https://github.com/logingrupa/outage-proof-livestream',
  },
  screenshotCaption:
    'The dashboard in a test run on one PC, with a generated test picture and the line cut on purpose. The connection is back and the missed part is being sent. Hover, tap or focus a dot to read what it shows.',
}
