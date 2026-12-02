import SwiftUI

struct LibraryView: View {
    let folderURL: URL
    var isRoot = false

    @Environment(FolderStore.self) private var folderStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: FolderModel
    @State private var viewer: ViewerContext?
    @State private var editing: LibraryItem?
    @State private var showPicker = false
    @State private var libraryError: String?
    @State private var selecting = false
    @State private var selection: Set<URL> = []
    @State private var batch: BatchContext?
    @State private var metrics = ScrollMetrics()
    @State private var dragSelect: DragSelectState?
    @State private var dragSelectStarts = 0
    @State private var tapBlockedUntil = Date.distantPast
    @State private var autoScrollTask: Task<Void, Never>?
    @State private var pendingDelete: [LibraryItem]?
    @State private var isDeleting = false
    @State private var showStats = false
    @State private var showCleanup = false
    @State private var expandedGroups: Set<UUID> = []
    /// Where each cell sits in the photo area (for drag-select), without causing redraws.
    @State private var cellFrames = CellFrames()
    @State private var naming: GroupNaming?
    @State private var groupName = ""

    /// The name prompt for creating, merging or renaming a group.
    private struct GroupNaming: Identifiable {
        enum Action { case create([String]), merge([UUID], [String]), rename(UUID) }
        let id = UUID()
        let title: String
        let action: Action
    }

    private let gridSpacing: CGFloat = 4

    /// Long-press-and-drag selection in progress.
    private struct DragSelectState {
        var anchor: Int
        var adding: Bool
        var base: Set<URL>
        var gridX: CGFloat
        var viewportY: CGFloat
    }

    @AppStorage("sortOrder") private var sortOrder: SortOrder = .dateNewest
    @AppStorage("typeFilter") private var typeFilter: TypeFilter = .all
    @AppStorage("hideEditedCopies") private var hideEditedCopies = false
    @AppStorage("thumbnailSize") private var thumbnailSize: Double = 180

    init(folderURL: URL, isRoot: Bool = false) {
        self.folderURL = folderURL
        self.isRoot = isRoot
        _model = State(initialValue: FolderModel(url: folderURL))
    }

