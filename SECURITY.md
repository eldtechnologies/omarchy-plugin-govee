# Security policy

## Reporting a vulnerability

Please report vulnerabilities privately through
[GitHub private vulnerability reporting](https://github.com/eldtechnologies/omarchy-plugin-govee/security/advisories/new),
not in a public issue.

Include the affected version or commit, what an attacker could do, and the
smallest reproduction you can. Leave out anything private: API keys, device
IDs, network addresses and light names.

We aim to acknowledge reports within a week. Fixes go to `main` and ship in
the next release.

## Supported versions

Only the latest release and `main` receive security fixes.

## Trust boundary

Omarchy plugins run as unsandboxed code inside the desktop shell, so review
the source before installing. In short, this plugin:

- talks only to `openapi.api.govee.com` over HTTPS: TLS 1.2 or newer with
  the certificate and host name checked, set by the helper itself rather
  than left to defaults. It refuses redirects, caps the size of every answer
  and error answer, and gives each request one elapsed limit that covers the
  name lookup, connection, handshake, headers and body alike. The key goes
  nowhere else;
- gives every run an overall time limit (the one exception: `eld-govee
  setup` in a terminal, while it waits for you to type the key). When it
  passes, or the run is told to stop, the lights that were not confirmed
  are rolled back, no new request is started, and the run ends without
  waiting for a request still in flight or, beyond a couple of seconds, for
  a lock another run holds. If even that takes more than six seconds the
  run ends anyway, and the panel may then show the change until that light
  is next read. The panel stops a helper after 60 seconds (90 for setup)
  and kills it 8 seconds later if it is still there. A cloud command that
  was already on its way when time ran out may still take effect at Govee
  after the panel has gone back to the old state; the next reading of that
  light corrects it;
- talks to lights on your local network with Govee's LAN protocol, which has
  no authentication: anyone on your network can control those lights too,
  with or without this plugin, and can pretend to be a light. The plugin
  only accepts replies from a network this machine is directly on, never
  from this machine's own addresses (on any interface, up or down), one light per address. "Directly on" means the networks of
  every interface that is up with a carrier, as `ip` lists them, which
  includes VPN tunnels and container or VM bridges, and the discovery
  question itself leaves on whichever of them the kernel picks, one hop
  only; if they cannot be read, nothing is sent on the LAN at all,
  discovery included. A light claimed from two addresses, and an address
  that claims to be two lights, are not trusted on the LAN. Nothing is sent to a single
  address that is not on such a network, and the kernel is told the same
  (one hop, no routing), so a remembered address means nothing once the
  computer has moved to another network. Commands go only to the address a
  light replied from, and since addresses get handed out again, a
  remembered address is asked who it is before every command and every
  status reading: unless the light there answers with the expected id,
  nothing more is sent to it and that light's command goes through the
  cloud, or fails if it has none. An address that answers as another light
  is forgotten. (This guards against a reassigned address, not against a
  host forging a light's replies.) It remembers at most 128 LAN-only
  lights, each for a month after it last answered, and at most 64 more from
  the scan in hand (`eld-govee forget` drops one, `--offline` all that are
  gone). It needs UDP port 4002 to itself: another program on it is
  reported as a local network error;
- never stores the API key in the shell: the panel hands it to the helper
  on stdin, which keeps it in your keyring. Only when the system has no
  keyring at all does it go to a file only you can read; a locked keyring
  or a dismissed prompt is an error, not a fallback. The key never appears
  on a command line, and a stored key that is not the shape of a key is
  refused rather than sent;
- keeps names off command lines, which other users of the computer can
  read: the panel passes its commands to the helper on stdin, the Copy
  button passes the text to `wl-copy` on stdin, and the `--notify`
  notification is a fixed sentence. Commands you type or bind to keys
  yourself are on your command line as you wrote them; use a light's id
  there if its name is private;
- treats names and data from the cloud and the network as untrusted: IDs
  and models are validated before use and again when read back from disk
  (the cache and the state file alike),
  never used in a file path, and text is stripped of control characters and
  shown as plain text. Of the cloud's device list only a checked summary is
  stored, never the answer as sent;
- bounds what reaches the desktop shell, which also draws the bar and the
  lock screen: the panel reads at most 1 MiB of the state file, and every
  output stream of every program it starts (the helper, `head`, `wl-copy`)
  is either kept up to a fixed size or thrown away as it arrives; the
  helper keeps the state file under that size, lists at most 256 cloud
  lights and cuts its own output off. Rows for lights exist only while the
  panel is open, one per light, at most 512. While the plugin is set up the
  panel refreshes the state in the background (every 15 seconds while open,
  otherwise every 30 seconds to 5 minutes, by the refresh setting), and
  that goes on while the session is locked. The link to the release notes
  is opened by the desktop's own URL opener;
- runs `ip`, `secret-tool` and `notify-send` from the system's own
  directories, not through `PATH`, each with a time limit and a cap on the
  output kept. The tool's process group is killed when its run ends,
  however it ends, and if the helper has to end early itself (not if the
  helper is killed outright; a descendant that starts a session of its own
  is outside the group);
- writes only its own files under `~/.config/eld-govee` and
  `~/.local/state/eld-govee`, plus: the `~/.local/bin/eld-govee` link when
  installed with `install.sh` (never replacing a file that is not its own),
  and one Omarchy hook, `~/.config/omarchy/hooks/theme-set.d/eld-govee`,
  only while a light follows the theme (never replacing or removing a file
  there that is not its own). `uninstall.sh` removes both. Before the helper
  reads or writes anything it walks the route to each of its folders from
  the root and refuses a folder that is not yours, that others can write
  to, or that others could replace along the way; a link is followed only
  if nobody else could have put it there and its target passes the same
  walk, and `..` is taken from the folder actually reached, never from the
  text of the path. (A
  group that is yours alone does not count as "others", unless the folder
  carries an access list.) After that it uses the folders by name; root and
  other programs running as you are not what this guards against. The panel
  reads the state file by its path, with the size limit, and checks every
  field of what it reads;
- installs no service or package and never uses `sudo`. When `ufw` blocks
  the lights' replies, it shows a firewall command for you to run. The
  README's manual install is a `git clone` of this repository; nothing is
  built or downloaded beyond that.

Two environment variables exist for the plugin's tests,
`ELD_GOVEE_TEST_API_BASE` and `ELD_GOVEE_TEST_LAN`. They can only point at
this computer (loopback). With the first set, the helper refuses any key
that does not start with `test-`, so a real key is never sent there, and
finds `ip`, `secret-tool` and `notify-send` through `PATH` (the tests'
stand-ins). The second is honoured only together with the first; then
lights are looked for on loopback instead of your network.
