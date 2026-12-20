// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation
import Testing
@testable import ArtemisKit

@MainActor
struct PlutoTests {
    /// `pluto.persist` / `unpersist` round-trip what the newer generation saves: nested and
    /// shared tables, cycles, strings with any bytes, numbers, booleans.
    @Test func roundTrips() throws {
        let game = FileManager.default.temporaryDirectory.appendingPathComponent("pluto-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: game.appendingPathComponent("system"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: game) }
        let script = """
        [lua]
        local shared = { 1, 2 }
        local t = { a = "x;y:z\\0e", n = 1.5, big = 123456789012, neg = -3, yes = true, no = false,
                    list = { "p", "q" }, s1 = shared, s2 = shared, [7] = "seven" }
        t.me = t
        local u = pluto.unpersist({}, pluto.persist({}, t))
        local ok = u.a == t.a and u.n == 1.5 and u.big == 123456789012 and u.neg == -3 and u.yes == true
            and u.no == false and u.list[2] == "q" and u.s1 == u.s2 and u.s1[2] == 2 and u[7] == "seven" and u.me == u
            and pluto.unpersist({}, "") == nil and pluto.unpersist({}, "t") == nil
        e:tag{"var", name="t.ok", data=(ok and "1" or "0")}
        [/lua]
        """
        try Data(script.utf8).write(to: game.appendingPathComponent("system/first.iet"))
        let interpreter = ArtemisInterpreter(fileSystem: try ArtemisFileSystem(gameRoot: game), stageWidth: 1280, stageHeight: 720)
        try interpreter.boot("system/first.iet")
        _ = interpreter.run(maxSteps: 1000)
        #expect(interpreter.variables["t.ok"] == "1")
    }

    @Test func binaryPlutoAndVarRoundTrip() throws {
        let game = FileManager.default.temporaryDirectory.appendingPathComponent("pluto-bin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: game.appendingPathComponent("system"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: game) }
        let script = """
        [lua]
        local t = { slot = 1, flag = true, zero = "a\0b", label = "ok" }
        t.selfRef = t
        local blob = pluto.persist({}, t)
        assert(string.byte(blob, 1) == 1 and string.byte(blob, 2) == 0)
        e:tag{"var", name="g.testbin", data=blob}
        local loaded = e:var("g.testbin")
        local u = pluto.unpersist({}, loaded)
        local ok = u.slot == 1 and u.flag == true and u.zero == "a\0b" and u.label == "ok" and u.selfRef == u
        e:tag{"var", name="t.binok", data=(ok and "1" or "0")}
        [/lua]
        """
        try Data(script.utf8).write(to: game.appendingPathComponent("system/first.iet"))
        let interpreter = ArtemisInterpreter(fileSystem: try ArtemisFileSystem(gameRoot: game), stageWidth: 1280, stageHeight: 720)
        try interpreter.boot("system/first.iet")
        _ = interpreter.run(maxSteps: 1000)
        #expect(interpreter.variables["t.binok"] == "1")
        #expect(interpreter.binaryVariables["g.testbin"] != nil)
    }

    @Test func bowxAndStageLayerRoundTrip() throws {
        let bowx = ArtemisBOW.BOWXData(variables: [("s.bgmvol", Data("1000".utf8)), ("s.llp64", Data("1".utf8))])
        let encoded = try ArtemisBOW.encodeBOWX(bowx)
        #expect(try ArtemisBOW.decodeBOWX(encoded) == bowx)

        let layers = [
            ArtemisBOW.StageLayerRecord(id: "1.80.mw", tags: [
                ArtemisBOW.StageLayerTag(name: "lyprop", attributes: [("id", "1.80.mw"), ("visible", "1")])
            ])
        ]
        #expect(try ArtemisBOW.decodeStageLayers(ArtemisBOW.encodeStageLayers(layers)) == layers)

        let bowg = ArtemisBOW.BOWGData(
            readScripts: [ArtemisBOW.BOWGReadScript(path: "system/first.iet", values: [1, 0])],
            variables: [("g.script", Data([1, 0, 0, 0, 0, 0, 0, 0])), ("g.win32x64", Data("win64_1".utf8))]
        )
        #expect(try ArtemisBOW.decodeBOWG(ArtemisBOW.encodeBOWG(bowg)) == bowg)

        var font = ArtemisMessages.Font()
        font.face = "font/ebgaramond-medium.ttf"
        font.size = 50
        font.outlineWidth = 2
        font.rubyOutlineWidth = 2
        let state = ArtemisSaveState(
            frames: [ArtemisSaveState.Frame(file: "system/script.asb", pc: 40, locals: [:], isMacro: false, interrupt: false, rightClick: false)],
            variables: ["st.varistack.max": "1"],
            binaryVariables: ["scr": Data([1, 0, 0, 0, 1, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])],
            layers: [ArtemisSaveState.Layer(id: "1.80.mw.0.1", file: ":ui/mw/mw.png", color: nil, width: 1920, height: 251, left: 0, top: 829, alpha: 178, xscale: 100, yscale: 100, rotate: 0, anchorX: nil, anchorY: nil, visible: true, messageLayer: nil, video: nil, videoLoops: nil, shader: nil, shaderValues: nil)],
            events: [:],
            messages: [ArtemisSaveState.Message(id: "1.80.mw.adv_adv", font: font, text: "Hello", visible: true, pageHidden: false, runs: nil, links: nil, layered: true)],
            currentMessage: "1.80.mw.adv_adv",
            messageStack: ["1.80.mw.adv_adv"],
            defaultFont: font,
            wait: "none",
            pendingText: nil,
            keyHandlers: ["1": ["key": "1", "handler": "calllua"]],
            rightClickFile: "rclick.iet",
            rightClickAllowed: true,
            hideWindows: ["80"],
            music: ["file": ":bgm/bgm036.ogg", "loop": "1"]
        )
        let bowsBytes = try ArtemisBOW.encodeBOWS(from: state, template: nil)
        let decodedBOWS = try ArtemisBOW.decodeBOWS(bowsBytes)
        let restoredState = try ArtemisBOW.toSaveState(decodedBOWS)
        #expect(restoredState.currentMessage == "1.80.mw.adv_adv")
        #expect(restoredState.variables["st.varistack.max"] == "1")
        #expect(restoredState.binaryVariables?["scr"] == state.binaryVariables?["scr"])
        #expect(restoredState.music?["file"] == ":bgm/bgm036.ogg")
    }
}
