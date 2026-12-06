# Changelog

All notable changes to this plugin. The version is set in `manifest.json`;
`eld-govee --version` reads it from there.

## 0.3.3 — 2026-12-06

Fixes from the marketplace's review of 0.3.2, and from a full review of the
plugin done before this release. None of them is known to have been used
against anyone.

### Security

- **Nothing is sent to an address that is not on your network.** The
  question added in 0.3.2 ("which light are you?") went to a remembered
  address without checking that the address belongs to a network the
  computer is on now. Every packet to a single light is now checked first,
  and the kernel is told to send it one hop only, without routing. If the
  computer's networks cannot be read, nothing is sent on the LAN, discovery
  included, and the panel says so; there is no longer a guess at "private
  addresses". The computer's own addresses are never taken for a light,
  and an address that claims to be two lights is believed for neither.
- **A run that runs out of time ends, and takes the change back.**
  Error answers from the cloud are read under the same size and time limit
  as normal ones. Each request has one limit covering every phase, not a
  timeout per read. Requests in flight are never waited for when the
  deadline or a stop arrives, a second stop cannot cut the rollback short,
  the deadline can no longer be mistaken for an ordinary error and carried
  past, waiting for another run's lock has a limit, and a light the cloud
  had already confirmed is not rolled back with the ones still out. The
  panel gives a stopped helper eight seconds before killing it, more than
  the six the helper allows itself. No new request is started once a run
  is leaving; a cloud command already on its way may still take effect at
  Govee, and the next reading shows it. A refresh starts no new cloud
  request after 20 seconds, after one has timed out, or when one more could
  not finish inside the run's limit, and keeps a few seconds to record what
  it did learn.
- **The panel reads the state file with a size limit** (1 MiB) instead of
  loading it whole, keeps a fixed amount of, or throws away, every output
  stream of every program it starts, and checks the type, range, count and
  length of each field it shows. The helper keeps the file
  under that size and cuts its own output off. Rows for lights exist only
  while the panel is open and are updated in place on a refresh, and a
  row's colour, temperature and scene controls are built only while it is
  expanded.
- **Names are kept off command lines.** The panel passes its commands,
  with their light, group and scene names, to the helper on stdin; the Copy
  button passes its text to `wl-copy` on stdin; `--notify` shows a fixed
  sentence. The panel also tells the helper exactly which light or group it
  means, group members included, so a command for a group that was just removed cannot land on a
  light with a similar name. A group can no longer be called `all`, be
  named like a light's id, or start with `id:` or `group:`.
- TLS 1.2 or newer with certificate and host name checks is now set by the
  helper itself. A stored key that is not the shape of a key is refused,
  and unexpected errors no longer print text that could contain it.
- Only a checked summary of the cloud's device list is stored, at most 256
  devices; settings and cache files are read with a size limit and their
  lists are counted; scene lists are kept for at most 32 lights, and the
  stored parts have byte limits that sum to less than the file's own. The
  helper checks the devices in its state file again wherever it uses
  them, and lights that follow the theme are found by id or exact group
  name only.
- `ip`, `secret-tool` and `notify-send` are run from the system's own
  directories, not through `PATH`, each with a time limit and a cap on its
  output; the tool's process group is killed when its run ends.
- Before reading or writing, the plugin checks the whole route to each of
  its folders and refuses one that others can write to or replace, also
  through an access list; `..` in a route is taken from the folder actually
  reached, not from the text. It does
  not follow links for its lock files, never replaces or removes a theme
  hook that is not its own, and clears out partial files a killed run left
  behind.
- Text fields are writable only while focused or under the pointer and
  have a length limit; the key field is cleared when the form goes away,
  however it does. The panel
  kills a helper that does not stop when asked, and only that one.
- The test hooks (`ELD_GOVEE_TEST_API_BASE`) can no longer be used to send
  a real key to a local port: with the hook set only a `test-` key is used,
  and the LAN test hook is honoured only together with it.

### Changed

- `--notify` no longer shows the error text, only that a command failed.
- A manual refresh (the `r` key, a right-click, IPC) is honoured at most
  every two seconds. The bar tooltip lists at most 12 lights.

## 0.3.2 — 2026-12-04

One fix, from the marketplace's review of 0.3.1.

### Security

- A LAN command went to the address a light had at the last scan, without
  checking that the light was still there. If your router had since given
  that address to another Govee light, the command reached the wrong one.
  Now the address is asked which light it is before every command, and a
  remembered address before every status reading too. Unless the expected
  light answers from it, nothing is sent there: the command goes through
  the cloud instead, or fails for a LAN-only light. An address that answers
  as another light is forgotten; one that stays silent is kept, unused,
  and asked again at the next refresh. On a quiet network the question
  adds about a tenth of a second to a command.

## 0.3.1 — 2026-12-02

