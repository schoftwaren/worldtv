import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import Wtv

ApplicationWindow {
    id: root

    // ------------------------------------------------------------------
    // 10-foot couch UI for 1280x800 (Steam Deck). Driveable fully by
    // keyboard + gamepad (gamepad emits arrow/Return/Escape/F/... keys).
    // Views: Sidebar (countries/categories/favs) | channel grid, plus a
    // full-screen player overlay. Focus lives either on the lists (browse)
    // or on keyRoot (player / idle).
    // ------------------------------------------------------------------

    visible: false // show() from main after the size is applied
    // Explicit size, desktop only: without QML-declared width/height the
    // window gets auto-sized to content on desktop (came up 941x1030 under
    // xvfb; clobbered any resize() from main). WORLDTV_WINDOW_SIZE
    // overrides via QQmlProperty. Android keeps auto sizing (fullscreen
    // surface owns the geometry).
    width: Qt.platform.os === "android" ? implicitWidth : 1280
    height: Qt.platform.os === "android" ? implicitHeight : 800
    color: "#101418"
    font.pixelSize: 15

    // ---------------- design tokens ----------------
    QtObject {
        id: tk
        readonly property color bg: "#101418"
        readonly property color panel: "#181E24"
        readonly property color panel2: "#1F2730"
        readonly property color line: "#2A3540"
        readonly property color text: "#E8EDF2"
        readonly property color dim: "#8FA1B3"
        readonly property color accent: "#4FC3F7"
        readonly property color accentDim: "#265D75"
        readonly property color fav: "#FFC107"
        readonly property int radius: 10
        readonly property int cell: 150
        readonly property int cellH: 118
    }

    // ---------------- app state ----------------
    property string view: "browse"            // browse | player
    property string focusPane: "grid"         // browse: which pane the pad drives
    property bool searchOpen: false
    property bool settingsOpen: false
    onSettingsOpenChanged: {
        // Deterministic focus: the overlay is a Loader, so closing it
        // strands focus on whatever random item last held it (a search
        // field eats arrows silently — the third focus-lottery variant
        // the pad-flow test caught). keyRoot is the router: always the
        // resting focus owner.
        if (!settingsOpen && view === "browse")
            keyRoot.forceActiveFocus()
    }
    property var currentChannel: null
    property int streamIndex: 0
    property string playState: "idle"         // idle|connecting|playing|error
    property string playError: ""
    property bool overlayVisible: true
    property bool mpvReady: false     // mpvqt renderer-backed (GL) ready
    property bool mpvArmed: false     // core usable (renderer or not)
    property bool storeLoaded: Store.loaded  // catalog parsed (deferred load)
    property var pendingChannel: null
    property string debugState: ""

    onStoreLoadedChanged: {
        // Deferred catalog parse just landed: build nav, refresh header,
        // and honor anything parked while the shell was mounting.
        navModel.build()
        if (root.pendingChannel) {
            const row = root.pendingChannel
            root.pendingChannel = null
            root.playChannel(row)
        }
    }

    // Bound-key helpers: keyboard handlers compare against Settings.key()
    // so the settings overlay rebinds them at runtime. Returns true when
    // the event matched `action` (callers accept it).
    function isKey(ev, action) {
        const k = Settings.key(action)
        return ev.key === k ||
               (k === Qt.Key_Return && ev.key === Qt.Key_Enter) ||
               (k === Qt.Key_Enter && ev.key === Qt.Key_Return)
    }
    // PAD ENTRY POINT (2026-12-22 round): gamepad.cpp calls this directly
    // with a Qt key — the pad NEVER travels through the QML focus chain.
    // The key-lottery lesson: after a click/settings/player round-trip,
    // "whatever holds focus" can be a tile delegate, the search field
    // (eats arrows silently), or nothing — each swallows a different key
    // subset. Dispatching on the ROOT makes every pad key land in ONE
    // router regardless of focus state. keyRoot's Keys handlers keep the
    // identical branches for physical keyboards (two transports, one law).
    // The `int` type annotation is REQUIRED: C++ invokeMethod("padInput",
    // Q_ARG(int,...)) resolves the meta-object method by mangled name
    // "padInput(int)" — an untyped JS parameter registers no such method
    // (probe-verified: "No such method Main_QMLTYPE_8::padInput(int)").
    function padInput(key: int) {
        // NB: capturing() is a Q_INVOKABLE METHOD, not a property — the
        // truthy-function guard `if (Settings.capturing)` swallowed EVERY
        // pad key into capture mode (the final root cause of the whole
        // "pad does not work" session; probe: capturing= function()).
        if (Settings.capturing()) {
            Settings.captureKey(key)
            return
        }
        const ev = { key: key, accepted: false }
        if (view === "player") {
            if (key === Qt.Key_Escape || key === Qt.Key_Back ||
                    isKey(ev, "back")) {
                stopPlayback()
            } else if (key === Qt.Key_S || key === Qt.Key_Y) {
                gotoSettings()
            } else if (isKey(ev, "pause")) {
                mpv.setProp("pause", !mpv.getProperty("pause"))
            } else if (isKey(ev, "mute")) {
                mpv.setProp("mute", !mpv.getProperty("mute"))
            } else if (isKey(ev, "reload")) {
                streamIndex = 0
                startStream()
            } else if (isKey(ev, "nextFeed")) {
                nextMirror()
            } else if (key === Qt.Key_PageUp || key === Qt.Key_PageDown ||
                       isKey(ev, "prevChannel") || isKey(ev, "nextChannel")) {
                const up = key === Qt.Key_PageUp || isKey(ev, "prevChannel")
                zapChannel(up ? -1 : 1)
            }
            overlayBump()
            return
        }
        // settings overlay open: Esc/S/Y close it (matches its own handler)
        if (settingsOpen) {
            if (key === Qt.Key_Escape || key === Qt.Key_S ||
                    key === Qt.Key_Y)
                closeSettings()
            return
        }
        if (searchField.activeFocus) {
            // search is open: pad Back leaves it, everything else types
            // nothing — arrows/Enter here navigate the RESULTS instead.
            if (key === Qt.Key_Escape) {
                searchField.text = ""
                Store.search = ""
                searchOpen = false
                keyRoot.forceActiveFocus()
            } else if (key === Qt.Key_Return || key === Qt.Key_Enter) {
                gridLoader.item.forceActiveFocus()
                focusPane = "grid"
            } else if (key === Qt.Key_Up || key === Qt.Key_Down) {
                gridMove(key === Qt.Key_Up ? "up" : "down")
            }
            return
        }
        // browse router (identical law to keyRoot's branch below)
        if (isKey(ev, "play")) {
            if (focusPane === "nav")
                navActivate()
            else
                gridActivate()
        } else if (key === Qt.Key_Escape) {
            focusPane = "grid"
        } else if (key === Qt.Key_Left) {
            if (focusPane === "grid") {
                const g = gridLoader.item
                if (g && g.currentIndex % gridCols() === 0 &&
                        Store.search === "")
                    focusPane = "nav"
                else
                    gridMove("left")
            }
        } else if (key === Qt.Key_Right) {
            if (focusPane === "nav")
                navActivate()
            else
                gridMove("right")
        } else if (key === Qt.Key_Up) {
            if (focusPane === "nav")
                navMove("up")
            else
                gridMove("up")
        } else if (key === Qt.Key_Down) {
            if (focusPane === "nav")
                navMove("down")
            else
                gridMove("down")
        } else if (key === Qt.Key_PageUp) {
            if (focusPane === "nav")
                navMove("pageUp")
            else
                gridMove("pageUp")
        } else if (key === Qt.Key_PageDown) {
            if (focusPane === "nav")
                navMove("pageDown")
            else
                gridMove("pageDown")
        } else if (key === Qt.Key_Home) {
            gridMove("home")
        } else if (key === Qt.Key_End) {
            gridMove("end")
        } else if (isKey(ev, "favorite")) {
            gridFav()
        } else if (key === Qt.Key_S || key === Qt.Key_Y) {
            gotoSettings()
        } else if (key === Qt.Key_Slash && !searchOpen) {
            searchOpen = true
            searchField.forceActiveFocus()
        }
    }
    function gotoSettings() {
        settingsOpen = true
        // The Loader instantiates the overlay ASYNCHRONOUSLY: on the first
        // open, settingsLoader.item is still null this frame and an inline
        // forceActiveFocus() silently no-op'd — focus stayed on the grid,
        // so every key kept hitting the grid handler and the overlay
        // looked dead (the "keyboard does not work" bug). Wait for the
        // item, THEN focus it.
        if (settingsLoader.item)
            settingsLoader.item.forceActiveFocus()
        else
            settingsFocusTimer.restart()
    }
    Timer {
        id: settingsFocusTimer
        interval: 50
        repeat: true
        onTriggered: {
            if (root.settingsOpen && root.settingsLoader.item) {
                root.settingsLoader.item.forceActiveFocus()
                stop()
            } else if (!root.settingsOpen) {
                stop()
            }
        }
    }
    function closeSettings() {
        settingsOpen = false
        if (view === "player")
            keyRoot.forceActiveFocus()
        else
            gridLoader.item.forceActiveFocus()
    }

    function computeDebugState() {
        debugState = view + "/" + playState +
            (playError ? "/" + playError : "")
    }
    onPlayStateChanged: computeDebugState()
    onPlayErrorChanged: computeDebugState()
    Component.onCompleted:
        gridLoader.item.forceActiveFocus() // couch: grid highlight at launch
    onViewChanged: {
        computeDebugState()
        if (view === "player")
            keyRoot.forceActiveFocus()
        else if (gridLoader.item)
            gridLoader.item.forceActiveFocus()
    }

    // ---------------- playback ----------------
    function playChannel(row) {
        if (!row || !row.id)
            return
        // Catalog still parsing (first ~100ms after launch): park the
        // request; startStream() resolves it once the slice exists.
        if (!root.storeLoaded) {
            root.pendingChannel = row
            return
        }
        Recent.add(row.id)
        if (!root.mpvArmed) {
            root.pendingChannel = row
            return
        }
        currentChannel = row
        streamIndex = 0
        startStream()
    }

    function startStream() {
        if (!currentChannel)
            return
        const urls = Store.streamUrls(currentChannel.id)
        if (streamIndex >= urls.length) {
            playState = "error"
            playError = "all " + urls.length + " streams failed"
            return
        }
        const s = urls[streamIndex]
        playState = "connecting"
        playError = ""
        overlayVisible = true
        view = "player"
        // per-stream HTTP options (some mirrors need UA/referrer)
        const headers = []
        if (s.ref)
            headers.push("Referer: " + s.ref)
        // setProp/sendCommand: GUI-thread sanitizing wrappers — plain
        // setProperty() queues JS arrays cross-thread and intermittently
        // crashes on Android (QJSValue::toVariant off the GUI thread).
        mpv.setProp("http-header-fields", headers)
        mpv.setProp("user-agent",
                        s.ua ? s.ua : "VLC/3.0.20 LibVLC/3.0.20")
        mpv.setProp("network-timeout", 15)
        mpv.sendCommand(["loadfile", s.u])
        computeDebugState()
    }

    function nextMirror() {
        if (!currentChannel)
            return
        const urls = Store.streamUrls(currentChannel.id)
        if (streamIndex + 1 < urls.length) {
            streamIndex++
            startStream()
        } else {
            playState = "error"
            playError = "all " + urls.length + " streams failed"
        }
    }

    // PgUp/PgDn + mouse wheel: hop the filtered slice while playing.
    // Both hops run in C++ over slice indexes — the old code called
    // Store.channels.get(i) per row, building ~1600 QVariantMaps on
    // every keypress on "All channels" (the zap stutter).
    function zapChannel(step) {
        const total = Store.channels.count
        if (total === 0)
            return
        const curRow = currentChannel
            ? Store.sliceRowOfChannel(currentChannel.id) : -1
        const nid = Store.nextZapId(curRow, step)
        if (!nid)
            return
        const nx = Store.channelById(nid)
        if (nx && nx.id) {
            currentChannel = nx
            streamIndex = 0
            startStream()
        }
    }

    function stopPlayback() {
        mpv.sendCommand(["stop"])
        playState = "idle"
        playError = ""
        view = "browse"
        currentChannel = null
        overlayVisible = true
    }

    function demoPlay(channelId) {
        // WORLDTV_AUTOPLAY / demo drivers fire at 1.5s — the deferred
        // catalog parse may not have landed yet (loadAsync). If the id
        // isn't resolvable yet, PARK it: onStoreLoadedChanged replays
        // pendingChannel once the store reports loaded.
        const row = Store.channelById(channelId)
        if (row && row.id) {
            playChannel(row)
        } else {
            pendingChannel = { id: channelId }
        }
    }
    function demoBack() {
        stopPlayback()
    }

    // ---------------- global key surface ----------------
    // keyRoot holds focus in the player and whenever no list has it.
    // COUCH INPUT LAW (2026-12-22 round): the pad delivers REAL keys to
    // the focused item, but QML focus is a lottery — click a tile, open
    // settings, come back… and focus sits somewhere that ignores arrows.
    // So keyRoot is ALSO the browse router: when focusPane is "grid" or
    // "nav", it drives the GridView/ListView imperatively (moveCurrent,
    // activate current). This makes the pad work no matter which item
    // the last click left focused.
    // Grid router helpers (pane "grid")
    function gridCols() {
        const g = gridLoader.item
        if (!g || !(g.width > 0) || !(g.cellWidth > 0))
            return 1 // offscreen/harness: width not laid out yet
        return Math.max(1, Math.floor(g.width / g.cellWidth))
    }
    function gridMove(dir) {
        const g = gridLoader.item
        if (!g || Store.channels.count === 0)
            return true
        const n = Store.channels.count
        const cols = gridCols()
        let i = g.currentIndex
        if (dir === "up") i -= cols
        else if (dir === "down") i += cols
        else if (dir === "left") i -= 1
        else if (dir === "right") i += 1
        else if (dir === "pageUp") i -= cols * 4
        else if (dir === "pageDown") i += cols * 4
        else if (dir === "home") i = 0
        else if (dir === "end") i = n - 1
        g.currentIndex = Math.max(0, Math.min(n - 1, i))
        return true
    }
    function gridActivate() {
        const g = gridLoader.item
        if (!g)
            return true
        const row = Store.channels.get(g.currentIndex)
        if (row && row.id)
            playChannel(row)
        return true
    }
    function gridFav() {
        const g = gridLoader.item
        if (!g)
            return true
        const row = Store.channels.get(g.currentIndex)
        if (row && row.id)
            Favs.toggle(row.id)
        return true
    }
    // Sidebar router helpers (pane "nav")
    function navMove(dir) {
        const nl = navList
        const n = nl.count
        if (n === 0)
            return true
        let i = nl.currentIndex + (dir === "up" ? -1
                                  : dir === "down" ? 1
                                  : dir === "pageUp" ? -6
                                  : dir === "pageDown" ? 6 : 0)
        nl.currentIndex = Math.max(0, Math.min(n - 1, i))
        return true
    }
    function navActivate() {
        navList.applyNav()
        focusPane = "grid"
        return true
    }
    // True when ev is one of the arrows (incl. LB/RB as PgUp/PgDn)
    function isArrow(ev) {
        return ev.key === Qt.Key_Left || ev.key === Qt.Key_Right ||
               ev.key === Qt.Key_Up || ev.key === Qt.Key_Down ||
               ev.key === Qt.Key_PageUp || ev.key === Qt.Key_PageDown
    }

    Item {
        id: keyRoot
        focus: true
        anchors.fill: parent

        Keys.onPressed: (ev) => {
            // Key-capture mode (settings overlay): every key goes to the
            // capture, nothing else fires. NB: capturing() is a method.
            if (Settings.capturing()) {
                Settings.captureKey(ev.key)
                ev.accepted = true
                return
            }
            if (root.view === "player") {
                if (ev.key === Qt.Key_Escape ||
                        ev.key === Qt.Key_Back ||
                        root.isKey(ev, "back")) {
                    root.stopPlayback()
                    ev.accepted = true
                } else if (ev.key === Qt.Key_S || ev.key === Qt.Key_Y) {
                    // Y is the gamepad's search button and never rebinds
                    // to back/pause; hard-wiring it to Settings gives the
                    // Deck a no-keyboard path into the overlay (there is
                    // no Tab navigation or pointer in Gaming Mode).
                    root.gotoSettings()
                    ev.accepted = true
                } else if (root.isKey(ev, "pause")) {
                    mpv.setProp("pause", !mpv.getProperty("pause"))
                    ev.accepted = true
                } else if (root.isKey(ev, "mute")) {
                    mpv.setProp("mute", !mpv.getProperty("mute"))
                    ev.accepted = true
                } else if (root.isKey(ev, "reload")) {
                    root.streamIndex = 0
                    root.startStream()
                    ev.accepted = true
                } else if (root.isKey(ev, "nextFeed")) {
                    root.nextMirror()
                    ev.accepted = true
                } else if (ev.key === Qt.Key_PageUp ||
                           ev.key === Qt.Key_PageDown ||
                           root.isKey(ev, "prevChannel") ||
                           root.isKey(ev, "nextChannel")) {
                    const up = ev.key === Qt.Key_PageUp ||
                               root.isKey(ev, "prevChannel")
                    root.zapChannel(up ? -1 : 1)
                    ev.accepted = true
                }
                if (ev.accepted)
                    root.overlayBump()
                return
            }
            // browse mode — the router. keyRoot owns arrows/Return/F no
            // matter what the click-focus lottery left behind.
            if (root.isKey(ev, "play")) {
                if (root.focusPane === "nav")
                    root.navActivate()
                else
                    root.gridActivate()
                ev.accepted = true
            } else if (ev.key === Qt.Key_Escape) {
                root.focusPane = "grid" // back = leave the sidebar
                ev.accepted = true
            } else if (ev.key === Qt.Key_Left) {
                if (root.focusPane === "grid") {
                    const g = gridLoader.item
                    if (g && g.currentIndex % root.gridCols() === 0 &&
                            Store.search === "") {
                        root.focusPane = "nav" // wrap into the sidebar
                    } else {
                        root.gridMove("left")
                    }
                }
                ev.accepted = true
            } else if (ev.key === Qt.Key_Right) {
                if (root.focusPane === "nav") {
                    root.navActivate()
                } else {
                    root.gridMove("right")
                }
                ev.accepted = true
            } else if (ev.key === Qt.Key_Up) {
                if (root.focusPane === "nav")
                    root.navMove("up")
                else
                    root.gridMove("up")
                ev.accepted = true
            } else if (ev.key === Qt.Key_Down) {
                if (root.focusPane === "nav")
                    root.navMove("down")
                else
                    root.gridMove("down")
                ev.accepted = true
            } else if (ev.key === Qt.Key_PageUp) {
                if (root.focusPane === "nav")
                    root.navMove("pageUp")
                else
                    root.gridMove("pageUp")
                ev.accepted = true
            } else if (ev.key === Qt.Key_PageDown) {
                if (root.focusPane === "nav")
                    root.navMove("pageDown")
                else
                    root.gridMove("pageDown")
                ev.accepted = true
            } else if (ev.key === Qt.Key_Home) {
                root.gridMove("home")
                ev.accepted = true
            } else if (ev.key === Qt.Key_End) {
                root.gridMove("end")
                ev.accepted = true
            } else if (root.isKey(ev, "favorite")) {
                root.gridFav()
                ev.accepted = true
            } else if (ev.key === Qt.Key_S || ev.key === Qt.Key_Y) {
                // Y = the Deck's settings button (no keyboard in Gaming
                // Mode)
                root.gotoSettings()
                ev.accepted = true
            } else if (ev.key === Qt.Key_Slash && !root.searchOpen) {
                root.searchOpen = true
                searchField.forceActiveFocus()
                ev.accepted = true
            }
        }
    }

    function overlayBump() {
        overlayVisible = true
        overlayTimer.restart()
    }

    Timer {
        id: overlayTimer
        interval: 4000
        onTriggered:
            if (root.view === "player") root.overlayVisible = false
    }

    // ---------------- layout ----------------
    Row {
        anchors.fill: parent
        spacing: 0

        // ===== sidebar =====
        Rectangle {
            id: sidebar
            width: 320
            height: parent.height
            color: tk.panel

            ColumnLayout {
                anchors.fill: parent
                spacing: 0

                Item {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 72
                    Label {
                        anchors.centerIn: parent
                        text: "🌍 WORLD TV"
                        color: tk.accent
                        font.pixelSize: 26
                        font.bold: true
                    }
                }

                Rectangle {
                    Layout.margins: 12
                    Layout.fillWidth: true
                    Layout.preferredHeight: 46
                    radius: tk.radius
                    color: tk.panel2
                    border.color: searchField.activeFocus ? tk.accent
                              : root.focusPane === "search" ? tk.accent
                              : tk.line
                    border.width: (searchField.activeFocus ||
                                   root.focusPane === "search") ? 2 : 1
                    RowLayout {
                        anchors.fill: parent
                        anchors.margins: 8
                        spacing: 8
                        Label { text: "🔍"; font.pixelSize: 18 }
                        TextInput {
                            id: searchField
                            Layout.fillWidth: true
                            color: tk.text
                            font.pixelSize: 16
                            clip: true
                            verticalAlignment: TextInput.AlignVCenter
                            onTextEdited: Store.search = text
                            Keys.onEscapePressed: (ev) => {
                                if (text.length > 0) {
                                    text = ""
                                    Store.search = ""
                                } else {
                                    root.searchOpen = false
                                    keyRoot.forceActiveFocus()
                                }
                                ev.accepted = true
                            }
                            Keys.onReturnPressed: (ev) => {
                                gridLoader.item.forceActiveFocus()
                                ev.accepted = true
                            }
                        }
                        // mouse: clear without touching the keyboard
                        MouseArea {
                            visible: searchField.text.length > 0
                            width: 24
                            height: 24
                            cursorShape: Qt.PointingHandCursor
                            Label {
                                anchors.centerIn: parent
                                text: "✕"
                                color: tk.dim
                            }
                            onClicked: {
                                searchField.text = ""
                                Store.search = ""
                            }
                        }
                    }
                }

                // gear row: mouse (and only mouse; keyboard uses S)
                ItemDelegate {
                    id: settingsBtn
                    Layout.margins: 12
                    Layout.preferredHeight: 40
                    Layout.fillWidth: true
                    focusPolicy: Qt.NoFocus
                    onClicked: root.gotoSettings()
                    background: Rectangle {
                        radius: 8
                        color: settingsBtn.hovered ? tk.panel2
                                                   : "transparent"
                        border.color: settingsBtn.hovered ? tk.accentDim
                                                          : tk.line
                        border.width: 1
                    }
                    contentItem: RowLayout {
                        spacing: 10
                        Label { text: "⚙"; font.pixelSize: 20 }
                        Label {
                            text: "Settings"
                            color: tk.dim
                            font.pixelSize: 14
                        }
                        Item { Layout.fillWidth: true }
                        Label {
                            text: "S"
                            color: tk.dim
                            font.pixelSize: 12
                        }
                    }
                }

                ListView {
                    id: navList
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    spacing: 2
                    keyNavigationEnabled: true
                    highlightFollowsCurrentItem: true
                    model: navModel
                    currentIndex: 0

                    delegate: ItemDelegate {
                        id: navDel
                        width: navList.width
                        height: 46
                        // Clicks must not move keyboard focus off the
                        // lists (the view owns it); harmless either way
                        // on this Qt (clicks don't steal focus) but
                        // explicit is safer.
                        focusPolicy: Qt.NoFocus
                        focus: false
                        highlighted: ListView.isCurrentItem
                        background: Rectangle {
                            radius: 8
                            color: navDel.ListView.isCurrentItem
                                       ? (root.focusPane === "nav"
                                          ? tk.accentDim : tk.panel2)
                                       : "transparent"
                            border.width: navDel.ListView.isCurrentItem &&
                                          root.focusPane === "nav" ? 2 : 0
                            border.color: tk.accent
                        }
                        contentItem: RowLayout {
                            spacing: 10
                            Label {
                                text: model.flag
                                font.pixelSize: 22
                                Layout.preferredWidth: 34
                            }
                            Label {
                                text: model.label
                                color: tk.text
                                font.pixelSize: 16
                                elide: Text.ElideRight
                                Layout.fillWidth: true
                            }
                            Label {
                                text: model.count > 0 ? model.count : ""
                                color: tk.dim
                                font.pixelSize: 13
                            }
                        }
                        onClicked: {
                            // Mouse click AND keyboard Return both land
                            // here (ItemDelegate activates the view's
                            // current item on Enter). A click IS an
                            // activation: set the highlight AND apply the
                            // filter. applyNav must be QUALIFIED — an
                            // unqualified call cannot resolve from inside
                            // a delegate (ReferenceError: applyNav is not
                            // defined), which silently killed this whole
                            // path before.
                            navList.currentIndex = index
                            navList.applyNav()
                        }
                    }

                    function applyNav() {
                        const it = navModel.get(navList.currentIndex)
                        if (!it)
                            return
                        Store.filterFav = false
                        Store.filterCountry = ""
                        Store.filterCategory = ""
                        if (it.kind === "country")
                            Store.filterCountry = it.cc
                        else if (it.kind === "fav")
                            Store.filterFav = true
                        else if (it.kind === "cat")
                            Store.filterCategory = it.cc
                        gridLoader.item.forceActiveFocus()
                        gridLoader.item.positionViewAtBeginning()
                    }
                    Keys.onReturnPressed: (ev) => {
                        applyNav(); ev.accepted = true
                    }
                    Keys.onSpacePressed: (ev) => {
                        applyNav(); ev.accepted = true
                    }
                    Keys.onEscapePressed: (ev) => {
                        if (root.searchOpen) {
                            root.searchOpen = false
                            searchField.text = ""
                            Store.search = ""
                            keyRoot.forceActiveFocus()
                            ev.accepted = true
                        }
                    }
                }
            }
        }

        // ===== content =====
        Rectangle {
            id: content
            width: parent.width - sidebar.width
            height: parent.height
            color: tk.bg

            ColumnLayout {
                anchors.fill: parent
                spacing: 0

                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 56
                    color: "transparent"
                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 20
                        anchors.rightMargin: 20
                        Label {
                            text: {
                                if (Store.filterFav)
                                    return "★ Favorites"
                                if (Store.filterCountry !== "") {
                                    for (let i = 0; i < navModel.count; i++) {
                                        const it = navModel.get(i)
                                        if (it.kind === "country" &&
                                                it.cc === Store.filterCountry)
                                            return it.flag + " " + it.label
                                    }
                                }
                                if (Store.filterCategory !== "")
                                    return "◼ " + Store.filterCategory
                                if (Store.search !== "")
                                    return "🔍 " + Store.search
                                return "All channels"
                            }
                            color: tk.text
                            font.pixelSize: 20
                            font.bold: true
                        }
                        Label {
                            text: Store.channels.count + " channels"
                            color: tk.dim
                            font.pixelSize: 14
                        }
                        Item { Layout.fillWidth: true }
                        Label {
                            text: "↵ play   F fav   / search   S settings"
                            color: tk.dim
                            font.pixelSize: 13
                        }
                    }
                    Rectangle {
                        width: parent.width
                        height: 1
                        anchors.bottom: parent.bottom
                        color: tk.line
                    }
                }

                Loader {
                    id: gridLoader
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    sourceComponent: gridComp
                }

                Component {
                    id: gridComp
                    GridView {
                        id: grid
                        clip: true
                        cellWidth: tk.cell + 14
                        cellHeight: tk.cellH + 18
                        // Lazy C++ slice model: tiles for the visible
                        // window only (old code appended every filtered
                        // row into a ListModel on every click/keystroke).
                        model: Store.channels
                        keyNavigationEnabled: true
                        highlightFollowsCurrentItem: true
                        currentIndex: 0
                        cacheBuffer: 400
                        // Deck/low-end GPU: delegates scrolled off-screen
                        // are recycled instead of destroyed/re-built, and
                        // logos decode at tile size (not full resolution)
                        // — kills the hitch when the grid pages in tiles.
                        reuseItems: true
                        ScrollBar.vertical: ScrollBar {}

                        function rowsVisible() {
                            return Math.max(1, Math.floor(
                                grid.width / grid.cellWidth))
                        }
                        // LB/RB (PgUp/PgDn) must zap BEFORE the GridView's
                        // built-in page-scroll eats them: the default
                        // priority routes to the item's own navigation
                        // first (the trace caught LB/RB landing on a tile
                        // delegate as page moves, never reaching zap).
                        Keys.priority: Keys.BeforeItem
                        Keys.onReturnPressed: (ev) => {
                            const row = Store.channels.get(currentIndex)
                            if (row && row.id)
                                root.playChannel(row)
                            ev.accepted = true
                        }
                        Keys.onPressed: (ev) => {
                            if (Settings.capturing()) {
                                Settings.captureKey(ev.key)
                                ev.accepted = true
                            } else if (root.isKey(ev, "favorite")) {
                                const row = Store.channels.get(currentIndex)
                                if (row && row.id)
                                    Favs.toggle(row.id)
                                ev.accepted = true
                            } else if (ev.key === Qt.Key_Slash) {
                                root.searchOpen = true
                                searchField.forceActiveFocus()
                                ev.accepted = true
                            } else if (ev.key === Qt.Key_S ||
                                       ev.key === Qt.Key_Y) {
                                // Y = the Deck's settings button (no
                                // keyboard in Gaming Mode)
                                root.gotoSettings()
                                ev.accepted = true
                            }
                        }
                        Keys.onLeftPressed: (ev) => {
                            if (currentIndex % grid.rowsVisible() === 0 &&
                                    Store.search === "") {
                                navList.forceActiveFocus()
                                ev.accepted = true
                            }
                        }
                        Keys.onEscapePressed: (ev) => {
                            if (Store.search !== "" ||
                                    Store.filterCountry !== "" ||
                                    Store.filterCategory !== "" ||
                                    Store.filterFav) {
                                Store.search = ""
                                Store.filterCountry = ""
                                Store.filterCategory = ""
                                Store.filterFav = false
                                searchField.text = ""
                                ev.accepted = true
                            }
                        }

                        delegate: ItemDelegate {
                            id: gridDel
                            width: grid.cellWidth - 14
                            height: grid.cellHeight - 18
                            focus: false
                            highlighted: GridView.isCurrentItem

                            background: Rectangle {
                                id: gridBg
                                radius: tk.radius
                                color: gridDel.hovered ? tk.panel2 : tk.panel
                                // couch affordance: current tile always
                                // marked — brightness follows the ROUTER's
                                // focusPane, not activeFocus (the pad drives
                                // the grid imperatively; focus stays put)
                                border.color: GridView.isCurrentItem
                                                  ? (root.focusPane === "grid"
                                                         ? tk.accent
                                                         : tk.accentDim)
                                                  : tk.line
                                border.width: GridView.isCurrentItem ? 2 : 1
                            }

                            contentItem: ColumnLayout {
                                spacing: 4
                                Rectangle {
                                    Layout.fillWidth: true
                                    Layout.preferredHeight: tk.cellH - 34
                                    radius: 6
                                    color: tk.panel2
                                    clip: true

                                    Image {
                                        anchors.fill: parent
                                        anchors.margins: 10
                                        source: model.logo
                                        fillMode: Image.PreserveAspectFit
                                        asynchronous: true
                                        // decode at tile size, not the
                                        // full logo resolution (some are
                                        // 500px+; decoding full-size for
                                        // a ~100px box hitches the grid)
                                        sourceSize.height: 128
                                        cache: true
                                        visible: model.logo.length > 0 &&
                                                 status !== Image.Error
                                    }
                                    Label {
                                        anchors.centerIn: parent
                                        visible: model.logo.length === 0
                                        text: model.flag
                                        font.pixelSize: 34
                                    }
                                    Rectangle {
                                        visible: model.quality.length > 0
                                        anchors.right: parent.right
                                        anchors.bottom: parent.bottom
                                        anchors.margins: 5
                                        radius: 4
                                        color: "#CC000000"
                                        width: qLabel.implicitWidth + 10
                                        height: qLabel.implicitHeight + 4
                                        Label {
                                            id: qLabel
                                            anchors.centerIn: parent
                                            text: model.quality
                                            color: "#9FE8FF"
                                            font.pixelSize: 10
                                        }
                                    }
                                    Rectangle {
                                        visible: model.nUrls > 1
                                        anchors.left: parent.left
                                        anchors.bottom: parent.bottom
                                        anchors.margins: 5
                                        radius: 4
                                        color: "#CC000000"
                                        width: mLabel.implicitWidth + 10
                                        height: mLabel.implicitHeight + 4
                                        Label {
                                            id: mLabel
                                            anchors.centerIn: parent
                                            text: model.nUrls + " feeds"
                                            color: tk.dim
                                            font.pixelSize: 10
                                        }
                                    }
                                    Label {
                                        visible: model.fav
                                        anchors.left: parent.left
                                        anchors.top: parent.top
                                        anchors.margins: 5
                                        text: "★"
                                        color: tk.fav
                                        font.pixelSize: 16
                                    }
                                }
                                Label {
                                    Layout.fillWidth: true
                                    text: model.name
                                    color: tk.text
                                    font.pixelSize: 12
                                    elide: Text.ElideRight
                                    horizontalAlignment: Text.AlignHCenter
                                }
                            }
                            // Left = play, right = favorite toggle (a mouse
                            // path for the F key). Hover lights the tile.
                            onClicked: {
                                grid.currentIndex = index
                                root.playChannel(Store.channels.get(index))
                            }
                            TapHandler {
                                acceptedButtons: Qt.RightButton
                                onTapped: Favs.toggle(model.id)
                            }
                            // star button hint on hover (top-right)
                            Label {
                                visible: gridDel.hovered && !model.fav
                                anchors.right: parent.right
                                anchors.top: parent.top
                                anchors.margins: 5
                                text: "☆"
                                color: tk.dim
                                font.pixelSize: 16
                            }
                        }
                        // mpvqt emits ready() only from its GL renderer; in
                        // offscreen/CI runs there is none, so arm the core
                        // and resume pending autoplay from here. Also arms
                        // the deferred catalog parse (first tile frame is
                        // already queued; the ~150ms parse runs next turn).
                        Component.onCompleted: {
                            root.mpvArmed = true
                            Store.loadAsync()
                            if (root.pendingChannel) {
                                const row = root.pendingChannel
                                root.pendingChannel = null
                                root.playChannel(row)
                            }
                        }
                    }
                }

                // (the reactive filtered slice lives in C++: Store.channels,
                // a lazy QAbstractListModel — no JS re-sync on click/search)
            }
        }
    }

    // ================= PLAYER OVERLAY =================
    Rectangle {
        id: playerLayer
        anchors.fill: parent
        visible: root.view === "player"
        color: "#000000"

        // mouse equivalents for the player hotkeys (10-foot UI stays fully
        // keyboard/gamepad drivable; the mouse is additive, never required)
        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
            hoverEnabled: true
            cursorShape: Qt.BlankCursor
            onClicked: (mouse) => {
                if (mouse.button === Qt.LeftButton) {
                    // click video: play/pause + keep the bar up a moment
                    mpv.setProp("pause", !mpv.getProperty("pause"))
                    root.overlayBump()
                } else if (mouse.button === Qt.RightButton) {
                    root.stopPlayback() // right-click = ESC back
                }
            }
            onDoubleClicked: (mouse) => {
                if (mouse.button === Qt.LeftButton)
                    root.nextMirror() // double-click = N next feed
            }
            onWheel: (wheel) => {
                // wheel = channel zap, matching PgUp/PgDn semantics
                const step = wheel.angleDelta.y > 0 ? -1 : 1
                root.zapChannel(step)
            }
        }

        MpvItem {
            id: mpv
            anchors.fill: parent
            visible: root.view === "player"
            onReady: {
                root.mpvReady = true
                setProperty("keep-open", "no")
                setProperty("osc", "no")
                setProperty("fullscreen", "no")
                setProperty("hwdec", "auto-safe")
                setProperty("cache", "yes")
                setProperty("cache-secs", 30)
                // live HLS reconnect: without these a dropped stream sits
                // silent forever (Deck users leave the app on a channel)
                setProperty("stream-lavf-o", "reconnect=7,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_on_http_error=4xx,5xx")
                setProperty("demuxer-max-bytes", "150MiB")
                setProperty("volume", 100)
                if (root.pendingChannel) {
                    const row = root.pendingChannel
                    root.pendingChannel = null
                    root.playChannel(row)
                }
            }
            onPropChanged: (prop, value) => {
                if (prop === "pause")
                    root.paused = value
            }
            onPlaybackLive: root.playState = "playing"
            onFileEnded: (reason) => {
                if (reason === "error")
                    root.nextMirror()
                else if (reason === "eof" && root.currentChannel)
                    root.startStream() // live stream ended: reconnect
            }
        }

        Rectangle {
            id: statusBanner
            visible: root.playState !== "playing" &&
                     root.view === "player"
            anchors.centerIn: parent
            width: Math.min(560, parent.width - 80)
            height: statusCol.implicitHeight + 48
            radius: tk.radius
            color: "#E612181E"
            border.color: root.playState === "error" ? "#E05555" : tk.accent
            border.width: 1

            ColumnLayout {
                id: statusCol
                anchors.centerIn: parent
                spacing: 10
                width: parent.width - 48

                Label {
                    property string chLine:
                        root.currentChannel
                            ? (root.currentChannel.flag || "") + "  " +
                              root.currentChannel.name
                            : ""
                    text: chLine
                    color: tk.text
                    font.pixelSize: 22
                    font.bold: true
                    Layout.fillWidth: true
                }
                Label {
                    text: root.playState === "error"
                              ? "✕ " + root.playError
                              : "◌ connecting…  (feed " +
                                (root.streamIndex + 1) + ")"
                    color: root.playState === "error" ? "#FF8888" : tk.dim
                    font.pixelSize: 15
                    Layout.fillWidth: true
                }
                Label {
                    visible: root.playState === "error"
                    text: "N next feed   ·   R retry   ·   ESC / right-click back   ·   dbl-click next feed"
                    color: tk.dim
                    font.pixelSize: 13
                }
                BusyIndicator {
                    visible: root.playState === "connecting"
                    running: visible
                    Layout.alignment: Qt.AlignHCenter
                }
            }
        }

        Rectangle {
            id: infoBar
            visible: root.overlayVisible && root.view === "player"
            anchors.top: parent.top
            anchors.left: parent.left
            anchors.right: parent.right
            height: 64
            gradient: Gradient {
                GradientStop { position: 0; color: "#CC000000" }
                GradientStop { position: 1; color: "#00000000" }
            }
            RowLayout {
                anchors.fill: parent
                anchors.margins: 14
                Label {
                    text: root.currentChannel
                              ? (root.currentChannel.flag || "") + "  " +
                                root.currentChannel.name
                              : ""
                    color: "#FFFFFF"
                    font.pixelSize: 20
                    font.bold: true
                }
                Label {
                    text: root.currentChannel &&
                          root.currentChannel.countryName
                              ? "· " + root.currentChannel.countryName
                              : ""
                    color: "#B0C4D4"
                    font.pixelSize: 15
                }
                Item { Layout.fillWidth: true }
                Label {
                    text: root.currentChannel && root.currentChannel.nUrls > 1
                              ? "N next feed (" + (root.streamIndex + 1) + "/" +
                                root.currentChannel.nUrls + ")"
                              : ""
                    color: "#B0C4D4"
                    font.pixelSize: 13
                }
                // touch/laptop exit: no keyboard needed. Own MouseArea so
                // the tap never reaches the video (tap = play/pause).
                Rectangle {
                    width: 56
                    height: 44
                    radius: 8
                    color: exitMa.containsMouse ? "#33FFFFFF" : "#22000000"
                    border.color: "#66FFFFFF"
                    Label {
                        anchors.centerIn: parent
                        // U+00D7: present in every Android font (U+2715
                        // rendered as a tofu box on the emulator)
                        text: "×"
                        color: "#FFFFFF"
                        font.pixelSize: 24
                    }
                    MouseArea {
                        id: exitMa
                        anchors.fill: parent
                        hoverEnabled: true
                        onClicked: (mouse) => {
                            mouse.accepted = true
                            root.stopPlayback()
                        }
                    }
                }
            }
        }
    }

    // ================= SETTINGS OVERLAY =================
    // Fully mouse-driveable key-rebind panel (every row is a click target,
    // Esc/S close). Keyboard only ENTERS capture mode from here.
    Loader {
        id: settingsLoader
        objectName: "settingsLoader"
        anchors.fill: parent
        active: root.settingsOpen
        sourceComponent: settingsComp
    }

    Component {
        id: settingsComp
        Rectangle {
            objectName: "settingsOverlay"
            color: "#E6000000"
            focus: true
            Keys.onPressed: (ev) => {
                if (Settings.capturing()) {
                    Settings.captureKey(ev.key)
                    ev.accepted = true
                    return
                }
                if (ev.key === Qt.Key_Escape || ev.key === Qt.Key_S) {
                    root.closeSettings()
                    ev.accepted = true
                }
            }

            Rectangle {
                anchors.centerIn: parent
                width: Math.min(720, parent.width - 80)
                height: Math.min(560, parent.height - 80)
                radius: tk.radius
                color: "#121820"
                border.color: tk.line
                border.width: 1

                ColumnLayout {
                    id: settingsCol
                    anchors.fill: parent
                    anchors.margins: 24
                    spacing: 12

                    Item {
                        Layout.fillWidth: true
                        height: 40
                        Label {
                            anchors.left: parent.left
                            anchors.verticalCenter: parent.verticalCenter
                            text: "⚙ Settings"
                            color: tk.text
                            font.pixelSize: 22
                            font.bold: true
                        }
                        // mouse close button
                        ItemDelegate {
                            anchors.right: parent.right
                            anchors.verticalCenter: parent.verticalCenter
                            width: 44
                            height: 36
                            focusPolicy: Qt.NoFocus
                            onClicked: root.closeSettings()
                            background: Rectangle {
                                radius: 8
                                color: parent.hovered ? tk.panel2
                                                      : "transparent"
                                border.color: tk.line
                            }
                            contentItem: Label {
                                anchors.centerIn: parent
                                text: "✕"
                                color: tk.dim
                                font.pixelSize: 18
                            }
                        }
                    }

                    Label {
                        text: "Keys — click a row to rebind it. Bindings apply instantly and persist."
                        color: tk.dim
                        font.pixelSize: 13
                    }

                    // capture banner: LOUD state so "press a key" is
                    // impossible to miss
                    Rectangle {
                        id: captureBanner
                        // capturing() is a Q_INVOKABLE with no NOTIFY — a
                        // plain binding would evaluate once and stick. A
                        // 150ms tick re-evaluates both the banner state and
                        // the action label while the overlay is open.
                        property int tick: 0
                        Timer {
                            running: settingsOpen
                            interval: 150
                            repeat: true
                            onTriggered: captureBanner.tick++
                        }
                        readonly property bool on:
                            tick >= 0 && Settings.capturing()
                        readonly property string actionLabel:
                            tick >= 0 ? actionTitle(Settings.capturingAction())
                                      : ""
                        visible: height > 0
                        Layout.fillWidth: true
                        height: on ? 40 : 0
                        Behavior on height { NumberAnimation { duration: 120 } }
                        radius: 8
                        color: "#1A3A4A"
                        border.color: tk.accent
                        border.width: 2
                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: 14
                            anchors.rightMargin: 14
                            spacing: 10
                            Label {
                                text: "⌨"
                                color: tk.accent
                                font.pixelSize: 18
                            }
                            Label {
                                Layout.fillWidth: true
                                text: "Press the new key for [" +
                                      captureBanner.actionLabel +
                                      "]  ·  Esc cancels"
                                color: tk.text
                                font.pixelSize: 14
                                font.bold: true
                            }
                            ItemDelegate {
                                width: 64
                                height: 28
                                focusPolicy: Qt.NoFocus
                                onClicked: Settings.cancelCapture()
                                background: Rectangle {
                                    radius: 6
                                    color: parent.hovered ? tk.panel2
                                                          : "transparent"
                                    border.color: tk.line
                                }
                                contentItem: Label {
                                    anchors.centerIn: parent
                                    text: "Cancel"
                                    color: tk.dim
                                    font.pixelSize: 12
                                }
                            }
                        }
                    }

                    // key-binding rows
                    ListView {
                        id: keyList
                        objectName: "keyRowList"
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        clip: true
                        spacing: 4
                        keyNavigationEnabled: false
                        interactive: true
                        ScrollBar.vertical: ScrollBar {}
                        model: Settings.actionNames()
                        delegate: Rectangle {
                            id: keyRow
                            width: keyList.width
                            height: 44
                            radius: 8
                            readonly property bool active:
                                Settings.capturing() &&
                                Settings.capturingAction === modelData
                            color: rowMa.containsMouse || keyRow.active
                                       ? tk.panel2 : tk.panel
                            border.color: keyRow.active ? tk.accent : tk.line
                            border.width: keyRow.active ? 2 : 1

                            RowLayout {
                                anchors.fill: parent
                                anchors.leftMargin: 14
                                anchors.rightMargin: 14
                                spacing: 10
                                Label {
                                    text: actionTitle(modelData)
                                    color: tk.text
                                    font.pixelSize: 15
                                    font.bold: keyRow.active
                                    Layout.fillWidth: true
                                }
                                Label {
                                    id: keyLbl
                                    text: keyRow.active
                                              ? "…"
                                              : Settings.keyLabel(modelData)
                                    color: keyRow.active ? tk.accent
                                                         : "#9FE8FF"
                                    font.pixelSize: keyRow.active ? 22 : 14
                                    font.bold: true
                                }
                                Label {
                                    visible: keyRow.active
                                    text: "press a key…"
                                    color: tk.accent
                                    font.pixelSize: 13
                                    font.bold: true
                                }
                                Label {
                                    visible: !keyRow.active
                                    text: "click to rebind"
                                    color: tk.dim
                                    font.pixelSize: 11
                                }
                            }
                            MouseArea {
                                id: rowMa
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    if (Settings.capturing())
                                        Settings.cancelCapture()
                                    Settings.beginCapture(modelData)
                                    // capture lives on keyRoot: focus moves
                                    // there, the row STAYS the visible
                                    // "listening" row via keyRow.active
                                    keyRoot.forceActiveFocus()
                                }
                            }
                            // keyLabel() is an invokable (no auto-rebind):
                            // refresh imperatively when bindings change
                            Connections {
                                target: Settings
                                function onKeysChanged() {
                                    keyLbl.text = Settings.keyLabel(modelData)
                                }
                            }
                        }
                    }

                    // gamepad legend + reset row (mouse: click Reset)
                    Rectangle {
                        Layout.fillWidth: true
                        height: gpLegend.implicitHeight + 20
                        radius: 8
                        color: tk.panel
                        border.color: tk.line
                        ColumnLayout {
                            id: gpLegend
                            anchors.fill: parent
                            anchors.margins: 10
                            spacing: 2
                            Label {
                                text: "Gamepad: " +
                                      (Settings.gamepadConnected
                                           ? Settings.gamepadName
                                           : "not connected")
                                color: Settings.gamepadConnected
                                           ? tk.text : tk.dim
                                font.pixelSize: 13
                            }
                            Label {
                                text: "A play · B back · X fav · Y search · Start pause · Select mute · LB/RB channel · L-stick retry (follows key bindings)"
                                color: tk.dim
                                font.pixelSize: 12
                                wrapMode: Text.WordWrap
                                Layout.fillWidth: true
                            }
                        }
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 10
                        Button {
                            text: "Reset keys"
                            onClicked: Settings.resetKeys()
                        }
                        Item { Layout.fillWidth: true }
                        Button {
                            text: "Done"
                            onClicked: root.closeSettings()
                        }
                    }
                }
            }
        }
    }

    function actionTitle(action) {
        switch (action) {
        case "play": return "Play / activate"
        case "back": return "Back / close"
        case "favorite": return "Toggle favorite"
        case "search": return "Search"
        case "pause": return "Pause (player)"
        case "mute": return "Mute (player)"
        case "reload": return "Retry stream (player)"
        case "nextFeed": return "Next feed (player)"
        case "prevChannel": return "Previous channel (player)"
        case "nextChannel": return "Next channel (player)"
        default: return action
        }
    }

    // ================= NAV MODEL =================
    ListModel {
        id: navModel
        Component.onCompleted: build()
        function build() {
            if (!Store.loaded)
                return // deferred parse still running; onStoreLoadedChanged re-calls
            clear()
            append({ kind: "all", flag: "🌍", label: "All channels",
                     count: Store.channelCount, cc: "" })
            append({ kind: "fav", flag: "★", label: "Favorites",
                     count: Favs.count, cc: "" })
            const cs = Store.countries
            for (let i = 0; i < cs.length; i++)
                append({ kind: "country", flag: cs[i].flag,
                         label: cs[i].name, count: cs[i].n, cc: cs[i].cc })
            const cats = Store.categories
            for (let j = 0; j < cats.length; j++)
                append({ kind: "cat", flag: "◼", label: cats[j].id,
                         count: cats[j].n, cc: cats[j].id })
        }
    }
    Connections {
        target: Store
        function onLoadedChanged() { navModel.build() }
    }
    Connections {
        target: Favs
        function onChanged() {
            if (navModel.count > 1)
                navModel.setProperty(1, "count", Favs.count)
        }
    }

    property bool paused: false
}
