// photoexport_core.swift — PURE logic for photo-export (no top-level code, no
// Photos/SMB dependencies). This is the SINGLE SOURCE OF TRUTH compiled into
// both the app binary and the test driver, so tests exercise the real code —
// not a mirror. Never put top-level executable statements here.
import Foundation
import UniformTypeIdentifiers

// ---- config parsing ----
// Parse a KEY=VALUE line list (the photo-export config.toml format).
// Returns the value for `key`, or nil if absent. Pure (takes raw string).
func parseConfigValue(_ raw: String?, _ key: String) -> String? {
    guard let raw = raw else { return nil }
    for lineObj in raw.split(separator: "\n") {
        let line = String(lineObj).trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty || line.hasPrefix("#") { continue }
        let parts = line.split(separator: "=")
        if parts.count >= 2 && parts[0].trimmingCharacters(in: .whitespacesAndNewlines) == key {
            var v = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            // strip surrounding quotes so `dest = "/tmp/x"` → /tmp/x
            if v.count >= 2, v.first == "\"", v.last == "\"" {
                v.removeFirst()
                v.removeLast()
            }
            return v
        }
    }
    return nil
}

// ---- guard: refuse to export to SMB mount path when not mounted ----
// This prevents the "silent local writes" failure mode (139GB dumped locally).
// Pure: callers supply the mounted probe result.
func shouldRefuseToExport(destDir: String, configDest: String?, isMounted: Bool) -> Bool {
    if isMounted { return false }
    // If dest is the default SMB mount path, OR equals the config's dest
    // (which is normally the mount), and the destination isn't mounted,
    // refuse — this dest is meant to be an SMB share.
    let destIsDefaultSMB = destDir == "/tmp/sophrosyne-photos"
        || (configDest != nil && destDir == configDest)
    return destIsDefaultSMB
}

// ---- UTI -> extension ----
func extForUTI(_ uti: String?) -> String {
    guard let uti = uti, !uti.isEmpty else { return "jpg" }
    switch uti {
    case "public.png": return "png"
    case "public.jpeg", "public.jpg": return "jpg"
    case "public.heic", "public.heif": return "heic"
    case "com.compuserve.gif": return "gif"
    case "public.tiff": return "tiff"
    case "com.apple.quicktime-movie": return "mov"
    // public.mpeg-4 is the generic MPEG-4 container (usually .mp4 originals);
    // the old exporter mapped it to .mov by mistake.
    case "public.mpeg-4", "public.mpeg-4-video": return "mp4"
    case "com.apple.m4v-video": return "m4v"
    case "public.avi": return "avi"
    case "public.3gpp": return "3gp"
    case "com.adobe.raw-image": return "dng"
    default:
        // try UTI preferred extension via UTType
        if let t = UTType(uti), let ext = t.preferredFilenameExtension {
            return ext
        }
        return "jpg"
    }
}

// The pre-0.3.0 mapping, kept only so existing server files written under the
// old extension are recognized and not re-uploaded.
func legacyExtForUTI(_ uti: String?) -> String {
    if uti == "public.mpeg-4" { return "mov" }
    return extForUTI(uti)
}

// Extension from a filename ("IMG_1234.MOV" -> "mov"), nil when absent.
func filenameExtension(_ name: String) -> String? {
    let ext = (name as NSString).pathExtension
    return ext.isEmpty ? nil : ext.lowercased()
}

// Base name for a non-primary resource (Live Photo paired video, edited
// render, adjustment data, …). PhotoKit names edited resources generically
// ("FullSizeRender.heic", "Adjustments.plist"); prefix the asset's primary
// basename so they stay grouped with their asset and don't collide across a
// month directory.
func resourceBaseName(primaryBase: String, originalFilename: String) -> String {
    let stem = safeBaseName(originalFilename) ?? originalFilename
    if primaryBase.isEmpty { return stem }
    if stem == primaryBase || stem.hasPrefix(primaryBase) { return stem }
    return primaryBase + "_" + stem
}

// ---- remote directory listing / name planning ----
struct RemoteEntry: Equatable {
    let name: String
    let size: Int64
}

// Parse "name\tsize\n" (from photo_sftp_listdir) into [lowercased name: entry].
func parseDirListing(_ raw: String) -> [String: RemoteEntry] {
    var out: [String: RemoteEntry] = [:]
    for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
        let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let sz = Int64(parts[1]) else { continue }
        let name = String(parts[0])
        out[name.lowercased()] = RemoteEntry(name: name, size: sz)
    }
    return out
}

// "IMG_1234.heic", 2 -> "IMG_1234 (2).heic" (suffix before the extension).
func variantName(_ want: String, _ n: Int) -> String {
    let ns = want as NSString
    let ext = ns.pathExtension
    let stem = ns.deletingPathExtension
    if ext.isEmpty { return "\(stem) (\(n))" }
    return "\(stem) (\(n)).\(ext)"
}