Compatibility with Omarchy 4.5 / 4.6 (Qt 6.12) and the plugin marketplace's
checks.

### Fixed

- Qt 6.12 has a `Color` type of its own that hides the shell's theme
  colours. The panel now reaches them as `Commons.Color`, so it keeps the
  theme's accent and fallback colours.
- On a left or right bar the widget is a single bulb. The "setup" label it
  shows before the lights are connected did not fit there; the tooltip says
  it instead.

## 0.3.0 — 2026-10-13

Security hardening, after a full review of the plugin before its marketplace
listing. Nothing found allowed running code, reading the API key or writing
outside the plugin's own files; these fixes are about what a noisy or
hostile device on your network, or a broken answer from Govee, could do.

### Security

- A host on your network could add made-up lights by the thousand, and
  they were remembered for good. Now only replies from a network this
  machine is directly on count, one light per address, at most 64 per scan.
  Between scans only lights on your account or remembered ones keep an
  address, and a light is remembered only after it also answers a status
  request: for a month, and at most 128 of them. A light claimed from two
  addresses is not trusted on the LAN.
- A malformed packet or cloud answer could crash a refresh or a command,
  and a crash mid-command left the panel showing a change that never
  happened. Everything from the network is now type-checked, and a command
  that fails, is stopped or runs out of time rolls back exactly the lights
  it did not change.
- Every helper run has an overall time limit, and the panel stops any run
  that hangs, so a dead network can no longer stall it.
- The LAN reply port is no longer shared (`SO_REUSEADDR`), so another
  program on it is reported instead of silently taking the replies.
- A locked keyring or a dismissed unlock prompt is now an error; the key
  only goes to the config file when there is no keyring at all. Removing
  the key reports failure instead of claiming success. Demo mode can no
  longer change the real key.
- Files are created private from the start, never through a planted link,
  and temporary files are cleaned up. Theme files are read as bounded
  bytes, and only if they are regular files.
- Light names reach `notify-send` and the helper's command line as text,
  never as options or markup.
- Changes to `config.json` are serialised (without holding the lock over
  the network), so quick clicks cannot lose a group or a name, and a slow
  refresh no longer overwrites a newer result.
- The theme hook runs the installed plugin's own copy, never a `PATH`
  lookup, and older hooks are rewritten. `install.sh` and `uninstall.sh`
  never replace or delete files that are not the plugin's. CI actions are
  pinned to commits.

### Added

- `eld-govee forget <light>` (or `--offline` for all that are gone) and a
  **Forget** button, for LAN-only lights.
- The panel shows local network errors, such as another program holding
  the LAN port.

### Changed

- The firewall hint no longer guesses a subnet when it cannot read yours,
  and says that the rule is permanent and covers the whole subnet.
- README: how to remove everything after `omarchy plugin remove`; SECURITY.md
  describes the theme hook, the LAN limits and the key handling exactly.

## 0.2.1 — 2026-10-12

### Fixed

- Error notifications (`--notify`) escape markup, so a light's name is
  always shown as written.

### Added

- `preview.png` for the Omarchy plugin marketplace. README screenshots have
  clean rounded corners.

## 0.2.0 — 2026-10-12

### Added

- **Follow theme.** A light or group can take your Omarchy theme's colour
  whenever the theme changes: a switch in the panel, or
  `eld-govee theme follow`. It uses the colour Omarchy gives RGB keyboards,
  at full strength, and only recolours lights that are on. The plugin adds
  an Omarchy `theme-set` hook while anything follows the theme, and removes
  it when nothing does.
- `theme` as a colour: `eld-govee color Office theme`, or the theme dot in
  the panel.
- **Demo mode** (`eld-govee demo on`): five made-up lights and two groups,
  for screenshots and trying the plugin without Govee hardware. Your own
  config and API key are untouched.

### Fixed

- The version in the panel footer stayed at the old one after an update,
  until the shell restarted.

### Changed

- README: keybindings in Hyprland's Lua format (`bindings.lua`), on keys
  that are free in a stock Omarchy. Screenshots retaken in demo mode.

## 0.1.0 — 2026-10-11

First release.

- Bar bulb that lights while any light is on; middle-click switches
  everything, scroll dims or brightens the lights that are on.
- Panel with a switch, brightness, colour swatches, a hue strip, a white
  temperature slider and scenes for every light.
- Groups of lights with their own controls, made in the panel or with
  `eld-govee group`.
- Rename lights in the panel; LAN-only lights, which only report a model
  number, say "click to rename" until they have a name.
- LAN control first, with the Govee cloud API as fallback, and for names
  and scenes. LAN-only mode without an API key.
- Setup inside the panel; the API key is stored in the desktop keyring.
- Detects when `ufw` blocks LAN replies and shows the rule to add.
- `eld-govee` command for keybindings and scripts, with `--notify`.
