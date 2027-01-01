// test_core.swift — comprehensive tests for photoexport_core.swift.
// Compiled with photoexport_core.swift as `main.swift` (top-level code legal
// there in multi-file builds), e.g.:
//   swiftc photoexport_core.swift test_core.swift -o test  # fails (name)
//   cp test_core.swift main.swift && swiftc photoexport_core.swift main.swift
// Exercises the REAL core functions (single source of truth), not copies.
// Exit 0 if all pass, 1 otherwise.

import Foundation

var failures = 0
var passed = 0
func check(_ name: String, _ cond: Bool, _ detail: String = "") {
    if cond {
        passed += 1
        print("PASS \(name)")
    } else {
        failures += 1
        print("FAIL \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}
func checkEq(_ name: String, _ got: String, _ want: String) {
    check(name, got == want, "got=\"\(got)\" want=\"\(want)\"")
}
func checkCount(_ name: String, _ got: Int, _ want: Int) {
    check(name, got == want, "got=\(got) want=\(want)")
}

// ================= config parsing =================
let cfg1 = """
# comment
dest = "/tmp/sophrosyne-photos"
limit = 0
manifest = "~/.cache/photo-export-manifest.txt"

"""
checkEq("cfg dest", parseConfigValue(cfg1, "dest") ?? "", "/tmp/sophrosyne-photos")
checkEq("cfg limit", parseConfigValue(cfg1, "limit") ?? "", "0")
checkEq("cfg manifest quoted", parseConfigValue(cfg1, "manifest") ?? "", "~/.cache/photo-export-manifest.txt")
check("cfg missing key", parseConfigValue(cfg1, "nope") == nil)
check("cfg nil raw", parseConfigValue(nil, "dest") == nil)
check("cfg empty raw", parseConfigValue("", "dest") == nil)

// ================= the guard (regression: 139GB silent local writes) =================
// REFUSE when dest is the default SMB path and NOT mounted
check("guard: default SMB dest, not mounted -> refuse",
      shouldRefuseToExport(destDir: "/tmp/sophrosyne-photos", configDest: nil, isMounted: false))
// REFUSE when dest == config dest (a mount path) and NOT mounted
check("guard: config dest, not mounted -> refuse",
      shouldRefuseToExport(destDir: "/mnt/photos", configDest: "/mnt/photos", isMounted: false))
// ALLOW when the mount IS present
check("guard: default SMB dest, mounted -> allow",
      !shouldRefuseToExport(destDir: "/tmp/sophrosyne-photos", configDest: nil, isMounted: true))
check("guard: config dest, mounted -> allow",
      !shouldRefuseToExport(destDir: "/mnt/photos", configDest: "/mnt/photos", isMounted: true))
// ALLOW for a plain local dest that is NOT the SMB path (legit local run)
check("guard: local dest, not mounted -> allow",
      !shouldRefuseToExport(destDir: "/tmp/photokit-local", configDest: nil, isMounted: false))
check("guard: local dest even if config points at SMB -> allow (dest differs)",
      !shouldRefuseToExport(destDir: "/tmp/photokit-local", configDest: "/tmp/sophrosyne-photos", isMounted: false))
// Config dest present + custom dest that matches config but isn't a mount
check("guard: dest equals non-default config dest, unmounted -> refuse",
      shouldRefuseToExport(destDir: "/Volumes/backups/photos", configDest: "/Volumes/backups/photos", isMounted: false))

// ================= UTI -> extension =================
checkEq("uti png", extForUTI("public.png"), "png")
checkEq("uti jpeg", extForUTI("public.jpeg"), "jpg")
checkEq("uti jpg", extForUTI("public.jpg"), "jpg")
checkEq("uti heic", extForUTI("public.heic"), "heic")
checkEq("uti heif", extForUTI("public.heif"), "heic")
checkEq("uti gif", extForUTI("com.compuserve.gif"), "gif")
checkEq("uti tiff", extForUTI("public.tiff"), "tiff")
checkEq("uti mov", extForUTI("com.apple.quicktime-movie"), "mov")
checkEq("uti mp4", extForUTI("public.mpeg-4-video"), "mp4")
checkEq("uti mpeg4 container -> mp4", extForUTI("public.mpeg-4"), "mp4")
checkEq("legacy mpeg4 container -> mov", legacyExtForUTI("public.mpeg-4"), "mov")
checkEq("legacy mov unchanged", legacyExtForUTI("com.apple.quicktime-movie"), "mov")
checkEq("uti m4v", extForUTI("com.apple.m4v-video"), "m4v")
checkEq("uti avi", extForUTI("public.avi"), "avi")
checkEq("uti dng", extForUTI("com.adobe.raw-image"), "dng")
checkEq("uti unknown -> jpg", extForUTI("com.example.weird"), "jpg")
checkEq("uti nil -> jpg", extForUTI(nil), "jpg")

// ================= manifest =================
let m = parseManifest("AAA\nBBB\nCCC\n")
checkCount("manifest 3 lines", m.count, 3)
check("manifest has BBB", m.contains("BBB"))
checkCount("manifest empty str", parseManifest("").count, 0)
checkCount("manifest nil", parseManifest(nil).count, 0)
check("manifest dedups", parseManifest("X\nX\n").count == 1)
checkCount("manifest trailing newline only", parseManifest("\n").count, 0)

// ================= date dir =================
checkEq("date dir", dateDirPath("/tmp/photos", "2026", "08"), "/tmp/photos/2026/08")
checkEq("date dir empty month", dateDirPath("/x", "2026", ""), "/x/2026/")

// ================= on-disk dedup (consolidation to numbered months) =================
// photo-export targets lowercase ext, osxphotos wrote uppercase -> match ignoring case
// plain name exists -> already backed up
let d1 = ["IMG_0173.HEIC", "IMG_0172.MOV"]
let s1 = existingNameStatus(d1, "IMG_0173.heic")
check("dedup: plain lower vs upper", s1.plainExists && s1.variantCount == 0)
check("dedup: exact name", existingNameStatus(["IMG_0001.JPG"], "IMG_0001.JPG").plainExists)
check("dedup: lower existing, upper target", existingNameStatus(["img_0001.jpg"], "IMG_0001.JPG").plainExists)
check("dedup: sidecar doesn't count as plain", !existingNameStatus(["IMG_0173.HEIC.xmp"], "IMG_0173.HEIC").plainExists)
check("dedup: different base", !existingNameStatus(["IMG_0001.jpg"], "IMG_0002.jPg").plainExists)
check("dedup: different ext", !existingNameStatus(["IMG_0173.MOV"], "IMG_0173.heic").plainExists)
check("dedup: empty listing", !existingNameStatus([], "IMG_0173.heic").plainExists)
// suffix variants are counted, not plain
let s2 = existingNameStatus(["IMG_5134.heic", "IMG_5134.heic (1)", "IMG_5134.heic (2)"], "IMG_5134.heic")
check("dedup: plain + 2 variants", s2.plainExists && s2.variantCount == 2)
let s3 = existingNameStatus(["IMG_5134.heic (1)"], "IMG_5134.heic")
check("dedup: variant only, no plain", !s3.plainExists && s3.variantCount == 1)
// non-numeric or partial suffix not counted
check("dedup: dotted name not suffix", existingNameStatus(["IMG_1.heic (a)"], "IMG_1.heic").variantCount == 0)
check("dedup: sibling different family", existingNameStatus(["IMG_2.heic (1)"], "IMG_1.heic").variantCount == 0)
check("dedup: multi-digit suffix", existingNameStatus(["IMG_1.heic (12)"], "IMG_1.heic").variantCount == 1)

// ================= safe basename =================
checkEq("base no ext", safeBaseName("IMG_1234") ?? "", "IMG_1234")
checkEq("base dotted", safeBaseName("IMG_1234.HEIC") ?? "", "IMG_1234")
checkEq("base multi-dot", safeBaseName("IMG.2024.JPG") ?? "", "IMG.2024")
checkEq("base nil", safeBaseName(nil) ?? "", "")
checkEq("base empty", safeBaseName("") ?? "", "")
checkEq("base leading dot", safeBaseName(".hidden") ?? "", ".hidden")

// ================= resource naming / variants =================
checkEq("filenameExt upper", filenameExtension("IMG_1234.MOV") ?? "", "mov")
checkEq("filenameExt jpeg", filenameExtension("a.b.JPEG") ?? "", "jpeg")
check("filenameExt none", filenameExtension("noext") == nil)
checkEq("resBase same as primary", resourceBaseName(primaryBase: "IMG_2717", originalFilename: "IMG_2717.MOV"), "IMG_2717")
checkEq("resBase prefix (aae)", resourceBaseName(primaryBase: "IMG_1483", originalFilename: "IMG_1483O.aae"), "IMG_1483O")
checkEq("resBase generic FullSizeRender", resourceBaseName(primaryBase: "IMG_0637", originalFilename: "FullSizeRender.jpeg"), "IMG_0637_FullSizeRender")
checkEq("resBase Adjustments.plist", resourceBaseName(primaryBase: "IMG_0637", originalFilename: "Adjustments.plist"), "IMG_0637_Adjustments")
checkEq("resBase empty primary", resourceBaseName(primaryBase: "", originalFilename: "FullSizeRender.heic"), "FullSizeRender")
checkEq("variant 1", variantName("IMG_1234.heic", 1), "IMG_1234 (1).heic")
checkEq("variant 12", variantName("IMG_1234.mov", 12), "IMG_1234 (12).mov")
checkEq("variant no ext", variantName("README", 2), "README (2)")

// ================= remote listing / planning =================
let listingRaw = "IMG_0001.HEIC\t1234\nIMG_0002.heic\t999\nFullSizeRender (1).jpeg\t50\n"
let listing = parseDirListing(listingRaw)
checkCount("listing entries", listing.count, 3)
check("listing lowercased key", listing["img_0001.heic"]?.size == 1234)
check("listing keeps real name", listing["img_0001.heic"]?.name == "IMG_0001.HEIC")
checkCount("listing empty", parseDirListing("").count, 0)
checkCount("listing skips junk", parseDirListing("badline\n").count, 0)

// absent -> upload under plain name
let p1 = planRemoteName(want: "IMG_0003.heic", legacy: nil, expectedSize: 100, listing: listing)
check("plan absent upload plain", p1.completeName == nil && p1.uploadName == "IMG_0003.heic")
// present with matching size (case-insensitive) -> complete, real remote name
let p2 = planRemoteName(want: "IMG_0001.heic", legacy: nil, expectedSize: 1234, listing: listing)
check("plan match complete", p2.completeName == "IMG_0001.HEIC" && p2.completeSize == 1234 && p2.uploadName == nil)
// present with wrong size (truncated upload) -> never overwrite, upload to " (1)"
let p3 = planRemoteName(want: "IMG_0002.heic", legacy: nil, expectedSize: 5000, listing: listing)
check("plan truncated -> variant", p3.completeName == nil && p3.uploadName == "IMG_0002 (1).heic")
// existing variant with matching size -> complete
let l2 = parseDirListing("IMG_0002.heic\t999\nIMG_0002 (1).heic\t5000\n")
let p4 = planRemoteName(want: "IMG_0002.heic", legacy: nil, expectedSize: 5000, listing: l2)
check("plan variant match", p4.completeName == "IMG_0002 (1).heic" && p4.uploadName == nil)
// next free variant when (1) exists with wrong size
let l3 = parseDirListing("IMG_0002.heic\t999\nIMG_0002 (1).heic\t888\n")
let p5 = planRemoteName(want: "IMG_0002.heic", legacy: nil, expectedSize: 5000, listing: l3)
check("plan next free variant", p5.completeName == nil && p5.uploadName == "IMG_0002 (2).heic")
// legacy name (old mpeg-4 -> .mov) matches -> complete under legacy name
let l4 = parseDirListing("clip.mov\t777\n")
let p6 = planRemoteName(want: "clip.mp4", legacy: "clip.mov", expectedSize: 777, listing: l4)
check("plan legacy match", p6.completeName == "clip.mov" && p6.uploadName == nil)
// unknown expected size: any existing file counts as complete
let p7 = planRemoteName(want: "IMG_0001.heic", legacy: nil, expectedSize: 0, listing: listing)
check("plan unknown size complete", p7.completeName == "IMG_0001.HEIC" && p7.uploadName == nil)
// generic FullSizeRender collision: upload to next free
let l5 = parseDirListing("FullSizeRender (1).jpeg\t50\n")
let p8 = planRemoteName(want: "FullSizeRender.jpeg", legacy: nil, expectedSize: 70, listing: l5)
check("plan generic collision", p8.completeName == nil && p8.uploadName == "FullSizeRender.jpeg")
let l6 = parseDirListing("FullSizeRender.jpeg\t50\n")
let p9 = planRemoteName(want: "FullSizeRender.jpeg", legacy: nil, expectedSize: 70, listing: l6)
check("plan generic collision variant", p9.completeName == nil && p9.uploadName == "FullSizeRender (1).jpeg")

// ================= manifest v2 =================
let mv2 = "uuid1/L0/001\t123\t2026/05/IMG_1.heic\nuuid2/L0/001#9:IMG_2.MOV\t456\t2026/05/IMG_2.MOV\nlegacyuuid/L0/001\n"
let recs = parseManifestRecords(mv2)
checkCount("manifest v2 entries (legacy ignored)", recs.count, 2)
check("manifest v2 primary", recs["uuid1/L0/001"] == ManifestRecord(size: 123, path: "2026/05/IMG_1.heic"))
check("manifest v2 resource key", recs["uuid2/L0/001#9:IMG_2.MOV"]?.size == 456)
checkCount("manifest v2 empty", parseManifestRecords("").count, 0)
checkCount("manifest v2 nil", parseManifestRecords(nil).count, 0)
checkEq("manifest line", manifestRecordLine("k", 9, "2026/05/a.jpg"), "k\t9\t2026/05/a.jpg\n")
checkEq("manifest key sanitized", sanitizeManifestKey("a\tb\nc"), "a_b_c")

// ================= summary =================
print("")
print("\(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)