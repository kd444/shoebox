import Testing
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import iPhoneImporter

// MARK: - Helpers

/// A throwaway folder that stands in for an external drive.
final class TempDrive {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("iphone-importer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func write(_ rel: String, _ contents: String) throws -> URL {
        let u = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: u)
        return u
    }
    func exists(_ rel: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(rel).path) }
    func read(_ rel: String) -> String? { try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8) }
}

private func date(_ s: String) -> Date {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.date(from: s)!
}

// MARK: - Import paths

@Suite("Import paths")
struct ImportPathTests {
    @Test func layouts() {
        let d = date("2026-12-05 10:30")
        #expect(ImportPaths.relativeFolder(for: d, base: "iPhone Imports", layout: .yearMonth) == "iPhone Imports/2026/2026-12")
        #expect(ImportPaths.relativeFolder(for: d, base: "iPhone Imports", layout: .month) == "iPhone Imports/2026-12")
        #expect(ImportPaths.relativeFolder(for: d, base: "iPhone Imports", layout: .yearDay) == "iPhone Imports/2026/2026-12-05")
        #expect(ImportPaths.relativeFolder(for: d, base: "iPhone Imports", layout: .flat) == "iPhone Imports")
    }

    @Test func newUsersGetYearMonthFolders() {
        #expect(FolderLayout.saved(nil) == .yearMonth)
        #expect(FolderLayout.saved("") == .flat)            // a user who picked "No subfolders" keeps it
        #expect(FolderLayout.saved("garbage") == .yearMonth)
    }

    @Test func missingDateGoesToUnknownFolderNotToday() {
        #expect(ImportPaths.relativeFolder(for: nil, base: "Imports", layout: .yearMonth) == "Imports/Unknown Date")
        #expect(ImportPaths.relativeFolder(for: .distantPast, base: "Imports", layout: .yearMonth) == "Imports/Unknown Date")
    }

    @Test func neverOverwritesExistingFiles() throws {
        let drive = try TempDrive()
        try drive.write("IMG_0001.HEIC", "first")
        try drive.write("IMG_0001_1.HEIC", "second")
        let t = ImportPaths.uniqueTarget(in: drive.root, name: "IMG_0001.HEIC")
        #expect(t.lastPathComponent == "IMG_0001_2.HEIC")
        #expect(drive.read("IMG_0001.HEIC") == "first")
        #expect(ImportPaths.uniqueTarget(in: drive.root, name: "NEW.JPG").lastPathComponent == "NEW.JPG")
    }

    @Test func keyIgnoresCaseButNotSize() {
        #expect(itemKey("img_0001.heic", 10) == itemKey("IMG_0001.HEIC", 10))
        #expect(itemKey("IMG_0001.HEIC", 10) != itemKey("IMG_0001.HEIC", 11))
    }
}

// MARK: - Drive index

@Suite("Drive index")
struct DriveIndexTests {
    @Test func findsMediaInAnyFolderAndSkipsJunk() throws {
        let drive = try TempDrive()
        try drive.write("Trips/Goa/IMG_0001.HEIC", "a")
        try drive.write("img_0002.mov", "bb")
        try drive.write("Sony/DSC0001.ARW", "raw")
        try drive.write("notes.txt", "not media")
        try drive.write(".hidden/IMG_9.JPG", "hidden")
        try drive.write("code/node_modules/pkg/logo.png", "dev")
        try drive.write("code/venv/lib/x.jpg", "dev")
        try drive.write("Some.app/Contents/icon.png", "bundle")
        try drive.write("\(duplicatesFolderName)/Trips/IMG_0001.HEIC", "a")

        let map = DriveIndexer(root: drive.root).scan { _, _ in }
        #expect(Set(map.values.joined()) == ["Trips/Goa/IMG_0001.HEIC", "img_0002.mov", "Sony/DSC0001.ARW"])
        #expect(map[itemKey("IMG_0001.HEIC", 1)] == ["Trips/Goa/IMG_0001.HEIC"])
    }

