import QtQuick
import Quickshell
import Quickshell.Io
import qs.Ui
import "Model.js" as Model

// Bar widget for local llama.cpp llama-servers (Motri), single-model and router mode.
// Data comes only from bin/llama-info.sh, which caps, validates and re-shapes every response.
// This file still treats that JSON as untrusted: a size-bounded read (no StdioCollector; the
// budget counts UTF-16 characters, the helper's own caps count bytes), the schema check in
// Model.validate(), and Model.plain() before any string reaches a host-rendered sink
// (WidgetButton text and tooltip).
//
// Swap guard: a start or load while another model holds the GPU becomes an explicit switch
// (Model.plan): release the holders one step at a time, wait until a poll shows each release,
// re-plan on that poll before the last step, then start or load the target. The decisions are
// pure functions in Model.js (startSwap, stepExit, swapTick; tests/tst_model.qml); this file
// only runs the steps and polls. It fails closed: a port whose state is not fully known, or a
// status older than two poll intervals, refuses the click. One action at a time; a second click
// while one runs is ignored. Both helpers start with a minimal environment (Model.helperEnv).
BarWidget {
  id: root
  moduleName: "io.github.miloscvetkovicdev.motri"

  // Plugin folder on disk, for the helper scripts ("" when it is not a usable local path)
  readonly property string dir: Model.localPath(Qt.resolvedUrl(".").toString())
  readonly property var portsCfg: Model.parsePorts(setting("ports", "9931"))
  readonly property var unitsCfg: Model.parseUnits(setting("units", "9931=llama"))
  readonly property var programCfg: Model.parseProgram(setting("serverProgram", ""))
  readonly property string configError: portsCfg.error || unitsCfg.error || programCfg.error
    || (root.dir === "" ? "the plugin folder is not a local path the helpers can run from" : "")
  readonly property string portsArg: portsCfg.ports.join(",")
  readonly property string unitsArg: Model.unitsArg(unitsCfg.map)
  // What a poll asks for. A status that was asked for with other ports or units decides no click:
  // the commands follow the current settings (Model.statusAt)
  readonly property string asking: portsArg + " " + unitsArg
  readonly property int pollMs: 1000 * Model.clampInt(setting("pollSeconds", 3), 2, 60, 3)

  // Fixture state for `omarchy agent look plugin <dir> --set demo=<name>` (Model.demo): no helper
  // process runs and every action is ignored. An unknown name shows the helper-error look.
  property string demo: ""

  property var info: null         // last validated status (Model.validate)
  property real infoAt: 0         // when the poll behind `info` started (ms); 0: see Model.statusAt
  property var gpu: null          // GPU sample of the last answer (full polls only, else null)
  property var rates: ({})        // live tokens/s per instance key
  property var samples: ({})      // last n_decoded sample per instance key
  property var roles: ({})        // last seen role per port, for Model.plan
  property var swap: null         // {steps, index, phase, since, failed, label} while switching
  property string selected: ""    // instance key the panel's snippets follow
  property string updatedAt: ""
  property string flash: ""       // short confirmation shown in the panel
  readonly property bool ctlBusy: ctlProc.running
  readonly property bool swapping: swap !== null && swap.failed === ""

  readonly property var sum: Model.summary(info, rates, swap, roles)
  readonly property var holders: Model.holders(info, roles)
  readonly property var helperEnv: Model.helperEnv(function(k) { return Quickshell.env(k) })
  readonly property bool busy: {
    var ins = Model.instances(info, roles)
    for (var i = 0; i < ins.length; i++)
      if (["generating", "prefill", "loading", "starting"].indexOf(ins[i].state) >= 0) return true
    return false
  }
  readonly property bool allOff: {
    if (!info || info.error || !info.servers) return false
    for (var i = 0; i < info.servers.length; i++) if (info.servers[i].server !== "off") return false
    return true
  }

  readonly property bool opened: panelLoader.item
    ? panelLoader.item.opened === true
    : false
  readonly property bool popoutSwitchClosing: panelLoader.item
    ? panelLoader.item.popoutSwitchClosing === true
    : false

  function open() {
    if (panelLoader.item) panelLoader.item.open()
  }

  function close() {
    if (panelLoader.item) panelLoader.item.close()
  }

  function toggle() {
    if (panelLoader.item) panelLoader.item.toggle()
  }

  function closeForPopoutSwitch() {
    if (panelLoader.item) panelLoader.item.closeForPopoutSwitch()
  }

  function injectPanel() {
    if (!panelLoader.item) return
    panelLoader.item.bar = root.bar
    panelLoader.item.anchorItem = button
    panelLoader.item.hostWidget = root
  }

  // Single-flight poll of every configured port. "full" (panel open) adds per-model /props and
  // the GPU sample.
  function poll() {
    if (root.demo !== "" || infoProc.running) return
    if (root.configError) {
      root.accept({ error: root.configError }, Date.now())
      return
    }
    infoProc.startedAt = Date.now()
    infoProc.askedFor = root.asking
    infoProc.mode = root.opened ? "full" : "bar"
    infoProc.command = ["/usr/bin/bash", root.dir + "/bin/llama-info.sh", root.portsArg, infoProc.mode]
      .concat(root.unitsArg !== "" ? [root.unitsArg] : [])
    infoProc.running = true
    deadline.restart()
  }

  function accept(raw, startedAt) {
    var v = Model.validate(raw)
    var now = Date.now()
    root.infoAt = startedAt
    var r = Model.updateRates(root.samples, root.rates, v, now)
    root.samples = r.samples
    root.rates = r.rates
    root.roles = Model.updateRoles(root.roles, v)
    // Every answer replaces the GPU sample (a bar answer or an error clears it), so a panel
    // reopened after bar polls shows no old reading until its first full answer
    root.gpu = Model.gpuAfter(v)
    root.info = v
    root.updatedAt = Qt.formatTime(new Date(), "HH:mm:ss")
    // a status for other ports or units (statusAt) moves no switch on; the next poll does
    if (startedAt > 0) root.advanceSwap(now)
  }

  // A demo name sets its fixture; clearing it returns to the state before the first poll, and the
  // poll timer (running again, triggeredOnStart) asks the helpers at once
  function applyDemo() {
    var s = Model.demoState(root.demo)
    root.info = s.info
    root.gpu = s.gpu
    root.rates = s.rates
    root.samples = s.samples
    root.roles = s.roles
    root.swap = s.swap
    root.flash = s.flash
    root.updatedAt = s.updatedAt
    root.selected = s.selected
    root.infoAt = s.infoAt
  }

  function setFlash(text) {
    root.flash = Model.plain(text, 160)
    flashTimer.restart()
  }

  // argv for one step (Model.ctlArgs): the unit name comes from the validated `units` map, the
  // program from the validated `serverProgram`; null when a start has no program to run
  function ctlArgv(action, port, model) {
    var args = Model.ctlArgs(action, port, model, root.unitsCfg.map, root.programCfg.program)
    return args === null ? null : ["/usr/bin/bash", root.dir + "/bin/llama-ctl.sh"].concat(args)
  }

  function runCtl(action, port, model) {
    var argv = root.ctlArgv(action, port, model || "")
    if (argv === null) {
      if (root.swapping) root.swap = Model.withSwap(root.swap, { failed: Model.NO_PROGRAM })
      else root.setFlash(Model.NO_PROGRAM)
      return
    }
    ctlProc.step = { action: action, port: port, model: model || "" }
    ctlProc.command = argv
    ctlProc.running = true
    ctlDeadline.restart()
  }

  // A port without a unit starts only with a serverProgram (the chips are hidden without one)
  function programMissing(port) {
    return Model.programMissing(port, root.unitsCfg.map, root.programCfg.program)
  }

  // A start or load: planned through the swap guard (Model.startSwap) on a fresh status only
  function request(action, port, model) {
    if (root.demo !== "" || root.configError || ctlProc.running || root.swapping) return
    if (action === "start" && root.programMissing(port)) {
      root.setFlash(Model.NO_PROGRAM)
      return
    }
    var r = Model.startSwap(root.info, { action: action, port: port, model: model || "" }, root.roles,
                            Date.now(), root.infoAt, 2 * pollTimer.interval)
    if (r.flash) root.setFlash(r.flash)
    if (r.poll) root.poll()
    if (r.swap === null || r.run === null) return
    root.swap = r.swap
    root.runCtl(r.run.action, r.run.port, r.run.model)
  }

  // stop | restart | unload | logs: stop and unload free memory and need no guard. restart is
  // offered only for a running server; a mapped single server's restart keeps its own model, but a
  // router's may load its startup models and a transient unit's runs the current serverProgram,
  // so Model.restartBlocked decides those like a start.
  function ctl(action, port, model) {
    if (root.demo !== "" || root.configError) return
    if (action === "logs") {
      Quickshell.execDetached(root.ctlArgv("logs", port, ""))
      return
    }
    if (["stop", "restart", "unload"].indexOf(action) < 0 || ctlProc.running || root.swapping) return
    if (action === "restart" && root.programMissing(port)) {
      root.setFlash(Model.NO_PROGRAM)
      return
    }
    if (action === "restart") {
      var why = Model.restartBlocked(root.info, port, root.roles, Date.now(), root.infoAt, 2 * pollTimer.interval)
      if (why !== "") {
        root.setFlash(why)
        root.poll()
        return
      }
    }
    root.runCtl(action, port, model || "")
  }

  function dismissSwap() {
    if (root.swap !== null && root.swap.failed !== "") root.swap = null
  }

  // After a step's command exits (exitStatus 0 = normal exit, as Omarchy's own plugins compare it)
  function stepFinished(exitCode, exitStatus) {
    if (!root.swapping) return
    var r = Model.stepExit(root.swap, exitCode, exitStatus, Date.now())
    root.swap = r.swap
    if (r.flash) root.setFlash(r.flash)
  }

  // After each poll: time out, wait, or run the next step (re-planned before the last one)
  function advanceSwap(now) {
    if (!root.swapping) return
    var r = Model.swapTick(root.swap, root.info, root.roles, now, Model.SWAP_TIMEOUT_MS)
    if (r.run !== null && ctlProc.running) {
      root.swap = Model.withSwap(r.swap, { failed: "an earlier command was still running" })
      return
    }
    root.swap = r.swap
    if (r.flash) root.setFlash(r.flash)
    if (r.run !== null) root.runCtl(r.run.action, r.run.port, r.run.model)
  }

  function copy(text, label) {
    Quickshell.execDetached(["/usr/bin/wl-copy", "--", String(text)])
    root.setFlash("copied: " + label)
  }

  // Fixed loopback URL built from a validated integer port
  function openWebUi(port) {
    if (root.demo !== "") return
    var p = Model.clampInt(port, 1, 65535, 0)
    if (p > 0) Quickshell.execDetached(["/usr/bin/xdg-open", "http://127.0.0.1:" + p + "/"])
  }

  function firstReadyPort() {
    if (!root.info || !root.info.servers) return 0
    for (var i = 0; i < root.info.servers.length; i++)
      if (root.info.servers[i].server === "ready") return root.info.servers[i].port
    return 0
  }

  function barText() {
    return "󰧑" + (root.sum.text ? " " + root.sum.text : "")
  }

  function tooltip() {
    return Model.tooltipLines(root.info, root.rates, root.swap, root.roles)
      .map(function(l) { return Model.plain(l, 120) }).join("\n")
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onBarChanged: injectPanel()
  onDemoChanged: applyDemo()
  onAskingChanged: root.infoAt = 0
  onOpenedChanged: {
    if (opened) poll()
  }

  Component.onDestruction: {
    if (infoProc.running) infoProc.signal(15)
  }

  // Helper output is read in raw chunks with a character budget; overflow kills the helper and
  // discards everything it sent.
  Process {
    id: infoProc
    property string mode: "bar"
    property real startedAt: 0
    property string askedFor: ""
    clearEnvironment: true
    environment: root.helperEnv
    property string buf: ""
    property bool overflow: false

    stdout: SplitParser {
      splitMarker: ""
      onRead: function(chunk) {
        if (infoProc.overflow) return
        if (infoProc.buf.length + chunk.length > Model.MAX_OUTPUT) {
          infoProc.overflow = true
          infoProc.buf = ""
          infoProc.signal(15)
          killTimer.restart()
          return
        }
        infoProc.buf += chunk
      }
    }

    onExited: function(exitCode, exitStatus) {
      deadline.stop()
      killTimer.stop()
      var text = infoProc.buf
      var over = infoProc.overflow
      infoProc.buf = ""
      infoProc.overflow = false
      if (root.demo !== "") return
      var startedAt = Model.statusAt(infoProc.startedAt, infoProc.askedFor, root.asking)
      if (over) {
        root.accept({ error: "helper output too large" }, startedAt)
        return
      }
      var parsed = null
      try {
        parsed = JSON.parse(text)
      } catch (e) {
        parsed = { error: "unreadable helper output" }
      }
      root.accept(parsed, startedAt)
    }
  }

  // The helper bounds itself (worst case about 21 s, see bin/llama-info.sh); this is the outer
  // deadline, followed by SIGKILL 2 s after SIGTERM.
  Timer {
    id: deadline
    interval: 25000
    onTriggered: {
      if (infoProc.running) {
        infoProc.signal(15)
        killTimer.restart()
      }
    }
  }

  Timer {
    id: killTimer
    interval: 2000
    onTriggered: {
      if (infoProc.running) infoProc.signal(9)
    }
  }

  // Faster while the panel is open, a request runs or a switch waits; slower while nothing listens
  Timer {
    id: pollTimer
    interval: root.opened ? 2000
      : (root.busy || root.swapping) ? 1500
      : root.allOff ? Math.max(root.pollMs, 10000)
      : root.pollMs
    running: root.demo === ""
    repeat: true
    triggeredOnStart: true
    onTriggered: root.poll()
  }

  // Server and model control (llama-ctl.sh). Its output is not read; the helper reports failures
  // with its own notification and every systemctl, systemd-run and curl call in it has a deadline.
  // restart is the longest (timeout T plus kill-after K each): 72 s for a service unit (read the
  // state 3+1, stop 30+2, read 3+1, start 30+2) and 68 s for a transient one (the program check's
  // realpath 3+1 and stat 3+1, read 4, stop 32, reset-failed 4, read 4, reset-failed 4, systemd-run
  // 10+2), plus notify-send (5+1) on a failure path. tests/run-tests.sh adds these up from a traced
  // restart and compares them with ctlDeadline.
  // exitStatus is compared with 0 (normal exit): Quickshell's Process has no
  // NormalExit enum of its own.
  Process {
    id: ctlProc
    property var step: null
    clearEnvironment: true
    environment: root.helperEnv
    onExited: function(exitCode, exitStatus) {
      ctlDeadline.stop()
      ctlKill.stop()
      root.stepFinished(exitCode, exitStatus)
      root.poll()
      refreshLater.restart()
    }
  }

  // Outer deadline for a control command, then SIGKILL 2 s after SIGTERM. A killed command exits
  // with a crash status, which fails a switch; the switch's own run timeout (Model.SWAP_TIMEOUT_MS)
  // also covers a command that never reports back.
  Timer {
    id: ctlDeadline
    interval: 85000
    onTriggered: {
      if (ctlProc.running) {
        ctlProc.signal(15)
        ctlKill.restart()
      }
    }
  }

  Timer {
    id: ctlKill
    interval: 2000
    onTriggered: {
      if (ctlProc.running) ctlProc.signal(9)
    }
  }

  Timer {
    id: refreshLater
    interval: 1500
    onTriggered: root.poll()
  }

  Timer {
    id: flashTimer
    interval: 4000
    onTriggered: root.flash = ""
  }

  Loader {
    id: panelLoader
    active: true
    source: Qt.resolvedUrl("Panel.qml")
    visible: false
    onLoaded: {
      root.injectPanel()
      Qt.callLater(root.injectPanel)
    }
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    active: root.sum.active
    text: Model.plain(root.barText(), 40)
    tooltipText: root.tooltip()
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.LeftButton) {
        root.toggle()
      } else if (buttonCode === Qt.MiddleButton) {
        var p = root.firstReadyPort()
        if (p > 0) root.openWebUi(p)
      } else if (buttonCode === Qt.RightButton) {
        root.poll()
      }
    }
  }
}
