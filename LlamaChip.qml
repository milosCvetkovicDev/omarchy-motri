import QtQuick
import qs.Commons
import "Model.js" as Model

// Small rounded, clickable pill used for actions and copy buttons. A chip in a list row sets key
// to the row's model key: the click is dropped when the row shows another model on release than
// on press (Model.sameTarget), and dropped() says so.
Rectangle {
  id: chip

  property string key: ""
  property string pressedKey: ""
  property string text: ""
  property color fg: "white"
  property color accent: fg
  property string fontFamily: ""
  property int fontSize: 12

  signal clicked()
  signal dropped()

  function pressEnded() {
    if (!Model.sameTarget(chip.pressedKey, chip.key)) chip.dropped()
  }

  implicitWidth: label.implicitWidth + Math.round(fontSize * 1.4)
  implicitHeight: label.implicitHeight + Math.round(fontSize * 0.5)
  radius: height / 2
  color: mouse.containsMouse
    ? Qt.rgba(accent.r, accent.g, accent.b, 0.22)
    : Qt.rgba(fg.r, fg.g, fg.b, 0.07)
  border.width: 1
  border.color: Qt.rgba(accent.r, accent.g, accent.b, mouse.containsMouse ? 0.8 : 0.3)

  Behavior on color { ColorAnimation { duration: Style.duration(120) } }

  Text {
    id: label
    anchors.centerIn: parent
    textFormat: Text.PlainText
    text: chip.text
    color: mouse.containsMouse ? chip.accent : chip.fg
    font.family: chip.fontFamily
    font.pixelSize: chip.fontSize
  }

  MouseArea {
    id: mouse
    anchors.fill: parent
    hoverEnabled: true
    cursorShape: Qt.PointingHandCursor
    onPressed: chip.pressedKey = chip.key
    // released comes without clicked when the row's new chips moved this one away, and canceled
    // when they hid it; then the row's bindings may still be updating, so the key is read after them
    onReleased: chip.pressEnded()
    onCanceled: Qt.callLater(chip.pressEnded)
    onClicked: if (Model.sameTarget(chip.pressedKey, chip.key)) chip.clicked()
  }
}
