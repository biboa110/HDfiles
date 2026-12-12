//
//  HDRootView.swift
//  HD Files — the shell
//
//  Three destinations, one hairline bar. Settings is a plain scroll of rows,
//  not a List: every row is the same Button that already works elsewhere.
//

import SwiftUI

struct HDRootView: View {
    @State private var tab: ShellTab = .home
    @State private var warmed = false

    var body: some View {
        let _ = UserDefaults.standard.removeObject(forKey: "hd.keptFiles")
        VStack(spacing: 0) {
            ZStack {
                InkCanvas().ignoresSafeArea()
                Group {
                    switch tab {
                    case .home:
                        HDHomeView()
                    case .apps:
                        HDAppsView()
                    case .settings:
                        HDSettingsView()
                    }
                }
            }
            InkTabBar(selection: $tab)
        }
        .tint(Ink.accent)
        .task {
            // One health pass at launch: it fills the Log with the engine,
            // carrier and sample results the Settings screen shows.
            guard !warmed else { return }
            warmed = true
            await Task.detached(priority: .utility) { () async in
                await Task.yield()
                _ = hd_health_run(nil)
            }.value
        }
    }
}

// MARK: - Settings


/// Writes text to a .txt file so sharing hands over a file. Sharing a bare
/// string makes macOS treat a line like `diag: /private/...` as a URL and ask
/// which app should open it.
func hdTextFileURL(name: String, text: String) -> URL? {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    do {
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    } catch {
        return nil
    }
}

func hdLogFileURL(_ text: String) -> URL? {
    hdTextFileURL(name: "HD Files Log.txt", text: text)
}

/// A share button that always hands over a .txt file. The file is written in
/// `body`, so the sheet never gets a stale or empty item.
struct HDTxtShare: View {
    var name: String
    var text: String

    var body: some View {
        if let url = hdTextFileURL(name: name, text: text) {
            ShareLink(item: url, preview: SharePreview(name)) {
                Image(systemName: "square.and.arrow.up")
            }
        }
    }
}

private func acknowledgmentRow(title: String, detail: String) -> some View {
    HStack(spacing: 12) {
        Image(systemName: "chevron.left.forwardslash.chevron.right")
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(Ink.accent)
            .frame(width: 28)
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 16))
                .foregroundStyle(Ink.text)
            Text(detail)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Ink.tertiary)
        }
        Spacer(minLength: 4)
        Image(systemName: "arrow.up.right")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Ink.tertiary.opacity(0.8))
    }
    .padding(.vertical, 12)
    .contentShape(Rectangle())
}

struct HDSettingsView: View {
    @State private var connected = false
    @State private var carrier = "—"
    @State private var note: String?
    @State private var logText = ""
    @State private var logURL: URL?
    @State private var showClearAlert = false

