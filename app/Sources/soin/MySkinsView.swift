import SwiftUI

/// Downloaded skins grouped by champion; pick one per champion to apply.
struct MySkinsView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""

    struct SkinStack: Identifiable {
        var base: DownloadedSkin?
        let baseName: String
        var chromas: [(skin: DownloadedSkin, colors: [String])]
        var id: String { baseName }
        var allNames: [String] { (base.map { [$0.skinName] } ?? []) + chromas.map(\.skin.skinName) }
    }

    private var grouped: [(champion: String, groups: [SkinStack])] {
        let catalog = model.catalog
        var byChampion: [String: [SkinStack]] = [:]
        for skin in model.library.downloads {
            var groups = byChampion[skin.championName] ?? []
            if let info = catalog.chromaInfo(forSkinNamed: skin.skinName) {
                if let i = groups.firstIndex(where: { $0.baseName == info.parentName }) {
                    groups[i].chromas.append((skin, info.colors))
                } else {
                    groups.append(SkinStack(base: nil, baseName: info.parentName, chromas: [(skin, info.colors)]))
                }
            } else if let i = groups.firstIndex(where: { $0.baseName == skin.skinName }) {
                groups[i].base = skin
            } else {
                groups.append(SkinStack(base: skin, baseName: skin.skinName, chromas: []))
            }
            byChampion[skin.championName] = groups
        }
        let query = search.trimmingCharacters(in: .whitespaces)
        return byChampion
            .filter { query.isEmpty || $0.key.localizedCaseInsensitiveContains(query) }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value) }
    }

    var body: some View {
        let rows = grouped
        let total = rows.reduce(0) { $0 + $1.groups.count }
        let selected = model.selectedSkinCount

        Group {
            if model.library.downloads.isEmpty {
                EmptyState(symbol: "square.stack", title: "No skins downloaded yet",
                           detail: "Browse champions and download skins to get started.")
            } else {
                List {
                    Text("Choose the skin to replace for each champion, then click Apply. Pick that same skin in champion select before the game starts. Default skin keeps the usual behavior.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                    if rows.isEmpty {
                        Text("No champions match “\(search)”").foregroundStyle(.secondary)
                    }
                    ForEach(rows, id: \.champion) { row in
                        ChampionRow(champion: row.champion, groups: row.groups)
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("My Skins")
        .navigationSubtitle(selected > 0 ? "\(total) skins · \(selected) selected" : "\(total) skins")
        .searchable(text: $search, placement: .toolbar, prompt: "Filter by champion")
        .toolbar {
            if !rows.isEmpty {
                let active = model.patcher.status.isActive
                let champions = rows.map(\.champion)
                Button("Select All", systemImage: "checkmark.circle") { selectAll(rows) }
                    .disabled(active || champions.allSatisfy { model.selection[$0] != nil })
                    .help("Select one skin for every champion shown")
                Button("Deselect All", systemImage: "circle") {
                    for champion in champions { model.selection[champion] = nil }
                }
                .disabled(active || champions.allSatisfy { model.selection[$0] == nil })
                .help("Clear the selection for every champion shown")
            }
        }
    }

    /// Champions that already have a pick keep it; the others get their
    /// first skin, or its first chroma when only chromas are downloaded.
    private func selectAll(_ rows: [(champion: String, groups: [SkinStack])]) {
        for row in rows where model.selection[row.champion] == nil {
            let pick = row.groups.lazy.compactMap { $0.base ?? $0.chromas.first?.skin }.first
            model.selection[row.champion] = pick?.skinName
        }
    }
}

private struct ChampionRow: View {
    @Environment(AppModel.self) private var model
    let champion: String
    let groups: [MySkinsView.SkinStack]

    var body: some View {
        @Bindable var model = model
        let active = model.patcher.status.isActive
        let selectedName = model.selection[champion]

        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ChampionAvatar(championName: champion, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(champion).font(.callout.weight(.medium))
                        Text("\(groups.count) skin\(groups.count == 1 ? "" : "s")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if selectedName != nil {
                    Picker("Replace in League", selection: Binding(
                        get: { model.targets[champion] ?? 0 },
                        set: { model.targets[champion] = $0 }
                    )) {
                        Text("Default skin").tag(0)
                        ForEach(targetOptions, id: \.num) { option in
                            Text(option.name).tag(option.num)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(active || targetOptions.isEmpty)
                    .help("Skin to replace in game")
                }
            }
            .frame(width: 170, alignment: .leading)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 132), spacing: 10, alignment: .topLeading)],
                      alignment: .leading, spacing: 10) {
                ForEach(groups) { group in
                    GroupTile(champion: champion, group: group, selectedName: selectedName, active: active)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var targetOptions: [(num: Int, name: String)] {
        guard let c = model.catalog.champion(named: champion), model.catalog.skinsReady else { return [] }
        return model.catalog.groups(for: c).map { ($0.base.num, $0.base.name) }
    }
}

private struct GroupTile: View {
    @Environment(AppModel.self) private var model
    let champion: String
    let group: MySkinsView.SkinStack
    let selectedName: String?
    let active: Bool

    var body: some View {
        let baseSelected = group.base != nil && selectedName == group.baseName
        let chromaSelected = group.chromas.first { $0.skin.skinName == selectedName }

        VStack(alignment: .leading, spacing: 5) {
            Button {
                if let base = group.base { model.toggle(base) }
            } label: {
                thumbnail
                    .overlay(alignment: .topTrailing) {
                        if baseSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title3)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.accentColor)
                                .padding(5)
                        } else if let chromaSelected {
                            ChromaSwatch(colors: chromaSelected.colors, size: 18).padding(5)
                        }
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(baseSelected || chromaSelected != nil ? Color.accentColor : Color.primary.opacity(0.12),
                                          lineWidth: baseSelected || chromaSelected != nil ? 2.5 : 1)
                    )
                    .opacity(group.base == nil ? 0.7 : 1)
            }
            .buttonStyle(.plain)
            .disabled(active || group.base == nil)
            .help(group.base == nil ? "\(group.baseName) (base skin not downloaded)" : group.baseName)
            .contextMenu {
                Button("Delete", role: .destructive) {
                    model.deleteSkins(champion: champion, names: group.allNames)
                }
                .disabled(active)
            }

            if !group.chromas.isEmpty {
                HStack(spacing: 4) {
                    ForEach(group.chromas, id: \.skin.id) { chroma in
                        Button {
                            model.toggle(chroma.skin)
                        } label: {
                            ChromaSwatch(colors: chroma.colors, size: 16, selected: selectedName == chroma.skin.skinName)
                        }
                        .buttonStyle(.plain)
                        .disabled(active)
                        .help(chroma.skin.skinName)
                        .contextMenu {
                            Button("Delete", role: .destructive) {
                                model.deleteSkins(champion: champion, names: [chroma.skin.skinName])
                            }
                            .disabled(active)
                        }
                    }
                }
            }
        }
    }

    private var thumbnail: some View {
        let catalog = model.catalog
        let url = catalog.champion(named: champion).flatMap { c in
            catalog.splashNum(forSkinNamed: group.baseName).flatMap { catalog.splashURL(c.id, num: $0) }
        }
        return RemoteImage(url: url, alignment: .top, maxPixel: 320)
            .frame(width: 132, height: 96)
            .overlay(alignment: .bottomLeading) {
                Text(group.baseName)
                    .font(.caption2)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
