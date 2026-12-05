import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "MenuModel.js" as MenuModel
import "MenuInteraction.js" as MenuInteraction

Item {
  id: root

  // Injected by omarchy-shell when this plugin is summoned.
  property string omarchyPath: Quickshell.env("OMARCHY_PATH")
  property var shell: null
  property var manifest: null

  // Plugin lifecycle hooks. The host calls open(payloadJson) after
  // `omarchy-shell shell summon omarchy.menu ...` and close() when hidden.
  property string pendingInitialMenu: "root"

  function open(payloadJson) {
    var payload = ({})
    try { payload = JSON.parse(payloadJson || "{}") } catch (e) { payload = ({}) }

    if (payload.fontFamily) root.fontFamily = payload.fontFamily
    // A shell that started mid-update may never have read the shipped menu
    // whole; reading it again here keeps the menu from opening empty.
    if (root.defaultMenuItems.length === 0) defaultMenuFile.reload()

    if (payload.mode === "keybindings") {
      root.openKeybindings()
    } else if (payload.mode === "select" || payload.mode === "input") {
      root.openDmenu(payload)
    } else {
      root.openRoute(payload.initialMenu || payload.menu || "root")
    }
  }

  function close() {
    root.cancel()
  }

  function refresh() {
    defaultMenuFile.reload()
    userMenuFile.reload()
    languageFile.reload()
    menuCatalogFile.reload()
    root.refreshKeybindings()
    return "ok"
  }

  function ping() { return "ok" }
  function identity() { return "cyberpunk-menu-hud-3" }
  function health() {
    return JSON.stringify({
      mode: root.mode,
      activeMenu: root.activeMenu,
      rows: displayModel.count,
      scannerSlots: scannerModel.count,
      selectedIndex: root.selectedIndex,
      scannerCenterIndex: root.scannerCenterIndex,
      wheelOffset: root.wheelOffset,
      wheelViewportY: resultList.contentY,
      wheelViewportHeight: resultList.height,
      wheelContentHeight: resultList.contentHeight,
      requestedWidth: root.dmenuWidth,
      cardWidth: root.cardWidth,
      actualCardWidth: card.width,
      cardBodyWidth: cardBody.width,
      listWidth: resultList.width,
      listX: resultList.mapToItem(null, 0, 0).x,
      listY: resultList.mapToItem(null, 0, 0).y,
      panelWidth: panel.width,
      opened: root.opened,
      keyFocus: keyCatcher.activeFocus,
      hasAppLibrary: !!root.appLibrary,
      appCount: root.appLibrary ? root.appLibrary.sortedEntries("").length : -1,
      appsLoaded: !!root.providersLoaded["apps"]
    })
  }

  property string fontFamily: Style.font.menuFamily
  // JSONC menu definitions. The shell parses both at startup and merges
  // the user file on top of the defaults, so the keybind → IPC → visible
  // path doesn't have to shell out to bash + jq on every open.
  property string defaultMenuPath: omarchyPath + "/default/omarchy/omarchy-menu.jsonc"
  property string userMenuPath: Quickshell.env("HOME") + "/.config/omarchy/extensions/omarchy-menu.jsonc"
  // Display language for the shipped rows. The code lives in
  // ~/.config/omarchy/language (omarchy-language owns it); a missing file
  // means English. The catalog at default/i18n/<code>/menu.json is applied
  // to the default items before the user extension merges on top, so a
  // user's own rows and retitles always win.
  property string language: "en"
  property var menuCatalog: ({})
  readonly property string languagePath: Quickshell.env("OMARCHY_LANGUAGE_FILE") || ((Quickshell.env("XDG_CONFIG_HOME") || (Quickshell.env("HOME") + "/.config")) + "/omarchy/language")
  property var defaultMenuItems: []
  property var userMenuItems: []
  // Whether each file has answered once, loaded or (the user's) missing. At
  // startup both arrive separately, and evaluating guards for the first alone
  // would run the whole batch twice; an open before then evaluates anyway.
  property bool defaultMenuSettled: false
  property bool userMenuSettled: false
  property bool opened: false
  property string mode: "menu"
  readonly property bool dmenuActive: mode === "select" || mode === "input" || mode === "keybindings"
  property string dmenuPrompt: ""
  property var dmenuOptions: []
  property string keybindingsRaw: ""
  property var keybindingsEntries: []
  property var keybindingsOptions: []
  property bool keybindingsLoaded: false
  property bool keybindingsRefreshPending: false
  property var displayRows: []
  property bool dmenuMultiple: false
  property var dmenuSelected: []
  // What the last confirmed change applied; a failed change returns the checks here.
  property var dmenuSaved: []
  property string dmenuChangeKey: ""
  property var dmenuOnChange: []
  property string selectionFile: ""
  property string doneFile: ""
  property int dmenuWidth: 300
  property int dmenuMaxHeight: 0
  property bool requestActive: false
  property bool rowsLoaded: false
  property string activeMenu: "root"
  readonly property bool scannerActive: mode === "menu"
  // 4.6 opens Keybindings in-process; older callers still arrive as a select prompt.
  readonly property bool mirroredBindings: mode === "keybindings" || (mode === "select" && dmenuPrompt.toLowerCase().indexOf("keybindings") !== -1)
  readonly property bool wheelActive: scannerActive || mirroredBindings
  readonly property bool appScanner: scannerActive && activeMenu === "apps"
  readonly property bool reducedMotion: Quickshell.env("OMARCHY_REDUCED_MOTION") === "1"
  readonly property string scannerFont: "JetBrainsMono Nerd Font"
  property real wheelIntro: 1
  property string filterText: ""
  // Resets of filterText reach the search line; its edits come back through setFilter.
  property int selectedIndex: 0
  property bool pointerSelecting: false
  property bool replacingRows: false
  property int scannerCenterIndex: 0
  property var wheelInput: ({ step: 0, remainder: 0, kind: "" })
  onSelectedIndexChanged: if (wheelActive && opened && !pointerSelecting && !replacingRows) rebuildScannerWindow()
  property real wheelOffset: 0
  property int drilldownStart: -1
  NumberAnimation {
    id: wheelSlide
    target: root
    property: "wheelOffset"
    to: 0
    duration: 210
    easing.type: Easing.OutCubic
  }
  function resetWheel() {
    wheelSlide.stop()
    wheelOffset = 0
  }
  property bool cursorActive: false
  // Rows with a `alt:` stand-in show and run it while this holds.
  property bool altHeld: false
  property int requestSerial: 0
  property int applySerial: 0
  property var items: ({})
  property var itemOrder: []
  property var navStack: []
  property var providersLoaded: ({})
  property var providerQueue: []
  property int providerRevision: 0

  // A copied Omarchy AppLibrary retains desktop-entry filters, icons, launch
  // feedback and removal when the host has no appLibrary facade to inject.
  readonly property var appLibrary: root.shell && root.shell.appLibrary ? root.shell.appLibrary : localAppLibrary
  property bool deleteConfirmOpen: false
  property var deleteTarget: null
  onOpenedChanged: {
    if (!opened) {
      resetWheel()
      wheelInput = ({ step: 0, remainder: 0, kind: "" })
      deleteConfirmOpen = false
      deleteTarget = null
      scanIntro.stop()
      wheelIntro = 1
    } else if (wheelActive && !reducedMotion) {
      // Fade the scrim, telemetry and wheel together, including Keybindings.
      wheelIntro = 0
      scanIntro.restart()
    }
  }
  onFilterTextChanged: {
    if (filterInput.text !== filterText) filterInput.text = filterText
    resetWheel()
    wheelInput = ({ step: 0, remainder: 0, kind: "" })
  }
  // Bound to the central [menu] section in shell.toml via Color.qml.
  // Each color already includes its alpha companion (composed in the
  // singleton), so consumers can drop them straight into a Rectangle.
  property color background: Commons.Color.menu.background
  property color foreground: Commons.Color.menu.text
  property color border: Commons.Color.menu.border
  property var borderSpec: Border.surfaceSpec("menu", "border", border, Math.max(1, Style.space(2)))
  property color scrim: Commons.Color.menu.scrim
  property color selectedBackground: Commons.Color.menu.selectedBackground
  property color selectedText: Commons.Color.menu.selectedText
  property color selectedBorder: Commons.Color.menu.selectedBorder
  property var selectedBorderSpec: Border.surfaceSpec("menu", "selected-border", selectedBorder, 0)
  readonly property real rowReservedBorderLeft: Border.left(selectedBorderSpec)
  readonly property real rowReservedBorderRight: Border.right(selectedBorderSpec)
  readonly property int cornerRadius: Style.cornerRadius
  property int contentMargin: wheelActive || dmenuActive ? Style.space(8) : Style.spacing.panelPadding
  property int headerHeight: scannerActive || dmenuActive ? Style.space(72) : Math.max(Style.space(34), Style.font.title + Style.spacing.controlPaddingY * 2)
  property int contentSpacing: Style.spacing.md
  property int baseRowHeight: wheelActive ? Style.space(54) : Math.max(Style.space(50), Style.font.body + Style.spacing.rowPaddingX * 2)
  readonly property int wheelCurveDepth: Style.space(52)
  property int detailRowHeight: Math.max(Style.space(58), Style.font.body + Style.font.caption + Style.spacing.rowPaddingX * 2)
  // How much of the first hidden row stays visible at the fold — enough to
  // read as a cut-off row rather than a bottom border.
  property int rowPeek: Math.round(baseRowHeight * 0.55)
  property int rowSpacing: Style.spacing.xs
  property int dividerHeight: Style.space(17)
  property int scannerFooterHeight: wheelActive ? Style.space(38) : 0
  property bool searchDivider: false
  property int layoutSerial: 0
  property int cardWidth: Math.max(Style.space(120), Math.min(root.dmenuActive ? (root.mirroredBindings ? Math.max(Style.space(root.dmenuWidth), Style.space(840)) : Style.space(root.dmenuWidth)) : (root.scannerActive ? Style.space(660) : Style.space(300)), panel.width - (root.wheelActive ? panel.scannerMargin + Style.gapsOut : Style.gapsOut * 2)))
  property int visibleRowsHeight: root.mirroredBindings
    ? Math.min(availableRowsHeight(), root.dmenuMaxHeight > 0 ? Style.space(root.dmenuMaxHeight) : root.baseRowHeight * 9 + root.rowSpacing * 8)
    : root.dmenuActive ? dmenuRowListHeight(layoutSerial, filterText) : (scannerActive ? Math.max(root.baseRowHeight, availableRowsHeight()) : rowListHeight(layoutSerial, filterText, searchDivider))
  property int cardHeight: root.dmenuActive && !root.mirroredBindings
    ? Math.min(contentMargin * 2 + headerHeight + (mode === "input" ? 0 : contentSpacing + visibleRowsHeight), panel.height - Style.gapsOut * 2)
    : Math.min(contentMargin * 2 + headerHeight + contentSpacing + visibleRowsHeight + scannerFooterHeight, panel.height - Style.gapsOut * 2)

  function finishRequest(selection) {
    if (!root.requestActive || !root.doneFile) {
      root.opened = false
      return
    }

    var activeSelectionFile = root.selectionFile
    var activeDoneFile = root.doneFile
    root.requestActive = false
    root.selectionFile = ""
    root.doneFile = ""

    if (selection === null || selection === undefined) {
      resultProc.command = ["bash", "-c", ": > " + Util.shellQuote(activeDoneFile)]
    } else {
      resultProc.command = ["bash", "-c", "printf '%s\\n' " + Util.shellQuote(selection) + " > " + Util.shellQuote(activeSelectionFile) + "; : > " + Util.shellQuote(activeDoneFile)]
    }
    resultProc.running = true
  }

  function runAction(action) {
    var command = String(action || "")
    if (!command) return

    var summon = MenuModel.summonAction(command)
    if (summon) {
      if (summon.id === "omarchy.menu") {
        root.open(summon.payload)
        return
      }
      if (root.shell && root.shell.summon(summon.id, summon.payload)) return
    }

    Util.execDetached(command)
  }

  function isSnapshotRow(itemId) {
    var entry = root.item(itemId)
    return !!(entry && entry.snapshotTitle)
  }

  function showsDetail(itemId, detail) {
    return !!detail && (root.filterText || root.dmenuActive || root.isSnapshotRow(itemId))
  }

  function rowHeightForDetail(itemId, detail) {
    return root.showsDetail(itemId, detail) ? root.detailRowHeight : root.baseRowHeight
  }

  // Height the card can devote to rows before running off the screen — or
  // past the frozen top edge once a search has pinned the card in place.
  // Uses panel.cardTop rather than effectiveCardTop: the centered top is
  // derived from the card height, which this value feeds.
  function availableRowsHeight() {
    var top = panel.cardTop >= 0 ? panel.cardTop : Style.gapsOut
    var available = panel.height - top - Style.gapsOut - root.contentMargin * 2 - root.headerHeight - root.contentSpacing - root.scannerFooterHeight
    // The starting menu sets the ceiling along with the offset: drilling into
    // a longer submenu scrolls behind the fold instead of growing the card.
    if (panel.maxRowsHeight >= 0) available = Math.min(available, panel.maxRowsHeight)
    // A card that swallows the whole screen reads as a page, not a menu.
    return Math.max(root.baseRowHeight, Math.min(available, root.wheelActive ? root.baseRowHeight * 9 + root.rowSpacing * 8 : Math.round(panel.height * 0.7)))
  }

  // When every row fits, the list gets its full height. When they don't,
  // the card must end mid-row: a clipped row is what tells the eye there is
  // more below the fold, so never come out even on a row boundary.
  function foldedListHeight(totals, available) {
    var count = totals.length
    if (count === 0) return root.baseRowHeight
    if (totals[count - 1] <= available) return totals[count - 1]

    var peek = root.rowPeek
    var full = 0
    while (full < count && totals[full] <= available) full++
    while (full > 1 && totals[full - 1] + root.rowSpacing + peek > available) full--
    if (full < 1) return Math.max(available, root.baseRowHeight)

    return totals[full - 1] + root.rowSpacing + peek
  }

  function rowListHeight(_serial, _filter, _divider) {
    var rows = root.displayRows
    if (rows.length === 0) return root.baseRowHeight

    var totals = []
    var total = 0
    var previousSection = ""

    for (var i = 0; i < rows.length; i++) {
      var row = rows[i]
      if (i > 0) total += root.rowSpacing
      if (row.section === "drilldown" && previousSection !== "drilldown") total += root.dividerHeight
      total += root.rowHeightForDetail(row.itemId, row.detail)
      previousSection = row.section
      totals.push(total)
    }

    return foldedListHeight(totals, availableRowsHeight())
  }

  function dmenuRowListHeight(_serial, _filter) {
    if (root.mode === "input") return 0
    var rows = root.displayRows
    if (rows.length === 0) return root.baseRowHeight

    var available = availableRowsHeight()
    if (root.dmenuMaxHeight > 0) available = Math.min(available, Style.space(root.dmenuMaxHeight))

    var totals = []
    var total = 0
    for (var i = 0; i < rows.length; i++) {
      if (i > 0) total += root.rowSpacing
      total += root.rowHeightForDetail(rows[i].itemId, rows[i].detail)
      totals.push(total)
    }

    return foldedListHeight(totals, available)
  }

  function item(id) {
    return root.items[id] || null
  }

  // ------------------------------------------------------------------
  // JSONC → normalized item array. Mirrors the bash bin's jq pipeline so
  // the on-disk authoring format stays untouched.
  // ------------------------------------------------------------------

  function stripJsonc(raw) {
    return MenuModel.stripJsonc(raw)
  }

  function normalizeAliases(value) {
    return MenuModel.normalizeAliases(value)
  }

  function normalizeItem(id, raw) {
    return MenuModel.normalizeItem(id, raw)
  }

  function parseMenuJsonc(raw) {
    return MenuModel.parseMenuJsonc(raw)
  }

  function parseCatalog(raw) {
    try {
      var parsed = JSON.parse(raw || "{}")
      return (parsed && typeof parsed === "object" && !Array.isArray(parsed)) ? parsed : ({})
    } catch (e) {
      return ({})
    }
  }

  function setLanguage(raw) {
    var code = String(raw || "").trim()
    if (!/^[a-z]{2,3}(-[A-Za-z]{2})?$/.test(code)) code = "en"
    if (root.language === code) return
    root.language = code
    menuCatalogFile.reload()
    keybindingsPreloadTimer.stop()
    keybindingsRefreshTimer.restart()
  }

  // Merge defaults + user extension. Later entries override earlier ones
  // on a per-key basis (so the user can tweak label/icon/action without
  // re-declaring the whole row).
  // Catalog-only rebuilds pass skipGuards: retitling rows cannot change any
  // when/checked answer, so re-running the guard batch would be pure waste.
  function rebuildItemsFromSources(skipGuards) {
    var translatedDefaults = MenuInteraction.integratedApps(
      MenuModel.applyTranslations(root.defaultMenuItems, root.menuCatalog))
    // The root row is injected by the merge (it has no JSONC entry), so its
    // "Go" label comes from the catalog's root entry; the merge only uses
    // it for the injected row, never over a user-supplied heading.
    var rootCatalog = root.menuCatalog.root
    var mergedMenu = MenuModel.mergeMenuSources(translatedDefaults, root.userMenuItems, rootCatalog && rootCatalog.label)
    root.providerRevision += 1
    root.providersLoaded = ({})
    root.providerQueue = []
    root.items = mergedMenu.items
    root.itemOrder = mergedMenu.itemOrder
    root.rowsLoaded = true
    if (!skipGuards && root.defaultMenuSettled && root.userMenuSettled) root.evaluateGuards()
    if (root.opened) {
      root.rebuildDisplay()
      if (!root.dmenuActive) {
        if (root.filterText.trim()) root.loadProvidersForSearch()
        else root.loadProviderForMenu(root.activeMenu)
      }
    }
  }

  // Each known provider is a tiny bash one-liner that enumerates a list and
  // emits one tab-delimited row per item: `label\tvalue\tcurrent`. The shell
  // turns those into menu items children of `menuId`. A `volatile` provider
  // re-runs every time its submenu is entered, so a font installed since the
  // shell started shows up without restarting it.
  readonly property var providers: ({
    "fonts": {
      script: "current=$(omarchy-font-current 2>/dev/null); omarchy-font-list 2>/dev/null | while read -r f; do [[ -z $f ]] && continue; printf '%s\\t%s\\t%s\\n' \"$f\" \"$f\" \"$current\"; done",
      icon: "",
      volatile: true,
      actionFor: function(value) { return "omarchy-font-set " + Util.shellQuote(value) }
    },
    "power-profiles": {
      script: "current=$(powerprofilesctl get 2>/dev/null); omarchy-powerprofiles-list 2>/dev/null | while read -r p; do [[ -z $p ]] && continue; printf '%s\\t%s\\t%s\\n' \"$p\" \"$p\" \"$current\"; done",
      icon: "\udb81\udc0b",
      // Profile names are powerprofilesctl ids; only the label is translated,
      // and the id stays searchable through searchTerms.
      labelFor: function(value) {
        if (value === "power-saver") return Commons.I18n.t("menu.powerProfilePowerSaver")
        if (value === "balanced") return Commons.I18n.t("menu.powerProfileBalanced")
        if (value === "performance") return Commons.I18n.t("menu.powerProfilePerformance")
        return value
      },
      actionFor: function(value) { return "omarchy-powerprofiles-set autodetect " + Util.shellQuote(value) }
    },
    // Kernel names are package names, the same in every language.
    "kernels": {
      script: "current=$(omarchy-kernel get 2>/dev/null); omarchy-kernel list 2>/dev/null | while read -r k; do [[ -z $k ]] && continue; printf '%s\\t%s\\t%s\\n' \"$k\" \"$k\" \"$current\"; done",
      icon: "\uf17c",
      volatile: true,
      actionFor: function(value) { return "omarchy-kernel set " + Util.shellQuote(value) }
    },
    // systemd-boot's snapshot entries, newest first, as omarchy-boot-sync
    // published them. Picking one boots it once; it can be restored from there.
    // On Limine, omarchy-snapshot list asks sudo for snapper's table, which a
    // menu has no terminal for.
    "snapshots": {
      script: "[[ $(omarchy-boot-backend) == systemd-boot ]] || exit 0; omarchy-snapshot list 2>/dev/null | while IFS=$'\\t' read -r n title; do [[ -z $n ]] && continue; printf '%s\\t%s\\t\\n' \"$title\" \"$n\"; done",
      icon: "\udb80\udc6f",
      volatile: true,
      actionFor: function(value) { return "omarchy-launch-floating-terminal-with-presentation omarchy-snapshot boot " + Util.shellQuote(value) }
    },
    // Rows carry a fourth field (the English name) so searching "danish"
    // finds the row labeled with its native name; mergeProviderRows turns
    // it into an alias.
    "languages": {
      script: "current=$(omarchy-language 2>/dev/null); omarchy-language list 2>/dev/null | while IFS=$'\\t' read -r name code english; do [[ -z $code ]] && continue; printf '%s\\t%s\\t%s\\t%s\\n' \"$name\" \"$code\" \"$current\" \"$english\"; done",
      icon: "\uf1ab",
      volatile: true,
      actionFor: function(value) { return "omarchy-language " + Util.shellQuote(value) }
    }
  })

  function slugify(value) {
    return MenuModel.slugify(value)
  }

  // The apps provider is QML-native: rows come from the shared AppLibrary
  // (DesktopEntries) instead of a bash enumeration, so they carry image
  // icons, launch feedback, and uninstall support like the launcher.
  function mergeAppRows() {
    if (!root.appLibrary) return

    var rows = root.appLibrary.sortedEntries("")
    var appRows = []
    for (var j = 0; j < rows.length; j++) {
      var entry = rows[j].entry
      var appId = String(entry.id || "")
      if (!appId) continue
      var subtext = root.appLibrary.entrySubtext(entry)
      var aliases = subtext ? [subtext] : []
      try {
        if (entry.keywords && typeof entry.keywords.join === "function") aliases = aliases.concat(entry.keywords)
      } catch (e) { }
      appRows.push({
        id: "apps." + appId,
        parent: "apps",
        kind: "app",
        icon: "",
        appIcon: String(entry.icon || ""),
        appId: appId,
        label: root.appLibrary.entryName(entry),
        title: "",
        target: "",
        description: subtext,
        action: "",
        provider: "",
        aliases: aliases,
        searchTerms: [],
        when: "",
        checked: "",
        disabled: "",
        order: 0
      })
    }

    var merged = MenuModel.mergeAppRows(root.items, root.itemOrder, appRows)
    root.items = merged.items
    root.itemOrder = merged.itemOrder
    if (root.opened) root.rebuildDisplay()
  }

  function startProviderForMenu(id) {
    var entry = root.item(id)
    if (!entry || !entry.provider || root.providersLoaded[id]) return
    if (entry.provider === "apps") {
      root.providersLoaded[id] = true
      root.mergeAppRows()
      return
    }
    var spec = root.providers[entry.provider]
    if (!spec) return

    root.providersLoaded[id] = true
    providerProc.menuId = id
    providerProc.providerKey = entry.provider
    providerProc.revision = root.providerRevision
    providerProc.collected = ""
    providerProc.command = ["bash", "-lc", spec.script]
    providerProc.running = true
  }

  function mergeProviderRows(rows, menuId, providerKey) {
    var spec = root.providers[providerKey]
    if (!spec) return
    var lines = String(rows || "").split("\n")
    var providerRows = []
    var takenIds = ({})
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].trim()
      if (!line) continue
      var parts = line.split("\t")
      var rawLabel = parts[0] || ""
      var titleParts = providerKey === "snapshots" ? MenuModel.snapshotTitleParts(rawLabel) : [rawLabel, ""]
      var label = spec.labelFor ? spec.labelFor(titleParts[0]) : titleParts[0]
      var value = parts[1] || parts[0] || ""
      var current = parts[2] || ""
      if (!label) continue
      // Distinct values can slugify alike — Fira Code and Fira-Code both give
      // fira-code — and a repeated id is dropped, which would silently lose a
      // row from the list. Nudge it until it is the row's own.
      var rowId = menuId + "." + root.slugify(value)
      while (takenIds[rowId]) rowId += "-"
      takenIds[rowId] = true

      providerRows.push({
        id: rowId,
        parent: menuId,
        kind: "action",
        icon: (value === current) ? "✓" : (spec.icon || ""),
        label: label,
        title: "",
        target: "",
        description: titleParts[1],
        snapshotTitle: providerKey === "snapshots" ? rawLabel : "",
        action: spec.actionFor(value),
        provider: "",
        aliases: [],
        searchTerms: (parts[3] ? [parts[3]] : []).concat(label !== rawLabel ? [rawLabel] : []),
        when: "",
        checked: "",
        disabled: "",
        order: 0
      })
    }
    var merged = MenuModel.swapProviderRows(root.items, root.itemOrder, menuId, providerRows)
    root.items = merged.items
    root.itemOrder = merged.itemOrder
    if (root.opened) root.rebuildDisplay()
  }

  function startNextProvider() {
    if (providerProc.running) return

    while (root.providerQueue.length > 0) {
      var id = root.providerQueue.shift()
      var entry = root.item(id)
      if (!entry || !entry.provider || root.providersLoaded[id]) continue

      root.startProviderForMenu(id)
      return
    }
  }

  // Entering a submenu is the one moment a volatile list is worth paying for
  // again: it may have been reshaped by the last pick from it. Search doesn't
  // invalidate, or every keystroke would restart the same enumeration.
  function invalidateVolatileProvider(id) {
    var entry = root.item(id)
    var spec = entry && entry.provider ? root.providers[entry.provider] : null
    if (spec && spec.volatile) root.providersLoaded[id] = false
  }

  function loadProviderForMenu(id) {
    var entry = root.item(id)
    if (!entry || !entry.provider || root.providersLoaded[id]) return

    // Native providers don't touch providerProc, so they never need to queue.
    if (entry.provider === "apps") {
      root.startProviderForMenu(id)
      return
    }

    if (providerProc.running) {
      if (root.providerQueue.indexOf(id) < 0) root.providerQueue = root.providerQueue.concat([id])
      return
    }

    root.startProviderForMenu(id)
  }

  function loadProvidersForSearch() {
    var active = root.item(root.activeMenu) ? root.activeMenu : "root"

    for (var i = 0; i < root.itemOrder.length; i++) {
      var entry = root.item(root.itemOrder[i])
      if (!entry || !entry.provider || root.providersLoaded[entry.id]) continue
      if (active !== "root" && entry.id !== active && !root.isDescendantOf(entry.id, active)) continue
      // A submenu its guard hides has no rows to search.
      if (!root.isVisible(entry)) continue

      root.loadProviderForMenu(entry.id)
    }
  }

  function depthFor(id) {
    return MenuModel.depthFor(root.items, id)
  }

  function pathFor(id) {
    return MenuModel.pathFor(root.items, id)
  }

  function parentPathFor(id) {
    return MenuModel.parentPathFor(root.items, id)
  }

  function isDescendantOf(id, ancestorId) {
    return MenuModel.isDescendantOf(root.items, id, ancestorId)
  }

  function childCount(id) {
    return MenuModel.childCount(root.items, root.itemOrder, id)
  }

  // Guarded items are hidden when their `when:` evaluates false. Static
  // submenus are also hidden when none of their descendants are visible;
  // provider-backed menus stay visible because their rows load on demand.
  function isVisible(entry) {
    return MenuModel.isVisible(root.items, root.itemOrder, root.whenResults, entry)
  }

  // Label with the ✓ marker baked in when `checked:` or `disabled:` evaluated
  // truthy.
  function labelFor(entry) {
    return MenuModel.labelFor(entry, root.checkedResults, root.disabledResults)
  }

  function searchableToken(value) {
    return MenuModel.searchableToken(value)
  }

  function leafIdFor(id) {
    return MenuModel.leafIdFor(id)
  }

  function nameSearchText(entry) {
    return MenuModel.nameSearchText(entry)
  }

  function termInSearchWords(term, text) {
    return MenuModel.termInSearchWords(term, text)
  }

  function descriptionTextMatches(query, text) {
    return MenuModel.descriptionTextMatches(query, text)
  }

  // Rows whose `disabled:` evaluated truthy stay listed but dimmed, and the
  // cursor steps over them.
  function isDisabled(entry) {
    return MenuModel.isDisabled(root.disabledResults, entry)
  }

  // A disabled row earns its place in the submenu it belongs to, where the
  // list around it is the point. Search is a list of what you can do, so it
  // leaves them out.
  function matchesQuery(entry, query) {
    return MenuModel.matchesQuery(entry, query, root.isVisible(entry) && !root.isDisabled(entry))
  }

  function searchScore(entry, query) {
    return MenuModel.searchScore(root.items, entry, query)
  }

  function displayRow(entry, detail, score, section) {
    return MenuModel.displayRow(root.items, root.itemOrder, root.checkedResults, root.disabledResults, entry, detail, score, section)
  }

  function rowSelectable(index) {
    if (index < 0 || index >= displayModel.count) return false
    return !displayModel.get(index).disabled
  }

  // First selectable row at or past `from`, continuing in the direction of
  // travel and wrapping. -1 when every row is disabled, which leaves the menu
  // with no cursor at all rather than one parked on a row Enter won't run.
  function nextSelectable(from, direction) {
    var count = displayModel.count
    if (count === 0) return -1

    var step = direction < 0 ? -1 : 1
    var index = ((from % count) + count) % count
    for (var i = 0; i < count; i++) {
      if (root.rowSelectable(index)) return index
      index = (index + step + count) % count
    }

    return -1
  }

  // Park the cursor on a selectable row after the rows underneath it changed.
  // A menu with nothing selectable in it -- every app in it already installed
  // -- shows no cursor at all, and grows one the moment a row can take it.
  function settleCursor() {
    var target = root.nextSelectable(root.selectedIndex, 1)
    root.selectedIndex = target >= 0 ? target : 0
    root.cursorActive = target >= 0
  }

  function rebuildDmenuDisplay() {
    displayModel.clear()
    root.searchDivider = false
    root.drilldownStart = -1

    if (root.mode === "input") {
      root.displayRows = []
      layoutSerial += 1
      return
    }

    var rows = []
    if (root.dmenuMultiple && root.dmenuOnChange.length === 0) {
      rows.push({
        itemId: "dmenu.apply", sourceIndex: rows.length, disabled: false, kind: "dmenu", icon: "", iconFont: "",
        appIcon: "", appId: "", label: Commons.I18n.t("common.apply"), target: "",
        detail: Commons.I18n.tn("menu.selectedCount", root.dmenuSelected.length).arg(Commons.I18n.formatNumber(root.dmenuSelected.length)), path: "", childCount: 0,
        action: "", provider: "", score: -1, section: ""
      })
    }
    var query = root.filterText.trim().toLowerCase()
    for (var i = 0; i < root.dmenuOptions.length; i++) {
      // An option is "<label>", "<glyph>\t<label>", or
      // "<glyph>\t<label>\t<subtext>". The glyph never comes back with the
      // selection; the subtext renders under the label, filters alongside it,
      // and returns with the selection as a stable key for same-named rows.
      var parts = String(root.dmenuOptions[i] || "").split("\t")
      var icon = parts.length > 1 ? parts.shift() : ""
      var label = parts.shift() || ""
      var detail = parts.join("\t")
      if (query && label.toLowerCase().indexOf(query) < 0
          && detail.toLowerCase().indexOf(query) < 0) continue
      rows.push({
        sourceIndex: rows.length,
        itemId: "dmenu." + i,
        disabled: false,
        kind: "dmenu",
        icon: root.dmenuMultiple ? (root.dmenuSelected.indexOf(MenuModel.dmenuValue(root.dmenuOptions[i])) !== -1 ? "✓" : "○") : icon,
        iconFont: "",
        appIcon: "",
        appId: "",
        label: label,
        target: "",
        detail: detail,
        path: "",
        childCount: 0,
        action: "",
        provider: "",
        score: i,
        section: ""
      })
    }

    root.displayRows = rows
    if (rows.length > 0) displayModel.append(rows)
    layoutSerial += 1

    if (displayModel.count === 0) selectedIndex = 0
    else if (selectedIndex >= displayModel.count) selectedIndex = displayModel.count - 1
    else if (selectedIndex < 0) selectedIndex = 0

    if (root.mirroredBindings) root.rebuildScannerWindow()
    Qt.callLater(function() {
      if (displayModel.count > 0) root.revealCursor()
    })
  }

  function updateDmenuChecks() {
    for (var i = 0; i < displayModel.count; i++) {
      var row = displayModel.get(i)
      if (row.itemId === "dmenu.apply") {
        displayModel.setProperty(i, "detail", Commons.I18n.tn("menu.selectedCount", root.dmenuSelected.length).arg(Commons.I18n.formatNumber(root.dmenuSelected.length)))
      } else if (row.kind === "dmenu") {
        var value = MenuModel.dmenuValue(root.dmenuOptions[Number(row.itemId.substring(6))])
        displayModel.setProperty(i, "icon", root.dmenuSelected.indexOf(value) !== -1 ? "✓" : "○")
      }
    }
  }

  function rebuildDisplay() {
    if (root.wheelOffset !== 0) resetWheel()
    if (root.dmenuActive) {
      root.rebuildDmenuDisplay()
      return
    }

    displayModel.clear()

    if (!root.rowsLoaded) return

    var active = root.item(root.activeMenu) ? root.activeMenu : "root"
    root.activeMenu = active
    var rows = []
    var query = root.filterText.trim()
    root.searchDivider = false

    if (query) {
      var currentRows = []
      var drilldownRows = []

      for (var i = 0; i < root.itemOrder.length; i++) {
        var entry = root.item(root.itemOrder[i])
        if (!entry || entry.id === "root") continue
        if (!root.isDescendantOf(entry.id, active)) continue
        if (!root.matchesQuery(entry, query)) continue

        var detail = root.isSnapshotRow(entry.id) && entry.description ? entry.description : root.parentPathFor(entry.id)
        var row = root.displayRow(entry, detail, root.searchScore(entry, query))
        if (entry.parent === active) currentRows.push(row)
        else drilldownRows.push(row)
      }

      var searchSort = function(a, b) {
        if (a.score !== b.score) return a.score - b.score
        return a.path.localeCompare(b.path)
      }

      currentRows.sort(searchSort)
      drilldownRows.sort(searchSort)
      root.searchDivider = currentRows.length > 0 && drilldownRows.length > 0
      root.drilldownStart = root.searchDivider ? currentRows.length : -1
      if (root.searchDivider) {
        for (var d = 0; d < drilldownRows.length; d++) drilldownRows[d].section = "drilldown"
      }
      rows = currentRows.concat(drilldownRows)
    } else {
      root.drilldownStart = -1
      // A Alt stand-in shows in place of its row, never beside it.
      var altVariants = MenuModel.altVariantIds(root.items, root.itemOrder)
      for (var j = 0; j < root.itemOrder.length; j++) {
        var child = root.item(root.itemOrder[j])
        if (!child || child.parent !== active) continue
        if (altVariants[child.id]) continue
        if (!root.isVisible(child)) continue
        rows.push(root.displayRow(child, child.description, child.order))
      }

      // DesktopEntries can reorder its values when an application starts.
      // Keep the Apps menu alphabetical independently of provider refreshes.
      if (active === "apps") {
        rows.sort(function(a, b) {
          var aLabel = String(a.label || "").toLowerCase()
          var bLabel = String(b.label || "").toLowerCase()
          if (aLabel < bLabel) return -1
          if (aLabel > bLabel) return 1
          var aId = String(a.itemId || "")
          var bId = String(b.itemId || "")
          if (aId < bId) return -1
          if (aId > bId) return 1
          return 0
        })
      }
    }

    for (var k = 0; k < rows.length; k++) rows[k].sourceIndex = k
    root.displayRows = rows
    if (rows.length > 0) displayModel.append(rows)
    layoutSerial += 1

    root.settleCursor()

    root.rebuildScannerWindow()
    Qt.callLater(function() {
      if (displayModel.count > 0) root.revealCursor()
    })
  }

  // Draw eleven buffered slots around the selected Omarchy row. The data
  // model remains untouched: each slot points to its original index.
  // This gives short menu routes centered focus and longer lists a real wrap.
  function rebuildScannerWindow() {
    if (!root.wheelActive) return
    scannerCenterIndex = selectedIndex
    var count = displayModel.count
    for (var slot = -5; slot <= 5; slot++) {
      var at = root.selectedIndex + slot
      if (count >= 9) at = ((at % count) + count) % count
      var record
      if (at < 0 || at >= count) {
        record = { disabled: true, sourceIndex: -1, itemId: "", kind: "blank", icon: "", iconFont: "", appIcon: "", appId: "", label: "", target: "", detail: "", path: "", action: "", childCount: 0, section: "" }
      } else {
        var row = displayModel.get(at)
        record = { disabled: row.disabled === true, sourceIndex: at, itemId: row.itemId, kind: row.kind, icon: row.icon, iconFont: row.iconFont, appIcon: row.appIcon, appId: row.appId, label: row.label, target: row.target, detail: row.detail, path: row.path, action: row.action, childCount: row.childCount, section: row.section }
      }
      // Reuse the eleven delegates (nine visible plus two rolling buffers).
      // Clearing/recreating them on every arrow key
      // destroyed the frame canvases and made the entire wheel blink.
      if (scannerModel.count <= slot + 5) scannerModel.append(record)
      else scannerModel.set(slot + 5, record)
    }
    centerWheelView()
  }

  function centerWheelView() {
    if (!root.wheelActive || scannerModel.count !== 11) return
    var stride = root.baseRowHeight + root.rowSpacing
    var total = scannerModel.count * stride - root.rowSpacing
    if (resultList.contentHeight < total - Style.space(2)) return
    var centered = Math.max(0, Math.min(Math.max(0, total - resultList.height),
      5 * stride + root.baseRowHeight / 2 - resultList.height / 2))
    if (Math.abs(resultList.contentY - centered) > 0.5) resultList.contentY = centered
  }

  // Contain alone parks the cursor row flush with the viewport edge, hiding
  // the neighbor entirely and losing the fold affordance. Keep the next
  // hidden row peeking past the cursor in the direction of travel.
  function revealCursor() {
    if (displayModel.count === 0) return
    if (root.wheelActive) {
      // This is synchronous, including on the first visible frame.
      root.centerWheelView()
      return
    }
    resultList.positionViewAtIndex(root.selectedIndex, ListView.Contain)

    var item = resultList.itemAtIndex(root.selectedIndex)
    if (!item) return

    var reach = root.rowPeek + root.rowSpacing
    if (root.selectedIndex < displayModel.count - 1) {
      var maxY = Math.max(resultList.originY, resultList.originY + resultList.contentHeight - resultList.height)
      var overhang = item.y + item.height + reach - (resultList.contentY + resultList.height)
      if (overhang > 0) resultList.contentY = Math.min(resultList.contentY + overhang, maxY)
    }
    if (root.selectedIndex > 0) {
      var underhang = resultList.contentY - (item.y - reach)
      if (underhang > 0) resultList.contentY = Math.max(resultList.contentY - underhang, resultList.originY)
    }
  }

  function select(delta) {
    if (displayModel.count === 0) return

    root.disarmPointer()
    var roll = root.wheelActive && root.scannerCenterIndex === root.selectedIndex && root.opened && root.cursorActive && !root.reducedMotion && Math.abs(delta) === 1 && displayModel.count > 1
    if (roll) {
      // The next window is the same rows shifted one slot. Offset its frames
      // back to their previous locations before painting, then roll to zero.
      var offset = root.wheelOffset + delta
      wheelSlide.stop()
      root.wheelOffset = Math.abs(offset) <= 1.25 ? offset : delta
    } else resetWheel()
    var from = cursorActive ? selectedIndex + delta : (delta < 0 ? displayModel.count - 1 : 0)
    var target = root.nextSelectable(from, delta)
    if (target < 0) return

    cursorActive = true
    selectedIndex = target
    revealCursor()
    if (roll) wheelSlide.restart()
  }

  function setFilter(nextFilter) {
    panel.freezeCardTop()
    root.replacingRows = true
    root.filterText = nextFilter
    root.selectedIndex = 0
    root.cursorActive = root.mode !== "input"
    root.disarmPointer()
    if (!root.dmenuActive && root.filterText.trim()) root.loadProvidersForSearch()
    root.rebuildDisplay()
    root.replacingRows = false
  }

  function setActiveMenu(id, pushHistory, fromPointer) {
    resetWheel()
    panel.freezeCardTop()
    if (!root.item(id)) id = "root"
    if (pushHistory && id !== root.activeMenu) root.navStack = root.navStack.concat([root.activeMenu])
    root.activeMenu = id
    root.filterText = ""
    root.selectedIndex = 0
    root.cursorActive = true
    if (fromPointer) pointerGate.allowInitialSample()
    else root.disarmPointer()
    root.rebuildDisplay()
    // A pointer that jumps onto a row and clicks in one event gets no hover on
    // the new row under it, so select that row from the click's own point.
    if (fromPointer && fromPointer.x !== undefined) root.selectUnderPointer(fromPointer)
    root.invalidateVolatileProvider(id)
    root.loadProviderForMenu(id)
  }

  function goBack() {
    if (root.activeMenu === "root") return false

    if (root.navStack.length > 0) {
      var previous = root.navStack[root.navStack.length - 1]
      root.navStack = root.navStack.slice(0, root.navStack.length - 1)
      root.setActiveMenu(previous, false)
      return true
    }

    var active = root.item(root.activeMenu)
    root.setActiveMenu((active && active.parent) ? active.parent : "root", false)
    return true
  }

  function activateIndex(index, fromPointer) {
    if (root.deleteConfirmOpen) return
    if (root.dmenuActive) {
      if (root.mode === "input") {
        root.applyDmenuSelection(root.filterText)
        return
      }
      if (index < 0 || index >= displayModel.count) return
      var picked = displayModel.get(index)
      if (root.mode === "keybindings") {
        var kbEntry = root.keybindingsEntries[Number(picked.itemId.substring(6))]
        applySerial = requestSerial
        opened = false
        filterText = ""
        if (kbEntry && kbEntry.dispatcher)
          Util.execArgv(["omarchy-menu-keybindings", "--dispatch", kbEntry.dispatcher, kbEntry.arg])
        return
      }
      if (root.dmenuMultiple) {
        if (picked.itemId === "dmenu.apply") {
          root.applyDmenuSelection(JSON.stringify(MenuModel.dmenuSelections(root.dmenuOptions, root.dmenuSelected)))
        } else {
          var value = MenuModel.dmenuValue(root.dmenuOptions[Number(picked.itemId.substring(6))])
          var selected = MenuModel.toggleDmenuSelection(selectionProc.requestedSelection(), value)
          if (root.dmenuOnChange.length > 0) {
            selectionProc.enqueue(selected)
          } else {
            root.dmenuSelected = selected
            root.updateDmenuChecks()
          }
        }
      } else {
        root.applyDmenuSelection(picked.detail ? picked.label + "\t" + picked.detail : picked.label)
      }
      return
    }

    if (!root.rowSelectable(index)) return

    var row = displayModel.get(index)
    if (row.kind === "menu" || row.kind === "link") {
      root.setActiveMenu(row.target || row.itemId, true, fromPointer)
    } else if (row.kind === "app") {
      var appId = row.appId
      var label = row.label
      applySerial = requestSerial
      opened = false
      filterText = ""
      if (root.appLibrary) root.appLibrary.launch(appId, label)
    } else {
      var variant = root.altHeld ? root.altVariantFor(row.itemId) : null
      if (variant) root.applySelected(variant.id, variant.action)
      else root.applySelected(row.itemId, row.action)
    }
  }

  function altVariantFor(id) {
    return MenuModel.altVariant(root.items, root.whenResults, root.disabledResults, root.item(id))
  }

  function requestDeleteSelected() {
    if (!root.cursorActive || root.selectedIndex < 0 || root.selectedIndex >= displayModel.count) return
    var row = displayModel.get(root.selectedIndex)
    if (!row || row.kind !== "app") return
    root.deleteTarget = { appId: row.appId, label: row.label }
    deleteConfirm.selectedIndex = 1
    root.deleteConfirmOpen = true
  }

  function cancelDelete() {
    root.deleteConfirmOpen = false
    root.deleteTarget = null
    deleteConfirm.selectedIndex = 1
    root.disarmPointer()
    Qt.callLater(function() { filterInput.forceActiveFocus() })
  }

  function confirmDelete() {
    var target = root.deleteTarget
    root.deleteConfirmOpen = false
    root.deleteTarget = null
    if (!target) return
    // The menu stays open: the app drops out of the list once it is gone, and
    // only an uninstall that needs a terminal closes it.
    deleteConfirm.selectedIndex = 1
    root.disarmPointer()
    Qt.callLater(function() { filterInput.forceActiveFocus() })
    if (root.appLibrary) root.appLibrary.remove(target.appId, target.label)
  }

  function applyDmenuSelection(value) {
    applySerial = requestSerial
    opened = false
    filterText = ""
    root.finishRequest(value)
  }

  function applySelected(id, action) {
    if (!id) { cancel(); return }

    applySerial = requestSerial
    opened = false
    filterText = ""
    root.runAction(action)
  }

  function cancel() {
    if (root.dmenuActive) root.finishRequest(null)
    opened = false
    filterText = ""
    altHeld = false
  }

  function openExistingMenu(initialMenu) {
    altHeld = false
    requestSerial += 1
    mode = "menu"
    requestActive = false
    selectionFile = ""
    doneFile = ""
    activeMenu = root.item(initialMenu) ? initialMenu : "root"
    navStack = []
    filterText = ""
    selectedIndex = 0
    cursorActive = true
    root.disarmPointer()
    root.evaluateGuards()
    // Build all eleven wheel slots before the window paints its first frame.
    rebuildDisplay()
    opened = true
    invalidateVolatileProvider(activeMenu)
    loadProviderForMenu(activeMenu)
    // The shell may start before first-install packages have finished placing
    // their icons. Refresh here even when the desktop entry list did not change.
    if (root.appLibrary) root.appLibrary.refreshIcons()

    Qt.callLater(function() { filterInput.forceActiveFocus() })
  }

  function openDmenu(payload) {
    requestSerial += 1
    var nextMode = payload.mode === "input" ? "input" : "select"
    // Preserve the wheel's centering binding during menu → Keybindings
    // transitions; switching mode first briefly disables it for one frame.
    dmenuPrompt = String(payload.prompt || (nextMode === "input" ? Commons.I18n.t("menu.inputPrompt") : Commons.I18n.t("menu.selectPrompt")))
    mode = nextMode
    dmenuOptions = Array.isArray(payload.options) ? payload.options : []
    dmenuMultiple = mode === "select" && payload.multiple === true
    dmenuOnChange = dmenuMultiple && Array.isArray(payload.onChange)
      && payload.onChange.every(function(arg) { return typeof arg === "string" }) ? payload.onChange : []
    dmenuChangeKey = String(payload.changeKey || JSON.stringify(dmenuOnChange))
    dmenuSelected = MenuModel.dmenuSelections(dmenuOptions, Array.isArray(payload.selected) ? payload.selected : [], dmenuOnChange.length > 0)
    dmenuSaved = dmenuSelected
    if (dmenuOnChange.length > 0)
      dmenuSelected = MenuModel.dmenuSelections(dmenuOptions, selectionProc.requestedSelection(), true)
    selectionFile = String(payload.selectionFile || "")
    doneFile = String(payload.doneFile || "")
    requestActive = !!doneFile
    dmenuWidth = Math.max(1, Number(payload.width || 300))
    dmenuMaxHeight = Math.max(0, Number(payload.maxHeight || 0))
    activeMenu = "root"
    navStack = []
    filterText = ""
    selectedIndex = 0
    cursorActive = mode !== "input"
    root.disarmPointer()
    rebuildDisplay()
    opened = true

    Qt.callLater(function() { filterInput.forceActiveFocus() })
  }

  function keybindingsTitle() {
    var entry = root.item("learn.keybindings")
    return (entry && entry.label) ? entry.label : "Keybindings"
  }

  function refreshKeybindings() {
    if (keybindingsProc.running) {
      root.keybindingsRefreshPending = true
      return
    }
    root.keybindingsRefreshPending = false
    keybindingsProc.collected = ""
    keybindingsProc.command = ["omarchy-menu-keybindings", "--records"]
    keybindingsProc.running = true
  }

  function openKeybindings() {
    altHeld = false
    requestSerial += 1
    mode = "keybindings"
    dmenuPrompt = root.keybindingsTitle()
    dmenuOptions = root.keybindingsOptions
    dmenuMultiple = false
    dmenuOnChange = []
    dmenuChangeKey = ""
    dmenuSelected = []
    dmenuSaved = []
    selectionFile = ""
    doneFile = ""
    requestActive = false
    dmenuWidth = 800
    dmenuMaxHeight = 500
    activeMenu = "root"
    navStack = []
    filterText = ""
    selectedIndex = 0
    cursorActive = true
    panel.cardTop = -1
    panel.maxRowsHeight = -1
    root.disarmPointer()
    // As in openDmenu: build the rows before opening so the HUD wheel intro
    // starts from the populated scanner window.
    rebuildDisplay()
    opened = true
    keybindingsPreloadTimer.stop()
    root.refreshKeybindings()

    Qt.callLater(function() { filterInput.forceActiveFocus() })
  }
  ListModel { id: displayModel }
  ListModel { id: scannerModel }

  LocalAppLibrary { id: localAppLibrary; visible: false }

  // ----------------------------------------------------------- route surface
  //
  // The menu is opened through the standard plugin lifecycle:
  // `omarchy-shell shell summon omarchy.menu '{"menu":"system"}'`.
  // Callers may pass a real id (`system`, `setup.power`) or an alias declared
  // in JSONC (`power`, `reminder-set`). Unknown strings fall through to the
  // id-as-route behavior so misspellings still attempt to open the literal id.
  function resolveRoute(input) {
    return MenuModel.resolveRoute(root.items, root.itemOrder, input)
  }

  function openRoute(initialMenu) {
    var id = root.resolveRoute(initialMenu)
    var entry = root.items[id]
    // If the resolved id is an action (i.e. the user invoked an alias for
    // a leaf, e.g. `omarchy menu summon screenrecord-stop`), run it directly
    // instead of opening an action with no children.
    if (entry && entry.kind === "action" && entry.action) {
      root.cancel()
      root.runAction(entry.action)
      return "ok"
    }
    // If it's a link (a redirect to another menu), follow the link.
    if (entry && entry.kind === "link" && entry.target) id = entry.target
    root.pendingInitialMenu = id
    root.openExistingMenu(id)
    return "ok"
  }

  function disarmPointer() {
    pointerGate.reset()
  }

  function selectUnderPointer(point) {
    resultList.forceLayout()
    var at = resultList.contentItem.mapFromItem(null, point.x, point.y)
    var index = resultList.indexAt(at.x, at.y)
    var item = resultList.itemAtIndex(index)
    if (item) root.selectFromPointer(index, item, item.mapFromItem(null, point.x, point.y))
  }

  function selectFromPointer(index, item, mouse) {
    if (!pointerGate.moved(item, mouse)) return
    if (!root.rowSelectable(index)) return
    if (root.selectedIndex !== index) resetWheel()
    root.cursorActive = true
    // Hover changes highlighting, not the model's center. Rebinding the row
    // beneath the pointer recursively generated more hover selection events.
    root.pointerSelecting = true
    root.selectedIndex = index
    root.pointerSelecting = false
  }

  Process {
    id: providerProc
    property string menuId: ""
    property string providerKey: ""
    property string collected: ""
    property int revision: 0
    stdout: SplitParser {
      onRead: function(data) { providerProc.collected += data + "\n" }
    }
    onExited: {
      if (providerProc.revision === root.providerRevision) {
        root.mergeProviderRows(providerProc.collected, providerProc.menuId, providerProc.providerKey)
        if (root.filterText.trim()) root.loadProvidersForSearch()
      }
      root.startNextProvider()
    }
  }

  Process {
    id: selectionProc
    property int serial: 0
    property string changeKey: ""
    property var selected: []
    property var queue: []
    property string collected: ""

    function requestedSelection() {
      for (var i = queue.length - 1; i >= 0; i--) {
        if (queue[i].key === root.dmenuChangeKey) return queue[i].selected
      }
      if (running && changeKey === root.dmenuChangeKey) return selected
      return root.dmenuSelected
    }

    function enqueue(values) {
      var selected = MenuModel.dmenuSelections(root.dmenuOptions, values, true)
      queue = queue.concat([{
        serial: root.requestSerial, key: root.dmenuChangeKey, selected: selected,
        command: root.dmenuOnChange.concat([JSON.stringify(selected)])
      }])
      if (!running) startNext()
    }

    function startNext() {
      if (queue.length === 0) return
      var change = queue[0]
      queue = queue.slice(1)
      serial = change.serial
      changeKey = change.key
      selected = change.selected
      collected = ""
      command = change.command
      running = true
    }

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: selectionProc.collected = text
    }
    onExited: function(exitCode) {
      if (changeKey === root.dmenuChangeKey && root.dmenuActive && root.dmenuOnChange.length > 0) {
        if (exitCode === 0) {
          var applied = selected
          if (collected.trim()) {
            try { applied = JSON.parse(collected) } catch (error) { applied = root.dmenuSelected }
          }
          if (Array.isArray(applied))
            root.dmenuSelected = MenuModel.dmenuSelections(root.dmenuOptions, applied, true)
          root.dmenuSaved = root.dmenuSelected
        } else {
          root.dmenuSelected = root.dmenuSaved
        }
        root.updateDmenuChecks()
      }
      startNext()
    }
  }

  Process {
    id: resultProc
    onExited: {
      if (root.applySerial === root.requestSerial)
        root.opened = false
    }
  }

  // Keep keybinding records warm in memory so SUPER+K opens on the first frame
  // with no subprocess in the open path. Preloaded once after startup settles
  // and refreshed on Hyprland config/layout changes or language switches.
  Process {
    id: keybindingsProc
    property string collected: ""
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: keybindingsProc.collected = text
    }
    onExited: function(exitCode, exitStatus) {
      if (exitCode === 0 && exitStatus === 0 && keybindingsProc.collected.length > 0) {
        var firstLoad = !root.keybindingsLoaded
        if (keybindingsProc.collected !== root.keybindingsRaw) {
          var parsed = MenuModel.parseKeybindingsRecords(keybindingsProc.collected)
          root.keybindingsRaw = keybindingsProc.collected
          root.keybindingsEntries = parsed.entries
          root.keybindingsOptions = parsed.options
          root.keybindingsLoaded = true
          if (root.opened && root.mode === "keybindings") {
            if (firstLoad) {
              panel.cardTop = -1
              panel.maxRowsHeight = -1
            }
            root.dmenuOptions = root.keybindingsOptions
            root.rebuildDisplay()
          }
        } else if (firstLoad) {
          root.keybindingsLoaded = true
        }
      }
      if (root.keybindingsRefreshPending) Qt.callLater(function() { root.refreshKeybindings() })
    }
  }

  Timer {
    id: keybindingsPreloadTimer
    interval: 1000
    repeat: false
    running: true
    onTriggered: root.refreshKeybindings()
  }

  Timer {
    id: keybindingsRefreshTimer
    interval: 250
    repeat: false
    onTriggered: root.refreshKeybindings()
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (!event || !event.name) return
      var name = String(event.name)
      if (name === "configreloaded" || name.indexOf("activelayout") !== -1)
        keybindingsRefreshTimer.restart()
    }
  }

  PointerMoveGate {
    id: pointerGate
    referenceItem: card
    threshold: Style.space(4)
  }

  Connections {
    target: root.appLibrary
    function onAppsChanged() {
      if (root.providersLoaded["apps"]) root.mergeAppRows()
    }
    function onRemovalNeedsTerminal() {
      if (root.opened) root.cancel()
    }
  }

  // The JSONC sources are watched so live edits to the default file (or the
  // user extension at ~/.config/omarchy/extensions/omarchy-menu.jsonc) take
  // effect without restarting the shell.
  FileView {
    id: defaultMenuFile
    path: root.defaultMenuPath
    watchChanges: true
    printErrors: false
    onLoaded: { root.defaultMenuItems = MenuModel.keepMenuRows(root.defaultMenuItems, text(), true); root.defaultMenuSettled = true; root.rebuildItemsFromSources() }
    // A user file that loaded first held its evaluation for this one.
    onLoadFailed: { root.defaultMenuSettled = true; if (root.userMenuSettled) root.evaluateGuards() }
    onFileChanged: reload()
  }

  FileView {
    id: userMenuFile
    path: root.userMenuPath
    watchChanges: true
    printErrors: false
    onLoaded: { root.userMenuItems = MenuModel.keepMenuRows(root.userMenuItems, text(), false); root.userMenuSettled = true; root.rebuildItemsFromSources() }
    onLoadFailed: { root.userMenuItems = []; root.userMenuSettled = true; root.rebuildItemsFromSources() }
    onFileChanged: reload()
  }

  // The language choice and its catalog are watched the same way, so
  // picking a language under Setup retitles the menu with no shell restart.
  FileView {
    id: languageFile
    path: root.languagePath
    watchChanges: true
    printErrors: false
    onLoaded: root.setLanguage(text())
    onLoadFailed: root.setLanguage("")
    onFileChanged: reload()
  }

  FileView {
    id: menuCatalogFile
    path: root.omarchyPath + "/default/i18n/" + root.language + "/menu.json"
    watchChanges: true
    printErrors: false
    onLoaded: { root.menuCatalog = root.parseCatalog(text()); root.rebuildItemsFromSources(true) }
    onLoadFailed: { root.menuCatalog = ({}); root.rebuildItemsFromSources(true) }
    onFileChanged: reload()
  }

  // ---------------------------------------------------------------- guards
  //
  // `when:` (visibility) and `checked:` (✓ marker) are bash expressions the
  // shell wasn't allowed to evaluate before the perf rewrite. Now the shell
  // batches them into one bash subprocess per (re)load so the open path
  // never has to wait on them.

  property var whenResults: ({})       // id → true|false (allow visibility)
  property var checkedResults: ({})    // id → true|false (show ✓)
  property var disabledResults: ({})   // id → true|false (dim, skip cursor)
  property bool guardsPending: false

  function evaluateGuards() {
    // Process ignores a command change while it is running, and `collected`
    // belongs to the run in flight, so a second evaluation cannot overwrite
    // the first: it would throw away the lines already read and never start.
    // The surviving tail then lands as the whole answer, and every id lost
    // with it goes back to showing, since a `when:` only hides on an explicit
    // false. Wait for the run in flight and evaluate once it lands instead.
    if (guardProc.running) {
      root.guardsPending = true
      return
    }
    root.guardsPending = false

    var script = MenuModel.guardScript(root.items)
    if (!script) {
      root.whenResults = ({})
      root.checkedResults = ({})
      root.disabledResults = ({})
      return
    }
    guardProc.collected = ""
    guardProc.command = ["bash", "-lc", script]
    guardProc.running = true
  }

  Process {
    id: guardProc
    property string collected: ""
    stdout: SplitParser {
      onRead: function(data) { guardProc.collected += data + "\n" }
    }
    onExited: function(exitCode, exitStatus) {
      // A batch that was killed rather than finished has only told us about
      // the rows it reached, and a row whose `when:` went unanswered shows.
      // Keep the last complete set rather than let a half-read one through.
      // A signal leaves the exit code at 0, so the status is what tells us.
      if (exitCode !== 0 || exitStatus !== 0) {
        if (root.guardsPending) Qt.callLater(function() { root.evaluateGuards() })
        return
      }

      var nextWhen = ({})
      var nextChecked = ({})
      var nextDisabled = ({})
      var lines = guardProc.collected.split("\n")
      for (var i = 0; i < lines.length; i++) {
        var line = lines[i].trim()
        if (!line) continue
        var colon = line.lastIndexOf(":")
        if (colon < 0) continue
        var value = line.substring(colon + 1) === "1"
        var rest = line.substring(0, colon)
        var tagAt = rest.lastIndexOf(":")
        if (tagAt < 0) continue
        var id = rest.substring(0, tagAt)
        var tag = rest.substring(tagAt + 1)
        if (tag === "w") nextWhen[id] = value
        else if (tag === "c") nextChecked[id] = value
        else if (tag === "d") nextDisabled[id] = value
      }
      root.whenResults = nextWhen
      root.checkedResults = nextChecked
      root.disabledResults = nextDisabled
      if (root.opened) root.rebuildDisplay()
      // Run the evaluation that had to stand aside. Deferred by a turn so the
      // process is settled before its command is set again.
      if (root.guardsPending) Qt.callLater(function() { root.evaluateGuards() })
    }
  }
  OverlayWindow {
    id: panel
    shown: root.opened && root.rowsLoaded
    WlrLayershell.namespace: "omarchy-menu"

    // The card opens centered exactly as always. The first search keystroke
    // or submenu move freezes the top line where it currently sits — from
    // then on the card grows and shrinks downward instead of re-centering
    // on every resize, which made the menu jump around. The rows height is
    // frozen at the same moment, so the starting menu also caps how tall the
    // card may grow from there. Closing or changing screens unfreezes both.
    property int cardTop: -1
    property int maxRowsHeight: -1
    readonly property int scannerMargin: Math.min(Style.space(150), Math.max(Style.gapsOut, width * 0.075))
    readonly property int centeredTop: Math.max(Style.gapsOut, Math.round((height - root.cardHeight) / 2))
    readonly property int effectiveCardTop: cardTop >= 0 ? cardTop : centeredTop
    function freezeCardTop() {
      if (root.mode === "keybindings" && !root.keybindingsLoaded) return
      if (shown && cardTop < 0) {
        cardTop = effectiveCardTop
        maxRowsHeight = root.visibleRowsHeight
      }
    }
    onShownChanged: if (!shown) { cardTop = -1; maxRowsHeight = -1 }
    onTargetScreenChanged: { cardTop = -1; maxRowsHeight = -1 }

    Rectangle {
      anchors.fill: parent
      color: root.scrim
      opacity: root.wheelActive ? root.wheelIntro : 1
    }

    // Atmospheric chrome exists only in this temporary menu window. Nothing
    // gets painted on the wallpaper or spawned as a persistent desktop HUD.
    Item {
      anchors.fill: parent
      visible: root.wheelActive
      opacity: root.wheelIntro
      Canvas {
        anchors.fill: parent
        onPaint: {
          var ctx = getContext("2d")
          ctx.clearRect(0, 0, width, height)
          var fogX = root.mirroredBindings ? width * 0.73 : width * 0.27
          var fog = ctx.createRadialGradient(fogX, height * 0.49, width * 0.08, fogX, height * 0.49, width * 0.9)
          fog.addColorStop(0, "rgba(4, 10, 14, 0.68)")
          fog.addColorStop(1, "rgba(4, 10, 14, 0.06)")
          ctx.fillStyle = fog
          ctx.fillRect(0, 0, width, height)
        }
      }
      Rectangle { width: parent.width; height: 1; y: parent.height * 0.13; color: root.border; opacity: 0.3 }
      Rectangle { width: parent.width; height: 1; y: parent.height * 0.87; color: root.border; opacity: 0.3 }
      Rectangle { width: 2; height: parent.height * 0.74; x: parent.width * (root.mirroredBindings ? 0.28 : 0.72); y: parent.height * 0.13; color: root.border; opacity: 0.2; visible: panel.width > Style.space(920) }

      Column {
        width: Math.min(Style.space(360), parent.width * 0.23)
        x: root.mirroredBindings ? panel.scannerMargin : parent.width * 0.76
        y: card.y + root.contentMargin
        spacing: root.contentSpacing
        visible: panel.width > Style.space(1100)
        Item {
          width: parent.width
          height: root.headerHeight
          Text { anchors.top: parent.top; width: parent.width; text: "// NEURAL LINK  /  ACTIVE"; color: root.border; font.family: root.scannerFont; font.pixelSize: Style.font.body; elide: Text.ElideRight }
          Text { anchors.verticalCenter: parent.verticalCenter; width: parent.width; text: root.mirroredBindings ? "KEYBINDINGS INDEX" : root.appScanner ? "APPLICATION INDEX" : "COMMAND DIRECTORY"; color: root.foreground; font.family: root.scannerFont; font.pixelSize: Style.font.display; font.bold: true; elide: Text.ElideRight }
        }
        Text { width: parent.width; text: "ENTRIES   " + displayModel.count; color: root.foreground; opacity: 0.78; font.family: root.scannerFont; font.pixelSize: Style.font.bodySmall }
        Text { width: parent.width; text: "TARGET    " + (root.cursorActive ? (root.selectedIndex + 1) : "—"); color: root.selectedText; font.family: root.scannerFont; font.pixelSize: Style.font.bodySmall }
        Text { width: parent.width; text: "SCROLL / TYPE / EXECUTE"; color: root.foreground; opacity: 0.58; font.family: root.scannerFont; font.pixelSize: Style.font.bodySmall; elide: Text.ElideRight }
      }
    }

    MouseArea {
      anchors.fill: parent
      onClicked: root.cancel()
    }

    BorderSurface {
      id: card
      width: root.cardWidth
      height: Math.min(root.cardHeight, panel.height - Style.gapsOut - panel.effectiveCardTop)
      radius: root.scannerActive || root.dmenuActive ? 0 : root.cornerRadius
      x: root.scannerActive ? panel.scannerMargin : root.mirroredBindings ? panel.width - panel.scannerMargin - width : Math.round((panel.width - width) / 2)
      y: panel.effectiveCardTop
      color: root.wheelActive ? "transparent" : root.background
      opacity: root.wheelActive ? root.wheelIntro : 1
      borderSpec: root.wheelActive ? Border.none() : root.dmenuActive ? root.selectedBorderSpec : root.borderSpec
      padding: root.contentMargin

      SequentialAnimation {
        id: scanIntro
        NumberAnimation { target: root; property: "wheelIntro"; from: 0; to: 1; duration: 120; easing.type: Easing.OutCubic }
      }

      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.BackButton
        onClicked: function(mouse) {
          if (!root.deleteConfirmOpen && (mouse.button === Qt.RightButton || mouse.button === Qt.BackButton)) {
            root.goBack()
          }
        }
      }

      Item {
        id: keyCatcher
        anchors.fill: parent
        z: root.deleteConfirmOpen ? 20 : 0

        // Focus is on filterInput, which forwards every key here first.
        Keys.onReleased: function(event) {
          if (event.key === Qt.Key_Alt) root.altHeld = false
        }

        Keys.onPressed: function(event) {
          root.altHeld = event.key === Qt.Key_Alt || (event.modifiers & Qt.AltModifier) !== 0

          if (root.deleteConfirmOpen) {
            // Swallow the rest too, or it would type into the search line behind the dialog.
            deleteConfirm.handleKey(event)
            event.accepted = true
            return
          }

          if (event.key === Qt.Key_Delete) {
            root.requestDeleteSelected()
            event.accepted = true
          } else if (event.key === Qt.Key_Escape) {
            if (root.filterText) root.setFilter("")
            else root.cancel()
            event.accepted = true
          } else if (Util.editsFilter(event, root.filterText)) {
            root.setFilter(Util.editedFilter(event, root.filterText))
            event.accepted = true
          } else if ((event.key === Qt.Key_Backspace || Util.readingKey(event) === Qt.Key_Left) && !root.filterText) {
            root.goBack()
            event.accepted = true
          } else if (event.key === Qt.Key_Up) {
            root.select(-1)
            event.accepted = true
          } else if (event.key === Qt.Key_Down) {
            root.select(1)
            event.accepted = true
          } else if (event.key === Qt.Key_PageUp) {
            root.select(-6)
            event.accepted = true
          } else if (event.key === Qt.Key_PageDown) {
            root.select(6)
            event.accepted = true
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter || Util.readingKey(event) === Qt.Key_Right) {
            if (root.dmenuActive) {
              if (root.mode === "input") root.applyDmenuSelection(root.filterText)
              else if (displayModel.count > 0) root.activateIndex(root.cursorActive ? root.selectedIndex : 0)
            } else if (root.cursorActive) root.activateIndex(root.selectedIndex)
            else root.settleCursor()
            event.accepted = true
          }
        }

        ConfirmDialog {
          id: deleteConfirm

          anchors.fill: parent
          opened: root.deleteConfirmOpen
          z: 10
          message: Commons.I18n.t("common.uninstallConfirm").arg((root.deleteTarget && root.deleteTarget.label) || "")
          confirmText: Commons.I18n.t("common.uninstall")
          background: root.background
          foreground: root.foreground
          scrim: root.scrim
          selectedBackground: root.selectedBackground
          selectedText: root.selectedText
          fontFamily: root.fontFamily
          cornerRadius: root.cornerRadius
          onCanceled: root.cancelDelete()
          onConfirmed: root.confirmDelete()
        }
      }

      Column {
        id: cardBody
        anchors.fill: parent
        anchors.topMargin: card.contentTopInset
        anchors.rightMargin: card.contentRightInset
        anchors.bottomMargin: card.contentBottomInset
        anchors.leftMargin: card.contentLeftInset
        spacing: root.contentSpacing

        Rectangle {
          width: parent.width
          height: root.headerHeight
           radius: root.scannerActive || root.dmenuActive ? 0 : root.cornerRadius
          color: "transparent"

          Text {
            textFormat: Text.PlainText
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
             text: root.scannerActive ? "// CYBERDECK.OS  /  " + root.activeMenu.toUpperCase() : root.mirroredBindings ? "// CYBERDECK.OS  /  KEYBINDINGS" : "// CYBERDECK.OS  /  DATA LINK"
             visible: root.scannerActive || root.dmenuActive
            color: root.selectedBorder
            opacity: 0.84
            font.family: root.scannerFont
             font.pixelSize: Style.font.bodySmall
             horizontalAlignment: root.mirroredBindings ? Text.AlignRight : Text.AlignLeft
            elide: Text.ElideRight
          }

          Text {
            textFormat: Text.PlainText
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
             text: root.scannerActive
               ? (root.item(root.activeMenu) ? (root.item(root.activeMenu).title || root.item(root.activeMenu).label).toUpperCase() : "COMMANDS")
               : (root.dmenuActive ? root.dmenuPrompt.toUpperCase() : (root.filterText || ((root.item(root.activeMenu) ? (root.item(root.activeMenu).title || root.item(root.activeMenu).label) : "Go") + "…")))
             color: root.scannerActive || root.dmenuActive ? root.selectedText : root.foreground
            opacity: root.scannerActive || root.dmenuActive || root.filterText ? 1 : 0.58
             font.family: root.scannerActive || root.dmenuActive ? root.scannerFont : root.fontFamily
             font.pixelSize: root.scannerActive || root.dmenuActive ? Style.font.display : Style.font.heading
             font.bold: root.scannerActive || root.dmenuActive
             horizontalAlignment: root.mirroredBindings ? Text.AlignRight : Text.AlignLeft
            elide: Text.ElideRight
          }

          FilterInput {
            id: filterInput
            keyHandler: keyCatcher
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            readOnly: root.deleteConfirmOpen
            color: root.foreground
            font.family: root.scannerFont
            font.pixelSize: Style.font.bodySmall
            horizontalAlignment: root.mirroredBindings ? Text.AlignRight : Text.AlignLeft
            onTextChanged: if (text !== root.filterText) root.setFilter(text)
          }

          Text {
            textFormat: Text.PlainText
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
             text: "› " + (root.filterText ? root.filterText.toUpperCase() + " ▌" : (root.mode === "input" ? "TYPE INPUT" : "TYPE TO SEARCH"))
             visible: !root.filterText && !filterInput.preeditText
            color: root.filterText ? root.foreground : root.border
            opacity: root.filterText ? 0.95 : 0.54
            font.family: root.scannerFont
             font.pixelSize: Style.font.bodySmall
             horizontalAlignment: root.mirroredBindings ? Text.AlignRight : Text.AlignLeft
            elide: Text.ElideRight
          }
        }

        Item {
          width: parent.width
          height: root.visibleRowsHeight

          ListView {
            id: resultList
            anchors.fill: parent
            model: root.wheelActive ? scannerModel : displayModel
            clip: true
            interactive: !root.wheelActive
            spacing: root.rowSpacing
            boundsBehavior: Flickable.StopAtBounds
            // ListView resets contentY when its model switches, even between
            // two wheel routes. Correct that reset in the same turn, and do
            // the same when the layer-shell surface gains its real height.
            onContentYChanged: if (root.wheelActive) root.centerWheelView()
            onContentHeightChanged: if (root.wheelActive) root.centerWheelView()
            onHeightChanged: if (root.wheelActive) root.centerWheelView()
            onModelChanged: if (root.wheelActive) root.centerWheelView()

            header: Item {
              width: resultList.width
              height: 0
            }
            footer: Item {
              width: resultList.width
              height: 0
            }
            onMovementEnded: if (!root.wheelActive) root.revealCursor()

            section.property: root.wheelActive ? "" : "section"
            section.criteria: ViewSection.FullString
            section.delegate: Item {
              required property string section

              width: ListView.view.width
              height: section === "drilldown" ? root.dividerHeight : 0
              visible: section === "drilldown"

              Text {
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: "// EXTENDED RESULTS"
                color: root.selectedText
                opacity: 0.66
                font.family: root.scannerFont
                font.pixelSize: Style.font.bodySmall
              }
            }

            delegate: Item {
              id: row
              required property int index
              required property int sourceIndex
              required property string itemId
              required property string kind
              required property string icon
              required property string iconFont
              required property string appIcon
              required property string appId
              required property string label
              required property string target
              required property string detail
              required property string path
              required property string action
              required property int childCount
              required property bool disabled

              readonly property bool hasCursor: !root.replacingRows && root.cursorActive && row.sourceIndex >= 0 && row.sourceIndex === root.selectedIndex
              readonly property bool isApp: row.kind === "app"
              readonly property bool hasIcon: row.icon.length > 0 || row.isApp
              readonly property bool scannerRow: root.wheelActive && row.sourceIndex >= 0
              readonly property bool mirroredRow: root.mirroredBindings && row.sourceIndex >= 0
              readonly property bool hudRow: row.scannerRow || (root.dmenuActive && row.sourceIndex >= 0)
              readonly property real edgeOpacity: {
                if (resultList.contentHeight <= resultList.height) return 1
                var centreY = row.y + rowFrame.y + row.height / 2 - resultList.contentY
                var fade = Math.min(Style.space(48), resultList.height / 2)
                return Math.max(0, Math.min(1, centreY / fade, (resultList.height - centreY) / fade))
              }

              opacity: row.disabled ? 0.4 : 1
              // The entry standing in for this row while Alt is held.
              readonly property var altVariant: root.altHeld && row.kind === "action" ? root.altVariantFor(row.itemId) : null
               // ListView controls the delegate's x/y. Move its inner frame and
               // pointer target together; the two extra slots buffer the fold.
               width: ListView.view.width
               height: root.wheelActive ? root.baseRowHeight : root.rowHeightForDetail(row.itemId, row.detail)
              onHasCursorChanged: if (hudRow) scannerFrame.requestPaint()

              BorderSurface {
                id: rowFrame
                 width: row.scannerRow ? Math.min(root.mirroredBindings ? row.width - Style.space(122) : Style.space(510), Math.max(Style.space(180), row.width - Style.space(root.mirroredBindings ? 122 : 110))) : row.width
                 height: row.height
                 // Shift the same-sized frames along the curve as their actual
                 // rows travel vertically, rather than replacing only text.
                 x: row.scannerRow ? (row.mirroredRow ? row.width - width - Style.space(5) : Style.space(5)) + (row.mirroredRow ? -1 : 1) * Math.round(Math.min(root.wheelCurveDepth, Math.max(0, row.width - width - Style.space(12))) * Math.pow(Math.min(1, Math.abs((row.index - 5 + root.wheelOffset) / 4)), 1.35)) : 0
                 y: row.scannerRow ? root.wheelOffset * (row.height + root.rowSpacing) : 0
                  opacity: row.edgeOpacity * (row.scannerRow ? Math.max(0.42, 1 - Math.pow(Math.abs((row.index - 5 + root.wheelOffset) / 4), 2) * 0.58) : 1)
                radius: row.hudRow ? 0 : root.cornerRadius
                color: row.hudRow ? "transparent" : (row.hasCursor ? root.selectedBackground : "transparent")
                borderSpec: row.hudRow ? Border.none() : (row.hasCursor ? root.selectedBorderSpec : Border.none())

              Canvas {
                id: scannerFrame
                anchors.fill: parent
                 visible: row.hudRow
                onWidthChanged: requestPaint()
                onHeightChanged: requestPaint()
                onPaint: {
                  var ctx = getContext("2d")
                  ctx.clearRect(0, 0, width, height)
                  var badge = Math.min(height - 12, Style.space(30))
                  var badgeY = (height - badge) / 2
                  var left = Style.space(49)
                  var inset = Style.space(5)
                  var corner = Style.space(6)
                  ctx.fillStyle = "rgba(12, 16, 21, 0.56)"
                   var badgeX = row.mirroredRow ? width - badge - 1 : 1
                   ctx.fillRect(badgeX, badgeY, badge, badge)
                   ctx.save()
                   ctx.strokeStyle = row.hasCursor ? String(root.selectedBorder) : String(root.selectedText)
                   ctx.shadowColor = ctx.strokeStyle
                   ctx.shadowBlur = row.hasCursor ? 12 : 7
                    ctx.globalAlpha = row.hasCursor ? 1 : 0.96
                     ctx.lineWidth = row.hasCursor ? 1.6 : 1.1
                     ctx.strokeRect(badgeX + 2, badgeY + 2, badge - 4, badge - 4)
                     // Just enough extra weight to suggest direction without
                     // making either corner look like a solid bracket.
                     var heavy = row.hasCursor ? 2.4 : 1.9
                     ctx.fillStyle = ctx.strokeStyle
                     ctx.fillRect(row.mirroredRow ? badgeX + badge - 2 - heavy : badgeX + 2,
                                  badgeY + 2, heavy, badge - 4)
                     ctx.fillRect(badgeX + 2, row.mirroredRow ? badgeY + 2 : badgeY + badge - 2 - heavy,
                                  badge - 4, heavy)
                   ctx.restore()
                  ctx.beginPath()
                   if (row.mirroredRow) {
                     ctx.moveTo(width - left, 4)
                     ctx.lineTo(corner + 4, 4)
                     ctx.lineTo(4, corner + 4)
                     ctx.lineTo(4, height - 4)
                     ctx.lineTo(width - left - inset, height - 4)
                     ctx.lineTo(width - left - inset, height - Style.space(18))
                     ctx.lineTo(width - left, height - Style.space(23))
                   } else {
                     ctx.moveTo(left, 4)
                     ctx.lineTo(width - corner - 4, 4)
                     ctx.lineTo(width - 4, corner + 4)
                     ctx.lineTo(width - 4, height - 4)
                     ctx.lineTo(left + inset, height - 4)
                     ctx.lineTo(left + inset, height - Style.space(18))
                     ctx.lineTo(left, height - Style.space(23))
                   }
                  ctx.closePath()
                  ctx.globalAlpha = 1
                  ctx.fillStyle = row.hasCursor ? "rgba(40, 15, 23, 0.91)" : "rgba(8, 14, 18, 0.81)"
                  ctx.fill()
                   ctx.save()
                   ctx.strokeStyle = row.hasCursor ? String(root.selectedBorder) : String(root.selectedText)
                   ctx.shadowColor = ctx.strokeStyle
                   ctx.shadowBlur = row.hasCursor ? 14 : 8
                   ctx.lineWidth = row.hasCursor ? 2 : 1.2
                    ctx.globalAlpha = row.hasCursor ? 1 : 0.96
                   ctx.stroke()
                   ctx.restore()
                   if (row.hasCursor) {
                    ctx.fillStyle = String(root.selectedBorder)
                     ctx.fillRect(row.mirroredRow ? width - left - Style.space(4) : left + 1, 3, Style.space(3), height - 6)
                  }
                }
              }

               Text {
                  visible: row.hudRow
                 text: (row.sourceIndex + 1 < 10 ? "0" : "") + (row.sourceIndex + 1)
                 color: root.selectedText
                 opacity: row.hasCursor ? 1 : 0.83
                font.family: root.scannerFont
                font.pixelSize: Style.font.body
                font.bold: row.hasCursor
                 x: row.mirroredRow ? parent.width - width - Style.space(4) : Style.space(4)
                width: Style.space(25)
                horizontalAlignment: Text.AlignHCenter
                anchors.verticalCenter: parent.verticalCenter
               }

               Text {
                 visible: row.scannerRow && row.sourceIndex === root.drilldownStart
                 x: row.mirroredRow ? parent.width - width - Style.space(55) : Style.space(49)
                 y: -Style.space(11)
                 text: "// EXTENDED RESULTS"
                 color: root.selectedText
                 opacity: 0.82
                 font.family: root.scannerFont
                 font.pixelSize: Style.font.bodySmall
               }

              Rectangle {
                visible: false
                width: Style.space(4)
                height: parent.height - Style.space(18)
                radius: Math.min(root.cornerRadius, Style.space(4))
                color: root.selectedBackground
                anchors.left: parent.left
                anchors.leftMargin: row.scannerRow ? Style.space(61) : root.rowReservedBorderLeft + Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
              }

              Text {
                id: iconText
                textFormat: Text.PlainText
                visible: row.hasIcon && !row.isApp
                readonly property string glyphFont: row.altVariant ? row.altVariant.iconFont : row.iconFont
                text: row.altVariant ? row.altVariant.icon : row.icon
                 color: row.hasCursor || row.hudRow ? root.selectedText : root.foreground
                font.family: glyphFont.length > 0 ? glyphFont : root.fontFamily
                 font.pixelSize: row.hudRow ? Style.font.iconLarge + Style.space(6) : Style.font.iconLarge
                width: Style.space(36)
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignVCenter
                 x: row.mirroredRow ? parent.width - width - Style.space(61) : row.hudRow ? Style.space(61) : root.rowReservedBorderLeft + Style.space(8)
                 anchors.verticalCenter: parent.verticalCenter
                // Nerd Font icons overhang their advance to the right, so centre
                // the ink instead, measured large as OpticalGlyph does.
                TextMetrics {
                  id: iconMetrics
                  font.family: iconText.font.family
                  font.pixelSize: iconText.font.pixelSize * 100
                  text: iconText.text
                }
                transform: Translate {
                  x: Math.round((iconMetrics.advanceWidth / 2 - (iconMetrics.tightBoundingRect.x + iconMetrics.tightBoundingRect.width / 2)) / 100)
                }
              }

              Image {
                id: appIconImage
                visible: row.isApp
                 width: row.hudRow ? Style.font.iconLarge + Style.space(5) : Style.font.iconLarge
                 height: width
                fillMode: Image.PreserveAspectFit
                // Decode at physical pixels — a logical-size decode leaves
                // PNG icons upscaled and blurry on HiDPI displays.
                sourceSize.width: width * Screen.devicePixelRatio
                sourceSize.height: height * Screen.devicePixelRatio
                source: row.isApp && root.appLibrary ? root.appLibrary.iconSource(row.appIcon) : ""
                asynchronous: true
                 x: row.mirroredRow ? parent.width - Style.space(61) - (Style.space(36) + width) / 2 : row.hudRow ? Style.space(61) + (Style.space(36) - width) / 2 : root.rowReservedBorderLeft + Style.space(8) + (Style.space(36) - width) / 2
                 anchors.verticalCenter: parent.verticalCenter
              }

              HoverHandler { id: rowHover }

              Column {
                id: contentColumn
                 anchors.left: row.mirroredRow ? parent.left : row.hasIcon ? iconText.right : parent.left
                 anchors.leftMargin: row.mirroredRow ? Style.space(18) : row.hasIcon ? Style.space(6) : (row.hudRow ? Style.space(71) : root.rowReservedBorderLeft + Style.space(18))
                 anchors.right: row.mirroredRow ? (row.hasIcon ? iconText.left : parent.right) : trail.left
                 anchors.rightMargin: row.mirroredRow ? (row.hasIcon ? Style.space(6) : Style.space(72)) : Style.space(6)
                anchors.verticalCenter: parent.verticalCenter
                 spacing: row.scannerRow && !row.mirroredRow ? 0 : Style.space(3)

                Text {
                  id: labelText
                  textFormat: Text.PlainText
                  width: parent.width
                  text: row.altVariant ? root.labelFor(row.altVariant) : row.label
                   color: row.scannerRow ? root.foreground : row.hasCursor || row.hudRow ? root.selectedText : root.foreground
                   font.family: row.hudRow ? root.scannerFont : root.fontFamily
                   font.pixelSize: row.scannerRow && root.appScanner ? Style.font.heading + 2 : Style.font.heading
                  font.weight: Font.Medium
                  elide: Text.ElideRight
                }

                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                   text: (Commons.I18n.rightToLeft && row.kind !== "dmenu" ? row.detail.replace(/ › /g, " ‹ ") : row.detail) || (row.kind === "app" ? "READY" : ((row.kind === "menu" || row.kind === "link") ? "OPEN SUBSYSTEM" : "EXECUTE COMMAND"))
                   visible: (row.scannerRow && !row.mirroredRow) || root.showsDetail(row.itemId, row.detail)
                   color: row.hasCursor || row.hudRow ? root.selectedText : root.foreground
                  opacity: row.scannerRow ? 0.72 : 0.52
                   font.family: row.hudRow ? root.scannerFont : root.fontFamily
                   font.pixelSize: row.scannerRow && root.appScanner ? Style.font.bodySmall + 1 : Style.font.bodySmall
                  elide: Text.ElideRight
                }
              }

              Row {
                id: trail
                width: row.scannerRow ? Math.max(Style.space(38), implicitWidth) : Style.space(14)
                anchors.right: parent.right
                anchors.rightMargin: root.rowReservedBorderRight + Style.space(row.scannerRow ? 12 : 8)
                 anchors.verticalCenter: parent.verticalCenter
                spacing: row.scannerRow ? Style.space(7) : 0

                Text {
                  textFormat: Text.PlainText
                  visible: row.scannerRow && row.childCount > 0
                  text: row.childCount
                  color: root.foreground
                  opacity: 0.45
                  font.family: row.scannerRow ? root.scannerFont : root.fontFamily
                  font.pixelSize: Style.font.body
                  anchors.verticalCenter: parent.verticalCenter
                }

                Text {
                  textFormat: Text.PlainText
                  text: row.kind === "menu" || row.kind === "link" ? (Commons.I18n.rightToLeft ? "‹" : "›") : ""
                  color: row.hasCursor ? root.selectedText : root.foreground
                  opacity: row.kind === "menu" || row.kind === "link" ? 0.36 : 0
                  font.family: row.scannerRow ? root.scannerFont : root.fontFamily
                  font.pixelSize: Style.font.heading
                  font.weight: Font.Normal
                  anchors.verticalCenter: parent.verticalCenter
                }
              }

              MouseArea {
                id: mouseArea
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: row.disabled ? Qt.ArrowCursor : Qt.PointingHandCursor
                enabled: row.sourceIndex >= 0
                onPositionChanged: function(mouse) {
                  root.selectFromPointer(row.sourceIndex, rowFrame, mouse)
                }
                 onClicked: function(mouse) {
                   if (row.disabled) return
                   root.altHeld = (mouse.modifiers & Qt.AltModifier) !== 0
                   root.resetWheel()
                  var pickedIndex = row.sourceIndex
                  root.cursorActive = true
                  root.selectedIndex = pickedIndex
                  root.activateIndex(pickedIndex, true)
                }
              }
              }
            }

            MouseArea {
              anchors.fill: parent
              acceptedButtons: Qt.NoButton
              onWheel: function(wheel) {
                if (!root.wheelActive) return
                if (!wheel.angleDelta.y && !wheel.pixelDelta.y) return
                root.wheelInput = MenuInteraction.wheelStep(wheel.angleDelta.y, wheel.pixelDelta.y, root.wheelInput)
                if (root.wheelInput.step) root.select(root.wheelInput.step)
                wheel.accepted = true
              }
            }
          }

          // Fade the row artwork itself; never paint bounded background
          // rectangles over the desktop at the viewport edges.

          Column {
            anchors.centerIn: parent
            spacing: Style.space(8)
            visible: displayModel.count === 0 && root.mode !== "input" && !(root.mode === "keybindings" && keybindingsProc.running && !root.keybindingsLoaded)

            Text {
              text: "󰈉"
              color: root.selectedText
              opacity: 0.8
              font.family: root.fontFamily
              font.pixelSize: Style.font.displayLarge
              horizontalAlignment: Text.AlignHCenter
              width: Style.space(320)
            }

            Text {
              textFormat: Text.PlainText
              text: root.filterText ? Commons.I18n.t("common.noMatchesFor").arg(root.filterText) : Commons.I18n.t("menu.nothingHere")
              color: root.foreground
              opacity: 0.7
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              horizontalAlignment: Text.AlignHCenter
              width: Style.space(320)
            }
          }
        }

        Item {
          width: parent.width
          height: root.scannerFooterHeight

          Text {
             visible: root.wheelActive
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
             text: "[ TYPE ] SEARCH     [ ↑ ↓ / SCROLL ] NAVIGATE     [ ENTER ] EXECUTE     [ ESC ] CLOSE"
            textFormat: Text.PlainText
            color: root.foreground
            opacity: 0.68
            font.family: root.scannerFont
            font.pixelSize: Style.font.bodySmall
             elide: Text.ElideRight
             horizontalAlignment: root.mirroredBindings ? Text.AlignRight : Text.AlignLeft
          }
        }
      }
    }
  }
}
