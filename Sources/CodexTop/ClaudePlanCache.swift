import CodexTopCore
import CryptoKit
import CZstd
import Foundation
import zlib

/// 读取 Claude 桌面版设置页和侧栏已经收到的用量。只计算这两个精确缓存键，不枚举缓存或访问网络。
enum ClaudePlanCache {
    private struct Usage: Decodable {
        struct Limit: Decodable {
            let utilization: Double?
            let resets_at: String?

            func window(_ minutes: Int) -> QuotaWindow? {
                guard let used = utilization, (0...100).contains(used) else { return nil }
                var reset: Date?
                if let resets_at {
                    reset = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(resets_at))
                        ?? (try? Date.ISO8601FormatStyle().parse(resets_at))
                    guard reset != nil else { return nil }
                }
                return QuotaWindow(minutes: minutes, usedPercent: used, resetsAt: reset)
            }
        }
        let five_hour: Limit?
        let seven_day: Limit?
    }

    static func samples(directory: URL, organization: String) -> [QuotaSnapshot] {
        guard UUID(uuidString: organization) != nil else { return [] }
        let folder = directory.appendingPathComponent("Cache.noindex/Cache_Data", isDirectory: true)
        guard folder.resolvingSymlinksInPath().path == folder.standardizedFileURL.path else { return [] }
        return ["via=plan&pace=1", "cedar_ember=1&skip_spend=1"].compactMap { query in
            let key = Data("1/0/https://claude.ai/api/organizations/\(organization)/usage?\(query)".utf8)
            // Chromium Simple Cache 只用这 8 字节定位文件。读取后仍要核对完整键、摘要和两段校验和。
            let name = Insecure.SHA1.hash(data: key).prefix(8).reversed().map { String(format: "%02x", $0) }.joined() + "_0"
            let url = folder.appendingPathComponent(name)
            guard let data = ClaudeQuotaReader.readFile(url, limit: 256 * 1024) else { return nil }
            return parse(data, key: key)
        }
    }

    /// 仅支持已经核实的 v5 单文件布局。先限定偏移，再解码正文；更新中或格式变化直接放弃该条。
    private static func parse(_ data: Data, key: Data) -> QuotaSnapshot? {
        func number<T: FixedWidthInteger>(_ offset: Int) -> T {
            data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
        }
        func validStream(_ bytes: Data, end: Int, flags: UInt32) -> Bool {
            let checksum = bytes.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(bytes.count)) }
            return number(end) == UInt64(0xf4fa6f45970d41d8) && number(end + 8) == flags
                && number(end + 12) == UInt32(checksum)
        }
        let bodyStart = 24 + key.count
        let footer = data.count - 24, digest = footer - 32
        guard digest >= bodyStart + 24 + 40,
              number(0) == UInt64(0xfcfb6d1ba7725c30), number(8) == UInt32(5),
              number(12) == UInt32(key.count), data[24..<bodyStart] == key,
              data[digest..<footer].elementsEqual(SHA256.hash(data: key)) else { return nil }
        let metaStart = digest - Int(number(footer + 16) as UInt32)
        let bodyEnd = metaStart - 24
        guard bodyEnd > bodyStart, metaStart + 40 <= digest,
              validStream(data[metaStart..<digest], end: footer, flags: 3),
              validStream(data[bodyStart..<bodyEnd], end: bodyEnd, flags: 1) else { return nil }

        // 使用响应时间与服务器 Date 互验。缓存访问时间、文件修改时间都不代表额度刷新。
        let received = Date(timeIntervalSince1970: Double(number(metaStart + 20) as Int64) / 1_000_000 - 11_644_473_600)
        let headerStart = metaStart + 40
        let headerEnd = headerStart + Int(number(metaStart + 36) as UInt32)
        guard headerEnd <= digest else { return nil }
        let headers = data[headerStart..<headerEnd].split(separator: 0)
        guard let status = headers.first, String(decoding: status, as: UTF8.self).split(separator: " ").prefix(2) == ["HTTP/1.1", "200"] else { return nil }
        func header(_ name: String) -> String? {
            guard let value = headers.first(where: { $0.starts(with: name.utf8) }) else { return nil }
            return String(decoding: value.dropFirst(name.utf8.count), as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard header("content-type:")?.split(separator: ";").first == "application/json",
              let date = header("date:"), let server = formatter.date(from: date),
              abs(received.timeIntervalSince(server)) < 120 else { return nil }

        let body = data[bodyStart..<bodyEnd]
        let json: Data
        switch header("content-encoding:") {
        case "zstd":
            guard let decoded = decompress(body) else { return nil }
            json = decoded
        case nil, "identity": json = body
        default: return nil
        }
        guard let value = try? JSONDecoder().decode(Usage.self, from: json) else { return nil }
        let windows = [value.five_hour?.window(300), value.seven_day?.window(10_080)].compactMap { $0 }
        return windows.isEmpty ? nil : QuotaSnapshot(observedAt: received, windows: windows, origin: .account)
    }

    /// 与任务记录共用有内存上限的解码器，只接受一个完整的小型响应。
    private static func decompress(_ data: Data) -> Data? {
        guard let decoder = ctz_create() else { return nil }
        defer { ctz_destroy(decoder) }
        var output = Data(count: 256 * 1024), consumed = 0, written = 0
        let result = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { buffer in
                ctz_step(decoder, input.baseAddress, input.count, &consumed, buffer.baseAddress, buffer.count, &written)
            }
        }
        guard result == 1, consumed == data.count else { return nil }
        return output.prefix(written)
    }
}
