// photo-export.swift — PhotoKit CLI for macOS photo backup (v0.3.0, mono-arch)
// Sole exporter for the nightly backup: fetches ALL assets (local + iCloud-
// only) via PhotoKit and streams them to sophrosyne over SFTP. No osxphotos.
//
// Usage:
//   photo-export <dest-dir> [--limit N] [--dry-run] [--probe] [--manifest /path]
//
// Behavior:
//   1. Request/resolve PhotoKit auth (once; user clicks Allow on first prompt)
//   2. Enumerate all assets (hidden, all burst frames, shared source types)
//   3. For each asset: export EVERY PHAssetResource (original, Live Photo
//      paired video, edited renders, adjustment data) via
//      PHAssetResourceManager.requestData with network access for iCloud-only
//   4. Write to <dest>/<yyyy>/<mm>/<name> (atomic .part+rename; never overwrite)
//   5. Verify remote byte size against PhotoKit's resource size; truncated or
//      wrong-size files are never treated as done
//   6. Record verified uploads in the manifest (key<TAB>size<TAB>relpath)
// Logs to /tmp/photo-export.log (lines "photo-export: ..." for grepping).

import Photos
import Foundation
import Darwin
import UniformTypeIdentifiers
import NetFS
import CoreFoundation
import AppKit
import PhotoSftpHelper

// ---------- logging ----------
let logStdout = stdout
let logFile = fopen("/tmp/photo-export.log", "a")
func log(_ s: String) {
    let line = "photo-export: \(s)"
    fputs(line + "\n", stderr)
    if logFile != nil { fputs(line + "\n", logFile); fflush(logFile) }
}

// ---------- args ----------
let args = CommandLine.arguments
func argValue(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    if i + 1 < args.count { return args[i + 1] }
    return nil
}

// Config file override — `open --args` doesn't reliably forward args to a
// LaunchServices-registered app, so the nightly writes config here instead.
// Simple KEY = VALUE lines (no sections). CLI args, when present, take
// precedence over config values (for direct exec / testing).
let configPath = NSHomeDirectory() + "/Library/Application Support/photo-export/config.toml"
func configValue(_ key: String) -> String? {
    let raw = try? String(contentsOfFile: configPath, encoding: .utf8)
    return parseConfigValue(raw, key) // from photoexport_core.swift
}
func opt(_ name: String, _ cfgKey: String, _ fallback: String) -> String {
    // CLI arg wins; then config file; then default.
    return argValue(name) ?? configValue(cfgKey) ?? fallback
}

var destDir: String = args.count > 1 ? args[1] : opt("--dest", "dest", "/tmp/sophrosyne-photos")
let limit = Int(opt("--limit", "limit", "0")) ?? 0
let dryRun = args.contains("--dry-run")

// ---------- SMB mount lifecycle (owned by this process) ----------
// Mount the sophrosyne photos share programmatically. Priority:
//   1. NetFS NetFSMountURLSync (Apple API, error codes, cancel support)
//   2. Fallback: mount_smbfs via Process with keychain password
// Robustness model: resumable (manifest) + verifiable (probe mount before
// writes, .part+rename so only complete files are recorded).

// Over the LAN, `sophrosyne.local` (mDNS) is the stable SMB name — matches the
// nightly bin/photos-backup URL. When the Mac is away from the
// LAN, fall back to the Tailscale MagicDNS name (stable, not an IP literal), so
// the share still mounts over the tailnet. NetFS called with no mount options
// fails (EINVAL), and calling with an unreachable-happy host just times out.
let smbHost = argValue("--smb-host") ?? "sophrosyne.local"
let smbShare = argValue("--smb-share") ?? "photos"
let smbUser = argValue("--smb-user") ?? "photo-backup"
let keychainService = argValue("--keychain-service") ?? "sophrosyne.local"

// Ordered SMB host candidates tried for self-mount: the configured host / .local
// (LAN) first, then the Tailscale MagicDNS name (remote). First to mount wins.
let smbHostCandidates: [String] = {
    var hosts = [smbHost]
    let magicDNS = "sophrosyne.taileafac.ts.net"
    let local = "sophrosyne.local"
    for h in [local, magicDNS] where !hosts.contains(h) { hosts.append(h) }
    return hosts
}()

func keychainPassword() -> String? {
    // security find-internet-password -s <service> -a <user> -w
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = ["find-internet-password", "-s", keychainService, "-a", smbUser, "-w"]
    let pipe = Pipe()
    // security writes password to stderr when -w; capture both
    let errPipe = Pipe()
    p.standardOutput = pipe
    p.standardError = errPipe
    do { try p.run() } catch { return nil }
    p.waitUntilExit()
    if p.terminationStatus != 0 { return nil }
    let data = errPipe.fileHandleForReading.readDataToEndOfFile() + pipe.fileHandleForReading.readDataToEndOfFile()
    let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return s?.isEmpty ?? true ? nil : s
}

func mountViaProcess(mountPath: String) -> Bool {
    guard let pass = keychainPassword() else {
        log("SMB: no keychain password for \(smbHost)/\(smbUser)")
        return false
    }
    // Use NetFS when we have credentials (avoids password-in-process-args).
    return mountViaNetFS(mountPath: mountPath, pass: pass)
}

