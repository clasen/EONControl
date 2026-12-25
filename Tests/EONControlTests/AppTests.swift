import EONKit
import Foundation
import SwiftUI
import Testing
@testable import EONControl

@MainActor
@Suite("EQ graph")
struct EQGraphTests {
    private let graph = EQGraph(sound: .factory, selected: .constant(.bass)) { _, _ in }
    private let size = CGSize(width: 740, height: 280)

    @Test func aHandleMovesByTheDraggedDistance() {
        let start = EQBand(gain: -3, frequency: 200, q: 1)
        // A decade is a third of the width and 6 dB a quarter of the height.
        let moved = graph.moved(.ueq1, from: start, by: CGSize(width: 740.0 / 3, height: 70), in: size)
        #expect(moved == EQBand(gain: -9, frequency: 2000, q: 1))
    }

    @Test func shelvesKeepTheirFrequency() {
        let moved = graph.moved(.bass, from: EQBand(gain: 0, frequency: 120, q: 0.7), by: CGSize(width: 200, height: 35), in: size)
        #expect(moved == EQBand(gain: -3, frequency: 120, q: 0.7))
    }

    @Test(arguments: [(0.0, "0.0"), (0.03, "0.0"), (-0.03, "0.0"), (1.5, "+1.5"), (-6.0, "−6.0")])
    func gainsThatRoundToZeroHaveNoSign(gain: Double, text: String) {
        #expect(gain.dbText == text)
    }
}

@MainActor
@Suite("Presets file")
struct PresetsFileTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private var file: URL { folder.appending(path: "presets.json") }

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    @Test func aDamagedFileIsSetAside() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let contents = Data("[{\"broken\"".utf8)
        try contents.write(to: file)
        let loaded = AppModel.loadPresets(from: file)
        #expect(loaded.presets.isEmpty)
        #expect(try Data(contentsOf: #require(loaded.damagedFile)) == contents)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aGoodFileStaysInPlace() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let preset = Preset(name: "EV", sound: .withSubwoofer(crossover: 150))
        try JSONEncoder().encode([preset]).write(to: file)
        let loaded = AppModel.loadPresets(from: file)
        #expect(loaded.presets == [preset])
        #expect(loaded.damagedFile == nil)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
