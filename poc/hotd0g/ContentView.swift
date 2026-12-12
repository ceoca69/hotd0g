//
//  ContentView.swift
//  hotd0g
//
//  Created by Simon Münch on 7/24/26.
//

import SwiftUI

/// Captures the shim's logger block into an observable string for the UI.
final class Console: ObservableObject {
    @Published var output = ""

    func start() {
        hd_set_logger { [weak self] line in
            let text = line ?? ""
            DispatchQueue.main.async { self?.append(text) }
        }
    }

    func append(_ line: String) {
        output += line + "\n"
    }
}

struct ContentView: View {
    @StateObject private var console = Console()
    @State private var path = "/private/var/mobile/Media"
    @State private var connected = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Target Path") {
                    TextField("Target", text: $path)
                        .disableAutocorrection(true)
                        .textInputAutocapitalization(.never)
                }

                Section("Connect") {
                    Button("Connect to VoiceShortcuts.xpc") { connect() }
                }

                Section("Reach") {
                    // PhotosFileProvider traversal into the Containers tree — other apps' data.
                    Button("Reach app containers (other apps' data)") { reachContainers() }
                    // PhotosFileProvider traversal into the shared Media store.
                    Button("Reach via Photos (Media)") { reachPhotos() }
                        .disabled(path.isEmpty)
                    // LocalStorage fid=<inode> namespace (any path we can name an inode for).
                    Button("Reach via fid= (Library inode)") { reachFid() }
                        .disabled(path.isEmpty)
                }

                Section("Identity") {
                    Button("Show app identity (unentitled)") { showIdentity() }
                }

                Section("Log") {
                    ScrollViewReader { proxy in
                        ScrollView {
                            Text(console.output)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id("bottom")
                        }
                        .frame(height: 280)
                        .onChange(of: console.output) { _, _ in
                            withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                        }
                    }
                    Button("Clear") { console.output = "" }
                }
            }
            .navigationTitle("hotd0g")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { console.start() }
        }
    }

    // MARK: - actions

    func connect() {
        let r = asDict(hd_connect())
        connected = r.bool("ok")
        console.append("connect: ok=\(connected) control=\(r["control"] ?? "?")")
    }

    func reachPhotos() {
        if !connected { connect() }
        let grant = asDict(hd_photos_grant(path))
        report(route: "photos", grant: grant, resolvedKey: "url")
        exportReachedDirectory(route: "photos", grant: grant, resolvedKey: "url")
    }

    func reachFid() {
        if !connected { connect() }
        let grant = asDict(hd_fid_grant(path))
        report(route: "fid=", grant: grant, resolvedKey: "resolved")
        exportReachedDirectory(route: "fid", grant: grant, resolvedKey: "resolved")
    }

    func reachContainers() {
        if !connected { connect() }
        let grant = asDict(hd_photos_grant("/private/var/mobile/Containers/Data/Application"))
        report(route: "containers", grant: grant, resolvedKey: "url")
        exportReachedDirectory(route: "containers", grant: grant, resolvedKey: "url")
    }

    func showIdentity() {
        let r = asDict(hd_identity())
        console.append("identity: bundle=\(r["bundleID"] ?? "?") os=\(r["os"] ?? "?") build=\(r["build"] ?? "?") uid=\(r["uid"] ?? "?")")
    }

    // MARK: - Local export

    /// Copies the reached directory into this app's Documents folder.
    /// Symbolic links are deliberately skipped so an export cannot escape its root.
    private func exportReachedDirectory(route: String, grant: [AnyHashable: Any], resolvedKey: String) {
        guard grant.bool("ok"), let source = grant[resolvedKey] as? String, !source.isEmpty else { return }

        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let folderName = "\(route)-\(timestamp)"

        DispatchQueue.global(qos: .utility).async { [weak console] in
            do {
                let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let destination = documents.appendingPathComponent("ReachExports", isDirectory: true)
                    .appendingPathComponent(folderName, isDirectory: true)
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

                var copiedFiles = 0
                var copiedDirectories = 0
                var copiedBytes: UInt64 = 0
                var failures = 0
                try Self.copyReachedDirectory(source: source,
                                              destination: destination,
                                              copiedFiles: &copiedFiles,
                                              copiedDirectories: &copiedDirectories,
                                              copiedBytes: &copiedBytes,
                                              failures: &failures,
                                              depth: 0)

                DispatchQueue.main.async {
                    console?.append("[\(route)] export saved: Documents/ReachExports/\(folderName)")
                    console?.append("[\(route)] exported \(copiedFiles) files, \(copiedDirectories) folders, \(copiedBytes) bytes; failures=\(failures)")
                }
            } catch {
                DispatchQueue.main.async {
                    console?.append("[\(route)] export failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Recursively copies regular files in chunks using the shim's authorized read path.
    /// Symlinks and special files are skipped; a depth limit protects against pathological trees.
    private static func copyReachedDirectory(source: String,
                                             destination: URL,
                                             copiedFiles: inout Int,
                                             copiedDirectories: inout Int,
                                             copiedBytes: inout UInt64,
                                             failures: inout Int,
                                             depth: Int) throws {
        guard depth <= 64 else { failures += 1; return }
        let listing = asDict(hd_list(source))
        guard listing.bool("ok"), let entries = listing["entries"] as? [[AnyHashable: Any]] else {
            failures += 1
            return
        }

        for entry in entries {
            let name = entry.str("name")
            guard !name.isEmpty, name != ".", name != "..", !entry.bool("isLink") else { continue }
            let sourcePath = entry.str("path")
            guard !sourcePath.isEmpty else { failures += 1; continue }
            let target = destination.appendingPathComponent(name, isDirectory: entry.bool("isDir"))

            if entry.bool("isDir") {
                do {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                    copiedDirectories += 1
                    try copyReachedDirectory(source: sourcePath,
                                             destination: target,
                                             copiedFiles: &copiedFiles,
                                             copiedDirectories: &copiedDirectories,
                                             copiedBytes: &copiedBytes,
                                             failures: &failures,
                                             depth: depth + 1)
                } catch { failures += 1 }
            } else if entry.bool("isRegular") {
                do {
                    // A failed stat used to report size=0, causing readable files to
                    // be exported as empty files. Read in chunks until EOF instead;
                    // when metadata supplies a nonzero size, also verify completeness.
                    let expectedSize = (entry["size"] as? NSNumber)?.uint64Value ?? 0
                    guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
                        throw NSError(domain: "hotd0g.export", code: 2,
                                      userInfo: [NSLocalizedDescriptionKey: "Could not create destination file"])
                    }
                    let handle = try FileHandle(forWritingTo: target)
                    defer { try? handle.close() }
                    var offset: UInt64 = 0
                    while expectedSize == 0 || offset < expectedSize {
                        let amount = expectedSize > 0
                            ? min(UInt64(1024 * 1024), expectedSize - offset)
                            : UInt64(1024 * 1024)
                        let result = asDict(hd_read(sourcePath, offset, amount))
                        guard result.bool("ok"), let data = result["data"] as? Data else {
                            throw NSError(domain: "hotd0g.export", code: 1,
                                          userInfo: [NSLocalizedDescriptionKey: "Read failed at offset \(offset), errno=\(result["errnoValue"] ?? "?")"])
                        }
                        if data.isEmpty { break } // EOF; also handles zero-byte files.
                        try handle.write(contentsOf: data)
                        offset += UInt64(data.count)
                        copiedBytes += UInt64(data.count)
                        if expectedSize > 0 && offset >= expectedSize { break }
                        if UInt64(data.count) < amount { break } // short read at EOF.
                    }
                    if expectedSize > 0 && offset != expectedSize {
                        throw NSError(domain: "hotd0g.export", code: 3,
                                      userInfo: [NSLocalizedDescriptionKey: "Incomplete read: expected \(expectedSize), got \(offset) bytes"])
                    }
                    copiedFiles += 1
                } catch { failures += 1 }
            } else {
                // Unknown d_type plus unavailable stat: do not mislabel a directory
                // or special node as an empty regular file.
                failures += 1
            }
        }
    }

    /// Prove the reach: resolve the path, then list it, read one file, and show the
    /// write capability via access(W_OK) / the issued token class — never a destructive write.
    private func report(route: String, grant: [AnyHashable: Any], resolvedKey: String) {
        let ok = grant.bool("ok")
        let resolved = grant.str(resolvedKey)
        let tokenClass = grant["tokenClass"] as? String ?? "none"
        console.append("[\(route)] ok=\(ok) resolved=\(resolved.isEmpty ? "?" : resolved) token=\(tokenClass)")
        guard ok, !resolved.isEmpty else {
            console.append("[\(route)] not reached: \(grant["error"] ?? grant["detail"] ?? "?")")
            return
        }

        // Write capability WITHOUT writing: access(W_OK) + the sandbox-extension token class.
        let writable = asDict(hd_status(resolved)).bool("writable")
        console.append("[\(route)] W_OK=\(writable) (token class '\(tokenClass)') — write capability proven, nothing written")

        // List the reached container and read the head of the first regular file.
        let entries = asDict(hd_list(resolved))["entries"] as? [[AnyHashable: Any]] ?? []
        console.append("[\(route)] listed \(entries.count) entries")
        for e in entries {
            console.append("    \(e.bool("isDir") ? "d" : "-") \(e.str("name"))")
        }
        if let file = entries.first(where: { !$0.bool("isDir") }), !file.str("name").isEmpty {
            let name = file.str("name")
            let rd = asDict(hd_read(resolved + "/" + name, 0, 64))
            if rd.bool("ok"), let data = rd["data"] as? Data {
                console.append("[\(route)] read \(data.count) B from \(name): \(data.map { String(format: "%02x", $0) }.prefix(16).joined())")
            } else {
                console.append("[\(route)] read \(name) failed: errno=\(rd["errnoValue"] ?? "?")")
            }
        }
    }
}

/// Small helpers to read the shim's NSDictionary results without the repeated casting.
private func asDict(_ v: Any?) -> [AnyHashable: Any] { v as? [AnyHashable: Any] ?? [:] }

private extension Dictionary where Key == AnyHashable {
    func str(_ k: String) -> String { self[k] as? String ?? "" }
    func bool(_ k: String) -> Bool { self[k] as? Bool ?? false }
}
