import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Search IMDb's own (unofficial, keyless) suggestion endpoint for movies/TV
// shows and show the top 5 results with poster, title/year, and a
// ready-made Radarr/Sonarr-style folder name. Left click (or Enter, once
// selected) opens a title on IMDb; right click (or Space) copies its
// folder name. ↓/↑ move the selection, reaching past the last result to
// an "open full search on IMDb.com" button; the ? icon toggles an
// in-panel reminder of these shortcuts.
Panel {
  id: root
  moduleName: "andersdosen.imdbsearch"
  ipcTarget: "andersdosen.imdbsearch"

  readonly property string icon: "" // nf-fa-film

  property string query: ""
  property bool searching: false
  property string errorKey: ""
  // Keyboard-selected row, -1 = none (plain typing). Down/Up move it;
  // Enter/Space act on it and are otherwise left alone so they keep
  // working as literal input.
  property int selectedIndex: -1

  // Click-to-reveal shortcuts hint, toggled by the help button.
  property bool showHelp: false

  Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  component PlainText: Text {
    textFormat: Text.PlainText
  }

  // ListModel updated in place so Repeater reuses existing ResultRow
  // delegates across searches instead of destroying and reloading posters
  // for unchanged imdbIDs while refining a query.
  ListModel {
    id: resultsModel
  }

  function updateResults(mapped) {
    while (resultsModel.count > mapped.length) {
      resultsModel.remove(resultsModel.count - 1)
    }
    for (var i = 0; i < mapped.length; i++) {
      if (i < resultsModel.count) {
        resultsModel.set(i, mapped[i])
      } else {
        resultsModel.append(mapped[i])
      }
    }
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight
  // ---------- folder-name formatting ----------

  // "/" reads as a path separator, not punctuation, so it becomes "-"
  // instead of vanishing outright (e.g. "Face/Off" -> "Face-Off" rather
  // than "FaceOff") before the rest of the illegal-character set (still
  // Windows-illegal, which also covers the shared-drive/NAS case) is
  // stripped, whitespace collapsed, and trailing dots/spaces trimmed.
  function sanitizeTitle(title) {
    return String(title || "")
      .replace(/\//g, "-")
      .replace(/[\\:*?"<>|]/g, "")
      .replace(/\s+/g, " ")
      .replace(/^[\s.]+|[\s.]+$/g, "")
  }

  // IMDb's suggest endpoint already gives a plain start year ("y"); this
  // just defensively pulls 4 digits out of whatever ends up in Year in case
  // that field is ever missing or formatted oddly.
  function startYear(year) {
    var m = String(year || "").match(/\d{4}/)
    return m ? m[0] : ""
  }

  // Normalize search input: trim whitespace, and if the user pasted an IMDb
  // title URL (including mobile or localized /de/title/... URLs), extract
  // its tt-ID so the suggest endpoint resolves it directly.
  function normalizeQuery(raw) {
    var q = String(raw || "").replace(/^\s+|\s+$/g, "")
    var urlMatch = q.match(/(?:https?:\/\/)?(?:(?:www|m)\.)?imdb\.com\/(?:[a-z]{2}(?:-[a-z]{2})?\/)?title\/(tt\d+)/i)
    if (urlMatch) return urlMatch[1].toLowerCase()
    return q
  }

  function clampText(value, maxLen) {
    var s = String(value || "")
    return s.length > maxLen ? s.slice(0, maxLen) : s
  }

  function mediaTypeKey(qid, q) {
    var keyMap = {
      "movie": "typeMovie",
      "feature": "typeMovie",
      "tvseries": "typeTvSeries",
      "tv series": "typeTvSeries",
      "tvminiseries": "typeTvMiniSeries",
      "tv mini-series": "typeTvMiniSeries",
      "tvmovie": "typeTvMovie",
      "tv movie": "typeTvMovie",
      "tvspecial": "typeTvSpecial",
      "tv special": "typeTvSpecial",
      "tvepisode": "typeTvEpisode",
      "tv episode": "typeTvEpisode",
      "short": "typeShort",
      "tvshort": "typeShort",
      "video": "typeVideo",
      "videogame": "typeVideoGame",
      "video game": "typeVideoGame"
    }
    var normQid = String(qid || "").toLowerCase()
    if (keyMap[normQid]) return keyMap[normQid]
    var normQ = String(q || "").toLowerCase()
    if (keyMap[normQ]) return keyMap[normQ]
    return ""
  }

  function folderName(item) {
    if (!item) return ""
    var parts = []
    var title = root.sanitizeTitle(item.title)
    if (title) parts.push(title)
    var year = root.startYear(item.year)
    if (year) parts.push("(" + year + ")")
    parts.push("[imdbid-" + item.imdbID + "]")
    return parts.join(" ")
  }

  function imdbUrl(item) {
    return "https://www.imdb.com/title/" + item.imdbID + "/"
  }

  function openResult(item) {
    if (!item) return
    Util.execArgv(["omarchy-launch-browser", root.imdbUrl(item)])
  }

  function imdbSearchUrl() {
    return "https://www.imdb.com/find/?q=" + encodeURIComponent(root.normalizeQuery(root.query))
  }

  function openMoreResults() {
    Util.execArgv(["omarchy-launch-browser", root.imdbSearchUrl()])
  }

  // Row-scoped "copied" feedback: the just-copied row swaps its folder-name
  // line for an accent-colored confirmation for 2s, then reverts. Tracked
  // by imdbID rather than index since results can change while the timer
  // is running.
  property string copiedImdbId: ""

  function copyFolderName(item) {
    if (!item) return
    Util.execArgv(["wl-copy", "--trim-newline", "--", root.folderName(item)])
    root.copiedImdbId = item.imdbID
    copiedTimer.restart()
  }

  Timer {
    id: copiedTimer
    interval: 2000
    onTriggered: root.copiedImdbId = ""
  }

  // The suggest response is unauthenticated third-party content; before it's
  // ever handed to Image as a source, require it actually points at an IMDb
  // poster CDN host over https (not e.g. file:// or an arbitrary http(s)
  // host a compromised/MITM'd response could substitute) AND already
  // carries the plain "._V1_" size marker. That marker is what thumbUrl()
  // rewrites into a bounded thumbnail suffix below, so requiring it here
  // means a URL that passes this check can always be capped to a small
  // decoded/downloaded size — there's no case where a "trusted host" URL
  // without the marker falls through and hands Image an unbounded,
  // multi-megabyte full-res original.
  function isTrustedPosterUrl(url) {
    return /^https:\/\/([a-z0-9-]+\.)*(media-amazon\.com|media-imdb\.com)\/.*\._V1_\./i.test(String(url || ""))
  }

  // Rewrites the "._V1_" size marker into a fixed small-size suffix.
  // Only ever called after isTrustedPosterUrl() has confirmed the marker
  // is present, so this always succeeds in bounding the image.
  function thumbUrl(url) {
    return String(url || "").replace(/\._V1_\./i, "._V1_UX140_.")
  }

  // ---------- poster fetching ----------

  // A same-host, same-marker thumbnail URL is still someone else's
  // response: sourceSize alone bounds decoded pixels, not the bytes an
  // Image.source fetch will read off the wire, and QML's own network
  // fetch has no byte cap, content-type check, or redirect revalidation
  // of its own. Posters are instead pulled through fetch-poster, a
  // helper that enforces all of that, into a small local cache; only the
  // resulting local file ever reaches Image.source.
  function resolvedLocalPath(rel) {
    var raw = Qt.resolvedUrl(rel).toString().replace(/^file:\/\//, "")
    try { return decodeURIComponent(raw) } catch (e) { return raw }
  }

  readonly property string cacheHome: Quickshell.env("XDG_CACHE_HOME") || (Quickshell.env("HOME") + "/.cache")
  readonly property string posterCacheDir: root.cacheHome + "/omarchy-imdbsearch/posters"
  readonly property string fetchPosterHelper: root.resolvedLocalPath("fetch-poster")
  readonly property string fetchSuggestHelper: root.resolvedLocalPath("fetch-suggest")

  // root.results is a plain array, so every completed search rebuilds
  // every ResultRow delegate from scratch (Repeater can't diff a plain
  // array the way it can a ListModel) — without this, the same imdbID
  // appearing across searches (typing "bat" -> "batm") would respawn a
  // fetch-poster process each time, even though the previous fetch already
  // proved the file is cached on disk. Keyed by imdbID, persists across
  // rebuilds since it lives on root rather than a row.
  property var posterCacheKnownGood: ({})

  function posterCachePath(imdbID) {
    return root.posterCacheDir + "/" + String(imdbID || "") + ".jpg"
  }

  // ---------- keyboard selection ----------

  // delta +1/-1. From "none" (plain typing), Down lands on the first
  // result and Up lands on the "Open search results" button (index ===
  // results.length) — the actual first/last stops in the list, in either
  // direction. Down past the button, or Up past the first result, wraps
  // back to "none".
  function moveSelection(delta) {
    if (root.searching || resultsModel.count === 0) return
    var buttonIndex = resultsModel.count
    if (root.selectedIndex < 0) {
      root.selectedIndex = delta > 0 ? 0 : buttonIndex
      return
    }
    var next = root.selectedIndex + delta
    if (next < 0 || next > buttonIndex) { root.selectedIndex = -1; return }
    root.selectedIndex = next
  }

  readonly property bool moreResultsSelected: !root.searching && resultsModel.count > 0 && root.selectedIndex === resultsModel.count

  function selectedResult() {
    return !root.searching && root.selectedIndex >= 0 && root.selectedIndex < resultsModel.count
      ? resultsModel.get(root.selectedIndex) : null
  }

  // ---------- searching ----------

  // Only one curl runs at a time. `pendingQuery` is always the latest
  // debounced query; `activeQuery` is whichever one the running (or just
  // finished) curl was launched for. If they've diverged by the time a
  // response arrives, that response is for a query the user has since
  // moved on from — it's discarded and the current query is fetched
  // immediately after, rather than briefly showing stale results for an
  // older, shorter query typed while the network was slow.
  property string pendingQuery: ""
  property string activeQuery: ""

  function scheduleSearch() {
    debounceTimer.restart()
  }

  function runSearch() {
    var q = root.normalizeQuery(root.query)
    root.pendingQuery = q
    if (q.length < 2) {
      searchProc.running = false
      root.searching = false
      resultsModel.clear()
      root.errorKey = ""
      root.selectedIndex = -1
      return
    }
    if (!searchProc.running) root.startSearch()
  }

  function startSearch() {
    root.activeQuery = root.pendingQuery
    root.searching = true
    root.errorKey = ""
    root.selectedIndex = -1
    // The path segment ahead of the filename is IMDb's own sharding scheme
    // (normally the query's first character) but the CDN serves identical
    // content regardless of what's there, so a constant "_" works for any
    // query including ones starting with digits or punctuation.
    var url = "https://sg.media-imdb.com/suggests/_/" + encodeURIComponent(root.activeQuery.toLowerCase()) + ".json"
    // fetch-suggest enforces a hard byte cap on the actual downloaded bytes
    // (not just a declared Content-Length), plus a response-status and
    // content-type check, before any of the body reaches this process —
    // the regex/JSONP-unwrap/JSON.parse below only ever runs over a small,
    // validated body. See fetch-poster for the same pattern applied to
    // poster downloads.
    searchProc.streamDone = false
    searchProc.procExited = false
    searchProc.command = [root.fetchSuggestHelper, url]
    searchProc.running = true
  }

  function maybeStartPendingSearch() {
    if (!searchProc.streamDone || !searchProc.procExited) return
    if (!root.opened) return
    if (root.pendingQuery.length >= 2 && root.activeQuery !== root.pendingQuery) {
      Qt.callLater(function() {
        if (root.opened && !searchProc.running && root.pendingQuery.length >= 2 && root.activeQuery !== root.pendingQuery) {
          root.startSearch()
        }
      })
    }
  }

  Timer {
    id: debounceTimer
    interval: 250
    onTriggered: root.runSearch()
  }

  Process {
    id: searchProc
    property bool streamDone: false
    property bool procExited: false
    onExited: {
      searchProc.procExited = true
      root.maybeStartPendingSearch()
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        searchProc.streamDone = true
        if (!root.opened) return
        var forCurrentQuery = root.activeQuery === root.pendingQuery
        if (forCurrentQuery) {
          root.searching = false
          root.selectedIndex = -1
          var raw = String(text || "").trim()
          try {
            // Response is JSONP: imdb$<query>({...}) — strip everything
            // outside the outermost parens rather than trying to reproduce
            // IMDb's callback-naming rules.
            var jsonText = raw.replace(/^[^(]*\(/, "").replace(/\)\s*;?\s*$/, "")
            var data = JSON.parse(jsonText)
            var entries = (data && data.d) || []
            var mapped = []
            for (var i = 0; i < entries.length && mapped.length < 5; i++) {
              var e = entries[i]
              // Only real titles ("tt...") — the same endpoint also returns
              // people ("nm..."), companies, and franchises ("in...") mixed
              // into the same list.
              if (!e || !/^tt\d+$/.test(String(e.id || ""))) continue
              var mtKey = root.mediaTypeKey(e.qid, e.q)
              mapped.push({
                title: root.clampText(e.l, 256),
                year: e.y ? root.clampText(e.y, 16) : "",
                imdbID: String(e.id),
                posterUrl: e.i && e.i[0] && root.isTrustedPosterUrl(e.i[0]) ? root.thumbUrl(e.i[0]) : "N/A",
                mediaTypeKey: mtKey,
                mediaTypeFallback: mtKey ? "" : root.clampText(e.q, 64)
              })
            }
            root.updateResults(mapped)
            root.errorKey = mapped.length === 0 ? "noResults" : ""
          } catch (e) {
            resultsModel.clear()
            root.errorKey = "searchFailed"
          }
        } else if (root.pendingQuery.length >= 2) {
          root.maybeStartPendingSearch()
        }
        // else: the field dropped below 2 chars while this was in flight —
        // runSearch() already cleared results/errorText for that case.
      }
    }
  }

  onOpenedChanged: {
    if (opened) {
      // Reset on the way in, not the way out: clearing the results while
      // closing made the panel's content collapse out from under it while
      // it was still fading out (~140ms), a visible jump. Resetting here
      // instead means the fade-out plays over whatever was last shown, and
      // the panel is already blank by the time it's visible again.
      root.query = ""
      root.pendingQuery = ""
      root.activeQuery = ""
      resultsModel.clear()
      root.errorKey = ""
      root.copiedImdbId = ""
      root.selectedIndex = -1
      root.showHelp = false
      if (searchField) searchField.text = ""
      Qt.callLater(function() { searchField.forceActiveFocus() })
    } else {
      debounceTimer.stop()
      copiedTimer.stop()
      searchProc.running = false
      root.searching = false
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.icon
    tooltipText: strings.t("barTooltip")
    onPressed: function(b) { root.toggle() }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: searchField
    contentWidth: panel.fittedContentWidth(Style.space(380))
    // Cap is a safety ceiling (still bounded by the screen height below
    // it), not a tight fit — 560 was clipping the bottom padding off the
    // "Open search results" link with 5 results showing.
    contentHeight: panel.fittedContentHeight(column.implicitHeight, Style.space(680))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Column {
        id: column
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(10)

        Item {
          width: parent.width
          height: Math.max(headerRow.implicitHeight, helpButton.implicitHeight)

          Row {
            id: headerRow
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(8)

            PlainText {
              text: root.icon
              color: root.barForeground
              font.family: Style.font.family
              font.pixelSize: Style.font.title
              anchors.verticalCenter: parent.verticalCenter
            }

            PlainText {
              text: strings.t("barTooltip")
              color: root.barForeground
              font.family: Style.font.family
              font.pixelSize: Style.font.title
              font.bold: true
              anchors.verticalCenter: parent.verticalCenter
            }
          }

          PanelActionButton {
            id: helpButton
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            iconText: "\uf059" // nf-fa-question-circle
            tooltipText: root.showHelp ? strings.t("hideShortcutsTooltip") : strings.t("shortcutsTooltip")
            foreground: root.barForeground
            onClicked: root.showHelp = !root.showHelp
          }
        }

        PanelSeparator {
          foreground: root.barForeground
        }

        TextField {
          id: searchField
          width: parent.width
          foreground: root.barForeground
          placeholderText: strings.t("searchPlaceholder")
          text: root.query
          // Hide the blinking caret while frozen (a result selected) —
          // otherwise the field still looks editable even though typing
          // is blocked.
          cursorVisible: activeFocus && root.selectedIndex < 0
          onTextChanged: {
            root.query = text
            root.selectedIndex = -1
            root.scheduleSearch()
          }
          TapHandler {
            acceptedButtons: Qt.LeftButton
            onPressedChanged: if (pressed) root.selectedIndex = -1
          }
          Keys.onPressed: function(event) {
            if (event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) {
              event.accepted = false
              return
            }
            if (event.key === Qt.Key_Escape) {
              root.close()
              event.accepted = true
              return
            }
            if (event.key === Qt.Key_Down) {
              root.moveSelection(1)
              event.accepted = true
              return
            }
            if (event.key === Qt.Key_Up) {
              root.moveSelection(-1)
              event.accepted = true
              return
            }
            if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
              if (root.moreResultsSelected) {
                root.openMoreResults()
                event.accepted = true
                return
              }
              if (root.selectedResult()) {
                root.openResult(root.selectedResult())
                event.accepted = true
                return
              }
            }
            if (event.key === Qt.Key_Space) {
              if (root.moreResultsSelected) {
                root.openMoreResults()
                event.accepted = true
                return
              }
              if (root.selectedResult()) {
                root.copyFolderName(root.selectedResult())
                event.accepted = true
                return
              }
            }
            // While a result is selected, the field is frozen: every other
            // key (typing, backspace, paste, ...) is swallowed instead of
            // editing the query out from under the selection. Up enough
            // times (or Escape) to get back to plain typing.
            if (root.selectedIndex >= 0) {
              event.accepted = true
            }
          }
        }

        PlainText {
          visible: root.query.length > 0 && root.normalizeQuery(root.query).length < 2
          width: parent.width
          text: strings.t("minChars")
          color: Qt.darker(root.barForeground, 1.55)
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }

        PlainText {
          visible: root.searching && resultsModel.count === 0
          width: parent.width
          text: strings.t("searching")
          color: Qt.darker(root.barForeground, 1.55)
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }

        PlainText {
          visible: !root.searching && root.errorKey !== ""
          width: parent.width
          text: root.errorKey !== "" ? strings.t(root.errorKey) : ""
          color: Commons.Color.urgent
          wrapMode: Text.WordWrap
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }

        PlainText {
          visible: root.showHelp
          width: parent.width
          text: strings.t("hint")
          color: Qt.darker(root.barForeground, 1.55)
          wrapMode: Text.WordWrap
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }

        Column {
          width: parent.width
          spacing: Style.space(6)
          visible: resultsModel.count > 0

          Repeater {
            model: resultsModel
            ResultRow {
              width: parent.width
            }
          }
        }

        Button {
          visible: resultsModel.count > 0
          width: parent.width
          text: strings.t("moreResults")
          foreground: root.barForeground
          fontFamily: Style.font.family
          fontSize: Style.font.caption
          horizontalPadding: Style.spacing.controlPaddingX
          verticalPadding: Style.spacing.controlPaddingY
          bordered: true
          selected: root.moreResultsSelected
          onClicked: root.openMoreResults()
        }
      }
    }
  }

  component ResultRow: Item {
    id: row
    required property string title
    required property string year
    required property string imdbID
    required property string posterUrl
    required property string mediaTypeKey
    required property string mediaTypeFallback
    required property int index

    readonly property bool selected: row.index === root.selectedIndex
    readonly property string yearLabel: root.startYear(row.year)
    readonly property string mediaType: row.mediaTypeKey !== "" ? strings.t(row.mediaTypeKey) : row.mediaTypeFallback
    readonly property string metaLabel: {
      if (row.yearLabel && row.mediaType) return row.yearLabel + " · " + row.mediaType
      return row.yearLabel || row.mediaType
    }
    readonly property var itemData: ({ title: row.title, year: row.year, imdbID: row.imdbID })

    implicitHeight: Math.max(poster.height, textCol.implicitHeight) + Style.space(10)

    // Populated once fetch-poster has downloaded and validated the poster
    // into the local cache; empty (no image shown) until then or if the
    // fetch fails.
    property string localPosterPath: ""
    property bool retriedCacheMiss: false
    property string __fetchedKey: ""

    function startPosterFetch(force) {
      var key = row.imdbID + "|" + row.posterUrl
      if (!force && key === row.__fetchedKey) return
      row.__fetchedKey = key
      row.localPosterPath = ""
      posterFetchProc.running = false
      if (!row.imdbID || !row.posterUrl || row.posterUrl === "N/A") return
      var outPath = root.posterCachePath(row.imdbID)
      // Already proven cached by an earlier fetch this session — skip
      // spawning fetch-poster (a bash+curl process) entirely.
      if (root.posterCacheKnownGood[row.imdbID]) {
        row.localPosterPath = "file://" + outPath
        return
      }
      posterFetchProc.command = [root.fetchPosterHelper, row.posterUrl, outPath]
      posterFetchProc.__outPath = outPath
      posterFetchProc.__imdbID = row.imdbID
      posterFetchProc.running = true
    }

    onImdbIDChanged: {
      row.retriedCacheMiss = false
      row.startPosterFetch(false)
    }
    onPosterUrlChanged: row.startPosterFetch(false)

    Process {
      id: posterFetchProc
      property string __outPath: ""
      property string __imdbID: ""
      onExited: function(exitCode) {
        if (exitCode === 0 && posterFetchProc.__imdbID === row.imdbID) {
          row.localPosterPath = "file://" + posterFetchProc.__outPath
          root.posterCacheKnownGood[posterFetchProc.__imdbID] = true
        }
      }
    }

    Rectangle {
      anchors.fill: parent
      radius: Style.cornerRadius
      color: row.selected ? Util.alpha(Commons.Color.accent, 0.18)
        : mouseArea.containsMouse ? Util.alpha(root.barForeground, 0.08) : "transparent"
    }

    Item {
      id: poster
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(6)
      width: Style.space(46)
      height: Style.space(68)

      Rectangle {
        anchors.fill: parent
        radius: Style.cornerRadius
        color: Util.alpha(root.barForeground, 0.12)
        visible: posterImg.status !== Image.Ready
      }

      PlainText {
        anchors.centerIn: parent
        text: root.icon
        color: Qt.darker(root.barForeground, 1.55)
        font.family: Style.font.family
        font.pixelSize: Style.font.heading
        visible: posterImg.status !== Image.Ready
      }

      Image {
        id: posterImg
        anchors.fill: parent
        source: row.localPosterPath
        asynchronous: true
        fillMode: Image.PreserveAspectCrop
        // Decode is capped independently of the (already byte-capped)
        // source file, at 2x the display box for HiDPI without ever
        // decoding at the original's full resolution.
        sourceSize.width: poster.width * 2
        sourceSize.height: poster.height * 2
        visible: status === Image.Ready
        onStatusChanged: {
          if (status === Image.Error && !row.retriedCacheMiss && row.imdbID && root.posterCacheKnownGood[row.imdbID]) {
            row.retriedCacheMiss = true
            delete root.posterCacheKnownGood[row.imdbID]
            row.startPosterFetch(true)
          }
        }
      }
    }

    Column {
      id: textCol
      anchors.left: poster.right
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(8)
      spacing: Style.space(2)

      PlainText {
        width: parent.width
        text: row.title
        color: root.barForeground
        font.family: Style.font.family
        font.pixelSize: Style.font.body
        font.bold: true
        wrapMode: Text.WordWrap
        elide: Text.ElideRight
        maximumLineCount: 2
      }

      PlainText {
        visible: row.metaLabel !== ""
        width: parent.width
        text: row.metaLabel
        color: Qt.darker(root.barForeground, 1.35)
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
      }

      PlainText {
        readonly property bool justCopied: row.imdbID !== "" && row.imdbID === root.copiedImdbId
        width: parent.width
        text: justCopied ? strings.t("copied") : root.folderName(row.itemData)
        color: justCopied ? Commons.Color.accent : Qt.darker(root.barForeground, 1.55)
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
        font.bold: justCopied
        wrapMode: Text.WordWrap
      }
    }

    MouseArea {
      id: mouseArea
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      cursorShape: Qt.PointingHandCursor
      onClicked: function(mouse) {
        if (!row.imdbID) return
        root.selectedIndex = row.index
        if (mouse.button === Qt.RightButton) root.copyFolderName(row.itemData)
        else root.openResult(row.itemData)
      }
    }
  }
}
