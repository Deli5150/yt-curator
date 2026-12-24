import Foundation

/// Everything Google Sync carries between Macs. Staged (unsynced) playlist edits deliberately
/// stay local: two Macs editing the same playlist would fight over them.
struct SyncSnapshot: Codable, Equatable, Sendable {
    var channels: [SavedChannel] = []
    var loadouts: [Loadout] = []
    var activeLoadoutId: String?
    var selectedPlaylistId: String?
    /// playlistId → completed videoIds (sorted).
    var completed: [String: [String]] = [:]
    /// playlistId → last-seen member videoIds (sorted), the baseline for completed detection.
    var known: [String: [String]] = [:]
}

/// The file stored in Drive's appDataFolder.
struct SyncDocument: Codable, Sendable {
    static let currentSchema = 1
    var schema: Int
    var updatedAt: Date
    var updatedBy: String
    var data: SyncSnapshot

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

/// Three-way merge of a local snapshot and the remote one against the last snapshot both agreed
/// on (`base`). A side that didn't touch something since the base takes the other side's
/// version, so deletions and edits propagate without per-field clocks. True conflicts (both
/// sides changed the same thing) go to the local side. Without a base (this Mac has never
/// synced) nothing is dropped: collections union, and conflicts go to the remote side, which
/// holds the established state.
enum SyncMerge {
    static func merge(base: SyncSnapshot?, local: SyncSnapshot, remote: SyncSnapshot) -> SyncSnapshot {
        var out = SyncSnapshot()
        out.channels = keyed(base: base?.channels, local: local.channels, remote: remote.channels, key: \.channelId)
        out.loadouts = keyed(base: base?.loadouts, local: local.loadouts, remote: remote.loadouts, key: \.id) { b, l, r, hasBase in
            // Both sides edited the same loadout: merge its membership, pick one name.
            var merged = hasBase ? l : r
            merged.channelIds = orderedSet(base: b?.channelIds, local: l.channelIds, remote: r.channelIds, hasBase: hasBase)
            return merged
        }
        out.activeLoadoutId = value(base: base?.activeLoadoutId, local: local.activeLoadoutId,
                                    remote: remote.activeLoadoutId, hasBase: base != nil)
        out.selectedPlaylistId = value(base: base?.selectedPlaylistId, local: local.selectedPlaylistId,
                                       remote: remote.selectedPlaylistId, hasBase: base != nil)
            ?? local.selectedPlaylistId ?? remote.selectedPlaylistId

        for playlistId in Set(local.completed.keys).union(remote.completed.keys) {
            let ids = set(base: base.map { Set($0.completed[playlistId] ?? []) },
                          local: Set(local.completed[playlistId] ?? []),
                          remote: Set(remote.completed[playlistId] ?? []))
            if !ids.isEmpty { out.completed[playlistId] = ids.sorted() }
        }
        for playlistId in Set(local.known.keys).union(remote.known.keys) {
            if let ids = value(base: base?.known[playlistId], local: local.known[playlistId],
                               remote: remote.known[playlistId], hasBase: base != nil) {
                out.known[playlistId] = ids
            }
        }
        return normalized(out)
    }

    /// Drop references the merge left dangling (a loadout member deleted on the other Mac).
    static func normalized(_ s: SyncSnapshot) -> SyncSnapshot {
        var s = s
        let channelIds = Set(s.channels.map(\.channelId))
        for i in s.loadouts.indices { s.loadouts[i].channelIds.removeAll { !channelIds.contains($0) } }
        if let active = s.activeLoadoutId, !s.loadouts.contains(where: { $0.id == active }) { s.activeLoadoutId = nil }
        return s
    }

    /// One value, nil meaning absent.
    static func value<T: Equatable>(base: T?, local: T?, remote: T?, hasBase: Bool) -> T? {
        if local == remote { return local }
        guard hasBase else { return remote ?? local }
        if local == base { return remote }
        return local
    }

    /// Element-wise: an element's presence follows whichever side changed it.
    static func set<T: Hashable>(base: Set<T>?, local: Set<T>, remote: Set<T>) -> Set<T> {
        guard let base else { return local.union(remote) }
        return local.union(remote).filter { x in
            local.contains(x) != base.contains(x) ? local.contains(x) : remote.contains(x)
        }
    }

    /// Like `set`, keeping an order: the local one if this side reordered, else the remote one.
    static func orderedSet(base: [String]?, local: [String], remote: [String], hasBase: Bool) -> [String] {
        let members = set(base: hasBase ? Set(base ?? []) : nil, local: Set(local), remote: Set(remote))
        let primary = hasBase && reordered(local, from: base ?? []) ? local : remote
        let secondary = primary == local ? remote : local
        var seen = Set<String>()
        return (primary + secondary).filter { members.contains($0) && seen.insert($0).inserted }
    }

    /// Items keyed by id, each merged with `value`; `combine` resolves an item both sides changed.
    static func keyed<T: Equatable>(
        base: [T]?, local: [T], remote: [T], key: (T) -> String,
        combine: ((_ base: T?, _ local: T, _ remote: T, _ hasBase: Bool) -> T)? = nil
    ) -> [T] {
        let hasBase = base != nil
        let b = Dictionary((base ?? []).map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
        let l = Dictionary(local.map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
        let r = Dictionary(remote.map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })

        var merged: [String: T] = [:]
        for k in Set(l.keys).union(r.keys) {
            if let combine, let lv = l[k], let rv = r[k], lv != rv, !hasBase || (lv != b[k] && rv != b[k]) {
                merged[k] = combine(b[k], lv, rv, hasBase)
            } else if let v = value(base: b[k], local: l[k], remote: r[k], hasBase: hasBase) {
                merged[k] = v
            }
        }

        let localKeys = local.map(key), remoteKeys = remote.map(key)
        let primary = hasBase && reordered(localKeys, from: (base ?? []).map(key)) ? localKeys : remoteKeys
        let secondary = primary == localKeys ? remoteKeys : localKeys
        var seen = Set<String>()
        return (primary + secondary).compactMap { k in seen.insert(k).inserted ? merged[k] : nil }
    }

    /// Whether `list` changed the relative order of the elements it shares with `base`.
    /// Adding or removing elements alone isn't a reorder.
    static func reordered(_ list: [String], from base: [String]) -> Bool {
        let inBase = Set(base), inList = Set(list)
        return list.filter(inBase.contains) != base.filter(inList.contains)
    }
}
