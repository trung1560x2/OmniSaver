import Foundation
import Photos
import UIKit

@MainActor
final class OmniDownloadManager: ObservableObject {
    static let shared = OmniDownloadManager()

    private static let defaultUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    private static let historyStorageKey = "omnisaver_downloaded_items_v1"

    @Published var isDownloading: Bool = false
    @Published var progress: Double = 0.0
    @Published var statusMessage: String = ""
    @Published var downloadedItems: [DownloadedItem] = []
    @Published var lastPhotoPermissionDenied: Bool = false
    @Published var lastFailedBatchItems: [MediaOption] = []
    @Published var lastFailedMediaInfo: ExtractedMediaInfo? = nil

    private init() {
        ensureDownloadsDirectoryExists()
        ensureVaultDirectoryExists()
        loadHistory()
    }

    // MARK: - Directory & History Management

    var downloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("OmniSaver", isDirectory: true)
    }

    var privateVaultDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("OmniSaverVault", isDirectory: true)
    }

    private func ensureDownloadsDirectoryExists() {
        try? FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
    }

    private func ensureVaultDirectoryExists() {
        var dir = privateVaultDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? dir.setResourceValues(resourceValues)
    }

    func loadHistory() {
        ensureDownloadsDirectoryExists()
        ensureVaultDirectoryExists()
        let fm = FileManager.default
        var loaded: [DownloadedItem] = []

        if let data = UserDefaults.standard.data(forKey: Self.historyStorageKey),
           let decoded = try? JSONDecoder().decode([DownloadedItem].self, from: data) {
            loaded = decoded.filter { fm.fileExists(atPath: $0.fileURL.path) }
        }

        // Index any existing media files in Documents/OmniSaver and Application Support/OmniSaverVault not yet in history
        let scanTargets: [(directory: URL, relativePrefix: String, isVault: Bool)] = [
            (downloadsDirectory, "OmniSaver", false),
            (privateVaultDirectory, "OmniSaverVault", true)
        ]

        for target in scanTargets {
            let knownNames = Set(loaded.filter { $0.isPrivateVault == target.isVault }.map { $0.fileName })
            if let fileURLs = try? fm.contentsOfDirectory(
                at: target.directory,
                includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
                options: [.skipsHiddenFiles]
            ) {
                for url in fileURLs {
                    let name = url.lastPathComponent
                    guard !knownNames.contains(name) else { continue }
                    let ext = url.pathExtension.lowercased()
                    guard ["mp4", "m4a", "mp3", "jpg", "jpeg", "png", "webp"].contains(ext) else { continue }

                    let attrs = try? fm.attributesOfItem(atPath: url.path)
                    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    let created = (attrs?[.creationDate] as? Date) ?? Date()
                    let mediaType: MediaType = (ext == "m4a" || ext == "mp3")
                        ? .audio
                        : (["jpg", "jpeg", "png", "webp"].contains(ext) ? .image : .video)

                    let recovered = DownloadedItem(
                        id: UUID().uuidString,
                        title: url.deletingPathExtension().lastPathComponent,
                        platformName: "OmniSaver",
                        qualityLabel: mediaType == .audio ? "Audio" : "HD",
                        fileName: name,
                        localRelativePath: "\(target.relativePrefix)/\(name)",
                        fileSizeBytes: size,
                        createdAt: created,
                        savedToPhotos: false,
                        mediaType: mediaType,
                        isPrivateVault: target.isVault
                    )
                    loaded.append(recovered)
                }
            }
        }

        loaded.sort { $0.createdAt > $1.createdAt }
        downloadedItems = loaded
        persistHistory()
    }

    func moveItemToPublic(_ item: DownloadedItem) async -> DownloadedItem? {
        guard item.isPrivateVault else { return item }
        ensureDownloadsDirectoryExists()
        let fm = FileManager.default
        let sourceUrl = item.fileURL
        guard fm.fileExists(atPath: sourceUrl.path) else { return nil }

        var targetName = item.fileName
        var destUrl = downloadsDirectory.appendingPathComponent(targetName)
        if fm.fileExists(atPath: destUrl.path) {
            let stem = (targetName as NSString).deletingPathExtension
            let ext = (targetName as NSString).pathExtension
            targetName = ext.isEmpty
                ? "\(stem)_\(Int(Date().timeIntervalSince1970))"
                : "\(stem)_\(Int(Date().timeIntervalSince1970)).\(ext)"
            destUrl = downloadsDirectory.appendingPathComponent(targetName)
        }

        do {
            try fm.moveItem(at: sourceUrl, to: destUrl)
        } catch {
            return nil
        }

        let savedToPhotos = await saveToPhotoLibraryIfApplicable(fileURL: destUrl, mediaType: item.mediaType)
        let updated = DownloadedItem(
            id: item.id,
            title: item.title,
            platformName: item.platformName,
            qualityLabel: item.qualityLabel,
            fileName: targetName,
            localRelativePath: "OmniSaver/\(targetName)",
            fileSizeBytes: item.fileSizeBytes,
            createdAt: item.createdAt,
            savedToPhotos: savedToPhotos,
            mediaType: item.mediaType,
            isPrivateVault: false
        )

        if let idx = downloadedItems.firstIndex(where: { $0.id == item.id }) {
            downloadedItems[idx] = updated
        } else {
            downloadedItems.insert(updated, at: 0)
        }
        persistHistory()
        return updated
    }

    func deleteItem(_ item: DownloadedItem) {
        try? FileManager.default.removeItem(at: item.fileURL)
        downloadedItems.removeAll { $0.id == item.id }
        persistHistory()
    }

    private func persistHistory() {
        if let encoded = try? JSONEncoder().encode(downloadedItems) {
            UserDefaults.standard.set(encoded, forKey: Self.historyStorageKey)
        }
    }

    // MARK: - Download & ISO-BMFF Muxing Pipeline

    func startDownload(
        mediaInfo: ExtractedMediaInfo,
        option: MediaOption,
        saveToPrivateVault: Bool = false
    ) async throws -> DownloadedItem {
        ensureDownloadsDirectoryExists()
        ensureVaultDirectoryExists()
        isDownloading = true
        progress = 0.02
        statusMessage = "Đang khởi tạo kết nối tải xuống..."

        defer {
            isDownloading = false
        }

        let item = try await performSingleDownload(
            mediaInfo: mediaInfo,
            option: option,
            statusPrefix: "",
            progressStart: 0.0,
            progressSpan: 1.0,
            saveToPrivateVault: saveToPrivateVault
        )

        progress = 1.0
        if saveToPrivateVault {
            statusMessage = "Đã tải xong & cất vào Kho Bí mật 🔒!"
        } else {
            statusMessage = item.savedToPhotos
                ? "Đã tải xong & lưu vào Thư viện Ảnh!"
                : "Đã tải xong vào thư mục OmniSaver!"
        }

        return item
    }

    func startDownloadBatch(
        mediaInfo: ExtractedMediaInfo,
        options: [MediaOption],
        saveToPrivateVault: Bool = false
    ) async throws -> [DownloadedItem] {
        guard !options.isEmpty else {
            throw NSError(
                domain: "OmniDownloadManager",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "Không có mục nào trong danh sách tải hàng loạt."]
            )
        }

        ensureDownloadsDirectoryExists()
        ensureVaultDirectoryExists()
        lastFailedBatchItems = []
        lastFailedMediaInfo = nil
        isDownloading = true
        progress = 0.01
        statusMessage = "Đang chuẩn bị tải trọn bộ \(options.count) Story / Video..."

        defer {
            isDownloading = false
        }

        var downloadedBatch: [DownloadedItem] = []
        var failedOptions: [MediaOption] = []
        var lastCaughtError: Error? = nil
        let totalCount = options.count
        let spanPerItem = 1.0 / Double(totalCount)

        for (idx, option) in options.enumerated() {
            let prefix = "[Story \(idx + 1)/\(totalCount)] "
            let startFrac = Double(idx) * spanPerItem
            statusMessage = "\(prefix)Đang tải \(option.qualityLabel)..."
            progress = max(0.01, startFrac)

            do {
                let item = try await performSingleDownload(
                    mediaInfo: mediaInfo,
                    option: option,
                    statusPrefix: prefix,
                    progressStart: startFrac,
                    progressSpan: spanPerItem,
                    saveToPrivateVault: saveToPrivateVault
                )
                downloadedBatch.append(item)
            } catch {
                failedOptions.append(option)
                lastCaughtError = error
            }
        }

        if !failedOptions.isEmpty {
            lastFailedBatchItems = failedOptions
            lastFailedMediaInfo = mediaInfo
        }

        if downloadedBatch.isEmpty, let err = lastCaughtError {
            throw err
        }

        progress = 1.0
        if !failedOptions.isEmpty {
            statusMessage = "Đã tải \(downloadedBatch.count)/\(totalCount) mục (\(failedOptions.count) mục lỗi có thể thử lại)."
        } else if saveToPrivateVault {
            statusMessage = "Đã tải trọn bộ \(downloadedBatch.count)/\(totalCount) mục vào Kho Bí mật 🔒!"
        } else {
            let savedCount = downloadedBatch.filter { $0.savedToPhotos }.count
            statusMessage = savedCount > 0
                ? "Đã tải trọn bộ \(downloadedBatch.count)/\(totalCount) mục & lưu vào Thư viện Ảnh!"
                : "Đã tải trọn bộ \(downloadedBatch.count)/\(totalCount) mục vào OmniSaver!"
        }

        return downloadedBatch
    }

    func startMultiUrlBatchDownload(
        urls: [String],
        saveToPrivateVault: Bool = false
    ) async -> (succeeded: [DownloadedItem], failedCount: Int) {
        guard !urls.isEmpty else {
            return ([], 0)
        }

        ensureDownloadsDirectoryExists()
        ensureVaultDirectoryExists()
        isDownloading = true
        progress = 0.01
        statusMessage = "Đang chuẩn bị tải hàng loạt \(urls.count) link..."

        defer {
            isDownloading = false
        }

        var succeeded: [DownloadedItem] = []
        var failedCount = 0
        let totalUrls = urls.count
        let urlSpan = 1.0 / Double(totalUrls)

        for (idx, rawUrl) in urls.enumerated() {
            let linkPrefix = "[Link \(idx + 1)/\(totalUrls)] "
            let urlStartFrac = Double(idx) * urlSpan
            statusMessage = "\(linkPrefix)Đang phân tích luồng Full HD..."
            progress = max(0.01, urlStartFrac)

            do {
                let info = try await MultiPlatformExtractor.shared.extract(rawInput: rawUrl)

                let optionsToDownload: [MediaOption]
                let batchCandidates = info.batchDownloadOptions
                let isStoryUrl = rawUrl.lowercased().contains("/stories/")
                let isPhotoCarousel = !batchCandidates.isEmpty &&
                    !isStoryUrl &&
                    batchCandidates.allSatisfy({ $0.mediaType == .image })
                let isMixedPostCarousel = !isStoryUrl &&
                    batchCandidates.count >= 2 &&
                    (info.platform == .instagram || info.platform == .tiktok || info.platform == .douyin || info.platform == .threads || info.platform == .xTwitter || info.platform == .reddit || info.platform == .pinterest)

                if isPhotoCarousel || isMixedPostCarousel {
                    optionsToDownload = batchCandidates
                } else if let bestOpt = info.bestOption {
                    optionsToDownload = [bestOpt]
                } else {
                    failedCount += 1
                    continue
                }

                let optCount = optionsToDownload.count
                let subSpan = urlSpan / Double(optCount)
                var linkDownloadedAny = false

                for (subIdx, opt) in optionsToDownload.enumerated() {
                    let subStartFrac = urlStartFrac + Double(subIdx) * subSpan
                    let itemNoun = opt.mediaType == .image ? "Ảnh" : "Mục"
                    let stepPrefix = optCount > 1
                        ? "\(linkPrefix)\(itemNoun) \(subIdx + 1)/\(optCount) • "
                        : linkPrefix

                    do {
                        let item = try await performSingleDownload(
                            mediaInfo: info,
                            option: opt,
                            statusPrefix: stepPrefix,
                            progressStart: subStartFrac,
                            progressSpan: subSpan,
                            saveToPrivateVault: saveToPrivateVault
                        )
                        succeeded.append(item)
                        linkDownloadedAny = true
                    } catch {
                        if optCount == 1 {
                            failedCount += 1
                        }
                    }
                }

                if optCount > 1 && !linkDownloadedAny {
                    failedCount += 1
                }
            } catch {
                failedCount += 1
            }
        }

        progress = 1.0
        let savedCount = succeeded.filter { $0.savedToPhotos }.count
        if failedCount == 0 {
            if saveToPrivateVault {
                statusMessage = "Đã tải xong \(succeeded.count) mục từ \(totalUrls) link vào Kho Bí mật 🔒!"
            } else {
                statusMessage = savedCount > 0
                    ? "Đã tải xong \(succeeded.count) mục từ \(totalUrls) link & lưu vào Ảnh!"
                    : "Đã tải xong \(succeeded.count) mục từ \(totalUrls) link vào OmniSaver!"
            }
        } else {
            statusMessage = "Hoàn tất: Tải thành công \(succeeded.count) mục (\(failedCount)/\(totalUrls) link lỗi)."
        }

        return (succeeded, failedCount)
    }

    private func performSingleDownload(
        mediaInfo: ExtractedMediaInfo,
        option: MediaOption,
        statusPrefix: String,
        progressStart: Double,
        progressSpan: Double,
        saveToPrivateVault: Bool = false
    ) async throws -> DownloadedItem {
        let safeFileName = buildSafeFileName(mediaInfo: mediaInfo, option: option)
        let targetDirectory = saveToPrivateVault ? privateVaultDirectory : downloadsDirectory
        let relativePrefix = saveToPrivateVault ? "OmniSaverVault" : "OmniSaver"
        let finalFile = targetDirectory.appendingPathComponent(safeFileName)
        let fm = FileManager.default
        try? fm.removeItem(at: finalFile)

        let tempDir = fm.temporaryDirectory.appendingPathComponent("omnisaver_dash_temp", isDirectory: true)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let pairedAudioUrl = option.audioUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requiresDashMux = option.mediaType == .video && !pairedAudioUrl.isEmpty

        if requiresDashMux {
            let uniqueToken = UUID().uuidString.prefix(8)
            let tempVideo = tempDir.appendingPathComponent("dash_video_\(uniqueToken).mp4")
            let tempAudio = tempDir.appendingPathComponent("dash_audio_\(uniqueToken).m4a")
            defer {
                try? fm.removeItem(at: tempVideo)
                try? fm.removeItem(at: tempAudio)
            }

            // 1. Download Video stream (0% -> 72% of span)
            statusMessage = "\(statusPrefix)Đang tải luồng Video \(option.qualityLabel)..."
            let videoRequest = try buildConfiguredRequest(
                urlString: option.url,
                platform: mediaInfo.platform,
                customHeaders: option.customHeaders,
                mediaType: .video
            )
            try await downloadFileWithRetry(
                request: videoRequest,
                destination: tempVideo,
                statusPrefix: statusPrefix
            ) { [weak self] frac in
                Task { @MainActor in
                    guard let self = self else { return }
                    let localProgress = min(0.72, max(0.02, frac * 0.72))
                    self.progress = min(0.99, progressStart + localProgress * progressSpan)
                }
            }

            if !isValidMp4ContainerFile(at: tempVideo) {
                throw NSError(
                    domain: "OmniDownloadManager",
                    code: -6,
                    userInfo: [NSLocalizedDescriptionKey: "Luồng video Story không hợp lệ hoặc cần đăng nhập lại qua Trình duyệt Riêng tư."]
                )
            }

            // 2. Download Audio stream (72% -> 90% of span)
            statusMessage = "\(statusPrefix)Đang tải luồng âm thanh gốc M4A..."
            progress = min(0.99, progressStart + 0.73 * progressSpan)
            var audioDownloadedOk = false
            if let audioRequest = try? buildConfiguredRequest(
                urlString: pairedAudioUrl,
                platform: mediaInfo.platform,
                customHeaders: option.customHeaders,
                mediaType: .audio
            ) {
                do {
                    try await downloadFileWithRetry(
                        request: audioRequest,
                        destination: tempAudio,
                        statusPrefix: statusPrefix
                    ) { [weak self] frac in
                        Task { @MainActor in
                            guard let self = self else { return }
                            let localProgress = min(0.90, max(0.72, 0.72 + frac * 0.18))
                            self.progress = min(0.99, progressStart + localProgress * progressSpan)
                        }
                    }
                    audioDownloadedOk = fm.fileExists(atPath: tempAudio.path) && isValidMp4ContainerFile(at: tempAudio)
                } catch {
                    audioDownloadedOk = false
                }
            }

            // 3. Mux Video + Audio via IsoBmffMp4Muxer (90% -> 97% of span)
            progress = min(0.99, progressStart + 0.91 * progressSpan)
            statusMessage = "\(statusPrefix)Đang ghép kênh Video Full HD + Âm thanh gốc..."
            var muxedOk = false
            if audioDownloadedOk {
                muxedOk = await IsoBmffMp4Muxer.muxVideoAndAudio(
                    videoFile: tempVideo,
                    audioFile: tempAudio,
                    outputFile: finalFile
                )
            }

            if !muxedOk || !fm.fileExists(atPath: finalFile.path) || fileSize(at: finalFile) < 1024 {
                try? fm.removeItem(at: finalFile)
                try fm.copyItem(at: tempVideo, to: finalFile)
            }
            progress = min(0.99, progressStart + 0.97 * progressSpan)
        } else {
            // Single stream download (0% -> 95% of span)
            let uniqueToken = UUID().uuidString.prefix(8)
            let tempSingle = tempDir.appendingPathComponent("single_\(uniqueToken).\(option.fileExtension)")
            defer {
                try? fm.removeItem(at: tempSingle)
            }

            statusMessage = "\(statusPrefix)Đang tải \(option.qualityLabel)..."
            let request = try buildConfiguredRequest(
                urlString: option.url,
                platform: mediaInfo.platform,
                customHeaders: option.customHeaders,
                mediaType: option.mediaType
            )
            try await downloadFileWithRetry(
                request: request,
                destination: tempSingle,
                statusPrefix: statusPrefix
            ) { [weak self] frac in
                Task { @MainActor in
                    guard let self = self else { return }
                    let localProgress = min(0.95, max(0.02, frac * 0.95))
                    self.progress = min(0.99, progressStart + localProgress * progressSpan)
                }
            }

            try? fm.removeItem(at: finalFile)
            try fm.moveItem(at: tempSingle, to: finalFile)

            if option.mediaType == .video && !isValidMp4ContainerFile(at: finalFile) {
                try? fm.removeItem(at: finalFile)
                throw NSError(
                    domain: "OmniDownloadManager",
                    code: -6,
                    userInfo: [NSLocalizedDescriptionKey: "Tệp video tải về không hợp lệ hoặc cần đăng nhập lại qua Trình duyệt Riêng tư."]
                )
            }

            if option.mediaType == .image {
                let data = try Data(contentsOf: finalFile)
                let prefixStr = String(decoding: data.prefix(256), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if prefixStr.hasPrefix("<!doctype") || prefixStr.hasPrefix("<html") || prefixStr.hasPrefix("<head") ||
                    prefixStr.contains("<!doctype html") || prefixStr.contains("<html") {
                    try? fm.removeItem(at: finalFile)
                    throw NSError(
                        domain: "OmniDownloadManager",
                        code: -4,
                        userInfo: [NSLocalizedDescriptionKey: "Máy chủ yêu cầu đăng nhập hoặc chặn tải ảnh này. Hãy mở Trình duyệt Riêng tư để đăng nhập lại."]
                    )
                }

                guard let image = UIImage(data: data) else {
                    try? fm.removeItem(at: finalFile)
                    throw NSError(
                        domain: "OmniDownloadManager",
                        code: -5,
                        userInfo: [NSLocalizedDescriptionKey: "Dữ liệu tải về không phải tệp ảnh hợp lệ."]
                    )
                }

                let isJpeg = data.count >= 2 && data[0] == 0xFF && data[1] == 0xD8
                let isPng = data.count >= 4 && data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47
                if !isJpeg && !isPng {
                    if let jpegData = image.jpegData(compressionQuality: 0.95) {
                        try jpegData.write(to: finalFile, options: .atomic)
                    }
                }
            }

            progress = min(0.99, progressStart + 0.97 * progressSpan)
        }

        let finalSize = fileSize(at: finalFile)
        guard fm.fileExists(atPath: finalFile.path), finalSize > 512 else {
            throw NSError(
                domain: "OmniDownloadManager",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Tệp tải về bị rỗng hoặc không hợp lệ."]
            )
        }

        // 4. Save to iOS Photos Library if public Video/Image (97% -> 100% of span)
        let savedToPhotos: Bool
        if saveToPrivateVault {
            savedToPhotos = false
        } else {
            statusMessage = "\(statusPrefix)Đang lưu vào Thư viện Ảnh..."
            savedToPhotos = await saveToPhotoLibraryIfApplicable(fileURL: finalFile, mediaType: option.mediaType)
        }

        let baseTitle = mediaInfo.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(mediaInfo.platform.displayName) Video"
            : mediaInfo.title

        let resolvedItemTitle: String = {
            let pattern = #"^((?:Story|Slide|Video|Ảnh\s*Slide)\s*#\d+)"#
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(
                   in: option.qualityLabel,
                   options: [],
                   range: NSRange(option.qualityLabel.startIndex..<option.qualityLabel.endIndex, in: option.qualityLabel)
               ),
               let prefixRange = Range(match.range(at: 1), in: option.qualityLabel) {
                let tagPrefix = String(option.qualityLabel[prefixRange])
                let lowerBase = baseTitle.lowercased()
                let lowerTag = tagPrefix.lowercased()
                if !lowerBase.hasPrefix(lowerTag + " ") && !lowerBase.hasPrefix(lowerTag + "/") && lowerBase != lowerTag {
                    return "\(tagPrefix) • \(baseTitle)"
                }
            }
            return baseTitle
        }()

        let item = DownloadedItem(
            id: UUID().uuidString,
            title: resolvedItemTitle,
            platformName: mediaInfo.platform.displayName,
            qualityLabel: option.qualityLabel,
            fileName: safeFileName,
            localRelativePath: "\(relativePrefix)/\(safeFileName)",
            fileSizeBytes: finalSize,
            createdAt: Date(),
            savedToPhotos: savedToPhotos,
            mediaType: option.mediaType,
            isPrivateVault: saveToPrivateVault
        )

        DownloadedLedgerStore.shared.markDownloaded(
            url: option.url,
            platform: mediaInfo.platform,
            mediaType: option.mediaType
        )
        downloadedItems.insert(item, at: 0)
        persistHistory()

        return item
    }

    // MARK: - Helpers

    private func extractStreamUniqueToken(from urlString: String) -> String {
        if let regex = try? NSRegularExpression(pattern: #"[?&]efg=([^&"'\s]+)"#, options: []),
           let match = regex.firstMatch(
               in: urlString,
               options: [],
               range: NSRange(urlString.startIndex..<urlString.endIndex, in: urlString)
           ),
           match.numberOfRanges >= 2,
           let efgRange = Range(match.range(at: 1), in: urlString) {
            let rawEfg = String(urlString[efgRange])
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
                if let vidStr = json["video_id"] as? String, !vidStr.isEmpty {
                    return String(vidStr.suffix(5))
                } else if let vidNum = json["video_id"] as? NSNumber {
                    return String(vidNum.stringValue.suffix(5))
                }
            }
        }

        let basePath = urlString.components(separatedBy: "?").first ?? urlString
        var hash: UInt64 = 5381
        for byte in basePath.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        return String(format: "%05d", hash % 100_000)
    }

    private func foldVietnameseToAscii(_ text: String) -> String {
        let replacedD = text
            .replacingOccurrences(of: "đ", with: "d")
            .replacingOccurrences(of: "Đ", with: "D")
        return replacedD.applyingTransform(.stripDiacritics, reverse: false) ?? replacedD
    }

    private func buildSafeFileName(mediaInfo: ExtractedMediaInfo, option: MediaOption) -> String {
        let platformPrefix: String = {
            switch mediaInfo.platform {
            case .facebook: return "Facebook"
            case .instagram: return "Instagram"
            case .tiktok: return "TikTok"
            case .douyin: return "Douyin"
            case .youtube: return "YouTube"
            case .pinterest: return "Pinterest"
            case .reddit: return "Reddit"
            case .xTwitter: return "X"
            case .threads: return "Threads"
            case .unknown: return "Other"
            }
        }()

        let foldedTitle = foldVietnameseToAscii(mediaInfo.title)
        let rawTitle = foldedTitle
            .replacingOccurrences(of: #"[^A-Za-z0-9]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let clippedTitle = String(rawTitle.prefix(32)).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let safeTitle = clippedTitle.isEmpty ? "Media" : clippedTitle

        let strippedQuality = option.qualityLabel.replacingOccurrences(
            of: #"\s*\((?:MP4|JPG|JPEG|PNG|M4A|MP3|Cover)\)\s*$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        let foldedQuality = foldVietnameseToAscii(strippedQuality)
        let rawQuality = foldedQuality
            .replacingOccurrences(of: #"[^A-Za-z0-9]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let clippedQuality = String(rawQuality.prefix(26)).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let qualityFallback: String = {
            switch option.mediaType {
            case .video: return "Video"
            case .image: return "Anh"
            case .audio: return "Audio"
            }
        }()
        let safeQuality = clippedQuality.isEmpty ? qualityFallback : clippedQuality

        let cleanExt = option.fileExtension
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            .lowercased()
        let finalExt: String
        if !cleanExt.isEmpty {
            finalExt = cleanExt
        } else {
            switch option.mediaType {
            case .video: finalExt = "mp4"
            case .audio: finalExt = "m4a"
            case .image: finalExt = "jpg"
            }
        }

        let streamToken = extractStreamUniqueToken(from: option.url)
        return "\(platformPrefix)_\(safeTitle)_\(safeQuality)_\(streamToken).\(finalExt)"
    }

    private func buildConfiguredRequest(
        urlString: String,
        platform: SocialPlatform,
        customHeaders: [String: String],
        mediaType: MediaType = .video
    ) throws -> URLRequest {
        let sanitizedUrlString = urlString
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedUrl = URL(string: sanitizedUrlString)
            ?? sanitizedUrlString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap { URL(string: $0) }
        guard let url = resolvedUrl else {
            throw NSError(
                domain: "OmniDownloadManager",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "Đường dẫn tải xuống không hợp lệ: \(urlString)"]
            )
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        request.httpMethod = "GET"
        request.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        if mediaType == .image {
            request.setValue("image/jpeg,image/png,image/*;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        } else {
            request.setValue("*/*", forHTTPHeaderField: "Accept")
        }
        request.setValue("en-US,en;q=0.9,vi;q=0.8", forHTTPHeaderField: "Accept-Language")

        let defaultReferer = defaultReferer(for: platform)
        if !defaultReferer.isEmpty {
            request.setValue(defaultReferer, forHTTPHeaderField: "Referer")
        }

        let storedCookie = AuthCookieStore.shared.getEffectiveCookie(for: platform, targetUrl: sanitizedUrlString)
        if !storedCookie.isEmpty {
            request.setValue(storedCookie, forHTTPHeaderField: "Cookie")
        }

        for (headerKey, headerVal) in customHeaders where !headerVal.isEmpty {
            if mediaType == .image && headerKey.lowercased() == "origin" {
                continue
            }
            request.setValue(headerVal, forHTTPHeaderField: headerKey)
        }

        return request
    }

    private func defaultReferer(for platform: SocialPlatform) -> String {
        switch platform {
        case .facebook: return "https://www.facebook.com/"
        case .instagram: return "https://www.instagram.com/"
        case .tiktok: return "https://www.tiktok.com/"
        case .douyin: return "https://www.douyin.com/"
        case .youtube: return "https://www.youtube.com/"
        case .pinterest: return "https://www.pinterest.com/"
        case .reddit: return "https://www.reddit.com/"
        case .xTwitter: return "https://x.com/"
        case .threads: return "https://www.threads.net/"
        case .unknown: return ""
        }
    }

    private func isTransientDownloadError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain {
            return nsErr.code != NSURLErrorCancelled
        }
        if nsErr.domain == "OmniDownloadManager" {
            return nsErr.code == 429 || (500...599).contains(nsErr.code)
        }
        return false
    }

    private func downloadFileWithRetry(
        request: URLRequest,
        destination: URL,
        maxAttempts: Int = 3,
        statusPrefix: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var attempt = 1
        while true {
            do {
                try await downloadFileWithProgress(request: request, destination: destination, onProgress: onProgress)
                return
            } catch {
                guard attempt < maxAttempts && isTransientDownloadError(error) else {
                    throw error
                }
                statusMessage = "\(statusPrefix)Mạng chập chờn, tự thử lại (\(attempt)/\(maxAttempts))..."
                let delaySeconds: Double = attempt == 1 ? 1.5 : 3.0
                try await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                attempt += 1
            }
        }
    }

    private func downloadFileWithProgress(
        request: URLRequest,
        destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let delegate = StreamDownloadDelegate(
                destinationURL: destination,
                onProgress: onProgress,
                continuation: continuation
            )
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 35
            config.timeoutIntervalForResource = 300
            config.waitsForConnectivity = false
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            let task = session.downloadTask(with: request)
            task.resume()
        }
    }

    private func saveToPhotoLibraryIfApplicable(fileURL: URL, mediaType: MediaType) async -> Bool {
        guard mediaType == .video || mediaType == .image else {
            return false
        }

        lastPhotoPermissionDenied = false
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        if status == .denied || status == .restricted {
            lastPhotoPermissionDenied = true
            return false
        }
        guard status == .authorized || status == .limited else {
            return false
        }

        let loadedUiImage: UIImage? = mediaType == .image ? UIImage(contentsOfFile: fileURL.path) : nil

        do {
            try await PHPhotoLibrary.shared().performChanges {
                switch mediaType {
                case .video:
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
                case .image:
                    if let img = loadedUiImage {
                        PHAssetChangeRequest.creationRequestForAsset(from: img)
                    } else {
                        PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
                    }
                case .audio:
                    break
                }
            }
            return true
        } catch {
            return false
        }
    }

    private func isValidMp4ContainerFile(at url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path),
              fileSize(at: url) >= 2048,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        guard let headerData = try? handle.read(upToCount: 256), headerData.count >= 12 else {
            return false
        }
        let prefixLower = String(decoding: headerData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if prefixLower.hasPrefix("<!doctype") ||
            prefixLower.hasPrefix("<html") ||
            prefixLower.hasPrefix("<head") ||
            prefixLower.hasPrefix("<?xml") ||
            prefixLower.hasPrefix("{") {
            return false
        }
        let bytes = [UInt8](headerData)
        let boxType = String(bytes: bytes[4..<8], encoding: .ascii) ?? ""
        let validBoxTypes: Set<String> = ["ftyp", "moov", "mdat", "styp", "free", "wide", "skip"]
        if validBoxTypes.contains(boxType) {
            return true
        }
        let first32 = String(bytes: bytes.prefix(32), encoding: .isoLatin1) ?? ""
        return first32.contains("ftyp")
    }

    private func fileSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber else {
            return 0
        }
        return num.int64Value
    }
}

