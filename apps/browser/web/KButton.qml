// A big button in khome's style: black on white, no animation.
import QtQuick 2.12

Rectangle {
    id: button
    property string text: ""
    property bool primary: false   // filled: the main action
    property bool plain: false     // no border (title bars)
    property bool enabled_: true
    property int fontSize: 28
    property bool bold: primary || plain
    signal tapped()

    readonly property bool dark: (primary && enabled_) !== area.pressed
    color: dark ? "black" : "white"
    border.color: enabled_ ? "black" : "#999999"
    border.width: plain ? 0 : 3
    radius: plain ? 0 : height / 8

    Text {
        anchors.fill: parent
        anchors.leftMargin: 8
        anchors.rightMargin: 8
        horizontalAlignment: Text.AlignHCenter
        verticalAlignment: Text.AlignVCenter
        text: button.text
        color: !button.enabled_ ? "#888888" : (button.dark ? "white" : "black")
        font.pixelSize: button.fontSize
        font.bold: button.bold
        elide: Text.ElideRight
    }
    MouseArea {
        id: area
        anchors.fill: parent
        enabled: button.enabled_
        onClicked: button.tapped()
    }
}
