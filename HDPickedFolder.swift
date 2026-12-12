//
//  HDPickedFolder.swift
//  HD Files — a folder the user picked, with its security scope held
//
//  Supported channel: the user selects a folder, the app holds
//  startAccessingSecurityScopedResource for the session, and plain POSIX calls
//  work inside that subtree. Parents stay refused: the scope is the picked
//  folder, not the tree above it.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class HDPickedFolder {
    static let shared = HDPickedFolder()

    private let lock = NSLock()
    private var url: URL?
    private var accessing = false
    private var activePath: String?

    private init() {}

    func adopt(_ url: URL) {
        release()
        let started = url.startAccessingSecurityScopedResource()
        lock.lock()
        self.url = url
        accessing = started
        activePath = started ? url.path : nil
        lock.unlock()
        hd_log_line("picked: \(url.path) scope=\(started ? 1 : 0)")
    }

    func release() {
        lock.lock()
        let url = self.url
        let wasAccessing = accessing
        self.url = nil
        accessing = false
        activePath = nil
        lock.unlock()
        if wasAccessing, let url { url.stopAccessingSecurityScopedResource() }
    }

    /// Readable from any thread: the scope only changes on the main actor.
    func covers(_ path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let base = activePath else { return false }
        return path == base || path.hasPrefix(base + "/")
    }
}

/// The picker lives in its own object so the scope holder stays free of
/// UIKit protocol isolation.
final class HDFolderPicker: NSObject, UIDocumentPickerDelegate {
    private static var inFlight: HDFolderPicker?
    private var onPick: ((URL) -> Void)?

    static func present(onPick: @escaping (URL) -> Void) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        let helper = HDFolderPicker()
        helper.onPick = onPick
        inFlight = helper
        picker.delegate = helper
        picker.allowsMultipleSelection = false
        root.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        controller.dismiss(animated: true)
        let url = urls.first
        let callback = onPick
        onPick = nil
        HDFolderPicker.inFlight = nil
        if let url { callback?(url) }
    }
}