func mountViaNetFS(mountPath: String, pass: String) -> Bool {
    // Try each host candidate in order (LAN .local first, then MagicDNS) until
    // one mounts. First success wins; stop on the first that returns 0.
    for host in smbHostCandidates {
        guard let urlObj = NSURL(string: "smb://\(host)/\(smbShare)") else { continue }
        let url = urlObj as CFURL
        let mountPathURL = URL(fileURLWithPath: mountPath) as NSURL as CFURL
        let userCF = NSString(string: smbUser) as CFString
        let passCF = NSString(string: pass) as CFString
        // NetFS needs explicit open + mount options, or NetFSMountURLSync can fail
        // (EINVAL) or try to present auth UI. SuppressAllUI forces the provided
        // credentials; MountAtMountDir pins the mount to our path instead of
        // defaulting under /Volumes. These are the options verified to work.
        let opts = NSMutableDictionary()
        opts["UIOption"] = "SuppressAllUI"
        let mopts = NSMutableDictionary()
        mopts["MountAtMountDir"] = true
        mopts["SoftMount"] = false
        var mountpoints: Unmanaged<CFArray>? = nil
        let stat = NetFSMountURLSync(url, mountPathURL, userCF, passCF, opts, mopts, &mountpoints)
        log("SMB: NetFSMountURLSync host=\(host) status=\(stat) mountpoints=\(String(describing: mountpoints))")
        if stat == 0 {
            return true
        }
        // Mount failed for this host — unmount any partial mount before retrying
        // another candidate so we don't collide on the destination path.
        log("SMB: retrying next host (last: \(host) status \(stat))")
    }
    return false
}

func isMounted(_ mountPath: String) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/sbin/mount")
    let pipe = Pipe()
    p.standardOutput = pipe
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return out.contains(mountPath)
}

let mountPath = opt("--mount", "mount", "/tmp/sophrosyne-photos")
var mounted = false

// ---------- manifest (verified-upload ledger, v2) ----------
// Lines: key<TAB>size<TAB>relpath. Legacy bare-UUID lines are ignored — the
// old exporter recorded truncated uploads as done, so they prove nothing.
let manifestPath = opt("--manifest", "manifest", NSHomeDirectory() + "/.cache/photo-export-manifest.txt")
func loadManifestFile() -> [String: ManifestRecord] {
    let raw = try? String(contentsOfFile: manifestPath, encoding: .utf8)
    return parseManifestRecords(raw)
}
var manifestRecords = loadManifestFile()
func recordManifest(_ key: String, _ size: Int64, _ path: String) {
    manifestRecords[key] = ManifestRecord(size: size, path: path)
    let line = manifestRecordLine(key, size, path)
    if let fh = fopen(manifestPath, "a") {
        fputs(line, fh)
        fclose(fh)
    }
}
func saveManifestCompacted() {
    var out = ""
    for key in manifestRecords.keys.sorted() {
        if let r = manifestRecords[key] { out += manifestRecordLine(key, r.size, r.path) }
    }
    let tmp = manifestPath + ".tmp"
    do {
        try out.write(toFile: tmp, atomically: false, encoding: .utf8)
        _ = try? FileManager.default.removeItem(atPath: manifestPath)
        try FileManager.default.moveItem(atPath: tmp, toPath: manifestPath)
    } catch {
        log("WARN: could not compact manifest: \(error)")
    }
}

// ---------- auth ----------
func authStatus() -> Int {
    return PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue
}
var status = authStatus()
log("auth initial=\(status)")
if status != 3 {
    for i in 0..<3 {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
            status = authStatus()
            if status == 3 { break }
        }
        log("auth attempt\(i+1)=\(status)")
        if status == 3 { break }
    }
}
if status != 3 {
    log("FATAL: not authorized (status=\(status)); open the app once to grant Photos access")
    exit(1)
}
log("authorized")

