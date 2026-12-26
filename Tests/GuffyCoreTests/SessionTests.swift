import XCTest
@testable import GuffyCore

final class SessionTests: XCTestCase {
    private final class Sent: @unchecked Sendable { var lines: [String] = [] }

    /// News that was already on its way when the model was unloaded says nothing about the next one.
    func testNewsFromAnOldEngineIsDropped() {
        let sent = Sent()
        let session = Session(path: "/nowhere.gguf") { sent.lines.append($0) }
        let old = session.generation
        session.close()
        session.engineChanged(.ready, generation: old)
        session.engineChanged(.failed("old"), generation: old)
        XCTAssertEqual(sent.lines, [])
        session.engineChanged(.ready, generation: session.generation)
        XCTAssertEqual(sent.lines.count, 1)
    }

    func testAModelTooNewGetsTheFirstOtherEngine() {
        let packed = EngineLocation(server: "/a/llama-server", name: "packed llama.cpp b1")
        let current = EngineLocation(server: "/opt/homebrew/bin/llama-server", name: "llama.cpp from Homebrew")
        let stale = EngineLocation(server: "/usr/local/bin/llama-server", name: "llama.cpp from Homebrew")
        XCTAssertEqual(EngineLocation.pick([packed, current, stale], needsNewer: true), current)
        XCTAssertEqual(EngineLocation.pick([packed, current, stale], needsNewer: false), packed)
        XCTAssertEqual(EngineLocation.pick([packed], needsNewer: true), packed)
    }
}