    var body: some View {
        NavigationStack {
            ZStack {
                InkCanvas().ignoresSafeArea()
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        SectionLabel(text: HDLocalized("Engine"))
                            .padding(.top, 12)
                            .padding(.bottom, 4)

                        HStack(spacing: 8) {
                            StatusDot(color: connected ? Ink.accent : Ink.warm)
                            Text(connected ? HDLocalized("Online") : HDLocalized("Offline"))
                                .font(.system(size: 16))
                                .foregroundStyle(Ink.text)
                            Spacer()
                        }
                        .padding(.vertical, 12)
                        Hairline().padding(.leading, 42)

                        ValueRow(title: HDLocalized("Bookmark source"), value: carrier)
                        Hairline().padding(.leading, 42)
                        ValueRow(title: HDLocalized("Device"), value: hd_device_line() as String? ?? "—")
                        Hairline().padding(.leading, 42)
                        ValueRow(title: HDLocalized("Version"), value: hd_app_version_line() as String? ?? "—")
                        Hairline().padding(.leading, 42)

                        Pressable {
                            Haptics.select()
                            Task { await reconnect() }
                        } content: {
                            HStack {
                                Text(HDLocalized("Reconnect Engine"))
                                    .font(.system(size: 16))
                                    .foregroundStyle(Ink.accent)
                                Spacer()
                                if let note {
                                    Text(note)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(Ink.tertiary)
                                }
                            }
                            .padding(.vertical, 14)
                        }

                        SectionLabel(text: HDLocalized("Log"))
                            .padding(.top, Space.section)
                            .padding(.bottom, 4)

                        Text(logPreview)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Ink.tertiary)
                            .lineLimit(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)

                        HStack(spacing: 10) {
                            Button {
                                Haptics.select()
                                UIPasteboard.general.string = logText
                                note = HDLocalized("Copied")
                            } label: {
                                Text(HDLocalized("Copy"))
                                    .font(.system(size: 15))
                                    .foregroundStyle(Ink.accent)
                            }
                            .buttonStyle(.plain)

                            Text("·").foregroundStyle(Ink.tertiary)

                            HDTxtShare(name: "HD Files Log.txt", text: logText)

                            Text("·").foregroundStyle(Ink.tertiary)

                            Button {
                                Haptics.select()
                                showClearAlert = true
                            } label: {
                                Text(HDLocalized("Clear"))
                                    .font(.system(size: 15))
                                    .foregroundStyle(Ink.warm)
                            }
                            .buttonStyle(.plain)

                            Spacer()

                            NavigationLink {
                                HDLogView()
                            } label: {
                                HStack(spacing: 4) {
                                    Text(HDLocalized("Open"))
                                        .font(.system(size: 15))
                                        .foregroundStyle(Ink.accent)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(Ink.tertiary.opacity(0.8))
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 12)
                        Hairline().padding(.leading, 0)

                        SectionLabel(text: HDLocalized("Diagnostics"))
                            .padding(.top, Space.section)
                            .padding(.bottom, 4)
                        NavigationLink {
                            HDDiagnosticsView()
                        } label: {
                            HStack {
                                Text(HDLocalized("Path and fid probes"))
                                    .font(.system(size: 16))
                                    .foregroundStyle(Ink.accent)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Ink.tertiary.opacity(0.8))
                            }
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Hairline()

                        SectionLabel(text: HDLocalized("Acknowledgments"))
                            .padding(.top, Space.section)
                            .padding(.bottom, 4)

                        Link(destination: URL(string: "https://github.com/lostfnm/hotd0g")!) {
                            acknowledgmentRow(title: "hotd0g",
                                              detail: "lostfnm/hotd0g")
                        }
                        .buttonStyle(.plain)
                        Hairline()

                        Link(destination: URL(string: "https://github.com/kolbicz/WQFiles")!) {
                            acknowledgmentRow(title: "WQFiles",
                                              detail: "kolbicz/WQFiles")
                        }
                        .buttonStyle(.plain)
                        Hairline()

                        Text("GPL-3.0-or-later")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Ink.tertiary)
                            .padding(.top, 10)
                    }
                    .padding(.horizontal, Space.screen)
                    .padding(.bottom, 96)
                }
            }
            .alert(HDLocalized("Clear the Log?"), isPresented: $showClearAlert) {
                Button(HDLocalized("Cancel"), role: .cancel) {}
                Button(HDLocalized("Clear"), role: .destructive) {
                    hd_log_clear()
                    logText = ""
                    logURL = hdLogFileURL("")
                    note = HDLocalized("Cleared")
                }
            } message: {
                Text(HDLocalized("The in-memory log is emptied; the app keeps running."))
            }
            .navigationTitle(HDLocalized("Settings"))
            .navigationBarTitleDisplayMode(.large)
            .task {
                await refresh()
                logText = hd_log_text() as String
                logURL = hdLogFileURL(logText)
            }
        }
    }

    private var logPreview: String {
        let lines = logText.split(separator: "\n", omittingEmptySubsequences: false)
        let tail = lines.suffix(8).joined(separator: "\n")
        return tail.isEmpty ? HDLocalized("The Log is empty.") : tail
    }

    private func refresh() async {
        let state = await Task.detached(priority: .userInitiated) { () async -> (Bool, String) in
            await Task.yield()
            return (hd_engine_available(), HDEngineCarrierDescription())
        }.value
        withAnimation(.easeOut(duration: 0.25)) {
            connected = state.0
            carrier = state.1
        }
    }

    private func reconnect() async {
        note = HDLocalized("Working…")
        HDEngineReset()
        let state = await Task.detached(priority: .userInitiated) { () async -> (Bool, String) in
            await Task.yield()
            return (hd_engine_available(), HDEngineCarrierDescription())
        }.value
        withAnimation(.easeOut(duration: 0.25)) {
            connected = state.0
            carrier = state.1
            note = state.0 ? HDLocalized("Connected") : HDLocalized("Failed")
        }
    }
}

struct ValueRow: View {
    var title: String
    var value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 16))
                .foregroundStyle(Ink.text)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Ink.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 13)
    }
}

// MARK: - Log

struct HDLogView: View {
    @State private var text = ""
    @State private var url: URL?
    @State private var showClear = false

    private func load() async {
        let log = hd_log_text() as String
        if !log.isEmpty { text = log; url = hdLogFileURL(log); return }
        let state = await Task.detached(priority: .userInitiated) { () async -> String in
            await Task.yield()
            return String(format: "log is empty\nshell: %@\nengine: %@\ncarrier: %@\nversion: %@\ndevice: %@",
                          hd_engine_available() ? "connected" : "disconnected",
                          hd_engine_connected() ? "connected" : "disconnected",
                          HDEngineCarrierDescription(),
                          hd_app_version_line(), hd_device_line())
        }.value
        text = state
        url = hdLogFileURL(state)
    }

    private var lines: [String] {
        let body = text.isEmpty ? HDLocalized("The Log is empty.") : text
        return body.components(separatedBy: "\n")
    }

    var body: some View {
        // One Text per line: a single Text with a megabyte of log has been
        // rendering as an empty page, while the file it was written to is fine.
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Ink.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            }
            .padding(14)
        }
        .background(Ink.canvas)
        .navigationTitle(HDLocalized("Log"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HDTxtShare(name: "HD Files Log.txt", text: text)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.select()
                    showClear = true
                } label: {
                    Image(systemName: "trash")
                }
                .tint(Ink.warm)
            }
        }
        .alert(HDLocalized("Clear the Log?"), isPresented: $showClear) {
            Button(HDLocalized("Cancel"), role: .cancel) {}
            Button(HDLocalized("Clear"), role: .destructive) {
                hd_log_clear()
                Task { await load() }
            }
        } message: {
            Text(HDLocalized("The in-memory log is emptied; the app keeps running."))
        }
        .task { await load() }
    }
}

// MARK: - Entry point for the Objective-C shell

@_cdecl("hd_swiftui_make_root")
public func hdSwiftUIMakeRoot() -> UIViewController {
    let host = UIHostingController(rootView: HDRootView())
    host.view.backgroundColor = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(hex: 0x0B0C0E) : UIColor(hex: 0xF6F5F2)
    }
    return host
}