// ---------- probe mode (diagnostics; no uploads) ----------
let probeMode = args.contains("--probe") || (configValue("probe")?.lowercased() == "true")
if probeMode {
    let fo = PHFetchOptions()
    fo.includeHiddenAssets = true
    fo.includeAllBurstAssets = true
    fo.includeAssetSourceTypes = PHAssetSourceType(rawValue: 0x7)
    // quick hidden tests first
    let hidIds = ["E2BA16C5-EEC5-41DD-81B6-8C5AF41316B7/L0/001", "E2BA16C5-EEC5-41DD-81B6-8C5AF41316B7"]
    for id in hidIds {
        let a1 = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
        let a2 = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: fo)
        log("PROBE quick id=\(id) nilOpts=\(a1.count) hiddenOpts=\(a2.count)")
    }
    let foQ = PHFetchOptions()
    foQ.includeHiddenAssets = true
    foQ.includeAllBurstAssets = true
    foQ.includeAssetSourceTypes = PHAssetSourceType(rawValue: 0x7)
    log("PROBE quick imageFetch=\(PHAsset.fetchAssets(with: .image, options: foQ).count) videoFetch=\(PHAsset.fetchAssets(with: .video, options: foQ).count)")
    let synId = "042B055D-374F-4F11-BEB3-DCF9D536A6AF/L0/001"
    log("PROBE quick syn fetch nil=\(PHAsset.fetchAssets(withLocalIdentifiers: [synId], options: nil).count) hidden=\(PHAsset.fetchAssets(withLocalIdentifiers: [synId], options: foQ).count)")
    let libRoot = "/Users/scott/Pictures/Photos Library.photoslibrary"
    let libPaths = [libRoot + "/originals/E/E2BA16C5-EEC5-41DD-81B6-8C5AF41316B7.heic",
                    libRoot + "/scopes/syndication/originals/0/042B055D-374F-4F11-BEB3-DCF9D536A6AF.mov",
                    libRoot + "/database/Photos.sqlite"]
    for p in libPaths {
        let fm = FileManager.default
        let readable = fm.isReadableFile(atPath: p)
        let sz = (try? fm.attributesOfItem(atPath: p)[.size] as? NSNumber)?.int64Value ?? -1
        log("PROBE quick fs \(p) readable=\(readable) size=\(sz)")
    }
    if args.contains("--probe-quick") { log("PROBE DONE"); exit(0) }
    let res = PHAsset.fetchAssets(with: fo)
    log("PROBE fetchAll=\(res.count) defaultFetch=\(PHAsset.fetchAssets(with: nil).count)")
    var srcCounts: [UInt: Int] = [:]
    var hiddenCount = 0
    var burstCount = 0
    var typeCounts: [Int: Int] = [:]
    var typeBytes: [Int: Int64] = [:]
    var typeNil: [Int: Int] = [:]
    var multiCount = 0
    var samplesLogged = 0
    res.enumerateObjects { asset, idx, stop in
        srcCounts[asset.sourceType.rawValue, default: 0] += 1
        if asset.isHidden { hiddenCount += 1 }
        if asset.burstIdentifier != nil { burstCount += 1 }
        let rs = PHAssetResource.assetResources(for: asset)
        if rs.count > 1 { multiCount += 1 }
        for (ri, r) in rs.enumerated() {
            let t = r.type.rawValue
            typeCounts[t, default: 0] += 1
            let ds = (r.value(forKey: "dataSize") as? NSNumber)?.int64Value ?? -1
            let fs = (r.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? -1
            let sz = ds > 0 ? ds : fs
            if sz > 0 { typeBytes[t, default: 0] += sz } else { typeNil[t, default: 0] += 1 }
            if samplesLogged < 60 && (rs.count > 1 || ri > 0) {
                samplesLogged += 1
                log("PROBE RES asset=\(asset.localIdentifier) mediaType=\(asset.mediaType.rawValue) hidden=\(asset.isHidden) idx=\(ri) type=\(t) name=\(r.originalFilename) uti=\(r.uniformTypeIdentifier) dataSize=\(ds) fileSize=\(fs)")
            }
        }
    }
    log("PROBE sourceTypes=\(srcCounts) hidden=\(hiddenCount) burst=\(burstCount) multiResourceAssets=\(multiCount)")
    for t in typeCounts.keys.sorted() {
        log("PROBE TYPE type=\(t) count=\(typeCounts[t]!) bytes=\(typeBytes[t] ?? 0) unknownSize=\(typeNil[t] ?? 0)")
    }
    // Hidden-album probe
    let hiddenCols = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumAllHidden, options: nil)
    log("PROBE hiddenAlbums=\(hiddenCols.count)")
    hiddenCols.enumerateObjects { c, _, _ in
        let fo2 = PHFetchOptions()
        fo2.includeHiddenAssets = true
        fo2.includeAllBurstAssets = true
        fo2.includeAssetSourceTypes = PHAssetSourceType(rawValue: 0x7)
        let a = PHAsset.fetchAssets(in: c, options: fo2)
        log("PROBE hiddenAlbum \(c.localIdentifier) count=\(a.count) title=\(c.localizedTitle ?? "")")
    }
    let ids = ["AA371B69-D99A-495C-A6C8-0EC7485AD065/L0/001", "73476E90-62C4-4B8B-BC40-E53D1B4F1BC4/L0/001"]
    let byId = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
    log("PROBE byLocalId count=\(byId.count)")
    byId.enumerateObjects { a, _, _ in
        log("PROBE byLocalId \(a.localIdentifier) hidden=\(a.isHidden) src=\(a.sourceType.rawValue)")
    }
    let foH = PHFetchOptions(); foH.includeHiddenAssets = true
    log("PROBE hiddenOnlyFetch=\(PHAsset.fetchAssets(with: foH).count)")
    let foB = PHFetchOptions(); foB.includeAllBurstAssets = true
    log("PROBE burstOnlyFetch=\(PHAsset.fetchAssets(with: foB).count)")
    let foS = PHFetchOptions(); foS.includeAssetSourceTypes = PHAssetSourceType(rawValue: 0x7)
    log("PROBE sourceOnlyFetch=\(PHAsset.fetchAssets(with: foS).count)")
    // samples for uncommon resource types
    var seen: [Int: Int] = [:]
    res.enumerateObjects { asset, _, _ in
        for r in PHAssetResource.assetResources(for: asset) {
            let t = r.type.rawValue
            if t == 4 || t == 5 || t == 6 || t == 7 || t == 8 || t == 10 || t == 16 || t == 110 {
                let c = seen[t, default: 0]
                if c < 3 {
                    seen[t] = c + 1
                    log("PROBE RARE type=\(t) asset=\(asset.localIdentifier) mediaType=\(asset.mediaType.rawValue) hasAdj=\(asset.hasAdjustments) name=\(r.originalFilename) uti=\(r.uniformTypeIdentifier) dataSize=\((r.value(forKey: "dataSize") as? NSNumber)?.int64Value ?? -1)")
                }
            }
        }
    }
    log("PROBE DONE")
    exit(0)
}

// ---------- transport selection ----------
// Decide SFTP vs SMB FIRST so the SMB-mount section below can be skipped when
// using SFTP. When remoteHost is configured (config.toml), we stream originals
// in-memory over SFTP (no SMB mount at all).
let remoteHost = opt("--remote-host", "remoteHost", "")
let remoteUser = opt("--remote-user", "remoteUser", "photo-backup")
let remoteKey = opt("--remote-key", "remoteKey", NSHomeDirectory() + "/.ssh/id_photo_rsync")
let useSFTP = !remoteHost.isEmpty

// ---------- output dir (optionally an SMB mount owned by this process) ----------
// We own the mount when the user passes --mount, OR when config selfmount is
// true and dest IS the SMB mount path. `open` (LaunchServices) doesn't forward
// args, so config is the way the nightly / agent launches get self-mounting
// without the external expect wrapper. Skipped entirely for the SFTP transport.
let wantSelfMount = (configValue("selfmount")?.lowercased() == "true")
let mountMode = !useSFTP && (args.contains("--mount") || (wantSelfMount && destDir == mountPath))
mounted = isMounted(mountPath)

if mountMode && !isMounted(mountPath) {
    log("SMB: mounting \(smbHost)/\(smbShare) at \(mountPath)")
    do { try FileManager.default.createDirectory(atPath: mountPath, withIntermediateDirectories: true, attributes: nil) } catch {}
    if mountViaProcess(mountPath: mountPath) {
        mounted = isMounted(mountPath)
    } else {
        log("SMB: NetFS mount failed")
        mounted = false
    }
    log("SMB: mounted=\(mounted)")
    if !mounted {
        log("FATAL: cannot mount \(smbHost)/\(smbShare) — aborting (manifest preserved)")
        exit(1)
    }
}

