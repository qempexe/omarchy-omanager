import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import "js/Model.js" as Model
import "js/Theme.js" as Theme
import "core"

// Shared brain of Omanager (one instance for the whole shell).
//   * downloads and caches the plugin catalog (curl, https only)
//   * reads installed plugins from `omarchy plugin list --json`
//   * runs install / update / enable / disable / remove, one at a time,
//     as argument arrays (never through a shell)
// Every helper runs through Run (core/Run.qml): a time limit, and a size limit on
// what it prints, so a stuck or chatty command can never hang or flood the shell.
//   * remembers bookmarks and the last visit
Item {
    id: root

    property var shell: null
    property var manifest: null

    readonly property string pluginId: "io.github.qempexe.omanager"

    property string stateDir: (Quickshell.env("XDG_STATE_HOME")
        || Quickshell.env("HOME") + "/.local/state") + "/omarchy-omanager"
    readonly property string cachePath: stateDir + "/catalog.json"
    readonly property string statePath: stateDir + "/state.json"

    // ---- configuration pushed by the bar widget ---------------------------
    property var config: ({
        catalogUrl: "https://plugins.omarchy.org/catalog.json",
        refreshHours: 12, checkUpdates: true,
        enableAfterInstall: true
    })
    property bool started: false

    // ---- catalog ----------------------------------------------------------
    property var catalog: []
    property string catalogState: "idle"        // idle | loading | ready | stale | error
    property string catalogError: ""
    property real catalogTime: 0                // ms since epoch of the last good download

    // ---- installed --------------------------------------------------------
    // The installed list and the versions on disk arrive from two different
    // processes; both end up folded into the same { list, map } pair.
    readonly property string pluginsDir: Quickshell.env("HOME") + "/.config/omarchy/plugins"
    property var installed: []
    property var installedMap: ({})
    property var installedBase: null            // last parse of `omarchy plugin list --json`
    property var installedScan: ({})            // plugin id -> { version, dir } from its manifest.json
    property var installedBirths: ({})          // plugin dir -> install time (ms), from stat
    property var gitDirs: ({})                  // plugin dir -> true, the ones that are git checkouts
    property int installedAttempts: 0           // retries while the shell is still coming up
    property bool installedReady: false
    property var updateIds: []
    readonly property int updateCount: updateIds.length

    // ---- user state -------------------------------------------------------
    property var bookmarks: ({})
    property real lastSeen: 0                   // end of the previous visit
    property real prevVisit: 0                  // what "New since last visit" compares against
    // Saved plugin sets (profiles): a named snapshot of the installed plugins,
    // each with the repo needed to reinstall it. Persisted with the bookmarks.
    property var sets: []

    // ---- activity ---------------------------------------------------------
    property var queue: []
    property var current: null
    property var busyIds: ({})                  // plugin id -> label of what it is doing
    property var log: []                        // newest last: { time, text, ok }
    readonly property bool busy: current !== null || queue.length > 0
    readonly property string busyLabel: current ? current.label : ""

    // ---- config / lifecycle -----------------------------------------------
    function configure(cfg) {
        var url = Model.safeCatalogUrl(cfg.catalogUrl)
        config = {
            catalogUrl: url !== "" ? url : "https://plugins.omarchy.org/catalog.json",
            refreshHours: Math.max(1, Number(cfg.refreshHours) || 12),
            checkUpdates: cfg.checkUpdates !== false,
            enableAfterInstall: cfg.enableAfterInstall !== false
        }
        recompute()
        if (!started) {
            started = true
            mkdir.running = true
            prepareImages()
            refreshInstalled()
        } else if (url !== "" && url !== lastUrl) {
            refresh(true)
        }
    }
    property string lastUrl: ""
    property bool haveCache: false
    property bool gotData: false
    property var stats: ({})

    function recompute() {
        updateIds = config.checkUpdates ? Model.findUpdates(catalog, installedMap) : []
    }
    onCatalogChanged: recompute()
    onInstalledMapChanged: recompute()

    // ---- health (Installed tab) -------------------------------------------
    readonly property var catalogIdSet: {
        var m = ({})
        for (var i = 0; i < catalog.length; i++) m[catalog[i].id] = true
        return m
    }
    readonly property var health: Model.healthOf(installed, installedBirths, gitDirs, catalogIdSet)
    readonly property int healthCount: health.length
    readonly property var healthMap: {
        var m = ({})
        for (var i = 0; i < health.length; i++) m[health[i].id] = health[i]
        return m
    }
    function healthFor(id) { return healthMap[id] || null }

    function catalogEntry(id) {
        for (var i = 0; i < catalog.length; i++) if (catalog[i].id === id) return catalog[i]
        return null
    }

    // `omarchy plugin list` has no version field, so an installed plugin's
    // version, directory and install time all come from a scan of its
    // manifest.json directory. The pieces land at different times, so every path
    // leads here and the window always sees one consistent pair.
    function assembleInstalled() {
        if (!installedBase) return
        var r = Model.applyScan(installedBase, installedScan, installedBirths)
        installed = r.list
        installedMap = r.map
        installedReady = true
    }
    onInstalledScanChanged: assembleInstalled()
    onInstalledBirthsChanged: assembleInstalled()

    // An empty scan while third-party plugins are installed means jq is gone or
    // the directory moved. Say it once, so "no updates" is never a mystery.
    property bool warnedNoVersions: false
    function warnNoVersions() {
        if (warnedNoVersions || !installedBase) return
        for (var i = 0; i < installedBase.list.length; i++) {
            if (installedBase.list[i].builtin) continue
            warnedNoVersions = true
            note("Could not read installed plugin versions (is jq installed?)", false)
            return
        }
    }

    function stale() {
        return catalogTime === 0 || (Date.now() - catalogTime) > config.refreshHours * 3600000
    }

    function note(text, ok) {
        var next = log.slice(-39)
        next.push({ time: Date.now(), text: String(text).slice(0, 400), ok: ok !== false })
        log = next
    }

    // ---- the theme's colors -------------------------------------------------------
    // For the Theme palette and Window borders color schemes: the theme's named
    // colors from colors.toml, and the active window border from hyprland.lua (or
    // .conf, or the hyprland_active_border line some themes keep in colors.toml).
    // Only #rrggbb values and an angle are taken from these files.
    property var themePalette: []                       // ["#rrggbb", ...]
    property var tomlBorder: ({ colors: [], angle: 0 })
    property var luaBorder: ({ colors: [], angle: 0 })
    property var confBorder: ({ colors: [], angle: 0 })
    property bool luaMissing: false
    readonly property var borderColors: luaBorder.colors.length > 0 ? luaBorder.colors
        : (confBorder.colors.length > 0 ? confBorder.colors : tomlBorder.colors)
    readonly property real borderAngle: luaBorder.colors.length > 0 ? luaBorder.angle
        : (confBorder.colors.length > 0 ? confBorder.angle : tomlBorder.angle)
    readonly property string themeDir: {
        try { return Color.currentThemePath ? String(Color.currentThemePath) : "" } catch (e) { return "" }
    }

    FileView {
        id: paletteFile
        path: root.themeDir !== "" ? root.themeDir + "/colors.toml" : ""
        watchChanges: true
        onFileChanged: reload()
        onLoaded: {
            const t = root.readText(paletteFile)
            root.themePalette = Theme.parsePalette(t)
            root.tomlBorder = Theme.parseBorder(t)
        }
        onLoadFailed: { root.themePalette = []; root.retryTheme() }
    }
    FileView {
        id: borderLua
        path: root.themeDir !== "" ? root.themeDir + "/hyprland.lua" : ""
        watchChanges: true
        onFileChanged: reload()
        onLoaded: { root.luaMissing = false; root.luaBorder = Theme.parseBorder(root.readText(borderLua)) }
        onLoadFailed: { root.luaBorder = ({ colors: [], angle: 0 }); root.luaMissing = true }
    }
    FileView {
        id: borderConf
        // only looked at when the theme has no hyprland.lua
        path: root.themeDir !== "" && root.luaMissing ? root.themeDir + "/hyprland.conf" : ""
        watchChanges: true
        onFileChanged: reload()
        onPathChanged: if (path === "") root.confBorder = ({ colors: [], angle: 0 })
        onLoaded: root.confBorder = Theme.parseBorder(root.readText(borderConf))
        onLoadFailed: root.confBorder = ({ colors: [], angle: 0 })
    }
    // A theme switch replaces the theme folder, so for a moment the files are gone and
    // the watch can lose track of them: read them again shortly after, a few times at most.
    property int themeTries: 0
    function retryTheme() { if (themeTries < 3) { themeTries++; themeRetry.restart() } }
    Timer {
        id: themeRetry
        interval: 800
        onTriggered: { paletteFile.reload(); borderLua.reload(); borderConf.reload() }
    }
    Connections {
        target: Color
        ignoreUnknownSignals: true
        function onAccentChanged() { root.themeTries = 0; themeRetry.restart() }
        function onBackgroundChanged() { root.themeTries = 0; themeRetry.restart() }
    }

    // ---- catalog download ---------------------------------------------------
    property var catalogTasks: []
    property var catalogActive: null
    function refresh(force) {
        if (catalogState === "loading") return
        if (!force && !stale()) return
        var url = Model.safeCatalogUrl(config.catalogUrl)
        if (url === "") {
            catalogState = "error"
            catalogError = "The catalog address must start with https://"
            return
        }
        lastUrl = url
        catalogState = "loading"
        catalogError = ""
        gotData = false
        var args = Model.curlArgs(Model.CATALOG_MAX, 90)
        // Conditional GET: when we already hold a copy, an unchanged catalog costs one 304.
        if (haveCache && catalog.length > 0) args = args.concat(["-z", cachePath])
        args.push("--", url)
        if (!fetcher.start(args)) catalogState = "idle"
    }

    function failFetch(msg) {
        catalogError = msg
        catalogState = catalog.length > 0 ? "stale" : "error"
        note("Catalog: " + msg, false)
    }

    function takeCatalog(text, fromCache) {
        var parsed
        try { parsed = JSON.parse(text) } catch (e) {
            if (!fromCache) failFetch("The download was not valid JSON")
            return false
        }
        var tasks = catalogTasks.slice()
        tasks.push({ text: text, fromCache: fromCache, normalizer: Model.catalogNormalizer(parsed) })
        catalogTasks = tasks
        catalogStep.running = true
        return true
    }

    Timer {
        id: catalogStep
        interval: 1
        repeat: true
        onTriggered: {
            if (!root.catalogActive) {
                if (root.catalogTasks.length === 0) { running = false; return }
                root.catalogActive = root.catalogTasks[0]
                root.catalogTasks = root.catalogTasks.slice(1)
            }
            var task = root.catalogActive
            if (!Model.normalizeCatalogStep(task.normalizer, 160, 8)) return
            root.catalogActive = null
            root.finishCatalog(task.normalizer.list, task.text, task.fromCache)
        }
    }

    function finishCatalog(list, text, fromCache) {
        if (list.length === 0) {
            if (!fromCache) failFetch("Downloaded, but no plugins were recognised in it")
            return false
        }
        Model.applyStats(list, stats)
        catalog = list
        // A cached result can finish while a newer network request is running.
        // Keep that request in "loading" so its response is not discarded.
        if (!fromCache || catalogState !== "loading") catalogState = "ready"
        catalogError = ""
        haveCache = true
        if (!fromCache) {
            gotData = true
            catalogTime = Date.now()
            cacheFile.setText(text)
            saveState()
            note("Catalog updated: " + list.length + " plugins")
        }
        fetchStats()
        return true
    }

    Run {
        id: fetcher
        seconds: 100
        maxOut: Model.CATALOG_MAX
        onDone: function(code, out, err) {
            if (root.catalogState !== "loading") return
            if (code === fetcher.tooBig) { root.failFetch("The catalog is larger than expected, so it was not loaded"); return }
            if (code === fetcher.timedOut) { root.failFetch("The download took too long. Are you online?"); return }
            if (code !== 0) { root.failFetch("Download failed (curl exit " + code + "). Are you online?"); return }
            if (out.length > 2) root.takeCatalog(out, false)
            else notModified.restart()      // exit 0 and no body: the 304 case
        }
    }

    // Exit 0 with nothing printed means the server said "not modified".
    Timer {
        id: notModified
        interval: 200
        onTriggered: {
            if (root.catalogState !== "loading" || root.gotData) return
            root.catalogState = "ready"
            root.catalogTime = Date.now()
            root.saveState()
            root.note("Catalog is already up to date")
            root.fetchStats()
        }
    }

    // ---- engagement stats (hearts / views / copies live in a separate API) ----
    function fetchStats() {
        statsFetcher.start(Model.curlArgs(Model.STATS_MAX, 30).concat(["--", Model.STATS_URL]))
    }

    Run {
        id: statsFetcher
        seconds: 40
        maxOut: Model.STATS_MAX
        onDone: function(code, out, err) {
            if (code !== 0) return              // decoration only: keep what we have
            try {
                var m = Model.normalizeStats(JSON.parse(out))
                if (Object.keys(m).length === 0) return
                root.stats = m
                if (Model.applyStats(root.catalog, m) > 0) root.catalog = root.catalog.slice()
            } catch (e) { }
        }
    }

    Timer {
        interval: 600000
        repeat: true
        running: root.started
        onTriggered: if (root.stale()) root.refresh(false)
    }

    // ---- preview images (local cache) --------------------------------------------
    // A card asks for its preview through imageFor(url): it gets the cached thumbnail
    // once it is there, and "" meanwhile while the image is fetched in the background,
    // a small batch at a time. imageTick changes whenever new thumbnails arrive.
    //
    // Downloads land in incoming/ and are never shown: each one is made into a small,
    // metadata-free PNG in thumbs/ by vipsthumbnail, in its own capped process (see
    // Model.thumbArgs), and the download is removed. The shell only ever decodes those.
    readonly property string cacheDir: (Quickshell.env("XDG_CACHE_HOME")
        || Quickshell.env("HOME") + "/.cache") + "/omarchy-omanager"
    readonly property string imageDir: cacheDir + "/thumbs"
    readonly property string incomingDir: cacheDir + "/incoming"
    property var imageFiles: ({})               // thumbnail name -> true, the finished ones
    readonly property int imageTick: imageNotify.tick
    property bool imagesScanned: false
    property var imageWanted: ({})              // download name -> url, waiting for a batch
    property var imageBatch: []                 // [{ name, url }] being downloaded
    property var thumbQueue: []                 // download names waiting to be made thumbnails
    property string thumbing: ""                // the one being made now
    property var imageFailed: ({})              // download name -> true, not retried this session
    // One notification per frame group, not one rebind of every visible image
    // for each thumbnail that finishes.
    ImageNotifier { id: imageNotify }
    function notifyImages() { imageNotify.notify() }

    function imageFor(url, tick) {
        if (url === "" || url === undefined || url === null) return ""
        var name = Model.imageName(url)
        var thumb = Model.thumbName(name)
        if (imageFiles[thumb]) return "file://" + imageDir + "/" + thumb
        if (imagesScanned && !imageFailed[name] && imageWanted[name] === undefined
                && thumbQueue.indexOf(name) < 0 && thumbing !== name) {
            imageWanted[name] = String(url)
            imageQueue.restart()
        }
        return ""
    }

    // Still on its way: waiting for a batch, being downloaded, or being made small.
    function imageBusy(url, tick) {
        if (!url) return false
        var name = Model.imageName(url)
        if (imageFiles[Model.thumbName(name)] || imageFailed[name]) return false
        if (imageWanted[name] !== undefined || thumbing === name || thumbQueue.indexOf(name) >= 0) return true
        for (var i = 0; i < imageBatch.length; i++) if (imageBatch[i].name === name) return true
        return false
    }

    function nextImageBatch() {
        if (!imagesScanned || imageGet.running || thumbing !== "" || thumbQueue.length > 0) return
        var items = []
        for (var name in imageWanted) {
            if (items.length >= Model.IMAGE_BATCH) break
            items.push({ name: name, url: imageWanted[name] })
        }
        if (items.length === 0) return
        for (var i = 0; i < items.length; i++) delete imageWanted[items[i].name]
        imageBatch = items
        imageGet.start(Model.imageBatchArgs(items, incomingDir))
    }

    Timer { id: imageQueue; interval: 150; onTriggered: root.nextImageBatch() }

    Run {
        id: imageGet
        seconds: 90
        maxOut: 65536
        onDone: function(code, out, err) {
            var ok = Model.imageReport(out, root.incomingDir)
            var queue = root.thumbQueue.slice()
            var leftovers = []
            for (var i = 0; i < root.imageBatch.length; i++) {
                var name = root.imageBatch[i].name
                if (ok[name]) queue.push(name)
                else { root.imageFailed[name] = true; leftovers.push(root.incomingDir + "/" + name) }
            }
            root.imageBatch = []
            root.thumbQueue = queue
            if (leftovers.length > 0) root.notifyImages()
            // whatever did not arrive whole is removed
            root.removeFiles(leftovers)
            root.nextThumb()
        }
    }

    // one download at a time into a thumbnail; the download goes either way
    function nextThumb() {
        if (thumber.running) return
        if (root.thumbQueue.length === 0) { root.thumbing = ""; root.nextImageBatch(); return }
        var name = root.thumbQueue[0]
        root.thumbQueue = root.thumbQueue.slice(1)
        var argv = Model.thumbArgs(root.incomingDir + "/" + name, root.imageDir + "/" + Model.thumbName(name))
        if (!argv) { root.imageFailed[name] = true; root.nextThumb(); return }
        root.thumbing = name
        thumber.start(argv)
    }
    Run {
        id: thumber
        seconds: 30
        maxOut: 16384
        environment: ({ VIPS_BLOCK_UNTRUSTED: "1", VIPS_CONCURRENCY: "1", MALLOC_ARENA_MAX: "2" })
        onDone: function(code, out, err) {
            var name = root.thumbing
            var thumb = Model.thumbName(name)
            if (code === 0) {
                root.imageFiles[thumb] = true
            } else {
                root.imageFailed[name] = true
                root.removeFiles(root.imageDir + "/" + thumb)
            }
            root.notifyImages()
            root.removeFiles(root.incomingDir + "/" + name)
            root.thumbing = ""
            // the helper is still winding down while this runs: start the next one after
            Qt.callLater(root.nextThumb)
        }
    }

    // files to remove, one rm at a time
    property var toRemove: []
    function removeFiles(paths) {
        root.toRemove = root.toRemove.concat(paths)
        if (!imageClean.running && root.toRemove.length > 0) {
            const batch = root.toRemove.slice(0, 2000)
            root.toRemove = root.toRemove.slice(2000)
            imageClean.start(["rm", "-f", "--"].concat(batch))
        }
    }
    Run {
        id: imageClean
        seconds: 20
        maxOut: 4096
        onDone: function(code, out, err) { Qt.callLater(root.removeFiles, []) }
    }

    // At start: make the folders and clear out downloads left from last time (and
    // the old previews/ folder, whose files were shown as downloaded), then see which
    // thumbnails are cached, keeping the newest and removing the oldest past the limit.
    function prepareImages() {
        imageReset.start(["rm", "-rf", "--", root.cacheDir + "/previews", root.incomingDir])
    }
    Run {
        id: imageReset
        seconds: 60
        maxOut: 4096
        onDone: function(code, out, err) { imageMkdir.start(["mkdir", "-p", "-m", "700", "--", root.imageDir, root.incomingDir]) }
    }
    Run {
        id: imageMkdir
        seconds: 20
        maxOut: 4096
        onDone: imageScan.start(["find", root.imageDir, "-mindepth", "1", "-maxdepth", "1",
                                 "-type", "f", "-printf", "%T@ %f\n"])
    }

    Run {
        id: imageScan
        seconds: 20
        maxOut: 1048576
        onDone: function(code, out, err) {
            var inv = Model.imageInventory(out)
            root.imageFiles = inv.keep
            root.imagesScanned = true
            root.notifyImages()
            if (inv.drop.length > 0) root.removeFiles(inv.drop.map(function(n) { return root.imageDir + "/" + n }))
        }
    }

    // ---- installed plugins ----------------------------------------------------
    function refreshInstalled() {
        lister.start(["omarchy", "plugin", "list", "--json"])
    }

    Run {
        id: lister
        seconds: 20
        maxOut: 2 * 1048576
        onDone: function(code, out, err) {
                var parsed = null
                try { parsed = code === 0 ? JSON.parse(out) : null } catch (e) { parsed = null }
                var r = parsed ? Model.normalizeInstalled(parsed) : null
                if (!r || r.list.length === 0) {
                    // `omarchy plugin list` asks the shell over IPC, and the
                    // shell cannot answer for the first moment after a restart,
                    // while its own plugins are still loading. Retry briefly
                    // rather than showing an empty list and no updates.
                    if (root.installedAttempts < 5) {
                        root.installedAttempts++
                        installedRetry.restart()
                    } else {
                        root.note("Could not read the installed plugin list", false)
                    }
                    return
                }
                root.installedAttempts = 0
                root.installedBase = r
                root.assembleInstalled()
                versionScanner.start(Model.scanVersionsArgs(root.pluginsDir))
                birthScanner.start(Model.scanBirthsArgs(root.pluginsDir))
                gitScanner.start(Model.scanGitArgs(root.pluginsDir))
        }
    }

    Timer {
        id: installedRetry
        interval: 1000
        repeat: false
        onTriggered: root.refreshInstalled()
    }

    // Third-party plugins live in ~/.config/omarchy/plugins/<dir>/manifest.json.
    // The directory name is not always the plugin id, so the id is read from the
    // manifest itself: one `[id, version, path]` JSON array per plugin on stdout.
    // Hidden directories are clone staging areas and backups, never plugins. One
    // jq per manifest so a half-written file only costs its own line, and the
    // whole command stays an argument array like every other one here.
    Run {
        id: versionScanner
        seconds: 30
        maxOut: 2 * 1048576
        onDone: function(code, out, err) {
            // Nothing read: keep the versions already known rather than
            // clearing every update the moment a scan comes back empty.
            if (out.trim() !== "") root.installedScan = Model.normalizeScan(out)
            else root.warnNoVersions()
            root.assembleInstalled()
        }
    }

    // The install time is not in the manifest, so it comes from the directory
    // itself: `stat` prints birth time (0 when the filesystem does not record
    // one) then mtime. It is what makes "Newly installed" possible.
    Run {
        id: birthScanner
        seconds: 20
        maxOut: 524288
        onDone: function(code, out, err) {
            if (out.trim() !== "") root.installedBirths = Model.normalizeBirths(out)
            root.assembleInstalled()
        }
    }

    // Which plugin directories are git checkouts. Only those can be updated by
    // `omarchy plugin update`; the rest are surfaced under Health. `%h` prints
    // the directory that holds each .git.
    Run {
        id: gitScanner
        seconds: 20
        maxOut: 262144
        onDone: function(code, out, err) { if (code === 0) root.gitDirs = Model.normalizeDirSet(out) }
    }

    // ---- actions ----------------------------------------------------------------
    function perform(kind, id, name, repoUrl, section) {
        if (queue.length >= 50) {
            note("Queue is full (50 waiting). Wait or stop remaining jobs before adding more.", false)
            return false
        }
        // update/remove act on the on-disk directory, which can differ from the id.
        var target = Model.pluginTarget(kind, id, installedMap)
        var built = Model.actionArgs(kind, target, repoUrl, config)
        if (!built) {
            note("Can't " + kind + " " + name + ": missing or unsafe " + (kind === "install" ? "repository address" : "plugin id"), false)
            return false
        }
        var placementArgs = kind === "install" && section !== undefined
            ? Model.installPlacementArgs(id, section) : null
        if (kind === "install" && section !== undefined && !placementArgs) {
            note("Can't install " + name + ": invalid bar placement", false)
            return false
        }
        if (placementArgs) built.argv = ["omarchy", "plugin", "add", Model.safeRepoUrl(repoUrl), "--yes"]
        var verb = { install: "Installing", update: "Updating", enable: "Enabling",
                     disable: "Disabling", remove: "Removing" }[kind]
        var busy = {}
        for (var k in busyIds) busy[k] = busyIds[k]
        busy[id] = verb
        busyIds = busy
        var q = queue.slice()
        q.push({ kind: kind, id: id, name: name, label: verb + " " + name + "\u2026",
                  argv: built.argv, fallback: built.fallback, triedFallback: false,
                  placementArgs: placementArgs })
        queue = q
        drain()
        return true
    }

    // Leave the current action running so an install cannot be interrupted midway.
    function cancelQueued() {
        var busy = {}
        for (var id in busyIds) busy[id] = busyIds[id]
        for (var i = 0; i < queue.length; i++) {
            if (!current || queue[i].id !== current.id) delete busy[queue[i].id]
        }
        var count = queue.length
        queue = []
        busyIds = busy
        if (count > 0) note("Stopped " + count + " waiting job(s); current action continues.", false)
    }

    function drain() {
        if (current !== null || queue.length === 0) return
        current = queue[0]
        queue = queue.slice(1)
        actor.start(current.argv)
    }

    function finishCurrent(ok, text) {
        var c = current
        if (ok && c.placementArgs) {
            var q = queue.slice()
            q.unshift({ kind: "enable", id: c.id, name: c.name,
                        label: "Enabling " + c.name + "\u2026",
                        argv: c.placementArgs, fallback: null, triedFallback: false })
            queue = q
            current = null
            drain()
            return
        }
        note((ok ? "" : "Failed: ") + c.label.replace("\u2026", "") + (text ? " \u2014 " + text : ""), ok)
        var busy = {}
        for (var k in busyIds) if (k !== c.id) busy[k] = busyIds[k]
        busyIds = busy
        current = null
        if (queue.length === 0) refreshInstalled()
        drain()
    }

    // An install clones a repository, so it gets a generous time limit. What it
    // prints is only used for the last line of an error.
    Run {
        id: actor
        seconds: 600
        maxOut: 262144
        onDone: function(code, out, err) {
            var c = root.current
            if (!c) return
            if (code !== 0 && c.fallback && !c.triedFallback) {
                c.triedFallback = true
                Qt.callLater(function() { actor.start(c.fallback) })
                return
            }
            var why = code === actor.timedOut ? "took too long and was stopped"
                    : (err || out || "").trim().split("\n").slice(-2).join(" ")
            root.finishCurrent(code === 0, code === 0 ? "" : why.slice(0, 300))
        }
    }

    // ---- clipboard paste (capped, no shell) -------------------------------------------
    // Pasting into a text field never reads the clipboard on the UI thread. wl-paste
    // runs directly (no shell) and its output is read in chunks. Reading stops as soon
    // as 1024 bytes are in, or after 2 seconds, and the process is stopped. The text is
    // then sent back through `pasted`, addressed to the field that asked.
    property string pasteKey: ""
    property string pasteBuf: ""
    readonly property int pasteMax: 1024
    signal pasted(string key, string text)

    function requestPaste(key) {
        if (pasteKey !== "" || pasteProc.running) return   // one paste at a time
        pasteKey = key
        pasteBuf = ""
        pasteProc.running = true
        pasteKill.restart()
    }

    function finishPaste() {
        var k = pasteKey
        if (k === "") return                              // already delivered
        pasteKey = ""
        pasteKill.stop()
        var text = pasteBuf.slice(0, pasteMax)
        pasteBuf = ""
        if (pasteProc.running) pasteProc.running = false  // stop reading the clipboard
        root.pasted(k, text)
    }

    Timer {
        id: pasteKill
        interval: 2000
        onTriggered: root.finishPaste()
    }

    Process {
        id: pasteProc
        running: false
        command: ["wl-paste", "--no-newline"]
        stdout: SplitParser {
            splitMarker: ""
            onRead: function(data) {
                if (root.pasteBuf.length >= root.pasteMax) return
                root.pasteBuf += data
                if (root.pasteBuf.length >= root.pasteMax) root.finishPaste()
            }
        }
        onExited: root.finishPaste()
    }

    // ---- clipboard / links ----------------------------------------------------------
    function copyText(text) {
        copier.command = ["wl-copy", "--", String(text).slice(0, 2048)]
        copier.running = true
        note("Copied to clipboard")
    }
    Process { id: copier; running: false }

    function openUrl(url) {
        var u = Model.safeWebUrl(url)
        if (u === "") return
        opener.command = ["xdg-open", u]
        opener.running = true
    }
    // Reveal an installed plugin's directory in the file manager. The name comes
    // from the filesystem, but it is re-checked before it is used as a path.
    function openPluginDir(dir) {
        var d = "" + dir
        if (!/^[A-Za-z0-9._-]{1,128}$/.test(d)) return
        opener.command = ["xdg-open", pluginsDir + "/" + d]
        opener.running = true
    }
    Process { id: opener; running: false }

    // ---- git history (detail pane changelog) -------------------------------------------
    // Read-only: the recent commits of an installed plugin, or (after a fetch) the
    // commits an update would bring in. Results are kept per plugin id.
    property var history: ({})                  // id -> { state, incoming, lines[], error }
    property string histId: ""
    property string histDir: ""
    property bool histIncoming: false

    function setHistory(id, rec) {
        var h = {}
        for (var k in history) h[k] = history[k]
        h[id] = rec
        history = h
    }

    function loadHistory(id, dir, incoming) {
        var d = Model.str(dir)
        if (!/^[A-Za-z0-9._-]{1,128}$/.test(d)) return
        var cur = history[id]
        if (cur && cur.state === "loading") return
        if (cur && cur.state === "ready" && cur.incoming === (incoming === true)) return
        histId = id
        histDir = d
        histIncoming = incoming === true
        setHistory(id, { state: "loading", incoming: histIncoming, lines: [], error: "" })
        if (histIncoming) {
            var entry = catalogEntry(id)
            var argv = Model.gitFetchArgs(pluginsDir + "/" + d, entry ? entry.repo : "")
            if (!argv) {
                setHistory(id, { state: "error", incoming: true, lines: [],
                    error: "This plugin has no repository address in the catalog." })
                return
            }
            fetchProc.start(argv)
        } else {
            startHistoryLog()
        }
    }

    function startHistoryLog() {
        histProc.start(Model.gitLogArgs(pluginsDir + "/" + histDir, histIncoming))
    }

    Run {
        id: fetchProc
        seconds: 60
        maxOut: 65536
        environment: ({ GIT_TERMINAL_PROMPT: "0" })
        onDone: function(code, out, err) {
            if (code !== 0) {
                root.setHistory(root.histId, { state: "error", incoming: true, lines: [],
                    error: "Could not reach the remote to fetch changes." })
                return
            }
            root.startHistoryLog()
        }
    }

    Run {
        id: histProc
        seconds: 20
        maxOut: 65536
        onDone: function(code, out, err) {
            if (code !== 0) {
                var msg = err.trim().split("\n").slice(-1)[0] || "git log failed"
                root.setHistory(root.histId, { state: "error", incoming: root.histIncoming, lines: [], error: msg.slice(0, 160) })
                return
            }
            root.setHistory(root.histId, { state: "ready", incoming: root.histIncoming,
                lines: Model.parseGitLog(out), error: "" })
        }
    }

    // ---- bookmarks / visits ------------------------------------------------------------
    function toggleBookmark(id) {
        var next = {}
        for (var k in bookmarks) next[k] = true
        if (next[id]) delete next[id]
        else next[id] = true
        bookmarks = next
        saveState()
    }

    function markSeen() {
        lastSeen = Date.now()
        saveState()
    }

    // ---- plugin sets (profiles) --------------------------------------------------------
    // Snapshot the currently installed third-party plugins. Each entry keeps a repo
    // so a later restore can reinstall what is missing: the catalog's address, or
    // the manifest's own clonedFrom for a local/unpublished plugin.
    function saveSet(name) {
        var label = String(name === undefined || name === null ? "" : name).trim().slice(0, 60)
        if (label === "") return false
        var plugins = Model.buildSet(installed, catalog)
        if (plugins.length === 0) return false
        var next = sets.slice()
        next.push({ name: label, savedAt: Date.now(), plugins: plugins })
        sets = next
        saveState()
        return true
    }

    // Additive restore: enable what is installed but off, install what is missing
    // (when a repo is known). Nothing already installed is removed or downgraded.
    function restoreSet(index) {
        var s = sets[index]
        if (!s) return 0
        var plan = Model.planRestore(s, installedMap)
        for (var i = 0; i < plan.length; i++)
            perform(plan[i].kind, plan[i].id, plan[i].name, plan[i].repo)
        return plan.length
    }

    function deleteSet(index) {
        if (index < 0 || index >= sets.length) return
        var next = sets.slice()
        next.splice(index, 1)
        sets = next
        saveState()
    }

    function saveState() {
        stateFile.setText(JSON.stringify({
            bookmarks: Object.keys(bookmarks), lastSeen: lastSeen, catalogTime: catalogTime,
            sets: sets
        }, null, 2) + "\n")
    }

    function readText(fv) {
        try { return String(typeof fv.text === "function" ? fv.text() : fv.text) } catch (e) { return "" }
    }

    Process {
        id: mkdir
        command: ["mkdir", "-p", "-m", "700", "--", root.stateDir]
        onExited: { stateFile.reload(); cacheFile.reload() }
    }

    FileView {
        id: stateFile
        path: root.statePath
        onLoaded: {
            try {
                var s = JSON.parse(root.readText(stateFile))
                var b = {}
                var arr = Array.isArray(s.bookmarks) ? s.bookmarks : []
                for (var i = 0; i < arr.length; i++) b[String(arr[i])] = true
                root.bookmarks = b
                root.lastSeen = Number(s.lastSeen) || 0
                root.prevVisit = root.lastSeen
                root.sets = Array.isArray(s.sets) ? s.sets : []
                if (root.catalogTime === 0) root.catalogTime = Number(s.catalogTime) || 0
            } catch (e) { }
        }
    }

    FileView {
        id: cacheFile
        path: root.cachePath
        onLoaded: {
            if (root.catalog.length === 0) root.takeCatalog(root.readText(cacheFile), true)
            root.refresh(false)
        }
        onLoadFailed: root.refresh(true)
    }

    IpcHandler {
        target: root.pluginId

        function refresh(): string { root.refresh(true); return "ok" }

        function status(): string {
            return JSON.stringify({
                catalogState: root.catalogState, catalogError: root.catalogError,
                catalogTime: root.catalogTime, plugins: root.catalog.length,
                installed: root.installed.length, updates: root.updateIds,
                busy: root.busy, queued: root.queue.length,
                lastLog: root.log.length ? root.log[root.log.length - 1] : null
            })
        }
    }
}