    private var folders: [LibraryItem] {
        model.items.filter(\.isFolder)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var photos: [LibraryItem] {
        sortOrder.sorted(model.items.filter { item in
            !item.isFolder
                && typeFilter.matches(item.type)
                && !(hideEditedCopies && item.isEditedCopy)
        })
    }

    var body: some View {
        let folders = folders
        let photos = photos
        let entries = entries(photos)
        let ids = entries.map(\.id)

        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !folders.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 12)], spacing: 12) {
                        ForEach(folders) { folder in
                            NavigationLink(value: folder.url) {
                                FolderCell(item: folder)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !photos.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(segments(entries)) { segment in
                            switch segment {
                            case .grid(_, let run):
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: thumbnailSize), spacing: gridSpacing)],
                                          spacing: gridSpacing) {
                                    ForEach(run) { entry in
                                        switch entry {
                                        case .photo(let photo, let groupID):
                                            photoCell(photo, inGroup: groupID, entries: entries)
                                        case .group(let group, let members, let tileURL, _):
                                            groupCell(group, members: members, tileURL: tileURL, expanded: false)
                                        }
                                    }
                                }
                            case .openGroup(let group, let members, let tileURL):
                                groupSection(group, members: members, tileURL: tileURL, entries: entries)
                            }
                        }
                    }
                    .coordinateSpace(name: "photoGrid")
                    .background {
                        LongPressDragProbe(
                            onBegan: { dragSelect(at: $0, ids: ids, proxy: proxy) },
                            onChanged: { dragSelect(at: $0, ids: ids, proxy: proxy) },
                            onEnded: { endDragSelect() }
                        )
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("viewport")) } action: { frame in
                        metrics.gridMinY = frame.minY
                        metrics.gridWidth = frame.width
                    }
                    Text(summary(photos: photos, entries: entries))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
            }
            .padding()
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("viewport")) } action: { frame in
                metrics.contentMinY = frame.minY
                metrics.contentHeight = frame.height
            }
        }
        .coordinateSpace(name: "viewport")
        .scrollIndicators(.hidden)
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets in
            metrics.topInset = insets.top
            metrics.bottomInset = insets.bottom
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { metrics.viewportHeight = $0 }
        .safeAreaInset(edge: .trailing, spacing: 0) {
            // A column of its own (not an overlay) so its drags aren't taken by the scroll view.
            let scrubItems = entries.map(scrubItem)
            FastScrubber(metrics: metrics, photos: scrubItems, sortOrder: sortOrder) { index in
                proxy.scrollTo(scrubItems[index].url, anchor: .top)
            }
        }
        }
        .sensoryFeedback(.selection, trigger: dragSelectStarts)
        .overlay { emptyState(folders: folders, photos: photos) }
        .overlay {
            if isDeleting {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Deleting…").font(.callout)
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .alert("Couldn't Complete", isPresented: Binding(get: { libraryError != nil }, set: { if !$0 { libraryError = nil } })) {
            Button("OK") {}
        } message: {
            Text(libraryError ?? "")
        }
        .safeAreaInset(edge: .bottom) {
            if selecting { selectionBar(entries: entries) }
        }
        .sheet(item: $batch, onDismiss: {
            Task { await model.load() }
        }) { context in
            BatchView(context: context) {
                selecting = false
                selection.removeAll()
            }
        }
        .onChange(of: selecting) { if !selecting { selection.removeAll() } }
        .alert(naming?.title ?? "", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: $groupName)
            Button("Cancel", role: .cancel) {}
            Button("Save") { if let naming { finishNaming(naming) } }
        } message: {
            Text("Groups keep photos together as one tile. Tap a group to open or close it.")
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { pendingDelete != nil },
                                                              set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button(deleteTitle, role: .destructive) {
                if let items = pendingDelete { delete(items) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The files are removed from this folder, and Synctrain will remove them from your other devices too. This can't be undone in SyncDarkroom.")
        }
        .refreshable { await model.load() }
        .navigationTitle(isRoot ? folderStore.displayName : folderURL.lastPathComponent)
        .toolbar { toolbarContent }
        .task {
            await model.load()
            model.startWatching()
            #if DEBUG
            // Simulator testing: launch with `-debugEditFile <name>` to open the editor directly.
            if isRoot, let name = UserDefaults.standard.string(forKey: "debugEditFile"),
               let item = model.items.first(where: { $0.name == name }), editing == nil {
                editing = item
            }
            #endif
        }
        .onDisappear { model.stopWatching() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.load() } }
        }
        .fullScreenCover(item: $viewer) { context in
            PhotoViewer(context: context)
        }
        .fullScreenCover(item: $editing) { item in
            AnyEditorView(item: item) { Task { await model.load() } }
        }
        .folderPicker(isPresented: $showPicker)
        .sheet(isPresented: $showStats) {
            FolderStatsView(folderURL: folderURL, title: navigationTitle)
        }
        .sheet(isPresented: $showCleanup, onDismiss: { Task { await model.load() } }) {
            CleanupView(folderURL: folderURL, title: navigationTitle)
        }
    }

    private var navigationTitle: String {
        isRoot ? folderStore.displayName : folderURL.lastPathComponent
    }

    @ViewBuilder
    private func emptyState(folders: [LibraryItem], photos: [LibraryItem]) -> some View {
        if !model.hasLoaded {
            ProgressView()
        } else if let error = model.errorMessage {
            ContentUnavailableView {
                Label("Can't Read Folder", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Choose Folder Again") { showPicker = true }
            }
        } else if folders.isEmpty && photos.isEmpty {
            if model.items.isEmpty {
                ContentUnavailableView("No Photos", systemImage: "photo.on.rectangle.angled",
                                       description: Text("Photos synced into this folder will appear here automatically."))
            } else {
                ContentUnavailableView("No Matching Photos", systemImage: "line.3.horizontal.decrease.circle",
                                       description: Text("Change the filter to see more."))
            }
        }
    }

    private var deleteTitle: String {
        let n = pendingDelete?.count ?? 0
        return n == 1 ? "Delete 1 Photo" : "Delete \(n) Photos"
    }

    /// The selection holds photo URLs only; a group counts as selected when all its photos are.
    private enum GroupSelection { case none, some, all }

    private func groupSelection(_ members: [LibraryItem]) -> GroupSelection {
        let n = members.filter { selection.contains($0.url) }.count
        return n == 0 ? .none : (n == members.count ? .all : .some)
    }

    /// Group tile URL → its photos' URLs (for drag-select and Select All).
    private func tileMembers(_ entries: [GridEntry]) -> [URL: [URL]] {
        var map: [URL: [URL]] = [:]
        for case .group(_, let members, let url, _) in entries { map[url] = members.map(\.url) }
        return map
    }

    /// Selected photos (each once), including those inside closed groups.
    private func chosenPhotos(_ entries: [GridEntry]) -> [LibraryItem] {
        var seen = Set<URL>()
        var result: [LibraryItem] = []
        for entry in entries {
            let items: [LibraryItem] = switch entry {
            case .photo(let item, _): [item]
            case .group(_, let members, _, _): members
            }
            for item in items where selection.contains(item.url) && seen.insert(item.url).inserted {
                result.append(item)
            }
        }
        return result
    }

    private func selectionBar(entries: [GridEntry]) -> some View {
        let chosen = chosenPhotos(entries)
        var selectedGroups: [PhotoGroup] = []
        // Loose photos, and photos picked inside a group that isn't wholly selected.
        var selectedPhotos: [(LibraryItem, UUID?)] = []
        for entry in entries {
            switch entry {
            case .photo(let item, nil) where selection.contains(item.url):
                selectedPhotos.append((item, nil))
            case .group(let g, let members, _, _):
                switch groupSelection(members) {
                case .all: selectedGroups.append(g)
                case .some: selectedPhotos += members.filter { selection.contains($0.url) }.map { ($0, g.id) }
                case .none: break
                }
            default: break
            }
        }
        let single = selectedGroups.isEmpty && selectedPhotos.count == 1 ? selectedPhotos.first?.0 : nil
        return HStack(spacing: 14) {
            Text(selectionText(photos: chosen.count, groups: selectedGroups.count))
                .font(.headline)
                .monospacedDigit()
            Spacer()
            groupControls(groups: selectedGroups, photos: selectedPhotos)
            if let single {
                Button("Edit", systemImage: "slider.horizontal.3") { editing = single }
                if single.isEditedCopy {
                    Button("Copy Settings", systemImage: "doc.on.doc") { copySettings(from: single) }
                }
            }
            Button("Paste Settings", systemImage: "doc.on.clipboard") {
                batch = BatchContext(items: chosen, initialChoice: .copied)
            }
            .labelStyle(.iconOnly)
            .disabled(chosen.isEmpty || SettingsClipboard.look == nil)
            Button("Apply Preset…", systemImage: "square.stack.3d.down.right") {
                batch = BatchContext(items: chosen, initialChoice: nil)
            }
            .buttonStyle(.borderedProminent)
            .disabled(chosen.isEmpty)
            ShareButton(urls: chosen.map(\.url), iconOnly: true)
            Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = chosen }
                .labelStyle(.iconOnly)
                .disabled(chosen.isEmpty)
                .accessibilityLabel("Delete selected photos")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func selectionText(photos: Int, groups: Int) -> String {
        if photos == 0 { return "Select photos" }
        let p = photos == 1 ? "1 photo" : "\(photos) photos"
        if groups == 0 { return "\(p) selected" }
        return "\(p) selected (\(groups == 1 ? "1 group" : "\(groups) groups"))"
    }

    /// "Group" when only loose photos are selected; otherwise a menu of what fits the selection.
    @ViewBuilder
    private func groupControls(groups: [PhotoGroup], photos: [(LibraryItem, UUID?)]) -> some View {
        let loose = photos.filter { $0.1 == nil }.map(\.0.name)
        let grouped = photos.filter { $0.1 != nil }.map(\.0.name)
        let allPhotoNames = photos.map(\.0.name)
        if groups.isEmpty && grouped.isEmpty {
            Button("Group", systemImage: "rectangle.stack.badge.plus") {
                askName("New Group", default: defaultGroupName(photos.map(\.0)), .create(loose))
            }
            .disabled(loose.isEmpty)
            .help("Put the selected photos in a named group")
        } else {
            Menu {
                if groups.count == 1, let g = groups.first {
                    let outside = allPhotoNames.filter { name in !(photos.first { $0.0.name == name }?.1 == g.id) }
                    if !outside.isEmpty {
                        Button("Add to “\(g.name)”", systemImage: "plus.rectangle.on.rectangle") {
                            run { try model.add(outside, to: g.id) }
                        }
                    }
                    Button("Rename “\(g.name)”…", systemImage: "pencil") {
                        groupName = g.name
                        naming = GroupNaming(title: "Rename Group", action: .rename(g.id))
                    }
                }
                if groups.count >= 2 {
                    Button("Merge into One Group…", systemImage: "rectangle.stack") {
                        askName("Merge Groups", default: groups[0].name, .merge(groups.map(\.id), allPhotoNames))
                    }
                }
                if groups.isEmpty && !allPhotoNames.isEmpty {
                    Button("New Group…", systemImage: "rectangle.stack.badge.plus") {
                        askName("New Group", default: defaultGroupName(photos.map(\.0)), .create(allPhotoNames))
                    }
                }
                if groups.isEmpty, photos.count == 1, let (photo, gid) = photos.first, let gid,
                   let g = model.group(gid) {
                    Button(g.cover == photo.name ? "Already the Cover of “\(g.name)”" : "Use as Cover of “\(g.name)”",
                           systemImage: "photo.badge.checkmark") {
                        run { try model.setCover(photo.name, of: gid) }
                    }
                    .disabled(g.cover == photo.name)
                }
                if !grouped.isEmpty {
                    Button("Remove from Group", systemImage: "rectangle.stack.badge.minus") {
                        run { try model.removeFromGroups(grouped) }
                    }
                }
                if !groups.isEmpty {
                    Divider()
                    Button(groups.count == 1 ? "Ungroup" : "Ungroup \(groups.count) Groups",
                           systemImage: "square.grid.2x2") {
                        run { try model.ungroup(Set(groups.map(\.id))) }
                    }
                }
            } label: {
                Label("Group", systemImage: "rectangle.stack")
            }
            .help("Group actions")
        }
    }

    private func askName(_ title: String, default name: String, _ action: GroupNaming.Action) {
        groupName = name
        naming = GroupNaming(title: title, action: action)
    }

    private func finishNaming(_ request: GroupNaming) {
        let name = groupName
        run {
            switch request.action {
            case .create(let members):
                let group = try model.createGroup(named: name, members: members)
                expandedGroups.remove(group.id)
            case .merge(let ids, let extra):
                try model.merge(ids, extra: extra, name: name)
            case .rename(let id):
                try model.rename(id, to: name)
            }
        }
    }

    /// Runs a group change, then leaves selection mode.
    private func run(_ change: () throws -> Void) {
        do {
            try withAnimation(.snappy) { try change() }
            selection.removeAll()
            selecting = false
        } catch {
            libraryError = error.localizedDescription
        }
    }

    /// "12 Nov 2026" or "12 – 14 Nov 2026" from the photos' dates.
    private func defaultGroupName(_ photos: [LibraryItem]) -> String {
        guard let first = photos.map(\.modified).min(), let last = photos.map(\.modified).max() else { return "" }
        let a = first.formatted(date: .abbreviated, time: .omitted)
        let b = last.formatted(date: .abbreviated, time: .omitted)
        return a == b ? a : "\(a) – \(b)"
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarLeading) {
            if selecting {
                let current = entries(photos)
                let map = tileMembers(current)
                let all = current.flatMap { map[$0.id] ?? [$0.id] }
                let allSelected = !all.isEmpty && Set(all).isSubset(of: selection)
                Button(allSelected ? "Deselect All" : "Select All") {
                    if allSelected { selection.removeAll() } else { selection.formUnion(all) }
                }
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button(selecting ? "Done" : "Select") { selecting.toggle() }
                .fontWeight(selecting ? .semibold : .regular)
                .disabled(photos.isEmpty && !selecting)

            Menu {
                Picker("Sort", selection: $sortOrder) {
                    ForEach(SortOrder.allCases) { Text($0.label).tag($0) }
                }
                Picker("Show", selection: $typeFilter) {
                    ForEach(TypeFilter.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Hide Edited Copies", isOn: $hideEditedCopies)
                Section("Thumbnail Size") {
                    Button("Smaller", systemImage: "minus.magnifyingglass") {
                        thumbnailSize = max(100, thumbnailSize - 40)
                    }
                    .disabled(thumbnailSize <= 100)
                    Button("Larger", systemImage: "plus.magnifyingglass") {
                        thumbnailSize = min(380, thumbnailSize + 40)
                    }
                    .disabled(thumbnailSize >= 380)
                }
            } label: {
                Label("View Options", systemImage: typeFilter == .all && !hideEditedCopies
                      ? "line.3.horizontal.decrease.circle"
                      : "line.3.horizontal.decrease.circle.fill")
            }

            Menu {
                Button("Statistics", systemImage: "chart.bar.xaxis") { showStats = true }
                Button("Find Photos to Delete…", systemImage: "sparkle.magnifyingglass") { showCleanup = true }
                if isRoot {
                    Divider()
                    Button("Choose Another Folder…", systemImage: "folder.badge.gearshape") {
                        showPicker = true
                    }
                    Button("Forget Folder", systemImage: "xmark.circle", role: .destructive) {
                        folderStore.forget()
                    }
                }
            } label: {
                Label("Folder", systemImage: "folder")
            }
        }
    }

    // MARK: Drag selection

    private func endDragSelect() {
        autoScrollTask?.cancel()
        autoScrollTask = nil
        if dragSelect != nil { tapBlockedUntil = Date().addingTimeInterval(0.4) }
        dragSelect = nil
    }

    /// Columns and row pitch of the adaptive photo grid (rows are square).
    private func gridLayout() -> (columns: Int, pitch: CGFloat) {
        let width = max(1, metrics.gridWidth)
        let columns = max(1, Int((width + gridSpacing) / (CGFloat(thumbnailSize) + gridSpacing)))
        let cell = (width - CGFloat(columns - 1) * gridSpacing) / CGFloat(columns)
        return (columns, cell + gridSpacing)
    }

    /// The cell under a point of the photo area (or the nearest one when between cells).
    private func entryIndex(at point: CGPoint, ids: [URL]) -> Int {
        var best = 0
        var bestDistance = CGFloat.infinity
        for (i, id) in ids.enumerated() {
            guard let f = cellFrames.frames[id] else { continue }
            if f.contains(point) { return i }
            let dx = max(f.minX - point.x, 0, point.x - f.maxX)
            let dy = max(f.minY - point.y, 0, point.y - f.maxY)
            // Rows matter more than columns, so a finger between rows picks its own row.
            let d = dx + dy * 3
            if d < bestDistance { bestDistance = d; best = i }
        }
        return best
    }

    private func dragSelect(at location: CGPoint, ids: [URL], proxy: ScrollViewProxy) {
        guard !ids.isEmpty else { return }
        let index = entryIndex(at: location, ids: ids)
        if dragSelect == nil {
            if !selecting { selecting = true }
            let members = tileMembers(entries(photos))[ids[index]] ?? [ids[index]]
            let adding = !members.allSatisfy(selection.contains)
            dragSelect = DragSelectState(anchor: index, adding: adding, base: selection,
                                         gridX: location.x, viewportY: location.y + metrics.gridMinY)
            dragSelectStarts += 1
        }
        dragSelect?.gridX = location.x
        dragSelect?.viewportY = location.y + metrics.gridMinY
        applyDragSelection(to: index, ids: ids)
        updateAutoScroll(ids: ids, proxy: proxy)
    }

    /// Selects (or deselects) everything between the first photo and the one under the finger.
    private func applyDragSelection(to index: Int, ids: [URL]) {
        guard let state = dragSelect else { return }
        let range = min(state.anchor, index)...max(state.anchor, index)
        let map = tileMembers(entries(photos))
        let urls = ids[range].flatMap { map[$0] ?? [$0] }
        selection = state.adding ? state.base.union(urls) : state.base.subtracting(urls)
    }

    private func autoScrollDirection() -> Int {
        guard let y = dragSelect?.viewportY else { return 0 }
        if y > metrics.viewportHeight - metrics.bottomInset - 70 { return 1 }
        if y < metrics.topInset + 70 { return -1 }
        return 0
    }

    /// Scrolls while the finger rests near the top or bottom edge, extending the selection.
    private func updateAutoScroll(ids: [URL], proxy: ScrollViewProxy) {
        guard autoScrollDirection() != 0 else {
            autoScrollTask?.cancel()
            autoScrollTask = nil
            return
        }
        guard autoScrollTask == nil else { return }
        autoScrollTask = Task { @MainActor in
            while !Task.isCancelled, dragSelect != nil {
                let direction = autoScrollDirection()
                if direction == 0 { break }
                let columns = gridLayout().columns
                let frames = ids.map { cellFrames.frames[$0] }
                if direction > 0 {
                    let visibleBottom = metrics.viewportHeight - metrics.bottomInset - metrics.gridMinY
                    let last = frames.lastIndex { ($0?.minY ?? .infinity) < visibleBottom } ?? 0
                    let target = min(ids.count - 1, last + columns)
                    withAnimation(.linear(duration: 0.12)) { proxy.scrollTo(ids[target], anchor: .bottom) }
                } else {
                    let visibleTop = metrics.topInset - metrics.gridMinY
                    let first = frames.firstIndex { ($0?.maxY ?? -.infinity) > visibleTop } ?? 0
                    let target = max(0, first - columns)
                    withAnimation(.linear(duration: 0.12)) { proxy.scrollTo(ids[target], anchor: .top) }
                }
                try? await Task.sleep(for: .milliseconds(130))
                // The content moved under a resting finger: re-pick the photo beneath it.
                if let state = dragSelect {
                    let point = CGPoint(x: state.gridX, y: state.viewportY - metrics.gridMinY)
                    applyDragSelection(to: entryIndex(at: point, ids: ids), ids: ids)
                }
            }
            autoScrollTask = nil
        }
    }

    // MARK: Actions

    private func delete(_ items: [LibraryItem]) {
        isDeleting = true
        let urls = items.map(\.url)
        Task {
            let failures = await Task.detached(priority: .userInitiated) { PhotoDeletion.delete(urls) }.value
            isDeleting = false
            selection.subtract(urls)
            if selection.isEmpty { selecting = false }
            await model.load()
            if !failures.isEmpty {
                libraryError = "Couldn't delete " + failures.map { "\($0.name) (\($0.message))" }.joined(separator: ", ")
            }
        }
    }

    private func copySettings(from copy: LibraryItem) {
        guard let sidecar = SidecarStore.load(forCopy: copy.url) else {
            libraryError = "\(copy.name) wasn't made by SyncDarkroom, so it has no settings to copy."
            return
        }
        SettingsClipboard.look = sidecar.recipe.look
    }

    private func summary(photos: [LibraryItem], entries: [GridEntry]) -> String {
        let total = photos.reduce(Int64(0)) { $0 + $1.fileSize }
        let videos = photos.filter(\.isVideo).count
        var parts = [photos.count - videos == 1 ? "1 photo" : "\(photos.count - videos) photos"]
        if videos > 0 { parts.append(videos == 1 ? "1 video" : "\(videos) videos") }
        let groups = entries.filter { if case .group = $0 { true } else { false } }.count
        if groups > 0 { parts.append(groups == 1 ? "1 group" : "\(groups) groups") }
        return parts.joined(separator: " · ") + " · " + total.formatted(.byteCount(style: .file))
    }

    // MARK: Grid entries

    /// The grid: loose photos, and one tile per group (followed by its photos when open).
    /// A group sits where its first photo would be in the current sort order.
    private func entries(_ photos: [LibraryItem]) -> [GridEntry] {
        let membership = model.groupMembership()
        guard !membership.isEmpty else { return photos.map { .photo($0, inGroup: nil) } }
        var byGroup: [UUID: [LibraryItem]] = [:]
        for p in photos { if let g = membership[p.name] { byGroup[g, default: []].append(p) } }
        var emitted = Set<UUID>()
        var result: [GridEntry] = []
        for p in photos {
            guard let gid = membership[p.name], let group = model.group(gid) else {
                result.append(.photo(p, inGroup: nil))
                continue
            }
            guard emitted.insert(gid).inserted else { continue }
            let members = byGroup[gid] ?? []
            let expanded = expandedGroups.contains(gid)
            result.append(.group(group, members: members, tileURL: GroupStore.tileURL(folder: folderURL, id: gid),
                                 expanded: expanded))
            if expanded { result += members.map { .photo($0, inGroup: gid) } }
        }
        return result
    }

    /// The grid split into runs of tiles and open groups, each open group in a section of its own.
    private enum GridSegment: Identifiable {
        case grid(id: String, [GridEntry])
        case openGroup(PhotoGroup, members: [LibraryItem], tileURL: URL)

        var id: String {
            switch self {
            case .grid(let id, _): id
            case .openGroup(let g, _, _): g.id.uuidString
            }
        }
    }

    private func segments(_ entries: [GridEntry]) -> [GridSegment] {
        var result: [GridSegment] = []
        var run: [GridEntry] = []
        func flush() {
            if !run.isEmpty { result.append(.grid(id: "run-\(run[0].id.absoluteString)", run)) }
            run = []
        }
        for entry in entries {
            switch entry {
            case .group(let g, let members, let url, true):
                flush()
                result.append(.openGroup(g, members: members, tileURL: url))
            case .photo(_, let gid?) where expandedGroups.contains(gid):
                continue   // shown inside its group's section
            default:
                run.append(entry)
            }
        }
        flush()
        return result
    }

    /// An open group: a framed panel with a header bar, so where it starts and ends is obvious.
    private func groupSection(_ group: PhotoGroup, members: [LibraryItem], tileURL: URL,
                              entries: [GridEntry]) -> some View {
        let state = groupSelection(members)
        let close = { withAnimation(.snappy) { _ = expandedGroups.remove(group.id) } }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "rectangle.stack.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name).font(.headline).lineLimit(1)
                    Text(groupSubtitle(members)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer(minLength: 8)
                if selecting {
                    GroupSelectionMark(state: state)
                }
                Button(action: close) {
                    Label("Close", systemImage: "chevron.up")
                        .font(.callout.weight(.semibold))
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .accessibilityLabel("Close group \(group.name)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .onTapGesture {
                guard dragSelect == nil, Date() > tapBlockedUntil else { return }
                if selecting {
                    let urls = members.map(\.url)
                    if state == .all { selection.subtract(urls) } else { selection.formUnion(urls) }
                } else {
                    close()
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(selecting && state == .all ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint(selecting ? "Selects or deselects all its photos" : "Closes the group")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("photoGrid")) } action: { cellFrames.frames[tileURL] = $0 }
            .id(tileURL)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: max(90, thumbnailSize - 24)), spacing: gridSpacing)],
                      spacing: gridSpacing) {
                ForEach(members) { photo in
                    photoCell(photo, inGroup: group.id, entries: entries)
                }
            }
            .padding([.horizontal, .bottom], 10)
        }
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.accentColor.opacity(selecting && state != .none ? 0.9 : 0.4),
                              lineWidth: selecting && state != .none ? 3 : 1.5)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
    }

    /// "4 photos · 12 – 14 Jul 2025".
    private func groupSubtitle(_ members: [LibraryItem]) -> String {
        let videos = members.filter(\.isVideo).count, stills = members.count - videos
        var parts: [String] = []
        if stills > 0 { parts.append(stills == 1 ? "1 photo" : "\(stills) photos") }
        if videos > 0 { parts.append(videos == 1 ? "1 video" : "\(videos) videos") }
        var text = parts.joined(separator: ", ")
        if let first = members.map(\.modified).min(), let last = members.map(\.modified).max() {
            let a = first.formatted(date: .abbreviated, time: .omitted)
            let b = last.formatted(date: .abbreviated, time: .omitted)
            text += " · " + (a == b ? a : "\(a) – \(b)")
        }
        return text
    }

    /// What the date scrubber sees for an entry.
    private func scrubItem(_ entry: GridEntry) -> LibraryItem {
        switch entry {
        case .photo(let item, _): return item
        case .group(let g, let members, let url, _):
            return LibraryItem(url: url, name: g.name, isFolder: false, type: nil,
                               modified: members.first?.modified ?? .distantPast,
                               fileSize: members.reduce(0) { $0 + $1.fileSize })
        }
    }

    private func photoCell(_ photo: LibraryItem, inGroup groupID: UUID?, entries: [GridEntry]) -> some View {
        let selected = selection.contains(photo.url)
        return Button {
            // The release of a long press must not also count as a tap.
            guard dragSelect == nil, Date() > tapBlockedUntil else { return }
            if selecting {
                if selected { selection.remove(photo.url) } else { selection.insert(photo.url) }
            } else {
                viewer = ViewerContext(items: entries.compactMap(\.photo), startURL: photo.url)
            }
        } label: {
            ThumbnailCell(item: photo, pixelSize: Int(thumbnailSize * 2))
                .overlay(alignment: .topTrailing) {
                    if let groupID, !selecting, model.group(groupID)?.cover == photo.name {
                        Text("COVER").font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Color.accentColor, in: Capsule()).foregroundStyle(.white)
                            .padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if selecting { SelectionMark(selected: selected) }
                }
                .overlay {
                    if selecting && selected {
                        Rectangle().stroke(Color.accentColor, lineWidth: 3)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selecting && selected ? .isSelected : [])
        .accessibilityHint(selecting ? "Toggles selection" : "Opens the photo. Touch and hold to select.")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("photoGrid")) } action: { cellFrames.frames[photo.url] = $0 }
        .id(photo.url)
    }

    private func groupCell(_ group: PhotoGroup, members: [LibraryItem], tileURL: URL, expanded: Bool) -> some View {
        let state = groupSelection(members)
        let toggleOpen = {
            withAnimation(.snappy) {
                if expanded { expandedGroups.remove(group.id) } else { expandedGroups.insert(group.id) }
            }
        }
        return Button {
            guard dragSelect == nil, Date() > tapBlockedUntil else { return }
            if selecting {
                let urls = members.map(\.url)
                if state == .all { selection.subtract(urls) } else { selection.formUnion(urls) }
            } else {
                toggleOpen()
            }
        } label: {
            GroupTile(group: group, members: members, expanded: expanded, pixelSize: Int(thumbnailSize * 2))
                .overlay(alignment: .topTrailing) {
                    if selecting { GroupSelectionMark(state: state) }
                }
                .overlay {
                    if selecting && state != .none {
                        Rectangle().stroke(Color.accentColor, lineWidth: 3)
                    }
                }
        }
        .buttonStyle(.plain)
        // The name strip always opens or closes the group, also while selecting.
        .overlay(alignment: .bottom) {
            Button(action: toggleOpen) {
                Color.clear.frame(maxWidth: .infinity).frame(height: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "Close group \(group.name)" : "Open group \(group.name)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Group \(group.name), \(members.count) photos, \(expanded ? "open" : "closed")")
        .accessibilityAddTraits(selecting && state == .all ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(selecting ? "Selects or deselects all its photos" : (expanded ? "Closes the group" : "Opens the group"))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("photoGrid")) } action: { cellFrames.frames[tileURL] = $0 }
        .id(tileURL)
    }

    /// Check (all photos selected), dash (some) or empty circle (none).
    private struct GroupSelectionMark: View {
        let state: GroupSelection
        var body: some View {
            Image(systemName: state == .all ? "checkmark.circle.fill" : state == .some ? "minus.circle.fill" : "circle")
                .font(.title2)
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, state == .none ? Color.black.opacity(0.3) : Color.accentColor)
                .shadow(color: .black.opacity(0.4), radius: 2)
                .padding(6)
        }
    }
}

