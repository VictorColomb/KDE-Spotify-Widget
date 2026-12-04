// Lets the compact/full representations reference `root` by id — without it
// every such access is an unqualified-lookup warning.
pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.plasma.plasmoid
import org.kde.kirigami as Kirigami
import org.kde.plasma.core as PlasmaCore
import org.kde.private.spotifywidget.wallet

PlasmoidItem {
    id: root

    // ── Config ──────────────────────────────────────────────────────────────
    // Only the Client ID lives in the plasmoid config — it identifies the app
    // but grants nothing. The secret and refresh token come from KWallet.
    readonly property string clientId: Plasmoid.configuration.clientId

    // ── Credentials from KWallet ────────────────────────────────────────────
    property string refreshToken: ""
    property string walletError:  ""
    readonly property bool credentialsReady: refreshToken !== ""

    // ── OAuth state ─────────────────────────────────────────────────────────
    property string accessToken:    ""
    property int    tokenExpiresAt: 0   // epoch seconds
    property string apiError: ""

    // ── Currently-playing state ─────────────────────────────────────────────
    property string trackName:   "Not playing"
    property string artistName:  ""
    property string albumArtUrl: ""
    property int    progressMs:  0
    property int    durationMs:  1
    property bool   isPlaying:   false
    property bool   hasTrack:    false

    // ── Add-to-playlist state ───────────────────────────────────────────────
    // Accepts a bare ID, a spotify:playlist: URI or an open.spotify.com URL.
    // Empty means no playlist button; the Liked Songs button is always there.
    readonly property string playlistId:
        Plasmoid.configuration.playlistId.split("?")[0].split(/[\/:]/).pop().trim()
    property string trackId:      ""
    property string trackUri:     ""
    property bool   inLiked:      false
    property bool   inPlaylist:   false
    // Spotify has no "is track in playlist" call, so a playlist's track IDs are
    // loaded once and kept in sync locally. ponytail: external edits to the
    // playlist show up only on reload; Liked Songs uses the live contains call.
    property var    playlistTrackIds: ({})

    // ── Lyrics (LRCLIB; Spotify has no public lyrics API) ───────────────────
    property bool   showLyrics: false        // lyrics in the popup, over the cover
    property bool   showPanelLyrics: false   // current + next line beside the panel widget
    readonly property string currentLine: lyricLines[lyricIndex] ? lyricLines[lyricIndex].text : ""
    readonly property string nextLine:    lyricLines[lyricIndex + 1] ? lyricLines[lyricIndex + 1].text : ""
    property string lyrics:     ""
    property string lyricsKey:  ""   // track the current `lyrics` belongs to

    // Synced lines [{t: ms, text}] when LRCLIB has them, else `lyrics` holds
    // plain text or a status message. Fetched when the lyrics view is open and
    // the track changes.
    property var lyricLines: []
    // Manual sync fix for the current track: + shows lyrics later, − earlier.
    property int lyricsOffsetMs: 0
    readonly property int lyricIndex: {
        var i = -1, now = progressMs - lyricsOffsetMs
        for (var k = 0; k < lyricLines.length && lyricLines[k].t <= now; k++) i = k
        return i
    }

    function parseSynced(lrc) {
        var out = []
        lrc.split("\n").forEach(function(l) {
            var m = /^\[(\d+):(\d+(?:\.\d+)?)\]\s*(.*)$/.exec(l)
            if (m) out.push({ t: (m[1] * 60 + parseFloat(m[2])) * 1000, text: m[3] })
        })
        return out
    }

    function fetchLyrics() {
        var key = trackName + "|" + artistName
        if (!(showLyrics || showPanelLyrics) || !hasTrack || key === lyricsKey) return
        lyricsKey  = key
        // a sync error belongs to one track's LRC file, so offsets are per track
        lyricsOffsetMs = JSON.parse(Plasmoid.configuration.lyricsOffsets || "{}")[key] || 0
        lyricLines = []
        lyrics     = "Loading…"
        var xhr = new XMLHttpRequest()
        xhr.open("GET", "https://lrclib.net/api/get?track_name=" + encodeURIComponent(trackName) +
                        "&artist_name=" + encodeURIComponent(artistName.split(", ")[0]) +
                        "&duration=" + Math.round(durationMs / 1000))
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE || key !== root.lyricsKey) return
            var text = "", synced = ""
            if (xhr.status === 200) {
                try {
                    var d = JSON.parse(xhr.responseText)
                    text   = d.plainLyrics || ""
                    synced = d.syncedLyrics || ""
                } catch (e) { /* bad body */ }
            }
            root.lyricLines = root.parseSynced(synced)
            root.lyrics = text !== "" ? text : (xhr.status === 200 ? "No lyrics (instrumental?)." : "No lyrics found.")
        }
        xhr.send()
    }
    onLyricsOffsetMsChanged: {
        if (lyricsKey === "") return
        var m = JSON.parse(Plasmoid.configuration.lyricsOffsets || "{}")
        if (lyricsOffsetMs === 0) delete m[lyricsKey]; else m[lyricsKey] = lyricsOffsetMs
        Plasmoid.configuration.lyricsOffsets = JSON.stringify(m)
    }
    onShowLyricsChanged: fetchLyrics()
    onShowPanelLyricsChanged: fetchLyrics()

    // Follow-up polling after a playback command (see sendPlaybackCommand)
    property int    refreshBurst:       0
    property string preCommandState:    ""
    property int    preCommandProgress: 0

    // Collapse out of the panel only when everything is working and Spotify
    // simply has nothing loaded. If the widget is unconfigured, KWallet
    // failed, or the Spotify API is erroring, stay visible
    readonly property bool idle: clientId !== "" && credentialsReady && walletError === "" && apiError === "" && !hasTrack

    Plasmoid.status: idle ? PlasmaCore.Types.HiddenStatus
                          : PlasmaCore.Types.ActiveStatus

    // ── Helpers ─────────────────────────────────────────────────────────────
    function nowSeconds() {
        return Math.floor(Date.now() / 1000)
    }

    function tokenIsValid() {
        return accessToken !== "" && nowSeconds() < tokenExpiresAt - 30
    }

    // Identity of what is on screen, used to tell whether a playback command
    // has actually taken effect yet.
    function playbackState() {
        return trackName + "|" + isPlaying
    }

    function formatTime(ms) {
        var s = Math.floor(ms / 1000)
        return Math.floor(s / 60) + ":" + ("0" + (s % 60)).slice(-2)
    }

    function describeApiError(xhr, action) {
        var detail = ""
        try {
            var data = JSON.parse(xhr.responseText)
            detail = data.error_description || (data.error && data.error.message) || ""
        } catch (e) {
            // Empty or non-JSON body — fall through to the status-only message.
        }
        return action + " failed (HTTP " + xhr.status + ")" + (detail ? ": " + detail : ".")
    }

    // ── KWallet ─────────────────────────────────────────────────────────────
    // Read and written through the bundled C++ plugin — no shell, so the
    // refresh token can be stored back without ever reaching a command line.
    // There is no config-file fallback: if the wallet is locked or missing,
    // the widget stays dark.
    readonly property string walletFolder: "Spotify Widget"

    function loadCredentials() {
        walletError  = ""
        refreshToken = ""
        Wallet.read(walletFolder, "refreshToken", function(value, error) {
            if (error !== "") {
                // The plugin's message says exactly what went wrong; this only
                // adds the one thing it cannot know — whether setup ever ran.
                root.walletError = error + " If you have not authorized the widget yet, right-click → Configure → Authorize with Spotify."
                console.error("Spotify Widget:", root.walletError)
                return
            }
            root.refreshToken = value
        })
    }

    // Spotify hands back a new refresh token on most PKCE renewals. Adopt it
    // for this session immediately, then persist it — a rotation we accept but
    // fail to store leaves the widget authorized only until the next restart.
    function persistRefreshToken(token) {
        refreshToken = token
        Wallet.write(walletFolder, "refreshToken", token, function(error) {
            if (error !== "") {
                root.walletError = error + " Re-authorize from Configure if the widget stops updating."
                console.error("Spotify Widget:", root.walletError)
            } else {
                root.walletError = ""
            }
        })
    }

    // QML's XMLHttpRequest has no working timeout, and a request caught by a
    // wifi drop can hang forever, leaving the widget frozen on the last track.
    // Abort anything unfinished after 15s; the abort lands in the handler as
    // status 0 and the next poll retries.
    Component {
        id: abortTimer
        Timer {
            property var xhr
            interval: 15000
            running: true
            onTriggered: {
                if (xhr.readyState !== XMLHttpRequest.DONE) xhr.abort()
                destroy()
            }
        }
    }
    function sendWithTimeout(xhr, body) {
        abortTimer.createObject(root, { xhr: xhr })
        xhr.send(body)
    }

    // ── Token management ────────────────────────────────────────────────────
    function refreshAccessToken(callback) {
        if (!clientId || !credentialsReady) {
            console.warn("Spotify Widget: credentials not configured")
            return
        }
        var xhr = new XMLHttpRequest()
        xhr.open("POST", "https://accounts.spotify.com/api/token")
        xhr.setRequestHeader("Content-Type", "application/x-www-form-urlencoded")
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            if (xhr.status === 200) {
                root.apiError  = ""
                var data = JSON.parse(xhr.responseText)
                accessToken    = data.access_token
                tokenExpiresAt = nowSeconds() + data.expires_in
                if (data.refresh_token && data.refresh_token !== refreshToken) {
                    persistRefreshToken(data.refresh_token)
                }
                if (callback) callback()
            } else {
                root.apiError = root.describeApiError(xhr, "Token refresh")
                console.error("Spotify Widget:", root.apiError)
            }
        }
        sendWithTimeout(xhr,
            "grant_type=refresh_token" +
            "&refresh_token=" + encodeURIComponent(refreshToken) +
            "&client_id=" + encodeURIComponent(clientId)
        )
    }

    // Ensures a valid token then invokes callback()
    function withToken(callback) {
        if (tokenIsValid()) {
            callback()
        } else {
            refreshAccessToken(callback)
        }
    }

    // ── Spotify API ──────────────────────────────────────────────────────────
    function fetchCurrentlyPlaying() {
        withToken(function() {
            var xhr = new XMLHttpRequest()
            xhr.open("GET", "https://api.spotify.com/v1/me/player/currently-playing")
            xhr.setRequestHeader("Authorization", "Bearer " + accessToken)
            xhr.onreadystatechange = function() {
                if (xhr.readyState !== XMLHttpRequest.DONE) return
                if (xhr.status === 200) {
                    root.apiError = ""
                    var data = JSON.parse(xhr.responseText)
                    if (data && data.item) {
                        trackName  = data.item.name
                        artistName = data.item.artists.map(function(a) { return a.name }).join(", ")
                        progressMs = data.progress_ms || 0
                        durationMs = data.item.duration_ms || 1
                        isPlaying  = data.is_playing
                        hasTrack   = true
                        trackUri   = data.item.uri || ""
                        trackId    = data.item.is_local ? "" : (data.item.id || "")
                        var imgs = data.item.album && data.item.album.images
                        if (imgs && imgs.length > 0) {
                            // Prefer medium image (~300px) when available
                            albumArtUrl = imgs[imgs.length > 1 ? 1 : 0].url
                        }
                        root.fetchLyrics()
                    }
                } else if (xhr.status === 204) {
                    // Nothing currently playing
                    root.apiError = ""
                    trackName   = "Not playing"
                    artistName  = ""
                    isPlaying   = false
                    hasTrack    = false
                    trackId     = ""
                    albumArtUrl = ""
                } else if (xhr.status === 401) {
                    // Token expired mid-poll — clear so next cycle forces refresh
                    accessToken = ""
                } else {
                    root.apiError = root.describeApiError(xhr, "Spotify request")
                    console.error("Spotify Widget:", root.apiError)
                }
            }
            root.sendWithTimeout(xhr)
        })
    }

    // Minimal authenticated call; path may be relative to /v1/ or a full URL
    // (Spotify's pagination `next`). callback(status, parsedBodyOrNull).
    function spotifyApi(method, path, body, callback) {
        withToken(function() {
            var url  = path.indexOf("https://") === 0 ? path : "https://api.spotify.com/v1/" + path
            var what = method + " " + path.split("?")[0].replace("https://api.spotify.com/v1/", "")
            function done(status, text) {
                var data = null
                try { data = JSON.parse(text) } catch (e) { /* empty body */ }
                if (status < 200 || status >= 300) {
                    root.apiError = root.describeApiError({ status: status, responseText: text }, what)
                    console.error("Spotify Widget:", root.apiError)
                }
                callback(status, data)
            }
            // QML's XMLHttpRequest drops a DELETE body; the plugin sends it properly.
            if (method === "DELETE" && body !== null) {
                Http.deleteJson(url, accessToken, JSON.stringify(body), done)
                return
            }
            var xhr = new XMLHttpRequest()
            xhr.open(method, url)
            xhr.setRequestHeader("Authorization", "Bearer " + accessToken)
            xhr.onreadystatechange = function() {
                if (xhr.readyState !== XMLHttpRequest.DONE) return
                done(xhr.status, xhr.responseText)
            }
            if (body !== null) {
                xhr.setRequestHeader("Content-Type", "application/json")
                xhr.send(JSON.stringify(body))
            } else {
                xhr.send()
            }
        })
    }

    function loadPlaylistTrackIds(path, ids, forPlaylist) {
        if (forPlaylist === "") return
        spotifyApi("GET", path || "playlists/" + forPlaylist + "/items?limit=100",
                   null, function(status, data) {
            if (forPlaylist !== root.playlistId) return   // setting changed meanwhile
            if (status !== 200 || !data) return
            ids = ids || {}
            // The /items response may call the entry `item` or the older `track`.
            data.items.forEach(function(i) {
                var t = i.item || i.track
                if (t && t.id) ids[t.id] = true
            })
            if (data.next) {
                root.loadPlaylistTrackIds(data.next, ids, forPlaylist)
            } else {
                root.playlistTrackIds = ids
                root.refreshInPlaylist()
            }
        })
    }

    function refreshInPlaylist() {
        var id = trackId
        inPlaylist = id !== "" && playlistTrackIds[id] === true
        if (id === "") { inLiked = false; return }
        spotifyApi("GET", "me/library/contains?uris=" + encodeURIComponent(trackUri), null, function(status, data) {
            if (status === 200 && id === root.trackId) root.inLiked = data[0] === true
        })
    }

    // liked: true targets Liked Songs, false the configured playlist.
    function toggleTarget(liked) {
        var add = !(liked ? inLiked : inPlaylist), id = trackId, uri = trackUri, pl = playlistId
        var method = add ? (liked ? "PUT" : "POST") : "DELETE"
        var path   = liked ? "me/library?uris=" + encodeURIComponent(uri) : "playlists/" + pl + "/items"
        var body   = liked ? null : (add ? { uris: [uri] } : { items: [{ uri: uri }] })
        spotifyApi(method, path, body, function(status) {
            if (status < 200 || status >= 300) return
            if (!liked) {
                var ids = root.playlistTrackIds
                if (add) ids[id] = true; else delete ids[id]
                root.playlistTrackIds = ids
            }
            if (id !== root.trackId) return
            if (liked) root.inLiked = add; else root.inPlaylist = add
        })
    }

    onTrackIdChanged: refreshInPlaylist()
    onPlaylistIdChanged: {
        playlistTrackIds = ({})
        if (credentialsReady) {
            loadPlaylistTrackIds("", null, playlistId)
            refreshInPlaylist()
        }
    }

    function sendPlaybackCommand(method, endpoint, body) {
        withToken(function() {
            var xhr = new XMLHttpRequest()
            xhr.open(method, "https://api.spotify.com/v1/me/player/" + endpoint)
            xhr.setRequestHeader("Authorization", "Bearer " + accessToken)
            xhr.onreadystatechange = function() {
                if (xhr.readyState !== XMLHttpRequest.DONE) return
                if (xhr.status < 200 || xhr.status >= 300) {
                    root.apiError = root.describeApiError(xhr, "Playback command")
                    console.error("Spotify Widget:", root.apiError)
                    return
                }
                root.apiError = ""
                // Spotify's player state lags the command, so a single re-poll
                // often still returns the previous track. Re-check a few times
                // and stop as soon as the state actually moves.
                root.preCommandState    = root.playbackState()
                root.preCommandProgress = root.progressMs
                root.refreshBurst       = 6
            }
            if (body !== null) {
                xhr.setRequestHeader("Content-Type", "application/json")
                xhr.send(JSON.stringify(body))
            } else {
                xhr.send()
            }
        })
    }

    // ── Timers ───────────────────────────────────────────────────────────────

    // Poll currently-playing. The progress bar ticks locally, so polling only
    // needs to catch changes made elsewhere (phone, other device) — rare enough
    // that hammering the API every 2s buys nothing.
    Timer {
        id: pollTimer
        interval: !root.isPlaying   ? 30000   // paused/idle: nothing to track
                : root.expanded     ? 5000    // popup open: someone is watching
                                    : 15000   // playing, collapsed
        running:  root.credentialsReady
        repeat:   true
        triggeredOnStart: true
        onTriggered: root.fetchCurrentlyPlaying()
    }

    // Smooth progress tick between polls
    Timer {
        interval: 1000
        running:  root.isPlaying
        repeat:   true
        onTriggered: {
            if (root.progressMs + 1000 <= root.durationMs) {
                root.progressMs += 1000
            } else {
                // Track just ended — the next one started, so poll now instead
                // of waiting out the interval.
                root.fetchCurrentlyPlaying()
            }
        }
    }

    // After a playback command, re-poll every 350ms until the reported state
    // differs from what it was when the command landed, or the burst runs out
    // (~2s). Bounded, so a failed command cannot leave this spinning.
    Timer {
        id: refreshDelay
        interval: 350
        repeat:   true
        running:  root.refreshBurst > 0
        onTriggered: {
            // Track name is not a unique identity: repeat-one, a duplicate in a
            // playlist, or an album reprise all skip to a same-titled track and
            // look unchanged. Progress resetting is the only signal there. The
            // 2s slack absorbs drift between the local tick and the server.
            var jumped = root.progressMs < root.preCommandProgress - 2000

            if (root.playbackState() !== root.preCommandState || jumped) {
                root.refreshBurst = 0   // state moved; the regular poll takes over
                return
            }
            root.refreshBurst--
            root.fetchCurrentlyPlaying()
        }
    }

    // ── Compact representation (panel) ───────────────────────────────────────
    // Album art with a progress underline, then bold track over dimmed artist.
    compactRepresentation: MouseArea {
        id: compactRoot

        readonly property int gap: Kirigami.Units.smallSpacing

        // Full panel thickness — the panel already insets its contents.
        readonly property int artSize: Math.max(16, height)

        // Widest the text column may get before eliding.
        readonly property int maxTextWidth: 190

        // Driven by the labels' *natural* widths, which do not depend on the
        // width they are given — so this cannot feed back into itself the way
        // a fillWidth-inside-implicitWidth layout does.
        readonly property int textWidth: Math.min(maxTextWidth,
                                                  Math.ceil(Math.max(trackLabel.implicitWidth,
                                                                     artistLabel.implicitWidth)))
        // Fixed width (not text-driven) so the panel slot doesn't jitter per line.
        readonly property int lyricsWidth: root.showPanelLyrics && root.lyricLines.length > 0 ? 240 : 0
        readonly property int fullWidth: (lyricsWidth > 0 ? lyricsWidth + gap : 0) + artSize + gap + textWidth + gap

        // Zero-width when idle: Plasmoid.status alone only hides system-tray
        // items, so a panel applet has to collapse itself.
        Layout.minimumWidth:   root.idle ? 0 : fullWidth
        Layout.preferredWidth: root.idle ? 0 : fullWidth
        Layout.maximumWidth:   root.idle ? 0 : fullWidth
        visible: !root.idle
        clip:    true   // children are fixed-size, not width-bound, so they'd
                         // paint over neighbors while the panel animates the
                         // slot width during the idle/active transition

        hoverEnabled: true
        onClicked: root.expanded = !root.expanded

        // -- Current / next lyric line, left of the cover --
        Column {
            id: lyricsCol
            anchors.left:           parent.left
            anchors.verticalCenter: parent.verticalCenter
            width:   compactRoot.lyricsWidth
            visible: compactRoot.lyricsWidth > 0

            QQC2.Label {
                id: currentLineLabel
                width:     parent.width
                text:      root.currentLine
                font.bold: true
                font.pointSize: Kirigami.Theme.defaultFont.pointSize * 0.85
                horizontalAlignment: Text.AlignRight
                wrapMode:  Text.WordWrap
                elide:     Text.ElideRight
                maximumLineCount: 2
            }
            QQC2.Label {
                width:     parent.width
                text:      root.nextLine
                visible:   currentLineLabel.lineCount < 2   // no room once the current line wraps
                opacity:   0.6
                font.pointSize: Kirigami.Theme.defaultFont.pointSize * 0.75
                horizontalAlignment: Text.AlignRight
                elide:     Text.ElideRight
                maximumLineCount: 1
            }
        }

        // -- Album art + progress underline --
        Item {
            id: artHolder
            anchors.left:           lyricsCol.right
            anchors.leftMargin:     compactRoot.lyricsWidth > 0 ? compactRoot.gap : 0
            anchors.verticalCenter: parent.verticalCenter
            width:  compactRoot.artSize
            height: compactRoot.artSize

            Image {
                anchors.fill: parent
                source:       root.albumArtUrl
                fillMode:     Image.PreserveAspectCrop
                visible:      root.albumArtUrl !== ""
                asynchronous: true
            }

            Kirigami.Icon {
                anchors.fill: parent
                source:  "media-optical-audio"
                opacity: 0.5
                visible: root.albumArtUrl === ""
            }
        }

        // -- Track over artist --
        Column {
            anchors.left:           artHolder.right
            anchors.leftMargin:     compactRoot.gap
            anchors.verticalCenter: parent.verticalCenter
            width:   compactRoot.textWidth
            spacing: 0

            QQC2.Label {
                id: trackLabel
                width:     parent.width
                text:      (root.walletError !== "" || root.apiError !== "") ? "Error" : root.trackName
                font.bold: true
                font.pointSize: Kirigami.Theme.defaultFont.pointSize * 0.85
                elide:     Text.ElideRight
                maximumLineCount: 1
                visible:   !(root.walletError === "" && !root.credentialsReady)
            }

            QQC2.Label {
                id: artistLabel
                width:     parent.width
                text:      root.artistName
                opacity:   0.7
                font.pointSize: Kirigami.Theme.defaultFont.pointSize * 0.75
                elide:     Text.ElideRight
                maximumLineCount: 1
                visible:   text !== ""
            }
        }
    }

    // ── Full / desktop representation ────────────────────────────────────────
    fullRepresentation: ColumnLayout {
        id: fullView

        // Cover size doubles as the width for the progress bar and timestamps.
        readonly property int artSize: 280
        readonly property int margin: Kirigami.Units.largeSpacing
        readonly property int popupWidth: artSize + 2 * margin

        // Plasma sizes the popup from these, not from `width` — without them it
        // falls back to a ~25 grid-unit default, far wider than the content.
        Layout.minimumWidth:    popupWidth
        Layout.preferredWidth:  popupWidth
        Layout.maximumWidth:    popupWidth
        Layout.preferredHeight: implicitHeight

        spacing: Kirigami.Units.smallSpacing

        // -- KWallet failure: hard stop, there is no fallback --
        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type:    Kirigami.MessageType.Error
            visible: root.walletError !== ""
            text:    root.walletError
        }

        // -- Spotify API failure --
        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type:    Kirigami.MessageType.Error
            visible: root.apiError !== ""
            text:    root.apiError
        }

        // -- Unconfigured notice --
        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type:    Kirigami.MessageType.Warning
            visible: root.walletError === "" && !root.credentialsReady
            text:    "Right-click → Configure to add your Client ID and authorize with Spotify."
        }

        // -- Album art --
        Item {
            Layout.alignment:       Qt.AlignHCenter
            Layout.topMargin:       fullView.margin
            Layout.preferredWidth:  fullView.artSize
            Layout.preferredHeight: fullView.artSize

            Image {
                id: albumArt
                anchors.fill: parent
                source:       root.albumArtUrl
                fillMode:     Image.PreserveAspectFit
                visible:      root.albumArtUrl !== ""
            }

            // Placeholder when no album art
            Rectangle {
                anchors.fill: parent
                color:        Kirigami.Theme.alternateBackgroundColor
                radius:       8
                visible:      root.albumArtUrl === ""

                Kirigami.Icon {
                    source: "media-optical-audio"
                    anchors.centerIn: parent
                    width:  80
                    height: 80
                    opacity: 0.4
                }
            }

            // Click the cover to flip it to the lyrics and back.
            Rectangle {
                anchors.fill: parent
                color:        Kirigami.Theme.backgroundColor
                visible:      root.showLyrics

                // Synced: current line stays centred and bold, others dimmed
                ListView {
                    anchors.fill:    parent
                    anchors.margins: Kirigami.Units.smallSpacing
                    anchors.bottomMargin: Kirigami.Units.smallSpacing + offsetBar.height
                    visible:         root.lyricLines.length > 0
                    model:           root.lyricLines
                    clip:            true
                    interactive:     false
                    currentIndex:    root.lyricIndex
                    highlightRangeMode:         ListView.StrictlyEnforceRange
                    preferredHighlightBegin:    height * 0.4
                    preferredHighlightEnd:      height * 0.6
                    highlightMoveDuration:      300

                    delegate: QQC2.Label {
                        id: line
                        required property int index
                        required property var modelData
                        width:               ListView.view.width
                        text:                modelData.text
                        wrapMode:            Text.WordWrap
                        horizontalAlignment: Text.AlignHCenter
                        font.bold:           index === root.lyricIndex
                        opacity:             index === root.lyricIndex ? 1 : 0.5
                    }
                }

                QQC2.ScrollView {
                    anchors.fill:    parent
                    anchors.margins: Kirigami.Units.smallSpacing
                    visible:         root.lyricLines.length === 0
                    contentWidth:    availableWidth

                    QQC2.Label {
                        width:               parent.width
                        text:                root.lyrics
                        wrapMode:            Text.WordWrap
                        horizontalAlignment: Text.AlignHCenter
                    }
                }
            }

            MouseArea {
                anchors.fill: parent
                cursorShape:  Qt.PointingHandCursor
                onClicked:    root.showLyrics = !root.showLyrics
            }

            // Sync offset; declared after the MouseArea so it receives clicks.
            RowLayout {
                id: offsetBar
                anchors.bottom:           parent.bottom
                anchors.horizontalCenter: parent.horizontalCenter
                visible: root.showLyrics && root.lyricLines.length > 0

                QQC2.ToolButton {
                    text: "−"
                    onClicked: root.lyricsOffsetMs -= 500
                    QQC2.ToolTip.visible: hovered
                    QQC2.ToolTip.text:    "Lyrics earlier"
                }
                QQC2.ToolButton {
                    flat: true
                    text: (root.lyricsOffsetMs > 0 ? "+" : root.lyricsOffsetMs < 0 ? "−" : "") +
                          (Math.abs(root.lyricsOffsetMs) / 1000).toFixed(1) + " s"
                    onClicked: root.lyricsOffsetMs = 0
                    QQC2.ToolTip.visible: hovered
                    QQC2.ToolTip.text:    "Reset"
                }
                QQC2.ToolButton {
                    text: "+"
                    onClicked: root.lyricsOffsetMs += 500
                    QQC2.ToolTip.visible: hovered
                    QQC2.ToolTip.text:    "Lyrics later"
                }
            }
        }

        // -- Track name --
        QQC2.Label {
            text:                root.trackName
            font.bold:           true
            wrapMode:            Text.WordWrap
            Layout.fillWidth:    true
            horizontalAlignment: Text.AlignHCenter
            elide:               Text.ElideRight
            maximumLineCount:    2
        }

        // -- Artist name --
        QQC2.Label {
            text:                root.artistName
            opacity:             0.7
            Layout.fillWidth:    true
            horizontalAlignment: Text.AlignHCenter
            elide:               Text.ElideRight
        }

        // -- Progress bar + timestamps, matched to the cover width --
        QQC2.ProgressBar {
            from:                  0
            to:                    root.durationMs
            value:                 root.progressMs
            Layout.alignment:      Qt.AlignHCenter
            Layout.preferredWidth: fullView.artSize
        }

        RowLayout {
            // A nested layout defaults to fillWidth: true, which would stretch
            // this to the popup width and ignore the alignment below.
            Layout.fillWidth:      false
            Layout.alignment:      Qt.AlignHCenter
            Layout.preferredWidth: fullView.artSize

            QQC2.Label {
                text:      root.formatTime(root.progressMs)
                font.pointSize: Kirigami.Theme.defaultFont.pointSize * 0.75
            }
            Item { Layout.fillWidth: true }
            QQC2.Label {
                text:      root.formatTime(root.durationMs)
                font.pointSize: Kirigami.Theme.defaultFont.pointSize * 0.75
            }
        }

        // -- Playback controls --
        RowLayout {
            Layout.alignment: Qt.AlignHCenter
            spacing:          Kirigami.Units.largeSpacing

            // Lyrics beside the panel widget
            QQC2.ToolButton {
                icon.name: "view-media-lyrics"
                checkable: true
                checked:   root.showPanelLyrics
                onClicked: root.showPanelLyrics = !root.showPanelLyrics
            }

            QQC2.ToolButton {
                icon.name: "media-skip-backward"
                onClicked: root.sendPlaybackCommand("POST", "previous", null)
            }

            QQC2.ToolButton {
                icon.name: root.isPlaying ? "media-playback-pause"
                                          : "media-playback-start"
                onClicked: {
                    if (root.isPlaying) {
                        root.sendPlaybackCommand("PUT", "pause", null)
                    } else {
                        root.sendPlaybackCommand("PUT", "play", null)
                    }
                }
            }

            QQC2.ToolButton {
                icon.name: "media-skip-forward"
                onClicked: root.sendPlaybackCommand("POST", "next", null)
            }

            // Liked Songs
            QQC2.ToolButton {
                icon.name: root.inLiked ? "starred-symbolic" : "non-starred-symbolic"
                enabled:   root.trackId !== ""
                onClicked: root.toggleTarget(true)
            }

            // Configured playlist; only present when one is set
            QQC2.ToolButton {
                visible:   root.playlistId !== ""
                icon.name: root.inPlaylist ? "bookmarks-bookmarked-symbolic" : "bookmarks-symbolic"
                enabled:   root.trackId !== ""
                onClicked: root.toggleTarget(false)
            }
        }

        Item { Layout.preferredHeight: fullView.margin }
    }

    // The wallet read lands asynchronously; start once the token is in hand.
    onCredentialsReadyChanged: {
        if (credentialsReady) {
            accessToken = ""
            withToken(function() { root.fetchCurrentlyPlaying() })
            root.loadPlaylistTrackIds("", null, root.playlistId)
        }
    }

    Component.onCompleted: root.loadCredentials()

    // Re-read the wallet when the Client ID changes (i.e. after setup)
    Connections {
        target: Plasmoid.configuration
        function onClientIdChanged() {
            root.loadCredentials()
        }
    }

    // Wallet is a shell-wide singleton, so this also fires for a token the
    // Configure dialog's "Authorize with Spotify" just wrote — picking it up
    // immediately, no plasmashell restart needed. persistRefreshToken()'s own
    // writes loop back here too; re-reading the value we just wrote is
    // redundant but harmless.
    Connections {
        target: Wallet
        function onWroteEntry(folder, key) {
            if (folder === root.walletFolder && key === "refreshToken") {
                root.loadCredentials()
            }
        }
    }
}
