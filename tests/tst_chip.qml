import QtQuick
import QtTest
import ".."

// LlamaChip.qml under real mouse events: a click runs on the row that was pressed, or the chip
// says that it was dropped (issue 3). Run by tests/run-tests.sh with `-import tests/stubs`, which
// stands in for the shell's qs.Commons.
Item {
  id: window
  width: 400
  height: 100

  LlamaChip {
    id: chip
    x: 10
    y: 10
    text: "load"
    key: "18081/inkling-mini"
  }

  SignalSpy { id: clicks; target: chip; signalName: "clicked" }
  SignalSpy { id: drops; target: chip; signalName: "dropped" }

  TestCase {
    name: "Chip"
    when: windowShown

    function init() {
      chip.x = 10
      chip.visible = true
      chip.key = "18081/inkling-mini"
      clicks.clear()
      drops.clear()
    }

    function outcome() {
      wait(0)   // a cancelled press is looked at once the bindings have settled
      return clicks.count + " clicked, " + drops.count + " dropped"
    }

    function test_click_on_the_same_row() {
      mouseClick(chip)
      compare(outcome(), "1 clicked, 0 dropped")
    }

    function test_chip_without_a_key() {
      chip.key = ""
      mouseClick(chip)
      compare(outcome(), "1 clicked, 0 dropped")
    }

    function test_row_shows_another_model_on_release() {
      mousePress(chip)
      chip.key = "18081/qwen4"
      mouseRelease(chip)
      compare(outcome(), "0 clicked, 1 dropped")
      // the next click is an ordinary one
      mouseClick(chip)
      compare(outcome(), "1 clicked, 1 dropped")
    }

    // The new row needs no such chip: it hides under the pressed button, and the press is cancelled
    function test_chip_hidden_while_pressed() {
      mousePress(chip)
      chip.visible = false   // before the key: the two bindings update in no fixed order
      chip.key = "18081/qwen4"
      mouseRelease(window, 20, 20)
      compare(outcome(), "0 clicked, 1 dropped")
    }

    // Another chip of the row came or went, so this one moved away from the pointer
    function test_chip_moved_while_pressed() {
      mousePress(chip)
      chip.key = "18081/qwen4"
      chip.x = 300
      mouseRelease(window, 20, 20)
      compare(outcome(), "0 clicked, 1 dropped")
    }

    // Dragging off the chip to take a click back, with the list as it was, needs no message
    function test_click_taken_back() {
      mousePress(chip)
      mouseMove(window, 390, 90, -1, Qt.LeftButton)
      mouseRelease(window, 390, 90)
      compare(outcome(), "0 clicked, 0 dropped")
      // the same model's chip hid, as when its load has begun
      mousePress(chip)
      chip.visible = false
      mouseRelease(window, 390, 90)
      compare(outcome(), "0 clicked, 0 dropped")
    }
  }
}
