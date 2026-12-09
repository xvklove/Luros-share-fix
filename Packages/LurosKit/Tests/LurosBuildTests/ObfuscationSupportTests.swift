@testable import LurosBuild
import LurosCore
import LurosProject
import Foundation
import XCTest

/// `LUROS_OBF_STR` / `LUROS_OBF_NSSTR` rewriting: only a constant literal
/// inside the macro is replaced, comments and unrelated strings are left
/// alone, and the literal never survives as plain bytes in the expression.
final class ObfuscationSupportTests: XCTestCase {
    private let key: (Int) -> [UInt8] = { count in Array(repeating: 0x5A, count: count) }

    func testACStringBecomesAnEncryptedExpression() throws {
        let source = #"const char *s = LUROS_OBF_STR("hello");"#
        let (rewritten, count) = try ObfuscationSupport.rewriteStrings(
            in: source,
            language: .c,
            objcARC: false,
            filePath: "Sources/a.c",
            randomBytes: key,
        )
        XCTAssertEqual(count, 1)
        XCTAssertFalse(rewritten.contains("\"hello\""), rewritten)
        // 'h' ^ 0x5A is 0x32: the cipher bytes are what the object file holds.
        XCTAssertTrue(rewritten.contains("0x32"), rewritten)
        XCTAssertTrue(rewritten.contains("_b"), "the decoded bytes come from a buffer: \(rewritten)")
    }

    func testAnObjCStringLiteralBecomesAnNSString() throws {
        let source = #"NSString *s = LUROS_OBF_NSSTR("secret");"#
        let (rewritten, count) = try ObfuscationSupport.rewriteStrings(
            in: source,
            language: .objc,
            objcARC: true,
            filePath: "Sources/a.m",
            randomBytes: key,
        )
        XCTAssertEqual(count, 1)
        XCTAssertFalse(rewritten.contains("\"secret\""), rewritten)
        XCTAssertTrue(rewritten.contains("NSString"), rewritten)
        XCTAssertFalse(rewritten.contains("autorelease"), "ARC needs no autorelease: \(rewritten)")
    }

    func testASwiftStringBecomesADecodedString() throws {
        let source = #"let s = LUROS_OBF_STR("swift-secret")"#
        let (rewritten, count) = try ObfuscationSupport.rewriteStrings(
            in: source,
            language: .swift,
            objcARC: false,
            filePath: "Sources/a.swift",
            randomBytes: key,
        )
        XCTAssertEqual(count, 1)
        XCTAssertFalse(rewritten.contains("\"swift-secret\""), rewritten)
        XCTAssertTrue(rewritten.contains("String(decoding:"), rewritten)
    }

