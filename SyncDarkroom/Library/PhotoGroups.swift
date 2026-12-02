import Foundation

/// A named set of photos in one folder, shown as a single tile that expands in place.
/// Groups are flat: a group never contains another group, and a photo is in at most one.
struct PhotoGroup: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    /// File names in the folder.
    var members: [String]
    var created = Date()
    /// File name of the photo shown on top of the tile.
    var cover: String?
    /// Edited copies of members that were taken out of the group (copies otherwise follow their original).
    var excluded: [String]?
}

/// `.syncdarkroom/groups.json` in each folder, so groups sync with the photos.
enum GroupStore {
    private struct File: Codable {
        var version = 1
        var groups: [PhotoGroup] = []
    }

    static func url(folder: URL) -> URL {
        SidecarStore.directory(in: folder).appendingPathComponent("groups.json")
    }

    /// Stand-in URL for a group tile (used for selection and scrolling; no file exists there).
    static func tileURL(folder: URL, id: UUID) -> URL {
        SidecarStore.directory(in: folder).appendingPathComponent("group-\(id.uuidString)")
    }

    static func load(folder: URL) -> [PhotoGroup] {
        ImageLoading.coordinatedRead(url(folder: folder)) { readURL in
            guard let data = try? Data(contentsOf: readURL) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(File.self, from: data).groups
        } ?? []
    }

    static func save(_ groups: [PhotoGroup], folder: URL) throws {
        let target = url(folder: folder)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(File(groups: groups))
        try coordinatedWrite(to: target) { try data.write(to: $0, options: .atomic) }
    }
}

extension FolderModel {
    /// Group of each photo: explicit members, plus edited copies of a member (they follow
    /// their original unless they were put in a group themselves).
    func groupMembership() -> [String: UUID] {
        var map: [String: UUID] = [:]
        for group in groups {
            for name in group.members { map[name] = group.id }
        }
        for (copy, source) in copySources where map[copy] == nil {
            if let id = map[source], group(id)?.excluded?.contains(copy) != true { map[copy] = id }
        }
        return map
    }

    func group(_ id: UUID) -> PhotoGroup? { groups.first { $0.id == id } }

    /// Makes a new group; the photos leave any group they were in.
    @discardableResult
    func createGroup(named name: String, members: [String]) throws -> PhotoGroup {
        var all = groups
        let set = Set(members)
        for i in all.indices { all[i].members.removeAll { set.contains($0) } }
        clearExclusions(set, in: &all)
        let group = PhotoGroup(name: cleaned(name), members: members)
        all.append(group)
        try commit(all)
        return group
    }

    func add(_ members: [String], to id: UUID) throws {
        var all = groups
        let set = Set(members)
        for i in all.indices where all[i].id != id { all[i].members.removeAll { set.contains($0) } }
        clearExclusions(set, in: &all)
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        all[i].members += members.filter { !all[i].members.contains($0) }
        try commit(all)
    }

    /// Takes photos out of their groups (they go back to the folder's grid).
    func removeFromGroups(_ members: [String]) throws {
        let inherited = groupMembership()
        var all = groups
        let set = Set(members)
        for i in all.indices { all[i].members.removeAll { set.contains($0) } }
        // Edited copies that were in a group only through their original stay out of it.
        for name in members where copySources[name] != nil {
            guard let id = inherited[name], let i = all.firstIndex(where: { $0.id == id }),
                  !(groups.first { $0.id == id }?.members.contains(name) ?? false) else { continue }
            if !(all[i].excluded ?? []).contains(name) { all[i].excluded = (all[i].excluded ?? []) + [name] }
        }
        try commit(all)
    }

    /// One group with everything in `ids` (and `extra` photos); never nests.
    func merge(_ ids: [UUID], extra: [String], name: String) throws {
        let chosen = groups.filter { ids.contains($0.id) }
        guard let first = chosen.first else { return }
        let members = chosen.flatMap(\.members) + extra
        var all = groups.filter { !ids.contains($0.id) || $0.id == first.id }
        let set = Set(members)
        for i in all.indices where all[i].id != first.id { all[i].members.removeAll { set.contains($0) } }
        clearExclusions(set, in: &all)
        // Copies taken out of any merged group stay out of the merged one.
        let mergedExcluded = chosen.flatMap { $0.excluded ?? [] }.filter { !set.contains($0) }
        if let i = all.firstIndex(where: { $0.id == first.id }) {
            var unique: [String] = []
            for m in members where !unique.contains(m) { unique.append(m) }
            all[i].members = unique
            all[i].name = cleaned(name)
            all[i].excluded = mergedExcluded.isEmpty ? nil : Array(Set(mergedExcluded))
        }
        try commit(all)
    }

    func rename(_ id: UUID, to name: String) throws {
        var all = groups
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        all[i].name = cleaned(name)
        try commit(all)
    }

    func ungroup(_ ids: Set<UUID>) throws {
        try commit(groups.filter { !ids.contains($0.id) })
    }

    func setCover(_ name: String, of id: UUID) throws {
        var all = groups
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        all[i].cover = name
        try commit(all)
    }

    /// Names put into a group explicitly are no longer "taken out" anywhere.
    private func clearExclusions(_ names: Set<String>, in all: inout [PhotoGroup]) {
        for i in all.indices {
            all[i].excluded?.removeAll { names.contains($0) }
            if all[i].excluded?.isEmpty == true { all[i].excluded = nil }
        }
    }

    private func cleaned(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled Group" : trimmed
    }

    private func commit(_ all: [PhotoGroup]) throws {
        let kept = all.filter { !$0.members.isEmpty }
        try GroupStore.save(kept, folder: url)
        groups = kept
    }
}