    @Test func rescanSeesMovesAndNewFiles() throws {
        let drive = try TempDrive()
        try drive.write("A/IMG_1.JPG", "1")
        let indexer = DriveIndexer(root: drive.root)
        _ = indexer.scan { _, _ in }

        // User reorganizes: moves the photo into a new folder, and adds a file at the top level.
        let fm = FileManager.default
        try fm.createDirectory(at: drive.root.appendingPathComponent("Organized/2026"), withIntermediateDirectories: true)
        try fm.moveItem(at: drive.root.appendingPathComponent("A/IMG_1.JPG"), to: drive.root.appendingPathComponent("Organized/2026/IMG_1.JPG"))
        try drive.write("IMG_2.JPG", "22")

        let map = indexer.scan { _, _ in }
        #expect(map[itemKey("IMG_1.JPG", 1)] == ["Organized/2026/IMG_1.JPG"])
        #expect(map[itemKey("IMG_2.JPG", 2)] == ["IMG_2.JPG"])
    }

    @Test func cacheIsUsedForInstantStartup() throws {
        let drive = try TempDrive()
        try drive.write("X/IMG_1.JPG", "1")
        let indexer = DriveIndexer(root: drive.root)
        _ = indexer.scan { _, _ in }
        let fromCache = indexer.mapFromCache(indexer.loadCache())
        #expect(fromCache[itemKey("IMG_1.JPG", 1)] == ["X/IMG_1.JPG"])
    }

    @Test func ledgerRemembersImports() throws {
        let drive = try TempDrive()
        let ledger = Ledger(root: drive.root)
        try ledger.append(key: itemKey("IMG_1.HEIC", 5), relPath: "iPhone Imports/2026/2026-12/IMG_1.HEIC")
        try ledger.append(key: itemKey("IMG_2.HEIC", 6), relPath: "iPhone Imports/2026/2026-12/IMG_2.JPG")
        let m = Ledger(root: drive.root).load()
        #expect(m.count == 2)
        #expect(m[itemKey("IMG_2.HEIC", 6)] == "iPhone Imports/2026/2026-12/IMG_2.JPG")
    }
}

// MARK: - Duplicates

@Suite("Duplicates")
struct DuplicateTests {
    @Test func keeperChoice() {
        let paths = ["IMG.JPG", "Downloads/old/IMG.JPG", "Photos/IMG.JPG"]
        #expect(chooseKeeper(paths: paths) == "Photos/IMG.JPG")                                // organized, shortest
        #expect(chooseKeeper(paths: paths, preferredFolder: "Downloads") == "Downloads/old/IMG.JPG")
        #expect(chooseKeeper(paths: paths, protected: ["Downloads"]) == "Downloads/old/IMG.JPG")
        #expect(chooseKeeper(paths: paths, override: "IMG.JPG", preferredFolder: "Photos") == "IMG.JPG")
    }

    @Test func movesOnlyIdenticalCopiesAndCanUndo() throws {
        let drive = try TempDrive()
        try drive.write("Photos/IMG.JPG", "same bytes")
        try drive.write("Downloads/IMG.JPG", "same bytes")
        try drive.write("Photos/B.JPG", "version one")
        try drive.write("Old/B.JPG", "version two")   // same name & size, different contents

        let cleaner = DuplicateCleaner(root: drive.root)
        let r = cleaner.run([
            CleanupPlan(id: "a", paths: ["Photos/IMG.JPG", "Downloads/IMG.JPG"], keeper: "Photos/IMG.JPG"),
            CleanupPlan(id: "b", paths: ["Photos/B.JPG", "Old/B.JPG"], keeper: "Photos/B.JPG"),
        ], toTrash: false)

        #expect(r.moved == 1)
        #expect(r.differentContents == 1)
        #expect(r.identicalSets == ["a"] && r.differingSets == ["b"])
        #expect(drive.exists("Photos/IMG.JPG"))                                   // keeper untouched
        #expect(!drive.exists("Downloads/IMG.JPG"))
        #expect(drive.read("\(duplicatesFolderName)/Downloads/IMG.JPG") == "same bytes")   // original path kept
        #expect(drive.read("Old/B.JPG") == "version two")                         // different file left alone
        #expect(cleaner.canUndo)

        #expect(cleaner.undoLast() == 1)
        #expect(drive.read("Downloads/IMG.JPG") == "same bytes")
        #expect(!drive.exists(duplicatesFolderName))                              // empty review folder removed
        #expect(!cleaner.canUndo)
    }

