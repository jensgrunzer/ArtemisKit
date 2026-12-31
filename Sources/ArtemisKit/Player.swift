// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import CoreGraphics
import Foundation
import ImageIO

/// Sound and video for the player (the iOS app plugs AVFoundation in; headless runs don't).
@MainActor
public protocol ArtemisMediaDelegate: AnyObject {
    /// `splay`/`sstop`/`sfade`/`seplay`/`sestop`/`sefade`/`voice`, as tags.
    func soundTag(_ tag: ArtemisTag, data: (String) -> Data?)
    /// Shows an OS dialog (`[dialog]`): OK only, or OK/Cancel when `cancellable`, with an
    /// optional text field. Call `answer(ok, text)` when the reader responds.
    func presentDialog(title: String, message: String, cancellable: Bool, textField: Bool,
                       answer: @escaping (Bool, String?) -> Void)
    /// Whether an effect/voice channel (`seplay id`) is still sounding.
    func isSoundPlaying(_ id: String) -> Bool
    /// Plays a full-screen movie; call `finished` when it ends or is skipped. Returns false
    /// when it can't be played, and the script carries on.
    func playVideo(_ source: ArtemisVideoSource, finished: @escaping () -> Void) -> Bool
    /// `[openbrowser]`, `e:callShellExecute`.
    func openURL(_ url: URL)
    /// `[vibrate]`.
    func vibrate()
    /// `e:writeClipboard`.
    func copyToClipboard(_ text: String)
    /// Playback state of the music (`id` nil) or an effect channel: playing, gain (0...1000)
    /// and pan (-1000...1000), for `get_sound_info`.
    func soundInfo(_ id: String?) -> (playing: Bool, gain: Double, pan: Double)?
    /// Effect channel ids with a sound loaded.
    var soundChannels: [String] { get }
}

public extension ArtemisMediaDelegate {
    func openURL(_ url: URL) {}
    func vibrate() {}
    func copyToClipboard(_ text: String) {}
    func soundInfo(_ id: String?) -> (playing: Bool, gain: Double, pan: Double)? { nil }
    var soundChannels: [String] { [] }
}

/// Where a full-screen movie comes from: loose files are streamed from disk (they can be
/// hundreds of MB); archived ones are in memory.
public enum ArtemisVideoSource {
    case file(URL)
    case data(Data, fileExtension: String)

    public var fileExtension: String {
        switch self {
        case let .file(url): return url.pathExtension.lowercased()
        case let .data(_, ext): return ext.lowercased()
        }
    }
}

/// Runs an Artemis game: the interpreter plus the stage, waits, input and media.
/// Drive it with `update(time:)` every frame and `tap(at:)` on touches.
@MainActor
public final class ArtemisPlayer: ArtemisHost {
    public enum Wait: Equatable {
        case none
        /// Until `until` ms; a tap ends it early when `skippable`.
        case time(until: Double, skippable: Bool)
        /// Until a layer event fires.
        case stop
        /// Until a tap (end of a page of text).
        case click
        /// Until the movie ends or is skipped.
        case video
        /// Until the reader answers an OS dialog.
        case dialog
        /// Until a sound channel finishes (`[wait se=...]`); a tap ends it when skippable.
        case sound(String, skippable: Bool)
        /// Until a video layer ends (`[wait video=...]`); a tap ends it when skippable.
        case videoLayer(String, skippable: Bool)
    }

    public let interpreter: ArtemisInterpreter
    public let stage: ArtemisStage
    public let fileSystem: ArtemisFileSystem
    public weak var media: ArtemisMediaDelegate?
    public private(set) var wait: Wait = .none
    public private(set) var now: Double = 0
    public private(set) var log: [String] = []
    public var onLog: ((String) -> Void)?
    public let messages = ArtemisMessages()
    public private(set) lazy var textRenderer: ArtemisTextRenderer = {
        let renderer = ArtemisTextRenderer { [fileSystem] path in try? fileSystem.data(path) }
        renderer.indentPairs = { [weak self] in self?.messages.indentPairs ?? [:] }
        renderer.newerGeneration = interpreter.defersLuaCalls
        renderer.scalesFontToWinCell = !interpreter.defersLuaCalls
            || !fileSystem.files.keys.contains { $0.lowercased().hasPrefix("system/shader/mb/") }
        return renderer
    }()
    /// Text of the current message layer (for logs).
    public var messageText: String { messages.currentLayer.text }
    /// Prose left over after an `@` click wait, shown when the reader taps.
    private var pendingText: String?
    /// Pages read so far (speaker, text), oldest first, for the backlog.
    public private(set) var history: [(speaker: String?, text: String)] = []

