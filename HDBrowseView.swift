//
//  HDBrowseView.swift
//  HD Files — the browser
//
//  Native document-browser rows. Container folders are named as they are
//  resolved: the UUID first, then the app's name and icon as soon as the
//  label arrives.
//

import SwiftUI

struct HDFileRow: Identifiable {
    let id: String
    let name: String
    let path: String
    var isDir: Bool
    var isLink: Bool
    var sizeText: String?
    var dateText: String?
    var label: String?
    var bundleID: String?
    var icon: UIImage?
    var unavailable: Bool = false
}

struct HDBrowseView: View {
    let root: String

    var body: some View {
        NavigationStack {
            HDFolderView(path: root)
                .navigationDestination(for: String.self) { path in
                    HDFolderView(path: path)
                }
        }
        .tint(Ink.accent)
    }
}

struct HDFolderView: View {
    let path: String

    @State private var items: [HDFileRow] = []
    @State private var loading = true
    @State private var failure: String?
    @State private var preview: HDFileRow?
    @State private var editor: HDFileRow?
    @State private var newName = ""
    @State private var namingNew = false
    @State private var appeared = false

    private static let containerRoots: Set<String> = [
        "/private/var/mobile/Containers/Data/Application",
        "/private/var/mobile/Containers/Shared/AppGroup",
        "/private/var/mobile/Containers/Data/PluginKitPlugin",
        "/private/var/mobile/Containers/Data/InternalDaemon",
    ]

