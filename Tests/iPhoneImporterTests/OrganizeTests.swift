import Testing
import Foundation
@testable import iPhoneImporter

private func d(_ s: String) -> Date {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
    return f.date(from: s)!
}

private func photo(_ rel: String, _ date: String?, at cell: (Double, Double)? = nil, faces: Int = 0,
                   kind: MediaKind = .photo) -> MediaInfo {
    MediaInfo(rel: rel, kind: kind, date: date.map(d), lat: cell?.0, lon: cell?.1, faces: faces)
}

private let home = (33.2, -97.1), teton = (43.8, -110.8)
private let places = ["33.2,-97.1": "Denton, TX", "43.8,-110.8": "Grand Teton NP"]

@Suite("Organize planning")
struct OrganizePlanTests {
    @Test func sortsIntoYearMonthAndType() {
        let infos = [photo("a/IMG_1.HEIC", "2026-05-03"), photo("a/IMG_2.MOV", "2026-05-04", kind: .video),
                     photo("a/IMG_3.PNG", "2026-06-01", kind: .screenshot), photo("a/IMG_4.JPG", "2026-06-02", faces: 4)]
        let m = OrganizePlanner.plan(infos, places: [:], options: OrganizeOptions(placeNames: false))
        #expect(m.map(\.to) == ["Photos & Videos/2026/2026-05/Photos/IMG_1.HEIC",
                                "Photos & Videos/2026/2026-05/Videos/IMG_2.MOV",
                                "Photos & Videos/2026/2026-06/Screenshots/IMG_3.PNG",
                                "Photos & Videos/2026/2026-06/Group photos/IMG_4.JPG"])
    }

    @Test func placeNamesSkipHome() {
        // Home shows up month after month; the trip is one big month.
        var infos = (1...6).flatMap { mo in (0..<5).map { photo("x/H\(mo)-\($0).JPG", "2026-0\(mo)-0\($0 + 1)", at: home) } }
        infos += (0..<40).map { photo("x/T\($0).JPG", "2026-07-0\($0 % 9 + 1)", at: teton) }
        let to = Set(OrganizePlanner.plan(infos, places: places, options: OrganizeOptions()).map { ($0.to as NSString).deletingLastPathComponent })
        #expect(to.contains("Photos & Videos/2026/2026-07 - Grand Teton NP/Photos"))
        #expect(to.contains("Photos & Videos/2026/2026-02/Photos"))
    }

    @Test func aTripAloneIsNotHome() {
        let trip = (0..<40).map { photo("x/T\($0).JPG", "2026-07-0\($0 % 9 + 1)", at: teton) }
        #expect(OrganizePlanner.plan(trip, places: places, options: OrganizeOptions()).first?.to
                == "Photos & Videos/2026/2026-07 - Grand Teton NP/Photos/T0.JPG")
        // A small import at home uses the home found on an earlier run.
        let atHome = (0..<8).map { photo("x/H\($0).JPG", "2026-08-0\($0 + 1)", at: home) }
        #expect(OrganizePlanner.plan(atHome, places: places, options: OrganizeOptions(), knownHome: "Denton, TX").first?.to
                == "Photos & Videos/2026/2026-08/Photos/H0.JPG")
    }

    @Test func reusesExistingMonthFolder() {
        let m = OrganizePlanner.plan([photo("new/IMG_9.HEIC", "2026-05-20")], places: [:], options: OrganizeOptions(),
                                     existingFolders: ["2026/2026-05": "2026/2026-05 - Grand Teton NP"])
        #expect(m.first?.to == "Photos & Videos/2026/2026-05 - Grand Teton NP/Photos/IMG_9.HEIC")
    }

    @Test func sidecarsFollowTheirPhoto() {
        let infos = [photo("a/IMG_0001.HEIC", "2026-05-03", faces: 3),
                     photo("a/IMG_E0001.AAE", "2020-01-01", kind: .sidecar),
                     photo("a/DJI_1.MP4", "2026-07-01", kind: .video), photo("a/DJI_1.LRF", nil, kind: .sidecar)]
        let to = Dictionary(uniqueKeysWithValues: OrganizePlanner.plan(infos, places: [:], options: OrganizeOptions(placeNames: false)).map { ($0.from, $0.to) })
        #expect(to["a/IMG_E0001.AAE"] == "Photos & Videos/2026/2026-05/Group photos/IMG_E0001.AAE")
        #expect(to["a/DJI_1.LRF"] == "Photos & Videos/2026/2026-07/Videos/DJI_1.LRF")
    }

    @Test func nameClashesAreNumberedIgnoringCase() {
        let infos = [photo("a/IMG_1.JPG", "2026-05-03"), photo("b/img_1.jpg", "2026-05-04"), photo("c/IMG_2.JPG", "2026-05-05")]
        let m = OrganizePlanner.plan(infos, places: [:], options: OrganizeOptions(placeNames: false),
                                     exists: { $0.lowercased() == "photos & videos/2026/2026-05/photos/img_2.jpg" })
        #expect(m.map(\.to) == ["Photos & Videos/2026/2026-05/Photos/IMG_1.JPG",
                                "Photos & Videos/2026/2026-05/Photos/img_1_1.jpg",
                                "Photos & Videos/2026/2026-05/Photos/IMG_2_1.JPG"])
    }

    @Test func alreadyInPlaceIsNotMoved() {
        let m = OrganizePlanner.plan([photo("Photos & Videos/2026/2026-05/Photos/IMG_1.JPG", "2026-05-03")],
                                     places: [:], options: OrganizeOptions(placeNames: false),
                                     exists: { _ in true })
        #expect(m.isEmpty)
    }

    @Test func flatAndUnknownDate() {
        var o = OrganizeOptions(placeNames: false); o.layout = .flat; o.splitByType = false
        #expect(OrganizePlanner.plan([photo("a/X.JPG", "2026-05-03")], places: [:], options: o).first?.to == "Photos & Videos/X.JPG")
        #expect(OrganizePlanner.plan([photo("a/Y.JPG", nil)], places: [:], options: OrganizeOptions(placeNames: false)).first?.to
                == "Photos & Videos/Unknown Date/Photos/Y.JPG")
    }

    @Test func helpers() {
        #expect(OrganizePlanner.pairStem("IMG_E1234.HEIC") == "IMG_1234")
        #expect(OrganizePlanner.pairStem("IMG_1234 1.AAE") == "IMG_1234")
        #expect(OrganizePlanner.cellKey(43.76317, -110.76157) == "43.8,-110.8")
        #expect(MediaInspector.parseISO6709("+34.0522-118.2437+089.000/")! == (34.0522, -118.2437))
        #expect(!isOrganizable("Movie.mkv") && isOrganizable("IMG_1.HEIC") && isOrganizable("DJI_1.LRF") && !isOrganizable("notes.txt"))
    }
}