    /// Keeps the page being cleared, when it's story text (not a menu's message layer).
    private func recordHistory() {
        let layer = messages.currentLayer
        guard ["adv", "novel"].contains(layer.id) else { return }
        let text = layer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, history.last?.text != text else { return }
        let name = messages.layers["name"]?.text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "【】"))
        history.append((name?.isEmpty == false ? name : nil, text))
        if history.count > 500 { history.removeFirst(history.count - 500) }
    }

    /// The backlog including the page on screen now.
    public var backlog: [(speaker: String?, text: String)] {
        var pages = history
        let current = messages.layers["adv"]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !current.isEmpty, pages.last?.text != current {
            let name = messages.layers["name"]?.text.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "【】"))
            pages.append((name?.isEmpty == false ? name : nil, current))
        }
        return pages
    }

    /// Waits interrupted by buttons or the right-click menu, restored when they return.
    private var savedWaits: [Wait] = [] {
        didSet {
            // The reading position an interrupt (menu, button) left from is what [save] keeps.
            if oldValue.isEmpty, !savedWaits.isEmpty { checkpoint = captureState(wait: savedWaits[0]) }
            if savedWaits.isEmpty { checkpoint = nil }
        }
    }
    private var checkpoint: ArtemisSaveState?
    private var screenshot: CGImage?
    private var music: [String: String]?
    public var traceMessages = ProcessInfo.processInfo.environment["ARTEMIS_TRACE_MSG"] != nil
    public private(set) var rightClickAllowed = true
    /// `[setonpush key=...]` handlers by key id (2 = right button, 27 = Esc, ...).
    private var keyHandlers: [String: [String: String]] = [:]
    /// The layer a tap last rolled over.
    private var hoveredLayer: String?
    private var rightClickFile = "rclick.iet"
    public private(set) var failure: String?

    public init(gameRoot: URL, patchRoot: URL? = nil) throws {
        let fs = try ArtemisFileSystem(gameRoot: gameRoot, patchRoot: patchRoot)
        fileSystem = fs
        let (width, height) = Self.stageSize(fs)
        stage = ArtemisStage(width: Double(width), height: Double(height)) { file in
            for candidate in [file, file + ".png", file + ".jpg", file + ".bmp", file + ".jpeg"] {
                if let data = try? fs.data(candidate), let image = decodeImage(data) { return image }
                // Save thumbnails live on disk, by absolute path.
                if candidate.hasPrefix("/"), let data = FileManager.default.contents(atPath: candidate),
                   let image = decodeImage(data) { return image }
            }
            return nil
        }
        interpreter = ArtemisInterpreter(fileSystem: fs, stageWidth: width, stageHeight: height)
        interpreter.host = self
        interpreter.systemVariable = { [weak self] name in self?.systemVariable(name) }
        stage.loadVideo = { [weak self] file, loop in self?.openVideoLayer(file, loop: loop) }
        stage.drawMessageLayer = { [weak self] id, context in
            guard let self, let layer = self.messages.layers[id] else { return }
            self.textRenderer.draw(layer, in: context)
        }
        textRenderer.shouldScaleLayer = { [weak self] layer in
            self?.shouldScaleMessageLayer(layer) ?? false
        }
    }

    /// Where `[save]` files go (the game's saves folder in Shiori).
    public var savePath: URL?
    public private(set) var autoMode = false {
        didSet {
            guard autoMode != oldValue else { return }
            queueEngineEvent(autoMode ? "automodein" : "automodeout")
            if let id = autoModeLayer { stage.layer(id)?.visible = autoMode }
        }
    }
    public private(set) var skipMode = false {
        didSet {
            guard skipMode != oldValue else { return }
            let kind = forceSkip ? "controlskip" : "commandskip"
            queueEngineEvent(kind + (skipMode ? "in" : "out"))
            if !skipMode { forceSkip = false }
        }
    }
    /// Skip that ignores read state (the engine's "control skip", Ctrl on Windows).
    public private(set) var forceSkip = false
    /// When true, a tap that stops a playing voice also advances straight to the next line.
    public var advanceThroughVoice = true
    /// When false, Auto Mode skips voice waits and waits `autoNoVoiceDelayMs` after text finishes revealing.
    public var autoWaitForVoice = true
    /// Post-reveal wait in milliseconds when `autoWaitForVoice` is false.
    public var autoNoVoiceDelayMs: Double = 0

    /// The engine's read-only system variables (Artemis spec, system_variables.txt).
    private func systemVariable(_ name: String) -> String? {
        switch name {
        case "s.current_message_layer": return messages.current
        // Asked by PC builds Shiori presents as Windows (see ArtemisInterpreter.reportedOS).
        case "s.windowsversion": return "10.0"
        case "s.llp64": return "1"
        case "s.status.automode": return autoMode ? "1" : "0"
        case "s.status.commandskip": return skipMode && !forceSkip ? "1" : "0"
        case "s.status.controlskip": return skipMode && forceSkip ? "1" : "0"
        case "s.status.alreadyread": return currentTextRead ? "1" : "0"
        case "s.status.avoid": return "0"
        case "s.status.screendirection", "s.status.screendirectionprevious": return "1"
        case "s.status.statusbar": return "0"
        case "s.savepath": return savePath?.path ?? "savedata"
        case "s.datapath": return fileSystem.gameRoot.path
        case "s.engineversion": return "2200"
        case "s.iphonelanguage": return Locale.current.language.languageCode?.identifier ?? "en"
        case "s.iphonemodel": return "iPhone"
        case "s.iphoneversion": return ProcessInfo.processInfo.operatingSystemVersionString
        default: return nil
        }
    }

    /// Boots the game's BOOT script and runs to the first wait.
    public func start() throws {
        // The engine's writable system variables start at its defaults (saved values win).
        for (name, value) in ["s.bgmvol": "1000", "s.sevol": "1000", "s.videovol": "1000", "s.automodewait": "2000"]
        where interpreter.variables[name] == nil {
            interpreter.variables[name] = value
        }
        loadGlobals()
        try interpreter.boot(Self.bootScript(fileSystem))
        runInterpreter()
    }

    // MARK: Driving

    /// Advances the clock (ms): tweens move, timed waits end, the script continues.
    // MARK: Input state for Lua (e:isDown, e:getTouchPoint, ...)

    /// Frames since boot (`e:getFrameNumber`).
    public private(set) var frameNumber = 0
    /// Keys held now, and the edges of the frame being run (key ids as strings: 1 = tap
    /// or left button, 2 = right button).
    private var keysDown: Set<String> = []
    private var pendingEdges: [String: Set<String>] = [:]
    private var frameEdges: [String: Set<String>] = [:]
    /// The finger on the stage, if any (id -> point).
    private var touches: [Int: CGPoint] = [:]

    private func noteKey(_ key: String, _ edge: String) {
        pendingEdges[edge, default: []].insert(key)
    }

    /// A finger went down or up at a stage point (from the presenter).
    public func touch(_ id: Int, at point: CGPoint?) {
        if let point {
            if touches[id] == nil { noteKey("1", "downEdge"); keysDown.insert("1") }
            touches[id] = point
            interpreter.pointer = point
        } else {
            touches[id] = nil
            if touches.isEmpty {
                keysDown.remove("1")
                noteKey("1", "upEdge")
            }
        }
    }

    public func update(time: Double) {
        now = time
        frameNumber += 1
        frameEdges = pendingEdges
        pendingEdges = [:]
        stage.holdsVideoFrames = skipMode || debugSkipActive
        // Layered message layers keep their place even if the game cleared the tree.
        for layer in messages.layers.values where layer.layered && stage.layer(layer.id)?.messageLayer != layer.id {
            stage.placeMessageLayer(layer.id)
        }
        stage.update(time: time)
        // Tween completion handlers (a choice's time limit) run like layer events, once
        // the script is waiting on buttons.
        pendingTweenHandlers += stage.takeFinishedHandlers()
        if wait == .stop, !pendingTweenHandlers.isEmpty {
            let handler = pendingTweenHandlers.removeFirst()
            if interpreter.filterEvent(tagName: "lytween", attributes: handler) {
                wait = .none
                fire(handler, interrupt: false)
            }
        }
        watchFinishEvents()
        runEngineEvents()
        updateGlyph()
        if wait != waitKind {
            if waitKind == .click { interpreter.callLuaEvent("onClickWaitOut") }
            if wait == .click { interpreter.callLuaEvent("onClickWaitIn") }
            waitKind = wait
            waitStarted = time
        }
        interpreter.callLuaEvent("onEnterFrame")
        if clickKeyPressed {
            clickKeyPressed = false
            if ArtemisInterpreter.traceLua, wait == .click { record("trace: click key advances") }
            if wait == .click { advance() }
        }
        messages.advanceReveal(by: max(0, time - lastUpdate), instant: skipMode || debugSkipActive)
        lastUpdate = time
        if debugSkipActive {
            let deadline = CFAbsoluteTimeGetCurrent() + 0.012
            var stepsLeft = 400
            while debugSkipActive, stepsLeft > 0, CFAbsoluteTimeGetCurrent() < deadline {
                stepsLeft -= 1
                let hitStop: Bool = Self.drainPool {
                    switch wait {
                    case .stop:
                        return true
                    case .click:
                        debugSkipRemaining -= 1
                        if debugSkipRemaining <= 0 { return true }
                        markRead()
                        wait = .none
                        runInterpreter()
                        return false
                    case .time, .sound, .videoLayer, .video:
                        finishTweensNow()
                        wait = .none
                        runInterpreter()
                        return false
                    case .dialog:
                        debugSkipActive = false
                        debugSkipRemaining = 0
                        return false
                    case .none:
                        runInterpreter()
                        return false
                    }
                }
                if hitStop {
                    finishDebugSkip()
                    break
                }
                if interpreter.state == .finished || failure != nil {
                    debugSkipActive = false
                    debugSkipRemaining = 0
                    break
                }
            }
            return
        }
        switch wait {
        case let .time(until, _):
            if time >= until || skipMode {
                if skipMode { finishTweensNow() }
                wait = .none
                runInterpreter()
            }
        case .click:
            // Read skip stops at text not read before (unless the game allows unread skip).
            if skipMode, !forceSkip, !skipUnread, alreadyReadEnabled, !currentTextRead { skipMode = false }
            let autoDelay = Double(interpreter.value(of: "s.automodewait") ?? "") ?? 2000
            if messages.isRevealing || (autoMode && autoWaitForVoice && voicePlaying) { waitStarted = time }
            let autoReady = autoWaitForVoice
                ? (time - waitStarted >= max(300, autoDelay))
                : (time - waitStarted >= max(0, autoNoVoiceDelayMs))
            if skipMode || (autoMode && !messages.isRevealing && autoReady) {
                if ArtemisInterpreter.traceLua { record("trace: \(skipMode ? "skip" : "auto") advances") }
                advance()
            }
        case let .sound(id, _):
            if skipMode || (autoMode && !autoWaitForVoice) || !(media?.isSoundPlaying(id) ?? false) {
                wait = .none
                runInterpreter()
            }
        case let .videoLayer(id, _):
            if skipMode || !stage.isVideoPlaying(id) {
                wait = .none
                runInterpreter()
            }
        case .stop:
            // Skip ends where the reader has to choose; auto too when the game says so.
            if skipMode { skipMode = false }
            if autoMode, autoStopByStop { autoMode = false }
        default:
            break
        }
    }

    private var waitKind: Wait = .none
    private var pendingTweenHandlers: [[String: String]] = []

    /// A synced channel (the game's `g.syncse` list, voices) is still speaking.
    private var voicePlaying: Bool {
        guard let media else { return false }
        let ids = (interpreter.value(of: "g.syncse") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return ids.contains { media.isSoundPlaying($0) }
    }
    private var lastUpdate: Double = 0
    private var waitStarted: Double = 0

    /// Toggles auto mode (text advances by itself after s.automodewait ms).
    public func setAutoMode(_ on: Bool) {
        guard !on || autoAllowed else { return }
        autoMode = on
        if on { skipMode = false }
    }

    /// Toggles skip mode: text and waits fly by until a choice or a tap, and, unless the
    /// game allows skipping unread text (or `force`), until text not read before.
    public func setSkipMode(_ on: Bool, force: Bool = false) {
        guard !on || skipAllowed else { return }
        if on { forceSkip = force }
        skipMode = on
        if on { autoMode = false }
    }

    /// Hides the message window and text until the next tap (`[exec command=hide]`).
    public func toggleHide() {
        if hidden { unhide(); return }
        guard hideAllowed else { return }
        hidden = true
        hiddenLayers = []
        for id in hideWindows {
            if let layer = stage.layer(id), layer.visible {
                layer.visible = false
                hiddenLayers.append(id)
            }
        }
        stage.present(transition: nil)
    }

    private func unhide() {
        hidden = false
        for id in hiddenLayers { stage.layer(id)?.visible = true }
        hiddenLayers = []
        stage.present(transition: nil)
    }

    /// True while the reader has hidden the text.
    public private(set) var hidden = false {
        didSet { if hidden != oldValue { queueEngineEvent(hidden ? "hidein" : "hideout") } }
    }
    private var hiddenLayers: [String] = []
    private var hideWindows: [String] = ["80", "81", "82", "90"]
    private var hideAllowed = true

    /// A tap at a stage point.
    public func tap(at point: CGPoint) {
        interpreter.pointer = stage.logicalPointer(at: point)
        noteKey("1", "decide")
        if hidden { unhide(); return }
        if skipMode {
            skipMode = false
            return
        }
        if autoMode, autoStopByClick {
            autoMode = false
            return
        }
        if wait == .stop || wait == .click, let link = linkTarget(at: point) {
            if wait == .click { markRead() }
            wait = .none
            fire(link, interrupt: false)
            return
        }
        // The newer generation's buttons, at a [stop] or beside text. When its Lua decides
        // what a click does (it set the click-wait keys), text only moves on when the key
        // handler presses one of them.
        if interpreter.defersLuaCalls, wait == .stop || wait == .click {
            let point = touchPoint(near: point)
            if wait == .stop || stage.clickTarget(at: point) != nil || clickKeys != nil {
                pressButton(at: point)
                return
            }
        }
        switch wait {
        case .stop:
            let point = touchPoint(near: point)
            guard let (_, event) = stage.clickTarget(at: point) else {
                // A click on nothing: the script's own key-1 handler (Ne no Kami's hide screen
                // comes back with [setonpush key="1"]), or out of the right-click script, whose
                // hide mode leaves nothing on screen to tap.
                if press(key: "1") { return }
                if interpreter.inRightClickScript { rightClick() }
                return
            }
            wait = .none
            fire(event.attributes, interrupt: false)
        case .click, .time, .sound, .videoLayer:
            // On-screen buttons (MENU, quick save, ...) stay live while text waits; they
            // interrupt the wait and hand it back when they return.
            if case .click = wait, let (_, event) = stage.clickTarget(at: point) {
                savedWaits.append(wait)
                wait = .none
                fire(event.attributes, interrupt: true)
                return
            }
            advance()
        case .video, .none, .dialog:
            break
        }
    }

    /// A click on nothing (Enter, Space, a controller's A with no button picked): reads on,
    /// finishes a wait, brings hidden text back, or runs the game's own key-1 handler at a
    /// [stop], as a tap on an empty part of the stage does.
    public func decide() {
        tap(at: emptyPoint())
    }

    /// A stage point with no button, link or rollover under it (the bottom middle first,
    /// where the text is).
    private func emptyPoint() -> CGPoint {
        let w = stage.width, h = stage.height
        for fy in [0.85, 0.95, 0.75, 0.5, 0.25, 0.05] {
            for fx in [0.5, 0.3, 0.7, 0.1, 0.9] {
                let point = CGPoint(x: w * fx, y: h * fy)
                if stage.clickTarget(at: point) == nil, linkTarget(at: point) == nil,
                   stage.eventTarget(at: point, type: "rollover") == nil {
                    return point
                }
            }
        }
        return CGPoint(x: w / 2, y: h * 0.85)
    }

    /// The buttons and text links a player can press now (stage pixels): at a [stop], every
    /// button; while text waits, the on-screen ones (MENU, quick save, ...).
    public func focusTargets() -> [CGRect] {
        guard wait == .stop || wait == .click else { return [] }
        var frames = stage.eventFrames(types: wait == .stop ? ["click", "rollover"] : ["click"])
        for layer in messages.layers.values where layer.visible && !layer.pageHidden && !layer.links.isEmpty {
            frames += textRenderer.linkRects(layer).map(\.1)
        }
        let bounds = CGRect(x: 0, y: 0, width: stage.width, height: stage.height)
        // Not the screen-sized catch-alls some screens lay under their buttons.
        return frames.filter { $0.width >= 8 && $0.height >= 8 && bounds.intersects($0)
            && $0.width * $0.height < bounds.width * bounds.height * 0.6 }
    }

    /// The pointer over a stage point with no button down (a trackpad or mouse): moves the
    /// mouse position Lua frameworks poll (`e:getMousePoint`, NUKITASHI's button highlights)
    /// and, at a [stop], rolls the layer under it over and the one it left out, as the
    /// engine does on PC.
    public func hover(at point: CGPoint) {
        interpreter.pointer = stage.logicalPointer(at: point)
        guard wait == .stop else { return }
        let over = stage.eventTarget(at: point, type: "rollover") ?? stage.eventTarget(at: point, type: "rollout")
        guard over != hoveredLayer else { return }
        let left = hoveredLayer
        hoveredLayer = over
        if let left, let event = stage.events[left]?["rollout"], event.enabled {
            wait = .none
            fire(event.attributes, interrupt: false)
        }
        if wait == .stop, let over, let event = stage.events[over]?["rollover"], event.enabled {
            wait = .none
            fire(event.attributes, interrupt: false)
        }
    }

    /// A newer-generation button press. A finger has no hover, so the button under it is
    /// rolled over first, as the mouse would have; then its click; then the left button's own
    /// handler (key 1), which acts on the click the button noted: NUKITASHI's framework
    /// dispatches every button that way. Handlers that go nowhere leave the wait as it was
    /// ([stop], or the [@] beside text), as the engine runs events beside the script.
    private func pressButton(at point: CGPoint) {
        let waiting = wait
        let wasRevealing = messages.isRevealing
        func run(_ attributes: [String: String]) {
            guard wait == waiting else { return }
            wait = .none
            fire(attributes, interrupt: false)
        }
        let over = stage.eventTarget(at: point, type: "rollover")
        let clicked = stage.clickTarget(at: point)
        // A pure empty-stage tap leaves any hovered layer (e.g. a toolbar button or an unpinned
        // dockarea) so frameworks like Sakura no Uta don't swallow clicks while btn.cursor is set.
        if over == nil, clicked == nil, let left = hoveredLayer {
            hoveredLayer = nil
            if let event = stage.events[left]?["rollout"], event.enabled,
               event.attributes["file"] == nil, event.attributes["label"] == nil,
               interpreter.filterEvent(tagName: "lyevent", attributes: event.attributes) {
                run(event.attributes)
                if waiting == .click, case .time(_, true) = wait {
                    finishTweensNow()
                    wait = .click
                }
            }
        }
        if let id = over, id != hoveredLayer,
           let event = stage.events[id]?["rollover"], event.attributes["file"] == nil, event.attributes["label"] == nil {
            hoveredLayer = id
            run(event.attributes)
        }
        if let (_, event) = clicked { run(event.attributes) }
        let beforePlaying: Set<String> = (advanceThroughVoice && over == nil && clicked == nil && !wasRevealing && waiting == .click && !skipMode && !autoMode && !hidden)
            ? Set((media?.soundChannels ?? []).filter { media?.isSoundPlaying($0) == true })
            : []
        if let handler = keyHandlers["1"], handler["file"] == nil, handler["label"] == nil,
           interpreter.filterEvent(tagName: "setonpush", attributes: handler) {
            run(handler)
        }
        if !beforePlaying.isEmpty, !clickKeyPressed, wait == .click, waiting == .click, let media {
            let afterPlaying = Set(media.soundChannels.filter { media.isSoundPlaying($0) })
            if !beforePlaying.subtracting(afterPlaying).isEmpty {
                advance()
            }
        }
        // A touch has no resting pointer: roll the clicked button back out once the tap finishes
        // (unless it changed wait, entered auto/skip/hide, or was a rollover-only layer like dockarea).
        if let (clickedID, _) = clicked, hoveredLayer == clickedID {
            hoveredLayer = nil
            if wait == waiting, !skipMode, !autoMode, !hidden,
               let event = stage.events[clickedID]?["rollout"], event.enabled,
               event.attributes["file"] == nil, event.attributes["label"] == nil,
               interpreter.filterEvent(tagName: "lyevent", attributes: event.attributes) {
                run(event.attributes)
            }
        }
        if clickKeyPressed, wait == .click {
            clickKeyPressed = false
            advance()
        }
    }

    /// The point itself if a button takes it, else the nearest point within 16 stage pixels
    /// that one does (rings of 8 directions), else the point.
    private func touchPoint(near point: CGPoint) -> CGPoint {
        if stage.clickTarget(at: point) != nil { return point }
        for radius in stride(from: 4.0, through: 16, by: 4) {
            for step in 0 ..< 8 {
                let angle = Double(step) * .pi / 4
                let candidate = CGPoint(x: point.x + radius * cos(angle), y: point.y + radius * sin(angle))
                if stage.clickTarget(at: candidate) != nil {
                    interpreter.pointer = stage.logicalPointer(at: candidate)
                    return candidate
                }
            }
        }
        return point
    }

    public enum DragPhase { case began, moved, ended }

    /// A finger dragging on the stage: `lyevent` dragin / drag / dragout on the layer it
    /// started on (sliders), while the script waits on buttons.
    /// Sends mouse-wheel steps to the game (`steps > 0` = wheel up / older backlog,
    /// `steps < 0` = wheel down / newer backlog).
    @discardableResult
    public func wheel(steps: Int) -> Bool {
        guard steps != 0 else { return false }
        let key = steps > 0 ? "136" : "137"
        guard keyHandlers[key] != nil else { return false }
        // Keep wheel-down from advancing dialogue outside a UI/backlog wait.
        if steps < 0 && wait != .stop { return false }
        var handled = false
        for _ in 0 ..< min(abs(steps), 10) {
            if press(key: key) { handled = true }
        }
        return handled
    }

    public func drag(_ phase: DragPhase, at point: CGPoint) {
        interpreter.pointer = stage.logicalPointer(at: point)
        switch phase {
        case .began:
            dragLayer = stage.eventTarget(at: point, type: "dragin") ?? stage.eventTarget(at: point, type: "drag")
            draggedLayer = stage.draggableLayer(at: point)
            lastDragPoint = point
            wheelDragAccum = 0
            // Full-screen draggable layers (e.g. backlog drag overlays) scroll natively via the
            // game's wheel keys (136/137) so touch drags stay 1:1 even after rollover/cursor use.
            if wait == .stop, let layer = draggedLayer,
               layer.width >= stage.width * 0.8, layer.height >= stage.height * 0.8,
               keyHandlers["136"] != nil, keyHandlers["137"] != nil {
                wheelDragActive = true
                return
            }
            wheelDragActive = false
            fireDrag("dragin")
        case .moved:
            if wheelDragActive, let last = lastDragPoint {
                wheelDragAccum += Double(point.y - last.y)
                lastDragPoint = point
                let stepHeight = max(56.0, stage.height / 12.0)
                let steps = Int(wheelDragAccum / stepHeight)
                if steps != 0 {
                    wheelDragAccum -= Double(steps) * stepHeight
                    _ = wheel(steps: steps)
                }
                return
            }
            if let layer = draggedLayer, let last = lastDragPoint {
                let delta = stage.localDragDelta(for: layer, delta: CGSize(width: point.x - last.x, height: point.y - last.y))
                stage.drag(layer, by: delta)
            }
            lastDragPoint = point
            fireDrag("drag")
        case .ended:
            let wasWheelDrag = wheelDragActive
            wheelDragActive = false
            wheelDragAccum = 0
            if !wasWheelDrag { fireDrag("dragout") }
            dragLayer = nil
            draggedLayer = nil
            lastDragPoint = nil
        }
    }

    private var dragLayer: String?
    /// A `draggable` layer following the finger.
    private var draggedLayer: ArtemisLayer?
    private var lastDragPoint: CGPoint?
    private var wheelDragActive = false
    private var wheelDragAccum: Double = 0

    /// Whether a drag starting here would move something (sliders, draggable layers).
    public func canDrag(at point: CGPoint) -> Bool {
        wait == .stop && (stage.eventTarget(at: point, type: "dragin") ?? stage.eventTarget(at: point, type: "drag")) != nil
            || stage.draggableLayer(at: point) != nil
    }

    private func fireDrag(_ type: String) {
        guard wait == .stop, let id = dragLayer, let event = stage.events[id]?[type], event.enabled else { return }
        wait = .none
        fire(event.attributes, interrupt: false)
    }

    /// A video layer's decoder, with its `_m` alpha video when the game has one.
    func openVideoLayer(_ file: String, loop: Bool) -> ArtemisVideo? {
        func open(_ path: String) -> ArtemisVideo? {
            let ext = (path as NSString).pathExtension
            return fileSystem.url(path).flatMap { ArtemisVideo(url: $0, loop: loop) }
                ?? (try? fileSystem.data(path)).flatMap { $0.flatMap { ArtemisVideo(data: $0, fileExtension: ext, loop: loop) } }
        }
        guard let video = open(file) else { return nil }
        let ext = (file as NSString).pathExtension
        let maskPath = (file as NSString).deletingPathExtension + "_m" + (ext.isEmpty ? "" : "." + ext)
        if fileSystem.file(maskPath) != nil { video.mask = open(maskPath) }
        return video
    }

    /// Ends the current wait the way a plain tap does (advance text, skip a wait).
    public func advance() {
        switch wait {
        case let .sound(_, skippable):
            guard skippable else { return }
            wait = .none
            runInterpreter()
            if advanceThroughVoice, wait == .click, !messages.isRevealing {
                advance()
            }
        case let .videoLayer(_, skippable):
            guard skippable else { return }
            wait = .none
            runInterpreter()
        case let .time(_, skippable):
            guard skippable else { return }
            finishTweensNow()
            wait = .none
            runInterpreter()
        case .click:
            if messages.isRevealing {
                messages.revealAll()
                return
            }
            markRead()
            wait = .none
            if overflowPageBreak {
                overflowPageBreak = false
                recordHistory()
                if writeBacklog { recordBacklogPage(messages.currentLayer) }
                messages.clear()
            }
            if let rest = pendingText {
                pendingText = nil
                if case .wait = show(text: rest, interpreter: interpreter) { return }
            }
            runInterpreter()
        default:
            break
        }
    }

    /// Right-click (two-finger tap on iOS): opens the game's right-click script (its menu),
    /// or inside it, leaves. Ignored during transitions and movies, or when the game turned
    /// right-click off.
    public func rightClick() {
        noteKey("2", "decide")
        noteKey("2", "downEdge")
        noteKey("2", "upEdge")
        // A key handler on the right button (key 2) takes precedence, e.g. menus bind it to
        // their *leave.
        if press(key: "2") { return }
        // `[rclick allow=0]` stops the right-click script from opening, not from closing:
        // Ne no Kami's hides the text with a macro that turns it off, then waits for the
        // right-click that ends it.
        guard rightClickAllowed || interpreter.inRightClickScript else { return }
        switch wait {
        case .click, .stop:
            if !interpreter.inRightClickScript { savedWaits.append(wait) }
            wait = .none
            do {
                try interpreter.rightClick(file: rightClickFile)
            } catch {
                record("right-click failed: \(error)")
            }
            runInterpreter()
        default:
            break
        }
    }

    /// Runs a `[setonpush]` key handler, if one is set. Returns whether one ran.
    @discardableResult
    public func press(key: String) -> Bool {
        guard let handler = keyHandlers[key] else { return false }
        noteKey(key, "decide")
        return fireHandler(handler, tagName: "setonpush")
    }

    /// Runs a `setonpush`-style handler (keys, engine events): as an interrupt during text
    /// and timed waits (returning to them when `call=1`), as a jump/call at a stop.
    @discardableResult
    private func fireHandler(_ attributes: [String: String], tagName: String) -> Bool {
        var handler = attributes
        guard interpreter.filterEvent(tagName: tagName, attributes: handler) else { return true }
        switch wait {
        case .click, .stop, .time:
            let interrupt = wait != .stop
            if interrupt, handler["call"] == "1" || interpreter.returnsToWait(handler, interrupt: true) { savedWaits.append(wait) }
            if !interrupt, handler["call"] != "1" { handler["call"] = "0" }
            wait = .none
            fire(handler, interrupt: interrupt)
            return true
        default:
            return false
        }
    }

    private func fire(_ attributes: [String: String], interrupt: Bool) {
        do {
            try interpreter.fireEvent(attributes, interrupt: interrupt)
        } catch {
            record("event failed: \(error)")
        }
        runInterpreter()
    }

    public func videoFinished() {
        guard wait == .video else { return }
        wait = .none
        runInterpreter()
    }

    private func finishTweensNow() {
        stage.update(time: now + 1_000_000)
    }

    /// User actions requested by `[exec]`, run once the script has yielded.
    private var pendingExec: ((ArtemisPlayer) -> Void)?

    private func finishDebugSkip() {
        debugSkipActive = false
        debugSkipRemaining = 0
        guard interpreter.luaEventHandlers["onDebugSkipOut"] != nil else { return }
        let savedWait = wait
        wait = .none
        let ran = interpreter.callLuaEvent("onDebugSkipOut", resumeIfWaiting: true)
        if ran {
            if wait == .none { runInterpreter() }
        } else {
            wait = savedWait
        }
    }

    private func runInterpreter() {
        defer {
            if let action = pendingExec {
                pendingExec = nil
                action(self)
            }
        }
        let state = Self.drainPool { interpreter.run(maxSteps: 5_000_000) }
        switch state {
        case let .failed(message):
            failure = message
            record("FAILED: \(message)")
        case .finished:
            record("script finished")
        case .running:
            record("step budget exhausted at \(interpreter.location)")
        case .waiting(ArtemisInterpreter.interruptReturned):
            // A button or the right-click menu returned: back to the wait it interrupted.
            wait = savedWaits.popLast() ?? .none
            if wait == .none { runInterpreter() }
        case let .waiting(reason):
            if traceWaits { record("trace: wait \(reason) at \(interpreter.location)") }
        }
    }

    /// Logs every wait the script stops at (debug).
    public var traceWaits = false

    private func record(_ message: String) {
        log.append(message)
        if log.count > 500 { log.removeFirst(log.count - 500) }
        onLog?(message)
    }

    // MARK: ArtemisHost

    public func log(_ message: String) {
        record(message)
    }

    /// getScriptStatus numbers (e:getScriptStatus).
    private var scriptStatus: Int {
        if hidden { return 5 }
        switch wait {
        case .none: return 0
        case .click: return 1
        case let .time(_, skippable): return skippable ? 2 : 4
        case .stop: return 3
        case .video: return 7
        case .dialog: return 9
        case .sound, .videoLayer: return 1
        }
    }

    public func luaQuery(_ name: String, _ arguments: [String], interpreter: ArtemisInterpreter) -> String? {
        if name == "debugSkip" {
            let count = Int(arguments.first.flatMap(Double.init) ?? 0)
            if count > 0 {
                debugSkipActive = true
                debugSkipRemaining = count
            } else {
                debugSkipActive = false
                debugSkipRemaining = 0
            }
            return nil
        }
        let us = "\u{1F}", rs = "\u{1E}"
        let first = arguments.first ?? ""
        switch name {
        case "now":
            return ArtemisValue.format(now.rounded())
        case "frame":
            return String(frameNumber)
        case "status":
            return String(scriptStatus)
        case "setStatus":
            // Only the documented safe use: stopped -> running.
            if first == "0", wait == .stop || wait == .click {
                wait = .none
                pendingExec = { $0.runInterpreter() }
            }
            return nil
        case "waitReason":
            var fields: [String] = []
            switch wait {
            case let .time(until, _): fields += ["time", ArtemisValue.format(until.rounded())]
            case .click where messages.isRevealing: fields += ["textTween", "1"]
            case let .sound(id, _): fields += ["sound", id]
            case let .videoLayer(id, _): fields += ["video", id]
            default: break
            }
            return fields.joined(separator: us)
        case "key":
            let kind = first, key = arguments.count > 1 ? arguments[1] : ""
            if let override = keyOverrides[key] ?? keyOverrides["*"] {
                let bit = ["push": 1, "down": 2, "downEdge": 4, "upEdge": 8, "decide": 16][kind] ?? 0
                return override & bit != 0 ? "1" : "0"
            }
            switch kind {
            case "down": return keysDown.contains(key) ? "1" : "0"
            case "push": return keysDown.contains(key) || frameEdges["downEdge"]?.contains(key) == true ? "1" : "0"
            default:
                // On touch screens a tap decides on release.
                return frameEdges[kind]?.contains(key) == true ? "1" : "0"
            }
        case "overrideKey":
            let key = first.isEmpty ? "*" : first
            if arguments.count > 1, let status = Double(arguments[1]).map({ Int(saturating: $0) }), status >= 0 {
                keyOverrides[key] = status
                if status == 32, clickKeys?.contains(key) == true { clickKeyPressed = true }
            } else {
                keyOverrides[key] = nil
            }
            return nil
        case "touchCount":
            return String(touches.count)
        case "touches":
            return touches.map { "\($0.key)\(us)\(Int($0.value.x))\(us)\(Int($0.value.y))" }.joined(separator: rs)
        case "saveToMemory":
            let state = checkpoint ?? captureState(wait: savedWaits.first ?? wait)
            return (try? JSONEncoder().encode(state)).flatMap { String(data: $0, encoding: .utf8) }
        case "loadFromMemory":
            if let data = first.data(using: .utf8), let state = try? JSONDecoder().decode(ArtemisSaveState.self, from: data) {
                pendingExec = { player in
                    if player.restore(state, transition: nil) { player.runInterpreter() }
                }
            }
            return nil
        case "pngComments":
            let data = (try? fileSystem.data(first)) ?? resolveSavePath(first).flatMap { FileManager.default.contents(atPath: $0.path) }
            return data.map { Self.pngComments($0).flatMap { [$0.key, $0.value] }.joined(separator: us) }
        case "bindSurface":
            _ = stage.image(first)
            return nil
        case "unbindSurface":
            // The stage's image cache keeps what it decoded; nothing to release here.
            return nil
        case "touchHold":
            return nil
        case "clipboard":
            media?.copyToClipboard(String(first.prefix(Self.clipboardLimit)))
            return nil
        case "openURL":
            if let url = Self.webURL(first) { media?.openURL(url) }
            return nil
        default:
            if reportedLuaQueries.insert(name).inserted { record("unsupported Lua query \(name)") }
            return nil
        }
    }

    /// e:overrideKey statuses by key id ("*" = every key).
    private var keyOverrides: [String: Int] = [:]
    /// The newer generation's click-wait keys (`keyconfig role=0`); nil: any tap advances.
    private var clickKeys: Set<String>?
    /// One of them was pressed by the game's Lua: the click wait gives way on this frame.
    private var clickKeyPressed = false
    private var reportedLuaQueries: Set<String> = []

    /// tEXt chunks of a PNG (keyword -> text).
    static func pngComments(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        var offset = 8
        let bytes = [UInt8](data)
        while offset + 8 <= bytes.count {
            let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            let type = String(bytes: bytes[offset + 4 ..< offset + 8], encoding: .ascii) ?? ""
            let start = offset + 8
            guard start + length <= bytes.count else { break }
            if type == "tEXt", let zero = bytes[start ..< start + length].firstIndex(of: 0) {
                let key = String(decoding: bytes[start ..< zero], as: UTF8.self)
                let value = String(decoding: bytes[(zero + 1) ..< (start + length)], as: UTF8.self)
                result[key] = value
            }
            if type == "IEND" { break }
            offset = start + length + 4
        }
        return result
    }

    /// Backslash escapes in prose: `\;` `\@` `\ ` stand for the character itself (a leading
    /// `;` would be a comment, a bare `@` a click wait). `\@` becomes a placeholder so the
    /// click-wait split below leaves it alone.
    static func unescape(_ text: String) -> String {
        guard text.contains("\\") else { return text }
        var result = ""
        var escaped = false
        for character in text {
            if escaped {
                result.append(character == "@" ? "\u{E000}" : character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                result.append(character)
            }
        }
        return result
    }

    public func show(text raw: String, interpreter: ArtemisInterpreter) -> ArtemisTagOutcome {
        noteTextPosition()
        let text = Self.unescape(raw)
        // `@` in prose waits for a click.
        var head = text, rest: String?
        if let at = text.firstIndex(of: "@") {
            head = String(text[..<at])
            rest = String(text[text.index(after: at)...])
        }
        printProse(head.replacingOccurrences(of: "\u{E000}", with: "@"))
        // A page too long for its box waits for a click and continues on a new page.
        let layer = messages.currentLayer
        if let offset = textRenderer.overflowOffset(layer) {
            let overflow = layer.truncate(atUTF16: offset).replacingOccurrences(of: "@", with: "\\@")
            messages.touch(layer)
            pendingText = overflow.trimmingCharacters(in: .newlines) + (rest.map { "@" + $0 } ?? "")
            overflowPageBreak = true
            wait = .click
            return .wait("click")
        }
        if let rest {
            pendingText = rest.isEmpty ? nil : rest
            wait = .click
            return .wait("click")
        }
        return .done
    }

    /// The click wait ends a page that overflowed: clear it before the rest.
    private var overflowPageBreak = false

    /// Prose is a `print` to the engine, so the game's print tag filter (read-text colour,
    /// name substitution) sees each stretch between click waits first.
    private func printProse(_ text: String) {
        guard !text.isEmpty else { return }
        let tag = ArtemisTag(name: "print", attributes: ["data": text], order: ["data"])
        if (try? interpreter.filterTag(tag)) == true { return }
        messages.append(text)
    }

    /// The stage with message text on top (headless snapshots).
    public func renderSnapshot(scale: Double = 1) -> CGImage? {
        guard let base = stage.render(scale: scale) else { return nil }
        let w = base.width, h = base.height
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return base }
        context.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
        context.translateBy(x: 0, y: CGFloat(h))
        context.scaleBy(x: scale, y: -scale)
        // Layered message layers were drawn in the tree; the rest go on top.
        for layer in messages.layers.values.sorted(by: { $0.id < $1.id }) where !layer.layered { textRenderer.draw(layer, in: context) }
        return context.makeImage()
    }

    /// Message text as the Metal renderer draws it: each layer's text drawn over the stage at
    /// `scale` (redrawn when the layer changes), and how much of it has typed out. A page
    /// still typing comes as two images, its even and its odd lines, so revealing one line
    /// down to its descenders can't uncover the line under it.
    public func metalTexts(scale: Double) -> [ArtemisMetalRenderer.Text] {
        var texts: [ArtemisMetalRenderer.Text] = []
        for (id, layer) in messages.layers.sorted(by: { $0.key < $1.key }) {
            guard !layer.text.isEmpty, !layer.pageHidden else {
                textImages[id] = nil
                continue
            }
            let count = Int(saturating: layer.revealed)
            let typing = count < layer.text.count
            let hasParityCache = (textImages[id + "#0"]?.revision == layer.revision)
                || (textImages[id + "#1"]?.revision == layer.revision)
            let parities: [Int?] = (typing || hasParityCache) ? [0, 1] : [nil]
            for parity in parities {
                let key = id + (parity.map { "#\($0)" } ?? "")
                let image: CGImage
                let origin: CGPoint
                let size: CGSize?
                if let cached = textImages[key], cached.revision == layer.revision, cached.scale == scale {
                    image = cached.image
                    origin = cached.origin
                    size = cached.size
                } else if layer.layered {
                    guard let drawn = textRenderer.imageWithOrigin(for: layer, stageWidth: stage.width, stageHeight: stage.height,
                                                                   scale: scale, parity: parity) else { continue }
                    textImages[key] = (layer.revision, scale, drawn.image, drawn.origin, drawn.size)
                    image = drawn.image
                    origin = drawn.origin
                    size = drawn.size
                } else {
                    guard let drawn = textRenderer.image(for: layer, stageWidth: stage.width, stageHeight: stage.height,
                                                         scale: scale, parity: parity) else { continue }
                    textImages[key] = (layer.revision, scale, drawn, .zero, nil)
                    image = drawn
                    origin = .zero
                    size = nil
                }
                let info = typing ? textRenderer.revealInfo(for: layer, revealed: layer.revealed, parity: parity) : nil
                texts.append(ArtemisMetalRenderer.Text(id: id, image: image, reveal: info?.rects, revealFeathers: info?.feathers,
                                                       layered: layer.layered, origin: origin, size: size))
            }
            // Drop unused cache form only when starting a fresh typing page or rendering an already-complete page.
            if typing {
                textImages[id] = nil
            } else if !hasParityCache {
                textImages[id + "#0"] = nil
                textImages[id + "#1"] = nil
            }
        }
        return texts
    }
    private var textImages: [String: (revision: Int, scale: Double, image: CGImage, origin: CGPoint, size: CGSize?)] = [:]
    private var lastAppliedTextScale: Double = 1.0
    private var lastAppliedTextExtraHeight: Double = 0.0

    /// Updates dialogue/speaker font scaling and invalidates cached text bitmaps.
    public func updateTextScale(_ scale: Double) {
        let clamped = max(0.75, min(1.60, scale))
        textRenderer.textScale = clamped
        if abs(clamped - lastAppliedTextScale) > 0.002 {
            lastAppliedTextScale = clamped
            textImages = [:]
        }
    }

    private func setTextExtraBottomHeight(_ extra: Double) {
        let clamped = max(0, extra)
        textRenderer.extraBottomHeight = clamped
        if abs(clamped - lastAppliedTextExtraHeight) > 0.5 {
            lastAppliedTextExtraHeight = clamped
            textImages = [:]
        }
    }

    /// Current unscaled base font size of the main dialogue textbox layer (excluding nameplates).
    public var dialogueFontSize: Double? {
        var best: Double = 0
        for (id, layer) in messages.layers {
            let lower = id.lowercased()
            if lower.contains("name") || lower.contains("log") || lower.contains("save")
                || lower.contains("conf") || lower.contains("cfg") || lower.contains("title") {
                continue
            }
            if let dlg = frameworkDialogRoot, id == dlg || id.hasPrefix(dlg + ".") { continue }
            if let menu = lastMenuRoot, id == menu || id.hasPrefix(menu + ".") { continue }
            let isMW: Bool
            if let mw = frameworkMessageRoot {
                isMW = (id == mw || id.hasPrefix(mw + "."))
            } else {
                isMW = !layer.layered || hideWindows.contains(where: { !$0.isEmpty && (id == $0 || id.hasPrefix($0 + ".")) })
            }
            if isMW {
                let sz = layer.layoutFont.size
                if sz > best { best = sz }
            }
        }
        return best > 0 ? best : nil
    }

    private func shouldScaleMessageLayer(_ layer: ArtemisMessages.Layer) -> Bool {
        let id = layer.id
        if id == "backlog" || id.hasPrefix("backlog") || id.hasPrefix("smooth_backlog") { return false }
        if let dlg = frameworkDialogRoot, id == dlg || id.hasPrefix(dlg + ".") { return false }
        // Scale the original discrete backlog's text layers when backlog is open.
        if let menu = lastMenuRoot, id == menu || id.hasPrefix(menu + ".") {
            return id.contains(".bt.tx.") && isNativeBacklogOpen
        }
        if layer.layered {
            if let mw = frameworkMessageRoot, id == mw || id.hasPrefix(mw + ".") { return true }
            if hideWindows.contains(where: { !$0.isEmpty && (id == $0 || id.hasPrefix($0 + ".")) }) { return true }
            return false
        }
        let lower = id.lowercased()
        for skip in ["log", "conf", "cfg", "save", "load", "title", "menu", "dlg"] {
            if lower.contains(skip) { return false }
        }
        return true
    }

    /// Text that isn't layered shows unless the reader hid it (`[hide]`, Shiori's hide). Games
    /// hide it themselves through each message layer ([sceout], `visible`, alpha), which the
    /// text renderer follows; full runs of Ne no Kami and Memory's Dogma never show text
    /// with their window hidden.
    public var messageTextVisible: Bool { !hidden }

    /// A pixel shader `lyshader` names, as Metal. Windows builds load HLSL (`system/shader/pc`)
    /// or compiled shaders; the same effects ship as GLSL ES for the mobile and Switch builds
    /// (`mb`, `sw`), which translate. Nil when there's none (built-in effects stand in).
    private func shaderProgram(file: String) -> ArtemisShaderProgram? {
        let path = file.replacingOccurrences(of: "\\", with: "/")
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let folder = (path as NSString).deletingLastPathComponent
        var candidates = [folder + "/" + name + ".glsl"]
        for platform in ["mb", "sw"] { candidates.append("system/shader/\(platform)/\(name).glsl") }
        for candidate in candidates {
            guard let data = try? fileSystem.data(candidate), let source = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .shiftJIS) else { continue }
            if let program = ArtemisShaderProgram(glsl: source) { return program }
            record("shader \(candidate) didn't translate")
        }
        return nil
    }

    public func perform(_ tag: ArtemisTag, interpreter: ArtemisInterpreter) -> ArtemisTagOutcome {
        switch tag.name {
        case "lyc":
            stage.create(tag)
        case "lyshader":
            guard let id = tag["id"] else { break }
            stage.shaderPrograms[id] = tag["file"].flatMap(shaderProgram(file:))
        case "lyprop":
            if let id = tag["id"], id.hasPrefix("~") {
                // A message layer ("~" alone is the default one).
                let layer = messages.layer(id == "~" ? "default" : String(id.dropFirst()))
                layer.offsetX = tag.number("left", default: layer.offsetX)
                layer.offsetY = tag.number("top", default: layer.offsetY)
                layer.alpha = max(0, min(255, tag.number("alpha", default: layer.alpha)))
                if let visible = tag["visible"] { layer.visible = visible != "0" }
                messages.touch(layer)
            } else if tag["id"] == "!" {
                var attributes = tag.attributes
                attributes["id"] = ""
                stage.setProperties(ArtemisTag(name: "lyprop", attributes: attributes, order: tag.order))
            } else {
                stage.setProperties(tag)
            }
        case "lydel":
            stage.deleteLayer(tag["id"] ?? "")
        case "lytween":
            let end = stage.tween(tag, now: now)
            if tag["sync"] == "1", end.isFinite { return waitTime(until: end, skippable: tag["input"] == "1") }
        case "lytweendel":
            stage.deleteTweens(tag)
        case "tweenset":
            stage.beginTweenSet(now: now)
        case "/tweenset":
            stage.endTweenSet()
        case "anime":
            stage.anime(tag, now: now)
        case "lyedit":
            stage.edit(tag)
        case "lydrag":
            // Start dragging this layer with the finger that's down (sliders jump to it).
            if let id = tag["id"], !touches.isEmpty, let layer = stage.layer(id) { draggedLayer = layer }
        case "lyevent":
            stage.event(tag)
        case "lyevent_enable":
            stage.event(tag, enable: true)
        case "lyevent_disable":
            stage.event(tag, enable: false)
        case "flip":
            stage.present(transition: nil)
        case "trans":
            stage.present(transition: tag)
            let time = tag.number("time")
            // input: omitted or 1 lets a tap skip; 0 and 2 don't (2 only yields to skip mode).
            if time > 0 { return waitTime(until: now + time, skippable: tag["input"] == nil || tag["input"] == "1") }
        case "wait":
            if let id = tag["video"] {
                guard stage.isVideoPlaying(id), !skipMode else { return .done }
                wait = .videoLayer(id, skippable: tag["input"] == "1")
                return .wait("video")
            }
            if let id = tag["se"] ?? tag["voice"] {
                let playing = media?.isSoundPlaying(id) ?? false
                guard let media, playing, !skipMode else {
                    if !skipMode { record("[ShioriLoad] wait se=\(id) done immediately (playing=\(playing))") }
                    return .done
                }
                record("[ShioriLoad] wait se=\(id) started")
                wait = .sound(id, skippable: tag["input"] == "1")
                return .wait("sound")
            }
            let time = tag.number("time")
            // input: 1 lets a tap end it; omitted/0 and 2 don't.
            if time > 0 { return waitTime(until: now + time, skippable: tag["input"] == "1") }
        case "reset":
            pendingExec = { $0.resetEngine() }
            return .wait("reset")
        case "file":
            switch tag["command"] {
            case "copy":
                if let src = tag["src"], let dst = tag["dst"], let target = resolveSavePath(dst) {
                    let data = (try? fileSystem.data(src)) ?? resolveSavePath(src).flatMap { FileManager.default.contents(atPath: $0.path) }
                    try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? data?.write(to: target, options: .atomic)
                }
            case "delete":
                // Only inside the save folder: games delete their own temporary saves.
                if let target = tag["target"], let url = resolveSavePath(target),
                   url.path != saveRoot.standardizedFileURL.path {
                    try? FileManager.default.removeItem(at: url)
                }
            default:
                break
            }
        case "setonclick", "setonrollover", "setonrollout", "setondrag", "setondragin", "setondragout":
            // Older spellings of [lyevent mode=init type=...].
            var attributes = tag.attributes
            attributes["type"] = String(tag.name.dropFirst(5))
            attributes["mode"] = "init"
            stage.event(ArtemisTag(name: "lyevent", attributes: attributes, order: Array(attributes.keys)))
        case "delonclick", "delonrollover", "delonrollout", "delondrag", "delondragin", "delondragout":
            var attributes = tag.attributes
            attributes["type"] = String(tag.name.dropFirst(5))
            attributes["mode"] = "reset"
            stage.event(ArtemisTag(name: "lyevent", attributes: attributes, order: Array(attributes.keys)))
        case "setonautomodein", "setonautomodeout", "setoncommandskipin", "setoncommandskipout",
             "setoncontrolskipin", "setoncontrolskipout", "setonhidein", "setonhideout", "setonbacklogin",
             "setonbacklogout", "setondirchg", "setonwindowbutton":
            var attributes = tag.attributes
            if attributes["file"] == nil, attributes["label"] != nil, let cur = interpreter.currentFile {
                attributes["file"] = cur
            }
            engineHandlers[String(tag.name.dropFirst(5))] = attributes
        case "delonautomodein", "delonautomodeout", "deloncommandskipin", "deloncommandskipout",
             "deloncontrolskipin", "deloncontrolskipout", "delonhidein", "delonhideout", "delonbacklogin",
             "delonbacklogout", "delondirchg", "delonwindowbutton":
            engineHandlers[String(tag.name.dropFirst(5))] = nil
        case "setonsoundfinish":
            engineHandlers["soundfinish:" + (tag["id"] ?? "")] = tag.attributes
        case "delonsoundfinish":
            engineHandlers["soundfinish:" + (tag["id"] ?? "")] = nil
        case "setonvideofinish":
            engineHandlers["videofinish:" + (tag["id"] ?? "")] = tag.attributes
        case "delonvideofinish":
            engineHandlers["videofinish:" + (tag["id"] ?? "")] = nil
        case "lyrename":
            if let id = tag["id"], let to = tag["to"] { stage.rename(id, to: to) }
        case "alreadyread":
            alreadyReadEnabled = tag["mode"] != "0"
        case "writebacklog":
            writeBacklog = tag["mode"] == "1"
        case "backlog":
            if let allow = tag["allow"] { backlogAllowed = allow != "0" }
            if let includeFont = tag["includefont"] { backlogIncludesFont = includeFont != "0" }
            if tag["clear"] == "1" { backlogPages.removeAll() }
        case "backloglayer":
            backlogLayer(tag)
        case "openbrowser":
            if let url = tag["url"].flatMap(Self.webURL) { media?.openURL(url) }
        case "vibrate":
            media?.vibrate()
        case "callnative":
            // Native plug-ins (a Windows Steam wrapper, say) don't exist here: answer empty.
            if let result = tag["result"] { interpreter.variables[result] = "" }
        case "httpget", "httppost":
            // No network for game scripts: report a failed request.
            if let result = tag["result"] ?? tag["name"] { interpreter.variables[result] = "" }
            if let status = tag["status"] { interpreter.variables[status] = "0" }
        case "purchase":
            if let result = tag["result"] ?? tag["name"] { interpreter.variables[result] = "0" }
        case "system:get_backlog_size":
            interpreter.variables[tag["name"] ?? ""] = String(backlogPages.count)
        case "system:get_backlog_tags":
            let name = tag["name"] ?? ""
            let index = Int(saturating: tag.number("page"))
            let page = index >= 0 && index < backlogPages.count ? backlogPages[index] : []
            let tags = tag["allfont"] == "1" ? page : page.filter { !$0.hasPrefix("font,") }
            for (i, data) in tags.enumerated() { interpreter.variables["\(name).\(i)"] = data }
            interpreter.variables["\(name).size"] = String(tags.count)
        case "system:get_message_tags":
            let name = tag["name"] ?? ""
            let layer = tag["id"].map(messages.layer) ?? messages.currentLayer
            let tags = pageTags(layer, includeFont: tag["allfont"] == "1")
            for (i, data) in tags.enumerated() { interpreter.variables["\(name).\(i)"] = data }
            interpreter.variables["\(name).size"] = String(tags.count)
        case "system:get_message_layer_width":
            interpreter.variables[tag["name"] ?? ""] = ArtemisValue.format(textRenderer.measure(messages.currentLayer).width.rounded())
        case "system:get_message_layer_height":
            interpreter.variables[tag["name"] ?? ""] = ArtemisValue.format(textRenderer.measure(messages.currentLayer).height.rounded())
        case "system:get_message_layer_line_width":
            interpreter.variables[tag["name"] ?? ""] = ArtemisValue.format(textRenderer.measure(messages.currentLayer).lastLineWidth.rounded())
        case "system:get_message_layer_indent_nest":
            interpreter.variables[tag["name"] ?? ""] = "0"
        case "system:get_sound_info":
            let name = tag["name"] ?? ""
            func store(_ prefix: String, _ info: (playing: Bool, gain: Double, pan: Double)?) {
                interpreter.variables[prefix + "playing"] = info?.playing == true ? "1" : "0"
                if let info {
                    interpreter.variables[prefix + "gain"] = ArtemisValue.format(info.gain.rounded())
                    interpreter.variables[prefix + "pan"] = ArtemisValue.format(info.pan.rounded())
                }
            }
            if let id = tag["id"] {
                store(name + ".", media?.soundInfo(id))
            } else {
                store(name + ".", media?.soundInfo(nil))
                let channels = media?.soundChannels ?? []
                for (i, id) in channels.enumerated() {
                    interpreter.variables["\(name).\(i).id"] = id
                    store("\(name).\(i).", media?.soundInfo(id))
                }
                interpreter.variables["\(name).size"] = String(channels.count)
            }
        case "system:get_font":
            interpreter.variables["\(tag["name"] ?? "").size"] = "0"
        case "setonpush":
            guard let key = tag["key"] else { break }
            var attributes = tag.attributes
            if attributes["handler"] == nil { attributes["key"] = nil }  // A handler is told its key.
            // In the newer generation a handler alone (`handler=calllua`, NUKITASHI's key
            // dispatch) counts too.
            if attributes["file"] == nil, attributes["label"] == nil, attributes["handler"] == nil || !interpreter.defersLuaCalls {
                keyHandlers[key] = nil
            } else {
                keyHandlers[key] = attributes
            }
        case "delonpush":
            if let key = tag["key"] { keyHandlers[key] = nil }
        case "dialog":
            let varname = tag["varname"], textField = tag["textfield"]
            guard let media else {
                // Headless: answer OK.
                if let varname { interpreter.variables[varname] = "1" }
                return .done
            }
            wait = .dialog
            if traceWaits { record("trace: dialog \(tag["title"] ?? "") — \(tag["message"] ?? "")") }
            media.presentDialog(title: tag["title"] ?? "", message: tag["message"] ?? tag["messagae"] ?? "",
                                cancellable: varname != nil, textField: textField != nil) { [weak self] ok, text in
                guard let self, self.wait == .dialog else { return }
                if let varname { self.interpreter.variables[varname] = ok ? "1" : "0" }
                if let textField, let text {
                    let limit = tag["textfieldsize"].flatMap(Int.init)
                    self.interpreter.variables[textField] = limit.map { String(text.prefix($0)) } ?? text
                }
                self.wait = .none
                self.runInterpreter()
            }
            return .wait("dialog")
        case "save":
            if let file = tag["file"] {
                save(to: file)
            } else if interpreter.defersLuaCalls {
                // No file: the system data only (the newer generation's syssave, after its
                // Lua has put sys/gscr/conf into g. variables).
                writeGlobals()
            } else {
                save(to: "save.dat")
            }
        case "autosave":
            // The game's word on whether the PC engine may autosave on suspend; Shiori keeps
            // no place of its own, so nothing follows it.
            break
        case "load":
            record("[ShioriLoad] tag load file=\(tag["file"] ?? "nil")")
            if load(from: tag["file"] ?? "save.dat", transition: tag) {
                if wait == .none, interpreter.defersLuaCalls { return .done }
                return .wait("loaded")
            }
        case "takess":
            screenshot = renderSnapshot()
        case "savess":
            if let screenshot, let file = tag["file"] {
                // The engine adds .png (save screens look for "<name>.png").
                let name = (file as NSString).pathExtension.isEmpty ? file + ".png" : file
                if let url = resolveSavePath(name) {
                    writePNG(screenshot, to: url, width: tag["width"].flatMap(Int.init), height: tag["height"].flatMap(Int.init))
                }
            }
        case "exec":
            switch tag["command"] {
            case "rclick": pendingExec = { $0.rightClick() }
            case "automode": setAutoMode(tag["mode"] != "0")
            case "skip": setSkipMode(tag["mode"].map { $0 != "0" } ?? !skipMode)
            case "hide": pendingExec = { $0.toggleHide() }
            case "backlog": pendingExec = { $0.requestBacklog() }
            default: break
            }
        case "hide":
            if let allow = tag["allow"] { hideAllowed = allow != "0" }
            if let window = tag["window"], !window.isEmpty {
                hideWindows = window.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
        case "automode":
            if let allow = tag["allow"] {
                autoAllowed = allow != "0"
                if !autoAllowed { autoMode = false }
            }
            if let layer = tag["layer"] { autoModeLayer = layer.isEmpty ? nil : layer } else if tag["allow"] != nil { autoModeLayer = nil }
            if let value = tag["stopbyclick"] { autoStopByClick = value != "0" }
            if let value = tag["stopbystop"] { autoStopByStop = value != "0" }
        case "skip":
            if let allow = tag["allow"] {
                skipAllowed = allow != "0"
                if !skipAllowed { skipMode = false }
            }
            if let unread = tag["unread"] { skipUnread = unread == "1" }
        case "keyconfig" where interpreter.defersLuaCalls && tag["role"] == "0":
            // Role 0: the keys that answer a click wait. NUKITASHI sets only its virtual key
            // 124, which its Lua presses (e:overrideKey) when a click should advance.
            clickKeys = Set((tag["keys"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        case "rclick":
            if let allow = tag["allow"] { rightClickAllowed = allow != "0" }
            if let file = tag["file"], !file.isEmpty { rightClickFile = file }
        case "stop":
            wait = .stop
            return .wait("stop")
        case "@":
            // The newer generation's click wait, between clickStart and clickEnd.
            wait = .click
            return .wait("click")
        case "rp":
            recordHistory()
            let store = tag["backlog"].map { $0 == "1" } ?? writeBacklog
            if store { recordBacklogPage(messages.currentLayer) }
            messages.clear()
        case "rt":
            // omitblankline: no second newline in a row.
            if tag["omitblankline"] == "1", messages.currentLayer.text.hasSuffix("\n") || messages.currentLayer.text.isEmpty { break }
            messages.append("\n")
        case "scetween":
            if tag["mode"] == "init", tag["type"] == nil || tag["type"] == "in" {
                messages.currentLayer.charDelay = 0
            } else if tag["type"] == "in", tag["mode"] == "add", tag["param"] == "alpha" || tag["param"] == nil {
                messages.currentLayer.charDelay = max(0, tag.number("delay", default: 30))
            }
        case "sceout":
            messages.setPageHidden(true)
        case "scein":
            messages.setPageHidden(false)
        case "chgmsg":
            messages.change(to: tag["id"], push: tag["stack"] != "0")
            if let layered = tag["layered"], let id = tag["id"] {
                messages.setLayered(id, layered == "1")
                if layered == "1" { stage.placeMessageLayer(id) } else { stage.removeMessageLayer(id) }
            }
            if traceMessages { record("chgmsg \(tag["id"] ?? "?") stack=\(tag["stack"] ?? "1") at \(interpreter.location)") }
        case "/chgmsg":
            messages.change(to: nil)
            if traceMessages { record("/chgmsg -> \(messages.current) at \(interpreter.location)") }
        case "font":
            messages.setFont(tag)
            if let show = tag["show"]?.lowercased(), show == "none" || show == "0" {
                messages.currentLayer.charDelay = 0
            }
        case "/font":
            messages.popFont()
        case "fontinit":
            messages.resetFont()
        case "fontdefault":
            messages.setFont(tag, defaults: true)
            if let show = tag["show"]?.lowercased(), show == "none" || show == "0" {
                messages.currentLayer.charDelay = 0
            }
        case "ruby":
            messages.setRuby(tag["text"])
        case "/ruby":
            messages.setRuby(nil)
        case "link":
            messages.beginLink(tag.attributes)
        case "/link":
            messages.beginLink(nil)
        case "linkenable":
            messages.setLinksEnabled(true)
        case "linkdisable":
            messages.setLinksEnabled(false)
        case "indent":
            var pairs: [Character: Character] = [:]
            let characters = Array(tag["pair"] ?? "")
            var i = 0
            while i + 1 < characters.count {
                pairs[characters[i]] = characters[i + 1]
                i += 2
            }
            messages.indentPairs = pairs
            messages.indentNest = tag["nest"] == "1"
        case "glyph":
            glyph = (tag["layer"], tag["rplayer"], tag.number("left"), tag.number("top"),
                     tag.number("rpleft"), tag.number("rptop"), tag["homing"] == "1")
            lastGlyphState = ""
            updateGlyph()
        case "print":
            messages.append(Self.unescape(tag["data"] ?? "").replacingOccurrences(of: "\u{E000}", with: "@"))
        case "video":
            if pendingAutoLoadFile != nil { return .done }
            guard let file = tag["file"] else { return .done }
            let ext = (file as NSString).pathExtension
            if let id = tag["id"] {
                // A video layer: decoded here, frames shown on the stage.
                guard let video = openVideoLayer(file, loop: tag["loop"] == "1") else {
                    log("video layer \(file) can't be decoded; skipped")
                    return .done
                }
                stage.createVideo(id: id, file: file, video: video)
                return .done
            }
            let source: ArtemisVideoSource? = fileSystem.url(file).map { .file($0) }
                ?? (try? fileSystem.data(file)).flatMap { $0.map { .data($0, fileExtension: ext) } }
            if let source, let media, media.playVideo(source, finished: { [weak self] in
                self?.videoFinished()
            }) {
                wait = .video
                return .wait("video")
            }
        case "splay", "sstop", "sfade", "seplay", "sestop", "sefade", "voice", "vstop",
             "sxfade", "span", "sepan", "sfadein", "sfadeout", "sefadein", "sefadeout":
            // skippable=1 effects stay silent while skipping.
            if debugSkipActive, ["splay", "sfadein", "sxfade", "seplay", "sefadein", "voice"].contains(tag.name) { return .done }
            if skipMode, tag.name == "voice" || (tag.name == "seplay" && tag["loop"] != "1") { return .done }
            if ["splay", "sxfade", "sfadein"].contains(tag.name) { music = tag.attributes }
            if tag.name == "sstop" || tag.name == "sfadeout" { music = nil }
            media?.soundTag(tag) { [fileSystem] path in try? fileSystem.data(path) }
        case "system:get_layer_info":
            let name = tag["name"] ?? "li"
            if let id = tag["id"] {
                // One layer: name.left, name.width, ...
                for (key, value) in stage.layerInfo(style: "map") where key.hasPrefix(id + ".") {
                    let field = String(key.dropFirst(id.count + 1))
                    if !field.contains(".") { interpreter.variables["\(name).\(field)"] = value }
                }
            } else {
                for (key, value) in stage.layerInfo(style: tag["style"]) { interpreter.variables["\(name).\(key)"] = value }
            }
        case "system:get_message_size":
            interpreter.variables[tag["name"] ?? ""] = "0"
        default:
            // Closing tags of block-style tags ([/font], [/voice], [/chgmsg]) end nothing here.
            if tag.name.hasPrefix("/") { return .done }
            return Self.acceptedSilently.contains(tag.name) ? .done : .unhandled
        }
        return .done
    }

    private func waitTime(until: Double, skippable: Bool) -> ArtemisTagOutcome {
        wait = .time(until: until, skippable: skippable)
        return .wait("time")
    }

    /// Tags that change nothing visible yet (input setup, backlog, fonts, ...).
    /// Tags with nothing to do here: Windows-only or legacy (mouse, keyconfig, ime, slider,
    /// uidel, avoid, statusbar), line breaking CoreText already does (prohibit, wordparts,
    /// indentmodify), and the window caption; plus common game macros' names.
    static let acceptedSilently: Set<String> = [
        "achievements", "caption", "keyconfig", "mouse", "prohibit", "wordparts", "indentmodify", "ime", "slider",
        "uidel", "avoid", "statusbar", "setonwindowbutton", "delonwindowbutton",
        "btn_off", "info_hide_on", "info_hide_off",
        "lyevent_delete", "gesture_enable", "gesture_disable", "key_enable", "key_disable",
    ]

    // MARK: Click-wait glyph

    /// `[glyph]`: line-end and page-end glyph layers, offsets, and whether they follow the text.
    private var lastGlyphState = ""
    private var glyph: (layer: String?, pageLayer: String?, left: Double, top: Double, pageLeft: Double, pageTop: Double, homing: Bool)?

    /// Shows the glyph at a click wait (at the end of the text when homing) and hides it
    /// otherwise; the page-end glyph when the wait ends the page.
    private func updateGlyph() {
        guard let glyph else { return }
        // Only when the wait or the text changed (layout is not free).
        let state = "\(wait)|\(messages.revision)|\(messages.current)"
        guard state != lastGlyphState else { return }
        lastGlyphState = state
        let atPageEnd = wait == .click && pendingText == nil && interpreter.nextTagName == "rp"
        let active = (atPageEnd ? glyph.pageLayer : nil) ?? glyph.layer
        for id in [glyph.layer, glyph.pageLayer].compactMap({ $0 }) {
            stage.layer(id)?.visible = wait == .click && id == active
        }
        guard wait == .click, let id = active, glyph.homing, let layer = stage.layer(id),
              let end = textRenderer.endPoint(messages.currentLayer) else { return }
        layer.left = end.x + (atPageEnd ? glyph.pageLeft : glyph.left)
        layer.top = end.y + (atPageEnd ? glyph.pageTop : glyph.top)
    }

    /// A tap on a `[link]` in the page on screen: its jump, like a button.
    private func linkTarget(at point: CGPoint) -> [String: String]? {
        for layer in messages.layers.values where layer.visible && !layer.pageHidden && !layer.links.isEmpty {
            let local = stage.displayTransform(for: layer.id).map { point.applying($0.inverted()) } ?? point
            for (index, rect) in textRenderer.linkRects(layer) where rect.insetBy(dx: -6, dy: -4).contains(local) {
                return layer.links[index].attributes
            }
        }
        return nil
    }

    // MARK: Engine events (setonautomodein, setonsoundfinish, ...)

    /// Handlers by event: automodein, commandskipout, hidein, backlogin, soundfinish:<id>,
    /// videofinish:<id>, ...
    private var engineHandlers: [String: [String: String]] = [:]
    private var pendingEngineEvents: [String] = []
    /// Sounds and video layers seen playing, to notice when they finish.
    private var watchedPlaying: Set<String> = []

    private func queueEngineEvent(_ name: String) {
        if engineHandlers[name] != nil { pendingEngineEvents.append(name) }
    }

    private func runEngineEvents() {
        while !pendingEngineEvents.isEmpty {
            let name = pendingEngineEvents.removeFirst()
            let tagName = "seton" + (name.split(separator: ":").first.map(String.init) ?? name)
            guard let handler = engineHandlers[name] else {
                // The newer generation follows modes through its event filter alone
                // (NUKITASHI's flg.skip comes from setoncontrolskipin/out).
                if interpreter.defersLuaCalls { _ = interpreter.filterEvent(tagName: tagName, attributes: [:]) }
                continue
            }
            fireHandler(handler, tagName: tagName)
        }
    }

    private func watchFinishEvents() {
        for key in engineHandlers.keys {
            let playing: Bool
            if key.hasPrefix("soundfinish:") {
                let id = String(key.dropFirst("soundfinish:".count))
                playing = id.isEmpty ? (media?.soundInfo(nil)?.playing ?? false) : (media?.isSoundPlaying(id) ?? false)
            } else if key.hasPrefix("videofinish:") {
                playing = stage.isVideoPlaying(String(key.dropFirst("videofinish:".count)))
            } else {
                continue
            }
            if playing {
                watchedPlaying.insert(key)
            } else if watchedPlaying.remove(key) != nil {
                pendingEngineEvents.append(key)
            }
        }
    }

    // MARK: Modes

    private var autoAllowed = true
    private var autoModeLayer: String?
    private var autoStopByClick = true
    private var autoStopByStop = true
    private var skipAllowed = true
    private var skipUnread = false

    // MARK: Read text

    private var alreadyReadEnabled = true
    /// Script positions of text the reader has passed (kept with the globals).
    private var readPositions: Set<String> = []
    private var currentTextPosition: String?
    /// Whether the text on screen had been read before (s.status.alreadyread).
    private var currentTextRead = false

    private func noteTextPosition() {
        let position = interpreter.location
        guard position != currentTextPosition else { return }
        currentTextPosition = position
        currentTextRead = readPositions.contains(position)
    }

    private func markRead() {
        guard alreadyReadEnabled, let position = currentTextPosition else { return }
        readPositions.insert(position)
    }

    // MARK: Built-in backlog

    private var backlogAllowed = true
    private var backlogIncludesFont = true
    private var writeBacklog = true
    /// Pages, oldest first, each a list of `tag`-tag data strings that redraw it.
    private var backlogPages: [[String]] = []
    private var backlogMargins = (top: 0.0, middle: 0.0, bottom: 0.0)

    /// Tags that reproduce a message layer's page: its font, then the text line by line.
    private func pageTags(_ layer: ArtemisMessages.Layer, includeFont: Bool) -> [String] {
        let annotation = interpreter.value(of: "s.backlog.annotation") ?? ""
        var tags: [String] = []
        if includeFont {
            let f = layer.font
            var pairs: [(String, String)] = [("left", ArtemisValue.format(f.left)), ("top", ArtemisValue.format(f.top)),
                                            ("width", ArtemisValue.format(f.width)), ("height", ArtemisValue.format(f.height)),
                                            ("size", ArtemisValue.format(f.size)), ("color", String(format: "0x%06X", f.color)),
                                            ("align", f.align), ("spacetop", ArtemisValue.format(f.spaceTop)),
                                            ("spacemiddle", ArtemisValue.format(f.lineSpacing)),
                                            ("spacebottom", ArtemisValue.format(f.spaceBottom)),
                                            ("rubysize", ArtemisValue.format(f.rubySize)), ("kerning", ArtemisValue.format(f.kerning))]
            if let face = f.face { pairs.insert(("face", face), at: 0) }
            tags.append(ArtemisInterpreter.tagData("font", pairs))
        }
        let lines = layer.text.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            if !line.isEmpty {
                var pairs = [("data", line)]
                if !annotation.isEmpty { pairs.append(("annotation", annotation)) }
                tags.append(ArtemisInterpreter.tagData("print", pairs))
            }
            if i < lines.count - 1 { tags.append("rt") }
        }
        return tags
    }

    private func recordBacklogPage(_ layer: ArtemisMessages.Layer) {
        guard !layer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let page = pageTags(layer, includeFont: true)
        guard backlogPages.last != page else { return }
        backlogPages.append(page)
        if backlogPages.count > 1000 { backlogPages.removeFirst(backlogPages.count - 1000) }
        backlogFonts.append(layer.font)
        backlogTexts.append(layer.text)
        if backlogFonts.count > 1000 {
            backlogFonts.removeFirst(backlogFonts.count - 1000)
            backlogTexts.removeFirst(backlogTexts.count - 1000)
        }
    }

    private var backlogFonts: [ArtemisMessages.Font] = []
    private var backlogTexts: [String] = []
    /// Height of the rendered backlog image (`backloglayer get_scroll_max`).
    private var backlogImageHeight = 0.0

    /// `[backloglayer]` (newer engines): renders every backlog page into a layer, newest at
    /// the bottom of the screen; the game scrolls it by moving the layer's top.
    private func backlogLayer(_ tag: ArtemisTag) {
        if tag["set_margin_top"] != nil || tag["set_margin_middle"] != nil || tag["set_margin_bottom"] != nil {
            backlogMargins = (tag.number("set_margin_top", default: backlogMargins.top),
                              tag.number("set_margin_middle", default: backlogMargins.middle),
                              tag.number("set_margin_bottom", default: backlogMargins.bottom))
        }
        if let name = tag["get_scroll_max"] {
            interpreter.variables[name] = ArtemisValue.format(max(0, backlogImageHeight - stage.height).rounded())
        }
        if let bind = tag["bind"] {
            if bind == "1", let id = tag["id"] {
                boundBacklogLayer = id
                renderBacklogLayer(id)
            } else if let id = boundBacklogLayer {
                stage.deleteLayer(id + ".~backlog")
                boundBacklogLayer = nil
            }
        }
    }

    private var boundBacklogLayer: String?

    private func renderBacklogLayer(_ id: String) {
        var heights: [Double] = []
        for (font, text) in zip(backlogFonts, backlogTexts) {
            let page = ArtemisMessages.Layer(id: "backlog")
            page.font = font
            page.text = text
            heights.append(textRenderer.measure(page).height)
        }
        let total = backlogMargins.top + heights.reduce(0, +)
            + Double(max(0, heights.count - 1)) * backlogMargins.middle + backlogMargins.bottom
        backlogImageHeight = max(total, 1)
        let width = Int(stage.width), height = Int(saturating: backlogImageHeight.rounded(.up))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        var y = backlogMargins.top
        for ((font, text), pageHeight) in zip(zip(backlogFonts, backlogTexts), heights) {
            let page = ArtemisMessages.Layer(id: "backlog")
            page.font = font
            page.font.top = y
            page.text = text
            textRenderer.draw(page, in: context)
            y += pageHeight + backlogMargins.middle
        }
        let layer = stage.ensureLayer(id + ".~backlog")
        layer.image = context.makeImage()
        layer.width = Double(width)
        layer.height = Double(height)
        layer.left = 0
        // Newest page at the bottom of the screen when the bound layer sits at top 0.
        layer.top = stage.height - Double(height)
        stage.present(transition: nil)
    }

    /// The reader asked for the backlog (Shiori's swipe, [exec command=backlog]): the game's
    /// own backlog if it binds one to the wheel/arrow keys, else nil so the presenter shows
    /// Shiori's.
    @discardableResult
    public func requestBacklog() -> Bool {
        for key in ["136", "38", "40"] where keyHandlers[key] != nil {
            if press(key: key) { return true }
        }
        queueEngineEvent("backlogin")
        return false
    }

    // MARK: Native smooth-scrolling backlog bridge (Lua flg.blog.cache frameworks)

    public struct BacklogEntry: Sendable {
        /// 1-based index inside Lua `flg.blog.cache` / `log.stack`.
        public let index: Int
        public let speaker: String?
        public let text: String
        public let subText: String?
        public let hasVoice: Bool
        public let canJump: Bool
    }

    public struct BacklogAsset: Sendable {
        public let file: String
        public let crop: CGRect?
    }

    public struct BacklogControl: Sendable {
        public let rect: CGRect
        public let asset: BacklogAsset?
        public let thumbAsset: BacklogAsset?
        public let thumbSize: CGSize
        public let travel: Double
        public let delta: Int
    }

    public struct BacklogSnapshot: Sendable {
        public let rootID: String
        public let entries: [BacklogEntry]
        public let nameFont: ArtemisMessages.Font
        public let textFont: ArtemisMessages.Font
        public let subFont: ArtemisMessages.Font?
        public let background: BacklogAsset?
        public let card: BacklogAsset?
        public let cardRect: CGRect
        public let voiceOffset: CGPoint
        public let voiceSize: CGSize
        public let jumpOffset: CGPoint
        public let jumpSize: CGSize
        public let voiceIcon: BacklogAsset?
        public let jumpIcon: BacklogAsset?
        public let closeButton: BacklogControl?
        public let slider: BacklogControl?
        public let scrollButtons: [BacklogControl]
        public let stageSize: CGSize
    }

    /// Hides or shows the original discrete-page layers (`<rootID>.z` and its text layers) so they
    /// never bleed through translucent `bg.png` while the smooth overlay is active.
    public func setNativeBacklogChromeHidden(_ hidden: Bool, rootID: String) {
        stage.layer(rootID + ".z")?.visible = !hidden
        let prefix = rootID + ".z."
        for (id, layer) in messages.layers where id.hasPrefix(prefix) {
            layer.visible = !hidden
            messages.touch(layer)
        }
        stage.present(transition: nil)
    }

    /// True while a Lua `flg.blog.cache` backlog screen is open with no modal dialog on top.
    /// Zero Lua overhead during normal reading (gated by `wait == .stop` and a full-screen drag layer).
    public var isNativeBacklogOpen: Bool {
        guard stage.layer("500.0.drag") != nil || (wait == .stop && stage.hasDraggableLayer(minWidth: stage.width * 0.8, minHeight: stage.height * 0.8)) else {
            return false
        }
        let lua = "local d1 = flg and flg.dlg and (type(flg.dlg) ~= 'table' or next(flg.dlg) ~= nil); local d2 = flg and flg.dlg2 and (type(flg.dlg2) ~= 'table' or next(flg.dlg2) ~= nil); if flg and flg.blog and flg.blog.cache and btn and btn.name == 'blog' and not d1 and not d2 then return '1' end return '0'"
        return interpreter.evalLuaString(lua) == "1"
    }

    public var smoothBacklogDiag: String {
        let dragLayer = stage.layer("500.0.drag")
        let hasDrag = stage.hasDraggableLayer(minWidth: stage.width * 0.8, minHeight: stage.height * 0.8)
        let dInfo = dragLayer.map { "\(Int($0.width))x\(Int($0.height)),drag=\($0.draggable),vis=\($0.visible)" } ?? "nil"
        let luaState = (wait == .stop || dragLayer != nil)
            ? (interpreter.evalLuaString("return 'btn=' .. tostring(btn and btn.name) .. ',blog=' .. tostring(flg and flg.blog ~= nil) .. ',cache=' .. tostring(flg and flg.blog and flg.blog.cache and #flg.blog.cache or 'nil') .. ',dlg=' .. tostring(type(flg and flg.dlg)) .. ',dlg2=' .. tostring(type(flg and flg.dlg2))") ?? "nil")
            : "skip"
        return "wait=\(wait) hasDrag=\(hasDrag) 500.0.drag=(\(dInfo)) \(luaState)"
    }

    /// Extracts all cached backlog entries, active font specs, and UI sprite paths from the open backlog.
    public func nativeBacklogSnapshot() -> BacklogSnapshot? {
        let lua = """
        if not (flg and flg.blog and flg.blog.cache and btn and btn.name == 'blog') then return '' end
        local function clean(s)
            if s == nil then return '' end
            s = tostring(s)
            if getHeroName then
                s = s:gsub('{fn}', function() return tostring(getHeroName('fn') or '') end)
                s = s:gsub('{ln}', function() return tostring(getHeroName('ln') or '') end)
            end
            s = s:gsub('{[a-z/]+}', '')
            s = s:gsub('\\30', '')
            s = s:gsub('\\31', '')
            return s
        end
        local function flatten(tbl)
            if type(tbl) ~= 'table' then return '' end
            local out = {}
            for i = 1, #tbl do
                local tx = tbl[i]
                if type(tx) == 'table' then
                    for j = 1, #tx do
                        local t2 = tx[j]
                        local tp = type(t2)
                        if tp == 'string' then
                            out[#out + 1] = clean(t2)
                        elseif tp == 'number' then
                            out[#out + 1] = tostring(t2)
                        elseif tp == 'table' then
                            local nm = t2[1]
                            if nm == 'rt' or nm == 'rt2' then
                                out[#out + 1] = '\\n'
                            elseif nm ~= 'txkey' and type(t2.text) == 'string' then
                                out[#out + 1] = clean(t2.text)
                            end
                        end
                    end
                elseif type(tx) == 'string' then
                    out[#out + 1] = clean(tx)
                end
            end
            return (table.concat(out):gsub('[\\r\\n]+$', ''))
        end
        local nx = init and init.mwnameframe
        local max = flg.blog.max or table.maxn(flg.blog.cache) or #flg.blog.cache
        local rows = {}
        local btbl = btn and btn.blog
        local prefix = (btbl and btbl.id) or '500.'
        local rootID = prefix:gsub('%.+$', '')
        local p = (btbl and btbl.p) or {}
        local function uipath(f)
            if not f or f == '' then return '' end
            if get_uipath then return tostring(get_uipath(f, true) or f) end
            return tostring(f)
        end
        local function ctrl(kind, v)
            local lid = v.id and (prefix .. v.id) or ''
            return table.concat({
                kind,
                tostring(v.x or 0), tostring(v.y or 0), tostring(v.w or 0), tostring(v.h or 0),
                lid, uipath(v.file), tostring(v.clip or ''),
                uipath(v.p1), tostring(v.p2 or 0), tostring(v.area or '')
            }, '\\29')
        end
        local ui = { rootID }
        for k, v in pairs(p) do
            if type(v) == 'table' then
                if k == 'bg' then
                    ui[#ui + 1] = ctrl('bg', v)
                elseif v.exec == 'close_ui' then
                    ui[#ui + 1] = ctrl('close', v)
                elseif v.com == 'yslider' then
                    ui[#ui + 1] = ctrl('slider', v)
                elseif v.exec == 'log_click' and v.p1 == 'scroll' and tonumber(v.p2) then
                    ui[#ui + 1] = ctrl('scroll', v)
                elseif k == 'btn01' then
                    ui[#ui + 1] = ctrl('btn01', v)
                elseif k == 'voice1' then
                    ui[#ui + 1] = ctrl('voice1', v)
                elseif k == 'jump01' then
                    ui[#ui + 1] = ctrl('jump01', v)
                end
            end
        end
        rows[#rows + 1] = '__UI_META__' .. table.concat(ui, '\\31')
        for i = 1, max do
            local t = flg.blog.cache[i]
            if t then
                local nm = t.name
                if nm ~= nil and type(nx) == 'table' then nm = nx[1] .. tostring(nm) .. nx[2] end
                nm = nm and clean(nm) or ''
                local body = flatten(t.text)
                local sub = flatten(t.sub)
                local hv = (type(t.voice) == 'table' and next(t.voice) ~= nil) and '1' or '0'
                local cj = ((not t.lock) and (i < max)) and '1' or '0'
                rows[#rows + 1] = table.concat({ tostring(i), hv, cj, nm, body, sub }, '\\31')
            end
        end
        return table.concat(rows, '\\30')
        """
        guard let raw = interpreter.evalLuaString(lua), !raw.isEmpty else {
            record("[SmoothBacklog] nativeBacklogSnapshot returned empty/nil")
            return nil
        }

        func parseRect(_ str: String) -> CGRect? {
            let n = str.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard n.count == 4 else { return nil }
            return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
        }

        func assetFrom(layerID: String, fallbackFile: String, fallbackClip: String, spriteRows: Int? = nil) -> BacklogAsset? {
            var foundFile: String?
            var foundClip: CGRect?
            if !layerID.isEmpty {
                for candidate in [layerID, layerID + ".0"] {
                    if let layer = stage.layer(candidate), let file = layer.file, !file.isEmpty {
                        foundFile = file
                        foundClip = layer.clip
                        break
                    }
                }
            }
            if foundFile == nil, !fallbackFile.isEmpty { foundFile = fallbackFile }
            guard let file = foundFile else { return nil }
            var crop = parseRect(fallbackClip) ?? foundClip
            if crop == nil, let rows = spriteRows, let img = stage.image(file), rows > 1, img.height >= rows {
                let h = img.height / rows
                crop = CGRect(x: 0, y: 0, width: img.width, height: h)
            }
            return BacklogAsset(file: file, crop: crop)
        }

        var rootID = "500"
        var bgAsset: BacklogAsset?
        var cardAsset: BacklogAsset?
        var cardRect = CGRect(x: 208, y: 223, width: 1544, height: 218)
        var voiceRect: CGRect?
        var voiceAsset: BacklogAsset?
        var jumpRect: CGRect?
        var jumpAsset: BacklogAsset?
        var closeControl: BacklogControl?
        var sliderControl: BacklogControl?
        var scrollControls: [BacklogControl] = []
        var entries: [BacklogEntry] = []

        for row in raw.split(separator: "\u{1E}", omittingEmptySubsequences: true) {
            if row.hasPrefix("__UI_META__") {
                let meta = String(row.dropFirst(11)).split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
                if let r = meta.first, !r.isEmpty { rootID = r }
                for item in meta.dropFirst() {
                    let f = item.split(separator: "\u{1D}", omittingEmptySubsequences: false).map(String.init)
                    guard f.count >= 11 else { continue }
                    let kind = f[0]
                    let rect = CGRect(x: Double(f[1]) ?? 0, y: Double(f[2]) ?? 0,
                                      width: Double(f[3]) ?? 0, height: Double(f[4]) ?? 0)
                    let lid = f[5], file = f[6], clip = f[7], p1 = f[8], p2 = f[9], area = f[10]
                    switch kind {
                    case "bg":
                        bgAsset = assetFrom(layerID: lid, fallbackFile: file, fallbackClip: clip)
                    case "btn01":
                        if rect.width > 0, rect.height > 0 { cardRect = rect }
                        cardAsset = assetFrom(layerID: lid, fallbackFile: file, fallbackClip: clip, spriteRows: 2)
                    case "voice1":
                        voiceRect = rect
                        voiceAsset = assetFrom(layerID: lid, fallbackFile: file, fallbackClip: clip, spriteRows: 3)
                    case "jump01":
                        jumpRect = rect
                        jumpAsset = assetFrom(layerID: lid, fallbackFile: file, fallbackClip: clip, spriteRows: 3)
                    case "close":
                        let a = assetFrom(layerID: lid, fallbackFile: file, fallbackClip: clip, spriteRows: 3)
                        closeControl = BacklogControl(rect: rect, asset: a, thumbAsset: nil, thumbSize: .zero, travel: 0, delta: 0)
                    case "slider":
                        let track = assetFrom(layerID: lid, fallbackFile: file, fallbackClip: clip)
                        let thumb = assetFrom(layerID: lid.isEmpty ? "" : lid + ".10", fallbackFile: p1, fallbackClip: "")
                        let thumbH = max(8.0, Double(p2) ?? 25.0)
                        let thumbImgW = thumb.flatMap { stage.image($0.file).map { Double($0.width) } } ?? rect.width
                        let areaRect = parseRect(area)
                        let travel = areaRect.map { max(1.0, Double($0.height)) } ?? max(1.0, rect.height - thumbH)
                        sliderControl = BacklogControl(rect: rect, asset: track, thumbAsset: thumb,
                                                       thumbSize: CGSize(width: thumbImgW, height: thumbH),
                                                       travel: travel, delta: 0)
                    case "scroll":
                        let a = assetFrom(layerID: lid, fallbackFile: file, fallbackClip: clip, spriteRows: 3)
                        scrollControls.append(BacklogControl(rect: rect, asset: a, thumbAsset: nil, thumbSize: .zero,
                                                             travel: 0, delta: Int(Double(p2) ?? 0)))
                    default:
                        break
                    }
                }
                continue
            }
            let parts = row.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 5, let idx = Int(parts[0]) else { continue }
            let speaker = parts[3].isEmpty ? nil : parts[3]
            let body = parts[4].trimmingCharacters(in: .newlines)
            let sub = parts.count >= 6 && !parts[5].isEmpty ? parts[5].trimmingCharacters(in: .newlines) : nil
            if speaker == nil, body.isEmpty, sub == nil { continue }
            entries.append(BacklogEntry(
                index: idx,
                speaker: speaker,
                text: body,
                subText: sub,
                hasVoice: parts[1] == "1",
                canJump: parts[2] == "1"
            ))
        }
        guard !entries.isEmpty else {
            record("[SmoothBacklog] parsed 0 entries from raw len=\(raw.count)")
            return nil
        }
        record("[SmoothBacklog] parsed \(entries.count) entries root=\(rootID) slider=\(sliderControl != nil)")

        let nameFont = messages.layers["\(rootID).z.bt.tx.1.0"]?.font
            ?? messages.layers["name"]?.font
            ?? messages.defaultFont
        let textFont = messages.layers["\(rootID).z.bt.tx.1.1"]?.font
            ?? messages.layers["adv"]?.font
            ?? messages.defaultFont
        let subFont = messages.layers["\(rootID).z.bt.tx.1.2"]?.font

        let vOff = voiceRect.map { CGPoint(x: $0.minX - cardRect.minX, y: $0.minY - cardRect.minY) } ?? CGPoint(x: -80, y: -40)
        let jOff = jumpRect.map { CGPoint(x: $0.minX - cardRect.minX, y: $0.minY - cardRect.minY) } ?? CGPoint(x: -35, y: -42)
        let vSz = voiceRect.map { $0.width > 0 ? $0.size : CGSize(width: 33, height: 31) } ?? CGSize(width: 33, height: 31)
        let jSz = jumpRect.map { $0.width > 0 ? $0.size : CGSize(width: 36, height: 34) } ?? CGSize(width: 36, height: 34)

        return BacklogSnapshot(
            rootID: rootID,
            entries: entries,
            nameFont: nameFont,
            textFont: textFont,
            subFont: subFont,
            background: bgAsset ?? assetFrom(layerID: "\(rootID).bg", fallbackFile: "", fallbackClip: ""),
            card: cardAsset ?? assetFrom(layerID: "\(rootID).z.bt.1.bt", fallbackFile: "", fallbackClip: "", spriteRows: 2),
            cardRect: cardRect,
            voiceOffset: vOff,
            voiceSize: vSz,
            jumpOffset: jOff,
            jumpSize: jSz,
            voiceIcon: voiceAsset ?? assetFrom(layerID: "\(rootID).z.bx.1.vo.1", fallbackFile: "", fallbackClip: "", spriteRows: 3),
            jumpIcon: jumpAsset ?? assetFrom(layerID: "\(rootID).z.bx.1.jp", fallbackFile: "", fallbackClip: "", spriteRows: 3),
            closeButton: closeControl,
            slider: sliderControl,
            scrollButtons: scrollControls.sorted { $0.rect.minY < $1.rect.minY },
            stageSize: CGSize(width: stage.width, height: stage.height)
        )
    }

    /// Loads a stage asset (optionally cropped to its sprite slice).
    public func stageImage(_ asset: BacklogAsset) -> CGImage? {
        guard let image = stage.image(asset.file) else { return nil }
        guard let crop = asset.crop else { return image }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clipped = crop.intersection(bounds).integral
        guard !clipped.isEmpty else { return image }
        return image.cropping(to: clipped) ?? image
    }

    private var backlogLayerSeq = 0

    /// Measures a backlog string's logical drawn size without allocating a bitmap.
    public func measureBacklogText(_ text: String, font: ArtemisMessages.Font, maxWidth: Double) -> CGSize {
        guard !text.isEmpty else { return .zero }
        var spec = font
        spec.left = 0
        spec.top = 0
        spec.width = max(1, maxWidth)
        spec.height = 0
        spec.allowOverflow = true
        backlogLayerSeq += 1
        let layer = ArtemisMessages.Layer(id: "smooth_backlog_m_\(backlogLayerSeq)")
        layer.revision = backlogLayerSeq
        layer.font = spec
        layer.text = text
        let raw = textRenderer.contentBounds(for: layer)
        let minX = floor(raw.minX), minY = floor(raw.minY)
        let width = min(4096.0, max(1.0, ceil(raw.maxX) - minX))
        let height = min(4096.0, max(1.0, ceil(raw.maxY) - minY))
        return CGSize(width: width, height: height)
    }

    /// Renders a backlog string using the game's exact `ArtemisTextRenderer` (fonts, outlines,
    /// kerning, ligatures, ruby/indent rules).
    public func renderBacklogText(_ text: String, font: ArtemisMessages.Font, maxWidth: Double,
                                  scale: Double) -> (image: CGImage, size: CGSize)? {
        guard !text.isEmpty, scale > 0 else { return nil }
        var spec = font
        spec.left = 0
        spec.top = 0
        spec.width = max(1, maxWidth)
        spec.height = 0
        spec.allowOverflow = true
        backlogLayerSeq += 1
        let layer = ArtemisMessages.Layer(id: "smooth_backlog_\(backlogLayerSeq)")
        layer.revision = backlogLayerSeq
        layer.font = spec
        layer.text = text
        let raw = textRenderer.contentBounds(for: layer)
        let minX = floor(raw.minX), minY = floor(raw.minY)
        let width = min(4096.0, max(1.0, ceil(raw.maxX) - minX))
        let height = min(4096.0, max(1.0, ceil(raw.maxY) - minY))
        let effScale = min(scale, 8192.0 / max(width, height, 1.0))
        let w = max(1, Int(ceil(width * effScale)))
        let h = max(1, Int(ceil(height * effScale)))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(h))
        context.scaleBy(x: effScale, y: -effScale)
        context.translateBy(x: -minX, y: -minY)
        textRenderer.draw(layer, in: context)
        guard let image = context.makeImage() else { return nil }
        return (image, CGSize(width: Double(w) / effScale, height: Double(h) / effScale))
    }

    public func playBacklogVoice(index: Int) {
        let lua = "local t = flg and flg.blog and flg.blog.cache and flg.blog.cache[\(index)]; if t and t.voice and next(t.voice) ~= nil and sesys_voreplay then sesys_voreplay(t.voice) end"
        do {
            try interpreter.evaluateLua(lua)
        } catch {
            record("backlog voice failed: \(error)")
        }
        if wait == .none { runInterpreter() }
    }

    @discardableResult
    public func jumpToBacklogEntry(index: Int) -> Bool {
        let canRun = interpreter.evalLuaString("local t = flg and flg.blog and flg.blog.cache and flg.blog.cache[\(index)]; return (flg and flg.blog and goBacklogJump and t and not t.lock) and '1' or '0'") == "1"
        guard canRun else {
            record("[BacklogJump] blocked idx=\(index)")
            return false
        }
        let savedWait = wait
        let wasWaiting: Bool; switch wait { case .stop, .click, .time: wasWaiting = true; default: wasWaiting = false }
        let before = interpreter.debugStackSummary()
        if wasWaiting { wait = .none }
        let lua = "if flg and flg.blog and goBacklogJump then goBacklogJump(\(index)) end"
        do {
            try interpreter.fireLuaAction(lua)
            if wait == .none { runInterpreter() }
            let st = interpreter.evalLuaString("return 'btn=' .. tostring(btn and btn.name) .. ',dlg=' .. tostring(flg and flg.dlg and flg.dlg.name) .. ',blog=' .. tostring(flg and flg.blog ~= nil)") ?? "nil"
            let l600 = stage.layer("600").map { "vis=\($0.visible),a=\($0.alpha),ch=\($0.children.count)" } ?? "nil"
            record("[BacklogJump] idx=\(index) from=\(savedWait) wait=\(wait) \(st) 600=(\(l600)) before=[\(before)] after=[\(interpreter.debugStackSummary())]")
        } catch {
            if wasWaiting { wait = savedWait }
            record("[BacklogJump] failed: \(error)")
            return false
        }
        return true
    }

    /// Optional BGM display title from the game's Lua tables (e.g. `csv.extra_bgm[stem][4]`).
    public func musicTitle(forFile file: String) -> String? {
        let cleaned = file.replacingOccurrences(of: "\\", with: "/")
        let last = (cleaned as NSString).lastPathComponent
        var stem = (last as NSString).deletingPathExtension
        if stem.hasSuffix("_a") || stem.hasSuffix("_b") { stem = String(stem.dropLast(2)) }
        guard !stem.isEmpty else { return nil }
        let escaped = stem.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        let lua = """
        local k = '\(escaped)'
        if csv and type(csv.extra_bgm) == 'table' then
            local e = csv.extra_bgm[k]
            if type(e) == 'table' and type(e[4]) == 'string' and e[4] ~= '' then return e[4] end
            if scr and scr.bgm and scr.bgm.name and type(csv.extra_bgm[scr.bgm.name]) == 'table' then
                local e2 = csv.extra_bgm[scr.bgm.name]
                if type(e2[4]) == 'string' and e2[4] ~= '' then return e2[4] end
            end
        end
        if csv and type(csv.bgmname) == 'table' and type(csv.bgmname[k]) == 'string' and csv.bgmname[k] ~= '' then
            return csv.bgmname[k]
        end
        return ''
        """
        guard let title = interpreter.evalLuaString(lua), !title.isEmpty else { return nil }
        return title
    }

    public func closeNativeBacklog() {
        if press(key: "2") { return }
        do {
            try interpreter.evaluateLua("if flg and flg.ui and close_ui then close_ui() end")
        } catch {
            record("backlog close failed: \(error)")
        }
        if wait == .none { runInterpreter() }
    }

    // MARK: Fit UI in Crop Mode

    private var cachedUIRoots = false
    private var frameworkMessageRoot: String?
    private var frameworkDialogRoot: String?
    private var isButtonFramework = false
    private var lastMenuRoot: String?
    private var lastMenuIsTitle = false
    private var debugSkipActive = false
    private var debugSkipRemaining = 0
    private var lastToolbarKey = ""
    private var lastToolbarAdvPresentation = -1
    private var lastToolbarAdvAllowed = true
    private var toolbarAutoEnabled = false

    @inline(__always)
    private static func drainPool<T>(_ body: () -> T) -> T {
        #if canImport(ObjectiveC)
        return autoreleasepool(invoking: body)
        #else
        return body()
        #endif
    }

    /// Exempts full-screen leaf backdrop/dimmer layers beneath `rootID` by applying `inverse`,
    /// canceling the parent UI root's shrink transform so vignettes and backgrounds stay edge-to-edge.
    private func exemptFullScreenBackdrops(under rootID: String, inverse: CGAffineTransform,
                                           into transforms: inout [String: CGAffineTransform]) {
        guard let root = stage.layer(rootID) else { return }
        let minW = stage.width * 0.95
        let minH = stage.height * 0.95
        func visit(_ layer: ArtemisLayer) {
            if layer.id != rootID, layer.children.isEmpty, !layer.draggable,
               layer.image != nil || layer.color != nil {
                let drawnW = abs(layer.width * layer.xscale / 100)
                let drawnH = abs(layer.height * layer.yscale / 100)
                if drawnW >= minW, drawnH >= minH {
                    transforms[layer.id] = inverse
                }
                return
            }
            for child in layer.children { visit(child) }
        }
        visit(root)
    }

    /// Computes the bounding box of `layer` and its visible descendants in the coordinate space
    /// passed as `parent` (ignoring virtual displayTransforms).
    private func subtreeBounds(of layer: ArtemisLayer, parent: CGAffineTransform) -> CGRect? {
        guard layer.visible else { return nil }
        let t = layer.transform.concatenating(parent)
        var union: CGRect?
        if layer.width > 0, layer.height > 0,
           layer.image != nil || layer.color != nil || stage.events[layer.id] != nil {
            union = CGRect(x: 0, y: 0, width: layer.width, height: layer.height).applying(t)
        }
        if let msgID = layer.messageLayer {
            if let msg = messages.layers[msgID], !msg.text.isEmpty {
                let mb = textRenderer.contentBounds(for: msg)
                if mb.width > 0, mb.height > 0 {
                    let mapped = mb.applying(t)
                    union = union.map { $0.union(mapped) } ?? mapped
                }
            }
        }
        for child in layer.children {
            if let cb = subtreeBounds(of: child, parent: t) {
                union = union.map { $0.union(cb) } ?? cb
            }
        }
        return union
    }

    /// Applies a non-uniform full-screen stretch to leaf backdrops under `rootID`, while keeping
    /// individual buttons, row bars, and card clusters uniformly scaled and anchored to their
    /// stretched axis position so labels/rows stay aligned without distorting controls.
    private func applyStretchReflow(under rootID: String, uiScale: Double,
                                    stretchAlongY: Bool,
                                    into transforms: inout [String: CGAffineTransform]) {
        guard let root = stage.layer(rootID) else { return }
        let minW = stage.width * 0.95
        let minH = stage.height * 0.95
        let bgStretch = stretchAlongY
            ? CGAffineTransform(a: uiScale, b: 0, c: 0, d: 1,
                                tx: stage.width * 0.5 * (1 - uiScale), ty: 0)
            : CGAffineTransform(a: 1, b: 0, c: 0, d: uiScale,
                                tx: 0, ty: stage.height * 0.5 * (1 - uiScale))

        func reflowTransform(for center: CGPoint) -> CGAffineTransform {
            if stretchAlongY {
                return CGAffineTransform(a: uiScale, b: 0, c: 0, d: uiScale,
                                         tx: stage.width * 0.5 * (1 - uiScale),
                                         ty: center.y * (1 - uiScale))
            } else {
                return CGAffineTransform(a: uiScale, b: 0, c: 0, d: uiScale,
                                         tx: center.x * (1 - uiScale),
                                         ty: stage.height * 0.5 * (1 - uiScale))
            }
        }

        func visit(_ layer: ArtemisLayer, parent: CGAffineTransform) {
            let t = layer.transform.concatenating(parent)
            if layer.id != rootID, layer.children.isEmpty, !layer.draggable,
               layer.image != nil || layer.color != nil {
                let drawnW = abs(layer.width * layer.xscale / 100)
                let drawnH = abs(layer.height * layer.yscale / 100)
                if drawnW >= minW, drawnH >= minH {
                    transforms[layer.id] = bgStretch
                    return
                }
            }

            let isOwnVisual = layer.image != nil || layer.color != nil || layer.messageLayer != nil || stage.events[layer.id] != nil
            if layer.id != rootID {
                if layer.children.isEmpty {
                    if let b = subtreeBounds(of: layer, parent: parent) {
                        transforms[layer.id] = reflowTransform(for: CGPoint(x: b.midX, y: b.midY))
                    }
                    return
                }
                if isOwnVisual {
                    if let b = subtreeBounds(of: layer, parent: parent), b.height < minH {
                        transforms[layer.id] = reflowTransform(for: CGPoint(x: b.midX, y: b.midY))
                        return
                    }
                } else {
                    // Empty grouping container: only group as one rigid unit if either
                    // (a) a backing card image/color covers >=65% of the span (Save/Load slot card), or
                    // (b) children share roughly the same stretched-axis center (spread <= 40, e.g.
                    //     a horizontal page bar or slider track+knob). Stacked Config toggles split
                    //     so every button/checkbox tracks its own stretched row 1:1.
                    let cardSpan = stretchAlongY ? stage.height * 0.22 : stage.width * 0.22
                    if let b = subtreeBounds(of: layer, parent: parent) {
                        let span = stretchAlongY ? b.height : b.width
                        let hasFullScreenChild = layer.children.contains { child in
                            child.children.isEmpty && (child.image != nil || child.color != nil)
                                && abs(child.width * child.xscale / 100) >= minW
                                && abs(child.height * child.yscale / 100) >= minH
                        }
                        let hasBackingCardImage = layer.children.contains { child in
                            guard child.visible, child.image != nil || child.color != nil,
                                  let cb = subtreeBounds(of: child, parent: t) else { return false }
                            let cSpan = stretchAlongY ? cb.height : cb.width
                            return cSpan >= span * 0.65 && cSpan < (stretchAlongY ? minH : minW)
                        }
                        let childCenters = layer.children.compactMap { child -> CGFloat? in
                            guard let cb = subtreeBounds(of: child, parent: t) else { return nil }
                            return stretchAlongY ? cb.midY : cb.midX
                        }
                        let spread = (childCenters.max() ?? 0) - (childCenters.min() ?? 0)
                        if !hasFullScreenChild && span > 0 && span <= cardSpan && (hasBackingCardImage || spread <= 40) {
                            transforms[layer.id] = reflowTransform(for: CGPoint(x: b.midX, y: b.midY))
                            return
                        }
                    }
                }
            }

            for child in layer.children {
                visit(child, parent: t)
            }
        }
        visit(root, parent: .identity)
    }

    /// Updates virtual UI transforms for `Fill + Fit UI` mode without modifying Lua state or saves.
    /// `menuBackgroundMode`: 0 = fit (letterboxed), 1 = crop to fill, 2 = stretch+reflow, 3 = smart (crop title, reflow menus).
    public func updateFitUITransforms(enabled: Bool, visibleRect: CGRect,
                                      suppressMenuLayer: Bool = false,
                                      menuBackgroundMode: Int = 0,
                                      messageWindowOffset: Double = 0,
                                      extendMessageWindowToBottom: Bool = false,
                                      spriteScaleMode: Int = 0,
                                      spriteCustomScale: Double = 1.0) {
        guard enabled, stage.width > 0, stage.height > 0,
              visibleRect.width > 0, visibleRect.height > 0 else {
            setTextExtraBottomHeight(0)
            if !stage.displayTransforms.isEmpty {
                stage.displayTransforms = [:]
                stage.markDisplayTransformsChanged()
            }
            return
        }
        let uiScale = min(min(1.0, visibleRect.width / stage.width), min(1.0, visibleRect.height / stage.height))
        guard uiScale < 0.999 else {
            setTextExtraBottomHeight(0)
            if !stage.displayTransforms.isEmpty {
                stage.displayTransforms = [:]
                stage.markDisplayTransformsChanged()
            }
            return
        }

        let clampedOffset = max(-0.05, min(0.40, messageWindowOffset))
        let mwShiftY = visibleRect.height * clampedOffset
        let bottomTransform = CGAffineTransform(
            a: uiScale, b: 0, c: 0, d: uiScale,
            tx: stage.width * 0.5 * (1 - uiScale),
            ty: visibleRect.maxY - stage.height * uiScale - mwShiftY
        )
        let centerTransform = CGAffineTransform(
            a: uiScale, b: 0, c: 0, d: uiScale,
            tx: stage.width * 0.5 * (1 - uiScale),
            ty: stage.height * 0.5 * (1 - uiScale)
        )

        if !cachedUIRoots {
            let probe = "if init then return tostring(init.mwid or '') .. '\\31' .. tostring(init.dlgbaseid or '') .. '\\31' .. (btn ~= nil and '1' or '0') end return ''"
            if let raw = interpreter.evalLuaString(probe), !raw.isEmpty {
                let parts = raw.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
                if parts.count >= 3 {
                    let mw = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    let dlg = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    if !mw.isEmpty { frameworkMessageRoot = mw; cachedUIRoots = true }
                    if !dlg.isEmpty { frameworkDialogRoot = dlg }
                    if parts[2] == "1" { isButtonFramework = true; cachedUIRoots = true }
                }
            }
        }

        var transforms: [String: CGAffineTransform] = [:]
        var messageRoots: [String] = []
        if let mw = frameworkMessageRoot {
            transforms[mw] = bottomTransform
            messageRoots.append(mw)
        } else if !hideWindows.isEmpty {
            for id in hideWindows where !id.isEmpty {
                transforms[id] = bottomTransform
                messageRoots.append(id)
            }
        }
        if extendMessageWindowToBottom && mwShiftY > 0.5 {
            setTextExtraBottomHeight(mwShiftY / uiScale)
            for mwID in messageRoots {
                extendMessageWindowBackdrops(
                    under: mwID,
                    baseTransform: bottomTransform,
                    visibleRect: visibleRect,
                    uiScale: uiScale,
                    into: &transforms
                )
            }
        } else {
            setTextExtraBottomHeight(0)
        }
        let centerInverse = centerTransform.inverted()
        if let dlg = frameworkDialogRoot {
            transforms[dlg] = centerTransform
            exemptFullScreenBackdrops(under: dlg, inverse: centerInverse, into: &transforms)
        }
        if isButtonFramework {
            let menuProbe = "if btn and btn.name and btn.name ~= 'adv' and btn[btn.name] and type(btn[btn.name].id) == 'string' then local n = btn.name:lower(); local t = (n:find('ttl') or n:find('title')) and '1' or '0'; return btn[btn.name].id .. '\\31' .. t end return ''"
            var isTitleMenu = false
            if let raw = interpreter.evalLuaString(menuProbe), !raw.isEmpty {
                let parts = raw.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
                let cleaned = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if !cleaned.isEmpty, cleaned != frameworkMessageRoot, cleaned != frameworkDialogRoot {
                    lastMenuRoot = cleaned
                    lastMenuIsTitle = (parts.count >= 2 && parts[1] == "1")
                }
            }
            if let last = lastMenuRoot, stage.layer(last) == nil {
                lastMenuRoot = nil
                lastMenuIsTitle = false
            }
            isTitleMenu = lastMenuIsTitle
            if !suppressMenuLayer, let menu = lastMenuRoot, stage.layer(menu) != nil {
                let effectiveMode = (menuBackgroundMode == 3) ? (isTitleMenu ? 1 : 2) : menuBackgroundMode
                switch effectiveMode {
                case 1:
                    transforms[menu] = centerTransform
                    exemptFullScreenBackdrops(under: menu, inverse: centerInverse, into: &transforms)
                case 2:
                    let stretchAlongY = (visibleRect.width / stage.width) < (visibleRect.height / stage.height)
                    applyStretchReflow(under: menu, uiScale: uiScale, stretchAlongY: stretchAlongY, into: &transforms)
                default:
                    transforms[menu] = centerTransform
                }
            }
        }

        // Reflow non-backdrop scene sprites so Fill + Fit UI scales & repositions them
        // into the display's aspect ratio instead of cropping edges.
        var excludedRoots: Set<String> = []
        if let mw = frameworkMessageRoot {
            excludedRoots.insert(mw)
        } else {
            for id in hideWindows where !id.isEmpty { excludedRoots.insert(id) }
        }
        if let dlg = frameworkDialogRoot { excludedRoots.insert(dlg) }
        if !suppressMenuLayer, let menu = lastMenuRoot, stage.layer(menu) != nil {
            excludedRoots.insert(menu)
        }
        applySpriteReflow(
            visibleRect: visibleRect,
            uiScale: uiScale,
            excludedRoots: excludedRoots,
            spriteScaleMode: spriteScaleMode,
            spriteCustomScale: spriteCustomScale,
            into: &transforms
        )

        if transforms != stage.displayTransforms {
            stage.displayTransforms = transforms
            stage.markDisplayTransformsChanged()
        }
    }

    private final class SpriteImageMetrics: NSObject {
        let isOpaqueBackdrop: Bool
        let isSparseFullFX: Bool
        var isBackdropOrFX: Bool { isOpaqueBackdrop || isSparseFullFX }
        /// Opaque content bounds normalized to [0, 1] in top-down image space.
        let contentNorm: CGRect

        init(isOpaqueBackdrop: Bool, isSparseFullFX: Bool, contentNorm: CGRect) {
            self.isOpaqueBackdrop = isOpaqueBackdrop
            self.isSparseFullFX = isSparseFullFX
            self.contentNorm = contentNorm
        }
    }

    private let spriteMetricsCache = NSMapTable<AnyObject, SpriteImageMetrics>.weakToStrongObjects()

    private func imageMetrics(for image: CGImage) -> SpriteImageMetrics {
        if let cached = spriteMetricsCache.object(forKey: image as AnyObject) {
            return cached
        }

        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let alphaInfo = image.alphaInfo
        if alphaInfo == .none || alphaInfo == .noneSkipFirst || alphaInfo == .noneSkipLast {
            let m = SpriteImageMetrics(isOpaqueBackdrop: true, isSparseFullFX: false, contentNorm: full)
            spriteMetricsCache.setObject(m, forKey: image as AnyObject)
            return m
        }

        let n = 32
        let stride = n * 4
        guard let buf = calloc(n * stride, 1) else {
            let m = SpriteImageMetrics(isOpaqueBackdrop: false, isSparseFullFX: false, contentNorm: full)
            spriteMetricsCache.setObject(m, forKey: image as AnyObject)
            return m
        }
        defer { free(buf) }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: buf,
            width: n,
            height: n,
            bitsPerComponent: 8,
            bytesPerRow: stride,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            let m = SpriteImageMetrics(isOpaqueBackdrop: false, isSparseFullFX: false, contentNorm: full)
            spriteMetricsCache.setObject(m, forKey: image as AnyObject)
            return m
        }

        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
        let px = buf.assumingMemoryBound(to: UInt8.self)

        func alphaAt(_ x: Int, _ y: Int) -> UInt8 {
            px[y * stride + x * 4 + 3]
        }

        var minX = n, minY = n, maxX = -1, maxY = -1
        var solidPixels = 0
        var borderPixels = 0
        var borderOpaque = 0

        for y in 0 ..< n {
            for x in 0 ..< n {
                let a = alphaAt(x, y)
                if a > 16 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                    if a >= 180 { solidPixels += 1 }
                }
                if x == 0 || x == n - 1 || y == 0 || y == n - 1 {
                    borderPixels += 1
                    if a >= 200 { borderOpaque += 1 }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else {
            let m = SpriteImageMetrics(isOpaqueBackdrop: true, isSparseFullFX: false, contentNorm: full)
            spriteMetricsCache.setObject(m, forKey: image as AnyObject)
            return m
        }

        let norm = CGRect(
            x: Double(minX) / Double(n),
            y: Double(minY) / Double(n),
            width: Double(maxX - minX + 1) / Double(n),
            height: Double(maxY - minY + 1) / Double(n)
        )
        let cornersOpaque = alphaAt(0, 0) >= 200 && alphaAt(n - 1, 0) >= 200
            && alphaAt(0, n - 1) >= 200 && alphaAt(n - 1, n - 1) >= 200
        let borderRatio = Double(borderOpaque) / Double(max(1, borderPixels))
        let solidDensity = Double(solidPixels) / Double(n * n)
        let isOpaque = cornersOpaque || borderRatio >= 0.90
        let isSparseFullFX = !isOpaque && norm.width >= 0.88 && norm.height >= 0.88 && solidDensity < 0.30

        let m = SpriteImageMetrics(isOpaqueBackdrop: isOpaque, isSparseFullFX: isSparseFullFX, contentNorm: norm)
        spriteMetricsCache.setObject(m, forKey: image as AnyObject)
        return m
    }

    private func isFullBleedBackdrop(_ layer: ArtemisLayer, parent: CGAffineTransform) -> Bool {
        guard layer.visible, layer.width > 0, layer.height > 0 else { return false }
        let t = layer.transform.concatenating(parent)
        let drawn = CGRect(x: 0, y: 0, width: layer.width, height: layer.height).applying(t)
        let coversStage = drawn.width >= stage.width * 0.90 && drawn.height >= stage.height * 0.90
        guard coversStage else { return false }
        if let img = layer.image {
            return imageMetrics(for: img).isBackdropOrFX
        }
        return layer.color != nil
    }

    private func spriteContentRect(of layer: ArtemisLayer, parent: CGAffineTransform,
                                   excludedRoots: Set<String>,
                                   allowSparseFX: Bool = true) -> CGRect? {
        guard layer.visible, !excludedRoots.contains(layer.id) else { return nil }
        let t = layer.transform.concatenating(parent)
        var union: CGRect?
        if layer.width > 0, layer.height > 0 {
            if let img = layer.image {
                let metrics = imageMetrics(for: img)
                let skip = allowSparseFX ? metrics.isBackdropOrFX : metrics.isOpaqueBackdrop
                if !skip {
                    let local = CGRect(
                        x: metrics.contentNorm.minX * layer.width,
                        y: metrics.contentNorm.minY * layer.height,
                        width: metrics.contentNorm.width * layer.width,
                        height: metrics.contentNorm.height * layer.height
                    )
                    union = local.applying(t)
                }
            } else if layer.color != nil && !isFullBleedBackdrop(layer, parent: parent) {
                union = CGRect(x: 0, y: 0, width: layer.width, height: layer.height).applying(t)
            }
        }
        for child in layer.children {
            if let cb = spriteContentRect(of: child, parent: t, excludedRoots: excludedRoots, allowSparseFX: allowSparseFX) {
                union = union.map { $0.union(cb) } ?? cb
            }
        }
        return union
    }

    /// Computes the non-display ancestor transform of `targetID` in stage coordinates.
    private func ancestorTransform(for targetID: String) -> CGAffineTransform? {
        guard let root = stage.layer("") else { return nil }
        func find(_ layer: ArtemisLayer, parent: CGAffineTransform) -> CGAffineTransform? {
            if layer.id == targetID { return parent }
            let t = layer.transform.concatenating(parent)
            for child in layer.children {
                if let hit = find(child, parent: t) { return hit }
            }
            return nil
        }
        return find(root, parent: .identity)
    }

    /// Stretches leaf textbox backdrop layers under `mwID` down to `visibleRect.maxY`
    /// while leaving dialogue text, speaker name, and interactive buttons undistorted.
    private func extendMessageWindowBackdrops(
        under mwID: String,
        baseTransform: CGAffineTransform,
        visibleRect: CGRect,
        uiScale: Double,
        into transforms: inout [String: CGAffineTransform]
    ) {
        guard let mw = stage.layer(mwID),
              let mwParent = ancestorTransform(for: mwID) else { return }
        let invBase = baseTransform.inverted()

        func visit(_ layer: ArtemisLayer, parent: CGAffineTransform) {
            guard layer.visible else { return }
            let t = layer.transform.concatenating(parent)

            if layer.id != mwID,
               layer.children.isEmpty,
               !layer.draggable,
               layer.messageLayer == nil,
               stage.events[layer.id] == nil,
               layer.width > 0, layer.height > 0,
               layer.image != nil || layer.color != nil {
                let drawn = CGRect(x: 0, y: 0, width: layer.width, height: layer.height).applying(t)
                let visibleRectLocal: CGRect
                if let img = layer.image {
                    let norm = imageMetrics(for: img).contentNorm
                    visibleRectLocal = CGRect(
                        x: drawn.minX + norm.minX * drawn.width,
                        y: drawn.minY + norm.minY * drawn.height,
                        width: norm.width * drawn.width,
                        height: norm.height * drawn.height
                    )
                } else {
                    visibleRectLocal = drawn
                }

                let isTextboxWidth = visibleRectLocal.width >= stage.width * 0.55
                let isTextboxHeight = visibleRectLocal.height >= stage.height * 0.08
                    && visibleRectLocal.height <= stage.height * 0.50
                let isNearBottom = visibleRectLocal.maxY >= stage.height * 0.80

                if isTextboxWidth && isTextboxHeight && isNearBottom {
                    let topScreenY = visibleRectLocal.minY * uiScale + baseTransform.ty
                    let bottomScreenY = visibleRectLocal.maxY * uiScale + baseTransform.ty
                    let gap = visibleRect.maxY - bottomScreenY
                    if gap > 1.0 {
                        let newScaledH = visibleRect.maxY - topScreenY
                        let scaleY = newScaledH / max(1.0, visibleRectLocal.height)
                        if scaleY > uiScale * 1.005 && scaleY <= uiScale * 3.5 {
                            let newTy = topScreenY - visibleRectLocal.minY * scaleY
                            let extended = CGAffineTransform(
                                a: uiScale, b: 0, c: 0, d: scaleY,
                                tx: baseTransform.tx, ty: newTy
                            )
                            // Combined transform multiplies by `baseTransform` on the parent first,
                            // so apply `invBase * extended` to replace its vertical scale cleanly.
                            transforms[layer.id] = invBase.concatenating(extended)
                        }
                    }
                }
                return
            }

            for child in layer.children {
                visit(child, parent: t)
            }
        }
        visit(mw, parent: mwParent)
    }

    private func applySpriteReflow(visibleRect: CGRect,
                                   uiScale: Double,
                                   excludedRoots: Set<String>,
                                   spriteScaleMode: Int = 0,
                                   spriteCustomScale: Double = 1.0,
                                   into transforms: inout [String: CGAffineTransform]) {
        guard let root = stage.layer("") else { return }
        let stretchAlongY = (visibleRect.width / stage.width) < (visibleRect.height / stage.height)

        func containsExcluded(_ id: String) -> Bool {
            if id.isEmpty { return true }
            let prefix = id + "."
            return excludedRoots.contains { $0 == id || $0.hasPrefix(prefix) }
        }

        func containsBackdrop(_ layer: ArtemisLayer, parent: CGAffineTransform) -> Bool {
            guard layer.visible else { return false }
            if excludedRoots.contains(layer.id) { return false }
            if isFullBleedBackdrop(layer, parent: parent) { return true }
            let t = layer.transform.concatenating(parent)
            return layer.children.contains { containsBackdrop($0, parent: t) }
        }

        func shouldGroupAsSingleSprite(_ layer: ArtemisLayer, parent: CGAffineTransform) -> CGRect? {
            if layer.id.isEmpty || containsExcluded(layer.id) { return nil }
            let t = layer.transform.concatenating(parent)
            if containsBackdrop(layer, parent: parent) { return nil }

            let childBounds = layer.children.compactMap {
                spriteContentRect(of: $0, parent: t, excludedRoots: excludedRoots)
            }
            if childBounds.isEmpty {
                return spriteContentRect(of: layer, parent: parent, excludedRoots: excludedRoots)
            }
            if childBounds.count == 1 { return nil }

            let largest = childBounds.max(by: { $0.width * $0.height < $1.width * $1.height })!
            let allOverlapLargest = childBounds.allSatisfy { b in
                let overlapW = max(0, min(b.maxX, largest.maxX) - max(b.minX, largest.minX))
                return overlapW >= min(b.width, largest.width) * 0.55
            }
            let midXs = childBounds.map(\.midX)
            let spreadX = (midXs.max() ?? 0) - (midXs.min() ?? 0)
            if allOverlapLargest || spreadX <= stage.width * 0.14 {
                return spriteContentRect(of: layer, parent: parent, excludedRoots: excludedRoots)
            }
            return nil
        }

        // 1. Collect independent sprite nodes (grouped rigidly per character), keeping
        //    BG/CG/EV diff overlays (eyes, mouths, clothing, mosaics) locked 1:1 with their base CG.
        let bgSegments: Set<Substring> = ["bg", "ev", "cg", "event", "still"]
        let fgSegments: Set<Substring> = ["fg", "ch", "chara", "stand", "spr", "bust"]
        func isBackgroundOrCGBranch(_ id: String) -> Bool {
            id.lowercased().split(separator: ".").contains { bgSegments.contains($0) }
        }
        func isExplicitSpriteBranch(_ id: String) -> Bool {
            id.lowercased().split(separator: ".").contains { fgSegments.contains($0) }
        }
        func containsExplicitSpriteBranch(_ layer: ArtemisLayer) -> Bool {
            if isExplicitSpriteBranch(layer.id) { return true }
            return layer.children.contains { containsExplicitSpriteBranch($0) }
        }
        func hasDirectRealImageBackdrop(_ layer: ArtemisLayer, parent: CGAffineTransform) -> Bool {
            let t = layer.transform.concatenating(parent)
            return layer.children.contains { child in
                guard child.visible, child.width > 0, child.height > 0, let img = child.image else { return false }
                let ct = child.transform.concatenating(t)
                let drawn = CGRect(x: 0, y: 0, width: child.width, height: child.height).applying(ct)
                guard drawn.width >= stage.width * 0.90 && drawn.height >= stage.height * 0.90 else { return false }
                return imageMetrics(for: img).isBackdropOrFX
            }
        }

        func isSpriteContainer(_ id: String) -> Bool {
            guard let last = id.lowercased().split(separator: ".").last else { return false }
            return fgSegments.contains(last)
        }
        func isSpriteInstanceRoot(_ id: String) -> Bool {
            let parts = id.lowercased().split(separator: ".")
            guard parts.count >= 2 else { return false }
            return fgSegments.contains(parts[parts.count - 2])
        }

        var entries: [(id: String, content: CGRect)] = []
        func collect(_ layer: ArtemisLayer, parent: CGAffineTransform, siblingHasImageBackdrop: Bool) {
            guard layer.visible else { return }
            if excludedRoots.contains(layer.id) { return }
            if !layer.id.isEmpty, layer.draggable || layer.messageLayer != nil { return }
            if !layer.id.isEmpty, isBackgroundOrCGBranch(layer.id) { return }
            if siblingHasImageBackdrop, !layer.id.isEmpty, !containsExplicitSpriteBranch(layer) { return }

            let t = layer.transform.concatenating(parent)
            if !layer.id.isEmpty && !containsExcluded(layer.id) {
                if layer.children.isEmpty {
                    if isFullBleedBackdrop(layer, parent: parent) { return }
                    if let content = spriteContentRect(of: layer, parent: parent, excludedRoots: excludedRoots) {
                        entries.append((layer.id, content))
                    }
                    return
                }
                // Never split an individual character instance (e.g. .fg.6 -> body .b.0 + face .b.1),
                // and never merge the bare multi-character .fg container into one rigid group.
                if isSpriteInstanceRoot(layer.id) {
                    if let content = spriteContentRect(of: layer, parent: parent, excludedRoots: excludedRoots, allowSparseFX: false) {
                        entries.append((layer.id, content))
                    }
                    return
                }
                if !isSpriteContainer(layer.id),
                   !layer.children.contains(where: { isSpriteInstanceRoot($0.id) }),
                   let grouped = shouldGroupAsSingleSprite(layer, parent: parent) {
                    entries.append((layer.id, grouped))
                    return
                }
            }
            let childrenShareImageBackdrop = !layer.id.isEmpty && hasDirectRealImageBackdrop(layer, parent: parent)
            for child in layer.children {
                collect(child, parent: t, siblingHasImageBackdrop: childrenShareImageBackdrop)
            }
        }
        collect(root, parent: .identity, siblingHasImageBackdrop: false)
        guard !entries.isEmpty else { return }

        // Helper: grounded Y transform for a given uniform scale and content rect.
        func anchoredTransform(scale s: Double, tx: Double, content: CGRect) -> CGAffineTransform {
            let ty: Double
            if stretchAlongY {
                if content.maxY >= stage.height * 0.85 {
                    ty = visibleRect.maxY - stage.height * s
                } else {
                    let fracY = max(0.0, min(1.0, Double(content.midY) / stage.height))
                    ty = visibleRect.minY + (visibleRect.height - stage.height * s) * fracY
                }
            } else {
                ty = visibleRect.minY
            }
            return CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: tx, ty: ty)
        }

        // Mode 1: Match Frame (always shrink uniformly by uiScale).
        if spriteScaleMode == 1 {
            for e in entries {
                let tx = stretchAlongY ? visibleRect.minX : (visibleRect.minX + (visibleRect.width - stage.width * uiScale) * max(0.0, min(1.0, Double(e.content.midX) / stage.width)))
                transforms[e.id] = anchoredTransform(scale: uiScale, tx: tx, content: e.content)
            }
            return
        }

        // Mode 2: Custom uniform scale (centered per sprite horizontally, clamped if possible).
        if spriteScaleMode == 2 {
            let s = max(0.70, min(1.25, spriteCustomScale))
            for e in entries {
                let tx: Double
                if stretchAlongY {
                    let scaledW = Double(e.content.width) * s
                    let targetMidX = Double(visibleRect.minX) + (Double(e.content.midX) / stage.width) * Double(visibleRect.width)
                    var desiredTx = targetMidX - Double(e.content.midX) * s
                    if scaledW <= Double(visibleRect.width),
                       e.content.minX >= -stage.width * 0.05, e.content.maxX <= stage.width * 1.05 {
                        let newMin = Double(e.content.minX) * s + desiredTx
                        let newMax = Double(e.content.maxX) * s + desiredTx
                        if newMin < Double(visibleRect.minX) { desiredTx += Double(visibleRect.minX) - newMin }
                        if newMax > Double(visibleRect.maxX) { desiredTx -= newMax - Double(visibleRect.maxX) }
                    }
                    tx = desiredTx
                } else {
                    let fracX = max(0.0, min(1.0, Double(e.content.midX) / stage.width))
                    tx = Double(visibleRect.minX) + (Double(visibleRect.width) - stage.width * s) * fracX
                }
                transforms[e.id] = anchoredTransform(scale: s, tx: tx, content: e.content)
            }
            return
        }

        // Mode 0: Fixed 1.00x (nudge inward only)
        // Mode 3: Area-Balanced sqrt(uiScale) (constant screen-area match + nudge inward)
        guard stretchAlongY else {
            for e in entries {
                let fracX = max(0.0, min(1.0, Double(e.content.midX) / stage.width))
                let tx = Double(visibleRect.minX) + (Double(visibleRect.width) - stage.width * uiScale) * fracX
                transforms[e.id] = anchoredTransform(scale: uiScale, tx: tx, content: e.content)
            }
            return
        }

        let fixedScale = (spriteScaleMode == 3 && stretchAlongY) ? sqrt(uiScale) : 1.0
        let baseTx = stage.width * 0.5 * (1.0 - fixedScale)

        let margin = min(16.0, Double(visibleRect.width) * 0.015)
        let availMinX = Double(visibleRect.minX) + margin
        let availMaxX = Double(visibleRect.maxX) - margin
        let availW = max(1.0, availMaxX - availMinX)

        // Apply constant fixedScale to offscreen tween sprites as well so they never pop
        // in size when crossing the screen edge.
        let onscreen = entries.filter {
            Double($0.content.maxX) > 20.0 && Double($0.content.minX) < stage.width - 20.0
        }.sorted { $0.content.midX < $1.content.midX }
        let onscreenIDs = Set(onscreen.map(\.id))
        for e in entries where !onscreenIDs.contains(e.id) {
            if abs(fixedScale - 1.0) > 0.001 {
                transforms[e.id] = anchoredTransform(scale: fixedScale, tx: baseTx, content: e.content)
            }
        }

        guard !onscreen.isEmpty else { return }

        let spanMin = Double(onscreen.map { $0.content.minX }.min() ?? 0)
        let spanMax = Double(onscreen.map { $0.content.maxX }.max() ?? 0)
        let spanW = max(1.0, spanMax - spanMin)

        // Small tolerance for 32x32 alpha-probe edge quantization on sprites that sit flush with stage edges.
        let edgeQuantTol = min(stage.width * 0.025, 48.0)
        let leftClipped = spanMin < -edgeQuantTol
        let rightClipped = spanMax > stage.width + edgeQuantTol

        // If a sprite is onscreen on the original stage, keep it inside [availMinX, availMaxX].
        // If it genuinely extends past the original stage edge (peeking / sliding / wide cropped bust),
        // align that original stage edge to visibleRect's edge so the cut line matches 1:1.
        let minAllowedTx = leftClipped
            ? Double(visibleRect.minX)
            : (availMinX - spanMin * fixedScale)
        let maxAllowedTx = rightClipped
            ? (Double(visibleRect.maxX) - stage.width * fixedScale)
            : (availMaxX - spanMax * fixedScale)

        // Case A: Cast fits cleanly at fixedScale without packing gaps.
        if minAllowedTx <= maxAllowedTx {
            let finalTx: Double
            if leftClipped && !rightClipped {
                finalTx = minAllowedTx
            } else if !leftClipped && rightClipped {
                finalTx = maxAllowedTx
            } else {
                finalTx = min(max(baseTx, minAllowedTx), maxAllowedTx)
            }
            if abs(fixedScale - 1.0) > 0.001 || abs(finalTx) > 0.5 {
                for e in onscreen {
                    transforms[e.id] = anchoredTransform(scale: fixedScale, tx: finalTx, content: e.content)
                }
            }
            return
        }

        // Case B: Cast bounding span exceeds visible targets; pack gaps inward at fixedScale
        // while preserving any deliberately clipped outer edge's exact 16:9 cut line.
        let leftTarget = leftClipped
            ? (Double(visibleRect.minX) + Double(onscreen[0].content.minX) * fixedScale)
            : availMinX
        let lastContent = onscreen[onscreen.count - 1].content
        let rightTarget = rightClipped
            ? (Double(visibleRect.maxX) + (Double(lastContent.maxX) - stage.width) * fixedScale)
            : availMaxX
        let targetW = max(1.0, rightTarget - leftTarget)

        var packedW = Double(onscreen[0].content.width)
        for i in 1 ..< onscreen.count {
            let prev = onscreen[i - 1].content
            let cur = onscreen[i].content
            let origGap = Double(cur.minX - prev.maxX)
            if origGap >= 0 {
                packedW += Double(cur.width)
            } else {
                packedW += max(0.0, Double(cur.maxX - prev.maxX))
            }
        }
        let scaledPackedW = packedW * fixedScale

        if onscreen.count >= 2 && scaledPackedW <= targetW {
            let extra = targetW - scaledPackedW
            let origTotalGap = max(1.0, spanW - packedW)
            var cursor = leftTarget
            for i in 0 ..< onscreen.count {
                let e = onscreen[i]
                if i > 0 {
                    let origGap = max(0.0, Double(e.content.minX - onscreen[i - 1].content.maxX))
                    cursor += (origGap / origTotalGap) * extra
                }
                let tx = cursor - Double(e.content.minX) * fixedScale
                transforms[e.id] = anchoredTransform(scale: fixedScale, tx: tx, content: e.content)
                if i + 1 < onscreen.count {
                    let nextOrigGap = Double(onscreen[i + 1].content.minX - e.content.maxX)
                    let advance = (nextOrigGap >= 0) ? Double(e.content.width) : max(0.0, Double(onscreen[i + 1].content.minX - e.content.minX))
                    cursor += advance * fixedScale
                }
            }
            return
        }

        // Case C: Still wider than screen even packed - preserve any outer cut line and map
        // centers proportionally while keeping scale strictly constant.
        guard onscreen.count >= 2 else {
            let e = onscreen[0]
            let soloTx: Double
            if leftClipped && !rightClipped {
                soloTx = Double(visibleRect.minX)
            } else if !leftClipped && rightClipped {
                soloTx = Double(visibleRect.maxX) - stage.width * fixedScale
            } else {
                soloTx = baseTx
            }
            transforms[e.id] = anchoredTransform(scale: fixedScale, tx: soloTx, content: e.content)
            return
        }
        let firstMid = Double(onscreen[0].content.midX)
        let lastMid = Double(onscreen[onscreen.count - 1].content.midX)
        let midSpan = max(1.0, lastMid - firstMid)
        let targetMinMid = leftClipped
            ? (Double(visibleRect.minX) + firstMid * fixedScale)
            : (availMinX + min(availW * 0.25, Double(onscreen[0].content.width) * fixedScale * 0.5))
        let targetMaxMid = rightClipped
            ? (Double(visibleRect.maxX) + (lastMid - stage.width) * fixedScale)
            : (availMaxX - min(availW * 0.25, Double(lastContent.width) * fixedScale * 0.5))
        let targetSpan = max(0.0, targetMaxMid - targetMinMid)
        for e in onscreen {
            let frac = (Double(e.content.midX) - firstMid) / midSpan
            let desiredMid = targetMinMid + frac * targetSpan
            let tx = desiredMid - Double(e.content.midX) * fixedScale
            transforms[e.id] = anchoredTransform(scale: fixedScale, tx: tx, content: e.content)
        }

    }

    // MARK: Toolbar Contrast Backdrop

    /// Detects an in-game horizontal toolbar row of small clickable buttons and, based on `mode`
    /// (`0` = auto low-contrast, `1` = always on, `2` = off), configures a virtual dark frosted
    /// pill rendered behind those buttons in `ArtemisMetalRenderer`.
    /// Returns `true` when `stage.toolbarBackdrop` changed and the stage needs redrawing.
    @discardableResult
    public func updateToolbarBackdrop(mode: Int) -> Bool {
        func apply(_ next: ArtemisStage.ToolbarBackdrop?) -> Bool {
            guard stage.toolbarBackdrop != next else { return false }
            stage.toolbarBackdrop = next
            return true
        }

        guard mode != 2, !hidden, stage.width > 0, stage.height > 0 else {
            lastToolbarKey = "off|\(mode)|\(hidden)"
            toolbarAutoEnabled = false
            return apply(nil)
        }

        if stage.presentationCount != lastToolbarAdvPresentation {
            lastToolbarAdvPresentation = stage.presentationCount
            let probe = interpreter.evalLuaString("if btn and btn.name then return btn.name end return ''") ?? ""
            lastToolbarAdvAllowed = probe.isEmpty || probe == "adv"
        }
        guard lastToolbarAdvAllowed, !isNativeBacklogOpen else {
            lastToolbarKey = "menu|\(stage.presentationCount)"
            return apply(nil)
        }

        guard let root = stage.layer("") else { return apply(nil) }
        struct ButtonItem {
            let layer: ArtemisLayer
            let stageRect: CGRect
        }
        struct CandidateRow {
            let parentID: String
            let localPill: CGRect
            let stageUnion: CGRect
            let buttons: [ButtonItem]
        }

        func hasClickEvent(_ node: ArtemisLayer, depth: Int = 0) -> Bool {
            if stage.events[node.id]?["click"]?.enabled == true { return true }
            guard depth < 2 else { return false }
            return node.children.contains { hasClickEvent($0, depth: depth + 1) }
        }

        func representativeImage(in node: ArtemisLayer, toParent: CGAffineTransform, depth: Int = 0) -> (layer: ArtemisLayer, localRect: CGRect)? {
            guard node.visible, node.alpha > 0 else { return nil }
            let nt = node.transform.concatenating(toParent)
            if node.image != nil, node.width > 0, node.height > 0 {
                let r = CGRect(x: 0, y: 0, width: node.width, height: node.height).applying(nt)
                return (node, r)
            }
            guard depth < 3 else { return nil }
            for sub in node.children {
                if let hit = representativeImage(in: sub, toParent: nt, depth: depth + 1) {
                    return hit
                }
            }
            return nil
        }

        var excluded: Set<String> = []
        if let dlg = frameworkDialogRoot { excluded.insert(dlg) }
        if let menu = lastMenuRoot { excluded.insert(menu) }

        var best: CandidateRow?
        func scan(_ layer: ArtemisLayer, parent: CGAffineTransform) {
            guard layer.visible, !excluded.contains(layer.id) else { return }
            let t = layer.transform.concatenating(parent)

            if !layer.id.isEmpty, layer.children.count >= 4 {
                var items: [ButtonItem] = []
                var localUnion: CGRect?
                var stageUnion: CGRect?
                var minMidY = Double.infinity
                var maxMidY = -Double.infinity

                for child in layer.children {
                    guard child.visible, child.alpha > 0,
                          hasClickEvent(child),
                          let rep = representativeImage(in: child, toParent: .identity) else { continue }
                    let localRect = rep.localRect
                    let stRect = localRect.applying(t)
                    guard stRect.width > 4, stRect.height > 4,
                          stRect.width <= stage.width * 0.16,
                          stRect.height <= stage.height * 0.12 else { continue }
                    items.append(ButtonItem(layer: rep.layer, stageRect: stRect))
                    localUnion = localUnion.map { $0.union(localRect) } ?? localRect
                    stageUnion = stageUnion.map { $0.union(stRect) } ?? stRect
                    minMidY = min(minMidY, Double(stRect.midY))
                    maxMidY = max(maxMidY, Double(stRect.midY))
                }

                if items.count >= 4, let lUnion = localUnion, let sUnion = stageUnion,
                   (maxMidY - minMidY) <= stage.height * 0.04,
                   sUnion.width >= stage.width * 0.28, sUnion.width <= stage.width * 0.99,
                   sUnion.height <= stage.height * 0.12,
                   sUnion.midY >= stage.height * 0.50 {
                    let padX = min(18.0, Double(lUnion.height) * 0.34)
                    let padY = min(9.0, Double(lUnion.height) * 0.18)
                    let pill = lUnion.insetBy(dx: -padX, dy: -padY)
                    if best == nil || items.count > best!.buttons.count {
                        best = CandidateRow(parentID: layer.id, localPill: pill, stageUnion: sUnion, buttons: items)
                    }
                }
            }

            for child in layer.children { scan(child, parent: t) }
        }
        scan(root, parent: .identity)

        guard let row = best else {
            let noneKey = "none|\(mode)|\(stage.presentationCount)"
            if noneKey != lastToolbarKey {
                lastToolbarKey = noneKey
                record("[ToolbarPill] mode=\(mode) found=nil adv=\(lastToolbarAdvAllowed)")
            }
            return apply(nil)
        }

        let pillOpacity = 0.56
        if mode == 1 {
            let onKey = "on|\(row.parentID)|\(row.buttons.count)|\(Int(row.localPill.minX))x\(Int(row.localPill.width))"
            if onKey != lastToolbarKey {
                lastToolbarKey = onKey
                record("[ToolbarPill] mode=1 ON parent=\(row.parentID) btns=\(row.buttons.count) rect=\(Int(row.localPill.minX)),\(Int(row.localPill.minY)) \(Int(row.localPill.width))x\(Int(row.localPill.height))")
            }
            return apply(ArtemisStage.ToolbarBackdrop(parentID: row.parentID, rect: row.localPill, opacity: pillOpacity))
        }

        // Mode 0: Auto WCAG contrast check against rendered scene behind the toolbar row.
        var bgLayers: [(layer: ArtemisLayer, transform: CGAffineTransform, alpha: Double)] = []
        var reachedToolbar = false
        func collectBG(_ layer: ArtemisLayer, parent: CGAffineTransform, opacity: Double) {
            if reachedToolbar || !layer.visible { return }
            if layer.id == row.parentID { reachedToolbar = true; return }
            let a = opacity * layer.alpha / 255.0
            guard a > 0.01 else { return }
            let t = layer.transform.concatenating(parent)
            if layer.width > 0, layer.height > 0, layer.image != nil || layer.color != nil {
                let drawn = CGRect(x: 0, y: 0, width: layer.width, height: layer.height).applying(t)
                if drawn.intersects(row.stageUnion) {
                    bgLayers.append((layer, t, a))
                }
            }
            for child in layer.children { collectBG(child, parent: t, opacity: a) }
        }
        collectBG(root, parent: .identity, opacity: 1.0)

        let bgSig = bgLayers.suffix(4).map {
            let idPart = $0.layer.maskedImage.map { "\(ObjectIdentifier($0).hashValue)" } ?? "\($0.layer.color ?? 0)"
            return "\($0.layer.id):\(idPart):\(Int($0.alpha * 100))"
        }.joined(separator: ",")
        let key = "auto|\(stage.presentationCount)|\(row.parentID)|\(row.buttons.count)|\(Int(row.stageUnion.minX))x\(Int(row.stageUnion.minY))|\(bgSig)"
        guard key != lastToolbarKey else { return false }
        lastToolbarKey = key

        let bgW = 32, bgH = 8
        let bgStride = bgW * 4
        guard let bgBuf = calloc(bgH * bgStride, 1) else { return false }
        defer { free(bgBuf) }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let bgCtx = CGContext(
            data: bgBuf, width: bgW, height: bgH, bitsPerComponent: 8, bytesPerRow: bgStride,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }

        // Flip to top-down stage coords mapped onto row.stageUnion.
        let sx = Double(bgW) / max(1.0, Double(row.stageUnion.width))
        let sy = Double(bgH) / max(1.0, Double(row.stageUnion.height))
        bgCtx.translateBy(x: 0, y: CGFloat(bgH))
        bgCtx.scaleBy(x: CGFloat(sx), y: CGFloat(-sy))
        bgCtx.translateBy(x: -row.stageUnion.minX, y: -row.stageUnion.minY)
        bgCtx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        bgCtx.fill(row.stageUnion)

        for entry in bgLayers {
            bgCtx.saveGState()
            bgCtx.setAlpha(CGFloat(entry.alpha))
            bgCtx.concatenate(entry.transform)
            let local = CGRect(x: 0, y: 0, width: entry.layer.width, height: entry.layer.height)
            if let col = entry.layer.color {
                let ca = CGFloat((col >> 24) & 0xFF) / 255
                let cr = CGFloat((col >> 16) & 0xFF) / 255
                let cg = CGFloat((col >> 8) & 0xFF) / 255
                let cb = CGFloat(col & 0xFF) / 255
                bgCtx.setFillColor(red: cr, green: cg, blue: cb, alpha: ca)
                bgCtx.fill(local)
            }
            if let img = entry.layer.maskedImage {
                let drawImg: CGImage
                if let clip = entry.layer.clip,
                   let cropped = img.cropping(to: clip.intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height)).integral) {
                    drawImg = cropped
                } else {
                    drawImg = img
                }
                bgCtx.translateBy(x: 0, y: local.height)
                bgCtx.scaleBy(x: 1, y: -1)
                bgCtx.draw(drawImg, in: local)
            }
            bgCtx.restoreGState()
        }
        let bgPx = bgBuf.assumingMemoryBound(to: UInt8.self)

        func srgbLinear(_ c: Double) -> Double {
            c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
        }
        func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
            0.2126 * srgbLinear(r) + 0.7152 * srgbLinear(g) + 0.0722 * srgbLinear(b)
        }
        func contrast(_ l1: Double, _ l2: Double) -> Double {
            (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }

        let fgW = 16, fgH = 8
        let fgStride = fgW * 4
        guard let fgBuf = calloc(fgH * fgStride, 1) else { return false }
        defer { free(fgBuf) }
        guard let fgCtx = CGContext(
            data: fgBuf, width: fgW, height: fgH, bitsPerComponent: 8, bytesPerRow: fgStride,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        let fgPx = fgBuf.assumingMemoryBound(to: UInt8.self)

        var rawRatios: [Double] = []
        var pillRatios: [Double] = []
        let pillR = 0.04, pillG = 0.05, pillB = 0.08

        for item in row.buttons {
            guard let img = item.layer.maskedImage else { continue }
            let drawImg: CGImage
            if let clip = item.layer.clip,
               let cropped = img.cropping(to: clip.intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height)).integral) {
                drawImg = cropped
            } else {
                drawImg = img
            }

            // Sample background directly behind this button.
            let bx0 = max(0, min(bgW - 1, Int(((item.stageRect.minX - row.stageUnion.minX) * sx).rounded(.down))))
            let bx1 = max(bx0, min(bgW - 1, Int(((item.stageRect.maxX - row.stageUnion.minX) * sx).rounded(.down))))
            var br = 0.0, bg = 0.0, bb = 0.0, bc = 0.0
            for y in 0 ..< bgH {
                for x in bx0 ... bx1 {
                    let off = y * bgStride + x * 4
                    let ba = Double(bgPx[off + 3])
                    if ba > 0 {
                        br += min(1.0, Double(bgPx[off]) / ba)
                        bg += min(1.0, Double(bgPx[off + 1]) / ba)
                        bb += min(1.0, Double(bgPx[off + 2]) / ba)
                        bc += 1.0
                    }
                }
            }
            guard bc > 0 else { continue }
            br /= bc; bg /= bc; bb /= bc
            let bgLum = luminance(br, bg, bb)

            // Dark pill composited over the sampled background.
            let pbr = pillR * pillOpacity + br * (1.0 - pillOpacity)
            let pbg = pillG * pillOpacity + bg * (1.0 - pillOpacity)
            let pbb = pillB * pillOpacity + bb * (1.0 - pillOpacity)
            let pillBgLum = luminance(pbr, pbg, pbb)

            // Sample button foreground glyph pixels.
            fgCtx.clear(CGRect(x: 0, y: 0, width: fgW, height: fgH))
            fgCtx.draw(drawImg, in: CGRect(x: 0, y: 0, width: fgW, height: fgH))
            var wSum = 0.0, fr = 0.0, fg = 0.0, fb = 0.0
            for i in 0 ..< (fgW * fgH) {
                let off = i * 4
                let a = Double(fgPx[off + 3])
                if a >= 32 {
                    let af = a / 255.0
                    fr += min(1.0, Double(fgPx[off]) / a) * af
                    fg += min(1.0, Double(fgPx[off + 1]) / a) * af
                    fb += min(1.0, Double(fgPx[off + 2]) / a) * af
                    wSum += af
                }
            }
            guard wSum > 0 else { continue }
            let meanA = min(1.0, max(0.35, wSum / max(1.0, Double(fgW * fgH) * 0.25)))
            let ur = fr / wSum, ug = fg / wSum, ub = fb / wSum
            let fgEffLum = luminance(ur * meanA + br * (1.0 - meanA), ug * meanA + bg * (1.0 - meanA), ub * meanA + bb * (1.0 - meanA))
            let fgPillLum = luminance(ur * meanA + pbr * (1.0 - meanA), ug * meanA + pbg * (1.0 - meanA), ub * meanA + pbb * (1.0 - meanA))

            rawRatios.append(contrast(fgEffLum, bgLum))
            pillRatios.append(contrast(fgPillLum, pillBgLum))
        }

        guard !rawRatios.isEmpty else { return apply(nil) }
        rawRatios.sort()
        pillRatios.sort()
        let p25 = rawRatios[rawRatios.count / 4]
        let median = rawRatios[rawRatios.count / 2]
        let pillMedian = pillRatios[pillRatios.count / 2]

        let improved = pillMedian > median * 1.25
        if toolbarAutoEnabled {
            if !improved || (p25 > 3.8 && median > 4.6) {
                toolbarAutoEnabled = false
            }
        } else if improved && (p25 < 3.0 || median < 3.8) {
            toolbarAutoEnabled = true
        }

        record(String(format: "[ToolbarPill] mode=0 %@ parent=%@ btns=%d rawP25=%.2f rawMed=%.2f pillMed=%.2f", toolbarAutoEnabled ? "ON" : "OFF", row.parentID, row.buttons.count, p25, median, pillMedian))
        return apply(toolbarAutoEnabled ? ArtemisStage.ToolbarBackdrop(parentID: row.parentID, rect: row.localPill, opacity: pillOpacity) : nil)
    }

    // MARK: Reset

    /// `[reset]`: the engine restarts from the boot script, keeping only `g.` variables.
    private func resetEngine() {
        cachedUIRoots = false
        frameworkMessageRoot = nil
        frameworkDialogRoot = nil
        isButtonFramework = false
        lastMenuRoot = nil
        lastMenuIsTitle = false
        spriteMetricsCache.removeAllObjects()
        stage.displayTransforms = [:]
        writeGlobals()
        let globals = interpreter.variables.filter { Self.isPersistent($0.key) }
        let binaryGlobals = interpreter.binaryVariables.filter { Self.isPersistent($0.key) }
        stage.deleteLayer("")
        stage.present(transition: nil)
        messages.restore([], current: "default", stack: [], defaultFont: ArtemisMessages.Font())
        media?.soundTag(ArtemisTag(name: "sstop", attributes: [:], order: [])) { _ in nil }
        interpreter.resetForReboot(keeping: globals, binaryGlobals: binaryGlobals)
        keyHandlers = [:]
        engineHandlers = [:]
        savedWaits = []
        pendingText = nil
        hidden = false
        autoMode = false
        skipMode = false
        debugSkipActive = false
        debugSkipRemaining = 0
        lastToolbarKey = ""
        lastToolbarAdvPresentation = -1
        lastToolbarAdvAllowed = true
        toolbarAutoEnabled = false
        stage.toolbarBackdrop = nil
        rightClickAllowed = true
        rightClickFile = "rclick.iet"
        wait = .none
        do {
            try interpreter.boot(Self.bootScript(fileSystem))
        } catch {
            failure = "reset: \(error)"
            return
        }
        record("engine reset")
        runInterpreter()
    }

    // MARK: Saves

    /// Games open their web pages and nothing else: http and https links only.
    static func webURL(_ string: String) -> URL? {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    /// The most a game puts on the clipboard (characters).
    static let clipboardLimit = 4096

    private var saveRoot: URL { savePath ?? fileSystem.gameRoot.appendingPathComponent("savedata", isDirectory: true) }

    /// A file the game names in the save folder; nil when the name would leave it.
    private func resolveSavePath(_ file: String) -> URL? {
        containedSavePath(file, in: saveRoot)
    }

    private func waitName(_ wait: Wait) -> String {
        switch wait {
        case .click: return "click"
        case .stop: return "stop"
        default: return "none"
        }
    }

    /// Optional save filename in `savePath` to load as soon as boot initialization finishes,
    /// skipping brand logos, OP videos, language selection, and the main menu.
    public var pendingAutoLoadFile: String?
    private var autoLoadWaitSince: Double?

    /// Attempts to load `pendingAutoLoadFile` once the game's Lua environment is ready.
    /// Returns `true` when finished (loaded, missing, failed, or timed out).
    @discardableResult
    public func tryAutoLoadPendingSave(now: Double? = nil) -> Bool {
        guard let file = pendingAutoLoadFile else { return true }
        let t = now ?? self.now
        if autoLoadWaitSince == nil { autoLoadWaitSince = t }

        guard let url = resolveSavePath(file), FileManager.default.fileExists(atPath: url.path) else {
            record("[AutoContinue] missing save \(file); booting normally")
            pendingAutoLoadFile = nil
            autoLoadWaitSince = nil
            return true
        }

        let ready: Bool
        if interpreter.defersLuaCalls {
            let luaReady = interpreter.evalLuaString("return (init and scr and gscr and conf and log) and '1' or '0'") == "1"
            ready = luaReady || interpreter.luaEventHandlers["onLoad"] != nil
        } else {
            ready = (wait == .stop || wait == .click)
        }

        if !ready {
            let elapsed = t - (autoLoadWaitSince ?? t)
            if elapsed > 5000 {
                record("[AutoContinue] timed out waiting for boot readiness; booting normally")
                pendingAutoLoadFile = nil
                autoLoadWaitSince = nil
                return true
            }
            if wait != .stop {
                if case .time = wait {
                    finishTweensNow()
                    wait = .none
                    runInterpreter()
                } else if case .sound = wait {
                    wait = .none
                    runInterpreter()
                } else if case .videoLayer = wait {
                    wait = .none
                    runInterpreter()
                }
                return false
            }
        }

        pendingAutoLoadFile = nil
        autoLoadWaitSince = nil
        record("[AutoContinue] auto-loading \(file) (wait=\(wait))")
        media?.soundTag(ArtemisTag(name: "sstop", attributes: [:], order: [])) { _ in nil }
        if load(from: file, transition: nil) {
            if wait == .none { runInterpreter() }
            return true
        }
        record("[AutoContinue] failed to load \(file); booting normally")
        if wait == .none { runInterpreter() }
        return true
    }

    private var loadedBOWX: ArtemisBOW.BOWXData?
    private var loadedBOWG: ArtemisBOW.BOWGData?
    private var loadedBOWS: ArtemisBOW.BOWSData?

    func captureState(wait: Wait) -> ArtemisSaveState {
        // Inside a menu or button routine, keep only the reading position underneath it.
        let limit = interpreter.firstInterruptIndex
        let (messageLayers, current, stack, defaultFont) = messages.saved()
        return ArtemisSaveState(
            frames: interpreter.savedFrames(upTo: limit),
            variables: interpreter.variables.filter { !$0.key.hasPrefix("t.") && !$0.key.hasPrefix("s.") && !Self.isPersistent($0.key) },
            binaryVariables: interpreter.binaryVariables.filter { !$0.key.hasPrefix("t.") && !Self.isPersistent($0.key) },
            layers: stage.savedLayers(), events: stage.savedEvents(),
            messages: messageLayers, currentMessage: current, messageStack: stack, defaultFont: defaultFont,
            wait: waitName(wait), pendingText: pendingText, keyHandlers: keyHandlers,
            rightClickFile: rightClickFile, rightClickAllowed: rightClickAllowed, hideWindows: hideWindows, music: music,
            luaEventHandlers: interpreter.luaEventHandlers, engineHandlers: engineHandlers)
    }

    private var usesPCBinarySaves: Bool {
        Self.prefersWindows(fileSystem) || loadedBOWX != nil || loadedBOWG != nil || loadedBOWS != nil
            || FileManager.default.fileExists(atPath: saveRoot.appendingPathComponent("saveg.dat").path)
            || FileManager.default.fileExists(atPath: saveRoot.appendingPathComponent("system.dat").path)
    }

    @discardableResult
    private func save(to file: String) -> Bool {
        interpreter.callLuaEvent("onSave")
        let state = checkpoint ?? captureState(wait: savedWaits.first ?? wait)
        guard let url = resolveSavePath(file) else {
            record("save failed: \(file) is outside the save folder")
            return false
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if usesPCBinarySaves {
                let data = try ArtemisBOW.encodeBOWS(from: state, template: loadedBOWS, encoding: fileSystem.encoding, fileSystem: fileSystem)
                try data.write(to: url, options: .atomic)
            } else {
                try JSONEncoder().encode(state).write(to: url, options: .atomic)
            }
            writeGlobals()
            record("saved \(url.lastPathComponent)")
            return true
        } catch {
            record("save failed: \(error)")
            return false
        }
    }

    /// Restores a save. Returns whether it worked (the script then waits where the save was).
    private func load(from file: String, transition: ArtemisTag?) -> Bool {
        guard let url = resolveSavePath(file), let data = try? Data(contentsOf: url) else {
            record("[ShioriLoad] load failed: no save at \(file) root=\(saveRoot.path)")
            return false
        }
        record("[ShioriLoad] reading \(url.lastPathComponent) (\(data.count)B magic=\(String(decoding: data.prefix(4), as: UTF8.self)))")
        let state: ArtemisSaveState
        if data.prefix(4) == Data("BOWS".utf8) {
            do {
                let bows = try ArtemisBOW.decodeBOWS(data)
                loadedBOWS = bows
                state = try ArtemisBOW.toSaveState(bows, encoding: fileSystem.encoding, fileSystem: fileSystem)
            } catch {
                record("load failed (BOWS): \(error)")
                return false
            }
        } else if let decoded = try? JSONDecoder().decode(ArtemisSaveState.self, from: data) {
            state = decoded
        } else {
            record("load failed: no save at \((file as NSString).lastPathComponent)")
            return false
        }
        guard restore(state, transition: transition) else { return false }
        record("loaded \(url.lastPathComponent)")
        return true
    }

    /// Puts a saved state back (a save file or e:loadFromMemory).
    private func restore(_ state: ArtemisSaveState, transition: ArtemisTag?) -> Bool {
        do {
            try interpreter.restore(frames: state.frames, running: state.wait == "none" && interpreter.defersLuaCalls)
        } catch {
            record("load failed: \(error)")
            return false
        }
        let globals = interpreter.variables.filter {
            Self.isPersistent($0.key) || $0.key == "sc.width" || $0.key == "sc.height" || $0.key == "os.name"
        }
        let binaryGlobals = interpreter.binaryVariables.filter { Self.isPersistent($0.key) }
        interpreter.variables = state.variables.merging(globals) { _, global in global }
        interpreter.binaryVariables = (state.binaryVariables ?? [:]).merging(binaryGlobals) { _, global in global }
        if let lh = state.luaEventHandlers, !lh.isEmpty {
            interpreter.luaEventHandlers.merge(lh) { _, restored in restored }
        }
        if let eh = state.engineHandlers, !eh.isEmpty {
            engineHandlers.merge(eh) { _, restored in restored }
        }
        stage.restore(layers: state.layers, events: state.events)
        messages.restore(state.messages, current: state.currentMessage, stack: state.messageStack, defaultFont: state.defaultFont)
        pendingText = state.pendingText
        keyHandlers = state.keyHandlers
        rightClickFile = state.rightClickFile
        rightClickAllowed = state.rightClickAllowed
        hideWindows = state.hideWindows
        savedWaits = []
        hidden = false
        autoMode = false
        skipMode = false
        media?.soundTag(ArtemisTag(name: "sstop", attributes: [:], order: [])) { _ in nil }
        if let music = state.music {
            self.music = music
            media?.soundTag(ArtemisTag(name: "splay", attributes: music, order: music.keys.sorted())) { [fileSystem] in try? fileSystem.data($0) }
        }
        let type = transition?["type"]
        stage.present(transition: type.map { ArtemisTag(name: "trans", attributes: ["type": $0, "time": transition?["time"] ?? "500"], order: ["type", "time"]) })
        switch state.wait {
        case "click": wait = .click
        case "stop": wait = .stop
        default: wait = .none
        }
        interpreter.callLuaEvent("onLoad")
        return true
    }

    private var globalsURL: URL { saveRoot.appendingPathComponent("global.json") }
    private var systemDatURL: URL { saveRoot.appendingPathComponent("system.dat") }
    private var savegDatURL: URL { saveRoot.appendingPathComponent("saveg.dat") }

    private func loadGlobals() {
        if let data = try? Data(contentsOf: saveRoot.appendingPathComponent("read.json")),
           let positions = try? JSONDecoder().decode([String].self, from: data) {
            readPositions = Set(positions)
        }
        if let data = try? Data(contentsOf: systemDatURL),
           data.prefix(4) == Data("BOWX".utf8),
           let bowx = try? ArtemisBOW.decodeBOWX(data, encoding: fileSystem.encoding) {
            loadedBOWX = bowx
            for (k, v) in bowx.variables where Self.isPersistent(k) {
                interpreter.setRawVariable(k, data: v)
            }
        }
        if let data = try? Data(contentsOf: savegDatURL),
           data.prefix(4) == Data("BOWG".utf8),
           let bowg = try? ArtemisBOW.decodeBOWG(data, encoding: fileSystem.encoding) {
            loadedBOWG = bowg
            for (k, v) in bowg.variables {
                interpreter.setRawVariable(k, data: v)
            }
            return
        }
        guard let data = try? Data(contentsOf: globalsURL),
              let globals = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        interpreter.variables.merge(globals) { _, saved in saved }
    }

    static func isPersistent(_ name: String) -> Bool {
        name.hasPrefix("g.") || ["s.bgmvol", "s.sevol", "s.videovol", "s.automodewait"].contains(name)
            || name.hasPrefix("s.segain.")
    }

    public func saveGlobals() {
        if interpreter.defersLuaCalls { interpreter.callLuaEvent("onSave") }
        writeGlobals()
    }

    private func writeGlobals() {
        try? FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        if usesPCBinarySaves {
            var sysMap: [String: Data] = Dictionary(loadedBOWX?.variables ?? [], uniquingKeysWith: { _, b in b })
            var sysOrder: [String] = loadedBOWX?.variables.map(\.key) ?? []
            func setSys(_ k: String, _ v: Data) {
                if sysMap[k] == nil { sysOrder.append(k) }
                sysMap[k] = v
            }
            for k in interpreter.variables.keys where Self.isPersistent(k) && !k.hasPrefix("g.") {
                setSys(k, (interpreter.variables[k] ?? "").data(using: fileSystem.encoding) ?? Data())
            }
            for k in interpreter.binaryVariables.keys where Self.isPersistent(k) && !k.hasPrefix("g.") {
                if let d = interpreter.binaryVariables[k] { setSys(k, d) }
            }
            let defaults: [(String, String)] = [
                ("s.llp64", "1"), ("s.savedataversion", "1003"), ("s.windowsversion", "10.0"), ("s.engineversion", "3307")
            ]
            for (k, v) in defaults where sysMap[k] == nil { setSys(k, Data(v.utf8)) }
            let bowxVars = sysOrder.compactMap { k in sysMap[k].map { (k, $0) } }
            let bowx = ArtemisBOW.BOWXData(version: 1003, variables: bowxVars, trailer: loadedBOWX?.trailer ?? Data(count: 24))
            if let encoded = try? ArtemisBOW.encodeBOWX(bowx, encoding: fileSystem.encoding) {
                loadedBOWX = bowx
                if (try? Data(contentsOf: systemDatURL)) != encoded {
                    try? encoded.write(to: systemDatURL, options: .atomic)
                }
            }

            var gVars: [(String, Data)] = []
            var seenG: Set<String> = []
            let preferredOrder = ["g.script", "g.system", "g.config", "g.win32x64"]
            let allG = Set(interpreter.variables.keys.filter { $0.hasPrefix("g.") })
                .union(interpreter.binaryVariables.keys.filter { $0.hasPrefix("g.") })
            let orderedG = preferredOrder.filter { allG.contains($0) } + allG.subtracting(preferredOrder).sorted()
            for k in orderedG {
                if let d = interpreter.binaryVariables[k] {
                    gVars.append((k, d)); seenG.insert(k)
                } else if let s = interpreter.variables[k] {
                    gVars.append((k, s.data(using: fileSystem.encoding) ?? Data(s.utf8))); seenG.insert(k)
                }
            }
            if !seenG.contains("g.win32x64") {
                gVars.append(("g.win32x64", Data("win64_1".utf8)))
            }
            let readScripts = loadedBOWG?.readScripts ?? [
                ArtemisBOW.BOWGReadScript(path: Self.bootScript(fileSystem), values: [1, 0])
            ]
            let bowg = ArtemisBOW.BOWGData(version: 1003, readScripts: readScripts, variables: gVars, trailer: loadedBOWG?.trailer ?? Data(count: 32))
            if let encoded = try? ArtemisBOW.encodeBOWG(bowg, encoding: fileSystem.encoding) {
                loadedBOWG = bowg
                if (try? Data(contentsOf: savegDatURL)) != encoded {
                    try? encoded.write(to: savegDatURL, options: .atomic)
                }
            }
            return
        }
        try? JSONEncoder().encode(Array(readPositions).sorted()).write(to: saveRoot.appendingPathComponent("read.json"), options: .atomic)
        let globals = interpreter.variables.filter { Self.isPersistent($0.key) }
        try? JSONEncoder().encode(globals).write(to: globalsURL, options: .atomic)
    }

    private func writePNG(_ image: CGImage, to url: URL, width: Int?, height: Int?) {
        var output = image
        if let width, let height, width > 0, height > 0,
           let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            output = context.makeImage() ?? image
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, output, nil)
        CGImageDestinationFinalize(destination)
    }

    // MARK: Config

    private static func prefersWindows(_ fs: ArtemisFileSystem) -> Bool {
        let tables = fs.files.keys.filter { $0.hasPrefix("system/table/list_") }
        let hasIOS = tables.contains { $0.hasPrefix("system/table/list_ios") }
        let hasWindows = tables.contains { $0.hasPrefix("system/table/list_windows") }
        return !hasIOS && hasWindows
    }

    static func stageSize(_ fs: ArtemisFileSystem) -> (Int, Int) {
        let ini = iniValues(fs)
        let win = prefersWindows(fs)
        let width = Int((win ? (ini["[WINDOWS]WIDTH"] ?? ini["[IOS]WIDTH"]) : (ini["[IOS]WIDTH"] ?? ini["[WINDOWS]WIDTH"])) ?? "") ?? 1280
        let height = Int((win ? (ini["[WINDOWS]HEIGHT"] ?? ini["[IOS]HEIGHT"]) : (ini["[IOS]HEIGHT"] ?? ini["[WINDOWS]HEIGHT"])) ?? "") ?? 720
        return (width, height)
    }

    static func bootScript(_ fs: ArtemisFileSystem) -> String {
        let ini = iniValues(fs)
        let win = prefersWindows(fs)
        return (win ? (ini["[WINDOWS]BOOT"] ?? ini["[IOS]BOOT"]) : (ini["[IOS]BOOT"] ?? ini["[WINDOWS]BOOT"])) ?? "system/first.iet"
    }

    /// system.ini as "[SECTION]KEY" -> value.
    static func iniValues(_ fs: ArtemisFileSystem) -> [String: String] {
        guard let data = try? fs.data("system.ini") else { return [:] }
        var section = ""
        var values: [String: String] = [:]
        for raw in decodeScriptText(data, encoding: fs.encoding).split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") { section = line.uppercased(); continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).uppercased()
            values[section + key] = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        }
        return values
    }
}
