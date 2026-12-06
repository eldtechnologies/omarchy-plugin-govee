import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Govee popup.
//
// The panel never touches the network. `eld-govee` finds the lights, drives
// them (LAN first, the Govee cloud for the rest), and writes state.json; the
// panel watches that file and runs the helper for every change.
//
// Commands run one at a time from a queue. A newer command for the same light
// and setting replaces one still waiting, so dragging a slider or spinning the
// wheel sends the final value, not every step on the way: the Govee cloud
// allows 10,000 requests a day.
Panel {
  id: root
  moduleName: "com.eldtechnologies.govee"
  manageIpc: false

  property Item anchorItem: null
  property var hostWidget: null

  readonly property string home: Quickshell.env("HOME")
  // A relative XDG_STATE_HOME is invalid by the spec; the helper ignores it too.
  readonly property string stateHome: String(Quickshell.env("XDG_STATE_HOME") || "").charAt(0) === "/"
                                      ? Quickshell.env("XDG_STATE_HOME") : home + "/.local/state"
  readonly property string statePath: stateHome + "/eld-govee/state.json"
  readonly property string pluginDir: decodeURIComponent(
    String(Qt.resolvedUrl(".")).replace("file://", ""))
  readonly property string cli: pluginDir + "bin/eld-govee"

  // Version and release notes come from manifest.json alone.
  property string pluginVersion: ""
  property string homepage: ""
  readonly property string releaseUrl: homepage !== "" && pluginVersion !== ""
                                       ? homepage + "/releases/tag/v" + pluginVersion : ""

  // Nothing from outside is taken into the shell whole. This process is
  // shared with the bar and the lock screen, so what a file or a child
  // process can make it allocate is capped here, before the allocation, as
  // well as where the data is made (see MAX_STATE_BYTES and CappedOutput in
  // bin/eld-govee).

  // What a child prints, kept only up to `limit` characters. It arrives in
  // pipe-sized pieces; once the total would pass the limit everything is
  // dropped and `over` says so. (StdioCollector keeps all of it.)
  component CappedText: SplitParser {
    property int limit: 65536
    property string text: ""
    property bool over: false
    splitMarker: ""
    function reset() {
      text = ""
      over = false
    }
    onRead: function(data) {
      if (over) return
      if (text.length + data.length > limit) {
        over = true
        text = ""
      } else {
        text += data
      }
    }
  }

  // Output nobody reads. A stream without a parser is kept whole by the shell
  // for as long as the Process lives, whatever the child prints, so every
  // stream of every Process here has one: CappedText, or this.
  component Discard: SplitParser {
    splitMarker: ""
    onRead: function(data) {}
  }

  // A file read with a hard size limit: `head` hands over at most `limit`
  // bytes and one more, and a file that turns out larger is not parsed at
  // all. FileView has no such cap, so it is used only to notice a change (it
  // is told not to load). Changes are read once they settle, one read at a
  // time.
  component CappedFile: Item {
    id: capped
    property string path: ""
    property int limit: 262144
    property bool again: false
    signal loaded(string text)
    signal failed(bool tooLarge, bool missing)

    function read() {
      if (capped.path === "") return
      if (reader.running) { capped.again = true; return }
      readerOut.reset()
      readerErr.reset()
      reader.command = ["head", "-c", String(capped.limit + 1), "--", capped.path]
      reader.running = true
    }

    onPathChanged: read()

    FileView {
      path: capped.path
      preload: false
      watchChanges: true
      printErrors: false
      onFileChanged: settle.restart()
    }

    // The helper rewrites its state a few times in one run.
    Timer {
      id: settle
      interval: 120
      onTriggered: capped.read()
    }

    Process {
      id: reader
      running: false
      // In the C locale, so that what head says can be told apart below.
      environment: ({ "LC_ALL": "C" })
      stdout: CappedText { id: readerOut; limit: capped.limit }
      stderr: CappedText { id: readerErr; limit: 1024 }
      onExited: function(exitCode) {
        // Missing only when head says the file is not there. Anything else
        // (no permission, an I/O error, stopped by the watchdog, killed)
        // says nothing about whether the plugin is set up.
        var missing = exitCode === 1 && readerErr.text.indexOf("No such file or directory") >= 0
        if (exitCode === 0 && !readerOut.over) capped.loaded(readerOut.text)
        else capped.failed(readerOut.over, missing)
        readerOut.reset()
        readerErr.reset()
        if (capped.again) {
          capped.again = false
          settle.restart()
        }
      }
    }

    Watchdog { process: reader; seconds: 10 }
  }

  CappedFile {
    // An update rewrites the manifest under a running shell.
    path: root.pluginDir + "manifest.json"
    limit: 65536
    onLoaded: function(text) {
      try {
        var manifest = JSON.parse(text)
        var version = String(manifest.version || "")
        var homepage = String(manifest.homepage || "").replace(/\/+$/, "")
        // Only ever a plain version and an https page: the two make the
        // release link the footer opens.
        root.pluginVersion = /^[0-9A-Za-z.+-]{1,64}$/.test(version) ? version : ""
        root.homepage = /^https:\/\/[A-Za-z0-9.-]+(\/[A-Za-z0-9._~\/-]*)?$/.test(homepage) && homepage.length <= 256
          ? homepage : ""
      } catch (error) { }
    }
  }

  // ---- settings ------------------------------------------------------

  readonly property string refreshPreset: {
    var value = setting("refresh", "balanced")
    return ["fast", "balanced", "efficient"].indexOf(value) >= 0 ? value : "balanced"
  }
  // While closed: how often to look, and how old cloud readings may get.
  // LAN lights are read every time for free; only cloud lights cost requests.
  readonly property int backgroundSeconds: refreshPreset === "fast" ? 30
                                           : refreshPreset === "efficient" ? 300 : 60
  readonly property int backgroundCloudAge: refreshPreset === "fast" ? 300
                                            : refreshPreset === "efficient" ? 3600 : 900
  readonly property bool showHidden: setting("showHidden", false) === true

  // ---- state ---------------------------------------------------------

  property var state: ({})
  // Optimistic values per device id, shown until the helper catches up.
  property var overrides: ({})
  // Follow-theme switches by target, likewise.
  property var followOverrides: ({})
  readonly property bool demo: state && state.demo === true
  readonly property string themeColor: state && state.theme ? (state.theme.color || "") : ""

  readonly property bool configured: state && state.configured === true
  readonly property bool hasCloud: state && state.cloud === true
  readonly property var allDevices: {
    var list = state && state.devices ? state.devices : []
    var out = []
    for (var i = 0; i < list.length; i++) {
      var device = list[i]
      var extra = root.overrides[device.id]
      if (extra) {
        device = Object.assign({}, device)
        for (var key in extra) device[key] = extra[key]
      }
      out.push(device)
    }
    return out
  }
  readonly property var devices: allDevices.filter(function(d) { return root.showHidden || !d.hidden })
  readonly property var visibleDevices: allDevices.filter(function(d) { return !d.hidden })
  readonly property var groups: {
    var list = state && state.groups ? state.groups : []
    return list.map(function(group) {
      var members = root.allDevices.filter(function(d) { return group.members.indexOf(d.id) >= 0 })
      var on = members.filter(function(d) { return d.power === true })
      var levels = on.filter(function(d) { return typeof d.brightness === "number" })
                     .map(function(d) { return d.brightness })
      return Object.assign({}, group, {
        power: on.length > 0,
        onCount: on.length,
        brightness: levels.length ? Math.round(levels.reduce(function(a, b) { return a + b }, 0) / levels.length)
                                  : group.brightness
      })
    })
  }
  readonly property int onCount: visibleDevices.filter(function(d) { return d.power === true && d.online !== false }).length
  readonly property bool anyOn: onCount > 0
  readonly property string errorText: state && state.error && state.error.message ? state.error.message : ""
  property string flash: ""

  readonly property string barTooltip: {
    if (!configured) return "Govee — not set up yet"
    if (visibleDevices.length === 0) return "Govee — no lights found"
    var lines = [onCount + " of " + visibleDevices.length + " on"]
    var shown = Math.min(visibleDevices.length, 12)  // the tooltip is the bar's, and must fit a screen
    for (var i = 0; i < shown; i++) {
      var d = visibleDevices[i]
      lines.push((d.online === false ? "! " : d.power ? "● " : "○ ") + d.name.slice(0, 40)
                 + (d.online === false ? " offline"
                    : d.power && typeof d.brightness === "number" ? "  " + d.brightness + "%" : ""))
    }
    if (visibleDevices.length > shown) lines.push("+ " + (visibleDevices.length - shown) + " more")
    return lines.join("\n")
  }

  // The limits the panel itself puts on what it shows, whatever the state
  // file holds: the helper keeps to tighter ones (256 cloud lights, 128
  // remembered and 64 scanned LAN lights, 64 groups, names of 60 characters).
  readonly property int maxDevices: 512
  readonly property int maxGroups: 64
  readonly property int maxMembers: 512
  readonly property int maxText: 80
  readonly property int maxMessage: 300

  function clip(value, length) {
    return typeof value === "string" ? value.slice(0, length) : ""
  }

  function plainObject(value) {
    return value !== null && typeof value === "object" && !Array.isArray(value)
  }

  // A whole number within [low, high], or null.
  function wholeNumber(value, low, high) {
    return typeof value === "number" && Math.floor(value) === value && value >= low && value <= high ? value : null
  }

  // [low, high] of two whole numbers in range and in order, or the fallback.
  function span(value, low, high, fallback) {
    return Array.isArray(value) && value.length === 2 && wholeNumber(value[0], low, high) !== null
      && wholeNumber(value[1], low, high) !== null && value[0] < value[1] ? [value[0], value[1]] : fallback
  }

  function flags(value) {
    var given = plainObject(value) ? value : ({})
    return { power: given.power === true, brightness: given.brightness === true, color: given.color === true,
             temp: given.temp === true, scenes: given.scenes === true }
  }

  // Parsed state, cut to those limits and to the shapes the panel reads.
  function bounded(state) {
    if (!plainObject(state)) return ({})
    var devices = []
    var list = Array.isArray(state.devices) ? state.devices : []
    for (var i = 0; i < list.length && devices.length < root.maxDevices; i++) {
      var d = list[i]
      if (!plainObject(d) || !root.isId(d.id)) continue
      // Only these fields, each of the type and range the panel uses it as.
      devices.push({
        id: d.id,
        name: root.clip(d.name, root.maxText) || d.id,
        sku: root.clip(d.sku, 24),
        kind: d.kind === "plug" ? "plug" : "light",
        cloud: d.cloud === true,
        lan: d.lan === true,
        hidden: d.hidden === true,
        followsTheme: d.followsTheme === true,
        online: d.online === false ? false : true,
        power: d.power === true ? true : d.power === false ? false : null,
        brightness: root.wholeNumber(d.brightness, 0, 100),
        mode: ["color", "temp", "scene"].indexOf(d.mode) >= 0 ? d.mode : "",
        color: typeof d.color === "string" && /^#[0-9a-fA-F]{6}$/.test(d.color) ? d.color : null,
        colorTemp: root.wholeNumber(d.colorTemp, 1000, 20000),
        tempRange: root.span(d.tempRange, 1000, 20000, [2000, 9000]),
        supports: root.flags(d.supports)
      })
    }
    state.devices = devices
    var groups = []
    list = Array.isArray(state.groups) ? state.groups : []
    for (var g = 0; g < list.length && groups.length < root.maxGroups; g++) {
      var group = list[g]
      if (!plainObject(group) || typeof group.name !== "string" || group.name === ""
          || group.name.length > root.maxText) continue
      groups.push({
        name: group.name,
        members: (Array.isArray(group.members) ? group.members : [])
          .filter(function(m) { return root.isId(m) }).slice(0, root.maxMembers),
        power: group.power === true,
        onCount: root.wholeNumber(group.onCount, 0, root.maxMembers) || 0,
        brightness: root.wholeNumber(group.brightness, 0, 100),
        followsTheme: group.followsTheme === true,
        supports: root.flags(group.supports)
      })
    }
    state.groups = groups
    state.error = plainObject(state.error) && typeof state.error.message === "string"
      ? { message: root.clip(state.error.message, root.maxMessage) } : null
    state.cloudError = root.clip(state.cloudError, root.maxMessage)
    state.lanError = root.clip(state.lanError, root.maxMessage)
    // The one text the panel copies to the clipboard. The helper builds it
    // from this computer's own subnet; what is accepted here is that one
    // sentence, for the port lights answer on and no other, and for a subnet
    // rather than everywhere.
    state.lanHint = typeof state.lanHint === "string"
      && /^sudo ufw allow from [0-9]{1,3}(\.[0-9]{1,3}){3}\/(8|9|[12][0-9]|3[0-2]) to any port 4002 proto udp comment 'Govee LAN'$/
      .test(state.lanHint) ? state.lanHint : ""
    state.theme = plainObject(state.theme) && typeof state.theme.color === "string"
      && /^#[0-9a-fA-F]{6}$/.test(state.theme.color)
      ? { color: state.theme.color } : null
    var usage = plainObject(state.usage) ? state.usage : ({})
    var today = root.wholeNumber(usage.today, 0, 1000000000), limit = root.wholeNumber(usage.limit, 1, 1000000000)
    return {
      configured: state.configured === true,
      cloud: state.cloud === true,
      demo: state.demo === true,
      devices: devices,
      groups: groups,
      error: state.error,
      cloudError: state.cloudError,
      lanError: state.lanError,
      lanHint: state.lanHint,
      theme: state.theme,
      usage: today !== null && limit !== null ? { today: today, limit: limit } : null
    }
  }

  // What a row shows for an index that has just gone away.
  readonly property var blank: ({ id: "", name: "", sku: "", members: [], supports: {}, tempRange: [2000, 9000],
                                  power: false, online: true, brightness: null, colorTemp: null, mode: "" })

  property string stateText: ""

  function applyState(text) {
    if (!text || text.trim() === "") return
    // The same bytes as last time change nothing: no new lists, no rows rebuilt.
    if (text !== root.stateText) {
      try {
        root.state = root.bounded(JSON.parse(text))
        root.stateText = text
      } catch (error) {
        return
      }
    }
    if (!cmdProcess.running && root.queue.length === 0) {
      root.overrides = ({})
      root.followOverrides = ({})
    }
  }

  // state.json, at most stateLimit bytes of it (see CappedFile). The helper
  // keeps it far smaller: it lists at most 64 + 128 LAN lights and what the
  // account holds, a few hundred bytes each.
  readonly property int stateLimit: 1048576

  CappedFile {
    id: stateFile
    path: root.statePath
    limit: root.stateLimit
    onLoaded: function(text) { root.applyState(text) }
    onFailed: function(tooLarge, missing) {
      // No file yet means not set up. A file past the limit is not read, and
      // a read that did not finish says nothing: in both cases the lights
      // last seen stay on screen rather than a setup form.
      if (missing && !tooLarge) {
        root.state = ({})
        root.stateText = ""
      } else if (tooLarge) {
        root.flash = "The state file is too large to read"
        flashTimer.restart()
      }
    }
  }

  // ---- commands ------------------------------------------------------

  property var queue: []

  // Commands that replace an older one still waiting for the same target.
  readonly property var coalescing: ({ "on": "power", "off": "power", "toggle": "power",
                                       "brightness": "brightness", "color": "look",
                                       "temp": "look", "scene": "look" })

  // Whether `count` more commands fit in the queue; says so when they do not.
  // Asked before an action that takes several, so it is done whole or not at
  // all, and before anything is changed on screen.
  function room(count, replaced) {
    if (root.queue.length - (replaced || 0) + count <= 32) return true
    root.flash = "Too many commands waiting"
    flashTimer.restart()
    return false
  }

  // A device id as the helper writes it: pairs of hex digits and colons.
  function isId(value) {
    return typeof value === "string" && /^[0-9A-F]{2}(:[0-9A-F]{2}){5,7}$/.test(value)
  }

  function run(args) {
    var kind = root.coalescing[args[0]]
    var next = root.queue
    if (kind) {
      next = next.filter(function(other) {
        return !(root.coalescing[other[0]] === kind && other[1] === args[1])
      })
    }
    // Clicks are the only source, and most replace one another; still, the
    // queue has an end.
    if (next.length >= 32) {
      root.flash = "Too many commands waiting"
      flashTimer.restart()
      return
    }
    next.push(args)
    root.queue = next
    pump()
  }

  // What the panel means by a target, said outright so the helper never has
  // to guess from a name: "all", "group:<name>" or "id:<device id>".
  function targetArg(target) {
    if (target === "all") return "all"
    for (var g = 0; g < root.groups.length; g++)
      if (root.groups[g].name === target) return "group:" + target
    return "id:" + target
  }

  // "--" before names and targets: a light or group called "-h" is a name,
  // not an option. theme and group take a subcommand first.
  function helperArgs(args) {
    var split = (args[0] === "theme" || args[0] === "group") ? 2 : 1
    return args.length > split ? args.slice(0, split).concat(["--"], args.slice(split)) : args
  }

  // A command line can be read by every local user for as long as the
  // process runs, and the panel's commands carry the names of lights, groups
  // and scenes. So the helper is started with one fixed argument and gets the
  // real ones as a line of JSON on stdin (the API key travels the same way).
  function pump() {
    if (cmdProcess.running || root.queue.length === 0) return
    cmdProcess.live = true
    cmdProcess.args = helperArgs(root.queue[0])
    cmdProcess.command = [root.cli, "--args-stdin"]
    root.queue = root.queue.slice(1)
    cmdErr.reset()
    cmdProcess.running = true
    cmdWatchdog.restart()  // each queued command gets its own time
  }

  function helperError(text, fallback) {
    var message = String(text || "").trim().replace(/^eld-govee: /, "")
    return message !== "" ? message.split("\n")[0].slice(0, root.maxMessage) : fallback
  }

  Process {
    id: cmdProcess
    property var args: []
    // True from the start of a run until its exit has been handled. A run
    // that could not be started reports no exit, only that it is not
    // running: that is caught below, so the queue behind it still moves.
    property bool live: false
    function ended(exitCode) {
      if (!live) return
      live = false
      // Errors from the network land in state.json; this catches the rest
      // (an unsupported action, say) without showing either twice.
      if (exitCode !== 0) {
        var message = root.helperError(cmdErr.text, "command failed")
        if (message !== root.errorText) {
          root.flash = message
          flashTimer.restart()
        }
      }
      if (root.queue.length === 0) {
        root.overrides = ({})
        root.followOverrides = ({})
        stateFile.read()
      }
      // Start the next one once this exit has fully settled.
      Qt.callLater(root.pump)
    }
    onRunningChanged: if (!running) Qt.callLater(function() { if (!cmdProcess.running) cmdProcess.ended(1) })
    running: false
    stdinEnabled: true
    onStarted: write(JSON.stringify(args) + "\n")
    stdout: Discard {}
    // The helper prints one short line on failure; see CappedText.
    stderr: CappedText { id: cmdErr; limit: 4096 }
    onExited: function(exitCode) { ended(exitCode) }
  }

  Timer {
    id: flashTimer
    interval: 6000
    onTriggered: root.flash = ""
  }

  function targetDevices(target) {
    if (target === "all") return root.visibleDevices
    for (var g = 0; g < root.groups.length; g++)
      if (root.groups[g].name === target)
        return root.allDevices.filter(function(d) { return root.groups[g].members.indexOf(d.id) >= 0 })
    return root.allDevices.filter(function(d) { return d.id === target })
  }

  function override(target, fields) {
    var next = Object.assign({}, root.overrides)
    var list = targetDevices(target)
    for (var i = 0; i < list.length; i++)
      next[list[i].id] = Object.assign({}, next[list[i].id] || {}, fields)
    root.overrides = next
  }

  function setPower(target, on) {
    override(target, { power: on })
    run([on ? "on" : "off", targetArg(target)])
  }

  function toggleLight(target) {
    var on = targetDevices(target).some(function(d) { return d.power === true })
    setPower(target, !on)
  }

  function setBrightness(target, level) {
    level = Math.max(1, Math.min(100, Math.round(level)))
    override(target, { brightness: level, power: true })
    run(["brightness", targetArg(target), String(level)])
  }

  function nudgeBrightness(target, delta) {
    var list = targetDevices(target).filter(function(d) { return d.power === true })
    if (list.length === 0) return
    var current = list[0].brightness || 50
    setBrightness(target, current + delta)
  }

  function setColor(target, hex) {
    override(target, { color: hex, mode: "color", power: true })
    run(["color", targetArg(target), hex])
  }

  function follows(target, stored) {
    var key = "t:" + target  // prefixed: a group may be called "constructor"
    return root.followOverrides[key] !== undefined ? root.followOverrides[key] : stored === true
  }

  // The helper installs or removes the Omarchy theme-set hook, and recolours
  // the lights that are on.
  function setFollow(target, follow) {
    var next = Object.assign({}, root.followOverrides)
    next["t:" + target] = follow
    root.followOverrides = next
    run(["theme", follow ? "follow" : "unfollow", targetArg(target)])
  }

  function setTemp(target, kelvin) {
    kelvin = Math.round(kelvin / 100) * 100
    override(target, { colorTemp: kelvin, mode: "temp", power: true })
    run(["temp", targetArg(target), String(kelvin)])
  }

  // An empty name goes back to the Govee (or model) name.
  function renameLight(device, field) {
    var name = field.text.trim().slice(0, 40)
    if (name !== device.name) {
      if (name !== "") override(device.id, { name: name })
      run(["rename", "id:" + device.id, name])
    }
    keyCatcher.forceActiveFocus()
  }

  function setScene(target, name) {
    override(target, { mode: "scene", power: true })
    run(["scene", targetArg(target), name])
  }

  // Lights that are on, for the bar's scroll wheel.
  function nudgeLitBrightness(delta) {
    var lit = root.visibleDevices.filter(function(d) {
      return d.power === true && d.online !== false && d.supports && d.supports.brightness
    })
    // All of them or none. Steps still waiting for the same lights are
    // replaced by these (see run), so they do not count against the room.
    var targets = {}
    for (var t = 0; t < lit.length; t++) targets["id:" + lit[t].id] = true
    var replaced = root.queue.filter(function(c) { return c[0] === "brightness" && targets[c[1]] === true }).length
    if (!root.room(lit.length, replaced)) return
    for (var i = 0; i < lit.length; i++) nudgeBrightness(lit[i].id, delta)
  }

  property real lastForcedPoll: 0

  function reloadState(maxAge) {
    if (pollProcess.running) return
    // "Now" (a key, a click, an IPC call) is honoured at most every two
    // seconds: each costs a scan, and a cloud request per cloud light.
    if (maxAge === 0) {
      if (Date.now() - root.lastForcedPoll < 2000) return
      root.lastForcedPoll = Date.now()
    }
    pollProcess.command = [root.cli, "poll", "--max-age", String(maxAge === undefined ? 60 : maxAge)]
    pollProcess.running = true
  }

  Process {
    id: pollProcess
    running: false
    stdout: Discard {}
    stderr: Discard {}
    onExited: stateFile.read()
  }

  // A helper that hangs (a dead network, a server that never finishes) must
  // not stall the panel: stop any run that takes far longer than it should.
  property string confirmForget: ""
  Timer {
    id: forgetTimer
    interval: 4000
    onTriggered: root.confirmForget = ""
  }

  Watchdog { id: cmdWatchdog; process: cmdProcess; seconds: 60 }
  Watchdog { process: pollProcess; seconds: 60 }
  Watchdog { process: sceneProcess; seconds: 60 }
  Watchdog { process: setupSave; seconds: 90 }

  Component.onCompleted: reloadState(root.backgroundCloudAge)

  Timer {
    interval: (root.opened ? 15 : root.backgroundSeconds) * 1000
    repeat: true
    running: root.configured
    onTriggered: root.reloadState(root.opened ? 60 : root.backgroundCloudAge)
  }

  // ---- scenes --------------------------------------------------------

  property var sceneLists: ({})
  property string sceneLoading: ""

  // Scene lists by target, under a prefixed key (a group may be called
  // "constructor"); undefined until loaded.
  function scenesFor(target) {
    return root.sceneLists["s:" + target]
  }

  function loadScenes(target) {
    if (root.scenesFor(target) !== undefined || sceneProcess.running) return
    root.sceneLoading = target
    sceneProcess.target = target
    sceneProcess.args = ["scenes", "--json", "--", root.targetArg(target)]
    sceneProcess.command = [root.cli, "--args-stdin"]
    sceneOut.reset()
    sceneErr.reset()
    sceneProcess.running = true
  }

  Process {
    id: sceneProcess
    property string target: ""
    property var args: []
    running: false
    stdinEnabled: true
    onStarted: write(JSON.stringify(args) + "\n")
    // At most 500 scenes of 60 characters from the helper, fresh or from its
    // cache, \u-escaped (twelve characters each at worst, about 380,000 in
    // all), so output arriving in pieces never splits a character; see
    // CappedText.
    stdout: CappedText { id: sceneOut; limit: 524288 }
    stderr: CappedText { id: sceneErr; limit: 4096 }
    // A run that could not be started reports no exit (see cmdProcess).
    onRunningChanged: if (!running) Qt.callLater(function() {
      if (!sceneProcess.running && root.sceneLoading !== "") root.sceneLoading = ""
    })
    onExited: function(exitCode) {
      // Lists for at most 64 targets are kept; past that all are let go and
      // loaded again when asked for.
      var next = Object.keys(root.sceneLists).length < 64 ? Object.assign({}, root.sceneLists) : ({})
      var scenes = []
      var failed = exitCode !== 0 || sceneOut.over
      try {
        var listed = !failed ? JSON.parse(sceneOut.text) : []
        for (var i = 0; Array.isArray(listed) && i < listed.length && scenes.length < 500; i++) {
          var s = listed[i]
          if (!root.plainObject(s) || typeof s.name !== "string" || s.name === "") continue
          var name = s.name.slice(0, root.maxText)
          scenes.push({ value: name, label: name + (s.kind === "diy" ? "  (DIY)" : s.kind === "snapshot" ? "  (snapshot)" : "") })
        }
      } catch (error) {
        scenes = []
        failed = true
      }
      // A load that failed is not remembered as "no scenes": the next time
      // the list is opened it is asked for again.
      if (!failed) next["s:" + target] = scenes
      root.sceneLists = next
      root.sceneLoading = ""
      if (exitCode !== 0) {
        root.flash = root.helperError(sceneErr.text, "could not load scenes")
        flashTimer.restart()
      }
    }
  }

  // ---- expansion, selection and the group editor ----------------------

  // "d:<id>" or "g:<name>": the row showing colour, white and scene controls.
  property string expanded: ""
  property int selectedIndex: 0
  property bool keyboardUsed: false
  // A text field in a row has focus: letters are typing, not shortcuts.
  property bool typing: false
  readonly property var rows: {
    var out = []
    for (var g = 0; g < root.groups.length; g++) out.push({ key: "g:" + root.groups[g].name, target: root.groups[g].name })
    for (var d = 0; d < root.devices.length; d++) out.push({ key: "d:" + root.devices[d].id, target: root.devices[d].id })
    return out
  }

  function expand(key, target) {
    root.expanded = root.expanded === key ? "" : key
    if (root.expanded !== "" && root.hasCloud) root.loadScenes(target)
  }

  property bool editing: false
  property string editingName: ""
  property var editorMembers: []

  function openEditor(group) {
    root.editingName = group ? group.name : ""
    root.editorMembers = group ? group.members.slice() : []
    groupNameField.text = root.editingName
    root.editing = true
    Qt.callLater(function() { groupNameField.forceActiveFocus() })
  }

  function closeEditor() {
    root.editing = false
    keyCatcher.forceActiveFocus()
  }

  function toggleMember(id) {
    var next = root.editorMembers.slice()
    var at = next.indexOf(id)
    if (at >= 0) next.splice(at, 1)
    else next.push(id)
    root.editorMembers = next
  }

  function saveGroup() {
    var name = groupNameField.text.trim().slice(0, 40)
    // Members go as explicit ids, like every other target (see targetArg).
    var members = root.editorMembers.filter(root.isId).map(function(id) { return "id:" + id })
    if (name === "" || members.length === 0) return
    var renamed = root.editingName !== "" && root.editingName.toLowerCase() !== name.toLowerCase()
    // Both commands of a rename or neither: never the removal alone.
    if (!root.room(renamed ? 2 : 1)) return
    if (renamed) run(["group", "remove", root.editingName])
    run(["group", "set", name].concat(members))
    root.closeEditor()
  }

  function deleteGroup() {
    if (root.editingName !== "") run(["group", "remove", root.editingName])
    root.closeEditor()
  }

  // ---- setup ---------------------------------------------------------

  property string setupBusy: ""
  property string setupError: ""
  property string setupDone: ""
  property bool changingKey: false
  readonly property bool settingUp: !root.configured || root.changingKey
  // The form can also go away from outside (the key set in a terminal): the
  // key field is emptied then as well.
  onSettingUpChanged: if (!settingUp) keyField.text = ""

  // A text field is writable only while its form is on screen and it has
  // the keyboard or the pointer. Qt before 6.12.1 has every writable text
  // field read the whole clipboard, synchronously, each time the clipboard
  // changes (QTBUG-149610), and this panel lives as long as the shell: a
  // huge or stalled selection in another app must not reach fields nobody
  // is using. (Hover counts so that a click lands where it was aimed: Qt
  // moves the cursor to the end when a field becomes writable.)
  function fieldWritable(field, shown) {
    return root.opened && shown && (field.activeFocus || field.hovered)
  }

  function connect(lanOnly) {
    if (setupSave.running) return
    var key = keyField.text.trim().slice(0, 128)
    if (!lanOnly && key === "") {
      root.setupError = "Paste the API key, or choose LAN only"
      return
    }
    root.setupError = ""
    root.setupBusy = lanOnly ? "Looking for lights on the network…" : "Checking the key with Govee…"
    setupSave.secret = lanOnly ? "" : key
    keyField.text = ""
    setupSave.command = lanOnly ? [root.cli, "setup-save", "--lan-only"] : [root.cli, "setup-save"]
    saveOut.reset()
    saveErr.reset()
    setupSave.running = true
  }

  // The key goes to the helper on stdin, never as an argument, and the field
  // is cleared as soon as it is sent.
  Process {
    id: setupSave
    property string secret: ""
    running: false
    stdinEnabled: true
    stdout: CappedText { id: saveOut; limit: 4096 }
    stderr: CappedText { id: saveErr; limit: 4096 }
    onStarted: {
      write(secret + "\n")
      secret = ""
    }
    // Also when it never started, which may not report an exit.
    onRunningChanged: if (!running) {
      secret = ""
      Qt.callLater(function() { if (!setupSave.running) root.setupBusy = "" })
    }
    onExited: function(exitCode) {
      root.setupBusy = ""
      if (exitCode !== 0) {
        root.setupError = root.helperError(saveErr.text, "Setup failed")
        return
      }
      try {
        var result = JSON.parse(saveOut.text)
        var count = root.wholeNumber(result.devices, 0, 100000) || 0
        root.setupDone = count + (count === 1 ? " light" : " lights") + " found"
          + (result.keyStore === "keyring" ? " · key stored in your keyring"
             : result.keyStore === "file" ? " · key stored in your config file" : " · LAN only")
      } catch (error) {
        root.setupDone = "Connected"
      }
      setupDoneTimer.restart()
      root.changingKey = false
      stateFile.read()
    }
  }

  Timer {
    id: setupDoneTimer
    interval: 8000
    onTriggered: root.setupDone = ""
  }

  onOpenedChanged: {
    if (opened) {
      root.reloadState(30)
      if (root.selectedIndex >= root.rows.length) root.selectedIndex = 0
    } else {
      root.expanded = ""
      root.keyboardUsed = false
      root.typing = false
      root.changingKey = false
      root.setupError = ""
      keyField.text = ""
      if (root.editing) root.closeEditor()
    }
  }

  // ---- look ----------------------------------------------------------

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property color surface: Util.alpha(foreground, 0.05)

  readonly property var swatches: ["#ff0000", "#ff7a00", "#ffd000", "#00ff40", "#00e5ff",
                                   "#0040ff", "#8a2be2", "#ff2d95", "#ffffff"]

  // Approximate colour of white light at a temperature (Tanner Helland).
  function kelvinColor(kelvin) {
    var t = kelvin / 100
    var r = t <= 66 ? 255 : 329.698727446 * Math.pow(t - 60, -0.1332047592)
    var g = t <= 66 ? 99.4708025861 * Math.log(t) - 161.1195681661
                    : 288.1221695283 * Math.pow(t - 60, -0.0755148492)
    var b = t >= 66 ? 255 : t <= 19 ? 0 : 138.5177312231 * Math.log(t - 10) - 305.0447927307
    function c(v) { return Math.max(0, Math.min(255, v)) / 255 }
    return Qt.rgba(c(r), c(g), c(b), 1)
  }

  function lightColor(device) {
    if (!device || device.power !== true || device.online === false) return Util.alpha(root.foreground, 0.15)
    if (device.mode === "temp" && device.colorTemp) return kelvinColor(device.colorTemp)
    if (device.mode === "color" && device.color) return device.color
    return Commons.Color.accent
  }

  function describe(device) {
    if (device.online === false) return "offline"
    var parts = []
    if (device.power === true) {
      if (typeof device.brightness === "number" && device.supports.brightness) parts.push(device.brightness + "%")
      if (device.mode === "temp" && device.colorTemp) parts.push(device.colorTemp + "K")
      else if (device.mode === "scene") parts.push("scene")
    } else if (device.power === false) {
      parts.push("off")
    }
    parts.push(device.lan ? "LAN" : "cloud")
    if (device.hidden) parts.push("hidden")
    // Still called by its model number: point at the rename field.
    if (!device.cloud && device.name.indexOf(device.sku + " ") === 0) parts.push("click to rename")
    return parts.join(" · ")
  }

  component ActionButton: Button {
    property string label: ""
    property bool outlined: false
    signal triggered()

    text: label
    bordered: outlined
    foreground: root.foreground
    accent: Commons.Color.accent
    fontFamily: root.fontFamily
    fontSize: Style.font.bodySmall
    opacity: enabled ? 1 : 0.4
    onClicked: if (enabled) triggered()
  }

  // A child is asked to stop when its time is up, and killed eight seconds
  // later if it is still there, so one that ignores the request cannot hold
  // the queue behind it. Eight, because the helper allows itself six to roll
  // back once told to stop (LEAVE_GRACE in bin/eld-govee), and its own run
  // limits (RUN_LIMITS there) are below the times given here, so its rollback
  // normally comes first. The kill is for the run that was asked to stop and
  // no other: it is called off the moment that run ends.
  component Watchdog: Timer {
    id: watchdog
    property var process: null
    property int seconds: 60
    property Timer kill: Timer {
      interval: 8000
      onTriggered: if (watchdog.process && watchdog.process.running) watchdog.process.signal(9)
    }
    property Connections ended: Connections {
      target: watchdog.process
      function onRunningChanged() { if (!watchdog.process.running) watchdog.kill.stop() }
    }
    interval: seconds * 1000
    running: process !== null && process.running
    onTriggered: {
      if (!process) return
      process.running = false
      kill.restart()
    }
  }

  // Text to the clipboard on wl-copy's stdin, not its command line, which
  // stays readable by other users for as long as it holds the clipboard.
  function copyText(text) {
    if (copyProcess.running || text === "") return
    copyProcess.text = text.slice(0, 1024)
    copyProcess.stdinEnabled = true
    copyProcess.running = true
  }

  Process {
    id: copyProcess
    property string text: ""
    command: ["wl-copy"]
    running: false
    stdinEnabled: true
    stdout: Discard {}
    stderr: Discard {}
    onStarted: {
      write(text)
      stdinEnabled = false  // end of input
    }
  }

  Watchdog { process: copyProcess; seconds: 10 }

  component Caption: Text {
    textFormat: Text.PlainText
    color: root.dim
    font.family: root.fontFamily
    font.pixelSize: Style.font.bodySmall
    wrapMode: Text.WordWrap
  }

  component LinkText: Text {
    signal activated()
    textFormat: Text.PlainText
    color: root.dim
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
    font.underline: linkMouse.containsMouse
    MouseArea {
      id: linkMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: parent.activated()
    }
  }

  // A rainbow strip: click or drag to pick a saturated colour.
  component HueStrip: Item {
    id: strip
    signal picked(string hex)
    implicitHeight: Style.space(20)

    function colorAt(x) {
      return String(Qt.hsva(Math.max(0, Math.min(0.999, x / width)), 1, 1, 1))
    }

    Rectangle {
      anchors.fill: parent
      radius: Math.min(Style.cornerRadius, height / 2)
      gradient: Gradient {
        orientation: Gradient.Horizontal
        GradientStop { position: 0.0; color: "#ff0000" }
        GradientStop { position: 0.17; color: "#ffff00" }
        GradientStop { position: 0.33; color: "#00ff00" }
        GradientStop { position: 0.5; color: "#00ffff" }
        GradientStop { position: 0.67; color: "#0000ff" }
        GradientStop { position: 0.83; color: "#ff00ff" }
        GradientStop { position: 1.0; color: "#ff0000" }
      }
    }

    Rectangle {
      id: marker
      visible: hueMouse.pressed
      width: Style.space(4)
      height: parent.height + Style.space(4)
      anchors.verticalCenter: parent.verticalCenter
      x: Math.max(0, Math.min(parent.width - width, hueMouse.mouseX - width / 2))
      color: root.foreground
      radius: width / 2
    }

    MouseArea {
      id: hueMouse
      anchors.fill: parent
      cursorShape: Qt.PointingHandCursor
      onReleased: function(mouse) { strip.picked(strip.colorAt(mouse.x)) }
    }
  }

  // Colour, white and scene controls for a light or a group.
  component LookControls: Column {
    id: look
    property string target: ""
    property var supports: ({})
    property var tempRange: [2000, 9000]
    property int colorTemp: 0
    property bool follows: false
    spacing: Style.space(8)

    Flow {
      visible: look.supports.color === true
      width: parent.width
      spacing: Style.space(6)
      Repeater {
        model: root.swatches
        Rectangle {
          required property string modelData
          width: Style.space(26)
          height: width
          radius: width / 2
          color: modelData
          border.width: swatchMouse.containsMouse ? Math.max(1, Style.space(2)) : 1
          border.color: swatchMouse.containsMouse ? root.foreground : Util.alpha(root.foreground, 0.25)
          MouseArea {
            id: swatchMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.setColor(look.target, parent.modelData)
          }
        }
      }
    }

    HueStrip {
      visible: look.supports.color === true
      width: parent.width
      onPicked: function(hex) { root.setColor(look.target, hex) }
    }

    Row {
      visible: look.supports.temp === true
      width: parent.width
      spacing: Style.space(8)
      Caption {
        id: warmLabel
        text: "Warm"
        wrapMode: Text.NoWrap
        anchors.verticalCenter: parent.verticalCenter
      }
      PanelSlider {
        bar: root.bar
        width: parent.width - warmLabel.width - coolLabel.width - parent.spacing * 2
        anchors.verticalCenter: parent.verticalCenter
        minimum: look.tempRange[0]
        maximum: look.tempRange[1]
        step: 100
        integer: true
        value: look.colorTemp > 0 ? look.colorTemp : Math.round((look.tempRange[0] + look.tempRange[1]) / 2)
        fillColor: root.kelvinColor(liveValue)
        onReleased: function(value) { root.setTemp(look.target, value) }
      }
      Caption {
        id: coolLabel
        text: "Cool"
        wrapMode: Text.NoWrap
        anchors.verticalCenter: parent.verticalCenter
      }
    }

    SearchableDropdown {
      visible: look.supports.scenes === true && root.hasCloud
      width: parent.width
      showLabel: false
      triggerLabel: root.sceneLoading === look.target ? "Loading scenes…"
                    : (root.scenesFor(look.target) || []).length ? "Scene…" : "No scenes"
      placeholderText: "Search scenes..."
      fontFamily: root.fontFamily
      options: root.scenesFor(look.target) || []
      onChanged: function(value) { if (value !== "") root.setScene(look.target, value) }
    }

    // The Omarchy theme's colour: the dot applies it once, the switch keeps
    // it in step with every theme change.
    Item {
      visible: look.supports.color === true && root.themeColor !== ""
      width: parent.width
      height: Math.max(themeText.implicitHeight, followSwitch.implicitHeight)

      Rectangle {
        id: themeDot
        width: Style.space(26)
        height: width
        radius: width / 2
        color: root.themeColor
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        border.width: themeMouse.containsMouse ? Math.max(1, Style.space(2)) : 1
        border.color: themeMouse.containsMouse ? root.foreground : Util.alpha(root.foreground, 0.25)
        MouseArea {
          id: themeMouse
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onClicked: root.setColor(look.target, root.themeColor)
        }
      }

      Column {
        id: themeText
        anchors.left: themeDot.right
        anchors.leftMargin: Style.space(10)
        anchors.right: followSwitch.left
        anchors.rightMargin: Style.space(8)
        anchors.verticalCenter: parent.verticalCenter
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: "Follow theme"
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          elide: Text.ElideRight
        }
        Caption {
          width: parent.width
          text: "Changes colour with your Omarchy theme"
          font.pixelSize: Style.font.caption
        }
      }

      ToggleSwitch {
        id: followSwitch
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        checked: root.follows(look.target, look.follows)
        foreground: root.foreground
        cursorRing: false
        onToggled: root.setFollow(look.target, !root.follows(look.target, look.follows))
      }
    }
  }

  // One light or group: a dot in its current colour, name, state, switch,
  // and a brightness slider while it is on.
  component LightRow: Rectangle {
    id: row
    property string key: ""
    property string target: ""
    property string title: ""
    property string subtitle: ""
    property color dot: "transparent"
    property bool isOn: false
    property bool online: true
    property bool hasBrightness: false
    property int brightness: 100
    property bool selected: false
    property bool isExpanded: false
    property bool expandable: false
    default property alias extra: extraColumn.data

    width: parent ? parent.width : 0
    height: rowColumn.implicitHeight + Style.space(16)
    radius: Style.cornerRadius
    color: row.selected ? Util.alpha(root.foreground, 0.09) : root.surface
    border.width: row.selected && root.keyboardUsed ? Math.max(1, Style.space(2)) : 0
    border.color: Commons.Color.accent
    opacity: row.online ? 1 : 0.5

    Column {
      id: rowColumn
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.margins: Style.space(8)
      spacing: Style.space(6)

      Item {
        width: parent.width
        height: Math.max(titleColumn.implicitHeight, powerSwitch.implicitHeight)

        Rectangle {
          id: dotItem
          width: Style.space(14)
          height: width
          radius: width / 2
          color: row.dot
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          border.width: 1
          border.color: Util.alpha(root.foreground, 0.2)
        }

        Column {
          id: titleColumn
          anchors.left: dotItem.right
          anchors.leftMargin: Style.space(10)
          anchors.right: powerSwitch.left
          anchors.rightMargin: Style.space(8)
          anchors.verticalCenter: parent.verticalCenter

          Text {
            width: parent.width
            textFormat: Text.PlainText
            text: row.title
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
            elide: Text.ElideRight
          }
          Text {
            width: parent.width
            textFormat: Text.PlainText
            text: row.subtitle + (row.expandable ? (row.isExpanded ? "  ▴" : "  ▾") : "")
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
          }
        }

        MouseArea {
          anchors.left: parent.left
          anchors.right: powerSwitch.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          cursorShape: row.expandable ? Qt.PointingHandCursor : Qt.ArrowCursor
          onClicked: if (row.expandable) root.expand(row.key, row.target)
        }

        ToggleSwitch {
          id: powerSwitch
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          checked: row.isOn
          foreground: root.foreground
          cursorRing: false
          onToggled: root.setPower(row.target, !row.isOn)
        }
      }

      PanelSlider {
        visible: row.hasBrightness && row.isOn && row.online
        width: parent.width
        bar: root.bar
        minimum: 1
        maximum: 100
        step: 5
        integer: true
        value: row.brightness
        onReleased: function(value) { root.setBrightness(row.target, value) }
      }

      Column {
        id: extraColumn
        visible: row.isExpanded
        width: parent.width
        spacing: Style.space(8)
        topPadding: Style.space(4)
      }
    }
  }

  readonly property int cardWidth: Style.space(440)

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.hostWidget || root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(root.cardWidth)
    contentHeight: panel.fittedContentHeight(
      headerRow.implicitHeight + Style.space(10) + content.implicitHeight, Style.space(900))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: root.settingUp || root.editing || root.typing

      onCloseRequested: {
        if (root.expanded !== "") root.expanded = ""
        else root.close()
      }
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onMoveRequested: function(dx, dy) {
        if (root.rows.length === 0) return
        root.keyboardUsed = true
        if (dy !== 0)
          root.selectedIndex = Math.max(0, Math.min(root.rows.length - 1, root.selectedIndex + dy))
        else if (dx !== 0)
          root.nudgeBrightness(root.rows[root.selectedIndex].target, dx * 10)
      }
      onActivateRequested: {
        if (root.rows.length > 0) root.toggleLight(root.rows[root.selectedIndex].target)
      }
      onTextKey: function(text) {
        var key = text.toLowerCase()
        var row = root.rows[root.selectedIndex]
        if (key === "a") root.setPower("all", !root.anyOn)
        else if (key === "e" && row) root.expand(row.key, row.target)
        else if (key === "r") root.reloadState(0)
      }

      Column {
        id: panelBody
        anchors.fill: parent
        spacing: Style.space(10)

        // ---- header ----
        Row {
          id: headerRow
          width: parent.width
          spacing: Style.space(8)

          Text {
            textFormat: Text.PlainText
            width: parent.width - headerActions.width - parent.spacing
            anchors.verticalCenter: parent.verticalCenter
            text: "GOVEE" + (root.configured && root.visibleDevices.length
                             ? "  ·  " + root.onCount + "/" + root.visibleDevices.length + " ON" : "")
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.subtitle
            font.bold: true
            elide: Text.ElideRight
          }

          Row {
            id: headerActions
            spacing: Style.space(6)

            ActionButton {
              visible: root.configured && !root.settingUp && root.visibleDevices.length > 0
              label: "All on"
              outlined: true
              onTriggered: root.setPower("all", true)
            }
            ActionButton {
              visible: root.configured && !root.settingUp && root.visibleDevices.length > 0
              label: "All off"
              outlined: true
              onTriggered: root.setPower("all", false)
            }
          }
        }

        Flickable {
          id: bodyScroll
          width: parent.width
          height: parent.height - headerRow.height - panelBody.spacing
          contentHeight: content.implicitHeight
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          interactive: contentHeight > height
          ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

          Column {
            id: content
            width: bodyScroll.width
            spacing: Style.space(8)

            Caption {
              visible: root.setupDone !== ""
              width: parent.width
              text: root.setupDone
            }

            // ---- errors ----
            Rectangle {
              visible: root.errorText !== "" || root.flash !== ""
              width: parent.width
              height: visible ? errorRow.implicitHeight + Style.space(16) : 0
              radius: Style.cornerRadius
              color: Util.alpha(root.urgent, 0.12)

              Row {
                id: errorRow
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.margins: Style.space(8)
                spacing: Style.space(8)

                Caption {
                  width: parent.width - dismissButton.width - parent.spacing
                  anchors.verticalCenter: parent.verticalCenter
                  text: root.flash !== "" ? root.flash : root.errorText
                  color: root.urgent
                }
                ActionButton {
                  id: dismissButton
                  label: "Dismiss"
                  outlined: true
                  onTriggered: {
                    root.flash = ""
                    if (root.errorText !== "") root.run(["dismiss"])
                  }
                }
              }
            }

            Caption {
              visible: root.configured && !root.settingUp && (root.state.cloudError || "") !== ""
              width: parent.width
              text: "Govee cloud: " + (root.state.cloudError || "")
              color: root.urgent
            }

            Caption {
              visible: root.configured && !root.settingUp && (root.state.lanError || "") !== ""
              width: parent.width
              text: "Local network: " + (root.state.lanError || "")
              color: root.urgent
            }

            // The most common reason nothing shows up on the LAN.
            Rectangle {
              visible: root.configured && !root.settingUp && (root.state.lanHint || "") !== ""
              width: parent.width
              height: visible ? hintColumn.implicitHeight + Style.space(16) : 0
              radius: Style.cornerRadius
              color: root.surface

              Column {
                id: hintColumn
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.margins: Style.space(8)
                spacing: Style.space(6)

                Caption {
                  width: parent.width
                  text: "No light answered on the local network. Your firewall drops their "
                      + "replies; to control lights locally (faster, no cloud), run:"
                }
                Text {
                  width: parent.width
                  textFormat: Text.PlainText
                  wrapMode: Text.WrapAnywhere
                  text: root.state.lanHint || ""
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                }
                ActionButton {
                  label: "Copy command"
                  outlined: true
                  onTriggered: root.copyText(root.state.lanHint || "")
                }
                Caption {
                  width: parent.width
                  text: "The rule stays until you remove it, and lets that whole subnet reach this "
                      + "port. Also turn on LAN Control for each light in the Govee app."
                  font.pixelSize: Style.font.caption
                }
              }
            }

            // ---- setup ----
            Rectangle {
              visible: root.settingUp
              width: parent.width
              height: visible ? setupColumn.implicitHeight + Style.space(24) : 0
              radius: Style.cornerRadius
              color: root.surface

              Column {
                id: setupColumn
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: Style.space(12)
                spacing: Style.space(8)

                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                  text: root.changingKey ? "Change the Govee API key" : "Connect your Govee lights"
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  font.bold: true
                }
                Caption {
                  width: parent.width
                  text: "Lights with LAN Control turned on work locally without a key. For every "
                      + "other light, and for names and scenes, paste a Govee API key: Govee Home "
                      + "app → Profile → Settings → Apply for API Key. It arrives by email.\n\n"
                      + "The key is kept in your keyring (or a file only you can read)."
                }
                TextField {
                  id: keyField
                  readOnly: !root.fieldWritable(this, root.settingUp)
                  maximumLength: 128  // the longest key the helper accepts
                  width: parent.width
                  password: true
                  placeholderText: "API key (paste with Super+V)"
                  foreground: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  onAccepted: root.connect(false)
                  Keys.onEscapePressed: {
                    text = ""  // the key never outlives the form
                    if (root.changingKey) root.changingKey = false
                    else root.close()
                  }
                }
                Caption {
                  visible: root.setupError !== "" || root.setupBusy !== ""
                  width: parent.width
                  text: root.setupError !== "" ? root.setupError : root.setupBusy
                  color: root.setupError !== "" ? root.urgent : root.dim
                }
                Row {
                  spacing: Style.space(6)
                  ActionButton {
                    label: "Connect"
                    enabled: !setupSave.running
                    onTriggered: root.connect(false)
                  }
                  ActionButton {
                    visible: !root.changingKey
                    label: "LAN only"
                    outlined: true
                    enabled: !setupSave.running
                    onTriggered: root.connect(true)
                  }
                  ActionButton {
                    visible: root.changingKey
                    label: "Cancel"
                    outlined: true
                    enabled: !setupSave.running
                    onTriggered: {
                      keyField.text = ""
                      root.setupError = ""
                      root.changingKey = false
                    }
                  }
                }
              }
            }

            // ---- group editor ----
            Rectangle {
              visible: root.editing
              width: parent.width
              height: visible ? editorColumn.implicitHeight + Style.space(24) : 0
              radius: Style.cornerRadius
              color: root.surface

              Column {
                id: editorColumn
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: Style.space(12)
                spacing: Style.space(8)

                Text {
                  textFormat: Text.PlainText
                  text: root.editingName !== "" ? "Edit group" : "New group"
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  font.bold: true
                }
                TextField {
                  id: groupNameField
                  readOnly: !root.fieldWritable(this, root.editing)
                  maximumLength: 40
                  width: parent.width
                  placeholderText: "Name, e.g. Office"
                  foreground: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  onAccepted: root.saveGroup()
                  Keys.onEscapePressed: root.closeEditor()
                }
                Repeater {
                  // Rows exist only while they can be seen: a closed panel
                  // holds no per-light items and rebuilds none.
                  // By count, not by list: a refresh then updates the rows in
                  // place instead of destroying and rebuilding every one.
                  model: root.opened && root.editing ? root.allDevices.length : 0
                  Item {
                    required property int index
                    readonly property var modelData: root.allDevices[index] || root.blank
                    width: editorColumn.width
                    height: memberSwitch.implicitHeight
                    Text {
                      anchors.left: parent.left
                      anchors.right: memberSwitch.left
                      anchors.verticalCenter: parent.verticalCenter
                      textFormat: Text.PlainText
                      text: parent.modelData.name
                      color: root.foreground
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.bodySmall
                      elide: Text.ElideRight
                    }
                    ToggleSwitch {
                      id: memberSwitch
                      anchors.right: parent.right
                      checked: root.editorMembers.indexOf(parent.modelData.id) >= 0
                      foreground: root.foreground
                      cursorRing: false
                      onToggled: root.toggleMember(parent.modelData.id)
                    }
                  }
                }
                Row {
                  spacing: Style.space(6)
                  ActionButton {
                    label: "Save"
                    enabled: groupNameField.text.trim() !== "" && root.editorMembers.length > 0
                    onTriggered: root.saveGroup()
                  }
                  ActionButton {
                    label: "Cancel"
                    outlined: true
                    onTriggered: root.closeEditor()
                  }
                  ActionButton {
                    visible: root.editingName !== ""
                    label: "Delete group"
                    outlined: true
                    onTriggered: root.deleteGroup()
                  }
                }
              }
            }

            Caption {
              visible: root.configured && !root.settingUp && root.devices.length === 0
              width: parent.width
              horizontalAlignment: Text.AlignHCenter
              text: root.hasCloud ? "No lights on this Govee account yet."
                                  : "No lights answered on the network. Turn on LAN Control "
                                    + "for each light in the Govee Home app."
            }

            // ---- groups ----
            PanelSectionHeader {
              visible: root.configured && !root.settingUp && !root.editing && root.groups.length > 0
              text: "GROUPS"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Repeater {
              model: root.opened && root.configured && !root.settingUp && !root.editing ? root.groups.length : 0

              LightRow {
                id: groupRow
                required property int index
                readonly property var modelData: root.groups[index] || root.blank
                key: "g:" + modelData.name
                target: modelData.name
                title: modelData.name
                subtitle: modelData.onCount + " of " + modelData.members.length + " on"
                          + (modelData.power && typeof modelData.brightness === "number"
                             ? " · " + modelData.brightness + "%" : "")
                dot: modelData.power ? Commons.Color.accent : Util.alpha(root.foreground, 0.15)
                isOn: modelData.power
                hasBrightness: modelData.supports.brightness === true
                brightness: modelData.brightness || 100
                selected: root.selectedIndex === index
                expandable: true
                isExpanded: root.expanded === key

                // Built only for the row that is open: swatches, sliders and
                // the scene list for every row would be most of the panel.
                Loader {
                  width: parent.width
                  active: groupRow.isExpanded
                  sourceComponent: LookControls {
                    width: parent ? parent.width : 0
                    target: groupRow.target
                    supports: groupRow.modelData.supports
                    follows: groupRow.modelData.followsTheme === true
                  }
                }
                ActionButton {
                  label: "Edit group"
                  outlined: true
                  onTriggered: root.openEditor(groupRow.modelData)
                }
              }
            }

            // ---- lights ----
            PanelSectionHeader {
              visible: root.configured && !root.settingUp && !root.editing && root.devices.length > 0
              text: "LIGHTS"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Repeater {
              model: root.opened && root.configured && !root.settingUp && !root.editing ? root.devices.length : 0

              LightRow {
                id: deviceRow
                required property int index
                readonly property var modelData: root.devices[index] || root.blank
                key: "d:" + modelData.id
                target: modelData.id
                title: modelData.name
                subtitle: root.describe(modelData)
                dot: root.lightColor(modelData)
                isOn: modelData.power === true
                online: modelData.online !== false
                hasBrightness: modelData.supports.brightness === true
                brightness: typeof modelData.brightness === "number" ? modelData.brightness : 100
                selected: root.selectedIndex === index + root.groups.length
                expandable: true
                isExpanded: root.expanded === key

                Loader {
                  width: parent.width
                  active: deviceRow.isExpanded
                  sourceComponent: LookControls {
                    width: parent ? parent.width : 0
                    target: deviceRow.target
                    supports: deviceRow.modelData.supports
                    tempRange: deviceRow.modelData.tempRange || [2000, 9000]
                    colorTemp: deviceRow.modelData.mode === "temp" ? (deviceRow.modelData.colorTemp || 0) : 0
                    follows: deviceRow.modelData.followsTheme === true
                  }
                }
                // LAN-only lights only know their model number; let them
                // have a real name. Enter or Save stores it, Esc puts it back.
                Row {
                  width: parent.width
                  spacing: Style.space(6)

                  Caption {
                    id: nameLabel
                    text: "Name"
                    wrapMode: Text.NoWrap
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  TextField {
                    id: nameField
                    readOnly: !root.fieldWritable(this, deviceRow.isExpanded)
                    maximumLength: 40
                    width: parent.width - nameLabel.width - saveName.width - parent.spacing * 2
                    anchors.verticalCenter: parent.verticalCenter
                    // The row now lives across refreshes: a new reading must
                    // not overwrite a name that is being typed.
                    property string storedName: deviceRow.modelData.name
                    onStoredNameChanged: if (!activeFocus) text = storedName
                    Component.onCompleted: text = storedName
                    placeholderText: "e.g. Floor lamp"
                    foreground: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    onActiveFocusChanged: root.typing = activeFocus
                    onAccepted: root.renameLight(deviceRow.modelData, nameField)
                    Keys.onEscapePressed: {
                      text = deviceRow.modelData.name
                      keyCatcher.forceActiveFocus()
                    }
                  }
                  ActionButton {
                    id: saveName
                    anchors.verticalCenter: parent.verticalCenter
                    label: "Save"
                    enabled: nameField.text.trim() !== deviceRow.modelData.name
                    onTriggered: root.renameLight(deviceRow.modelData, nameField)
                  }
                }
                Row {
                  spacing: Style.space(6)
                  ActionButton {
                    label: deviceRow.modelData.hidden ? "Unhide" : "Hide"
                    outlined: true
                    onTriggered: root.run([deviceRow.modelData.hidden ? "unhide" : "hide", "id:" + deviceRow.target])
                  }
                  // A LAN-only light that is gone, or was never real. A second
                  // click confirms: a light that is only unplugged comes back.
                  ActionButton {
                    visible: deviceRow.modelData.cloud !== true && deviceRow.modelData.online === false
                    label: root.confirmForget === deviceRow.target ? "Click again to forget" : "Forget"
                    outlined: true
                    onTriggered: {
                      if (root.confirmForget === deviceRow.target) {
                        root.confirmForget = ""
                        root.run(["forget", "id:" + deviceRow.target])
                      } else {
                        root.confirmForget = deviceRow.target
                        forgetTimer.restart()
                      }
                    }
                  }
                  Caption {
                    anchors.verticalCenter: parent.verticalCenter
                    text: deviceRow.modelData.sku + (deviceRow.modelData.lan ? " · LAN Control" : " · cloud only")
                    font.pixelSize: Style.font.caption
                  }
                }
              }
            }

            // ---- footer ----
            Item {
              visible: root.configured && !root.settingUp
              width: parent.width
              height: Style.space(4)
            }

            Row {
              visible: root.configured && !root.settingUp && !root.editing
              width: parent.width
              spacing: Style.space(14)

              LinkText {
                text: "New group"
                visible: root.allDevices.length > 1
                onActivated: root.openEditor(null)
              }
              LinkText {
                text: "Leave demo"
                visible: root.demo
                onActivated: root.run(["demo", "off"])
              }
              LinkText {
                text: root.hasCloud ? "Change API key" : "Add API key"
                visible: !root.demo
                onActivated: {
                  root.changingKey = true
                  Qt.callLater(function() { keyField.forceActiveFocus() })
                }
              }
              LinkText {
                text: "Refresh"
                onActivated: root.reloadState(0)
              }
            }

            Caption {
              visible: root.configured && !root.settingUp
              width: parent.width
              font.pixelSize: Style.font.caption
              text: (root.demo ? "Demo mode: made-up lights  ·  " : "")
                  + (root.hasCloud && !root.demo && root.state.usage
                     ? root.state.usage.today + " of " + root.state.usage.limit + " cloud requests today  ·  " : "")
                  + "↑↓ select · Enter switch · ←→ dim · E colours · A all"
            }

            LinkText {
              visible: root.pluginVersion !== ""
              text: "Govee plugin " + root.pluginVersion
              onActivated: if (root.releaseUrl !== "") Qt.openUrlExternally(root.releaseUrl)
            }
          }
        }
      }
    }
  }
}
