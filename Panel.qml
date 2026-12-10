import QtQuick
import Quickshell
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// Panel for Motri: one block per configured server (LlamaServer.qml), the switch state,
// copy-ready snippets for the selected model, and the GPU. Every Text is PlainText; values
// arrive already validated by Model.validate() in BarWidget.qml. Colors are theme roles only.
Panel {
  id: root
  moduleName: "io.github.miloscvetkovicdev.motri"
  manageIpc: false

  property var anchorItem: null
  property var hostWidget: null

  readonly property var info: hostWidget ? hostWidget.info : null
  readonly property var gpu: hostWidget ? hostWidget.gpu : null
  readonly property var swap: hostWidget ? hostWidget.swap : null
  readonly property var roles: hostWidget ? hostWidget.roles : ({})
  readonly property var instances: Model.instances(info, roles)
  readonly property var holders: hostWidget ? hostWidget.holders : []
  readonly property string selKey: Model.pickSelection(info, hostWidget ? hostWidget.selected : "")
  readonly property var sel: {
    for (var i = 0; i < instances.length; i++) if (instances[i].key === selKey) return instances[i]
    return null
  }
  readonly property string base: "http://127.0.0.1:" + (sel ? sel.port : (hostWidget && hostWidget.portsCfg.ports.length
    ? hostWidget.portsCfg.ports[0] : 9931))
  readonly property var snip: Model.snippets(base, sel ? sel.model : "")

  readonly property color fg: root.barForeground
  readonly property color muted: Qt.rgba(fg.r, fg.g, fg.b, 0.6)
  readonly property color accent: Commons.Color.accent
  readonly property color warning: Commons.Color.warning
  readonly property color urgent: root.bar ? root.bar.urgent : Commons.Color.urgent
  readonly property string ff: root.bar ? root.bar.fontFamily : Style.font.family
  readonly property int fs: Style.font.subtitle
  readonly property int fsSmall: Math.round(Style.font.subtitle * 0.82)

  function headerLine() {
    return Model.gpuLine(info, roles)
  }

  function swapLine() {
    if (!swap || !swap.steps) return ""
    if (swap.failed) return Model.failureText(swap)
    var step = swap.steps[swap.index]
    return (swap.label ? swap.label + ": " : "") + Model.stepLabel(step)
      + (swap.phase === "wait" ? ", waiting for it to finish" : "…")
      + "  (" + (swap.index + 1) + "/" + swap.steps.length + ")"
  }

  function open() {
    root.controller.show()
  }

  function close() {
    root.controller.hide()
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.hostWidget || root, direction)
    return false
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.hostWidget || root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(460))
    contentHeight: panel.fittedContentHeight(Math.min(content.implicitHeight, Style.space(720)))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Flickable {
        id: flick
        anchors.fill: parent
        contentWidth: width
        contentHeight: content.implicitHeight
        interactive: contentHeight > height
        boundsBehavior: Flickable.StopAtBounds
        clip: true

        WheelScroll {
          flickable: flick
        }

        Column {
          id: content
          width: flick.width
          spacing: Style.space(10)

          // ── Header ──────────────────────────────────────────────
          Row {
            spacing: Style.space(10)

            Text {
              anchors.verticalCenter: parent.verticalCenter
              textFormat: Text.PlainText
              text: "󰧑"
              color: root.holders.length > 1 || (root.info && root.info.error) ? root.urgent
                : Model.unknownPorts(root.info, root.roles).length > 0 ? root.warning
                : root.holders.length === 1 ? root.accent : root.muted
              font.family: root.ff
              font.pixelSize: Math.round(root.fs * 2.1)
            }

            Column {
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              Text {
                textFormat: Text.PlainText
                text: "llama.cpp"
                color: root.fg
                font.family: root.ff
                font.pixelSize: root.fs
                font.bold: true
              }

              Text {
                width: content.width - Style.space(60)
                textFormat: Text.PlainText
                text: root.headerLine()
                color: root.info && root.info.error ? root.urgent : root.muted
                font.family: root.ff
                font.pixelSize: root.fsSmall
                elide: Text.ElideRight
              }
            }
          }

          // ── Warnings: two holders, a switch in progress or failed ──
          Text {
            visible: root.holders.length > 1
            width: content.width
            textFormat: Text.PlainText
            text: "Two models hold or claim GPU memory at once (a sleeping one reloads on its next request); unload or stop one of them."
            color: root.urgent
            font.family: root.ff
            font.pixelSize: root.fsSmall
            wrapMode: Text.Wrap
          }

          Item {
            visible: root.swapLine() !== ""
            width: content.width
            height: visible ? Math.max(swapText.implicitHeight, dismiss.implicitHeight) : 0

            Text {
              id: swapText
              anchors.left: parent.left
              anchors.right: dismiss.visible ? dismiss.left : parent.right
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              textFormat: Text.PlainText
              text: root.swapLine()
              color: root.swap && root.swap.failed ? root.urgent : root.warning
              font.family: root.ff
              font.pixelSize: root.fsSmall
              wrapMode: Text.Wrap
            }

            LlamaChip {
              id: dismiss
              visible: root.swap !== null && root.swap.failed !== ""
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              text: "dismiss"
              fg: root.fg
              accent: root.accent
              fontFamily: root.ff
              fontSize: root.fsSmall
              onClicked: root.hostWidget.dismissSwap()
            }
          }

          // ── One block per server ────────────────────────────────
          Repeater {
            // a count, not the array: every poll builds a new array, which would rebuild each
            // block; an unchanged count keeps them and the bindings below pick up the new data
            model: root.info && root.info.servers ? root.info.servers.length : 0

            delegate: Column {
              id: block
              required property int index
              width: content.width
              spacing: Style.space(10)

              PanelSeparator {
                foreground: root.fg
              }

              LlamaServer {
                width: block.width
                // the validated original by index (a Repeater's modelData would be a copy whose
                // nested arrays are no longer JS arrays, so Model.js would read them as unknown)
                server: (root.info && root.info.servers && root.info.servers[block.index]) || null
                instances: root.instances
                host: root.hostWidget
                selectedKey: root.selKey
                fg: root.fg
                muted: root.muted
                accent: root.accent
                warning: root.warning
                urgent: root.urgent
                fontFamily: root.ff
                fontSize: root.fsSmall
              }
            }
          }

          // ── Endpoint of the selected model ──────────────────────
          PanelSeparator {
            foreground: root.fg
          }

          PanelSectionHeader {
            text: "ENDPOINT" + (root.sel && root.sel.name ? "  ·  " + root.sel.name : "")
            foreground: root.muted
            fontFamily: root.ff
          }

          Text {
            width: content.width
            textFormat: Text.PlainText
            text: root.snip.url + "   (OpenAI and Anthropic compatible)"
            color: root.fg
            font.family: root.ff
            font.pixelSize: root.fsSmall
            elide: Text.ElideRight
          }

          // The snippets may follow a model that holds nothing (E-19): say what using it does
          Text {
            visible: text !== ""
            width: content.width
            textFormat: Text.PlainText
            text: !root.sel ? "No server to point at yet."
              : root.sel.holds ? ""
              : root.sel.kind === "router"
                ? "Not loaded: a request that names it makes the router load it, outside this widget's swap guard."
                : "Not running: requests to this endpoint fail until it is started."
            color: root.warning
            font.family: root.ff
            font.pixelSize: root.fsSmall
            wrapMode: Text.Wrap
          }

          Flow {
            width: content.width
            spacing: Style.space(6)

            LlamaChip {
              text: "copy URL"
              fg: root.fg
              accent: root.accent
              fontFamily: root.ff
              fontSize: root.fsSmall
              onClicked: root.hostWidget.copy(root.snip.url, "base URL")
            }

            LlamaChip {
              text: "OpenAI env"
              fg: root.fg
              accent: root.accent
              fontFamily: root.ff
              fontSize: root.fsSmall
              onClicked: root.hostWidget.copy(root.snip.openaiEnv, "OpenAI env")
            }

            LlamaChip {
              text: "Anthropic env"
              fg: root.fg
              accent: root.accent
              fontFamily: root.ff
              fontSize: root.fsSmall
              onClicked: root.hostWidget.copy(root.snip.anthropicEnv, "Anthropic env")
            }

            LlamaChip {
              text: "curl"
              fg: root.fg
              accent: root.accent
              fontFamily: root.ff
              fontSize: root.fsSmall
              onClicked: root.hostWidget.copy(root.snip.curl, "curl example")
            }

            LlamaChip {
              text: "TypeScript"
              fg: root.fg
              accent: root.accent
              fontFamily: root.ff
              fontSize: root.fsSmall
              onClicked: root.hostWidget.copy(root.snip.typescript, "TypeScript example")
            }
          }

          // ── GPU ─────────────────────────────────────────────────
          PanelSeparator {
            visible: root.gpu !== null
            foreground: root.fg
          }

          PanelSectionHeader {
            visible: root.gpu !== null
            text: "GPU  " + (root.gpu ? root.gpu.name : "")
            foreground: root.muted
            fontFamily: root.ff
          }

          LlamaMeter {
            visible: root.gpu !== null
            label: "VRAM"
            value: root.gpu && root.gpu.memUsed !== null && root.gpu.memTotal !== null
              ? 100 * root.gpu.memUsed / root.gpu.memTotal : 0
            valueText: root.gpu ? Model.gib(root.gpu.memUsed) + " / " + Model.gib(root.gpu.memTotal) + " GiB" : ""
            barColor: value >= 92 ? root.urgent : (value >= 75 ? root.warning : root.accent)
            fg: root.fg
            fontFamily: root.ff
            fontSize: root.fsSmall
            barWidth: Style.space(120)
          }

          Text {
            visible: root.gpu !== null
            textFormat: Text.PlainText
            text: root.gpu
              ? "util " + (root.gpu.util !== null ? Math.round(root.gpu.util) + "%" : "–")
                + "  ·  " + (root.gpu.temp !== null ? Math.round(root.gpu.temp) + " °C" : "–")
                + "  ·  " + (root.gpu.power !== null ? Math.round(root.gpu.power) + " W" : "–")
              : ""
            color: root.muted
            font.family: root.ff
            font.pixelSize: root.fsSmall
          }

          // ── Footer ──────────────────────────────────────────────
          PanelSeparator {
            foreground: root.fg
          }

          Text {
            visible: root.hostWidget !== null && root.hostWidget.flash !== ""
            width: content.width
            textFormat: Text.PlainText
            text: root.hostWidget ? root.hostWidget.flash : ""
            color: root.accent
            font.family: root.ff
            font.pixelSize: root.fsSmall
            wrapMode: Text.Wrap
          }

          Item {
            width: content.width
            height: footerRow.implicitHeight

            Row {
              id: footerRow
              spacing: Style.space(6)

              Text {
                visible: root.hostWidget !== null && root.hostWidget.ctlBusy
                anchors.verticalCenter: parent.verticalCenter
                textFormat: Text.PlainText
                text: "working…"
                color: root.warning
                font.family: root.ff
                font.pixelSize: root.fsSmall
              }

              LlamaChip {
                text: "refresh"
                fg: root.fg
                accent: root.accent
                fontFamily: root.ff
                fontSize: root.fsSmall
                onClicked: root.hostWidget.poll()
              }
            }

            Text {
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              textFormat: Text.PlainText
              text: root.hostWidget && root.hostWidget.updatedAt ? "updated " + root.hostWidget.updatedAt : ""
              color: root.muted
              font.family: root.ff
              font.pixelSize: root.fsSmall
            }
          }
        }
      }
    }
  }
}