    var body: some View {
        ZStack {
            InkCanvas().ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    if loading && items.isEmpty {
                        loadingRows
                    } else if let failure, items.isEmpty {
                        message(symbol: "exclamationmark.triangle",
                                title: HDLocalized("Cannot open this folder"),
                                detail: failure)
                    } else if items.isEmpty {
                        message(symbol: "tray", title: HDLocalized("Empty"), detail: nil)
                    } else {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            row(item)
                                .opacity(appeared ? 1 : 0)
                                .animation(.easeOut(duration: 0.22)
                                    .delay(Double(min(index, 12)) * 0.012), value: appeared)
                            if index < items.count - 1 {
                                Hairline().padding(.leading, 40)
                            }
                        }
                    }
                }
                .padding(.horizontal, Space.screen)
                .padding(.bottom, 96)
            }
            .refreshable { await load() }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: path) { await load() }
        .sheet(item: $preview) { item in
            HDPreviewView(item: item)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $editor) { item in
            HDEditorView(path: item.path, isNew: item.sizeText == "new")
        }
        .alert(HDLocalized("New text file"), isPresented: $namingNew) {
            TextField(HDLocalized("File name"), text: $newName)
                .textInputAutocapitalization(.never)
            Button(HDLocalized("Cancel"), role: .cancel) { newName = "" }
            Button(HDLocalized("Create")) {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                newName = ""
                guard !name.isEmpty else { return }
                let target = (path as NSString).appendingPathComponent(name)
                editor = HDFileRow(id: target, name: name, path: target,
                                   isDir: false, isLink: false,
                                   sizeText: "new", dateText: nil,
                                   label: nil, bundleID: nil, icon: nil)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.select()
                    namingNew = true
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .foregroundStyle(Ink.accent)
            }
        }
    }

    private var title: String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    private func row(_ item: HDFileRow) -> some View {
        Group {
            if item.unavailable {
                HDFileRowView(item: item)
            } else if item.isDir {
                NavigationLink(value: item.path) {
                    HDFileRowView(item: item)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    Haptics.select()
                    preview = item
                } label: {
                    HDFileRowView(item: item, onEdit: { editor = item })
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func message(symbol: String, title: String, detail: String?) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Ink.tertiary)
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Ink.text)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Ink.tertiary)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .padding(.horizontal, 24)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 90)
    }

    private var loadingRows: some View {
        ForEach(0..<7, id: \.self) { _ in
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Ink.raised)
                        .frame(width: 26, height: 26)
                    VStack(alignment: .leading, spacing: 6) {
                        RoundedRectangle(cornerRadius: 4).fill(Ink.raised).frame(width: 150, height: 10)
                        RoundedRectangle(cornerRadius: 4).fill(Ink.raised.opacity(0.6)).frame(width: 90, height: 8)
                    }
                    Spacer()
                }
                .padding(.vertical, 12)
                Hairline().padding(.leading, 40)
            }
        }
        .redacted(reason: .placeholder)
    }

    private func load() async {
        loading = true
        let folder = path
        let result = await Task.detached(priority: .userInitiated) { () async -> ([HDFileRow], String?) in
            await Task.yield()
            // A folder the user picked: the scope is held for the session, so
            // plain POSIX calls are the supported path here.
            if HDPickedFolder.shared.covers(folder) {
                let fm = FileManager.default
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy/M/d HH:mm"
                guard let names = try? fm.contentsOfDirectory(atPath: folder) else {
                    return ([], HDLocalized("Cannot list this folder"))
                }
                var rows: [HDFileRow] = []
                for name in names where !name.hasPrefix(".") {
                    let child = (folder as NSString).appendingPathComponent(name)
                    let attributes = try? fm.attributesOfItem(atPath: child)
                    let type = attributes?[.type] as? FileAttributeType
                    let isDir = type == .typeDirectory
                    let isLink = type == .typeSymbolicLink
                    let size = (attributes?[.size] as? NSNumber)?.uint64Value
                    let date = (attributes?[.modificationDate] as? Date).map { formatter.string(from: $0) }
                    rows.append(HDFileRow(id: child, name: name, path: child,
                                          isDir: isDir, isLink: isLink,
                                          sizeText: isDir ? nil : size.map { hd_size_text($0) },
                                          dateText: date,
                                          label: nil, bundleID: nil, icon: nil))
                }
                rows.sort { a, b in
                    if a.isDir != b.isDir { return a.isDir }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
                return (rows, nil)
            }

            var error: NSString?
            // The mobile root refuses readdir even with a token; its known
            // top-level folders are granted one by one instead.
            if folder == "/private/var/mobile" {
                var probeError: NSString?
                guard let entries = hd_mobile_root_entries(&probeError), !entries.isEmpty else {
                    return ([], (probeError as String?) ?? HDLocalized("Cannot list this folder"))
                }
                var rows: [HDFileRow] = []
                for entry in entries {
                    guard let name = entry["name"], let real = entry["path"] else { continue }
                    let available = entry["ok"] != "0"
                    let isLink = real != (folder as NSString).appendingPathComponent(name)
                    rows.append(HDFileRow(id: real, name: name, path: real,
                                          isDir: available, isLink: isLink,
                                          sizeText: available ? nil : HDLocalized("No access"),
                                          dateText: nil,
                                          label: nil, bundleID: nil, icon: nil,
                                          unavailable: !available))
                }
                return (rows, nil)
            }
            _ = hd_grant(folder)
            guard let names = hd_list(folder, &error) else {
                return ([], (error as String?) ?? HDLocalized("Cannot list this folder"))
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy/M/d HH:mm"
            var rows: [HDFileRow] = []
            for name in names where !name.hasPrefix(".") {
                let child = (folder as NSString).appendingPathComponent(name)
                let kind = hd_entry_type(child)
                var isDir = kind == 100 || kind == 108
                var isLink = kind == 108
                var size: String?
                var date: String?
                var st = stat()
                if hd_stat(child, &st) {
                    isDir = (st.st_mode & S_IFMT) == S_IFDIR
                    isLink = (st.st_mode & S_IFMT) == S_IFLNK
                    if !isDir { size = hd_size_text(UInt64(max(0, st.st_size))) }
                    date = formatter.string(from: Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec)))
                }
                rows.append(HDFileRow(id: child, name: name, path: child,
                                      isDir: isDir, isLink: isLink,
                                      sizeText: size, dateText: date,
                                      label: nil, bundleID: nil, icon: nil))
            }
            rows.sort { a, b in
                if a.isDir != b.isDir { return a.isDir }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            return (rows, nil)
        }.value

        withAnimation(.easeOut(duration: 0.28)) {
            items = result.0
            failure = result.1
            loading = false
            appeared = true
        }
        if path == "/private/var/mobile" {
            await sweepRoot()
        }
        if Self.containerRoots.contains(path) {
            await labelContainers()
        }
    }

    /// The root's readdir is refused, so the probe only knows the folders we
    /// listed. One bounded sweep of file ids fills in anything else that
    /// exists under the root.
    private func sweepRoot() async {
        let folder = path
        let names = await Task.detached(priority: .utility) { () async -> [String] in
            await Task.yield()
            return hd_sweep_children(folder, 8) ?? []
        }.value
        guard !names.isEmpty else { return }
        var known = Set(items.map(\.name))
        var added: [HDFileRow] = []
        for name in names where !known.contains(name) {
            known.insert(name)
            let child = (folder as NSString).appendingPathComponent(name)
            let kind = hd_entry_type(child)
            added.append(HDFileRow(id: child, name: name, path: child,
                                   isDir: kind == 100 || kind == 108, isLink: kind == 108,
                                   sizeText: nil, dateText: nil,
                                   label: nil, bundleID: nil, icon: nil))
        }
        guard !added.isEmpty else { return }
        withAnimation(.easeOut(duration: 0.25)) {
            items.append(contentsOf: added)
            items.sort { a, b in
                if a.isDir != b.isDir { return a.isDir }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    /// One container at a time: the token, the identifier, the app's name and
    /// icon. Rows update as each one answers.
    private func labelContainers() async {
        for index in items.indices {
            let childPath = items[index].path
            let info = await Task.detached(priority: .utility) { () async -> (String?, String?, UIImage?) in
                await Task.yield()
                _ = hd_grant(childPath)
                let bundleID = hd_container_label(childPath) as String?
                let name = bundleID.flatMap { hd_display_name($0) as String? }
                let icon = bundleID.flatMap { hd_app_icon($0) }
                return (name, bundleID, icon)
            }.value
            guard let current = items.firstIndex(where: { $0.path == childPath }) else { continue }
            if let name = info.0 { items[current].label = name }
            if let bundleID = info.1 { items[current].bundleID = bundleID }
            if let icon = info.2 { items[current].icon = icon }
        }
    }
}

struct HDFileRowView: View {
    let item: HDFileRow
    var onEdit: (() -> Void)?

    var body: some View {
        HStack(spacing: 14) {
            glyph
            VStack(alignment: .leading, spacing: 2) {
                Text(item.label ?? item.name)
                    .font(.system(size: 16.5))
                    .foregroundStyle(Ink.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(Ink.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if let onEdit, !item.unavailable {
                // The exclamation mark is the edit affordance: a plain tap,
                // no long press.
                Button {
                    Haptics.select()
                    onEdit()
                } label: {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(Ink.accent)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if item.isDir {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Ink.tertiary.opacity(0.8))
            }
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var glyph: some View {
        if let icon = item.icon {
            Image(uiImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .frame(width: 28)
        } else {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(tint)
                .frame(width: 28)
        }
    }

    private var symbol: String {
        if item.isLink { return "link" }
        if item.isDir { return "folder" }
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "heic", "webp", "gif": return "photo"
        case "mp4", "mov", "m4v": return "play.rectangle"
        case "mp3", "m4a", "wav": return "waveform"
        case "sqlite", "db": return "cylinder.split.1x2"
        case "plist": return "list.bullet.rectangle"
        case "zip": return "doc.zipper"
        default: return "doc.text"
        }
    }

    private var tint: Color {
        if item.isLink { return Ink.accent }
        if item.isDir { return Ink.accent }
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "heic", "webp", "gif": return Ink.rose
        case "mp4", "mov", "m4v": return Ink.violet
        case "mp3", "m4a", "wav": return Ink.indigo
        case "sqlite", "db": return Ink.warm
        case "plist": return Ink.accent
        default: return Ink.indigo
        }
    }

    private var detail: String {
        if item.unavailable { return item.sizeText ?? HDLocalized("No access") }
        if let size = item.sizeText, !item.isDir { return size }
        if let bundleID = item.bundleID, !bundleID.isEmpty { return bundleID }
        if item.isLink {
            let target = try? FileManager.default.destinationOfSymbolicLink(atPath: item.path)
            return target.map { "→ \($0)" } ?? item.path
        }
        if item.isDir { return item.dateText ?? HDLocalized("Folder") }
        let size = item.sizeText ?? "—"
        if let date = item.dateText { return "\(size)  ·  \(date)" }
        return size
    }
}

// MARK: - Preview

struct HDPreviewView: View {
    let item: HDFileRow
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Ink.canvas.ignoresSafeArea()
                ScrollView {
                    if let text {
                        Text(text)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Ink.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .textSelection(.enabled)
                    } else {
                        ProgressView().tint(Ink.accent).padding(.top, 70)
                    }
                }
            }
            .navigationTitle(item.label ?? item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(HDLocalized("Done")) { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        guard text == nil else { return }
        if item.isDir || item.isLink {
            text = HDLocalized("This is a folder or a link to one, not a file.")
            return
        }
        let path = item.path
        let body = await Task.detached(priority: .userInitiated) { () async -> String? in
            await Task.yield()
            var error: NSString?
            guard let data = hd_read(path, 256 * 1024, &error) else {
                return (error as String?) ?? HDLocalized("Cannot read this file")
            }
            if let string = String(data: data, encoding: .utf8) { return string }
            return data.map { String(format: "%02x", $0) }.prefix(4000).joined()
        }.value
        text = body ?? HDLocalized("Cannot read this file")
    }
}
