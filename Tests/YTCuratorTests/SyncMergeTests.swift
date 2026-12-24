import XCTest
@testable import YTCurator

final class SyncMergeTests: XCTestCase {
    private func ch(_ id: String, _ title: String? = nil) -> SavedChannel {
        SavedChannel(handle: "@\(id)", channelId: id, title: title ?? id, avatarUrl: nil)
    }

    private func snap(_ channels: [String], loadouts: [Loadout] = [], active: String? = nil,
                      playlist: String? = nil, completed: [String: [String]] = [:]) -> SyncSnapshot {
        SyncSnapshot(channels: channels.map { ch($0) }, loadouts: loadouts, activeLoadoutId: active,
                     selectedPlaylistId: playlist, completed: completed)
    }

    func testFirstSyncUnionsEverythingAndPrefersRemoteOnConflict() {
        var local = snap(["a", "b"], completed: ["PL": ["v1"]])
        local.channels[0].title = "A local"
        local.selectedPlaylistId = "PL-local"
        var remote = snap(["a", "c"], completed: ["PL": ["v2"], "WL": ["w"]])
        remote.channels[0].title = "A remote"
        remote.selectedPlaylistId = "PL-remote"

        let m = SyncMerge.merge(base: nil, local: local, remote: remote)
        XCTAssertEqual(m.channels.map(\.channelId), ["a", "c", "b"])
        XCTAssertEqual(m.channels[0].title, "A remote")
        XCTAssertEqual(m.completed, ["PL": ["v1", "v2"], "WL": ["w"]])
        XCTAssertEqual(m.selectedPlaylistId, "PL-remote")
    }

    func testDeletionsAndEditsPropagateFromEitherSide() {
        let base = snap(["a", "b", "c"], completed: ["PL": ["v1", "v2"]])
        // Local deleted b and un-completed v1; remote renamed c and completed v3.
        let local = snap(["a", "c"], completed: ["PL": ["v2"]])
        var remote = snap(["a", "b", "c"], completed: ["PL": ["v1", "v2", "v3"]])
        remote.channels[2].title = "C renamed"

        let m = SyncMerge.merge(base: base, local: local, remote: remote)
        XCTAssertEqual(m.channels.map(\.channelId), ["a", "c"])
        XCTAssertEqual(m.channels[1].title, "C renamed")
        XCTAssertEqual(m.completed, ["PL": ["v2", "v3"]])
    }

    func testLocalWinsTrueConflictsWhenABaseExists() {
        let base = snap(["a"], playlist: "P0")
        let m = SyncMerge.merge(base: base, local: snap(["a"], playlist: "P1"), remote: snap(["a"], playlist: "P2"))
        XCTAssertEqual(m.selectedPlaylistId, "P1")
        // Only the remote changed it: take the remote.
        let m2 = SyncMerge.merge(base: base, local: snap(["a"], playlist: "P0"), remote: snap(["a"], playlist: "P2"))
        XCTAssertEqual(m2.selectedPlaylistId, "P2")
    }

    func testOrderFollowsTheSideThatReordered() {
        let base = snap(["a", "b", "c"])
        // Remote reordered; local only appended d → remote order plus d at the end.
        let m = SyncMerge.merge(base: base, local: snap(["a", "b", "c", "d"]), remote: snap(["c", "a", "b"]))
        XCTAssertEqual(m.channels.map(\.channelId), ["c", "a", "b", "d"])
        // Local reordered → local order wins.
        let m2 = SyncMerge.merge(base: base, local: snap(["b", "a", "c"]), remote: snap(["a", "b", "c", "e"]))
        XCTAssertEqual(m2.channels.map(\.channelId), ["b", "a", "c", "e"])
    }

    func testLoadoutEditedOnBothSidesMergesMembership() {
        let l0 = Loadout(id: "L", name: "Tech", channelIds: ["a", "b"])
        let base = snap(["a", "b", "c", "d"], loadouts: [l0], active: "L")
        let local = snap(["a", "b", "c", "d"], loadouts: [Loadout(id: "L", name: "Tech!", channelIds: ["a", "b", "c"])], active: "L")
        let remote = snap(["a", "b", "c", "d"], loadouts: [Loadout(id: "L", name: "Tech", channelIds: ["b", "d"])], active: "L")
        let m = SyncMerge.merge(base: base, local: local, remote: remote)
        XCTAssertEqual(m.loadouts.count, 1)
        XCTAssertEqual(m.loadouts[0].name, "Tech!")
        XCTAssertEqual(Set(m.loadouts[0].channelIds), ["b", "c", "d"])
    }

    func testDanglingReferencesAreDropped() {
        let l0 = Loadout(id: "L", name: "Tech", channelIds: ["a", "b"])
        let base = snap(["a", "b"], loadouts: [l0], active: "L")
        // Remote deleted channel b and the loadout; local still has both untouched.
        let m = SyncMerge.merge(base: base, local: base, remote: snap(["a"]))
        XCTAssertEqual(m.channels.map(\.channelId), ["a"])
        XCTAssertTrue(m.loadouts.isEmpty)
        XCTAssertNil(m.activeLoadoutId)

        let m2 = SyncMerge.merge(base: base, local: base, remote: snap(["a"], loadouts: [l0], active: "L"))
        XCTAssertEqual(m2.loadouts[0].channelIds, ["a"])
    }

    func testDocumentRoundTripsAndIDTokenEmail() throws {
        let doc = SyncDocument(schema: 1, updatedAt: Date(timeIntervalSince1970: 1_800_000_000), updatedBy: "Mac",
                               data: snap(["a"], completed: ["PL": ["v"]]))
        let decoded = try SyncDocument.decoder.decode(SyncDocument.self, from: SyncDocument.encoder.encode(doc))
        XCTAssertEqual(decoded.data, doc.data)
        XCTAssertEqual(decoded.updatedAt, doc.updatedAt)

        let payload = GoogleAuth.base64URL(Data(#"{"email":"someone@example.com"}"#.utf8))
        XCTAssertEqual(GoogleAuth.emailFromIDToken("x.\(payload).sig"), "someone@example.com")
    }
}
