import AppKit
import Foundation
import Metal
import Testing
@testable import TerminalKit

@MainActor
struct TerminalEngineTests {
    @Test func writesAndReadsBackText() throws {
        let t = try TerminalEngine(columns: 20, rows: 3)
        t.write(Data("hi \u{1b}[1;31mred\u{1b}[0m".utf8))
        let f = try #require(t.frame(force: true))
        #expect(f.columns == 20 && f.rows == 3)
        let line = f.cells[0].map { $0.text.isEmpty ? " " : $0.text }.joined()
        #expect(line.hasPrefix("hi red"))
        #expect(f.cells[0][3].flags & 1 == 1) // bold
    }

    @Test func answersTheProgram() throws {
        let t = try TerminalEngine(columns: 20, rows: 3)
        var replies = Data()
        t.onReply = { replies.append($0) }
        t.write(Data("ab\u{1b}[6n".utf8))   // where is the cursor?
        #expect(String(decoding: replies, as: UTF8.self) == "\u{1b}[1;3R")
    }

    @Test func encodesPastesAndKeys() throws {
        let t = try TerminalEngine(columns: 20, rows: 3)
        #expect(String(decoding: t.encode(paste: "a\nb"), as: UTF8.self) == "a\rb")
        t.write(Data("\u{1b}[?2004h".utf8))
        #expect(String(decoding: t.encode(paste: "ls"), as: UTF8.self) == "\u{1b}[200~ls\u{1b}[201~")
        #expect(t.encode(key: .arrowUp) == Data("\u{1b}[A".utf8))
        t.write(Data("\u{1b}[?1h".utf8))    // application cursor keys
        #expect(t.encode(key: .arrowUp) == Data("\u{1b}OA".utf8))
        #expect(t.encode(focused: true) == nil)
    }

    private func key(_ characters: String, plain: String? = nil, code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: plain ?? characters,
                                      isARepeat: false, keyCode: code))
    }

    @Test func encodesTypedKeys() throws {
        let t = try TerminalEngine(columns: 20, rows: 3)
        #expect(t.encode(try key("a", code: 0x00)) == Data("a".utf8))
        #expect(t.encode(try key("\r", code: 0x24)) == Data([0x0D]))
        #expect(t.encode(try key("\u{7f}", code: 0x33)) == Data([0x7F]))
        #expect(t.encode(try key("\t", code: 0x30)) == Data([0x09]))
        #expect(t.encode(try key("\u{1b}", code: 0x35)) == Data([0x1B]))
        // ⌃C interrupts, ⌃D ends input.
        #expect(t.encode(try key("\u{03}", plain: "c", code: 0x08, flags: .control)) == Data([0x03]))
        #expect(t.encode(try key("\u{04}", plain: "d", code: 0x02, flags: .control)) == Data([0x04]))
        #expect(t.encode(try key("\u{F702}", code: 0x7B, flags: [.numericPad, .function])) == Data("\u{1b}[D".utf8))
    }
}

@MainActor
struct TerminalRendererTests {
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "needs a Metal device"))
    func buildsItsPipeline() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        // The shader compiles and the pipeline is made. That is all: no frame is drawn.
        // The numbers below are where Metal's layout rules put the fields of the shader's
        // Instance struct, written out by hand: they pin Swift's side, and compare nothing.
        #expect(TerminalRenderer(device: device, font: .monospacedSystemFont(ofSize: 13, weight: .regular), scale: 2) != nil)
        #expect(MemoryLayout<Instance>.stride == 64)
        #expect(MemoryLayout<Instance>.offset(of: \.color) == 32 && MemoryLayout<Instance>.offset(of: \.kind) == 48)
    }
}
