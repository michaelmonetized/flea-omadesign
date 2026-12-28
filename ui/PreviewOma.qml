pragma ComponentBehavior: Bound
import QtQuick
import QtMultimedia
import "." as Flea
import "js/Format.js" as Format

Item {
    id: root
    property string path: ""
    property bool autoStart: true
    property int settleMs: 120

    readonly property string fileName: {
        if (!root.path) return ""
        var slash = root.path.lastIndexOf("/")
        return slash >= 0 ? root.path.slice(slash + 1) : root.path
    }
    readonly property bool reducedMotion: {
        var hints = Application.styleHints
        if (!hints || !hints.accessibility) return false
        if (Qt.MotionPreference === undefined) return false
        return hints.accessibility.motionPreference === Qt.MotionPreference.ReducedMotion
    }
    readonly property bool motionReady: render.kind === "motion" && mediaLoader.item !== null
    readonly property bool mediaFailed: motionReady && mediaLoader.item.mediaFailed
    readonly property bool failed: render.error.length > 0
        || (render.kind === "static" && picture.status === Image.Error)
        || mediaFailed
    readonly property string status: {
        if (root.failed) {
            if (render.error.length > 0) return render.error
            if (mediaFailed) return "This motion preview could not be played."
            return "This design could not be previewed."
        }
        if (render.busy || !render.answer) return "loading"
        if (render.kind === "motion") {
            if (!mediaLoader.item || mediaLoader.item.loading) return "loading"
            return mediaLoader.item.playing ? "playing" : "paused"
        }
        return picture.status === Image.Ready ? "image" : "loading"
    }
    readonly property int position: (!root.failed && motionReady) ? mediaLoader.item.position : 0
    readonly property int duration: (!root.failed && motionReady) ? mediaLoader.item.duration : 0
    readonly property int currentFrame: (duration > 0
        && render.answer
        && typeof render.answer.fps === "number"
        && Number.isFinite(render.answer.fps)
        && render.answer.fps > 0)
        ? Math.max(0, Math.floor(position * render.answer.fps / 1000))
        : 0
    readonly property string renderedFile: render.file
    readonly property string dimensionSummary: {
        if (!render.answer) return ""
        var w = render.answer.width
        var h = render.answer.height
        if (typeof w !== "number" || typeof h !== "number" || !Number.isFinite(w) || !Number.isFinite(h)) {
            return ""
        }
        return Math.round(w) + " × " + Math.round(h)
    }
    readonly property string accessibleDimensions: {
        if (!render.answer) return ""
        var w = render.answer.width
        var h = render.answer.height
        if (typeof w !== "number" || typeof h !== "number" || !Number.isFinite(w) || !Number.isFinite(h)) {
            return ""
        }
        return "Dimensions: " + Math.round(w) + " by " + Math.round(h) + " pixels"
    }

    Accessible.role: Accessible.Pane
    Accessible.name: root.fileName.length > 0 ? "Omadesign preview: " + root.fileName : "Omadesign preview"
    Accessible.description: {
        if (root.failed) return "Error: " + root.status
        if (root.status === "loading") return "Rendering design"
        if (render.kind === "motion") {
            const state = root.status === "playing" ? "Playing" : "Paused"
            return state + (root.accessibleDimensions ? ", " + root.accessibleDimensions : "")
        }
        return "Static design" + (root.accessibleDimensions ? ", " + root.accessibleDimensions : "")
    }

    function announceStatus(message, assertive) {
        if (!root.visible || !message || typeof root.Accessible.announce !== "function") return
        if (assertive && Accessible.AnnouncementPoliteness !== undefined) {
            root.Accessible.announce(message, Accessible.AnnouncementPoliteness.Assertive)
        } else {
            root.Accessible.announce(message)
        }
    }

    function togglePlay() {
        if (root.failed || !motionReady) return
        var nowPlaying = mediaLoader.item.togglePlay()
        announceStatus(nowPlaying ? "Playing" : "Paused", false)
    }

    function seekTo(ms) {
        if (root.failed || !motionReady || duration <= 0 || typeof ms !== "number" || !Number.isFinite(ms)) return
        mediaLoader.item.seekTo(ms)
    }

    onFailedChanged: {
        if (root.failed) {
            announceStatus("Error: " + root.status, true)
        }
    }

    Flea.OmaRender {
        id: render
        path: root.path
        settleMs: root.settleMs
        enabled: root.visible
    }

    Rectangle {
        anchors.fill: parent
        color: Theme.color.background
        Accessible.ignored: true
    }

    Image {
        id: picture
        anchors.fill: parent
        anchors.bottomMargin: caption.height
        source: render.kind === "static" && render.file.length > 0 ? Format.fileUri(render.file) : ""
        visible: !root.failed && render.kind === "static"
        fillMode: Image.PreserveAspectFit
        asynchronous: true
        cache: false
        smooth: true
        mipmap: true
        Accessible.role: Accessible.Graphic
        Accessible.ignored: !visible
        Accessible.name: root.fileName.length > 0 ? "Static design preview of " + root.fileName : "Static design preview"
        Accessible.description: root.accessibleDimensions
    }

    Loader {
        id: mediaLoader
        anchors.fill: picture
        visible: !root.failed && active
        active: root.visible && render.error.length === 0 && render.kind === "motion" && render.file.length > 0
        Accessible.ignored: !active || root.failed
        sourceComponent: motionComponent
    }

    Component {
        id: motionComponent
        Item {
            id: mediaItem
            property bool posterPrimed: false
            property bool primingPoster: false
            readonly property int position: player.position
            readonly property int duration: player.duration
            readonly property bool mediaFailed: player.error !== MediaPlayer.NoError || player.mediaStatus === MediaPlayer.InvalidMedia
            readonly property bool loading: player.mediaStatus === MediaPlayer.NoMedia || player.mediaStatus === MediaPlayer.LoadingMedia
            readonly property bool playing: !primingPoster && player.playbackState === MediaPlayer.PlayingState

            function togglePlay() {
                if (player.playbackState === MediaPlayer.PlayingState) {
                    player.pause()
                    return false
                }
                if (player.mediaStatus === MediaPlayer.EndOfMedia || (player.duration > 0 && player.position >= player.duration)) {
                    player.position = 0
                }
                player.play()
                return true
            }

            function seekTo(ms) {
                var target = Math.max(0, Math.min(player.duration, Math.round(ms)))
                if (player.playbackState === MediaPlayer.StoppedState) {
                    mediaItem.primingPoster = true
                    player.play()
                    player.pause()
                    mediaItem.primingPoster = false
                }
                player.position = target
            }

            Component.onDestruction: {
                player.stop()
                player.source = ""
            }

            MediaPlayer {
                id: player
                source: render.file.length > 0 ? Format.fileUri(render.file) : ""
                videoOutput: video
                autoPlay: root.autoStart && !root.reducedMotion
                loops: render.answer && render.answer.looped && !root.reducedMotion ? MediaPlayer.Infinite : 1
                onSourceChanged: {
                    mediaItem.posterPrimed = false
                    mediaItem.primingPoster = false
                }
                onMediaStatusChanged: {
                    if (!player.autoPlay
                        && !mediaItem.posterPrimed
                        && player.mediaStatus === MediaPlayer.LoadedMedia
                        && player.playbackState === MediaPlayer.StoppedState) {
                        mediaItem.posterPrimed = true
                        mediaItem.primingPoster = true
                        player.play()
                        player.pause()
                        player.position = 0
                        mediaItem.primingPoster = false
                    }
                }
            }

            VideoOutput {
                id: video
                anchors.fill: parent
                Accessible.role: Accessible.Animation
                Accessible.ignored: !mediaLoader.visible
                Accessible.name: root.fileName.length > 0 ? "Motion design preview of " + root.fileName : "Motion design preview"
                Accessible.description: (mediaItem.playing ? "Playing" : "Paused")
                    + (root.accessibleDimensions ? ", " + root.accessibleDimensions : "")
                    + (render.answer && render.answer.looped && !root.reducedMotion ? ", looping" : "")
            }
        }
    }

    Item {
        id: statusBox
        anchors.fill: picture
        anchors.margins: Theme.spacing.gap
        clip: true
        visible: render.busy || root.failed
        Text {
            id: statusText
            anchors.centerIn: parent
            width: parent.width
            text: root.failed ? "Error: " + root.status : "Rendering design…"
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            horizontalAlignment: Text.AlignHCenter
            maximumLineCount: 4
            elide: Text.ElideRight
            color: root.failed ? Theme.color.error : Theme.color.muted
            font.family: Theme.font.family
            font.pixelSize: Theme.font.body
            Accessible.role: root.failed ? Accessible.AlertMessage : Accessible.StaticText
            Accessible.name: statusText.text
            Accessible.ignored: !statusBox.visible
        }
    }

    Item {
        id: caption
        anchors.bottom: parent.bottom
        anchors.left: parent.left
        anchors.right: parent.right
        visible: !root.failed && render.answer !== null
        height: visible ? Theme.chromeHeight : 0
        Flea.MediaStrip {
            anchors.fill: parent
            visible: caption.visible && render.kind === "motion"
            playing: root.motionReady && mediaLoader.item.playing
            position: root.position
            duration: root.duration
            framed: false
            onToggled: root.togglePlay()
            onSeeked: function(ms) { root.seekTo(ms) }
        }
        Text {
            id: dimensionsText
            anchors.horizontalCenter: parent.horizontalCenter
            width: Math.max(0, parent.width - Theme.spacing.gap * 2)
            height: parent.height
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
            elide: Text.ElideRight
            visible: caption.visible && render.kind === "static"
            text: root.dimensionSummary
            color: Theme.color.muted
            font.family: Theme.font.family
            font.pixelSize: Theme.font.caption
            textFormat: Text.PlainText
            Accessible.role: Accessible.StaticText
            Accessible.name: root.accessibleDimensions
            Accessible.ignored: !visible
        }
    }
}
