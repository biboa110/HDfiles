//
//  HDPickerProbe.swift
//  HD Files — security-scope experiment on a user-picked resource
//
//  iOS has security-scoped access: the URL from UIDocumentPickerViewController
//  is scoped, a bookmark made from it carries an implicit scope, and access is
//  started/stopped explicitly. This runs the experiment on device, with the
//  same per-stage POSIX probe the folder comparison uses.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class HDPickerProbe: NSObject, ObservableObject, UIDocumentPickerDelegate {
    @Published var report = ""
    @Published var busy = false

    private var picked: URL?

    func present() {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder, .item], asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        root.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        picked = urls.first
        controller.dismiss(animated: true)
        Task { await run() }
    }

    private func run() async {
        guard let url = picked else { return }
        busy = true
        // A scope held by the picked-folder session would make "before access"
        // read as already granted; drop it so this test measures the picker's
        // own grant.
        HDPickedFolder.shared.release()
        var out = "picker: \(url.path)\n"

        // 1. before any access call
        out += "  before: \(probe(url.path))\n"

        // 2. while the scope is held
        let started = url.startAccessingSecurityScopedResource()
        out += "  startAccessing=\(started ? 1 : 0)\n"
        out += "  during: \(probe(url.path))\n"

        // 3. a bookmark made from a picker URL carries an implicit scope on iOS
        let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        out += "  bookmark=\(bookmark?.count ?? 0) bytes\n"

        // 5. real reads belong to NSFileCoordinator for provider-backed URLs,
        //    and must run while the scope is held: doing it after release was
        //    what produced NSCocoaError 257 on the device.
        if started {
            var coordinatorError: NSError?
            var entries = -1
            var names: [String] = []
            var readError: NSError?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { readURL in
                do {
                    names = try FileManager.default.contentsOfDirectory(atPath: readURL.path)
                    entries = names.count
                } catch {
                    readError = error as NSError
                }
            }
            out += "  coordinatorEntries=\(entries) coordinatorError=\(coordinatorError?.code ?? 0)\n"
            if let readError { out += "  coordinatorReadError=\(readError.domain) \(readError.code)\n" }
            if !names.isEmpty { out += "  children=\(names.prefix(12).joined(separator: ","))\n" }
        }

        // 4b. containment: the scope covers the picked subtree, not its parents
        let parent = (url.path as NSString).deletingLastPathComponent
        let grandparent = (parent as NSString).deletingLastPathComponent
        out += "  parent: \(probe(parent))\n"
        out += "  grandparent: \(probe(grandparent))\n"

        // 4c. write test inside the picked folder, then clean up
        if started {
            let probeFile = (url.path as NSString).appendingPathComponent(".hd-write-test")
            let created = FileManager.default.createFile(atPath: probeFile, contents: Data("ok".utf8))
            let writeFD = open(probeFile, O_WRONLY)
            let writeErrno = writeFD < 0 ? errno : 0
            if writeFD >= 0 { close(writeFD) }
            try? FileManager.default.removeItem(atPath: probeFile)
            out += "  writeCreate=\(created ? 1 : 0) writeOpenErrno=\(writeErrno)\n"
        }

        // 4. after releasing the scope
        if started { url.stopAccessingSecurityScopedResource() }
        out += "  afterRelease: \(probe(url.path))\n"

        // 5. resolve the bookmark explicitly, then access
        if let bookmark {
            var stale = false
            let resolved = try? URL(resolvingBookmarkData: bookmark,
                                    options: .withoutImplicitStartAccessing,
                                    relativeTo: nil, bookmarkDataIsStale: &stale)
            out += "  resolved=\(resolved?.path ?? "(nil)") stale=\(stale ? 1 : 0)\n"
            if let resolved {
                let again = resolved.startAccessingSecurityScopedResource()
                out += "  resolvedStartAccessing=\(again ? 1 : 0)\n"
                out += "  resolvedDuring: \(probe(resolved.path))\n"
                if again { resolved.stopAccessingSecurityScopedResource() }
                out += "  resolvedAfterRelease: \(probe(resolved.path))\n"
            }
        }

        if let bookmark {
            let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            if let base {
                let file = base.appendingPathComponent("hd-picker-bookmark.plist")
                let payload: [String: Any] = ["bookmark": bookmark, "path": url.path]
                (payload as NSDictionary).write(to: file, atomically: true)
            }
        }

        hd_log_line(out)
        await MainActor.run {
            report = out
            busy = false
        }
    }

    /// Resolves the bookmark saved by a previous run and repeats the probe —
    /// the cross-process half of the experiment.
    func restoreSaved() async {
        busy = true
        HDPickedFolder.shared.release()
        var out = "restart: "
        guard let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let payload = NSDictionary(contentsOf: base.appendingPathComponent("hd-picker-bookmark.plist")),
              let data = payload["bookmark"] as? Data,
              let savedPath = payload["path"] as? String else {
            out += "no saved bookmark\n"
            await MainActor.run { report = out; busy = false }
            return
        }
        out += savedPath + "\n"
        out += "  before: \(probe(savedPath))\n"
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withoutImplicitStartAccessing,
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else {
            out += "  resolve=failed\n"
            await MainActor.run { report = out; busy = false }
            return
        }
        out += "  resolved=\(url.path) stale=\(stale ? 1 : 0)\n"
        let started = url.startAccessingSecurityScopedResource()
        out += "  startAccessing=\(started ? 1 : 0)\n"
        out += "  during: \(probe(url.path))\n"
        if started { url.stopAccessingSecurityScopedResource() }
        out += "  afterRelease: \(probe(url.path))\n"
        hd_log_line(out)
        await MainActor.run { report = out; busy = false }
    }

    private func probe(_ path: String) -> String {
        var info = stat()
        let statResult = lstat(path, &info)
        let statErrno = statResult == 0 ? 0 : errno
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        let openErrno = fd < 0 ? errno : 0
        if fd >= 0 { close(fd) }
        let dir = opendir(path)
        let readdirErrno = dir == nil ? errno : 0
        if dir != nil { closedir(dir) }
        return "stat=\(statResult) statErrno=\(statErrno) open=\(fd) openErrno=\(openErrno) readdir=\(dir != nil) readdirErrno=\(readdirErrno)"
    }
}
