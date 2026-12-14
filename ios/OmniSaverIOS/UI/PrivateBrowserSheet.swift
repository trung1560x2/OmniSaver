import SwiftUI
import WebKit

// MARK: - Private Browser ViewModel & WKWebView Coordinator

@MainActor
final class PrivateBrowserViewModel: NSObject, ObservableObject {
    @Published var selectedPlatform: SocialPlatform
    @Published var addressText: String
    @Published var currentUrl: String
    @Published var pageTitle: String = "Trình duyệt Riêng tư"
    @Published var isLoading: Bool = false
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var sniffedUrls: [String] = []
    @Published var sniffedImageUrls: [String] = []
    @Published var isCapturing: Bool = false
    @Published var statusBanner: String? = nil
    @Published var cookieSynced: Bool = false

    weak var webView: WKWebView?

    init(initialPlatform: SocialPlatform = .facebook, initialUrl: String? = nil) {
        self.selectedPlatform = initialPlatform == .unknown ? .facebook : initialPlatform
        let startUrl: String
        if let raw = initialUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let extracted = UrlDetector.extractFirstUrl(raw) {
            startUrl = extracted
        } else {
            startUrl = (initialPlatform == .unknown ? SocialPlatform.facebook : initialPlatform).loginUrl
        }
        self.addressText = startUrl
        self.currentUrl = startUrl
        super.init()
        self.cookieSynced = AuthCookieStore.shared.hasCookie(for: self.selectedPlatform)
    }

    func switchPlatform(_ platform: SocialPlatform) {
        selectedPlatform = platform
        cookieSynced = AuthCookieStore.shared.hasCookie(for: platform)
        sniffedUrls.removeAll()
        sniffedImageUrls.removeAll()
        loadUrlString(platform.loginUrl)
    }

