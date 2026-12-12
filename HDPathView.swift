//
//  HDPathView.swift
//  HD Files — open an absolute path
//
//  The engine grants any path under /private/var/mobile; this is the way to
//  reach the ones the home screen does not list.
//

import SwiftUI

struct HDPathView: View {
    var onOpen: (String) -> Void

    @State private var text = "/private/var/mobile"
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            InkCanvas().ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TextField("/private/var/mobile/...", text: $text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(size: 14, design: .monospaced))
                        .focused($focused)
                        .padding(.vertical, 12)
                        .padding(.horizontal, 12)
                        .background(Ink.raised, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                        .onSubmit(open)

                    Pressable {
                        open()
                    } content: {
                        HStack {
                            Text(HDLocalized("Open"))
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(Ink.accent)
                            Spacer()
                            Image(systemName: "arrow.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Ink.accent)
                        }
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }

                    if let error {
                        Text(error)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Ink.warm)
                    }

                    Text(HDLocalized("Everything under /private/var/mobile can be granted: the container trees, Media, Library and the mobile root itself."))
                        .font(.system(size: 12.5))
                        .foregroundStyle(Ink.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, Space.screen)
                .padding(.top, 12)
            }
        }
        .navigationTitle(HDLocalized("Go to Path"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { focused = false }
    }

    private func open() {
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else {
            error = HDLocalized("A path starts with /")
            return
        }
        Haptics.select()
        error = nil
        onOpen(path)
    }
}
