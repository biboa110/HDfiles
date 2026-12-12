//
//  HDAppsView.swift
//  HD Files — apps
//
//  A plain list that is usable at once: names first, identities stream in.
//

import SwiftUI

struct HDAppEntry: Identifiable {
    let id: String
    var name: String
    var bundleID: String?
    var icon: UIImage?
    var ready: Bool
}

struct HDAppsView: View {

    @State private var apps: [HDAppEntry] = []
    @State private var loading = true
    @State private var query = ""

    private var filtered: [HDAppEntry] {
        guard !query.isEmpty else { return apps }
        return apps.filter {
            ($0.bundleID ?? "").localizedCaseInsensitiveContains(query) ||
            $0.name.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                InkCanvas().ignoresSafeArea()
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        if loading && apps.isEmpty {
                            ForEach(0..<8, id: \.self) { _ in
                                HStack(spacing: 14) {
                                    RoundedRectangle(cornerRadius: 8).fill(Ink.raised).frame(width: 34, height: 34)
                                    VStack(alignment: .leading, spacing: 6) {
                                        RoundedRectangle(cornerRadius: 4).fill(Ink.raised).frame(width: 140, height: 10)
                                        RoundedRectangle(cornerRadius: 4).fill(Ink.raised.opacity(0.6)).frame(width: 190, height: 8)
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 10)
                                Hairline().padding(.leading, 48)
                            }
                        } else {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, app in
                                NavigationLink(value: app.id) {
                                    appRow(app)
                                }
                                .buttonStyle(.plain)
                                if index < filtered.count - 1 {
                                    Hairline().padding(.leading, 48)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Space.screen)
                    .padding(.bottom, 96)
                }
            }
            .navigationDestination(for: String.self) { path in
                HDFolderView(path: path)
            }
            .navigationTitle(HDLocalized("Apps"))
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $query, prompt: HDLocalized("Bundle ID or name"))
            .tint(Ink.accent)
            .task { await load() }
        }
    }

    private func appRow(_ app: HDAppEntry) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Ink.raised)
                if let icon = app.icon {
                    Image(uiImage: icon)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .padding(2)
                } else {
                    Image(systemName: app.ready ? "app" : "ellipsis")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(Ink.tertiary)
                }
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .font(.system(size: 16))
                    .foregroundStyle(Ink.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(app.bundleID ?? app.id)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Ink.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Ink.tertiary.opacity(0.8))
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func load() async {
        guard apps.isEmpty else { loading = false; return }
        let parent = "/private/var/mobile/Containers/Data/Application"
        let names = await Task.detached(priority: .userInitiated) { () async -> [String] in
            await Task.yield()
            _ = hd_grant(parent)
            return hd_list(parent, nil) ?? []
        }.value
        let initial = names.filter { !$0.hasPrefix(".") }.sorted().map { name in
            HDAppEntry(id: (parent as NSString).appendingPathComponent(name),
                       name: name, bundleID: nil, icon: nil, ready: false)
        }
        withAnimation(.easeOut(duration: 0.25)) {
            apps = initial
            loading = false
        }
        for (index, path) in initial.map(\.id).enumerated() {
            let info = await Task.detached(priority: .utility) { () async -> (String, String?, UIImage?) in
                await Task.yield()
                _ = hd_grant(path)
                let bundleID = hd_container_label(path) as String?
                let name = bundleID.flatMap { hd_display_name($0) as String? } ?? bundleID ?? (path as NSString).lastPathComponent
                let icon = bundleID.flatMap { hd_app_icon($0) }
                return (name, bundleID, icon)
            }.value
            if let position = apps.firstIndex(where: { $0.id == path }) {
                apps[position].name = info.0
                apps[position].bundleID = info.1
                apps[position].icon = info.2
                apps[position].ready = true
            }
            if index % 8 == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
    }
}