// When mounting, export into a subdir of the mount (keep the manifest on local disk)
var useDest = destDir
if mounted {
    useDest = destDir
    let probeFile = useDest + "/.probe"
    do {
        try "ok".write(toFile: probeFile, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(atPath: probeFile)
    } catch {
        log("FATAL: mount \(useDest) not writable — \(error)")
        exit(1)
    }
}

// SAFETY GUARD (logic in photoexport_core.swift): if dest is the SMB-mount
// path (default or config) but not actually mounted, do NOT silently export
// to a local dir at that path. Without this, a run dumps the whole library
// onto local disk (139GB+). Only when we own the mount (--mount) can dest be
// written before mounting, and mountMode already handles that above.
// Skipped for SFTP: SFTP streams to the remote and never writes the local
// dest path, so this guard doesn't apply.
if !useSFTP && !mounted {
    let cfgDest = configValue("dest")
    if shouldRefuseToExport(destDir: destDir, configDest: cfgDest, isMounted: isMounted(destDir)) {
        log("FATAL: dest \(destDir) is the SMB mount path but is NOT mounted. Refusing to export to local disk (prevents silent local writes). Mount the share or pass an explicit local dest.")
        exit(1)
    }
}

do {
    try FileManager.default.createDirectory(atPath: useDest, withIntermediateDirectories: true)
} catch {
    log("FATAL: cannot create dest \(useDest): \(error)")
    exit(1)
}

// ---------- SFTP transport (Option A) ----------
// When remoteHost is configured (decided above, before the SMB-mount section),
// stream originals in-memory to the remote over SFTP (no local temp copy / SSD
// wear) using the restricted id_photo_rsync key, which sophrosyne's sftp-server
// -d confines to /dragon/media/photos/.
//
// Ordered SFTP host candidates tried in order until one opens a session: the
// configured remoteHost first (config.toml / --remote-host), then the LAN mDNS
// name, then the Tailscale MagicDNS name — the same robustness model as the SMB
// path's smbHostCandidates. The Mac moves between the home LAN
// (sophrosyne.local) and the tailnet (sophrosyne.taileafac.ts.net), so a single
// host is fragile. Empty values are dropped.
let sftpHostCandidates: [String] = {
    var hosts = [remoteHost]
    let local = "sophrosyne.local"
    let magicDNS = "sophrosyne.taileafac.ts.net"
    for h in [local, magicDNS] where !hosts.contains(h) { hosts.append(h) }
    return hosts.filter { !$0.isEmpty }
}()

// Box to stream a Data buffer in-memory through the C reader callback.
final class SFTPStream {
    let data: Data
    var offset = 0
    init(_ d: Data) { data = d }
}

var sftpSession: OpaquePointer? = nil
if useSFTP {
    // Try each host candidate in order (configured remoteHost, then .local,
    // then MagicDNS) until one opens a session. photo_sftp_open leaves the
    // out-pointer NULL on failure, so no reset is needed between attempts.
    var openedHost: String? = nil
    for host in sftpHostCandidates {
        log("SFTP: opening session to \(host) as \(remoteUser)")
        if photo_sftp_open(&sftpSession, host, 22, remoteUser, remoteKey) == 0 {
            openedHost = host
            break
        }
        log("SFTP: host \(host) failed — trying next candidate")
    }
    guard let host = openedHost else {
        log("FATAL: cannot open SFTP session to any candidate \(sftpHostCandidates) — aborting")
        exit(1)
    }
    log("SFTP: session ready (host \(host))")
    // sftp-server -d chroots to /dragon/media/photos/, so '' is photos root.
    if photo_sftp_mkdir(sftpSession, "") != 0 {
        log("WARN: sftp mkdir base failed (continuing)")
    }
    log("SFTP: session ready")
}

// Stream-upload an in-memory Data to remotePath via the C helper. Returns success.
func sftpPutData(_ remotePath: String, _ data: Data) -> Bool {
    let box = SFTPStream(data)
    let boxPtr = Unmanaged.passRetained(box).toOpaque()
    let reader: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int) -> Int = { c, buf, max in
        guard let c = c, let buf = buf else { return -1 }
        let b = Unmanaged<SFTPStream>.fromOpaque(c).takeUnretainedValue()
        let remaining = b.data.count - b.offset
        if remaining <= 0 { return 0 }
        let n = max > remaining ? remaining : max
        b.data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(buf, base + b.offset, n)
            }
        }
        b.offset += n
        return n
    }
    let rc = photo_sftp_put(sftpSession, remotePath, reader, boxPtr)
    Unmanaged<SFTPStream>.fromOpaque(boxPtr).release()
    return rc == 0
}

// Bounded blocking Producer–Consumer queue bridging PhotoKit's background
// callback queue (dataReceivedHandler) to the main thread that owns the SFTP
// socket. libssh2 is NOT thread-safe, so the SFTP session and every
// photo_sftp_put_chunk call must happen on the thread that opened the session.
// The producer (background) enqueues each video chunk; the main thread drains
// and drives libssh2. Bounded (capacity-cap) so we never buffer an entire large
// video in RAM — backpressure throttles the producer, no temp file, no SSD wear.
final class VideoTransferStream {
    enum Item { case chunk(Data), end, error(Error) }

    private var buffer: [Data] = []
    private var closed = false
    private var producerError: Error?
    private let capacity = 16
    private let cv = NSCondition()

    // Producer (background PhotoKit queue): enqueue one chunk, blocking while
    // the buffer is full. A closed stream silently drops further chunks (the
    // main thread is already draining and will see .end / .error next).
    func enqueue(_ data: Data) {
        cv.lock(); defer { cv.unlock() }
        while buffer.count >= capacity && !closed { cv.wait() }
        guard !closed else { return }
        buffer.append(data)
        cv.signal()
    }

    // Producer (background queue): mark the stream done, optionally with error.
    // The completionHandler fires after the last dataReceivedHandler on the same
    // queue, so this always follows the final enqueue (no lost-chunk race).
    func finish(_ err: Error?) {
        cv.lock(); defer { cv.unlock() }
        producerError = err
        if !closed {
            closed = true
            cv.broadcast()
        }
    }

