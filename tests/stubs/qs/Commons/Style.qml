pragma Singleton
import QtQuick

// Stands in for the Omarchy shell's qs.Commons, which exists only inside the shell, so that
// tests/tst_chip.qml can load LlamaChip.qml. It has only what that file uses.
QtObject {
  function duration(ms) { return ms }
}