    func loadUrlString(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let target: String
        if let extracted = UrlDetector.extractFirstUrl(trimmed) {
            target = extracted
        } else if trimmed.contains(".") && !trimmed.contains(" ") {
            target = "https://" + trimmed
        } else {
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            target = "https://www.google.com/search?q=\(encoded)"
        }

        guard let url = URL(string: target) else { return }
        sniffedUrls.removeAll()
        sniffedImageUrls.removeAll()
        addressText = target
        currentUrl = target
        let detected = UrlDetector.detectPlatform(target)
        if detected != .unknown {
            selectedPlatform = detected
        }
        webView?.load(URLRequest(url: url))
    }

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }

    func reload() {
        sniffedUrls.removeAll()
        sniffedImageUrls.removeAll()
        syncCookiesNow()
        webView?.reload()
    }

    private func isBlockedStaticAsset(_ lowerUrl: String) -> Bool {
        let pathPart = lowerUrl.components(separatedBy: "?").first ?? lowerUrl
        let blockedSuffixes = [
            ".js", ".css", ".woff", ".woff2", ".ttf", ".otf",
            ".svg", ".ico", ".json", ".xml", ".map", ".m3u8", ".mpd"
        ]
        if blockedSuffixes.contains(where: { pathPart.hasSuffix($0) }) {
            return true
        }
        let blockedSubstrings = [
            "rsrc.php", "static.cdninstagram.com", "static.xx.fbcdn.net",
            "/logging", "/ajax/", "/graphql", "emoji.php",
            "p50x50", "s50x50", "p100x100", "s100x100",
            "s150x150", "p150x150", "/150x150/"
        ]
        return blockedSubstrings.contains(where: { lowerUrl.contains($0) })
    }

    private func looksLikeImageUrl(_ lowerUrl: String) -> Bool {
        let pathPart = lowerUrl.components(separatedBy: "?").first ?? lowerUrl
        let blockedMediaSuffixes = [".mp4", ".m4a", ".mp3", ".mov"]
        if blockedMediaSuffixes.contains(where: { pathPart.hasSuffix($0) }) {
            return false
        }
        let imageSuffixes = [".jpg", ".jpeg", ".png", ".webp", ".heic", ".avif"]
        return imageSuffixes.contains(where: { pathPart.hasSuffix($0) })
    }

    private func normalizeSniffedMediaUrl(_ rawUrl: String) -> String {
        var cleaned = rawUrl
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\/"#, with: "/")
            .replacingOccurrences(of: #"\u0025"#, with: "%")
            .replacingOccurrences(of: #"\u0026"#, with: "&")
            .replacingOccurrences(of: "&amp;", with: "&")
        let lower = cleaned.lowercased()
        if lower.contains("fbcdn.net") || lower.contains("cdninstagram.com") {
            if let regex = try? NSRegularExpression(pattern: #"([?&])(?:byte(?:start|end)=\d+&?)+"#, options: [.caseInsensitive]) {
                let nsRange = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
                cleaned = regex.stringByReplacingMatches(in: cleaned, options: [], range: nsRange, withTemplate: "$1")
            }
            cleaned = cleaned.replacingOccurrences(of: "?&", with: "?")
            while cleaned.hasSuffix("?") || cleaned.hasSuffix("&") {
                cleaned.removeLast()
            }
        }
        return cleaned
    }

    func recordSniffedUrl(_ candidate: String) {
        let rawLower = candidate.lowercased()
        let trimmed = normalizeSniffedMediaUrl(candidate)
        guard trimmed.hasPrefix("http"),
              !trimmed.hasPrefix("blob:") else { return }
        let lower = trimmed.lowercased()
        if isBlockedStaticAsset(lower) { return }
        if looksLikeImageUrl(lower) {
            recordSniffedImageUrl(trimmed)
            return
        }
        let pathPart = lower.components(separatedBy: "?").first ?? lower
        let isLikelyMedia = pathPart.hasSuffix(".mp4")
            || pathPart.hasSuffix(".m4a")
            || pathPart.hasSuffix(".mp3")
            || pathPart.hasSuffix(".mov")
            || lower.contains(".mp4")
            || lower.contains(".m4a")
            || lower.contains("bytestart=")
            || rawLower.contains("bytestart=")
            || lower.contains("mime_type=video")
            || lower.contains("video.twimg.com")
            || lower.contains("/video/tos/")
        guard isLikelyMedia else { return }
        if !sniffedUrls.contains(trimmed) {
            sniffedUrls.insert(trimmed, at: 0)
            if sniffedUrls.count > 40 {
                sniffedUrls.removeLast()
            }
        }
    }

    func recordSniffedImageUrl(_ candidate: String) {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("http"),
              !trimmed.hasPrefix("blob:") else { return }
        let lower = trimmed.lowercased()
        guard !isBlockedStaticAsset(lower) else { return }
        let pathKey = trimmed.components(separatedBy: "?").first ?? trimmed
        let alreadyExists = sniffedImageUrls.contains {
            ($0.components(separatedBy: "?").first ?? $0) == pathKey
        }
        guard !alreadyExists else { return }
        sniffedImageUrls.append(trimmed)
        if sniffedImageUrls.count > 30 {
            sniffedImageUrls.removeFirst()
        }
    }

    func syncCookiesNow(completion: ((String) -> Void)? = nil) {
        let target = currentUrl
        AuthCookieStore.shared.syncFromWebKitCookieStore(for: target) { [weak self] cookie in
            guard let self = self else { return }
            let detected = UrlDetector.detectPlatform(target)
            let checkPlatform = detected != .unknown ? detected : self.selectedPlatform
            self.cookieSynced = AuthCookieStore.shared.hasCookie(for: checkPlatform)
            completion?(cookie)
        }
    }

    func captureMediaFromCurrentPage() async -> ExtractedMediaInfo? {
        guard let webView = webView else { return nil }
        isCapturing = true
        statusBanner = "Đang đồng bộ Cookie & quét luồng Video Full HD trên trang..."
        defer { isCapturing = false }

        // 1. Sync cookies from WKHTTPCookieStore
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            syncCookiesNow { _ in
                continuation.resume()
            }
        }

        // 2. Evaluate DOM HTML, Title, and live media elements in WKWebView
        let snapshotScript = """
        (function() {
            var urls = [];
            var imageUrls = [];
            function pushUrl(u) {
                if (u && typeof u === 'string' && u.indexOf('http') === 0 && urls.indexOf(u) === -1) {
                    urls.push(u);
                }
            }
            function pushImageUrl(u) {
                if (u && typeof u === 'string' && u.indexOf('http') === 0 && imageUrls.indexOf(u) === -1) {
                    imageUrls.push(u);
                }
            }
            function pickBestImgUrl(img) {
                var srcset = img.getAttribute('srcset');
                var bestUrl = '';
                var bestWidth = -1;
                if (srcset) {
                    var parts = srcset.split(',');
                    for (var k = 0; k < parts.length; k++) {
                        var item = parts[k].trim();
                        if (!item) continue;
                        var tokens = item.split(/\\s+/);
                        var candidateUrl = tokens[0];
                        var width = 0;
                        if (tokens.length > 1) {
                            var m = tokens[1].match(/(\\d+)w/i);
                            if (m) width = parseInt(m[1], 10) || 0;
                        }
                        if (candidateUrl && candidateUrl.indexOf('http') === 0 && width >= bestWidth) {
                            bestWidth = width;
                            bestUrl = candidateUrl;
                        }
                    }
                }
                return bestUrl || img.currentSrc || img.src || '';
            }
            document.querySelectorAll('video, audio, source').forEach(function(el) {
                pushUrl(el.currentSrc);
                pushUrl(el.src);
            });
            document.querySelectorAll('img').forEach(function(img) {
                if (!(img.naturalWidth >= 320 || img.clientWidth >= 220)) return;
                if (img.naturalWidth > 0 && img.naturalWidth === img.naturalHeight && img.naturalWidth <= 200) return;
                pushImageUrl(pickBestImgUrl(img));
            });
            try {
                var resources = performance.getEntriesByType('resource') || [];
                for (var i = 0; i < resources.length; i++) {
                    var name = resources[i].name || '';
                    if (name.indexOf('.mp4') !== -1 || name.indexOf('.m4a') !== -1 ||
                        name.indexOf('bytestart=') !== -1 || name.indexOf('mime_type=video') !== -1 ||
                        name.indexOf('/video/tos/') !== -1) {
                        pushUrl(name);
                    }
                }
            } catch (e) {}
            return {
                html: document.documentElement ? document.documentElement.outerHTML : '',
                title: document.title || '',
                url: window.location.href || '',
                urls: urls,
                imageUrls: imageUrls
            };
        })();
        """

        var rawHtml = ""
        var domTitle = pageTitle
        var activePageUrl = currentUrl
        var capturedImageUrls: [String] = []
        var seenCapturedImagePaths = Set<String>()

        func appendCapturedImage(_ rawUrl: String) {
            let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("http"),
                  !trimmed.hasPrefix("blob:"),
                  !isBlockedStaticAsset(trimmed.lowercased()) else { return }
            let pathKey = trimmed.components(separatedBy: "?").first ?? trimmed
            if seenCapturedImagePaths.insert(pathKey).inserted {
                capturedImageUrls.append(trimmed)
            }
        }

        if let dict = try? await webView.evaluateJavaScript(snapshotScript) as? [String: Any] {
            if let h = dict["html"] as? String {
                rawHtml = h
            }
            if let t = dict["title"] as? String, !t.isEmpty {
                domTitle = t
            }
            if let u = dict["url"] as? String, !u.isEmpty {
                activePageUrl = u
            }
            if let jsUrls = dict["urls"] as? [String] {
                for u in jsUrls {
                    recordSniffedUrl(u)
                }
            }
            if let jsImageUrls = dict["imageUrls"] as? [String] {
                for u in jsImageUrls {
                    recordSniffedImageUrl(u)
                    appendCapturedImage(u)
                }
            }
        }

        for u in sniffedImageUrls {
            appendCapturedImage(u)
        }

        // 3. Parse HTML + sniffed URLs first
        if let parsed = await MultiPlatformExtractor.shared.parseHtmlAndSniffedUrls(
            rawHtml: rawHtml,
            pageUrl: activePageUrl,
            pageTitle: domTitle,
            sniffedUrls: sniffedUrls,
            sniffedImageUrls: capturedImageUrls
        ) {
            statusBanner = "Đã bắt được \(parsed.options.count) luồng tải Full HD!"
            return parsed
        }

        // 4. Fallback to MultiPlatformExtractor.extract with fresh cookies
        do {
            let extracted = try await MultiPlatformExtractor.shared.extract(rawInput: activePageUrl)
            statusBanner = "Đã phân tích thành công \(extracted.options.count) luồng tải!"
            return extracted
        } catch {
            statusBanner = "Chưa tìm thấy video/ảnh trên trang này. Hãy kéo xem ảnh hoặc bấm Play video rồi thử lại."
            return nil
        }
    }
}