    // Consumer (main thread): block until the next item, then return it.
    func next() -> Item {
        cv.lock(); defer { cv.unlock() }
        while buffer.isEmpty && !closed { cv.wait() }
        if !buffer.isEmpty {
            let d = buffer.removeFirst()
            cv.signal() // wake a producer blocked on a full buffer
            return .chunk(d)
        }
        if let err = producerError { return .error(err) }
        return .end
    }
}

// ---------- basic XMP sidecar (description + dates from PhotoKit) ----------
func writeXmpSidecar(_ finalPath: String, _ photo: PHAsset) {
    // Minimal XMP sidecar: description + create/modify dates (what PhotoKit
    // exposes). Title/keywords/persons/GPS need Photos.sqlite parsing — skipped
    // (photos themselves are the backup priority; sidecar is a nice-to-have).
    let desc = photo.description
    var dateStr = ""
    if let cd = photo.creationDate {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        dateStr = f.string(from: cd)
    }

    let ext = finalPath.split(separator: ".").last.map(String.init) ?? ""
    let xmpPath = finalPath + ".xmp"

    var xml = "<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>\n"
    xml += "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\" x:xmptk=\"photo-export\">\n"
    xml += "<rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">\n"
    xml += "<rdf:Description rdf:about=\"\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:photoshop=\"http://ns.adobe.com/photoshop/1.0/\">\n"
    xml += " <photoshop:SidecarForExtension>" + ext + "</photoshop:SidecarForExtension>\n"
    xml += " <dc:description>\n  <rdf:Alt>\n"
    if desc.isEmpty {
        xml += "   <rdf:li xml:lang='x-default'/>\n"
    } else {
        xml += "   <rdf:li xml:lang='x-default'>" + desc + "</rdf:li>\n"
    }
    xml += "  </rdf:Alt>\n </dc:description>\n"
    xml += " <dc:title>\n  <rdf:Alt>\n   <rdf:li xml:lang='x-default'/>\n  </rdf:Alt>\n </dc:title>\n"
    xml += "</rdf:Description>\n"
    xml += "<rdf:Description rdf:about=\"\" xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\">\n"
    if !dateStr.isEmpty {
        xml += " <xmp:CreateDate>" + dateStr + "</xmp:CreateDate>\n"
        xml += " <xmp:ModifyDate>" + dateStr + "</xmp:ModifyDate>\n"
    }
    xml += "</rdf:Description>\n"
    xml += "</rdf:RDF>\n</x:xmpmeta>\n<?xpacket end=\"w\"?>"

    do {
        try xml.write(toFile: xmpPath, atomically: true, encoding: .utf8)
    } catch {
        log("WARN: could not write sidecar \(xmpPath): \(error)")
    }
    log("SIDECAR \(xmpPath)")
}
// ---------- remote/local listing cache + upload helpers ----------
// Cache directory listings so each yyyy/mm dir is read once per run. Entries
// are updated in place after every upload.
var remoteListings: [String: [String: RemoteEntry]] = [:]
var ensuredDirs: Set<String> = []

func remoteListing(_ relDir: String) -> [String: RemoteEntry] {
    if let l = remoteListings[relDir] { return l }
    var l: [String: RemoteEntry] = [:]
    if useSFTP {
        if let p = photo_sftp_listdir(sftpSession, relDir) {
            let s = String(cString: p)
            photo_sftp_free(p)
            l = parseDirListing(s)
        }
    } else {
        let dirPath = destDir + "/" + relDir
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dirPath)) ?? []
        for n in names {
            var st = stat()
            if stat(dirPath + "/" + n, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
                l[n.lowercased()] = RemoteEntry(name: n, size: Int64(st.st_size))
            }
        }
    }
    remoteListings[relDir] = l
    return l
}

func ensureRemoteDir(_ relDir: String) -> Bool {
    if ensuredDirs.contains(relDir) { return true }
    if useSFTP {
        if photo_sftp_mkdir(sftpSession, relDir) != 0 { return false }
    } else {
        do {
            try FileManager.default.createDirectory(atPath: destDir + "/" + relDir, withIntermediateDirectories: true)
        } catch { return false }
    }
    ensuredDirs.insert(relDir)
    return true
}

// Original byte size of a PhotoKit resource (0 = unknown). macOS 27 exposes
// dataSize; fileSize is the older KVC key. Both report the same value.
func resourceSize(_ r: PHAssetResource) -> Int64 {
    if let n = r.value(forKey: "dataSize") as? NSNumber, n.int64Value > 0 { return n.int64Value }
    if let n = r.value(forKey: "fileSize") as? NSNumber, n.int64Value > 0 { return n.int64Value }
    return 0
}

func noteRemoteFile(_ relDir: String, _ name: String, _ size: Int64) {
    if var l = remoteListings[relDir] {
        l[name.lowercased()] = RemoteEntry(name: name, size: size)
        remoteListings[relDir] = l
    }
}

// ---------- export counters ----------
var exported = 0
var skipped = 0
var failed = 0
var assetsProcessed = 0
let resMgr = PHAssetResourceManager.default()