@Suite("Organize moving")
struct OrganizeMoveTests {
    @Test func movesLogsAndUndoes() throws {
        let drive = try TempDrive()
        try drive.write("iPhone Imports/2026/2026-05/IMG_1.HEIC", "one")
        try drive.write("iPhone Imports/2026/2026-05/._IMG_1.HEIC", "finder info")
        try drive.write("Loose.JPG", "two")
        let org = Organizer(root: drive.root)
        let r = org.run([OrganizeMove(from: "iPhone Imports/2026/2026-05/IMG_1.HEIC", to: "P/2026/2026-05/Photos/IMG_1.HEIC"),
                         OrganizeMove(from: "Loose.JPG", to: "P/2026/2026-05/Photos/Loose.JPG")])
        #expect(r == OrganizeResult(moved: 2, errors: 0))
        #expect(drive.read("P/2026/2026-05/Photos/IMG_1.HEIC") == "one")
        #expect(drive.exists("P/2026/2026-05/Photos/._IMG_1.HEIC"))
        #expect(!drive.exists("iPhone Imports"))            // emptied folders are removed
        #expect(org.canUndo)

        #expect(org.undoLast() == 2)
        #expect(drive.read("iPhone Imports/2026/2026-05/IMG_1.HEIC") == "one")
        #expect(drive.read("Loose.JPG") == "two")
        #expect(!drive.exists("P"))
        #expect(!org.canUndo)
    }

    @Test func neverOverwrites() throws {
        let drive = try TempDrive()
        try drive.write("a/IMG_1.JPG", "new")
        try drive.write("P/IMG_1.JPG", "existing")
        _ = Organizer(root: drive.root).run([OrganizeMove(from: "a/IMG_1.JPG", to: "P/IMG_1.JPG")])
        #expect(drive.read("P/IMG_1.JPG") == "existing")
        #expect(drive.read("P/IMG_1_1.JPG") == "new")
    }
}

@Suite("Originals")
struct OriginalsTests {
    @Test func earlierConvertedCopyCountsAsImported() {
        let taken = Date(timeIntervalSince1970: 1_780_000_000)
        #expect(ConvertedCopy.stem("IMG_1234.HEIC") == ConvertedCopy.stem("img_1234.JPG"))
        #expect(ConvertedCopy.match(taken: taken, candidates: [("a/IMG_1234.JPG", taken.addingTimeInterval(1))]) == "a/IMG_1234.JPG")
        // Same number, different shot (iPhone numbering wraps): not a match.
        #expect(ConvertedCopy.match(taken: taken, candidates: [("old/IMG_1234.JPG", taken.addingTimeInterval(-86_400 * 400))]) == nil)
        #expect(ConvertedCopy.match(taken: .distantPast, candidates: [("a/IMG_1234.JPG", .distantPast)]) == nil)
    }
}