    func testCommentsAndUnrelatedStringsAreUntouched() throws {
        let source = """
        // LUROS_OBF_STR("in a comment")
        /* LUROS_OBF_NSSTR("in a block comment") */
        const char *a = "plain";
        const char *b = LUROS_OBF_STR("wrapped");
        """
        let (rewritten, count) = try ObfuscationSupport.rewriteStrings(
            in: source,
            language: .c,
            objcARC: false,
            filePath: "Sources/a.c",
            randomBytes: key,
        )
        XCTAssertEqual(count, 1)
        XCTAssertTrue(rewritten.contains(#"// LUROS_OBF_STR("in a comment")"#), rewritten)
        XCTAssertTrue(rewritten.contains(#""plain""#), rewritten)
        XCTAssertFalse(rewritten.contains(#""wrapped""#), rewritten)
    }

    /// The replacement keeps the source's line count, so a compiler
    /// diagnostic still names the line the reader wrote.
    func testTheLineCountIsKept() throws {
        let source = "\n\nconst char *s = LUROS_OBF_STR(\"x\");\n\n"
        let (rewritten, count) = try ObfuscationSupport.rewriteStrings(
            in: source,
            language: .c,
            objcARC: false,
            filePath: "Sources/a.c",
            randomBytes: key,
        )
        XCTAssertEqual(count, 1)
        XCTAssertEqual(rewritten.filter { $0 == "\n" }.count, source.filter { $0 == "\n" }.count)
    }

    func testANonLiteralIsRefused() {
        let source = #"const char *s = LUROS_OBF_STR(name);"#
        XCTAssertThrowsError(try ObfuscationSupport.rewriteStrings(
            in: source,
            language: .c,
            objcARC: false,
            filePath: "Sources/a.c",
            randomBytes: key,
        )) { error in
            XCTAssertTrue(String(describing: error).contains("constant string literal"), "\(error)")
        }
    }

    func testInterpolationInSwiftIsRefused() {
        let source = #"let s = LUROS_OBF_STR("a \(value)")"#
        XCTAssertThrowsError(try ObfuscationSupport.rewriteStrings(
            in: source,
            language: .swift,
            objcARC: false,
            filePath: "Sources/a.swift",
            randomBytes: key,
        ))
    }

    func testTheMarkerIsFoundOnlyWhereItIsUsed() {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("luros-obf-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let used = scratch.appendingPathComponent("a.c")
        let plain = scratch.appendingPathComponent("b.c")
        try? Data(#"LUROS_OBF_STR("x")"#.utf8).write(to: used)
        try? Data("int x;".utf8).write(to: plain)
        XCTAssertTrue(ObfuscationSupport.containsMarker(in: [used.path]))
        XCTAssertFalse(ObfuscationSupport.containsMarker(in: [plain.path]))
        XCTAssertTrue(ObfuscationSupport.swiftPassthroughStub.contains("func LUROS_OBF_STR"))
    }

    func testRawSwiftStringsAreUntouched() throws {
        let source = """
        let raw = #"contains "quote" and LUROS_OBF_STR("fake")"#
        let real = LUROS_OBF_STR("real-secret")
        """
        let (rewritten, count) = try ObfuscationSupport.rewriteStrings(
            in: source,
            language: .swift,
            objcARC: false,
            filePath: "Sources/a.swift",
            randomBytes: key,
        )
        XCTAssertEqual(count, 1)
        XCTAssertTrue(rewritten.contains(#"LUROS_OBF_STR("fake")"#), rewritten)
        XCTAssertFalse(rewritten.contains(#""real-secret""#), rewritten)
    }

    func testGenerateObjCMapScansSourceHeadersAndKeepsProtectedSymbols() throws {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("luros-objcmap-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: scratch.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scratch.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let root = URL(fileURLWithPath: CanonicalPath.resolve(scratch.path)!)

        let header = """
        @protocol ForwardOnly;
        @protocol SecretProtocol <NSObject>
        - (void)performSecretOperation;
        @end
        @interface PrivateAppleClass : NSObject
        - (void)privateAppleSelector:(id)arg;
        @end
        @interface SecretManager : NSObject <SecretProtocol>
        @property (nonatomic, copy) NSString *keptProp;
        @property (nonatomic, getter=isSpecialCustomState) BOOL special;
        - (void)handleInternalCommand:(id)cmd;
        @end
        @interface PrefsDetailController : NSObject
        - (void)openCustomDonationPage:(id)sender;
        @end
        @interface CustomSceneDelegate : NSObject
        @end
        @interface BridgedObjCClass : NSObject
        - (void)performBridgedAction;
        @end
        @interface HookedTarget : NSObject
        @end
        """
        let bridgedHeader = """
        #import "BridgedOnly.h"
        """
        let bridgedOnly = """
        @interface BridgedObjCClass : NSObject
        - (void)performBridgedAction;
        @end
        """
        let impl = """
        #import "SecretManager.h"
        @implementation SecretManager
        - (void)performSecretOperation {}
        - (void)handleInternalCommand:(id)cmd {}
        - (BOOL)isSpecialCustomState { return YES; }
        @end
        @implementation PrefsDetailController
        - (void)openCustomDonationPage:(id)sender {}
        @end
        @implementation CustomSceneDelegate
        @end
        @implementation BridgedObjCClass
        - (void)performBridgedAction {}
        @end
        """
        let headerURL = root.appendingPathComponent("Sources/SecretManager.h")
        let bridgeURL = root.appendingPathComponent("Sources/Bridge.h")
        let bridgedOnlyURL = root.appendingPathComponent("Sources/BridgedOnly.h")
        let implURL = root.appendingPathComponent("Sources/SecretManager.m")
        let infoPlistURL = root.appendingPathComponent("Info.plist")
        let rootPlistURL = root.appendingPathComponent("Resources/Root.plist")
        try Data(header.utf8).write(to: headerURL)
        try Data(bridgedHeader.utf8).write(to: bridgeURL)
        try Data(bridgedOnly.utf8).write(to: bridgedOnlyURL)
        try Data(impl.utf8).write(to: implURL)
        let infoPlist = try PropertyListSerialization.data(
            fromPropertyList: ["UISceneDelegateClassName": "CustomSceneDelegate"],
            format: .xml,
            options: 0
        )
        try infoPlist.write(to: infoPlistURL)
        let rootPlist = try PropertyListSerialization.data(
            fromPropertyList: ["items": [["detail": "PrefsDetailController", "action": "openCustomDonationPage:"]]],
            format: .xml,
            options: 0
        )
        try rootPlist.write(to: rootPlistURL)

        let product = try JSONDecoder().decode(
            ProjectDocument.Product.self,
            from: Data(#"{"id":"tweak","type":"dylib","name":"Tweak","sources":["Sources/*.m"],"infoPlist":"Info.plist"}"#.utf8)
        )
        let tweakFilter = try JSONDecoder().decode(
            ProjectDocument.TweakFilter.self,
            from: Data(#"{"dylib":"tweak","classes":["HookedTarget"]}"#.utf8)
        )
        let outDir = root.appendingPathComponent("work/obfuscation")
        let generated = try ObfuscationSupport.generateObjCMap(
            product: product,
            objcFiles: [(full: implURL.path, relative: "Sources/SecretManager.m")],
            projectRoot: root,
            tweakFilter: tweakFilter,
            swiftHeaderPath: nil,
            excludes: ["performSecretOperation"],
            outputDirectory: outDir,
            resourcePlistPaths: [rootPlistURL.path],
            bridgingHeaderPath: bridgeURL.path,
            headerSearchPaths: [root.appendingPathComponent("Sources").path]
        )
        let mapHeader = try String(contentsOfFile: generated.headerPath, encoding: .utf8)
        XCTAssertTrue(mapHeader.contains("#define SecretManager _l_"), mapHeader)
        XCTAssertTrue(mapHeader.contains("#define SecretProtocol _l_"), mapHeader)
        XCTAssertTrue(mapHeader.contains("#define handleInternalCommand _l_"), mapHeader)
        XCTAssertFalse(mapHeader.contains("ForwardOnly"), mapHeader)
        XCTAssertFalse(mapHeader.contains("ForwardOnl"), mapHeader)
        XCTAssertFalse(mapHeader.contains("PrivateAppleClass"), mapHeader)
        XCTAssertFalse(mapHeader.contains("privateAppleSelector"), mapHeader)
        XCTAssertFalse(mapHeader.contains("isSpecialCustomState"), mapHeader)
        XCTAssertFalse(mapHeader.contains("PrefsDetailController"), mapHeader)
        XCTAssertFalse(mapHeader.contains("openCustomDonationPage"), mapHeader)
        XCTAssertFalse(mapHeader.contains("CustomSceneDelegate"), mapHeader)
        XCTAssertFalse(mapHeader.contains("BridgedObjCClass"), mapHeader)
        XCTAssertFalse(mapHeader.contains("performBridgedAction"), mapHeader)
        XCTAssertFalse(mapHeader.contains("HookedTarget"), mapHeader)
        XCTAssertFalse(mapHeader.contains("performSecretOperation"), mapHeader)
        XCTAssertFalse(mapHeader.contains("keptProp"), mapHeader)
    }

    func testRewriteLLVMIREncryptsStringsAndPreservesProtectedSections() throws {
        let ir = """
        @.str = private unnamed_addr constant [12 x i8] c"ink.prepare\\00", section "__TEXT,__cstring,cstring_literals", align 1
        @.str.18.SWIFT_PLAIN_SECRET = private unnamed_addr constant [19 x i8] c"SWIFT_PLAIN_SECRET\\00"
        @.str.cn = private unnamed_addr constant [3 x i16] [i16 22696, i16 -26635, i16 0], section "__TEXT,__ustring", align 2
        @"\\01LOS_LOG0" = internal constant [9 x i8] c"log %d\\0A\\00", section "__TEXT,__oslogstring,cstring_literals", align 1
        @".str.20.SWIFT_LOGGER_FMT %ld" = private unnamed_addr constant [21 x i8] c"SWIFT_LOGGER_FMT %ld\\00"
        @.str.21._TtC3app11AppDelegate = private unnamed_addr constant [22 x i8] c"_TtC3app11AppDelegate\\00"
        @_DATA__TtC3app11AppDelegate = internal constant { ptr } { ptr @.str.21._TtC3app11AppDelegate }, section "__DATA, __objc_data", align 8
        @.str.blk = private unnamed_addr constant [6 x i8] c"v8@?0\\00", align 1
        @"__block_descriptor_32_e5_v8\\01?0l" = linkonce_odr hidden unnamed_addr constant { i64, ptr } { i64 0, ptr @.str.blk }, align 8
        @_ZTS9CustomErr = private unnamed_addr constant [11 x i8] c"9CustomErr\\00"
        @_ZTI9CustomErr = constant { ptr, ptr } { ptr null, ptr @_ZTS9CustomErr }, align 8
        @0 = private constant [9 x i8] c"RawValue\\00", section "__TEXT,__swift5_reflstr, regular"
        @.str.rel = private unnamed_addr constant [10 x i8] c"REL_VALUE\\00"
        @reltab = constant i32 trunc (i64 sub (i64 ptrtoint (ptr @.str.rel to i64), i64 ptrtoint (ptr @reltab to i64)) to i32)

        define ptr @get_secret() #0 {
        entry:
          %x = alloca i64, align 8
          ret ptr @.str
        }

        define ptr @get_swift() {
          call void @_os_log_impl(ptr null, ptr null, i8 0, ptr @".str.20.SWIFT_LOGGER_FMT %ld", ptr null, i32 0)
          ret ptr @.str.18.SWIFT_PLAIN_SECRET
        }

        define ptr @get_cn() {
          ret ptr @.str.cn
        }

        attributes #0 = { nounwind memory(none) readnone speculatable nosync }
        """
        let (rewritten, count) = try ObfuscationSupport.rewriteLLVMIR(in: ir, randomBytes: key)
        XCTAssertEqual(count, 3, rewritten)
        XCTAssertFalse(rewritten.contains("ink.prepare"), rewritten)
        XCTAssertFalse(rewritten.contains("SWIFT_PLAIN_SECRET"), rewritten)
        XCTAssertFalse(rewritten.contains("i16 22696, i16 -26635"), rewritten)
        XCTAssertFalse(rewritten.contains("__TEXT,__ustring"), rewritten)
        XCTAssertTrue(rewritten.contains("load volatile i16"), rewritten)
        XCTAssertTrue(rewritten.contains("store volatile i16"), rewritten)
        XCTAssertTrue(rewritten.contains("v8@?0"), rewritten)
        XCTAssertTrue(rewritten.contains("__TEXT,__oslogstring"), rewritten)
        XCTAssertTrue(rewritten.contains("SWIFT_LOGGER_FMT"), rewritten)
        XCTAssertTrue(rewritten.contains("_TtC3app11AppDelegate"), rewritten)
        XCTAssertTrue(rewritten.contains("9CustomErr"), rewritten)
        XCTAssertTrue(rewritten.contains("__TEXT,__swift5_reflstr"), rewritten)
        XCTAssertTrue(rewritten.contains("REL_VALUE"), rewritten)
        XCTAssertTrue(rewritten.contains("cmpxchg ptr"), rewritten)
        XCTAssertTrue(rewritten.contains("store atomic i8 2"), rewritten)
        XCTAssertTrue(rewritten.contains("load volatile i8"), rewritten)
        XCTAssertTrue(rewritten.contains("store volatile i8"), rewritten)
        XCTAssertTrue(rewritten.contains("@llvm.global_ctors"), rewritten)
        XCTAssertTrue(rewritten.contains("{ i32, ptr, ptr } { i32 101, ptr @__luros_str_decrypt_"), rewritten)
        XCTAssertTrue(rewritten.contains("call void @__luros_str_decrypt_"), rewritten)
        XCTAssertFalse(rewritten.contains("memory(none)"), rewritten)
        XCTAssertFalse(rewritten.contains("readnone"), rewritten)
        XCTAssertFalse(rewritten.contains("speculatable"), rewritten)
        XCTAssertFalse(rewritten.contains("nosync"), rewritten)
    }

    // MARK: - IR control-flow obfuscation

    /// A function with a join block whose `phi` has one entry per edge: every
    /// opaque branch added in front of `br label %join` has to add its own.
    private static let controlFlowIR = """
    define i32 @f(i1 %c, i32 %a, i32 %b) {
    entry:
      br i1 %c, label %left, label %right
    left:
      %sum = add i32 %a, %b
      br label %join
    right:
      %diff = sub i32 %a, %b
      br label %join
    join:
      %p = phi i32 [ %sum, %left ], [ %diff, %right ]
      %x = xor i32 %p, 7
      ret i32 %x
    }
    """

    private func controlFlowKey(_ seed: Int) -> (Int) -> [UInt8] {
        { count in Array(repeating: UInt8(truncatingIfNeeded: seed &* 37 &+ 11), count: count) }
    }

    func testControlFlowStageIsReproducibleForOneKey() throws {
        let options = ObfuscationSupport.IRControlFlowOptions(
            bogusControlFlow: true,
            instructionSubstitution: true
        )
        let first = try ObfuscationSupport.rewriteIRStage(in: Self.controlFlowIR, randomBytes: key, options: options)
        let second = try ObfuscationSupport.rewriteIRStage(in: Self.controlFlowIR, randomBytes: key, options: options)
        XCTAssertEqual(first.text, second.text)
    }

    func testOpaqueBranchAddsOnePhiEntryPerEdge() throws {
        let options = ObfuscationSupport.IRControlFlowOptions(bogusControlFlow: true)
        var sawBranch = false
        for seed in 1 ... 12 {
            let report = try ObfuscationSupport.rewriteIRStage(
                in: Self.controlFlowIR,
                randomBytes: controlFlowKey(seed),
                options: options
            )
            XCTAssertEqual(report.substitutions, 0)
            guard report.opaqueBranches > 0 else { continue }
            sawBranch = true
            XCTAssertTrue(report.text.contains("@__luros_obf_opaque = private global"), report.text)
            let phi = report.text.split(separator: "\n").first { $0.contains("= phi i32") }.map(String.init)
            XCTAssertNotNil(phi, report.text)
            for line in report.text.split(separator: "\n") where line.hasSuffix(":") && line.contains("luros.obf.") {
                let label = String(line.dropLast())
                XCTAssertTrue(phi?.contains("%\(label)") == true, report.text)
            }
            XCTAssertEqual(
                report.text.filter { $0 == "{" }.count,
                report.text.filter { $0 == "}" }.count,
                report.text
            )
        }
        XCTAssertTrue(sawBranch)
    }

    func testInstructionSubstitutionRewritesIntegerArithmetic() throws {
        let options = ObfuscationSupport.IRControlFlowOptions(instructionSubstitution: true)
        var sawSubstitution = false
        for seed in 1 ... 12 {
            let report = try ObfuscationSupport.rewriteIRStage(
                in: Self.controlFlowIR,
                randomBytes: controlFlowKey(seed),
                options: options
            )
            XCTAssertEqual(report.opaqueBranches, 0)
            guard report.substitutions > 0 else { continue }
            sawSubstitution = true
            XCTAssertTrue(report.text.contains("%luros."), report.text)
            // the result keeps its name, and the phi is not touched
            XCTAssertTrue(report.text.contains("= phi i32"), report.text)
            XCTAssertEqual(
                report.text.filter { $0 == "{" }.count,
                report.text.filter { $0 == "}" }.count,
                report.text
            )
        }
        XCTAssertTrue(sawSubstitution)
    }

    func testFunctionsWithExceptionHandlingAreLeftAlone() throws {
        let ir = """
        declare void @g()
        define void @f() personality ptr null {
        entry:
          invoke void @g() to label %ok unwind label %bad
        ok:
          br label %done
        bad:
          %lp = landingpad { ptr, i32 } cleanup
          br label %done
        done:
          ret void
        }
        """
        let options = ObfuscationSupport.IRControlFlowOptions(
            bogusControlFlow: true,
            instructionSubstitution: true
        )
        for seed in 1 ... 6 {
            let report = try ObfuscationSupport.rewriteIRStage(
                in: ir,
                randomBytes: controlFlowKey(seed),
                options: options
            )
            XCTAssertEqual(report.text, ir)
            XCTAssertEqual(report.opaqueBranches, 0)
            XCTAssertEqual(report.substitutions, 0)
        }
    }

    func testNoControlFlowOptionLeavesTheModuleAsItWas() throws {
        let report = try ObfuscationSupport.rewriteIRStage(in: Self.controlFlowIR, randomBytes: key)
        XCTAssertEqual(report.text, Self.controlFlowIR)
        XCTAssertFalse(report.changed)
    }

    func testControlFlowWithoutStringEncryptionLeavesStringsPlaintext() throws {
        let ir = """
        @.str = private unnamed_addr constant [6 x i8] c"hello\\00", align 1
        define i32 @f(i32 %a, i32 %b) {
        entry:
          %s = add i32 %a, %b
          br label %done
        done:
          %p = phi i32 [ %s, %entry ]
          ret i32 %p
        }
        """
        let options = ObfuscationSupport.IRControlFlowOptions(
            bogusControlFlow: true,
            instructionSubstitution: true
        )
        let report = try ObfuscationSupport.rewriteIRStage(
            in: ir,
            encryptStrings: false,
            randomBytes: controlFlowKey(3),
            options: options
        )
        XCTAssertEqual(report.strings, 0)
        XCTAssertTrue(report.text.contains(#"c"hello\00""#), report.text)
        XCTAssertFalse(report.text.contains("store volatile"), report.text)
    }

    func testAssignedInvokeAndOversizedMulShiftAreSkipped() throws {
        let invokeIR = """
        declare i32 @g()
        define i32 @f() personality ptr null {
        entry:
          %v = invoke i32 @g() to label %ok unwind label %bad
        ok:
          ret i32 %v
        bad:
          %lp = landingpad { ptr, i32 } cleanup
          ret i32 0
        }
        """
        let options = ObfuscationSupport.IRControlFlowOptions(
            bogusControlFlow: true,
            instructionSubstitution: true
        )
        let invokeReport = try ObfuscationSupport.rewriteIRStage(
            in: invokeIR,
            encryptStrings: false,
            randomBytes: controlFlowKey(2),
            options: options
        )
        XCTAssertEqual(invokeReport.text, invokeIR)

        let mulIR = """
        define i8 @m(i8 %x) {
        entry:
          %r = mul i8 %x, 255
          ret i8 %r
        }
        """
        for seed in 1 ... 12 {
            let mulReport = try ObfuscationSupport.rewriteIRStage(
                in: mulIR,
                encryptStrings: false,
                randomBytes: controlFlowKey(seed),
                options: ObfuscationSupport.IRControlFlowOptions(instructionSubstitution: true)
            )
            XCTAssertFalse(mulReport.text.contains("shl i8"), mulReport.text)
        }
    }
}
