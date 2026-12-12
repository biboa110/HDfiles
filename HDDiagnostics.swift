//
//  HDDiagnostics.swift
//  HD Files — object and authorization diagnostics
//
//  Three questions, one line per field: what is this object, which layer
//  refuses it, and does the daemon accept its inode as a fid.
//

import SwiftUI

struct HDDiagnosticsView: View {
    private static let targets = [
        "/private/var/mobile/Downloads",
        "/private/var/mobile/tmp",
        "/private/var/mobile/Applications",
    ]

    @State private var report = ""
    @State private var busy = false
    @StateObject private var picker = HDPickerProbe()

    /// Everything shown on this screen goes into one file; the picker report
    /// used to live outside it, which is why an export could be empty.
    private var exportText: String {
        [picker.report, report].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    var body: some View {
        ZStack {
            Ink.canvas.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(HDLocalized("Each probe logs lstat, stat, readlink, file type, inode, device, file system, bookmark, grant and fid results."))
                        .font(.system(size: 12.5))
                        .foregroundStyle(Ink.tertiary)

                    Button {
                        Haptics.select()
                        picker.present()
                    } label: {
                        HStack {
                            Text(HDLocalized("Security-scope test: pick a folder, then probe before/during/after"))
                                .font(.system(size: 14, design: .monospaced))
                                .foregroundStyle(Ink.accent)
                                .lineLimit(2)
                            Spacer(minLength: 8)
                            if picker.busy { ProgressView().controlSize(.small) }
                        }
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        Haptics.select()
                        Task { await picker.restoreSaved() }
                    } label: {
                        Text(HDLocalized("Restore the saved bookmark (relaunch test)"))
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundStyle(Ink.accent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if !picker.report.isEmpty {
                        ForEach(Array(picker.report.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Ink.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }

                    runButton(HDLocalized("Write capability: Library, Documents, Media, app containers")) {
                        let text = await Task.detached(priority: .userInitiated) { () async -> String in
                            await Task.yield()
                            return hd_diag_write_matrix() as String
                        }.value
                        return text
                    }

                    runButton(HDLocalized("Write probe: create, write and delete in Documents")) {
                        let text = await Task.detached(priority: .userInitiated) { () async -> String in
                            await Task.yield()
                            return hd_diag_write() as String
                        }.value
                        return text
                    }

                    runButton(HDLocalized("Compare Library, Documents, Downloads, tmp and Applications")) {
                        let text = await Task.detached(priority: .userInitiated) { () async -> String in
                            await Task.yield()
                            return hd_diag_compare() as String
                        }.value
                        return text
                    }

                    runButton(HDLocalized("Self-test: file, folder and symlinks in this app's own folder")) {
                        let text = await Task.detached(priority: .userInitiated) { () async -> String in
                            await Task.yield()
                            return hd_diag_selftest() as String
                        }.value
                        return text
                    }

                    ForEach(Self.targets, id: \.self) { path in
                        runButton(path) {
                            let result = await Task.detached(priority: .userInitiated) { () async -> String in
                                await Task.yield()
                                return hd_diag_path(path) as String
                            }.value
                            return result
                        }
                    }

                    if !report.isEmpty {
                        Hairline().padding(.vertical, 6)
                        ForEach(Array(report.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Ink.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(.horizontal, Space.screen)
                .padding(.vertical, 12)
            }
        }
        .navigationTitle(HDLocalized("Diagnostics"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HDTxtShare(name: "HD Files Diagnostics.txt", text: exportText)
            }
        }
    }

    private func runButton(_ title: String, _ work: @escaping () async -> String) -> some View {
        Button {
            guard !busy else { return }
            Haptics.select()
            busy = true
            Task {
                let text = await work()
                report = report.isEmpty ? text : report + "\n" + text
                busy = false
            }
        } label: {
            HStack {
                Text(title)
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(Ink.accent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if busy { ProgressView().controlSize(.small) }
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
