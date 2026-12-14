import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// One server block of the panel: a header, its state and unit, the router's model list with
// load / unload / switch, details for each loaded model, and the server controls.
// Values come from Model.validate(); every Text is PlainText.
Column {
  id: root

  property var server: null      // one entry of info.servers
  property var instances: []     // Model.instances(info) (all servers)
  property var host: null        // the BarWidget
  property string selectedKey: ""
  property color fg: Commons.Color.foreground
  property color muted: Commons.Color.muted
  property color accent: Commons.Color.accent
  property color warning: Commons.Color.warning
  property color urgent: Commons.Color.urgent
  property string fontFamily: Style.font.family
  property int fontSize: Style.font.caption

  readonly property bool router: server !== null && server.role === "router"
  readonly property bool ready: server !== null && server.server === "ready"
  readonly property bool unitRunning: server !== null
    && ["active", "activating", "reloading"].indexOf(server.unitState) >= 0
  readonly property bool locked: host === null || host.ctlBusy || host.swapping
  // a port without a unit and no serverProgram: no start or restart chip, a note instead
  // (a demo shows the chips as with a program set: demos change nothing)
  readonly property bool noProgram: host !== null && host.demo === "" && server !== null
                                    && host.programMissing(server.port)
  readonly property string st: Model.serverState(server)
  readonly property var mine: instances.filter(function(x) { return server !== null && x.port === server.port })
  // what a model row shows while its index is past a list that just got shorter: nothing to act on
  readonly property var noInstance: ({ key: "", port: 0, kind: "router", model: "", name: "", state: "unknown",
                                       holds: false, server: null, slots: null, metrics: null, props: null,
                                       entry: { id: "", status: "unknown", failed: false, exitCode: null } })

  readonly property var roles: host ? host.roles : ({})
  // why this port's GPU use is not known ("" when it is); unknown blocks every start and load
  readonly property string unknownWhy: Model.unknownWhy(server, roles)

  function stateColor(s) {
    if (s === "generating") return root.accent
    if (["prefill", "loading", "starting", "downloading", "timeout", "skipped", "norole"].indexOf(s) >= 0)
      return root.warning
    if (s === "failed" || s === "error" || s === "foreign" || s === "odd") return root.urgent
    if (s === "idle" || s === "ready") return root.fg
    return root.muted
  }

  function unitLine() {
    if (!server) return ""
    var u = server.unit + ".service"
    var parts = []
    if (server.unitKind === "service") parts.push("unit " + u + " (" + server.unitState + ")")
    else if (unitRunning) parts.push("widget unit " + u)
    if (server.ownerSeen && server.owner !== "" && server.owner !== server.unit) parts.push("listener runs in " + server.owner)
    else if (server.unitState === "unknown") parts.push("unit state could not be read")
    else if (ready && !unitRunning && !(server.ownerSeen && server.owner === server.unit)) parts.push("started outside the widget")
    if (server.build) parts.push(server.build)
    return parts.join("  ·  ")
  }

  function stateLine() {
    if (!server) return ""
    if (router && ready && unknownWhy !== "") return "router  ·  state unknown: " + unknownWhy
    if (router && ready) {
      var n = mine.filter(function(x) { return x.holds }).length
      return "router  ·  " + (n === 0 ? "no model loaded" : n + " model" + (n > 1 ? "s" : "") + " in memory")
    }
    if (router) return "router  ·  " + Model.stateLabel(st)
    var x = mine.length > 0 ? mine[0] : null
    return (x && x.name ? x.name + "  ·  " : "") + Model.stateLabel(st)
      + (unknownWhy !== "" && Model.UNKNOWN_STATES.indexOf(st) < 0 ? "  ·  state unknown: " + unknownWhy : "")
  }

  function modelsNote() {
    if (!server || !router || !ready) return ""
    if (server.modelsState === "auth") return "The router asks for an API key; the widget sends none, so its models stay hidden."
    if (server.modelsState !== "ok") return "The router's model list does not answer right now."
    if (server.models && server.models.length === 0) return "The router lists no models."
    if (server.modelsTotal !== null && server.models && server.modelsTotal > server.models.length)
      return "Showing " + server.models.length + " of " + server.modelsTotal + " models."
    return ""
  }

  // The chip labels come from the same Model.plan() the click runs, so they cannot disagree
  function planFor(action, model) {
    if (!host || !server) return null
    return Model.plan(host.info, { action: action, port: server.port, model: model || "" }, roles)
  }

  function loadLabel(x) {
    return Model.chipLabel(planFor("load", x.model), "load")
  }

  function startLabel() {
    return Model.chipLabel(planFor("start", ""), "start")
  }

  // a refused plan: the chip stays (its click shows why) in the urgent color
  function chipAccent(p, label) {
    if (p && p.blocked) return root.urgent
    return p && p.switching ? root.warning : root.accent
  }

  spacing: Style.space(6)

  PanelSectionHeader {
    text: root.server ? "PORT " + root.server.port + (root.router ? "  ·  ROUTER" : "") : ""
    foreground: root.muted
    fontFamily: root.fontFamily
  }

  Text {
    width: root.width
    textFormat: Text.PlainText
    text: root.stateLine()
    color: root.router && root.ready ? root.fg : root.stateColor(root.st)
    font.family: root.fontFamily
    font.pixelSize: root.fontSize
    font.bold: true
    elide: Text.ElideRight
  }

  Text {
    visible: text !== ""
    width: root.width
    textFormat: Text.PlainText
    text: root.unitLine()
    color: root.muted
    font.family: root.fontFamily
    font.pixelSize: root.fontSize
    elide: Text.ElideRight
  }

  // ── Single-model server: details while it runs ──────────────
  LlamaDetail {
    visible: !root.router && root.ready && root.mine.length > 0
    width: root.width
    inst: root.mine.length > 0 ? root.mine[0] : null
    rate: root.host && inst && root.host.rates[inst.key] ? root.host.rates[inst.key] : 0
    fg: root.fg
    muted: root.muted
    accent: root.accent
    warning: root.warning
    urgent: root.urgent
    fontFamily: root.fontFamily
    fontSize: root.fontSize
  }

  // ── Router: its models ─────────────────────────────────────
  Repeater {
    // a count, not the array: every poll builds a new array, which would rebuild each row
    model: root.router && root.ready ? root.mine.length : 0

    delegate: Column {
      id: modelBlock
      required property int index
      // the instance itself by index; the placeholder only covers the moment between a shorter
      // list arriving and this row being removed
      readonly property var m: root.mine[index] || root.noInstance
      readonly property bool loaded: m.entry.status === "loaded"
      width: root.width
      spacing: Style.space(4)

      Item {
        width: modelBlock.width
        height: Math.max(nameCol.implicitHeight, actions.implicitHeight)

        Row {
          id: nameCol
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(6)

          Text {
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: modelBlock.m.holds ? "●" : "○"
            color: root.stateColor(modelBlock.m.state)
            font.family: root.fontFamily
            font.pixelSize: root.fontSize
          }

          Text {
            anchors.verticalCenter: parent.verticalCenter
            width: Math.min(implicitWidth, modelBlock.width - actions.implicitWidth - Style.space(150))
            textFormat: Text.PlainText
            text: modelBlock.m.model
            color: modelBlock.m.key !== "" && modelBlock.m.key === root.selectedKey ? root.accent : root.fg
            font.family: root.fontFamily
            font.pixelSize: root.fontSize
            elide: Text.ElideMiddle
          }

          Text {
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: Model.stateLabel(modelBlock.m.state)
              + (modelBlock.m.entry.failed && modelBlock.m.entry.exitCode !== null
                 ? " (exit " + modelBlock.m.entry.exitCode + ")" : "")
            color: root.stateColor(modelBlock.m.state)
            font.family: root.fontFamily
            font.pixelSize: root.fontSize
          }
        }

        Row {
          id: actions
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(4)

          LlamaChip {
            visible: modelBlock.loaded && modelBlock.m.key !== root.selectedKey
            text: "use"
            key: modelBlock.m.key
            onDropped: root.host.setFlash(Model.LIST_CHANGED)
            fg: root.fg
            accent: root.accent
            fontFamily: root.fontFamily
            fontSize: root.fontSize
            onClicked: root.host.selected = modelBlock.m.key
          }

          LlamaChip {
            visible: !root.locked && ["unloaded", "failed", "sleeping"].indexOf(modelBlock.m.state) >= 0
            text: root.loadLabel(modelBlock.m)
            key: modelBlock.m.key
            onDropped: root.host.setFlash(Model.LIST_CHANGED)
            fg: root.fg
            accent: root.chipAccent(root.planFor("load", modelBlock.m.model), text)
            fontFamily: root.fontFamily
            fontSize: root.fontSize
            onClicked: root.host.request("load", root.server.port, modelBlock.m.model)
          }

          LlamaChip {
            visible: !root.locked && Model.canUnload(modelBlock.m)
            text: "unload"
            key: modelBlock.m.key
            onDropped: root.host.setFlash(Model.LIST_CHANGED)
            fg: root.fg
            accent: root.urgent
            fontFamily: root.fontFamily
            fontSize: root.fontSize
            onClicked: root.host.ctl("unload", root.server.port, modelBlock.m.model)
          }
        }
      }

      LlamaDetail {
        visible: modelBlock.loaded
        x: Style.space(14)
        width: modelBlock.width - Style.space(14)
        inst: modelBlock.m
        rate: root.host && root.host.rates[modelBlock.m.key] ? root.host.rates[modelBlock.m.key] : 0
        fg: root.fg
        muted: root.muted
        accent: root.accent
        warning: root.warning
        urgent: root.urgent
        fontFamily: root.fontFamily
        fontSize: root.fontSize
      }
    }
  }

  Text {
    visible: text !== ""
    width: root.width
    textFormat: Text.PlainText
    text: root.modelsNote()
    color: root.muted
    font.family: root.fontFamily
    font.pixelSize: root.fontSize
    wrapMode: Text.Wrap
  }

  // ── Server controls ────────────────────────────────────────
  Flow {
    width: root.width
    spacing: Style.space(6)

    LlamaChip {
      visible: !root.locked && !root.noProgram && !root.unitRunning && ["off", "failed"].indexOf(root.st) >= 0
      text: root.startLabel()
      fg: root.fg
      accent: root.chipAccent(root.planFor("start", ""), text)
      fontFamily: root.fontFamily
      fontSize: root.fontSize
      onClicked: root.host.request("start", root.server.port, "")
    }

    LlamaChip {
      visible: !root.locked && root.unitRunning
      text: "stop"
      fg: root.fg
      accent: root.urgent
      fontFamily: root.fontFamily
      fontSize: root.fontSize
      onClicked: root.host.ctl("stop", root.server.port, "")
    }

    LlamaChip {
      visible: !root.locked && !root.noProgram && root.unitRunning && root.ready
      text: "restart"
      fg: root.fg
      accent: root.warning
      fontFamily: root.fontFamily
      fontSize: root.fontSize
      onClicked: root.host.ctl("restart", root.server.port, "")
    }

    LlamaChip {
      visible: !root.router && root.ready && root.mine.length > 0 && root.mine[0].key !== root.selectedKey
      text: "use"
      fg: root.fg
      accent: root.accent
      fontFamily: root.fontFamily
      fontSize: root.fontSize
      onClicked: root.host.selected = root.mine[0].key
    }

    LlamaChip {
      text: "logs"
      fg: root.fg
      accent: root.accent
      fontFamily: root.fontFamily
      fontSize: root.fontSize
      onClicked: root.host.ctl("logs", root.server.port, "")
    }

    LlamaChip {
      visible: root.ready
      text: "web UI  ↗"
      fg: root.fg
      accent: root.accent
      fontFamily: root.fontFamily
      fontSize: root.fontSize
      onClicked: root.host.openWebUi(root.server.port)
    }
  }

  Text {
    visible: root.ready && !root.unitRunning && root.server.unitKind === "transient"
      && root.server.unitState !== "unknown"
      && !(root.server.ownerSeen && root.server.owner === root.server.unit)
    width: root.width
    textFormat: Text.PlainText
    text: Model.outsideNote(root.server)
    color: root.muted
    font.family: root.fontFamily
    font.pixelSize: root.fontSize
    wrapMode: Text.Wrap
  }

  Text {
    visible: root.noProgram
    width: root.width
    textFormat: Text.PlainText
    text: Model.NO_PROGRAM
    color: root.muted
    font.family: root.fontFamily
    font.pixelSize: root.fontSize
    wrapMode: Text.Wrap
  }
}
