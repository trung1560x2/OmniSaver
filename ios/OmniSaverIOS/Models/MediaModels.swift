import Foundation

enum SocialPlatform: String, CaseIterable, Codable, Identifiable {
    case facebook = "FACEBOOK"
    case instagram = "INSTAGRAM"
    case tiktok = "TIKTOK"
    case douyin = "DOUYIN"
    case youtube = "YOUTUBE"
    case pinterest = "PINTEREST"
    case reddit = "REDDIT"
    case xTwitter = "X_TWITTER"
    case threads = "THREADS"
    case unknown = "UNKNOWN"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .facebook: return "Facebook"
        case .instagram: return "Instagram"
        case .tiktok: return "TikTok"
        case .douyin: return "Douyin"
        case .youtube: return "YouTube"
        case .pinterest: return "Pinterest"
        case .reddit: return "Reddit"
        case .xTwitter: return "X (Twitter)"
        case .threads: return "Threads"
        case .unknown: return "Web Media"
        }
    }

    var shortName: String {
        switch self {
        case .facebook: return "Facebook"
        case .instagram: return "Instagram"
        case .tiktok: return "TikTok"
        case .douyin: return "Douyin"
        case .youtube: return "YouTube"
        case .pinterest: return "Pinterest"
        case .reddit: return "Reddit"
        case .xTwitter: return "X"
        case .threads: return "Threads"
        case .unknown: return "Web"
        }
    }

    var loginUrl: String {
        switch self {
        case .facebook: return "https://m.facebook.com/"
        case .instagram: return "https://www.instagram.com/accounts/login/"
        case .tiktok: return "https://www.tiktok.com/login"
        case .douyin: return "https://www.douyin.com/"
        case .youtube: return "https://accounts.google.com/ServiceLogin?service=youtube"
        case .pinterest: return "https://www.pinterest.com/login/"
        case .reddit: return "https://www.reddit.com/login/"
        case .xTwitter: return "https://x.com/i/flow/login"
        case .threads: return "https://www.threads.net/login"
        case .unknown: return "https://www.facebook.com/"
        }
    }

    var cookieDomainKeywords: [String] {
        switch self {
        case .facebook: return ["facebook.com", "fb.com"]
        case .instagram: return ["instagram.com"]
        case .tiktok: return ["tiktok.com"]
        case .douyin: return ["douyin.com", "iesdouyin.com"]
        case .youtube: return ["youtube.com", "google.com", "youtu.be"]
        case .pinterest: return ["pinterest.com", "pinimg.com"]
        case .reddit: return ["reddit.com", "redd.it"]
        case .xTwitter: return ["x.com", "twitter.com"]
        case .threads: return ["threads.net", "threads.com", "instagram.com"]
        case .unknown: return []
        }
    }

    static var supportedPlatforms: [SocialPlatform] {
        [.facebook, .tiktok, .douyin, .instagram, .youtube, .pinterest, .reddit, .xTwitter, .threads]
    }
}

enum MediaType: String, Codable, Hashable {
    case video = "VIDEO"
    case audio = "AUDIO"
    case image = "IMAGE"
}

struct MediaOption: Identifiable, Hashable, Codable {
    var id: String { "\(url)|\(qualityLabel)|\(audioUrl ?? "")" }
    let url: String
    let qualityLabel: String
    let fileExtension: String
    let mediaType: MediaType
    let isHighestQuality: Bool
    let isNoWatermark: Bool
    let customHeaders: [String: String]
    let audioUrl: String?

    init(
        url: String,
        qualityLabel: String,
        fileExtension: String = "mp4",
        mediaType: MediaType = .video,
        isHighestQuality: Bool = false,
        isNoWatermark: Bool = true,
        customHeaders: [String: String] = [:],
        audioUrl: String? = nil
    ) {
        self.url = url
        self.qualityLabel = qualityLabel
        self.fileExtension = fileExtension
        self.mediaType = mediaType
        self.isHighestQuality = isHighestQuality
        self.isNoWatermark = isNoWatermark
        self.customHeaders = customHeaders
        self.audioUrl = audioUrl
    }
}

struct ExtractedMediaInfo: Identifiable, Hashable {
    let id = UUID()
    let originalUrl: String
    let platform: SocialPlatform
    let title: String
    let author: String
    let thumbnailUrl: String
    let durationSeconds: Int
    let options: [MediaOption]

    var formattedDuration: String {
        guard durationSeconds > 0 else { return "HD" }
        let mins = durationSeconds / 60
        let secs = durationSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    var bestOption: MediaOption? {
        options.first(where: { $0.isHighestQuality }) ?? options.first
    }

    var batchDownloadOptions: [MediaOption] {
        let pattern = #"(?:Story|Slide|Video|Ảnh(?:\s*gốc)?(?:\s*HD)?)\s*#(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        var bestByIndex: [Int: MediaOption] = [:]
        for option in options {
            let label = option.qualityLabel
            let nsRange = NSRange(label.startIndex..<label.endIndex, in: label)
            guard let match = regex.firstMatch(in: label, options: [], range: nsRange),
                  match.numberOfRanges >= 2,
                  let idxRange = Range(match.range(at: 1), in: label),
                  let idx = Int(label[idxRange]) else {
                continue
            }
            if bestByIndex[idx] == nil {
                bestByIndex[idx] = option
            }
        }
        guard bestByIndex.count >= 2 else { return [] }
        return bestByIndex.keys.sorted().compactMap { bestByIndex[$0] }
    }
}

struct DownloadedItem: Identifiable, Codable, Hashable {
    let id: String
    let title: String
    let platformName: String
    let qualityLabel: String
    let fileName: String
    let localRelativePath: String
    let fileSizeBytes: Int64
    let createdAt: Date
    let savedToPhotos: Bool
    let mediaType: MediaType
    let isPrivateVault: Bool

