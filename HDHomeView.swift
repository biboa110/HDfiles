//
//  HDHomeView.swift
//  HD Files — home
//
//  A status line, then the places. Large title, hairline rules, nothing else.
//

import SwiftUI

struct HDPlace: Identifiable {
    let id = UUID()
    let title: String
    let path: String
    let symbol: String
    let tint: Color
}

enum HDPlaces {
    static let all: [HDPlace] = [
        HDPlace(title: HDLocalized("App Data"),
                path: "/private/var/mobile/Containers/Data/Application",
                symbol: "square.grid.2x2", tint: Ink.accent),
        HDPlace(title: HDLocalized("App Groups"),
                path: "/private/var/mobile/Containers/Shared/AppGroup",
                symbol: "square.stack.3d.up", tint: Ink.indigo),
        HDPlace(title: HDLocalized("Extension Data"),
                path: "/private/var/mobile/Containers/Data/PluginKitPlugin",
                symbol: "puzzlepiece.extension", tint: Ink.violet),
        HDPlace(title: HDLocalized("Internal Daemons"),
                path: "/private/var/mobile/Containers/Data/InternalDaemon",
                symbol: "gearshape.2", tint: Ink.warm),
        HDPlace(title: HDLocalized("mobile root"),
                path: "/private/var/mobile",
                symbol: "iphone", tint: Ink.violet),
        HDPlace(title: HDLocalized("Media"),
                path: "/private/var/mobile/Media",
                symbol: "photo.on.rectangle", tint: Ink.warm),
        HDPlace(title: HDLocalized("Photos"),
                path: "/private/var/mobile/Media/DCIM",
                symbol: "camera", tint: Ink.rose),
        HDPlace(title: HDLocalized("Library"),
                path: "/private/var/mobile/Library",
                symbol: "books.vertical", tint: Ink.indigo),
        HDPlace(title: HDLocalized("Messages"),
                path: "/private/var/mobile/Library/SMS",
                symbol: "message", tint: Ink.accent),
    ]
}

struct HDHomeView: View {
    @State private var path: [String] = []

    @State private var connected = false
    @State private var carrier: String?
    @State private var checking = true
    @State private var appeared = false

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                InkCanvas().ignoresSafeArea()
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        status
                            .padding(.top, 4)

                        SectionLabel(text: HDLocalized("Places"))
                            .padding(.top, Space.section)
                            .padding(.bottom, 6)

                        VStack(spacing: 0) {
                            ForEach(Array(HDPlaces.all.enumerated()), id: \.element.id) { index, place in
                                PlaceRow(symbol: place.symbol, tint: place.tint,
                                         title: place.title,
                                         detail: shortPath(place.path)) {
                                    path.append(place.path)
                                }
                                .opacity(appeared ? 1 : 0)
                                .offset(y: appeared ? 0 : 8)
                                .animation(.easeOut(duration: 0.35).delay(Double(index) * 0.02),
                                           value: appeared)
                                if index < HDPlaces.all.count - 1 {
                                    Hairline().padding(.leading, 42)
                                }
                            }
                        }

                        Hairline().padding(.leading, 42)
                        Pressable {
                            HDFolderPicker.present { url in HDPickedFolder.shared.adopt(url); path.append(url.path) }
                        } content: {
                            PlaceRowLabel(symbol: "folder.badge.plus",
                                          tint: Ink.warm,
                                          title: HDLocalized("Open a folder you pick"),
                                          detail: HDLocalized("The system file picker grants this app access"))
                        }
                        Hairline().padding(.leading, 42)

                        NavigationLink {
                            HDPathView { destination in path.append(destination) }
                        } label: {
                            PlaceRowLabel(symbol: "arrow.right.to.line",
                                          tint: Ink.accent,
                                          title: HDLocalized("Go to Path"),
                                          detail: HDLocalized("Any absolute path"))
                        }
                        .buttonStyle(.plain)

                        SectionLabel(text: HDLocalized("Engine"))
                            .padding(.top, Space.section)
                            .padding(.bottom, 6)
                        Text(HDLocalized("hotd0g by lostfnm · GPL-3.0-or-later"))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Ink.tertiary)
                            .padding(.bottom, 8)
                        Text(HDLocalized("Reading other apps' containers needs the bookmark service. It is reached through the system, not through a jailbreak."))
                            .font(.system(size: 12.5))
                            .foregroundStyle(Ink.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, Space.screen)
                    .padding(.bottom, 96)
                }
            }
            .navigationDestination(for: String.self) { destination in
                HDFolderView(path: destination)
            }
            .navigationTitle("HD Files")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.tap()
                        Task { await refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .medium))
                    }
                    .tint(Ink.accent)
                }
            }
            .task { await refresh() }
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StatusDot(color: connected ? Ink.accent : Ink.warm)
                Text(connected ? HDLocalized("Engine online") : HDLocalized("Engine offline"))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Ink.text)
                Spacer()
                Text(checking ? HDLocalized("Checking…") : "")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Ink.tertiary)
            }
            Text(carrier ?? HDLocalized("Bookmark source unknown"))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Ink.tertiary)
                .lineLimit(2)
                .truncationMode(.middle)
            Hairline()
            HStack(spacing: 20) {
                stat(value: "iOS \(UIDevice.current.systemVersion)", label: HDLocalized("System"))
                stat(value: hd_app_version_line() as String? ?? "—", label: HDLocalized("Version"))
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
        }
        .opacity(appeared ? 1 : 0)
    }

    private func stat(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(Ink.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(Ink.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func shortPath(_ path: String) -> String {
        path.replacingOccurrences(of: "/private/var/mobile/", with: "")
    }

    private func refresh() async {
        checking = true
        let result = await Task.detached(priority: .userInitiated) { () async -> (Bool, String?) in
            await Task.yield()
            return (hd_engine_available(), HDEngineCarrierDescription())
        }.value
        withAnimation(.easeOut(duration: 0.3)) {
            connected = result.0
            carrier = result.1
            checking = false
            appeared = true
        }
    }
}
