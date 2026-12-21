import Foundation
import XCTest
import CodexTopCore
@testable import CodexTop

@MainActor
final class ClaudeQuotaReaderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    /// 只在独立目录生成合成桌面版样本。
    private func fixture(_ samples: String, version: Int = 2) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"lastActiveOrgUuid":"selected"}"#.utf8).write(to: folder.appendingPathComponent("config.json"))
        let history = #"{"version":\#(version),"samples":[\#(samples)]}"#
        try Data(history.utf8).write(to: folder.appendingPathComponent("plan-usage-history.json"))
        return folder
    }

    /// 从当前组织取真实的五小时与七日使用比例，不把额度之外的消费或模型配额混入。
    func testAccountWindowsAndObservationTime() async throws {
        let folder = try fixture("""
        {"org":"selected","t":1899999999500,"u":{"fh":23.7,"sd":90,"so":1,"xu":45}},
        {"org":"other","t":1900000000000,"u":{"fh":2,"sd":3}}
        """)
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = await ClaudeQuotaReader(directory: folder).snapshot(now: now)
        let snapshot = try XCTUnwrap(result)
        XCTAssertEqual(snapshot.origin, .account)
        XCTAssertEqual(snapshot.observedAt, now.addingTimeInterval(-0.5))
        XCTAssertEqual(snapshot.windows.count, 2)
        XCTAssertEqual(snapshot.fiveHour?.remainingPercent, 76)
        XCTAssertEqual(snapshot.weekly?.remainingPercent, 10)
        XCTAssertNil(snapshot.fiveHour?.resetsAt)
        XCTAssertNil(snapshot.weekly?.resetsAt)
    }

    /// 最近一次缺一个窗口时只返回另一个；新样本不合法时不复用文件中之前的值。
    func testDoesNotMixSamplesOrReuseFailedReads() async throws {
        let folder = try fixture("""
        {"org":"selected","t":1899999999500,"u":{"fh":2,"sd":71}},
        {"org":"selected","t":1900000000000,"u":{"fh":100}}
        """)
        defer { try? FileManager.default.removeItem(at: folder) }
        let reader = ClaudeQuotaReader(directory: folder)
        let result = await reader.snapshot(now: now)
        XCTAssertEqual(result?.windows.count, 1)
        XCTAssertEqual(result?.fiveHour?.remainingPercent, 0)
        XCTAssertNil(result?.weekly)
        let history = folder.appendingPathComponent("plan-usage-history.json")
        try Data("{".utf8).write(to: history)
        let malformed = await reader.snapshot(now: now)
        XCTAssertNil(malformed)
        try FileManager.default.removeItem(at: history)
        let missing = await reader.snapshot(now: now)
        XCTAssertNil(missing)
    }

    /// 组织切换、历史数据过期、未来采样、无效值和不支持的版本都不能当成当前账号额度。
    func testStaleFutureForeignAndInvalidSamples() async throws {
        for (version, sample) in [
            (2, #"{"org":"other","t":1900000000000,"u":{"sd":0}}"#),
            (2, #"{"org":"selected","t":1899998800000,"u":{"fh":0}}"#),
            (2, #"{"org":"selected","t":1900000000001,"u":{"fh":0}}"#),
            (2, #"{"org":"selected","t":1900000000000,"u":{"fh":-1,"sd":101}}"#),
            (2, #"{"org":"selected","t":1900000000000,"u":{"xu":91}}"#),
            (3, #"{"org":"selected","t":1900000000000,"u":{"fh":0}}"#)
        ] {
            let folder = try fixture(sample, version: version)
            defer { try? FileManager.default.removeItem(at: folder) }
            let result = await ClaudeQuotaReader(directory: folder).snapshot(now: now)
            XCTAssertNil(result)
        }
    }
}