    init(
        id: String,
        title: String,
        platformName: String,
        qualityLabel: String,
        fileName: String,
        localRelativePath: String,
        fileSizeBytes: Int64,
        createdAt: Date,
        savedToPhotos: Bool,
        mediaType: MediaType,
        isPrivateVault: Bool = false
    ) {
        self.id = id
        self.title = title
        self.platformName = platformName
        self.qualityLabel = qualityLabel
        self.fileName = fileName
        self.localRelativePath = localRelativePath
        self.fileSizeBytes = fileSizeBytes
        self.createdAt = createdAt
        self.savedToPhotos = savedToPhotos
        self.mediaType = mediaType
        self.isPrivateVault = isPrivateVault
    }

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case platformName
        case qualityLabel
        case fileName
        case localRelativePath
        case fileSizeBytes
        case createdAt
        case savedToPhotos
        case mediaType
        case isPrivateVault
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.platformName = try container.decode(String.self, forKey: .platformName)
        self.qualityLabel = try container.decode(String.self, forKey: .qualityLabel)
        self.fileName = try container.decode(String.self, forKey: .fileName)
        self.localRelativePath = try container.decode(String.self, forKey: .localRelativePath)
        self.fileSizeBytes = try container.decode(Int64.self, forKey: .fileSizeBytes)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.savedToPhotos = try container.decode(Bool.self, forKey: .savedToPhotos)
        self.mediaType = try container.decode(MediaType.self, forKey: .mediaType)
        self.isPrivateVault = try container.decodeIfPresent(Bool.self, forKey: .isPrivateVault) ?? false
    }

    var fileURL: URL {
        let baseDir: URL = isPrivateVault
            ? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            : FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return baseDir.appendingPathComponent(localRelativePath)
    }

    var formattedSize: String {
        let mb = Double(fileSizeBytes) / (1024.0 * 1024.0)
        if mb >= 1.0 {
            return String(format: "%.2f MB", mb)
        } else {
            let kb = max(1.0, Double(fileSizeBytes) / 1024.0)
            return String(format: "%.0f KB", kb)
        }
    }
}

enum UrlDetector {
    static func extractFirstUrl(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"https?://[^\s"'<>]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return trimmed.hasPrefix("http") ? trimmed : nil
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        if let match = regex.firstMatch(in: trimmed, options: [], range: range),
           let swiftRange = Range(match.range, in: trimmed) {
            var candidate = String(trimmed[swiftRange])
            while let last = candidate.last, ".,;!)']".contains(last) {
                candidate.removeLast()
            }
            return candidate
        }
        return trimmed.hasPrefix("http") ? trimmed : nil
    }

    static func extractAllUrls(_ input: String) -> [String] {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let pattern = #"https?://[^\s"'<>]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return trimmed.hasPrefix("http") ? [trimmed] : []
        }

        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let matches = regex.matches(in: trimmed, options: [], range: range)

        var seenCleaned = Set<String>()
        var results: [String] = []

        for match in matches {
            guard let swiftRange = Range(match.range, in: trimmed) else { continue }
            var candidate = String(trimmed[swiftRange])
            while let last = candidate.last, ".,;!)']\"".contains(last) {
                candidate.removeLast()
            }
            guard !candidate.isEmpty else { continue }
            let normalized = cleanUrl(candidate)
            if seenCleaned.insert(normalized).inserted {
                results.append(candidate)
            }
        }
        return results
    }

    static func cleanUrl(_ rawUrl: String) -> String {
        let extracted = extractFirstUrl(rawUrl) ?? rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: extracted) else {
            return extracted
        }
        let trackingParams: Set<String> = [
            "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content",
            "igshid", "igsh", "fbclid", "s", "t", "_r", "is_from_webapp", "sender_device"
        ]
        if let queryItems = components.queryItems, !queryItems.isEmpty {
            let filtered = queryItems.filter { !trackingParams.contains($0.name.lowercased()) }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        return components.url?.absoluteString ?? extracted
    }

    static func detectPlatform(_ url: String) -> SocialPlatform {
        let lower = url.lowercased()
        if lower.contains("facebook.com") || lower.contains("fb.watch") || lower.contains("fb.com") {
            return .facebook
        }
        if lower.contains("instagram.com") || lower.contains("instagr.am") {
            return .instagram
        }
        if lower.contains("douyin.com") || lower.contains("iesdouyin.com") {
            return .douyin
        }
        if lower.contains("tiktok.com") {
            return .tiktok
        }
        if lower.contains("youtube.com") || lower.contains("youtu.be") {
            return .youtube
        }
        if lower.contains("pinterest.") || lower.contains("pin.it") {
            return .pinterest
        }
        if lower.contains("reddit.com") || lower.contains("redd.it") || lower.contains("v.redd.it") {
            return .reddit
        }
        if lower.contains("twitter.com") || lower.contains("x.com") || lower.contains("t.co/") {
            return .xTwitter
        }
        if lower.contains("threads.net") || lower.contains("threads.com") {
            return .threads
        }
        return .unknown
    }
}