struct RemotePlan: Equatable {
    let completeName: String?
    let completeSize: Int64
    let uploadName: String?
}

// Decide what to do with one resource in a month directory.
// - want: the name this exporter writes today.
// - legacy: the name the old exporter used for the same resource (nil if same).
// - expectedSize: original byte size from PhotoKit, or 0 when unknown.
// - listing: remote directory listing keyed by lowercased name.
// A candidate is complete only when its size matches expectedSize (or any
// size when expectedSize == 0). Wrong-size files are never overwritten: one
// may belong to another asset with the same original filename, or be a
// truncated upload from the old exporter. A new file goes to the first free
// name in the `want` family (plain, then " (1)", " (2)", …).
func planRemoteName(want: String, legacy: String?, expectedSize: Int64,
                    listing: [String: RemoteEntry]) -> RemotePlan {
    var families = [want]
    if let legacy, legacy.lowercased() != want.lowercased() { families.append(legacy) }
    for family in families {
        if let e = listing[family.lowercased()] {
            if expectedSize <= 0 || e.size == expectedSize {
                return RemotePlan(completeName: e.name, completeSize: e.size, uploadName: nil)
            }
        }
        var n = 1
        while n <= 10000 {
            let v = variantName(family, n)
            guard let e = listing[v.lowercased()] else { break }
            if expectedSize <= 0 || e.size == expectedSize {
                return RemotePlan(completeName: e.name, completeSize: e.size, uploadName: nil)
            }
            n += 1
        }
    }
    var n = 0
    while n <= 10000 {
        let cand = n == 0 ? want : variantName(want, n)
        if listing[cand.lowercased()] == nil {
            return RemotePlan(completeName: nil, completeSize: 0, uploadName: cand)
        }
        n += 1
    }
    return RemotePlan(completeName: nil, completeSize: 0, uploadName: nil)
}

// ---- verified manifest (v2) ----
// Lines are "key\tsize\trelpath". Legacy bare-UUID lines are ignored: the old
// exporter recorded truncated uploads as done, so they are not proof.
struct ManifestRecord: Equatable {
    let size: Int64
    let path: String
}

func parseManifestRecords(_ raw: String?) -> [String: ManifestRecord] {
    var out: [String: ManifestRecord] = [:]
    guard let raw else { return out }
    for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count == 3, let sz = Int64(parts[1]) else { continue }
        out[String(parts[0])] = ManifestRecord(size: sz, path: String(parts[2]))
    }
    return out
}

func manifestRecordLine(_ key: String, _ size: Int64, _ path: String) -> String {
    "\(sanitizeManifestKey(key))\t\(size)\t\(path)\n"
}

func sanitizeManifestKey(_ s: String) -> String {
    s.replacingOccurrences(of: "\t", with: "_").replacingOccurrences(of: "\n", with: "_")
}

// ---- manifest ----
// Parse a newline-separated manifest into a Set of done UUIDs.
func parseManifest(_ raw: String?) -> Set<String> {
    guard let raw = raw, !raw.isEmpty else { return [] }
    return Set(raw.split(separator: "\n").map { String($0) })
}

// ---- date dir ----
func dateDirPath(_ destRoot: String, _ year: String, _ month: String) -> String {
    return "\(destRoot)/\(year)/\(month)"
}

// ---- on-disk dedup ----
// Examine a dir listing (metadata strings only — never file contents, so no
// SSD wear) and classify how the target filename relates to what's on disk.
// Returns whether a plain (case-insensitive) name match exists, and how many
// osxphotos-style suffix variants ("name (1)", "name (2)", …) already exist.
// Used to (a) skip photos already in the old tree, and (b) write same-name
// collisions under a free " (N)" suffix instead of overwriting or dropping.
func existingNameStatus(_ existing: [String], _ wantName: String) -> (plainExists: Bool, variantCount: Int) {
    let base = wantName.lowercased()
    var plain = false
    var variants = 0
    for e in existing {
        let el = e.lowercased()
        if el == base { plain = true; continue }
        // osxphotos-style suffix: "name (1)", "name (12)" — digits only
        if el.hasPrefix(base + " (") && el.hasSuffix(")") {
            let inner = String(el.dropFirst(base.count + 2).dropLast())
            if !inner.isEmpty, inner.allSatisfy({ $0.isNumber }) { variants += 1 }
        }
    }
    return (plain, variants)
}

// ---- safe basename (strip trailing extension) ----
func safeBaseName(_ original: String?) -> String? {
    guard let original, !original.isEmpty else { return nil }
    let parts = original.split(separator: ".")
    if parts.count > 1 {
        return parts[0..<parts.count - 1].joined(separator: ".")
    }
    return original
}
