// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import CoreGraphics
import Foundation

/// Everything `[save]` keeps: script position, variables (not `t.` or `g.`), the layer
/// tree, layer events, message layers, input setup and music. Lua state is not saved
/// (the engine doesn't either; games keep what they need in variables).
struct ArtemisSaveState: Codable, Sendable {
    struct Frame: Codable, Sendable {
        var file: String
        var pc: Int
        var locals: [String: String]
        var isMacro: Bool
        var interrupt: Bool
        var rightClick: Bool
    }

    struct SavedAnime: Codable, Equatable, Sendable {
        struct Frame: Codable, Equatable, Sendable {
            var time: Double
            var file: String
            var properties: [String: String]
        }
        var loop: Int
        var endTime: Double?
        var frames: [Frame]
    }

    struct Layer: Codable, Sendable {
        var id: String
        var file: String?
        var color: UInt32?
        var width, height, left, top, alpha, xscale, yscale, rotate: Double
        var anchorX, anchorY: Double?
        var visible: Bool
        var messageLayer: String?
        /// A video layer's file and looping (it restarts on load).
        var video: String?
        var videoLoops: Bool?
        /// `lyprop shader=` (the newer generation's tints and blurs).
        var shader: String?
        var shaderValues: [String: String]?
        var shaderTextures: [String: String]? = nil
        var clip: [Double]? = nil
        var blendMode: String? = nil
        var negative: Bool? = nil
        var grayscale: Bool? = nil
        var colorMultiply: UInt32? = nil
        var reverseX: Bool? = nil
        var reverseY: Bool? = nil
        var clickThreshold: Double? = nil
        var draggable: Bool? = nil
        var dragArea: [Double]? = nil
        var intermediateRender: Bool? = nil
        var maskFile: String? = nil
        var anime: SavedAnime? = nil
    }

    struct Message: Codable, Sendable {
        var id: String
        var font: ArtemisMessages.Font
        var text: String
        var visible: Bool
        var pageHidden: Bool
        /// The page as styled runs (saves from before runs have text only).
        var runs: [ArtemisMessages.Run]?
        var links: [ArtemisMessages.Link]?
        var layered: Bool?
    }

    var version = 1
    var frames: [Frame]
    var variables: [String: String]
    var binaryVariables: [String: Data]? = nil
    var layers: [Layer]
    var events: [String: [String: [String: String]]]
    var messages: [Message]
    var currentMessage: String
    var messageStack: [String]
    var defaultFont: ArtemisMessages.Font
    var wait: String
    var pendingText: String?
    var keyHandlers: [String: [String: String]]
    var rightClickFile: String
    var rightClickAllowed: Bool
    var hideWindows: [String]
    var music: [String: String]?
    var luaEventHandlers: [String: String]? = nil
    var engineHandlers: [String: [String: String]]? = nil
}


