// The Browser app's screen on a PocketBook: the firmware's own web engine (Chromium)
// showing the page, inside khome's kind of interface. Black on white, big things to
// tap, nothing animated, buttons that turn the page instead of scrolling.
//
// main.lua writes config.json (address, sizes, words in the reader's language,
// bookmarks) and reads back events.txt, where this file notes what happened.
import QtQuick 2.12
import QtQuick.Window 2.12
import QtWebEngine 1.8

Window {
    id: win
    visible: true
    width: Screen.width
    height: Screen.height
    color: "white"

    property var cfg: ({})
    property var words: ({})
    property int ts: 96            // a touch target
    property int pad: 14
    property int fontTitle: 34
    property int fontBody: 28
    property int fontSmall: 24
    property int panel: 0          // the firmware's status bar
    property string cfgPath: ""
    property var marks: []         // addresses that are bookmarks
    property var events: []
    property int seq: 0
    property string sheet: ""      // "", "more", "address", "message"
    property string message: ""
    property real zoom: 1.0
    // Where the keyboard's letters go: "" (no keyboard), "address", or "page" (a box
    // on the web page).
    property string typing: ""
    property string addressText: ""
    property string pageText: ""       // what the box on the page holds
    property bool pageSecret: false    // a password: shown as dots
    property bool pageLines: false     // a box of several lines: Enter makes a new one
    property string pageHint: ""

    function word(key, fallback) { return words[key] || fallback }

    function isMarked(url) { return marks.indexOf(String(url)) >= 0 }

    // Note something for main.lua. The whole list is written each time.
    function note(ev) {
        if (!cfg.events) return
        seq += 1
        ev.seq = seq
        ev.sid = cfg.sid
        events.push(JSON.stringify(ev))
        var xhr = new XMLHttpRequest()
        xhr.open("PUT", "file://" + cfg.events)
        xhr.send(events.join("\n") + "\n")
    }

    // What was typed: an address, or words to search for.
    function fromInput(text) {
        text = text.trim()
        if (text === "") return ""
        if (/^https?:\/\/\S+$/i.test(text)) return text
        if (!/\s/.test(text)) {
            var host = text.split(/[\/?#]/)[0]
            if (/^[\w.-]+\.[a-z]{2,}(:\d+)?$/i.test(host)) return "https://" + text
            if (/^(localhost|\d+\.\d+\.\d+\.\d+)(:\d+)?$/i.test(host)) return "http://" + text
        }
        return (cfg.search || "https://duckduckgo.com/?q=%s").replace("%s", encodeURIComponent(text))
    }

    function go(text) {
        var url = fromInput(text)
        sheet = ""
        typing = ""
        if (url !== "") view.url = url
    }

    function setZoom(z) {
        zoom = Math.max(0.5, Math.min(4, Math.round(z * 10) / 10))
        view.zoomFactor = zoom
        note({ t: "zoom", zoom: zoom })
    }

    function turn(direction) {
        // Nearly a screenful, so a line or two is seen twice and the place isn't lost.
        view.runJavaScript("window.scrollBy(0, Math.round(window.innerHeight * 0.9) * " + direction + ")")
    }

    // ---- typing into the web page
    // The firmware's keyboard opens whenever a box on a page takes the focus. So no
    // box ever does: the script below (put in every page) catches the tap, and the
    // keyboard here writes into the box through pageEdit().
    readonly property string pageScript: "(function(){if(window.__khome)return;window.__khome=true;" +
        "function ok(e){if(!e||!e.tagName||e.disabled||e.readOnly)return false;" +
        "if(e.tagName==='TEXTAREA')return true;" +
        "return e.tagName==='INPUT'&&/^(text|search|email|url|tel|password|number)$/.test((e.getAttribute('type')||'text').toLowerCase())}" +
        "function say(o){console.log('khome-kb:'+JSON.stringify(o))}" +
        "function open(e){window.__khEl=e;say({open:true,value:e.value,secret:e.type==='password'," +
        "lines:e.tagName==='TEXTAREA',hint:e.getAttribute('placeholder')||e.getAttribute('aria-label')||''});" +
        "try{e.scrollIntoView({block:'center'})}catch(x){}}" +
        "function down(ev){var e=ev.target;if(ok(e)){ev.preventDefault();ev.stopPropagation();if(window.__khEl!==e)open(e)}" +
        "else if(window.__khEl){window.__khEl=null;say({open:false})}}" +
        "['touchstart','mousedown'].forEach(function(n){window.addEventListener(n,down,{capture:true,passive:false})});" +
        "window.addEventListener('focusin',function(ev){var e=ev.target;if(ok(e)){e.blur();if(window.__khEl!==e)open(e)}},true);" +
        "})()"

    // how: "add" (text), "back" (rub out one), "enter"
    function pageEdit(how, text) {
        var js = "(function(how,text){var e=window.__khEl;if(!e)return null;" +
            "function put(v){var p=e.tagName==='TEXTAREA'?HTMLTextAreaElement.prototype:HTMLInputElement.prototype;" +
            "Object.getOwnPropertyDescriptor(p,'value').set.call(e,v);" +
            "e.dispatchEvent(new Event('input',{bubbles:true}))}" +
            "if(how==='add'){put(e.value+text);return e.value}" +
            "if(how==='back'){var a=Array.from(e.value);a.pop();put(a.join(''));return e.value}" +
            "if(e.tagName==='TEXTAREA'){put(e.value+'\\n');return e.value}" +
            "var o={key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true,cancelable:true};" +
            "var go=e.dispatchEvent(new KeyboardEvent('keydown',o));e.dispatchEvent(new KeyboardEvent('keypress',o));" +
            "e.dispatchEvent(new KeyboardEvent('keyup',o));e.dispatchEvent(new Event('change',{bubbles:true}));" +
            "window.__khEl=null;" +
            "if(go&&e.form){var b=e.form.querySelector('button[type=submit],input[type=submit],button:not([type])');" +
            "if(b)b.click();else e.form.submit()}return false})(" + JSON.stringify(how) + "," + JSON.stringify(text || "") + ")"
        view.runJavaScript(js, WebEngineScript.ApplicationWorld, function(result) {
            if (result === false || result === null || result === undefined) {
                if (how === "enter" || result === null) win.typing = ""
            } else {
                win.pageText = String(result)
            }
        })
    }

    function pageSaid(message) {
        var o
        try { o = JSON.parse(message.substring(9)) } catch (e) { return }
        if (o.open) {
            sheet = ""
            pageText = o.value || ""
            pageSecret = o.secret === true
            pageLines = o.lines === true
            pageHint = o.hint || ""
            typing = "page"
        } else if (typing === "page") {
            typing = ""
        }
    }

    function doneTyping() {
        if (typing === "page") view.runJavaScript("window.__khEl=null", WebEngineScript.ApplicationWorld)
        typing = ""
    }

    function close() {
        note({ t: "closed" })
        Qt.quit()
    }

    Component.onCompleted: {
        var args = Qt.application.arguments
        for (var i = 0; i < args.length; i++) {
            if (args[i].indexOf("khome-config=") === 0) cfgPath = args[i].substring(13)
            if (args[i].indexOf("khome-panel=") === 0) panel = parseInt(args[i].substring(12)) || 0
        }
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            try { cfg = JSON.parse(xhr.responseText) } catch (e) { cfg = {} }
            words = cfg.words || {}
            ts = cfg.touch || ts
            pad = cfg.pad || pad
            fontTitle = cfg.font_title || fontTitle
            fontBody = cfg.font_body || fontBody
            fontSmall = cfg.font_small || fontSmall
            marks = cfg.bookmarks || []
            zoom = cfg.zoom || 1.5
            view.zoomFactor = zoom
            if (cfg.user_agent) profile.httpUserAgent = cfg.user_agent
            if (cfg.downloads) profile.downloadPath_ = cfg.downloads
            if (cfg.keyboard && cfg.keyboard.length > 0) keyboard.rows = cfg.keyboard
            if (cfg.show === "address") sheet = "address"
            else view.url = cfg.url || "about:blank"
        }
        xhr.open("GET", "file://" + cfgPath)
        xhr.send()
    }

    WebEngineProfile {
        id: profile
        // Nothing is kept once the browser is closed: the PocketBook's storage has no
        // private place for the keys that signing in to a website leaves behind.
        offTheRecord: true
        property string downloadPath_: ""
        onDownloadRequested: {
            if (downloadPath_ === "") { download.cancel(); return }
            var name = String(download.path).split("/").pop() || "download"
            download.path = downloadPath_ + "/" + name
            download.accept()
            win.message = win.word("saving", "Saving “%1” in the Downloads folder…").replace("%1", name)
            win.sheet = "message"
        }
        onDownloadFinished: {
            var name = String(download.path).split("/").pop()
            if (download.state === WebEngineDownloadItem.DownloadCompleted) {
                win.message = win.word("saved", "“%1” is saved in the Downloads folder.").replace("%1", name)
                win.note({ t: "saved", path: String(download.path) })
            } else {
                win.message = win.word("not_saved", "The file couldn't be saved. Check Wi-Fi and free space, then try again.")
            }
            win.sheet = "message"
        }
    }

    // ---- the title bar: Back, the page's name (tap it to go somewhere else), More
    Item {
        id: bar
        y: win.panel
        width: parent.width
        height: win.ts + 3
        KButton {
            id: back
            plain: true
            width: Math.max(win.ts * 1.6, 60)
            height: win.ts
            fontSize: win.fontBody
            text: "‹ " + win.word("back", "Back")
            onTapped: {
                if (win.typing === "page") win.doneTyping()
                else if (win.sheet !== "") win.sheet = ""
                else if (view.canGoBack) view.goBack()
                else win.close()
            }
        }
        KButton {
            id: more
            plain: true
            anchors.right: parent.right
            width: back.width
            height: win.ts
            fontSize: win.fontBody
            text: win.word("more", "More")
            onTapped: win.sheet = (win.sheet === "more" ? "" : "more")
        }
        Text {
            anchors.left: back.right
            anchors.right: more.left
            height: win.ts
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
            font.pixelSize: win.fontTitle
            font.bold: true
            elide: Text.ElideRight
            text: view.loading ? win.word("loading", "Opening the page…")
                               : (view.title !== "" ? view.title : win.word("browser", "Browser"))
            MouseArea { anchors.fill: parent; onClicked: win.sheet = "address" }
        }
        Rectangle { y: win.ts; width: parent.width; height: 3; color: "black" }
    }

    // ---- the page
    WebEngineView {
        id: view
        anchors.top: bar.bottom
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: win.typing === "page" ? typingBar.top : pager.top
        profile: profile
        backgroundColor: "white"
        settings.focusOnNavigationEnabled: false
        settings.showScrollBars: false
        settings.pluginsEnabled: false
        settings.playbackRequiresUserGesture: true

        // Nothing moves on an e-ink screen without smearing: no animation, no gliding.
        userScripts: [
            WebEngineScript {
                name: "khome-keyboard"
                injectionPoint: WebEngineScript.DocumentCreation
                worldId: WebEngineScript.ApplicationWorld
                runOnSubframes: true
                sourceCode: win.pageScript
            },
            WebEngineScript {
                injectionPoint: WebEngineScript.DocumentReady
                worldId: WebEngineScript.ApplicationWorld
                sourceCode: "(function(){var s=document.createElement('style');" +
                    "s.textContent='*,*::before,*::after{animation:none!important;transition:none!important;" +
                    "scroll-behavior:auto!important}';(document.head||document.documentElement).appendChild(s)})()"
            },
            WebEngineScript {
                // What is left of adverts once their servers can't be reached: empty boxes.
                name: "khome-ads"
                injectionPoint: WebEngineScript.DocumentReady
                worldId: WebEngineScript.ApplicationWorld
                sourceCode: "(function(){if(!" + (win.cfg.block_ads === true) + ")return;" +
                    "var s=document.createElement('style');s.textContent='" +
                    "ins.adsbygoogle,iframe[src*=\"doubleclick\"],iframe[src*=\"googlesyndication\"],iframe[id^=\"google_ads\"]," +
                    "[id^=\"div-gpt-ad\"],[id^=\"taboola-\"],[class*=\"taboola\"],[class*=\"outbrain\"],[data-ad-slot],[data-ad-unit]," +
                    ".ad-container,.ad-slot,.ad-banner,.ad-unit,.ad-wrapper,.adsbox,.advertisement,.sponsored-content" +
                    "{display:none!important}';(document.head||document.documentElement).appendChild(s)})()"
            }
        ]

        onJavaScriptConsoleMessage: {
            if (message.indexOf("khome-kb:") === 0) win.pageSaid(message)
        }
        onLoadingChanged: {
            if (loadRequest.status === WebEngineView.LoadStartedStatus && win.typing === "page") win.typing = ""
            if (loadRequest.status === WebEngineView.LoadSucceededStatus) {
                var u = String(view.url)
                if (u.indexOf("http") === 0) win.note({ t: "visit", url: u, title: view.title })
            }
        }
        // A link that wants a window of its own gets this one.
        onNewViewRequested: view.url = request.requestedUrl
        onRenderProcessTerminated: {
            win.message = win.word("crashed", "The page was too much for the browser and was closed. Try another page.")
            win.sheet = "message"
        }
        onFullScreenRequested: request.accept()
    }

    // ---- turning the page
    Item {
        id: pager
        visible: win.typing === ""
        anchors.bottom: parent.bottom
        width: parent.width
        height: win.ts + 2
        Rectangle { width: parent.width; height: 2; color: "black" }
        KButton {
            y: 2; plain: true
            width: parent.width * 0.34; height: win.ts
            fontSize: win.fontBody
            text: "‹ " + win.word("previous", "Previous")
            onTapped: win.turn(-1)
        }
        Text {
            y: 2
            anchors.horizontalCenter: parent.horizontalCenter
            height: win.ts
            width: parent.width * 0.32
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
            font.pixelSize: win.fontSmall
            elide: Text.ElideMiddle
            text: {
                var m = String(view.url).match(/^https?:\/\/(?:www\.)?([^\/:?#]+)/)
                return m ? m[1] : ""
            }
        }
        KButton {
            y: 2; plain: true
            anchors.right: parent.right
            width: parent.width * 0.34; height: win.ts
            fontSize: win.fontBody
            text: win.word("next", "Next") + " ›"
            onTapped: win.turn(1)
        }
    }

    // ---- sheets: a window of big buttons over the page
    MouseArea {
        // A tap outside a sheet closes it (and doesn't reach the page).
        anchors.top: bar.bottom
        anchors.bottom: parent.bottom
        width: parent.width
        visible: win.sheet !== ""
        onClicked: if (win.sheet !== "address") win.sheet = ""
    }

    Rectangle {
        id: moreSheet
        visible: win.sheet === "more"
        anchors.bottom: parent.bottom
        width: parent.width
        height: moreColumn.height + 2 * win.pad
        color: "white"
        border.color: "black"
        border.width: 3
        Column {
            id: moreColumn
            x: win.pad * 2
            y: win.pad
            width: parent.width - 4 * win.pad
            spacing: win.pad / 2
            KButton {
                width: parent.width; height: win.ts; fontSize: win.fontBody; primary: true
                text: win.word("go_to", "Go to a website or search")
                onTapped: win.sheet = "address"
            }
            KButton {
                width: parent.width; height: win.ts; fontSize: win.fontBody
                enabled_: String(view.url).indexOf("http") === 0
                text: win.isMarked(view.url) ? win.word("unmark", "Remove from bookmarks")
                                             : win.word("mark", "Add to bookmarks")
                onTapped: {
                    var u = String(view.url)
                    var list = win.marks.slice()
                    if (win.isMarked(u)) {
                        list.splice(list.indexOf(u), 1)
                        win.note({ t: "unmark", url: u })
                    } else {
                        list.push(u)
                        win.note({ t: "mark", url: u, title: view.title })
                    }
                    win.marks = list
                    win.sheet = ""
                }
            }
            KButton {
                width: parent.width; height: win.ts; fontSize: win.fontBody
                text: win.word("reload", "Load the page again")
                onTapped: { win.sheet = ""; view.reload() }
            }
            Row {
                width: parent.width
                spacing: win.pad
                KButton {
                    width: (parent.width - win.pad) / 2; height: win.ts; fontSize: win.fontBody
                    text: win.word("smaller", "Smaller text")
                    onTapped: win.setZoom(win.zoom - 0.2)
                }
                KButton {
                    width: (parent.width - win.pad) / 2; height: win.ts; fontSize: win.fontBody
                    text: win.word("bigger", "Bigger text")
                    onTapped: win.setZoom(win.zoom + 0.2)
                }
            }
            KButton {
                width: parent.width; height: win.ts; fontSize: win.fontBody
                enabled_: view.canGoForward
                text: win.word("forward", "Forward")
                onTapped: { win.sheet = ""; view.goForward() }
            }
            KButton {
                width: parent.width; height: win.ts; fontSize: win.fontBody
                text: win.word("close", "Close the browser")
                onTapped: win.close()
            }
            KButton {
                width: parent.width; height: win.ts; fontSize: win.fontBody
                text: win.word("cancel", "Cancel")
                onTapped: win.sheet = ""
            }
        }
    }

    Rectangle {
        id: addressSheet
        visible: win.sheet === "address"
        anchors.top: bar.bottom
        width: parent.width
        height: addressColumn.height + 2 * win.pad
        color: "white"
        border.color: "black"
        border.width: 3
        onVisibleChanged: {
            if (visible) {
                win.addressText = ""
                win.typing = "address"
            } else if (win.typing === "address") {
                win.typing = ""
            }
        }
        Column {
            id: addressColumn
            x: win.pad * 2
            y: win.pad
            width: parent.width - 4 * win.pad
            spacing: win.pad
            Text {
                width: parent.width
                font.pixelSize: win.fontBody
                font.bold: true
                text: win.word("go_to", "Go to a website or search")
            }
            Rectangle {
                width: parent.width
                height: win.ts
                border.color: "black"
                border.width: 3
                // Not a text field of Qt's: that would bring up the firmware's keyboard.
                Text {
                    anchors.fill: parent
                    anchors.margins: win.pad
                    verticalAlignment: Text.AlignVCenter
                    horizontalAlignment: contentWidth > width ? Text.AlignRight : Text.AlignLeft
                    font.pixelSize: win.fontBody
                    clip: true
                    text: win.addressText + "▏"
                }
            }
            Text {
                width: parent.width
                wrapMode: Text.WordWrap
                font.pixelSize: win.fontSmall
                text: win.word("go_hint", "Type an address, or words to look for.")
            }
            Row {
                width: parent.width
                spacing: win.pad
                KButton {
                    width: (parent.width - win.pad) / 2; height: win.ts; fontSize: win.fontBody
                    text: win.word("cancel", "Cancel")
                    onTapped: {
                        win.sheet = ""
                        if (String(view.url) === "" || String(view.url) === "about:blank") win.close()
                    }
                }
                KButton {
                    width: (parent.width - win.pad) / 2; height: win.ts; fontSize: win.fontBody; primary: true
                    text: win.word("go", "Go")
                    onTapped: win.go(win.addressText)
                }
            }
        }
    }

    // ---- the keyboard, and over it what is being typed into the page
    Keyboard {
        id: keyboard
        visible: win.typing !== ""
        anchors.bottom: parent.bottom
        width: parent.width
        keyHeight: Math.round(win.ts * 0.95)
        fontSize: win.fontBody
        enterText: win.typing === "address" ? win.word("go", "Go") : "⏎"
        onTyped: {
            if (win.typing === "address") win.addressText += text
            else win.pageEdit("add", text)
        }
        onBackspace: {
            if (win.typing === "address") {
                var chars = Array.from(win.addressText)
                chars.pop()
                win.addressText = chars.join("")
            } else {
                win.pageEdit("back")
            }
        }
        onEnter: {
            if (win.typing === "address") win.go(win.addressText)
            else win.pageEdit("enter")
        }
    }

    Rectangle {
        id: typingBar
        visible: win.typing === "page"
        anchors.bottom: keyboard.top
        width: parent.width
        height: win.ts + 3
        color: "white"
        Rectangle { width: parent.width; height: 3; color: "black" }
        Text {
            y: 3
            x: win.pad
            width: parent.width - done.width - 3 * win.pad
            height: win.ts
            verticalAlignment: Text.AlignVCenter
            horizontalAlignment: contentWidth > width ? Text.AlignRight : Text.AlignLeft
            clip: true
            font.pixelSize: win.fontBody
            color: win.pageText === "" ? "#666666" : "black"
            text: win.pageText === "" ? (win.pageHint !== "" ? win.pageHint : win.word("type_here", "Type here"))
                : (win.pageSecret ? new Array(Array.from(win.pageText).length + 1).join("•") : win.pageText.replace(/\n/g, " ↵ ")) + "▏"
        }
        KButton {
            id: done
            y: 3 + win.pad / 2
            anchors.right: parent.right
            anchors.rightMargin: win.pad
            width: win.ts * 1.6
            height: win.ts - win.pad
            fontSize: win.fontBody
            text: win.word("done", "Done")
            onTapped: win.doneTyping()
        }
    }

    // For trying the keyboard without fingers: config.json's "test" is typed into the
    // first box of the page once it has loaded ("\n" presses Enter).
    Timer {
        id: testTimer
        property int at: -1
        interval: 700
        repeat: true
        running: false
        onTriggered: {
            var text = win.cfg.test || ""
            if (at < 0) {
                view.runJavaScript("(function(){var e=document.querySelector('input[type=text],input[type=search],input:not([type]),textarea');" +
                    "if(e)e.dispatchEvent(new MouseEvent('mousedown',{bubbles:true,cancelable:true}))})()", WebEngineScript.ApplicationWorld)
                at = 0
            } else if (at < text.length) {
                var ch = text.charAt(at)
                at += 1
                if (ch === "\n") keyboard.enter()
                else keyboard.typed(ch)
            } else {
                running = false
            }
        }
    }
    Connections {
        target: view
        onLoadingChanged: {
            if (loadRequest.status === WebEngineView.LoadSucceededStatus && win.cfg.test && testTimer.at < 0)
                testTimer.running = true
        }
    }

    Rectangle {
        id: messageSheet
        visible: win.sheet === "message"
        anchors.centerIn: parent
        width: parent.width * 0.9
        height: messageColumn.height + 2 * win.pad
        color: "white"
        border.color: "black"
        border.width: 3
        radius: win.ts / 8
        Column {
            id: messageColumn
            x: win.pad * 2
            y: win.pad
            width: parent.width - 4 * win.pad
            spacing: win.pad
            Text {
                width: parent.width
                wrapMode: Text.WordWrap
                horizontalAlignment: Text.AlignHCenter
                font.pixelSize: win.fontBody
                text: win.message
            }
            KButton {
                width: parent.width; height: win.ts; fontSize: win.fontBody
                text: win.word("ok", "OK")
                onTapped: win.sheet = ""
            }
        }
    }
}
