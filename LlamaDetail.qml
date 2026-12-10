import QtQuick
import qs.Commons
import qs.Commons as Commons
import "Model.js" as Model

// Model and performance rows for one loaded model (a single-model server or one router model).
// `inst` is an entry of Model.instances(); every Text is PlainText.
Column {
  id: root

  property var inst: null
  property real rate: 0
  property color fg: Commons.Color.foreground
  property color muted: Commons.Color.muted
  property color accent: Commons.Color.accent
  property color warning: Commons.Color.warning
  property color urgent: Commons.Color.urgent
  property string fontFamily: Style.font.family
  property int fontSize: Style.font.caption

  readonly property var props: inst ? inst.props : null
  readonly property var metrics: inst ? inst.metrics : null
  readonly property var slot: inst ? Model.activeSlot(inst.slots) : null
  readonly property real nCtx: props && props.n_ctx !== null ? props.n_ctx
    : (inst && inst.slots && inst.slots.length > 0 && inst.slots[0].n_ctx !== null ? inst.slots[0].n_ctx : 0)

  function metric(name) {
    return metrics ? metrics[name] : null
  }

  readonly property var rows: {
    var r = []
    if (props) {
      r.push({ k: "file", v: props.file || "–" })
      r.push({ k: "context", v: Model.fmtInt(props.n_ctx) + " tokens" })
      r.push({ k: "slots", v: props.total_slots !== null ? String(props.total_slots) : "–" })
      if (props.reasoning.length > 0) r.push({ k: "reasoning", v: props.reasoning.join(" · ") })
      r.push({ k: "input", v: "text" + (props.vision ? " · image" : "") + (props.audio ? " · audio" : "") })
      if (props.sleeping) r.push({ k: "sleeping", v: "yes (wakes on the next request)" })
    }
    if (metrics) {
      r.push({ k: "prompt", v: Model.fmtRate(metric("prompt_tokens_seconds")) + " t/s avg  ·  "
                 + Model.fmtInt(metric("prompt_tokens_total")) + " tokens" })
      r.push({ k: "generate", v: Model.fmtRate(metric("predicted_tokens_seconds")) + " t/s avg  ·  "
                 + Model.fmtInt(metric("tokens_predicted_total")) + " tokens" })
      r.push({ k: "requests", v: Model.fmtInt(metric("requests_processing")) + " running  ·  "
                 + Model.fmtInt(metric("requests_deferred")) + " waiting" })
    }
    return r
  }

  readonly property string live: {
    if (!inst) return ""
    if (inst.state === "generating")
      return "generating  " + (rate > 0 ? Model.fmtRate(rate) + " t/s" : "measuring…") + "  ·  "
        + Model.fmtInt(slot ? slot.n_decoded : null) + " tokens so far"
    if (inst.state === "prefill") return "reading the prompt (prefill)…"
    return ""
  }

  readonly property string note: {
    if (!inst) return ""
    if (inst.metricsState === "disabled") return "Speeds and totals need llama-server --metrics."
    if (inst.metricsState === "auth" || inst.slotsState === "auth")
      return "The server asks for an API key; the widget sends none, so speeds and slots stay hidden."
    if (inst.slotsState === "disabled") return "Live speed needs /slots (the server runs with --no-slots)."
    if (inst.metricsState !== "ok" || inst.slotsState !== "ok") return "Some statistics do not answer right now."
    return ""
  }

  spacing: Style.space(4)

  Text {
    visible: text !== ""
    width: root.width
    textFormat: Text.PlainText
    text: root.live
    color: root.accent
    font.family: root.fontFamily
    font.pixelSize: root.fontSize
    wrapMode: Text.Wrap
  }

  Repeater {
    model: root.rows

    delegate: Row {
      id: row
      required property var modelData
      spacing: Style.space(8)

      Text {
        width: Style.space(76)
        textFormat: Text.PlainText
        text: row.modelData.k
        color: root.muted
        font.family: root.fontFamily
        font.pixelSize: root.fontSize
      }

      Text {
        width: root.width - Style.space(84)
        textFormat: Text.PlainText
        text: row.modelData.v
        color: root.fg
        font.family: root.fontFamily
        font.pixelSize: root.fontSize
        elide: Text.ElideMiddle
      }
    }
  }

  LlamaMeter {
    visible: root.nCtx > 0 && root.metric("n_tokens_max") !== null
    label: "CTX"
    value: visible ? 100 * root.metric("n_tokens_max") / root.nCtx : 0
    valueText: "peak " + Model.fmtInt(root.metric("n_tokens_max")) + " / " + Model.fmtInt(root.nCtx)
    barColor: value >= 85 ? root.urgent : (value >= 60 ? root.warning : root.accent)
    fg: root.fg
    fontFamily: root.fontFamily
    fontSize: root.fontSize
    barWidth: Style.space(120)
  }

  Text {
    visible: text !== ""
    width: root.width
    textFormat: Text.PlainText
    text: root.note
    color: root.muted
    font.family: root.fontFamily
    font.pixelSize: root.fontSize
    wrapMode: Text.Wrap
  }
}
