import XCTest
import Foundation

final class SavedComputerTests: XCTestCase {
    func testLegacyRecordWithoutRoutesStillDecodes() throws {
        let json = #"{"id":"https://mac.remote.example","name":"Mac","url":"https://mac.remote.example/?token=relay"}"#
        let computer = try JSONDecoder().decode(SavedComputer.self, from: Data(json.utf8))
        XCTAssertEqual(computer.connectionURL, "https://mac.remote.example/?token=relay")
        XCTAssertEqual(computer.origin, "https://mac.remote.example")
        XCTAssertFalse(computer.usingFallback)
    }

    func testFallbackRouteChangesTheDialedOrigin() {
        let computer = SavedComputer(id: "http://192.168.1.20:19389", name: "Mac",
                                     url: "http://192.168.1.20:19389/?token=lan",
                                     fallbackURL: "https://mac.remote.example/?token=relay",
                                     activeURL: "https://mac.remote.example/?token=relay")
        XCTAssertTrue(computer.usingFallback)
        XCTAssertEqual(computer.connectionURL, "https://mac.remote.example/?token=relay")
        XCTAssertEqual(computer.origin, "https://mac.remote.example")
    }

    func testPreferredOriginKeepsItsPort() {
        let computer = SavedComputer(id: "http://192.168.1.20:19389", name: "Mac",
                                     url: "http://192.168.1.20:19389/?token=lan")
        XCTAssertEqual(computer.origin, "http://192.168.1.20:19389")
        XCTAssertFalse(computer.usingFallback)
    }

    func testLegacyStateConnectsOnlyActiveComputerAndHidesSingleShortcutBar() throws {
        let json = """
        {"items":[
          {"id":"https://one.example","name":"Mac One","url":"https://one.example/?token=1"},
          {"id":"https://two.example","name":"Mac Two","url":"https://two.example/?token=2"}
        ],"activeID":"https://one.example"}
        """
        let state = try JSONDecoder().decode(SavedComputersState.self, from: Data(json.utf8))
        XCTAssertEqual(state.connectedComputers.map(\.id), ["https://one.example"])
        XCTAssertFalse(state.showsHomeShortcutBar)
    }

    func testConnectedComputersDriveShortcutBarAndToggles() {
        let one = SavedComputer(id: "https://one.example", name: "Mac One", url: "https://one.example/?token=1")
        let two = SavedComputer(id: "https://two.example", name: "Mac Two", url: "https://two.example/?token=2")
        var state = SavedComputersState(items: [], activeID: nil, connectedIDs: [])
        state.connect(one)
        XCTAssertFalse(state.showsHomeShortcutBar)
        XCTAssertEqual(state.connectedComputers.map(\.id), [one.id])

        state.connect(two)
        XCTAssertTrue(state.showsHomeShortcutBar)
        XCTAssertEqual(state.connectedComputers.map(\.id), [one.id, two.id])
        XCTAssertEqual(state.activeID, two.id)

        state.setConnected(two.id, enabled: false)
        XCTAssertFalse(state.showsHomeShortcutBar)
        XCTAssertEqual(state.connectedComputers.map(\.id), [one.id])
        XCTAssertEqual(state.activeID, one.id)

        state.setConnected(two.id, enabled: true)
        XCTAssertTrue(state.showsHomeShortcutBar)
        XCTAssertEqual(state.activeID, two.id)

        state.leaveAll()
        XCTAssertTrue(state.connectedComputers.isEmpty)
        XCTAssertNil(state.activeID)
    }
}
