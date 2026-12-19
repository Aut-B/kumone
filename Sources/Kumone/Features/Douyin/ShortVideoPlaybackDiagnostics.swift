#if os(iOS)
import Foundation
import os

/// 短视频播放链路的取证日志。
///
/// #388 之后 6S 上 TikTok 仍然「不缓存就播不了」，凭推理分不清是
/// 「headers 没进 AVURLAsset」「probe 全灭回退直链」「直链本身 403」中的哪一环。
/// 这里把每一项播放决策落成一行可导出的证据：用了哪种地址、发的是什么 UA、
/// 最终地址带最终请求头探测回来的状态码。
///
/// 只存元数据（最近 60 条），不含媒体与 cookie，6S 无负担。
enum ShortVideoPlaybackDiagnostics {
    private static let log = Logger(subsystem: "sb.moe.kumone", category: "shortvideo")

    /// 自带时间格式：`DateFormatter.shortClock` 在 Collector 里是 fileprivate，
    /// 跨文件取不到（#389 CI 首跑编译错）。
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    nonisolated(unsafe) private static var lines: [String] = []
    private static let lock = NSLock()

    static var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    static func record(_ line: String) {
        let stamp = clock.string(from: Date())
        let entry = "\(stamp) \(line)"
        lock.lock()
        lines.append(entry)
        if lines.count > 60 { lines.removeFirst(lines.count - 60) }
        lock.unlock()
        log.info("\(line, privacy: .public)")
    }

    static func clear() {
        lock.lock()
        lines.removeAll()
        lock.unlock()
    }
}
#endif