import QtQuick

// One section of the settings: `title` names it in the list on the left, and
// what is in it shows on the right while it is chosen.
Column {
  property string title: ""
  // Where the section is typed in, for one that has a field: Enter in the
  // list of sections puts the keys there.
  property Item field: null

  spacing: 10
}
