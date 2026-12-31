import Foundation
import XCTest
#if os(iOS)
import Combine
#endif
@testable import MusePad

final class SpaceMovieFormatTests: XCTestCase {
    func testMovieTypesAreSharedWithThePickerAndUnsupportedVideoNeverGetsAReadBudget() throws {
        XCTAssertEqual(SpaceInput.movieFormats, ["mp4", "m4v", "3gp"])
        for action in [false, true] {
            for ext in SpaceInput.movieFormats {
                XCTAssertEqual(try SpaceInput.limit(for: ext, widget: false, action: action), 24 * SpaceInput.mib)
            }
            for path in ["room.webm", "/scenes/Night.WEBM", "sandbox://workspace/art/move.WebM"] {
                let ext = try SpaceInput.suffix(path)
                XCTAssertThrowsError(try SpaceInput.limit(for: ext, widget: false, action: action)) {
                    XCTAssertEqual(($0 as? RoomFailure)?.reason, SpaceInput.unsupportedMovie.reason)
                }
            }
            XCTAssertThrowsError(try SpaceInput.limit(for: "mov", widget: false, action: action))
        }
        XCTAssertThrowsError(try SpaceInput.limit(for: "webm", widget: true)) {
            XCTAssertEqual(($0 as? RoomFailure)?.reason, SpaceInput.unsupported.reason)
        }
        XCTAssertThrowsError(try SpaceInput.suffix("room/../secret.webm"))
        XCTAssertThrowsError(try SpaceInput.suffix("room%2fsecret.webm"))
    }

    func testExportInstructionsFitTheChannelAndExplainRenamingInEachLanguage() {
        XCTAssertTrue(SpaceInput.unsupportedMovie.reason.hasSuffix(SpaceInput.movieAdvice(in: .english)))
        XCTAssertLessThanOrEqual(SpaceInput.unsupportedMovie.reason.count, 180)
        for language in CabinLanguage.allCases {
            let text = SpaceInput.movieAdvice(in: language)
            for part in ["WebM", "H.264", "MP4",
                         language.select("export", "書き出し", "导出", "輸出"),
                         language.select("import the new file", "新しいファイルを読み込", "导入新文件", "匯入新檔案"),
                         language.select("Renaming", "拡張子", "扩展名", "副檔名")] {
                XCTAssertTrue(text.contains(part), part)
            }
        }
    }

    #if os(iOS)
    @MainActor func testBothCommandsRefuseWebMBeforeTransferOrFileAccessWithoutMaskingInvalidRequests() async throws {
        let f = RoomFixture()
        defer { f.close() }
        var downloads = 0
        var reservations = 0
        f.bus.download = { _, _ in
            downloads += 1
            throw RoomFailure("Unexpected download")
        }
        let observer = f.model.$transfer.sink { if $0 != nil { reservations += 1 } }
        defer { observer.cancel() }
        let commands: [(SpaceOperation, RoomCommand.Object)] = [
            (.background, ["path": "day.webm"]),
            (.background, ["path": "/scenes/night.WEBM", "time": "night"]),
            (.add, ["name": "wave", "path": "sandbox://workspace/motion/clip.WebM"])
        ]
        for (operation, fields) in commands {
            do {
                _ = try await f.command(operation, fields)
                XCTFail("Unsupported video was installed")
            } catch let failure as RoomFailure {
                XCTAssertEqual(failure.reason, SpaceInput.unsupportedMovie.reason)
            }
        }
        // A provider returning an unavailable file still gets format advice
        // without ever attempting to read the security-scoped URL.
        let absent = f.root.appendingPathComponent("absent.WeBm")
        do {
            _ = try await f.model.receive(.day, source: .picker(absent))
            XCTFail("Accepted an unsupported file")
        } catch let failure as RoomFailure {
            XCTAssertEqual(failure.reason, SpaceInput.unsupportedMovie.reason)
        }
        let invalid: [(SpaceOperation, RoomCommand.Object)] = [
            (.background, ["path": "day.webm", "time": "dusk"]),
            (.background, ["path": "room/../secret.webm"]),
            (.add, ["name": "invalid/name", "path": "clip.webm"])
        ]
        for (operation, fields) in invalid {
            do {
                _ = try await f.command(operation, fields)
                XCTFail("Accepted an invalid request")
            } catch let failure as RoomFailure {
                XCTAssertNotEqual(failure.reason, SpaceInput.unsupportedMovie.reason)
            }
        }
        f.change(owner: nil)
        do {
            _ = try await f.command(.background, ["path": "day.webm"])
            XCTFail("Accepted an unpaired command")
        } catch let failure as RoomFailure {
            XCTAssertNotEqual(failure.reason, SpaceInput.unsupportedMovie.reason)
        }
        XCTAssertEqual(downloads, 0)
        XCTAssertEqual(reservations, 0)
        XCTAssertNil(f.model.transfer)
    }
    #endif
}