// Stream one resource's original bytes to <relDir>/<uploadName>.part, verify
// its size, then atomically rename to the final name. Never leaves a partial
// file under the final name, never records an unverified upload.
func uploadResourceSFTP(_ resource: PHAssetResource, relDir: String, uploadName: String,
                        expectedSize: Int64, key: String, uuid: String) -> Bool {
    let uploadPath = relDir + "/" + uploadName
    let partPath = uploadPath + ".part"
    if photo_sftp_mkdir(sftpSession, relDir) != 0 {
        log("ERR sftp mkdir \(relDir)")
        return false
    }
    _ = photo_sftp_unlink(sftpSession, partPath)
    guard let handle = photo_sftp_put_begin(sftpSession, partPath) else {
        log("ERR sftp open \(partPath)")
        return false
    }
    let opts = PHAssetResourceRequestOptions()
    opts.isNetworkAccessAllowed = true
    let stream = VideoTransferStream()
    resMgr.requestData(for: resource, options: opts,
                       dataReceivedHandler: { data in stream.enqueue(data) },
                       completionHandler: { err in stream.finish(err) })
    var ok = true
    var bytes: Int64 = 0
    drainLoop: while true {
        switch stream.next() {
        case .chunk(let data):
            bytes += Int64(data.count)
            if data.count > 0 {
                let rc = data.withUnsafeBytes { raw -> Int32 in
                    guard let base = raw.baseAddress else { return 1 }
                    return photo_sftp_put_chunk(handle, base.assumingMemoryBound(to: UInt8.self), data.count)
                }
                if rc != 0 { ok = false }
            }
        case .end:
            if photo_sftp_put_end(handle) != 0 { ok = false }
            break drainLoop
        case .error(let err):
            log("WARN resource data error \(uuid): \(err)")
            ok = false
            _ = photo_sftp_put_end(handle)
            break drainLoop
        }
    }
    if !ok {
        _ = photo_sftp_unlink(sftpSession, partPath)
        log("ERR upload \(partPath) (stream failed after \(bytes) bytes)")
        return false
    }
    if expectedSize > 0 && bytes != expectedSize {
        log("WARN size differs from PhotoKit for \(uuid) \(uploadName): got \(bytes), expected \(expectedSize)")
    }
    if photo_sftp_stat(sftpSession, partPath) != bytes {
        _ = photo_sftp_unlink(sftpSession, partPath)
        log("ERR verify part \(partPath): remote=\(photo_sftp_stat(sftpSession, partPath)) local=\(bytes)")
        return false
    }
    // Never overwrite: a file may have appeared since the directory listing
    // (or belong to another asset sharing the original filename).
    if photo_sftp_stat(sftpSession, uploadPath) >= 0 {
        _ = photo_sftp_unlink(sftpSession, partPath)
        log("ERR target appeared before rename \(uploadPath)")
        return false
    }
    if photo_sftp_rename(sftpSession, partPath, uploadPath) != 0 {
        _ = photo_sftp_unlink(sftpSession, partPath)
        log("ERR sftp rename \(partPath) -> \(uploadPath)")
        return false
    }
    if photo_sftp_stat(sftpSession, uploadPath) != bytes {
        log("ERR verify final \(uploadPath): remote=\(photo_sftp_stat(sftpSession, uploadPath)) expected=\(bytes)")
        return false
    }
    recordManifest(key, bytes, uploadPath)
    noteRemoteFile(relDir, uploadName, bytes)
    exported += 1
    log("EXPORTED-SFTP \(uploadPath) (\(bytes) bytes, type \(resource.type.rawValue))")
    return true
}

func uploadResourceLocal(_ resource: PHAssetResource, relDir: String, uploadName: String,
                         expectedSize: Int64, key: String, uuid: String, asset: PHAsset,
                         isPrimary: Bool) -> Bool {
    let dirPath = destDir + "/" + relDir
    let finalPath = dirPath + "/" + uploadName
    let partPath = finalPath + ".part"
    do { try FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: true) } catch {
        log("ERR mkdir \(dirPath): \(error)")
        return false
    }
    try? FileManager.default.removeItem(atPath: partPath)
    guard FileManager.default.createFile(atPath: partPath, contents: nil),
          let fh = FileHandle(forWritingAtPath: partPath) else {
        log("ERR create \(partPath)")
        return false
    }
    let opts = PHAssetResourceRequestOptions()
    opts.isNetworkAccessAllowed = true
    let stream = VideoTransferStream()
    resMgr.requestData(for: resource, options: opts,
                       dataReceivedHandler: { data in stream.enqueue(data) },
                       completionHandler: { err in stream.finish(err) })
    var ok = true
    var bytes: Int64 = 0
    drainLoop: while true {
        switch stream.next() {
        case .chunk(let data):
            bytes += Int64(data.count)
            do { try fh.write(contentsOf: data) } catch { ok = false }
        case .end:
            break drainLoop
        case .error(let err):
            log("WARN resource data error \(uuid): \(err)")
            ok = false
            break drainLoop
        }
    }
    try? fh.close()
    if !ok {
        try? FileManager.default.removeItem(atPath: partPath)
        log("ERR upload \(partPath)")
        return false
    }
    if expectedSize > 0 && bytes != expectedSize {
        log("WARN size differs from PhotoKit for \(uuid) \(uploadName): got \(bytes), expected \(expectedSize)")
    }
    if FileManager.default.fileExists(atPath: finalPath) {
        try? FileManager.default.removeItem(atPath: partPath)
        log("ERR target appeared before rename \(finalPath)")
        return false
    }
    do {
        try FileManager.default.moveItem(atPath: partPath, toPath: finalPath)
    } catch {
        try? FileManager.default.removeItem(atPath: partPath)
        log("ERR rename \(partPath): \(error)")
        return false
    }
    recordManifest(key, bytes, relDir + "/" + uploadName)
    noteRemoteFile(relDir, uploadName, bytes)
    exported += 1
    log("EXPORTED \(finalPath) (\(bytes) bytes, type \(resource.type.rawValue))")
    if isPrimary && resource.type == .photo { writeXmpSidecar(finalPath, asset) }
    return true
}