// MARK: - Private Browser Sheet View

struct PrivateBrowserSheet: View {
    @StateObject private var viewModel: PrivateBrowserViewModel
    let onMediaCaptured: (ExtractedMediaInfo) -> Void
    @Environment(\.dismiss) private var dismiss

    init(
        initialPlatform: SocialPlatform = .facebook,
        initialUrl: String? = nil,
        onMediaCaptured: @escaping (ExtractedMediaInfo) -> Void
    ) {
        _viewModel = StateObject(
            wrappedValue: PrivateBrowserViewModel(
                initialPlatform: initialPlatform,
                initialUrl: initialUrl
            )
        )
        self.onMediaCaptured = onMediaCaptured
    }

    var body: some View {
        ZStack {
            LiquidGlassBackgroundView()

            VStack(spacing: 10) {
                // Top Header Bar
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield.fill")
                                .foregroundColor(.cyan)
                                .font(.system(size: 15, weight: .bold))
                            Text("Trình duyệt Riêng tư & Bắt Video")
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                                .lineLimit(1)
                        }
                        Text("Đăng nhập tài khoản để tải Video Kín, Story, Nhóm & Reels Full HD")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.68))
                            .lineLimit(1)
                    }

                    Spacer()

                    LiquidGlassPillButton(
                        title: "Lưu Cookie & Đóng",
                        systemImage: "checkmark.shield.fill",
                        tintColor: .green
                    ) {
                        viewModel.syncCookiesNow { _ in
                            dismiss()
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)

                // Platform Quick-Switch Bar
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(SocialPlatform.supportedPlatforms) { platform in
                            let hasCookie = AuthCookieStore.shared.hasCookie(for: platform)
                            LiquidGlassPillButton(
                                title: platform.shortName,
                                systemImage: platform.sfSymbolName,
                                isSelected: viewModel.selectedPlatform == platform,
                                statusDotColor: hasCookie ? .green : nil,
                                tintColor: platform.accentColor
                            ) {
                                viewModel.switchPlatform(platform)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }

                // Address Bar + Navigation Controls
                HStack(spacing: 8) {
                    Button(action: { viewModel.goBack() }) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(viewModel.canGoBack ? .white : .white.opacity(0.3))
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.08))
                            .clipShape(Circle())
                    }
                    .disabled(!viewModel.canGoBack)

                    Button(action: { viewModel.goForward() }) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(viewModel.canGoForward ? .white : .white.opacity(0.3))
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.08))
                            .clipShape(Circle())
                    }
                    .disabled(!viewModel.canGoForward)

                    HStack(spacing: 6) {
                        Image(systemName: viewModel.cookieSynced ? "lock.fill" : "globe")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(viewModel.cookieSynced ? .green : .cyan)

                        TextField("Nhập link bài viết hoặc trang web...", text: $viewModel.addressText)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(.white)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .submitLabel(.go)
                            .onSubmit {
                                viewModel.loadUrlString(viewModel.addressText)
                            }

                        if viewModel.isLoading {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .cyan))
                                .scaleEffect(0.75)
                        } else if !viewModel.addressText.isEmpty {
                            Button(action: { viewModel.addressText = "" }) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundColor(.white.opacity(0.45))
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.38))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                    )

                    Button(action: { viewModel.reload() }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.10))
                            .clipShape(Circle())
                    }
                }
                .padding(.horizontal, 14)

                // Status Banner if present
                if let banner = viewModel.statusBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles.tv.fill")
                            .foregroundColor(.cyan)
                            .font(.system(size: 13))
                        Text(banner)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white.opacity(0.92))
                            .lineLimit(2)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.cyan.opacity(0.14))
                    .cornerRadius(10)
                    .padding(.horizontal, 14)
                }

                // WebView Container with Floating Bottom Action Bar
                ZStack(alignment: .bottom) {
                    SniffingWebViewRepresentable(viewModel: viewModel)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.20), lineWidth: 1)
                        )
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)

                    // Floating Liquid Glass Capture Bar
                    VStack(spacing: 6) {
                        let vCount = viewModel.sniffedUrls.count
                        let imgCount = viewModel.sniffedImageUrls.count
                        if vCount > 0 || imgCount > 0 {
                            let badgeText: String = {
                                if vCount > 0 && imgCount > 0 {
                                    return "Đã phát hiện \(vCount) video • \(imgCount) ảnh HD"
                                } else if imgCount > 0 {
                                    return "Đã phát hiện \(imgCount) ảnh HD trên trang"
                                } else {
                                    return "Đã phát hiện \(vCount) luồng video trên trang"
                                }
                            }()
                            LiquidGlassBadge(
                                text: badgeText,
                                systemImage: "dot.radiowaves.left.and.right",
                                color: .green
                            )
                        }

                        LiquidGlassPrimaryButton(
                            title: "Bắt Video & Ảnh Full HD ở trang này",
                            systemImage: "arrow.down.doc.fill",
                            isLoading: viewModel.isCapturing
                        ) {
                            Task {
                                if let captured = await viewModel.captureMediaFromCurrentPage() {
                                    onMediaCaptured(captured)
                                    dismiss()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.bottom, 18)
                }
            }
        }
    }
}