extension ArtemisStage {
    func savedLayers() -> [ArtemisSaveState.Layer] {
        var result: [ArtemisSaveState.Layer] = []
        func visit(_ layer: ArtemisLayer) {
            let clipArr = layer.clip.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] }
            let dragArr = layer.dragArea.map { [Double($0.minX), Double($0.minY), Double($0.maxX), Double($0.maxY)] }
            let savedAnime = layer.anime.map { anime in
                ArtemisSaveState.SavedAnime(
                    loop: anime.loop,
                    endTime: anime.endTime,
                    frames: anime.frames.map { .init(time: $0.time, file: $0.file, properties: $0.properties) }
                )
            }
            result.append(.init(
                id: layer.id, file: layer.file, color: layer.color, width: layer.width, height: layer.height,
                left: layer.left, top: layer.top, alpha: layer.alpha, xscale: layer.xscale, yscale: layer.yscale,
                rotate: layer.rotate, anchorX: layer.anchorX, anchorY: layer.anchorY, visible: layer.visible,
                messageLayer: layer.messageLayer,
                video: layer.video == nil ? nil : layer.file, videoLoops: layer.video?.loop,
                shader: layer.shader?.name, shaderValues: layer.shader?.values,
                shaderTextures: layer.shader?.textures.isEmpty == false ? layer.shader?.textures : nil,
                clip: clipArr,
                blendMode: layer.blendMode == "normal" ? nil : layer.blendMode,
                negative: layer.negative ? true : nil,
                grayscale: layer.grayscale ? true : nil,
                colorMultiply: layer.colorMultiply == 0xFFFFFF ? nil : layer.colorMultiply,
                reverseX: layer.reverseX ? true : nil,
                reverseY: layer.reverseY ? true : nil,
                clickThreshold: layer.clickThreshold,
                draggable: layer.draggable ? true : nil,
                dragArea: dragArr,
                intermediateRender: layer.intermediateRender ? true : nil,
                maskFile: layer.maskFile,
                anime: savedAnime
            ))
            layer.children.forEach(visit)
        }
        root.children.forEach(visit)
        return result
    }

    func restore(layers: [ArtemisSaveState.Layer], events: [String: [String: [String: String]]]) {
        deleteLayer("")
        animeLayers.removeAll()
        for saved in layers {
            let layer = ensureLayer(saved.id)
            if let file = saved.video, let video = loadVideo?(file, saved.videoLoops ?? false) {
                createVideo(id: saved.id, file: file, video: video)
            }
            layer.file = saved.file
            layer.image = saved.video != nil ? layer.image : saved.file.flatMap { file in
                [file, file + ".png", file + ".jpg", file + ".bmp", file + ".jpeg"].lazy.compactMap { self.image($0) }.first
            }
            layer.color = saved.color
            if let clip = saved.clip, clip.count == 4 {
                layer.clip = CGRect(x: clip[0], y: clip[1], width: clip[2], height: clip[3])
                layer.width = saved.width > 0 ? saved.width : clip[2]
                layer.height = saved.height > 0 ? saved.height : clip[3]
            } else {
                layer.clip = nil
                if saved.width > 0 || saved.height > 0 {
                    layer.width = saved.width
                    layer.height = saved.height
                } else if let img = layer.image {
                    layer.width = Double(img.width)
                    layer.height = Double(img.height)
                } else {
                    layer.width = 0
                    layer.height = 0
                }
            }
            layer.left = saved.left; layer.top = saved.top
            layer.alpha = saved.alpha; layer.xscale = saved.xscale; layer.yscale = saved.yscale
            layer.rotate = saved.rotate; layer.anchorX = saved.anchorX; layer.anchorY = saved.anchorY
            layer.visible = saved.visible
            layer.messageLayer = saved.messageLayer
            layer.blendMode = saved.blendMode ?? "normal"
            layer.negative = saved.negative ?? false
            layer.grayscale = saved.grayscale ?? false
            layer.colorMultiply = saved.colorMultiply ?? 0xFFFFFF
            layer.reverseX = saved.reverseX ?? false
            layer.reverseY = saved.reverseY ?? false
            layer.clickThreshold = saved.clickThreshold
            layer.draggable = saved.draggable ?? false
            if let da = saved.dragArea, da.count == 4 {
                layer.dragArea = CGRect(x: da[0], y: da[1], width: da[2] - da[0], height: da[3] - da[1])
            } else {
                layer.dragArea = nil
            }
            layer.intermediateRender = saved.intermediateRender ?? false
            if let mask = saved.maskFile, !mask.isEmpty {
                layer.maskFile = mask
                layer.mask = image(mask)
            }
            layer.shader = saved.shader.map {
                ArtemisShader(name: $0, values: saved.shaderValues ?? [:], textures: saved.shaderTextures ?? [:])
            }
            if let savedAnime = saved.anime {
                var a = ArtemisAnime()
                a.loop = savedAnime.loop
                a.endTime = savedAnime.endTime
                a.frames = savedAnime.frames.map { f in
                    ArtemisAnime.Frame(
                        time: f.time,
                        file: f.file,
                        image: f.file.isEmpty ? nil : image(f.file),
                        properties: f.properties
                    )
                }
                if layer.image == nil, let first = a.frames.first?.image {
                    layer.image = first
                    layer.file = a.frames.first?.file
                    if layer.width == 0 && layer.height == 0 {
                        if let clip = layer.clip {
                            layer.width = Double(clip.width); layer.height = Double(clip.height)
                        } else {
                            layer.width = Double(first.width); layer.height = Double(first.height)
                        }
                    }
                }
                layer.anime = a
                animeLayers.insert(saved.id)
            }
        }
        markShadersChanged()
        restoreEvents(events)
    }
}

extension ArtemisMessages {
    func saved() -> ([ArtemisSaveState.Message], String, [String], Font) {
        (layers.values.map { .init(id: $0.id, font: $0.font, text: $0.text, visible: $0.visible, pageHidden: $0.pageHidden,
                                   runs: $0.runs, links: $0.links, layered: $0.layered) },
         current, stackSnapshot, defaultFont)
    }

    func restore(_ messages: [ArtemisSaveState.Message], current: String, stack: [String], defaultFont: Font) {
        self.defaultFont = defaultFont
        resetLayers()
        for saved in messages {
            let layer = self.layer(saved.id)
            layer.font = saved.font
            if let runs = saved.runs { layer.runs = runs } else { layer.text = saved.text }
            layer.links = saved.links ?? []
            layer.layered = saved.layered ?? false
            layer.visible = saved.visible
            layer.pageHidden = saved.pageHidden
            layer.revision += 1
        }
        restoreStack(current: current, stack: stack)
    }
}

/// A file the game names in its save folder: relative to `root`, or an absolute path inside it
/// (games build paths from `s.savepath`). Standardized; nil when `..` or an absolute path
/// would leave the folder.
func containedSavePath(_ file: String, in root: URL) -> URL? {
    let base = root.standardizedFileURL
    let candidate = (file.hasPrefix("/") ? URL(fileURLWithPath: file) : base.appendingPathComponent(file)).standardizedFileURL
    var rootPath = base.path
    while rootPath.count > 1, rootPath.hasSuffix("/") { rootPath.removeLast() }
    guard rootPath.count > 1 else { return nil }
    let path = candidate.path
    guard path == rootPath || path.hasPrefix(rootPath + "/") else { return nil }
    return candidate
}
