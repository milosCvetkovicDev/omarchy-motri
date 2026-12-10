import QtQuick
import qs.Commons

// Label + thin bar + value, e.g. "VRAM ▬▬▬──── 7.9 / 12.0 GiB".
Row {
  id: meter

  property string label: ""
  property real value: 0          // 0..100
  property string valueText: ""
  property color fg: "white"
  property color barColor: fg
  property string fontFamily: ""
  property int fontSize: 12
  property int barWidth: 64

  spacing: Math.round(fontSize * 0.5)

  Text {
    width: Math.round(meter.fontSize * 3.2)
    anchors.verticalCenter: parent.verticalCenter
    textFormat: Text.PlainText
    text: meter.label
    color: meter.fg
    opacity: 0.55
    font.family: meter.fontFamily
    font.pixelSize: meter.fontSize
  }

  Rectangle {
    width: meter.barWidth
    height: Math.max(4, Math.round(meter.fontSize * 0.45))
    radius: height / 2
    anchors.verticalCenter: parent.verticalCenter
    color: Qt.rgba(meter.fg.r, meter.fg.g, meter.fg.b, 0.12)

    Rectangle {
      width: parent.width * Math.max(0, Math.min(1, meter.value / 100))
      height: parent.height
      radius: parent.radius
      color: meter.barColor
      Behavior on width { NumberAnimation { duration: Style.duration(250); easing.type: Easing.OutCubic } }
      Behavior on color { ColorAnimation { duration: Style.duration(200) } }
    }
  }

  Text {
    anchors.verticalCenter: parent.verticalCenter
    textFormat: Text.PlainText
    text: meter.valueText
    color: meter.fg
    font.family: meter.fontFamily
    font.pixelSize: meter.fontSize
  }
}
