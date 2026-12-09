import LurosCore
import XCTest

/// One naming rule for a built package: the file a build leaves behind, and
/// the name a package repository holds it by.
final class PackageFileNameTests: XCTestCase {
    func testDistributionNameNamesTheTargetAndConventionOnly() {
        XCTAssertEqual(
            PackageFileName.distribution(package: "com.fluoxetine.luros", version: "1.0.4", flavor: "rootless"),
            "com.fluoxetine.luros-1.0.4-rootless-arm64e.deb",
        )
        XCTAssertEqual(
            PackageFileName.distribution(package: "com.fluoxetine.luros", version: "1.0.4", flavor: "roothide"),
            "com.fluoxetine.luros-1.0.4-roothide-arm64e.deb",
        )
    }

    func testAnEpochIsSpelledAsDpkgNameSpellsIt() {
        XCTAssertEqual(
            PackageFileName.distribution(package: "com.example.tweak", version: "2:1.0~beta+1", flavor: "roothide"),
            "com.example.tweak-2%3a1.0~beta+1-roothide-arm64e.deb",
        )
        XCTAssertEqual(
            PackageFileName.legacy(package: "com.example.tweak", version: "2:1.0~beta+1", architecture: "iphoneos-arm64"),
            "com.example.tweak_2%3a1.0~beta+1_iphoneos-arm64.deb",
        )
    }

    func testRepositoryNameIsUnchanged() {
        XCTAssertEqual(
            PackageFileName.legacy(package: "com.example.tweak", version: "1.0", architecture: "iphoneos-arm64e"),
            "com.example.tweak_1.0_iphoneos-arm64e.deb",
        )
    }

    func testFieldsThatCannotNameAFileAreRefused() {
        XCTAssertNil(PackageFileName.distribution(package: "", version: "1.0", flavor: "rootless"))
        XCTAssertNil(PackageFileName.distribution(package: "com.example.x", version: "", flavor: "rootless"))
        XCTAssertNil(PackageFileName.distribution(package: "../x", version: "1.0", flavor: "rootless"))
        XCTAssertNil(PackageFileName.distribution(package: "com.example.x", version: "1 0", flavor: "rootless"))
        XCTAssertNil(PackageFileName.distribution(package: ".hidden", version: "1.0", flavor: "rootless"))
        XCTAssertNil(PackageFileName.distribution(package: "com.example.x", version: "1.0", flavor: "iphoneos-arm64"))
        XCTAssertNil(PackageFileName.legacy(package: "com.example.x", version: "1.0", architecture: ""))
        XCTAssertNil(PackageFileName.legacy(package: "com.example.x", version: "1.0", architecture: "a/b"))
    }

    /// The two names differ in their separators only, so a package shared
    /// under one is the same package as the one a repository holds.
    func testTheTwoNamesNeverCollide() {
        let package = "com.example.tweak"
        for flavor in ["rootless", "roothide"] {
            let architecture = flavor == "rootless" ? "iphoneos-arm64" : "iphoneos-arm64e"
            let built = PackageFileName.distribution(package: package, version: "1.0", flavor: flavor)
            let held = PackageFileName.legacy(package: package, version: "1.0", architecture: architecture)
            XCTAssertNotEqual(built, held)
            XCTAssertNotNil(built)
            XCTAssertNotNil(held)
        }
    }
}