/// Cell frames in the photo area; a plain class so recording them doesn't redraw the grid.
final class CellFrames {
    var frames: [URL: CGRect] = [:]
}

/// One cell of the photo grid.
enum GridEntry: Identifiable {
    case photo(LibraryItem, inGroup: UUID?)
    case group(PhotoGroup, members: [LibraryItem], tileURL: URL, expanded: Bool)

    var id: URL {
        switch self {
        case .photo(let item, _): item.url
        case .group(_, _, let url, _): url
        }
    }

    var photo: LibraryItem? {
        if case .photo(let item, _) = self { return item }
        return nil
    }
}

/// A group in the grid: its photos stacked like prints, with its name and count.
struct GroupTile: View {
    let group: PhotoGroup
    let members: [LibraryItem]
    let expanded: Bool
    let pixelSize: Int

    var body: some View {
        let cover = members.first { $0.name == group.cover } ?? members.first
        let others = members.filter { $0.url != cover?.url }.prefix(2)
        GeometryReader { geo in
            let side = geo.size.width
            ZStack {
                Color.accentColor.opacity(expanded ? 0.22 : 0.1)
                // Back prints, slightly turned, then the cover on top.
                ForEach(Array(others.enumerated()), id: \.element.url) { index, item in
                    ThumbnailCell(item: item, pixelSize: pixelSize / 2)
                        .frame(width: side * 0.66, height: side * 0.66)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white, lineWidth: 2))
                        .rotationEffect(.degrees(index == 0 ? -8 : 7))
                        .offset(x: index == 0 ? -side * 0.08 : side * 0.08, y: -side * 0.06)
                        .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                }
                if let cover {
                    ThumbnailCell(item: cover, pixelSize: pixelSize)
                        .frame(width: side * 0.7, height: side * 0.7)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white, lineWidth: 2.5))
                        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
                        .offset(y: -side * 0.03)
                }
                VStack {
                    Spacer()
                    HStack(spacing: 6) {
                        Image(systemName: "rectangle.stack.fill")
                        Text(group.name).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 2)
                        Text("\(members.count)").monospacedDigit()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial)
                }
            }
            .overlay {
                if expanded { Rectangle().strokeBorder(Color.accentColor, lineWidth: 3) }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipped()
        .contentShape(Rectangle())
    }
}