    @Test func protectedFoldersAreNeverTouched() throws {
        let drive = try TempDrive()
        try drive.write("Archive/IMG.JPG", "x")
        try drive.write("Backup/IMG.JPG", "x")
        let r = DuplicateCleaner(root: drive.root).run(
            [CleanupPlan(id: "a", paths: ["Archive/IMG.JPG", "Backup/IMG.JPG"], keeper: "Archive/IMG.JPG")],
            toTrash: false, protected: ["Backup"])
        #expect(r.moved == 0 && r.protectedSkipped == 1)
        #expect(drive.exists("Backup/IMG.JPG"))
    }

    @Test func undoOnlyReversesTheLastCleanup() throws {
        let drive = try TempDrive()
        for f in ["A", "B"] { try drive.write("Keep/\(f).JPG", f); try drive.write("Extra/\(f).JPG", f) }
        let cleaner = DuplicateCleaner(root: drive.root)
        _ = cleaner.run([CleanupPlan(id: "a", paths: ["Keep/A.JPG", "Extra/A.JPG"], keeper: "Keep/A.JPG")], toTrash: false)
        Thread.sleep(forTimeInterval: 1.1)
        _ = cleaner.run([CleanupPlan(id: "b", paths: ["Keep/B.JPG", "Extra/B.JPG"], keeper: "Keep/B.JPG")], toTrash: false)
        #expect(cleaner.undoLast() == 1)
        #expect(drive.exists("Extra/B.JPG") && !drive.exists("Extra/A.JPG"))
        #expect(cleaner.undoLast() == 1)
        #expect(drive.exists("Extra/A.JPG"))
    }

    @Test func trashModeIsUndoable() throws {
        let drive = try TempDrive()
        try drive.write("Keep/T.JPG", "t")
        try drive.write("Extra/T.JPG", "t")
        let cleaner = DuplicateCleaner(root: drive.root)
        let r = cleaner.run([CleanupPlan(id: "t", paths: ["Keep/T.JPG", "Extra/T.JPG"], keeper: "Keep/T.JPG")], toTrash: true)
        #expect(r.moved == 1 && !drive.exists("Extra/T.JPG"))
        #expect(cleaner.undoLast() == 1)
        #expect(drive.read("Extra/T.JPG") == "t")
    }
}

// MARK: - Quality

@Suite("Quality")
struct QualityTests {
    /// Makes a real HEIC photo with a capture date, like an iPhone would.
    private func makeHEIC(at url: URL, width: Int, height: Int, taken: String) throws {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for i in 0..<20 {   // some detail so compression has something to do
            ctx.setFillColor(CGColor(red: CGFloat(i) / 20, green: 0.4, blue: 1 - CGFloat(i) / 20, alpha: 1))
            ctx.fill(CGRect(x: i * width / 20, y: 0, width: width / 20, height: height))
        }
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil)!
        let props: [CFString: Any] = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: taken],
                                      kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "iPhone Test"]]
        CGImageDestinationAddImage(dest, ctx.makeImage()!, props as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func props(_ url: URL) -> [CFString: Any] {
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
        return CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [CFString: Any]
    }

    @Test func jpegConversionKeepsResolutionAndMetadata() throws {
        let drive = try TempDrive()
        let heic = drive.root.appendingPathComponent("IMG_0001.HEIC")
        let jpg = drive.root.appendingPathComponent("IMG_0001.JPG")
        try makeHEIC(at: heic, width: 4032, height: 3024, taken: "2026:12:05 10:30:00")
        try PhotoConverter.toJPEG(heic, jpg, quality: 1.0)

        let p = props(jpg)
        #expect(p[kCGImagePropertyPixelWidth] as? Int == 4032)
        #expect(p[kCGImagePropertyPixelHeight] as? Int == 3024)
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2026:12:05 10:30:00")
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        #expect(tiff?[kCGImagePropertyTIFFModel] as? String == "iPhone Test")
        let type = CGImageSourceGetType(CGImageSourceCreateWithURL(jpg as CFURL, nil)!) as String?
        #expect(type == UTType.jpeg.identifier)
    }

    @Test func checksumsDetectAnyChange() throws {
        let drive = try TempDrive()
        let a = try drive.write("a.bin", String(repeating: "x", count: 10_000))
        let b = try drive.write("b.bin", String(repeating: "x", count: 9_999) + "y")
        let c = try drive.write("c.bin", String(repeating: "x", count: 10_000))
        #expect(sha256(a) == sha256(c))
        #expect(sha256(a) != sha256(b))
    }
}