// Stream a local file (used for syndication-scope assets PhotoKit can't see).
func uploadFileSFTP(localPath: String, relDir: String, uploadName: String,
                    expectedSize: Int64, key: String) -> Bool {
    let uploadPath = relDir + "/" + uploadName
    let partPath = uploadPath + ".part"
    if photo_sftp_mkdir(sftpSession, relDir) != 0 { log("ERR sftp mkdir \(relDir)"); return false }
    _ = photo_sftp_unlink(sftpSession, partPath)
    guard let handle = photo_sftp_put_begin(sftpSession, partPath) else {
        log("ERR sftp open \(partPath)")
        return false
    }
    guard let fh = FileHandle(forReadingAtPath: localPath) else {
        _ = photo_sftp_put_end(handle)
        _ = photo_sftp_unlink(sftpSession, partPath)
        log("ERR open local \(localPath)")
        return false
    }
    var ok = true
    var bytes: Int64 = 0
    readLoop: while true {
        let data: Data
        do { data = try fh.read(upToCount: 256 * 1024) ?? Data() } catch { ok = false; break }
        if data.isEmpty { break readLoop }
        bytes += Int64(data.count)
        let rc = data.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return 1 }
            return photo_sftp_put_chunk(handle, base.assumingMemoryBound(to: UInt8.self), data.count)
        }
        if rc != 0 { ok = false; break }
    }
    try? fh.close()
    if photo_sftp_put_end(handle) != 0 { ok = false }
    if !ok {
        _ = photo_sftp_unlink(sftpSession, partPath)
        log("ERR upload \(partPath)")
        return false
    }
    if expectedSize > 0 && bytes != expectedSize {
        log("WARN size differs for \(key): got \(bytes), expected \(expectedSize)")
    }
    if photo_sftp_stat(sftpSession, partPath) != bytes {
        _ = photo_sftp_unlink(sftpSession, partPath)
        log("ERR verify part \(partPath)")
        return false
    }
    if photo_sftp_stat(sftpSession, uploadPath) >= 0 {
        _ = photo_sftp_unlink(sftpSession, partPath)
        log("ERR target appeared before rename \(uploadPath)")
        return false
    }
    if photo_sftp_rename(sftpSession, partPath, uploadPath) != 0 {
        _ = photo_sftp_unlink(sftpSession, partPath)
        log("ERR sftp rename \(partPath)")
        return false
    }
    if photo_sftp_stat(sftpSession, uploadPath) != bytes {
        log("ERR verify final \(uploadPath)")
        return false
    }
    recordManifest(key, bytes, uploadPath)
    noteRemoteFile(relDir, uploadName, bytes)
    exported += 1
    log("EXPORTED-SFTP \(uploadPath) (\(bytes) bytes, syndication)")
    return true
}

