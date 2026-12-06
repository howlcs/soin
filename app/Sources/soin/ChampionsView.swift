import SwiftUI

struct ChampionsView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""

    private var filtered: [Champion] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return model.catalog.champions }
        return model.catalog.champions.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        let catalog = model.catalog
        Group {
            if catalog.loadingChampions {
                ProgressView("Loading champions…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = catalog.championsError, catalog.champions.isEmpty {
                EmptyState(symbol: "wifi.exclamationmark", title: "Couldn't load champions", detail: error,
                           retry: { catalog.retry() })
            } else if filtered.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 6)], spacing: 10) {
                        ForEach(filtered) { champion in
                            NavigationLink(value: champion) {
                                ChampionTile(champion: champion)
                            }
                            .buttonStyle(.plain)
                            .help("\(champion.name), \(champion.title)")
                        }
                    }
                    .padding(14)
                }
            }
        }
        .navigationTitle("Champions")
        .navigationSubtitle(search.isEmpty ? "\(catalog.champions.count)" : "\(filtered.count) of \(catalog.champions.count)")
        .searchable(text: $search, placement: .toolbar, prompt: "Search champions")
    }
}

private struct ChampionTile: View {
    @Environment(AppModel.self) private var model
    let champion: Champion
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            RemoteImage(url: model.catalog.avatarURL(champion.id), maxPixel: 128)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(3)
                .glassPanel(cornerRadius: 13, interactive: true)
            Text(champion.name)
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(hovering ? .primary : .secondary)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

struct ChampionDetailView: View {
    @Environment(AppModel.self) private var model
    let champion: Champion

    var body: some View {
        let catalog = model.catalog
        let groups = catalog.skinsReady ? catalog.groups(for: champion) : []
        let missing = groups.flatMap { [$0.base] + $0.chromas.map(\.skin) }
            .filter { !model.library.isDownloaded($0) && catalog.isAvailable($0)
                && !model.library.inFlight.contains("\($0.championName)/\($0.name)") }

        Group {
            if !catalog.skinsReady && catalog.skinsError == nil {
                ProgressView("Loading skins…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = catalog.skinsError, !catalog.skinsReady {
                EmptyState(symbol: "wifi.exclamationmark", title: "Couldn't load skins", detail: error,
                           retry: { catalog.retry() })
            } else if groups.isEmpty {
                EmptyState(symbol: "photo.on.rectangle", title: "No skins available")
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                        ForEach(groups) { group in
                            SkinCard(group: group)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .navigationTitle(champion.name)
        .navigationSubtitle("\(groups.count) skin\(groups.count == 1 ? "" : "s")")
        .toolbar {
            if !missing.isEmpty {
                Button("Download All", systemImage: "arrow.down.circle") { model.download(missing) }
                    .help("Download \(missing.count) skins and chromas")
            }
        }
    }
}

private struct SkinCard: View {
    @Environment(AppModel.self) private var model
    let group: SkinGroup
    @State private var hovering = false

    var body: some View {
        let catalog = model.catalog
        let library = model.library
        let base = group.base
        let available = catalog.isAvailable(base)
        let downloaded = library.isDownloaded(base)
        let downloading = library.inFlight.contains("\(base.championName)/\(base.name)")

        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topTrailing) {
                RemoteImage(url: catalog.splashURL(base.championId, num: catalog.splashNum(for: base)), alignment: .top, maxPixel: 720)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        if !available {
                            Text("Not available")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.black.opacity(0.5))
                        }
                    }

                Group {
                    if downloaded {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title2)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .green)
                    } else if downloading {
                        ProgressView().controlSize(.small)
                            .padding(6)
                            .glassCircle()
                    } else if available && hovering {
                        Button {
                            model.download([base] + group.chromas.map(\.skin))
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.body.weight(.semibold))
                                .frame(width: 20, height: 20)
                        }
                        .buttonBorderShape(.circle)
                        .glassButtonStyle(prominent: true)
                        .help(group.chromas.isEmpty ? "Download" : "Download skin and \(group.chromas.count) chromas")
                    }
                }
                .padding(8)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(base.name).font(.callout).lineLimit(2)
                if !group.chromas.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(group.chromas) { chroma in
                            ChromaSwatch(colors: chroma.colors, size: 16)
                                .opacity(catalog.isAvailable(chroma.skin) ? 1 : 0.3)
                                .overlay(alignment: .bottomTrailing) {
                                    if library.isDownloaded(chroma.skin) {
                                        Circle().fill(.green).frame(width: 5, height: 5)
                                    }
                                }
                                .help(chroma.skin.name)
                        }
                    }
                }
            }
            .padding(10)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .glassPanel(cornerRadius: 14, interactive: true)
        .opacity(available ? 1 : 0.6)
        .onHover { hovering = $0 }
    }
}
