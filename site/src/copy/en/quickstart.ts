import type { QuickstartCopy } from '../types'

export const quickstart: QuickstartCopy = {
  // Deliberately NOT "Get it running" -- that string must occur exactly
  // once on the page, as the hero's one loud CTA (D-01).
  heading: 'Set it up',
  lead: 'Two machines. Make the ssh key on the church PC first, because the relay setup asks for its public half.',
  groups: [
    {
      id: 'windows',
      title: 'Windows (the church PC)',
      steps: [
        {
          prose: 'Clone this repository onto the machine running OBS.',
          command: 'git clone https://github.com/logingrupa/outage-proof-livestream.git',
        },
        {
          prose:
            'Make an ssh key for the tunnel, without a passphrase. The relay gets the .pub file, never the other one.',
          command: 'ssh-keygen -t ed25519 -f relay-key',
        },
        {
          prose:
            'Copy .env.example to .env. Set RECORDING_FOLDER_PATH to the folder OBS records .ts files into, RELAY_PROTOCOL=confirmed, RELAY_HOST=127.0.0.1, and RELAY_PORT and TUNNEL_LOCAL_PORT to the same free port. The other TUNNEL_ lines name your VPS, its ssh port and user, the key file, the relay port on the VPS and the network adapter to use.',
          command: 'copy .env.example .env',
        },
        {
          prose:
            'Run install.ps1 from an elevated (Administrator) PowerShell prompt. It registers a scheduled task that starts the supervisor at boot. Nothing is sent until you press Start on the dashboard.',
          command: '.\\install.ps1',
        },
        {
          prose: 'Register the tunnel, which also starts at boot.',
          command: '.\\install.ps1 -RegisterTunnel',
        },
      ],
    },
    {
      id: 'vps',
      title: 'VPS (the relay)',
      steps: [
        {
          prose: 'Copy the tools/ folder of this repository to the VPS, together with relay-key.pub from the church PC.',
        },
        {
          prose: 'Preview what the setup would do. This changes nothing.',
          command: 'DRYRUN=1 TUNNEL_PUBLIC_KEY="$(cat relay-key.pub)" bash tools/vps/setup-confirmed-relay.sh',
        },
        {
          prose:
            'Run it as root. YOUTUBE_CHANNELS takes one to four names. No port has to be opened: the relay listens on 127.0.0.1 only.',
          command: 'TUNNEL_PUBLIC_KEY="$(cat relay-key.pub)" YOUTUBE_CHANNELS="main" bash tools/vps/setup-confirmed-relay.sh',
        },
        {
          prose:
            'Put the stream URL of each channel into /etc/smooth-relay/env, as YT_RTMPS_URL_ followed by the channel name in capitals. The setup prints what is still missing.',
        },
      ],
    },
  ],
}
