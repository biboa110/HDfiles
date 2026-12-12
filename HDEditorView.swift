//
//  HDEditorView.swift
//  HD Files — write, edit, and a way out
//
//  The editor is a sheet with three things: the text, a 写入 button, and a 注销
//  button that ends the editing session. Writes go through hd_write_file, which
//  grants the path first.
//

import SwiftUI

struct HDEditorView: View {
    let path: String
    let isNew: Bool

    @State private var text = ""
    @State private var status: String?
    @State private var busy = false
    @State private var lastWriteSucceeded: Bool?
    @FocusState private var keyboardUp: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $text)
                    .focused($keyboardUp)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(Ink.text)
                    .scrollContentBackground(.hidden)
                    .background(Ink.canvas)
                    .padding(.horizontal, 4)

                if let status {
                    Text(status)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Ink.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Space.screen)
                        .padding(.vertical, 10)
                        .background(Ink.raised)
                }
            }
            .background(Ink.canvas)
            .overlay(alignment: .top) {
                if let status {
                    HStack(spacing: 8) {
                        Image(systemName: (lastWriteSucceeded ?? false) ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle((lastWriteSucceeded ?? false) ? Ink.accent : Ink.warm)
                        Text(status)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Ink.text)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Ink.raised, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .id(status)
                }
            }
            .animation(.easeOut(duration: 0.2), value: status)
            .navigationTitle((path as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(HDLocalized("注销")) { dismiss() }
                        .foregroundStyle(Ink.tertiary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(HDLocalized("写入")) { save() }
                        .disabled(busy)
                        .foregroundStyle(Ink.accent)
                }
            }
            .task {
                guard !isNew, text.isEmpty else { return }
                let target = path
                let body = await Task.detached(priority: .userInitiated) { () async -> String in
                    await Task.yield()
                    var error: NSString?
                    guard let data = hd_read(target, 512 * 1024, &error) else {
                        return (error as String?) ?? HDLocalized("Cannot read this file")
                    }
                    return String(data: data, encoding: .utf8) ?? HDLocalized("Not a text file")
                }.value
                // Do not clobber something the user already typed while the
                // file was being read.
                if text.isEmpty { text = body }
            }
        }
    }

    private func save() {
        keyboardUp = false
        busy = true
        let data = Data(text.utf8)
        let target = path
        Task.detached(priority: .userInitiated) {
            await Task.yield()
            var error: NSString?
            let ok = hd_write_file(target, data, &error)
            let message: String = ok
                ? String(format: HDLocalized("Wrote %d bytes"), data.count)
                : ((error as String?) ?? HDLocalized("Write failed"))
            await MainActor.run { lastWriteSucceeded = ok }

            await MainActor.run {
                status = message
                busy = false
            }
            if ok {
                // Show what is on disk now, not what we hoped we wrote.
                var readError: NSString?
                if let data = hd_read(target, 512 * 1024, &readError),
                   let disk = String(data: data, encoding: .utf8) {
                    await MainActor.run { text = disk }
                }
            }
        }
    }
}