struct FolderCell: View {
    let item: LibraryItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder.fill")
                .font(.title2)
                .foregroundStyle(.tint)
            Text(item.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }
}

struct ThumbnailCell: View {
    let item: LibraryItem
    let pixelSize: Int

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Color.secondary.opacity(0.12)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else if failed {
                    Image(systemName: "photo.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                }
            }
            .clipped()
            .overlay(alignment: .bottomLeading) { badges }
            .overlay(alignment: .bottomTrailing) {
                if item.isVideo { VideoBadge(item: item) }
            }
            .contentShape(Rectangle())
            .accessibilityLabel(item.name)
            .task(id: "\(item.id)|\(pixelSize)|\(item.contentKey)") {
                let loaded = await ThumbnailLoader.shared.image(for: item, maxPixelSize: pixelSize)
                if Task.isCancelled { return }
                image = loaded
                failed = loaded == nil
            }
    }

    @ViewBuilder
    private var badges: some View {
        HStack(spacing: 4) {
            if item.type == .raw { Badge(text: "RAW") }
            if item.isEditedCopy { Badge(text: "EDIT") }
            if item.hasEdits { Badge(text: "", systemImage: "slider.horizontal.3") }
        }
        .padding(5)
    }
}

/// Play symbol and duration on video thumbnails.
struct VideoBadge: View {
    let item: LibraryItem
    @State private var duration: Double?

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "play.fill")
            if let duration { Text(VideoSupport.durationText(duration)).monospacedDigit() }
        }
        .font(.system(size: 11, weight: .bold))
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.7), radius: 2)
        .padding(6)
        .task(id: item.contentKey) {
            duration = await VideoDurationCache.shared.duration(item.url, key: item.url.path + item.contentKey)
        }
        .accessibilityLabel(duration.map { "Video, \(VideoSupport.durationText($0))" } ?? "Video")
    }
}

private struct Badge: View {
    let text: String
    var systemImage: String?

    var body: some View {
        HStack(spacing: 2) {
            if let systemImage { Image(systemName: systemImage) }
            if !text.isEmpty { Text(text) }
        }
        .font(.system(size: 10, weight: .bold))
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
        .foregroundStyle(.white)
    }
}

private struct SelectionMark: View {
    let selected: Bool
    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title2)
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, selected ? Color.accentColor : Color.black.opacity(0.3))
            .shadow(color: .black.opacity(0.4), radius: 2)
            .padding(6)
    }
}