// MARK: - WKWebView UIViewRepresentable with Media Sniffer Injection

private struct SniffingWebViewRepresentable: UIViewRepresentable {
    @ObservedObject var viewModel: PrivateBrowserViewModel

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let userContent = WKUserContentController()
        let snifferJs = """
        (function() {
            if (window.__omniSnifferInstalled) return;
            window.__omniSnifferInstalled = true;

            function notifyUrl(u) {
                try {
                    if (u && typeof u === 'string' && u.indexOf('http') === 0) {
                        window.webkit.messageHandlers.omniMediaSniffer.postMessage(u);
                    }
                } catch (e) {}
            }

            function pickBestImgUrl(img) {
                var srcset = img.getAttribute('srcset');
                var bestUrl = '';
                var bestWidth = -1;
                if (srcset) {
                    var parts = srcset.split(',');
                    for (var k = 0; k < parts.length; k++) {
                        var item = parts[k].trim();
                        if (!item) continue;
                        var tokens = item.split(/\\s+/);
                        var candidateUrl = tokens[0];
                        var width = 0;
                        if (tokens.length > 1) {
                            var m = tokens[1].match(/(\\d+)w/i);
                            if (m) width = parseInt(m[1], 10) || 0;
                        }
                        if (candidateUrl && candidateUrl.indexOf('http') === 0 && width >= bestWidth) {
                            bestWidth = width;
                            bestUrl = candidateUrl;
                        }
                    }
                }
                return bestUrl || img.currentSrc || img.src || '';
            }

            function scanMediaElements() {
                try {
                    var els = document.querySelectorAll('video, audio, source');
                    for (var i = 0; i < els.length; i++) {
                        if (els[i].currentSrc) notifyUrl(els[i].currentSrc);
                        if (els[i].src) notifyUrl(els[i].src);
                    }
                    var imgs = document.querySelectorAll('img');
                    for (var m = 0; m < imgs.length; m++) {
                        var img = imgs[m];
                        if (img.naturalWidth < 320) continue;
                        if (img.naturalWidth > 0 && img.naturalWidth === img.naturalHeight && img.naturalWidth <= 200) continue;
                        var bestImgUrl = pickBestImgUrl(img);
                        if (bestImgUrl) notifyUrl(bestImgUrl);
                    }
                    var entries = performance.getEntriesByType('resource') || [];
                    for (var j = 0; j < entries.length; j++) {
                        var name = entries[j].name || '';
                        if (name.indexOf('.mp4') !== -1 || name.indexOf('.m4a') !== -1 ||
                            name.indexOf('bytestart=') !== -1 || name.indexOf('mime_type=video') !== -1 ||
                            name.indexOf('/video/tos/') !== -1) {
                            notifyUrl(name);
                        }
                    }
                } catch (e) {}
            }

            document.addEventListener('play', scanMediaElements, true);
            document.addEventListener('loadedmetadata', scanMediaElements, true);
            setInterval(scanMediaElements, 1800);
        })();
        """

