import Foundation
import CryptoKit

final class DownloadedLedgerStore: ObservableObject {
    static let shared = DownloadedLedgerStore()

    @Published private(set) var revision: Int = 0

    private let defaults = UserDefaults.standard
    private let storageKey = "omnisaver_downloaded_ledger_v1"
    private let maxEntries = 2000
    private let syncQueue = DispatchQueue(label: "com.omnisaver.downloadedLedger.sync")

    private var orderedKeys: [String]
    private var keySet: Set<String>

    private init() {
        let saved = defaults.stringArray(forKey: storageKey) ?? []
        let trimmed = saved.count > maxEntries ? Array(saved.suffix(maxEntries)) : saved
        self.orderedKeys = trimmed
        self.keySet = Set(trimmed)
    }

    static func computeStreamKey(url: String, platform: SocialPlatform, mediaType: MediaType) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)

        if let regex = try? NSRegularExpression(pattern: #"[?&]efg=([^&"'\s]+)"#, options: []),
           let match = regex.firstMatch(
               in: trimmed,
               options: [],
               range: NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
           ),
           match.numberOfRanges >= 2,
           let efgRange = Range(match.range(at: 1), in: trimmed) {
            let rawEfg = String(trimmed[efgRange])
            let urlDecoded = rawEfg.removingPercentEncoding ?? rawEfg
            var base64 = urlDecoded
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            let rem = base64.count % 4
            if rem > 0 {
                base64.append(String(repeating: "=", count: 4 - rem))
            }
            if let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let videoId: String = {
                    if let str = json["video_id"] as? String {
                        return str.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if let num = json["video_id"] as? NSNumber {
                        return num.stringValue
                    }
                    return ""
                }()
                if !videoId.isEmpty && videoId != "0" {
                    return "\(platform.rawValue)_efg_\(videoId)_\(mediaType.rawValue)"
                }
            }
        }

        let noQuery = trimmed
            .components(separatedBy: "?").first?
            .components(separatedBy: "#").first ?? trimmed
        let parsed = URL(string: noQuery)
        let host = (parsed?.host ?? "unknown").lowercased()
        let pathParts = (parsed?.pathComponents ?? [])
            .filter { $0 != "/" && !$0.isEmpty }
        let tail = pathParts.suffix(2).joined(separator: "/")
        let sanitizedTail = tail
            .replacingOccurrences(of: #"[^A-Za-z0-9._/\-]+"#, with: "_", options: .regularExpression)
        var rawKey = sanitizedTail.isEmpty ? host : "\(host)/\(sanitizedTail)"
        if rawKey.count > 96 {
            let digest = SHA256.hash(data: Data(rawKey.utf8))
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            rawKey = String(hex.prefix(24))
        }
        return "\(platform.rawValue)_path_\(rawKey)_\(mediaType.rawValue)"
    }

    func isDownloaded(option: MediaOption, platform: SocialPlatform) -> Bool {
        isDownloaded(url: option.url, platform: platform, mediaType: option.mediaType)
    }

    func isDownloaded(url: String, platform: SocialPlatform, mediaType: MediaType) -> Bool {
        let key = Self.computeStreamKey(url: url, platform: platform, mediaType: mediaType)
        return syncQueue.sync {
            keySet.contains(key)
        }
    }

    func markDownloaded(url: String, platform: SocialPlatform, mediaType: MediaType) {
        let key = Self.computeStreamKey(url: url, platform: platform, mediaType: mediaType)
        var didChange = false
        syncQueue.sync {
            if !keySet.contains(key) {
                orderedKeys.append(key)
                keySet.insert(key)
                if orderedKeys.count > maxEntries {
                    let overflow = orderedKeys.count - maxEntries
                    let removed = orderedKeys.prefix(overflow)
                    for oldKey in removed {
                        keySet.remove(oldKey)
                    }
                    orderedKeys.removeFirst(overflow)
                }
                defaults.set(orderedKeys, forKey: storageKey)
                didChange = true
            }
        }
        if didChange {
            DispatchQueue.main.async {
                self.revision += 1
            }
        }
    }

    func countDownloaded(options: [MediaOption], platform: SocialPlatform) -> Int {
        options.filter { isDownloaded(option: $0, platform: platform) }.count
    }
}