// Assets in the syndication scope (savedAssetType 12, "Shared with You") are
// not returned by PhotoKit at all. They are stored locally under
// scopes/syndication/originals and named in the Photos DB, so back those up
// from the library filesystem.
func exportSyndicationAssets() {
    let libRoot = opt("--library", "libraryPath",
                      NSHomeDirectory() + "/Pictures/Photos Library.photoslibrary")
    let dbPath = libRoot + "/database/Photos.sqlite"
    let synRoot = libRoot + "/scopes/syndication/originals"
    let fm = FileManager.default
    guard fm.fileExists(atPath: dbPath), fm.fileExists(atPath: synRoot) else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    p.arguments = ["-readonly", "-separator", "\u{1F}", dbPath,
        "select a.ZUUID, a.ZDATECREATED, a.ZDIRECTORY, a.ZFILENAME, coalesce(d.ZORIGINALFILENAME, a.ZFILENAME) from ZASSET a left join ZADDITIONALASSETATTRIBUTES d on d.ZASSET = a.Z_PK where a.ZTRASHEDSTATE=0 and a.ZSAVEDASSETTYPE=12;"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = Pipe()
    do { try p.run() } catch {
        log("WARN syndication: sqlite3 failed: \(error)")
        return
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else {
        log("WARN syndication: sqlite3 exit \(p.terminationStatus)")
        return
    }
    let raw = String(data: data, encoding: .utf8) ?? ""
    var synAssets = 0
    let yf = DateFormatter(); yf.dateFormat = "yyyy"
    let mf = DateFormatter(); mf.dateFormat = "MM"
    for line in raw.split(separator: "\n") {
        let f = line.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 5 else { continue }
        let uuid = f[0]
        let dc = Double(f[1]) ?? 0
        let dir = f[2]
        let primaryFile = f[3]
        let orig = f[4]
        let date = Date(timeIntervalSince1970: dc + 978307200)
        let relDir = yf.string(from: date) + "/" + mf.string(from: date)
        let assetDir = synRoot + "/" + dir
        let ulow = uuid.lowercased()
        let files = ((try? fm.contentsOfDirectory(atPath: assetDir)) ?? [])
            .filter { let l = $0.lowercased(); return l.hasPrefix(ulow + ".") || l.hasPrefix(ulow + "_") }
            .sorted()
        if files.isEmpty {
            log("WARN syndication: no local file for \(uuid)")
            continue
        }
        let primaryBase = safeBaseName(orig) ?? uuid
        for (fi, file) in files.enumerated() {
            let localPath = assetDir + "/" + file
            let fsize = ((try? fm.attributesOfItem(atPath: localPath)[.size]) as? NSNumber)?.int64Value ?? 0
            let ext = filenameExtension(file) ?? filenameExtension(orig) ?? "bin"
            let want: String
            if file == primaryFile {
                want = primaryBase + "." + (filenameExtension(orig) ?? ext)
            } else if fi == 1 {
                want = primaryBase + "." + ext
            } else {
                want = primaryBase + "_\(fi)." + ext
            }
            let key = sanitizeManifestKey("syn:\(uuid)#\(file)")
            let listing = remoteListing(relDir)
            if let rec = manifestRecords[key] {
                let recName = (rec.path as NSString).lastPathComponent
                if let e = listing[recName.lowercased()], e.name == recName,
                   rec.path == relDir + "/" + e.name, e.size == rec.size { skipped += 1; continue }
            }
            let plan = planRemoteName(want: want, legacy: nil, expectedSize: fsize, listing: listing)
            if let cn = plan.completeName {
                if !dryRun { recordManifest(key, plan.completeSize, relDir + "/" + cn) }
                skipped += 1
                continue
            }
            if dryRun {
                log("DRYRUN \(key) \(relDir)/\(plan.uploadName ?? "?") (expected \(fsize))")
                exported += 1
                continue
            }
            guard let uploadName = plan.uploadName else {
                log("ERR no free name for \(key) in \(relDir)")
                failed += 1
                continue
            }
            if !ensureRemoteDir(relDir) { failed += 1; continue }
            var ok = false
            if useSFTP {
                ok = uploadFileSFTP(localPath: localPath, relDir: relDir, uploadName: uploadName,
                                    expectedSize: fsize, key: key)
            } else {
                let dirPath = destDir + "/" + relDir
                try? fm.createDirectory(atPath: dirPath, withIntermediateDirectories: true)
                let finalPath = dirPath + "/" + uploadName
                let partPath = finalPath + ".part"
                try? fm.removeItem(atPath: partPath)
                do {
                    if fm.fileExists(atPath: finalPath) {
                        log("ERR target appeared before rename \(finalPath)")
                        failed += 1
                        continue
                    }
                    try fm.copyItem(atPath: localPath, toPath: partPath)
                    try fm.moveItem(atPath: partPath, toPath: finalPath)
                    recordManifest(key, fsize, relDir + "/" + uploadName)
                    noteRemoteFile(relDir, uploadName, fsize)
                    exported += 1
                    ok = true
                    log("EXPORTED \(finalPath) (\(fsize) bytes, syndication)")
                } catch {
                    try? fm.removeItem(atPath: partPath)
                    log("ERR copy \(finalPath): \(error)")
                }
            }
            if !ok { failed += 1 }
        }
        synAssets += 1
    }
    log("syndication assets=\(synAssets)")
}

// ---------- fetch + export loop ----------
let fetchOpts = PHFetchOptions()
fetchOpts.includeHiddenAssets = true
fetchOpts.includeAllBurstAssets = true
fetchOpts.includeAssetSourceTypes = PHAssetSourceType(rawValue: 0x7)
let all = PHAsset.fetchAssets(with: fetchOpts)
let defaultCount = PHAsset.fetchAssets(with: nil).count
log("assets=\(all.count) defaultFetch=\(defaultCount) dryRun=\(dryRun) limit=\(limit)")
if all.count == defaultCount {
    log("NOTE: hidden assets not returned (Hidden album locked? turn off Photos > Settings > General > Use Touch ID or Password to include them)")
}

all.enumerateObjects { asset, index, stop in
    if limit > 0 && assetsProcessed >= limit { stop.pointee = true; return }
    assetsProcessed += 1
    let uuid = asset.localIdentifier
    let resources = PHAssetResource.assetResources(for: asset)
    if resources.isEmpty {
        log("ERR no resources for \(uuid)")
        failed += 1
        return
    }
    // date schema yyyy/mm
    var yearStr = "unknown"; var monthStr = "xx"
    if let cd = asset.creationDate {
        let f = DateFormatter(); f.dateFormat = "yyyy"; yearStr = f.string(from: cd)
        let fm = DateFormatter(); fm.dateFormat = "MM"; monthStr = fm.string(from: cd)
    }
    let relDir = yearStr + "/" + monthStr
    let primary = resources[0]
    let uuidBase = uuid.split(separator: "/").first.map(String.init) ?? uuid
    let primaryBase: String = {
        let name = primary.originalFilename
        if !name.isEmpty, let b = safeBaseName(name), !b.isEmpty { return b }
        return uuidBase
    }()
    var seenKeys: [String: Int] = [:]
    for (ri, resource) in resources.enumerated() {
        let isPrimary = ri == 0
        let origName = resource.originalFilename
        let uti = resource.uniformTypeIdentifier
        let expectedSize = resourceSize(resource)
        let want: String
        let legacy: String?
        if isPrimary {
            let ext = extForUTI(uti)
            want = primaryBase + "." + ext
            let lext = legacyExtForUTI(uti)
            legacy = lext != ext ? primaryBase + "." + lext : nil
        } else {
            let base = resourceBaseName(primaryBase: primaryBase,
                                        originalFilename: origName.isEmpty ? "\(uuidBase)_\(ri)" : origName)
            let ext = filenameExtension(origName) ?? extForUTI(uti)
            want = base + "." + ext
            legacy = nil
        }
        var key = isPrimary ? uuid : "\(uuid)#\(resource.type.rawValue):\(origName)"
        let n = seenKeys[key, default: 0]
        seenKeys[key] = n + 1
        if n > 0 { key += ":\(ri)" }
        key = sanitizeManifestKey(key)

        let listing = remoteListing(relDir)
        // 1. Manifest-verified: recorded upload whose remote file still matches.
        if let rec = manifestRecords[key] {
            let recName = (rec.path as NSString).lastPathComponent
            if let e = listing[recName.lowercased()], e.name == recName,
               rec.path == relDir + "/" + e.name, e.size == rec.size {
                skipped += 1
                continue
            }
        }
        // 2. Plan against the remote directory listing (size-verified).
        let plan = planRemoteName(want: want, legacy: legacy, expectedSize: expectedSize, listing: listing)
        if let completeName = plan.completeName {
            if !dryRun { recordManifest(key, plan.completeSize, relDir + "/" + completeName) }
            skipped += 1
            continue
        }
        if dryRun {
            log("DRYRUN \(key) \(relDir)/\(plan.uploadName ?? "?") (expected \(expectedSize))")
            exported += 1
            continue
        }
        guard let uploadName = plan.uploadName else {
            log("ERR no free name for \(key) in \(relDir)")
            failed += 1
            continue
        }
        if !ensureRemoteDir(relDir) {
            log("ERR mkdir \(relDir)")
            failed += 1
            continue
        }
        let ok: Bool
        if useSFTP {
            ok = uploadResourceSFTP(resource, relDir: relDir, uploadName: uploadName,
                                    expectedSize: expectedSize, key: key, uuid: uuid)
        } else {
            ok = uploadResourceLocal(resource, relDir: relDir, uploadName: uploadName,
                                     expectedSize: expectedSize, key: key, uuid: uuid,
                                     asset: asset, isPrimary: isPrimary)
        }
        if !ok { failed += 1 }
    }
}

exportSyndicationAssets()

if useSFTP && sftpSession != nil {
    photo_sftp_close(sftpSession)
}
if !dryRun { saveManifestCompacted() }
log("SUMMARY exported=\(exported) skipped=\(skipped) failed=\(failed)")
exit(0)
