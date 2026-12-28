import QtQuick
import Quickshell.Io
import "OmaQueue.js" as OmaQueue

Item {
    id: root
    Accessible.ignored: true

    property string path: ""
    property string mode: "preview"
    property int edge: 1280
    property int settleMs: 120
    property var revision: ""
    property var answer: null
    property string error: ""
    property string requestPath: ""
    property var requestRevision: ""
    property int requestId: 0
    property int activeRequestId: 0
    property bool pendingStart: false
    property bool queued: false
    property bool slotHeld: false
    property string slotMode: ""
    property int slotToken: 0
    property bool tearingDown: false

    readonly property bool busy: renderer.running || settle.running || pendingStart || queued
    readonly property string file: answer && typeof answer.file === "string" ? answer.file : ""
    readonly property string kind: answer && typeof answer.kind === "string" ? answer.kind : ""

    function releaseSlot() {
        var modeToRelease = root.slotMode
        var tokenToRelease = root.slotToken
        root.queued = false
        root.slotHeld = false
        root.slotMode = ""
        root.slotToken = 0
        if (modeToRelease.length > 0 && tokenToRelease > 0) {
            OmaQueue.release(modeToRelease, tokenToRelease)
        }
    }

    function launch() {
        if (!root.enabled || root.path.length === 0) {
            releaseSlot()
            return
        }
        if (root.mode !== "preview" && root.mode !== "thumbnail-cached") {
            releaseSlot()
            root.error = "Unsupported preview mode."
            return
        }
        if (renderer.running) {
            root.pendingStart = true
            renderer.running = false
            return
        }
        root.pendingStart = false
        root.activeRequestId = root.requestId
        root.requestPath = root.path
        root.requestRevision = root.revision
        var cpuLimit = root.mode === "preview" ? "180" : "30"
        var fsizeLimit = root.mode === "preview" ? "545259520" : "67108864"
        renderer.command = [
            "/usr/bin/prlimit",
            "--as=4294967296",
            "--cpu=" + cpuLimit,
            "--fsize=" + fsizeLimit,
            "--",
            "/usr/bin/env",
            "RAYON_NUM_THREADS=2",
            "MALLOC_ARENA_MAX=2",
            "/usr/local/bin/oma-preview",
            root.mode,
            "--input",
            root.path,
            "--size",
            String(root.edge)
        ]
        renderer.running = true
        if (!root.tearingDown && !renderer.running && root.slotHeld) {
            scheduleStartGuard(root.activeRequestId, root.slotToken)
        }
    }

    function scheduleStartGuard(observedReq, observedToken) {
        Qt.callLater(function () {
            if (!root || root.tearingDown || !renderer || !root.slotHeld || renderer.running || root.slotToken !== observedToken) return
            const wasPending = root.pendingStart
            root.pendingStart = false
            root.releaseSlot()
            if (wasPending && root.enabled && root.path.length > 0) {
                root.enqueueCurrent()
                return
            }
            if (root.enabled && root.requestId === observedReq && root.answer === null && root.error.length === 0) {
                root.error = "Omadesign renderer could not be started. Re-run scripts/install.sh."
            }
        })
    }

    function enqueueCurrent() {
        if (!root.enabled || root.path.length === 0) return
        if (root.mode !== "preview" && root.mode !== "thumbnail-cached") {
            releaseSlot()
            root.error = "Unsupported preview mode."
            return
        }
        if (root.slotHeld) {
            if (root.slotMode === root.mode) {
                launch()
                return
            }
            if (renderer.running) {
                root.pendingStart = true
                renderer.running = false
                return
            }
            releaseSlot()
        } else if (root.queued) {
            releaseSlot()
        }
        var myReq = root.requestId
        var myMode = root.mode
        var token = OmaQueue.nextToken()
        root.slotMode = myMode
        root.slotToken = token
        root.queued = true
        OmaQueue.enqueue(myMode, token, function () {
            if (!root || root.tearingDown || root.requestId !== myReq || !root.enabled || root.path.length === 0 || root.slotToken !== token) {
                OmaQueue.release(myMode, token)
                if (root && root.slotToken === token) {
                    root.queued = false
                    root.slotHeld = false
                    root.slotMode = ""
                    root.slotToken = 0
                }
                return
            }
            root.queued = false
            root.slotHeld = true
            launch()
        })
    }

    function restart() {
        root.requestId += 1
        root.pendingStart = false
        root.answer = null
        root.error = ""
        settle.stop()
        if (root.queued && !root.slotHeld) {
            releaseSlot()
        }
        if (renderer.running) {
            renderer.running = false
        } else if (root.slotHeld) {
            releaseSlot()
        }
        if (root.enabled && root.path.length > 0) {
            settle.restart()
        }
    }

    function mapFailureMessage(code, status) {
        var crashed = (status !== undefined && status !== 0)
        if (!crashed && (code === 127 || code === 126)) {
            return "Omadesign renderer was not found. Re-run scripts/install.sh."
        }
        if ((crashed && code === 24) || code === 152) {
            return root.mode === "preview"
                ? "Rendering timed out after the 180-second CPU limit."
                : "Thumbnail rendering timed out after the 30-second CPU limit."
        }
        if ((crashed && code === 25) || code === 153) {
            return "This preview exceeded the file size limit."
        }
        if (crashed || code === 137 || code === 134 || code === 139) {
            return "Rendering stopped due to a memory or resource limit."
        }
        return "This design could not be rendered."
    }

    onPathChanged: restart()
    onModeChanged: restart()
    onEdgeChanged: restart()
    onRevisionChanged: restart()
    onEnabledChanged: restart()
    Component.onCompleted: restart()
    Component.onDestruction: {
        root.tearingDown = true
        root.requestId += 1
        settle.stop()
        root.pendingStart = false
        releaseSlot()
        renderer.running = false
    }

    Timer {
        id: settle
        interval: root.settleMs
        onTriggered: root.enqueueCurrent()
    }

    Process {
        id: renderer
        stdout: StdioCollector {
            id: stdoutCollector
            waitForEnd: true
        }
        onRunningChanged: {
            if (!root.tearingDown && !renderer.running && root.slotHeld) {
                root.scheduleStartGuard(root.activeRequestId, root.slotToken)
            }
        }
        onExited: function(code, status) {
            if (root.tearingDown) {
                root.releaseSlot()
                return
            }
            var exitedReq = root.activeRequestId
            if (root.pendingStart) {
                root.pendingStart = false
                if (root.enabled && root.path.length > 0) {
                    if (root.slotHeld && root.slotMode === root.mode) {
                        root.launch()
                    } else {
                        root.releaseSlot()
                        root.enqueueCurrent()
                    }
                    return
                }
            }
            root.releaseSlot()
            if (!root.enabled
                || exitedReq !== root.requestId
                || root.path !== root.requestPath
                || root.revision !== root.requestRevision) {
                return
            }
            const normalExit = (status === undefined || status === 0)
            const raw = stdoutCollector.text.trim()
            if (raw.length > 0) {
                try {
                    const result = JSON.parse(raw)
                    if (code === 0
                        && normalExit
                        && result
                        && typeof result.file === "string"
                        && result.file.indexOf("/") === 0
                        && (result.kind === "static" || result.kind === "motion")) {
                        root.answer = result
                        return
                    }
                    if (result && typeof result.error === "string" && result.error.length > 0) {
                        root.error = result.error
                        return
                    }
                } catch (parseErr) {
                }
            }
            root.error = root.mapFailureMessage(code, status)
        }
    }
}