// MARK: - Native CFNetwork Stream Download Delegate

private final class StreamDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let onProgress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var didMoveFile = false
    private var moveError: Error?
    private var lastReportTimestamp: TimeInterval = 0

    init(
        destinationURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void,
        continuation: CheckedContinuation<Void, Error>
    ) {
        self.destinationURL = destinationURL
        self.onProgress = onProgress
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let now = Date().timeIntervalSinceReferenceDate
        if now - lastReportTimestamp >= 0.12 || totalBytesWritten >= totalBytesExpectedToWrite {
            lastReportTimestamp = now
            let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            onProgress(fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            moveError = NSError(
                domain: "OmniDownloadManager",
                code: httpResponse.statusCode,
                userInfo: [
                    NSLocalizedDescriptionKey: "Máy chủ trả về mã lỗi HTTP \(httpResponse.statusCode) khi tải phương tiện."
                ]
            )
            return
        }

        do {
            let fm = FileManager.default
            try? fm.removeItem(at: destinationURL)
            try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: location, to: destinationURL)
            didMoveFile = true
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer {
            session.finishTasksAndInvalidate()
        }
        guard let cont = continuation else { return }
        continuation = nil

        if let error = error {
            cont.resume(throwing: error)
            return
        }
        if let moveError = moveError {
            cont.resume(throwing: moveError)
            return
        }
        if !didMoveFile {
            cont.resume(
                throwing: NSError(
                    domain: "OmniDownloadManager",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Không thể lưu tệp tạm thời sau khi tải."]
                )
            )
            return
        }
        cont.resume(returning: ())
    }
}
