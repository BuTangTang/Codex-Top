import CodexTopCore
import CryptoKit
import Foundation
import XCTest
import zlib
@testable import CodexTop

@MainActor
final class ClaudePlanCacheTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_841_384) // 2026-12-21 08:23:04 UTC
    private let org = "12345678-1234-4123-8123-123456789abc"
    private let both = """
    {"five_hour":{"utilization":9.0,"resets_at":"2026-12-21T11:50:00+00:00"},
     "seven_day":{"utilization":7.0,"resets_at":"2026-12-28T00:00:00+00:00"}}
    """

    /// 每个测试独立构造目录及当前组织，不访问真实桌面版。
    private func fixture() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Cache.noindex/Cache_Data"),
                                               withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"lastActiveOrgUuid":"\#(org)"}"#.utf8).write(to: folder.appendingPathComponent("config.json"))
        return folder
    }

    /// 按 Chromium 缓存键构造合成条目，响应时间和 HTTP 日期使用同一时钟。
    @discardableResult
    private func writeResponse(_ json: String, in folder: URL, at date: Date, orgID: String? = nil,
                               alternate: Bool = false, compressed: Bool = false) throws -> URL {
        let query = alternate ? "cedar_ember=1&skip_spend=1" : "via=plan&pace=1"
        let key = Data("1/0/https://claude.ai/api/organizations/\(orgID ?? org)/usage?\(query)".utf8)
        let name = Insecure.SHA1.hash(data: key).prefix(8).reversed().map { String(format: "%02x", $0) }.joined()
        let url = folder.appendingPathComponent("Cache.noindex/Cache_Data/\(name)_0")

        /// 文件头和两个流尾都使用小端整数。
        func little<T: FixedWidthInteger>(_ value: T) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        /// 校验码针对磁盘上的原始流，元数据长度只写在最后一个流尾。
        func trailer(_ stream: Data, metadata: Bool) -> Data {
            let crc = stream.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
            var result = little(UInt64(0xf4fa6f45970d41d8))
            result += little(UInt32(metadata ? 3 : 1))
            result += little(UInt32(crc))
            result += little(UInt32(metadata ? stream.count : 0))
            result += little(UInt32(0))
            return result
        }
        var body = Data(json.utf8)
        if compressed {
            // 单个 zstd raw block，避免依赖外部命令。
            var frame = Data([0x28, 0xb5, 0x2f, 0xfd, 0xa0])
            frame += little(UInt32(body.count))
            frame += little(UInt32(body.count << 3 | 1)).prefix(3)
            body = frame + body
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        var headers = "HTTP/1.1 200\0date:\(formatter.string(from: date))\0content-type:application/json\0"
        if compressed { headers += "content-encoding:zstd\0" }
        headers += "\0"
        var meta = Data(repeating: 0, count: 20)
        meta += little((Int64(date.timeIntervalSince1970) + 11_644_473_600) * 1_000_000)
        meta += Data(repeating: 0, count: 8)
        meta += little(UInt32(headers.utf8.count))
        meta += Data(headers.utf8)
        var entry = little(UInt64(0xfcfb6d1ba7725c30))
        entry += little(UInt32(5))
        entry += little(UInt32(key.count))
        entry += Data(repeating: 0, count: 8)
        entry += key + body + trailer(body, metadata: false)
        entry += meta + Data(SHA256.hash(data: key)) + trailer(meta, metadata: true)
        try entry.write(to: url)
        return url
    }

    /// 两种请求共存时读取较新的 zstd 响应，保留实际重置时间。
    func testLatestCompressedResponse() async throws {
        let folder = try fixture()
        try writeResponse(both, in: folder, at: now, alternate: true, compressed: true)
        try writeResponse(#"{"seven_day":{"utilization":80,"resets_at":null}}"#, in: folder, at: now.addingTimeInterval(-2))
        let result = await ClaudeQuotaReader(directory: folder).snapshot(now: now)
        let quota = try XCTUnwrap(result)
        XCTAssertEqual(quota.origin, .account)
        XCTAssertEqual(quota.observedAt, now)
        XCTAssertEqual(quota.fiveHour?.remainingPercent, 91)
        XCTAssertEqual(quota.weekly?.remainingPercent, 93)
        XCTAssertEqual(quota.fiveHour?.resetsAt, now.addingTimeInterval(12_416))
        XCTAssertEqual(quota.weekly?.resetsAt, ISO8601DateFormatter().date(from: "2026-12-28T00:00:00Z"))
    }

    /// 历史采样和缓存响应整份择新，不向最新记录补齐缺少的窗口或重置时间。
    func testHistoryAndResponseNeverMixWindows() async throws {
        let folder = try fixture(), reader = ClaudeQuotaReader(directory: folder)
        let history = #"{"version":2,"samples":[{"org":"\#(org)","t":1797841383000,"u":{"sd":20}}]}"#
        try Data(history.utf8).write(to: folder.appendingPathComponent("plan-usage-history.json"))
        try writeResponse(both, in: folder, at: now.addingTimeInterval(-2))
        let first = await reader.snapshot(now: now)
        XCTAssertEqual(first?.windows, [QuotaWindow(minutes: 10_080, usedPercent: 20)])
        try writeResponse(#"{"five_hour":{"utilization":100,"resets_at":null}}"#, in: folder, at: now)
        let second = await reader.snapshot(now: now)
        XCTAssertEqual(second?.windows, [QuotaWindow(minutes: 300, usedPercent: 100)])
    }

    /// 到达重置边界后只丢弃相应窗口。未来及满二十分钟的响应都不可用。
    func testExpiryAndResetBoundaries() async throws {
        let folder = try fixture(), reader = ClaudeQuotaReader(directory: folder)
        try writeResponse(both.replacingOccurrences(of: "11:50:00", with: "08:23:04"), in: folder, at: now.addingTimeInterval(-1))
        let result = await reader.snapshot(now: now)
        XCTAssertNil(result?.fiveHour)
        XCTAssertEqual(result?.weekly?.remainingPercent, 93)
        for offset in [-1_200.0, 1.0] {
            try writeResponse(both, in: folder, at: now.addingTimeInterval(offset))
            let invalid = await reader.snapshot(now: now)
            XCTAssertNil(invalid)
        }
    }

    /// 同名文件不能替代完整键校验，另一个组织的有效条目也不能复用。
    func testForeignKeyUnderExpectedFileName() async throws {
        let folder = try fixture()
        let target = try writeResponse(both, in: folder, at: now)
        let foreign = try writeResponse(both, in: folder, at: now, orgID: "aaaaaaaa-1234-4123-8123-123456789abc")
        try Data(contentsOf: foreign).write(to: target)
        let result = await ClaudeQuotaReader(directory: folder).snapshot(now: now)
        XCTAssertNil(result)
    }

    /// 被改写的合法 JSON、元数据校验错误和截断条目均不可发布。
    func testCorruptedCacheIsNotPublished() async throws {
        let folder = try fixture(), reader = ClaudeQuotaReader(directory: folder)
        let url = try writeResponse(both, in: folder, at: now)
        let entry = try Data(contentsOf: url)
        var body = entry, meta = entry
        let digit = try XCTUnwrap(body.range(of: Data("9.0".utf8)))
        body[digit.lowerBound] = 0x38
        meta[entry.count - 12] ^= 1
        for invalid in [body, meta, Data(entry.dropLast())] {
            try invalid.write(to: url)
            let result = await reader.snapshot(now: now)
            XCTAssertNil(result)
        }
    }
}