// MARK: - Crashes, quits and unplugging

@Suite("Interruptions")
struct InterruptionTests {
    @Test func halfWrittenLedgerLineIsIgnored() throws {
        let drive = try TempDrive()
        let ledger = Ledger(root: drive.root)
        try ledger.append(key: itemKey("A.HEIC", 1), relPath: "Imports/A.HEIC")
        // Simulate power loss in the middle of writing the next line.
        let h = try FileHandle(forWritingTo: drive.root.appendingPathComponent(".iphone-import/ledger.tsv"))
        try h.seekToEnd(); try h.write(contentsOf: Data("B.HEIC|2\t2026-12-12T10:00:00Z\tImports/B.H".utf8)); try h.close()
        let m = Ledger(root: drive.root).load()
        #expect(m == [itemKey("A.HEIC", 1): "Imports/A.HEIC"])
        // The next append still produces a readable line.
        try ledger.append(key: itemKey("C.HEIC", 3), relPath: "Imports/C.HEIC")
        #expect(Ledger(root: drive.root).load()[itemKey("A.HEIC", 1)] == "Imports/A.HEIC")
    }

    @Test func cleanupIsUndoableEvenIfItStopsHalfway() throws {
        let drive = try TempDrive()
        for f in ["A", "B", "C"] { try drive.write("Keep/\(f).JPG", f); try drive.write("Extra/\(f).JPG", f) }
        let cleaner = DuplicateCleaner(root: drive.root)
        var loggedAfterFirst = 0
        _ = cleaner.run(["A", "B", "C"].map { CleanupPlan(id: $0, paths: ["Keep/\($0).JPG", "Extra/\($0).JPG"], keeper: "Keep/\($0).JPG") },
                        toTrash: false) { done, _ in
            if done == 1 {   // a crash here must not lose the record of the first move
                loggedAfterFirst = ((try? String(contentsOf: cleaner.logURL, encoding: .utf8)) ?? "").split(separator: "\n").count
            }
        }
        #expect(loggedAfterFirst == 1)
        #expect(cleaner.undoLast() == 3)
        for f in ["A", "B", "C"] { #expect(drive.exists("Extra/\(f).JPG")) }
    }

    @Test func staleDownloadsAreClearedOnNextLaunch() throws {
        let drive = try TempDrive()
        try drive.write(".iphone-import/tmp/IMG_0001.MOV", "partial")
        try drive.write(".iphone-import/ledger.tsv", "# header\n")
        #expect(Recovery.clearStaleDownloads(root: drive.root) == 1)
        #expect(!drive.exists(".iphone-import/tmp"))
        #expect(drive.exists(".iphone-import/ledger.tsv"))   // the import record is never touched
    }

    @Test func failedConversionLeavesNoPartialPhoto() throws {
        let drive = try TempDrive()
        let bad = try drive.write("broken.HEIC", "not really an image")
        let dst = drive.root.appendingPathComponent("Imports/broken.JPG")
        try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(throws: (any Error).self) {
            try PhotoConverter.toJPEGSafely(bad, dst, staging: drive.root.appendingPathComponent(".iphone-import/tmp"))
        }
        #expect(!drive.exists("Imports/broken.JPG"))
        #expect(drive.exists("broken.HEIC"))                  // source untouched
    }

    @Test func undoAfterFilesWereAlreadyRestoredByHandIsHarmless() throws {
        let drive = try TempDrive()
        try drive.write("Keep/A.JPG", "a"); try drive.write("Extra/A.JPG", "a")
        let cleaner = DuplicateCleaner(root: drive.root)
        _ = cleaner.run([CleanupPlan(id: "a", paths: ["Keep/A.JPG", "Extra/A.JPG"], keeper: "Keep/A.JPG")], toTrash: false)
        // The user moves the file back themselves, and a new file appears at the original spot.
        try FileManager.default.moveItem(at: drive.root.appendingPathComponent("\(duplicatesFolderName)/Extra/A.JPG"),
                                         to: drive.root.appendingPathComponent("Elsewhere.JPG"))
        try drive.write("Extra/A.JPG", "new file")
        #expect(cleaner.undoLast() == 0)
        #expect(drive.read("Extra/A.JPG") == "new file")       // never overwritten
    }
}
