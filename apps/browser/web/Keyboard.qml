// An on-screen keyboard drawn from KOReader's own layout (main.lua passes the reader's
// layout in config.json), so the PocketBook's keyboard never has to appear.
//   rows: [ [ { w: width in keys, role: "" | "shift" | "sym" | "back" | "space" | "enter",
//               c: [shifted, plain, symbol shifted, symbol] }, ... ], ... ]
import QtQuick 2.12

Rectangle {
    id: kb
    property var rows: defaultRows
    property int keyHeight: 90
    property int fontSize: 30
    property bool shift: false
    property bool sym: false
    property string enterText: "⏎"
    signal typed(string text)
    signal backspace()
    signal enter()

    color: "white"
    height: column.height + 3

    readonly property var defaultRows: {
        function chars(list) {
            return list.map(function(p) { return { w: 1, role: "", c: p } })
        }
        return [
            chars([["!","1","`","!"],["@","2","‘","¡"],["#","3","’","—"],["$","4","“","_"],["%","5","”","\""],
                   ["^","6","≠","="],["&","7","⁷","7"],["*","8","⁸","8"],["(","9","⁹","9"],[")","0","−","-"]]),
            chars([["Q","q","÷","?"],["W","w","∫","¿"],["E","e","×","~"],["R","r","√","\\"],["T","t","∂","|"],
                   ["Y","y","⁄","/"],["U","u","⁴","4"],["I","i","⁵","5"],["O","o","⁶","6"],["P","p","±","+"]]),
            chars([["A","a","≤","<"],["S","s","≥",">"],["D","d","°","("],["F","f","™",")"],["G","g","№","#"],
                   ["H","h","‰","%"],["J","j","¹","1"],["K","k","²","2"],["L","l","³","3"],[";",",",";",","]]),
            [{ w: 1.5, role: "shift", c: [] }].concat(chars([["Z","z","′","{"],["X","x","°","}"],["C","c","«","["],
                   ["V","v","»","]"],["B","b","⁰","0"],["N","n","↑","↑"],["M","m","↓","↓"]]),
                   [{ w: 1.5, role: "back", c: [] }]),
            [{ w: 1.5, role: "sym", c: [] }, { w: 1, role: "", c: [":",".",":","."] }, { w: 1, role: "", c: ["?","/","?","/"] },
             { w: 5, role: "space", c: [] }, { w: 1.5, role: "enter", c: [] }]
        ]
    }

    function widest() {
        var most = 1
        for (var r = 0; r < rows.length; r++) {
            var sum = 0
            for (var k = 0; k < rows[r].length; k++) sum += rows[r][k].w || 1
            most = Math.max(most, sum)
        }
        return most
    }
    readonly property real unit: width / widest()

    function label(key) {
        if (key.role === "shift") return "⇧"
        if (key.role === "back") return "⌫"
        if (key.role === "sym") return sym ? "abc" : "?123"
        if (key.role === "space") return ""
        if (key.role === "enter") return enterText
        return (key.c && key.c[(shift ? 0 : 1) + (sym ? 2 : 0)]) || ""
    }

    function press(key) {
        if (key.role === "shift") { shift = !shift; return }
        if (key.role === "sym") { sym = !sym; shift = false; return }
        if (key.role === "back") { backspace(); return }
        if (key.role === "enter") { enter(); return }
        var text = key.role === "space" ? " " : label(key)
        if (text === "") return
        typed(text)
        shift = false   // one capital, then small letters again, as on KOReader's keyboard
    }

    Rectangle { width: parent.width; height: 3; color: "black" }
    Column {
        id: column
        y: 3
        width: parent.width
        Repeater {
            model: kb.rows.length
            Row {
                id: line
                property var keys: kb.rows[index]
                // Rows narrower than the widest are centred, as KOReader's are.
                x: {
                    var sum = 0
                    for (var k = 0; k < keys.length; k++) sum += keys[k].w || 1
                    return Math.round((kb.width - sum * kb.unit) / 2)
                }
                Repeater {
                    model: line.keys.length
                    Rectangle {
                        property var key: line.keys[index]
                        readonly property bool held: area.pressed ||
                            (key.role === "shift" && kb.shift) || (key.role === "sym" && kb.sym)
                        width: Math.round((key.w || 1) * kb.unit)
                        height: kb.keyHeight
                        color: held ? "black" : "white"
                        border.color: "#999999"
                        border.width: 1
                        Text {
                            anchors.centerIn: parent
                            text: kb.label(parent.key)
                            color: parent.held ? "white" : "black"
                            font.pixelSize: kb.fontSize
                            font.bold: parent.key.role === "enter"
                        }
                        MouseArea { id: area; anchors.fill: parent; onClicked: kb.press(parent.key) }
                    }
                }
            }
        }
    }
}