        let script = WKUserScript(
            source: snifferJs,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        userContent.addUserScript(script)
        userContent.add(context.coordinator, name: "omniMediaSniffer")
        config.userContentController = userContent

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.03, green: 0.05, blue: 0.11, alpha: 1.0)

        viewModel.webView = webView
        if let url = URL(string: viewModel.currentUrl) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "omniMediaSniffer")
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private weak var viewModel: PrivateBrowserViewModel?

        init(viewModel: PrivateBrowserViewModel) {
            self.viewModel = viewModel
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "omniMediaSniffer",
                  let urlStr = message.body as? String else { return }
            Task { @MainActor [weak self] in
                self?.viewModel?.recordSniffedUrl(urlStr)
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor [weak self] in
                guard let vm = self?.viewModel else { return }
                vm.isLoading = true
                if let urlStr = webView.url?.absoluteString {
                    vm.currentUrl = urlStr
                    vm.addressText = urlStr
                }
                vm.canGoBack = webView.canGoBack
                vm.canGoForward = webView.canGoForward
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor [weak self] in
                guard let vm = self?.viewModel else { return }
                vm.isLoading = false
                if let urlStr = webView.url?.absoluteString {
                    vm.currentUrl = urlStr
                    vm.addressText = urlStr
                }
                if let title = webView.title, !title.isEmpty {
                    vm.pageTitle = title
                }
                vm.canGoBack = webView.canGoBack
                vm.canGoForward = webView.canGoForward
                vm.syncCookiesNow()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor [weak self] in
                self?.viewModel?.isLoading = false
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor [weak self] in
                self?.viewModel?.isLoading = false
            }
        }
    }
}
