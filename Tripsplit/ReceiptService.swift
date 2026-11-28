import CoreImage
import Foundation
import ImageIO
import SwiftUI
import UIKit
@preconcurrency import Vision
import VisionKit

// MARK: - Receipt AI parsing config

/// Configuration for the LLM step of receipt scanning.
///
/// The Anthropic and Gemini API keys live SERVER-SIDE only, inside the `parse-receipt`
/// Supabase Edge Function. The app sends the receipt image with the signed-in user's JWT;
/// the function calls Claude first and Gemini only as a fallback. This keeps both keys out
/// of the app binary and gates usage behind authentication, consent, and per-user limits.
enum ReceiptAIConfig {
    /// The Edge Function endpoint that proxies the LLM call.
    nonisolated static var endpoint: String {
        "\(SupabaseConfig.url)/functions/v1/parse-receipt"
    }

    /// True when the backend is configured; scanning still requires a signed-in user's
    /// token (passed to `ReceiptScanner.scan`) before it will attempt the LLM step.
    nonisolated static var isConfigured: Bool { SupabaseConfig.isConfigured }
}

enum ReceiptScanError: Error {
    case notConfigured
    case unauthorized
    case rateLimited(retryAfterSeconds: Int?)
    case invalidResponse
    case apiError(String)
}

/// Shared structured 429 shape returned by the AI Edge Functions. Older deployments may
/// omit these fields, so every value remains optional and clients retain a friendly fallback.
struct AIRateLimitResponse: Decodable {
    let feature: String?
    let limit: Int?
    let remaining: Int?
    let windowSeconds: Int?
    let retryAfterSeconds: Int?

    static func retryDelay(data: Data, response: HTTPURLResponse) -> Int? {
        let bodyDelay = (try? JSONDecoder().decode(Self.self, from: data))?.retryAfterSeconds
        let headerDelay = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
        return [bodyDelay, headerDelay]
            .compactMap { $0 }
            .filter { $0 > 0 }
            .min()
    }
}

/// The receipt shape the LLM returns. Kept separate from the app's `ReceiptItem` (which
/// carries split configuration); `ReceiptScanner.mapToScanResult` bridges the two. Every
/// number is decoded defensively because models occasionally emit them as strings.
struct ParsedReceipt: Decodable {
    struct ParsedItem: Decodable {
        let name: String
        let price: Double
        let quantity: Int

        enum CodingKeys: String, CodingKey { case name, price, quantity }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = ((try? c.decode(String.self, forKey: .name)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            price = ParsedReceipt.flexibleDouble(c, .price)
            if let q = try? c.decode(Int.self, forKey: .quantity) {
                quantity = q
            } else {
                quantity = Int(ParsedReceipt.flexibleDouble(c, .quantity))
            }
        }
    }

    let merchant: String
    let date: String?
    let items: [ParsedItem]
    let tax: Double
    let tip: Double
    let total: Double

    enum CodingKeys: String, CodingKey { case merchant, date, items, tax, tip, total }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        merchant = (try? c.decode(String.self, forKey: .merchant)) ?? ""
        date = try? c.decodeIfPresent(String.self, forKey: .date)
        items = (try? c.decode([ParsedItem].self, forKey: .items)) ?? []
        tax = ParsedReceipt.flexibleDouble(c, .tax)
        tip = ParsedReceipt.flexibleDouble(c, .tip)
        total = ParsedReceipt.flexibleDouble(c, .total)
    }

    /// Decodes a numeric field that may arrive as a JSON number or a string like "$12.99".
    fileprivate static func flexibleDouble<K: CodingKey>(_ container: KeyedDecodingContainer<K>, _ key: K) -> Double {
        if let value = try? container.decode(Double.self, forKey: key) { return value }
        if let text = try? container.decode(String.self, forKey: key) {
            let digits = text.filter { $0.isNumber || $0 == "." || $0 == "-" }
            return Double(digits) ?? 0
        }
        return 0
    }
}

// MARK: - Receipt cloud parser (Claude, then Gemini, via Edge Function)

/// Turns a receipt image into a structured `ParsedReceipt` via the cloud provider chain.
/// Network I/O only — no observable state — so it is a namespace with static async calls.
///
/// Called by `ReceiptScanner.scan` in `.onlineBest` mode. Claude reads the image directly;
/// the Edge Function falls back to Gemini if Claude fails. Neither key leaves the server.
enum ReceiptParser {
    private static let maxImageBytes = 4_000_000
    private static let maxImageDimension: CGFloat = 2_200
    /// Provider inference can legitimately take longer than ordinary Auth/PostgREST
    /// calls. Preserve that budget while still failing immediately when local Supabase
    /// has no listener (`waitsForConnectivity` comes from the active environment).
    private static let session = BackendSecurity.makeSecureSession(
        requestTimeout: 60,
        resourceTimeout: 60
    )

    /// Sends the receipt image to the `parse-receipt` Edge Function (authenticated as the
    /// signed-in user) and decodes the structured receipt it returns. Provider keys and
    /// prompts live in the function, not here. `accessToken` is the user's Supabase JWT.
    static func parse(image: UIImage, accessToken: String) async throws -> ParsedReceipt {
        guard let jpeg = jpegData(for: image) else {
            throw ReceiptScanError.invalidResponse
        }
        let payload = [
            "imageBase64": jpeg.base64EncodedString(),
            "mimeType": "image/jpeg",
        ]
        return try await parse(payload: payload, accessToken: accessToken)
    }

    /// Legacy text parser kept for compatibility with older callers and deployments.
    static func parse(rawText: String, accessToken: String) async throws -> ParsedReceipt {
        try await parse(payload: ["text": rawText], accessToken: accessToken)
    }

    private static func parse(payload: [String: String], accessToken: String) async throws -> ParsedReceipt {
        guard ReceiptAIConfig.isConfigured, let url = URL(string: ReceiptAIConfig.endpoint) else {
            throw ReceiptScanError.notConfigured
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ReceiptScanError.invalidResponse
        }
        switch http.statusCode {
        case 200:
            return try JSONDecoder().decode(ParsedReceipt.self, from: data)
        case 401, 403:
            throw ReceiptScanError.unauthorized
        case 429:
            throw ReceiptScanError.rateLimited(
                retryAfterSeconds: AIRateLimitResponse.retryDelay(data: data, response: http)
            )
        default:
            let detail = ReceiptStorage.messageField(from: String(data: data, encoding: .utf8) ?? "")
            throw ReceiptScanError.apiError(detail ?? "HTTP \(http.statusCode)")
        }
    }

    /// Compresses the picked receipt enough for a JSON request while preserving enough
    /// detail for Claude or Gemini to read item rows. Resizes oversized camera photos
    /// first so we don't waste 5 full-resolution JPEG encodes before downsizing.
    static func jpegData(for image: UIImage) -> Data? {
        let candidate = resizedImageIfNeeded(image) ?? image
        for quality in stride(from: 0.82, through: 0.42, by: -0.10) {
            if let data = candidate.jpegData(compressionQuality: CGFloat(quality)), data.count <= maxImageBytes {
                return data
            }
        }
        if let data = candidate.jpegData(compressionQuality: 0.35), data.count <= maxImageBytes {
            return data
        }
        return nil
    }

    private static func resizedImageIfNeeded(_ image: UIImage) -> UIImage? {
        let longestSide = max(image.size.width, image.size.height)
        guard longestSide > maxImageDimension else { return nil }

        let scale = maxImageDimension / longestSide
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        // scale = 1 so `size` IS the pixel size — the default (screen scale, 3x on
        // device) would triple every dimension and defeat the downsizing.
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

// MARK: - Receipt scanning (Claude → Gemini → on-device Apple Vision)

/// How `ReceiptScanner.scan` balances quality against privacy/latency.
enum ReceiptScanMode {
    /// On-device Apple Vision OCR only — no network, no sign-in, fastest and fully private.
    case offlineFast
    /// Best understanding: the `parse-receipt` Edge Function reads with Claude first and
    /// Gemini second. On-device Apple Vision runs only if both cloud providers fail or
    /// return nothing usable.
    case onlineBest
}

/// The outcome of scanning a receipt: the purchasable line items plus any tax/tip rows
/// detected separately so they can be allocated across the items.
struct ReceiptScanResult {
    var items: [ReceiptItem] = []
    var tax: Double? = nil
    var tip: Double? = nil
    /// The subtotal as printed on the receipt (items only), when a labeled row was read.
    var printedSubtotal: Double? = nil
    /// The grand total as printed on the receipt, when known. Ground truth for
    /// `reconcileAgainstPrintedTotals` — the parsed items must add up to it.
    var printedTotal: Double? = nil
    /// Present only when the online path was limited and this result came from a local /
    /// heuristic fallback, so the UI can explain the quality change once.
    var aiRateLimitRetryAfterSeconds: Int? = nil

    /// Whether the scan produced anything worth showing. Used by the scan orchestrator to
    /// decide if a cloud result should be preferred over the local Vision parse.
    var isUsable: Bool { !items.isEmpty }
}

/// Reads line items off a receipt photo. In `.onlineBest` mode the server-side provider
/// chain is Claude then Gemini. The on-device Apple Vision pipeline (deskew, enhancement,
/// text rows, heuristic parser) is the final failure fallback and sole `.offlineFast`
/// engine. Results remain editable so users can correct recognition mistakes.
enum ReceiptScanner {

    /// Words that mark a line as a total/tax/payment row rather than a purchasable item.
    private static let nonItemKeywords = [
        "subtotal", "total", "tax", "vat", "gst", "cash", "change", "balance",
        "visa", "mastercard", "amex", "card", "credit", "debit", "tip", "gratuity",
        "amount", "due", "payment", "tendered", "auth", "approval",
    ]

    /// Lines that are per-item metadata, not purchases — they end in a number, so without
    /// this filter they parse as bogus items (e.g. H Mart prints "Regular Price 12.99 ,
    /// You saved 5.00" under every discounted item, and a member-number row under the
    /// membership line).
    private static let metaLineKeywords = [
        "you saved", "regular price", "member", "cashier", "price/lb", "reg price",
    ]

    /// Keywords identifying a tax row, kept apart so the amount can be allocated.
    private static let taxKeywords = ["tax", "vat", "gst", "hst", "pst"]
    /// Keywords identifying a tip / gratuity row.
    private static let tipKeywords = ["tip", "gratuity", "service charge", "service chg"]

    /// Scans a receipt image into line items plus tax/tip.
    ///
    /// `.onlineBest` (the default, requires a signed-in user's token) tries, in order:
    ///
    /// 1. **Claude** reads and structures the image in the `parse-receipt` Edge Function.
    /// 2. **Gemini** runs inside that same function only when Claude fails or is unusable.
    /// 3. **On-device Apple Vision** is the final fallback — also the sole engine in
    ///    `.offlineFast` mode or when no token is available.
    ///
    /// `accessToken` is the signed-in user's Supabase JWT; Anthropic and Gemini keys never
    /// leave the Edge Function.
    static func scan(_ image: UIImage,
                     mode: ReceiptScanMode = .onlineBest,
                     accessToken: String? = nil) async -> ReceiptScanResult {
        // Bake any EXIF rotation into the pixels first: `cgImage` ignores
        // `imageOrientation`, and provider image decoders may ignore EXIF too — so a
        // library photo taken in another orientation would otherwise be read sideways.
        let image = normalizedUpright(image)

        if mode == .onlineBest, let accessToken, ReceiptAIConfig.isConfigured {
            var rateLimitRetryAfterSeconds: Int?
            do {
                let parsed = try await ReceiptParser.parse(
                    image: image,
                    accessToken: accessToken
                )
                let mapped = mapToScanResult(parsed)
                if mapped.isUsable { return mapped }
            } catch ReceiptScanError.rateLimited(let retryAfterSeconds) {
                rateLimitRetryAfterSeconds = max(
                    rateLimitRetryAfterSeconds ?? 0,
                    retryAfterSeconds ?? 60
                )
            } catch {
                // Apple Vision below handles network/upstream/model failures.
            }

            var localResult = await visionScan(image)
            localResult.aiRateLimitRetryAfterSeconds = rateLimitRetryAfterSeconds
            return localResult
        }
        return await visionScan(image)
    }

    /// The on-device Apple Vision OCR pipeline. Extracts text rows with Vision, then pairs
    /// names to prices with the heuristic parser, retrying on an enhanced copy when the
    /// first pass is thin.
    static func visionScan(_ image: UIImage) async -> ReceiptScanResult {
        await visionScanWithRows(image).result
    }

    /// Like `visionScan`, but also returns the raw OCR rows of the winning pass so the
    /// scanner can compare preprocessing passes and retain the most useful row set.
    static func visionScanWithRows(_ image: UIImage) async -> (result: ReceiptScanResult, rows: [String]) {
        guard let cgImage = normalizedUpright(image).cgImage else { return (ReceiptScanResult(), []) }
        // Photos picked from the library arrive un-cropped and skewed (the document
        // camera deskews on capture, the library doesn't). Find the receipt in the frame
        // and perspective-correct it first — OCR accuracy on picked photos improves a lot.
        let prepared = await deskewedDocument(in: cgImage) ?? cgImage

        // First pass reads the receipt as-photographed.
        let firstRows = await recognizeRows(prepared)
        var best = parseItems(from: firstRows)
        var bestRows = firstRows

        // Faint thermal ink, wrinkles, glare, or something scrawled across the receipt leave
        // the first pass thin. Retry on a grayscale, contrast-boosted, sharpened copy — which
        // recovers characters the raw photo's OCR drops — and keep whichever pass read the
        // receipt better, so we do the best we can under poor conditions instead of giving up.
        if best.items.count < 3, let enhanced = enhancedForOCR(prepared) {
            let altRows = await recognizeRows(enhanced)
            let alt = parseItems(from: altRows)
            let altIsBetter = alt.items.count > best.items.count
                || (alt.items.count == best.items.count && altRows.count > firstRows.count)
            if altIsBetter {
                best = alt
                bestRows = altRows
            }
        }

        // A receipt lying SIDEWAYS in the frame (a common way to photograph a long
        // receipt) reads as gibberish upright — Vision doesn't auto-rotate. When the
        // upright passes found no items, retry telling Vision the image is rotated and
        // keep whichever orientation actually reads like a receipt.
        if best.items.isEmpty {
            for orientation in [CGImagePropertyOrientation.right, .left] {
                let rows = await recognizeRows(prepared, orientation: orientation)
                let parsed = parseItems(from: rows)
                if parsed.items.count > best.items.count
                    || (best.items.isEmpty && rows.count > bestRows.count) {
                    best = parsed
                    bestRows = rows
                }
            }
        }
        return (best, bestRows)
    }

    /// Redraws the image so `imageOrientation` is baked into the pixels — a no-op for
    /// already-upright images.
    private static func normalizedUpright(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        // Render at the image's own scale: the renderer's default is the SCREEN scale
        // (3x on device), which would blow a 12 MP photo up to a ~9x larger bitmap and
        // get the app killed for memory.
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = image.scale
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }

    /// Reused across the OCR preprocessing passes — constructing a `CIContext` per call is
    /// expensive, and it's safe to render from concurrently.
    private static let sharedCIContext = CIContext()

    /// Produces a grayscale, contrast-boosted, sharpened copy of the receipt for a second OCR
    /// pass under poor conditions. Thermal receipts fade, wrinkle, and pick up glare or
    /// handwriting; flattening color, stretching contrast, and firming up edges recovers
    /// characters the raw photo loses. Returns `nil` if the filter chain can't be rendered,
    /// in which case the caller keeps the first pass.
    private static func enhancedForOCR(_ cgImage: CGImage) -> CGImage? {
        let input = CIImage(cgImage: cgImage)
        // Desaturate and stretch contrast so faint ink separates from the paper; a small
        // brightness lift keeps thin strokes from being crushed to the page color.
        let toned = input.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 0,
            kCIInputContrastKey: 1.3,
            kCIInputBrightnessKey: 0.05,
        ])
        // Sharpen luminance edges to firm up characters softened by wrinkles or a slightly
        // out-of-focus photo.
        let sharpened = toned.applyingFilter("CISharpenLuminance", parameters: [
            kCIInputSharpnessKey: 0.5,
        ])
        return sharedCIContext.createCGImage(sharpened, from: sharpened.extent)
    }

    /// Detects the dominant document (the receipt) in the image and returns it cropped and
    /// perspective-corrected, or `nil` when detection isn't confident — callers then OCR
    /// the original frame. Runs off the main thread; Vision + CoreImage only, on-device.
    private static func deskewedDocument(in cgImage: CGImage) async -> CGImage? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNDetectDocumentSegmentationRequest()
                let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
                guard (try? handler.perform([request])) != nil,
                      let document = request.results?.first,
                      document.confidence > 0.8 else {
                    continuation.resume(returning: nil)
                    return
                }

                let ciImage = CIImage(cgImage: cgImage)
                let size = ciImage.extent.size
                func scaled(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * size.width, y: p.y * size.height) }
                let corrected = ciImage.applyingFilter("CIPerspectiveCorrection", parameters: [
                    "inputTopLeft": CIVector(cgPoint: scaled(document.topLeft)),
                    "inputTopRight": CIVector(cgPoint: scaled(document.topRight)),
                    "inputBottomLeft": CIVector(cgPoint: scaled(document.bottomLeft)),
                    "inputBottomRight": CIVector(cgPoint: scaled(document.bottomRight)),
                ])

                // Reject implausibly small detections (e.g. it latched onto a logo):
                // better to OCR the full frame than a fragment of it.
                let area = corrected.extent.width * corrected.extent.height
                guard area > size.width * size.height * 0.15,
                      let output = sharedCIContext.createCGImage(corrected, from: corrected.extent) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: output)
            }
        }
    }

    /// Runs Vision text recognition and returns the receipt's rows (name and price merged
    /// onto one line via `groupIntoRows`). Empty on failure.
    private static func recognizeRows(_ cgImage: CGImage,
                                      orientation: CGImagePropertyOrientation = .up) async -> [String] {
        await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, _ in
                let observations = request.results as? [VNRecognizedTextObservation] ?? []
                continuation.resume(returning: groupIntoRows(observations))
            }
            request.recognitionLevel = .accurate
            // Language correction "fixes" digit strings into words (5.00 → S.OO, item
            // codes → dictionary words), which corrupts exactly the columns we need.
            request.usesLanguageCorrection = false
            // Consider smaller glyphs than the default (~1/32 of image height) so item rows
            // and prices on densely printed or far-away receipts aren't skipped as too small.
            request.minimumTextHeight = 0.01
            if #available(iOS 16.0, *) {
                // Latest recognizer + language auto-detection reads faint / non-English
                // receipts more reliably; correction stays off so digits survive.
                request.revision = VNRecognizeTextRequestRevision3
                request.automaticallyDetectsLanguage = true
            }

            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    /// Bridges the LLM's `ParsedReceipt` into the app's `ReceiptScanResult`. A line item
    /// with quantity N is expanded into N unit rows (each at the per-item price) so each
    /// unit can be assigned to a different person when splitting; quantity is clamped to a
    /// sane range to guard against a bad model response.
    static func mapToScanResult(_ parsed: ParsedReceipt) -> ReceiptScanResult {
        var result = ReceiptScanResult()
        for item in parsed.items {
            let name = item.name.isEmpty ? "Item" : item.name
            let price = SplitEngine.roundToTwo(item.price)
            guard price > 0 else { continue }
            let quantity = min(max(item.quantity, 1), 50)
            for _ in 0..<quantity {
                result.items.append(ReceiptItem(name: name, price: price))
            }
        }
        if parsed.tax > 0 { result.tax = SplitEngine.roundToTwo(parsed.tax) }
        if parsed.tip > 0 { result.tip = SplitEngine.roundToTwo(parsed.tip) }
        if parsed.total > 0 { result.printedTotal = SplitEngine.roundToTwo(parsed.total) }
        // The model occasionally lists the (unlabeled) total as one more item; the same
        // arithmetic check used for the OCR path removes it here too.
        dropUnlabeledTotalRow(&result)
        reconcileAgainstPrintedTotals(&result)
        return result
    }

    /// Receipts print item names and prices in separate columns, which Vision returns as
    /// distinct text observations. This regroups observations that sit on the same
    /// horizontal line (similar `midY`) into one left-to-right string, so a name and its
    /// price end up on the same logical line for `parseItems` to pair.
    static func groupIntoRows(_ observations: [VNRecognizedTextObservation]) -> [String] {
        let entries = observations.compactMap { obs -> (text: String, midY: CGFloat, minX: CGFloat, height: CGFloat)? in
            guard let text = obs.topCandidates(1).first?.string else { return nil }
            return (text, obs.boundingBox.midY, obs.boundingBox.minX, obs.boundingBox.height)
        }
        guard !entries.isEmpty else { return [] }
        // Top-to-bottom (Vision's origin is bottom-left, so larger y is higher).
        let sorted = entries.sorted { $0.midY > $1.midY }

        // Same-row tolerance derived from the receipt's actual text size: a fixed fraction
        // of image height splits the name from its price on close-up photos (rows look
        // "tall") and merges adjacent lines on far-away ones. Half the median glyph height
        // tracks the print size whatever the framing.
        let heights = entries.map(\.height).sorted()
        let medianHeight = heights[heights.count / 2]
        let rowTolerance = max(0.008, medianHeight * 0.5)

        var rows: [[(text: String, midY: CGFloat, minX: CGFloat, height: CGFloat)]] = []
        for entry in sorted {
            // Compare against the running average of the row, not its first member, so a
            // slightly tilted receipt doesn't fragment one printed line into several rows.
            if let row = rows.last {
                let rowMidY = row.reduce(0) { $0 + $1.midY } / CGFloat(row.count)
                if abs(rowMidY - entry.midY) < rowTolerance {
                    rows[rows.count - 1].append(entry)
                    continue
                }
            }
            rows.append([entry])
        }

        return rows.map { row in
            row.sorted { $0.minX < $1.minX }.map(\.text).joined(separator: " ")
        }
    }

    /// Pairs each text line with a trailing price (e.g. "Burger  12.99"). Item rows
    /// become `ReceiptItem`s; tax and tip rows are pulled out so they can be allocated
    /// proportionally across the items rather than treated as purchasable lines.
    static func parseItems(from lines: [String]) -> ReceiptScanResult {
        // A trailing price, tolerating a currency symbol before it ("$12.99"), thousands
        // separators ("1,234.56"), and the tax-flag letters many registers print after the
        // amount ("12.99 T", "4.50 A*") — all of which the previous stricter pattern missed.
        let priceRegex = try? NSRegularExpression(
            pattern: #"[$€£¥]?\s*(\d{1,3}(?:[.,]\d{3})*[.,]\d{2})\s*[A-Za-z*]{0,2}\s*$"#
        )
        guard let priceRegex else { return ReceiptScanResult() }

        var result = ReceiptScanResult()
        // Once a subtotal/total row appears, the item section is over — anything priced
        // below it is the payment block (cash, change, card auth), not a purchase.
        var itemSectionEnded = false

        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            let lower = line.lowercased()

            // Discount/meta lines under an item are not purchases, but they end in a
            // number and would otherwise be parsed as one.
            if metaLineKeywords.contains(where: { lower.contains($0) }) { continue }

            let range = NSRange(line.startIndex..., in: line)
            guard let match = priceRegex.firstMatch(in: line, range: range),
                  let priceRange = Range(match.range(at: 1), in: line) else { continue }

            guard let price = decimalValue(String(line[priceRange])), price > 0 else { continue }
            let rounded = SplitEngine.roundToTwo(price)

            // Capture tax / tip rows for allocation, taking the largest match of each
            // (receipts often print a "tax" subtotal line plus a final total).
            if taxKeywords.contains(where: { lower.contains($0) }) {
                result.tax = max(result.tax ?? 0, rounded)
                continue
            }
            if tipKeywords.contains(where: { lower.contains($0) }) {
                result.tip = max(result.tip ?? 0, rounded)
                continue
            }
            if nonItemKeywords.contains(where: { lower.contains($0) }) {
                // Record the printed subtotal/total rows — they're the receipt's own
                // ground truth, used below to check the items actually add up.
                if lower.contains("subtotal") || lower.contains("sub total") || lower.contains("sub-total") {
                    result.printedSubtotal = max(result.printedSubtotal ?? 0, rounded)
                } else if lower.contains("total") || lower.contains("amount due") || lower.contains("balance") {
                    result.printedTotal = max(result.printedTotal ?? 0, rounded)
                }
                if lower.contains("total") || lower.contains("amount") || lower.contains("balance") {
                    itemSectionEnded = true
                }
                continue
            }
            guard !itemSectionEnded else { continue }

            var name = String(line[line.startIndex..<priceRange.lowerBound])

            // An explicit multiplier ("2 x Beer 12.00") prices the LINE; expand it into
            // per-unit rows so each unit can be assigned to a different person.
            var unitCount = 1
            if let qtyMatch = name.range(of: #"^\s*(\d{1,2})\s*[xX×@]\s+"#, options: .regularExpression) {
                let digits = name[qtyMatch].filter(\.isNumber)
                if let qty = Int(digits), (2...20).contains(qty), rounded >= Double(qty) * 0.01 {
                    unitCount = qty
                }
                name.removeSubrange(qtyMatch)
            }
            // Drop a bare leading count or register item code, optionally preceded by a
            // single tax-flag letter (e.g. "1  Grande Latte" → "Grande Latte", Costco's
            // "E 1830455 KS BAGUETTE" → "KS BAGUETTE").
            else if let qtyRange = name.range(of: #"^\s*(?:[A-Za-z]\s+)?\d{4,}\s+|^\s*\d{1,3}\s+"#,
                                              options: .regularExpression) {
                name.removeSubrange(qtyRange)
            }
            name = name.trimmingCharacters(in: CharacterSet(charactersIn: " .-*x×@$€£¥"))
            if name.isEmpty { name = "Item" }

            // Split the line total into unit prices that sum back EXACTLY to the line
            // ("10.00 / 3" as 3.34 + 3.33 + 3.33, not 3 × 3.33 = 9.99) so expanding a
            // multiplier row never drifts the receipt total.
            let unitPrices = SplitEngine.equalShares(total: rounded, count: unitCount)
            for unitPrice in unitPrices {
                result.items.append(ReceiptItem(name: name, price: unitPrice))
            }
        }

        dropUnlabeledTotalRow(&result)
        reconcileAgainstPrintedTotals(&result)
        return result
    }

    /// Checks the parsed items against the receipt's own printed subtotal/total and
    /// repairs the two failure modes that make the final amount wrong:
    ///
    /// - **Items sum short of the printed amount** (OCR/model missed or misread lines):
    ///   append a single "Other items" row carrying the shortfall, so the expense total
    ///   matches what was actually charged and the user can rename/edit the remainder.
    /// - **Items sum over the printed amount** (a stray non-item row was parsed as a
    ///   purchase): drop the single item whose price exactly equals the overage.
    ///
    /// The items target is the printed subtotal when one was read, otherwise the printed
    /// grand total minus detected tax/tip. No-op when neither is known.
    private static func reconcileAgainstPrintedTotals(_ result: inout ReceiptScanResult) {
        guard !result.items.isEmpty else { return }
        let target: Double
        if let subtotal = result.printedSubtotal {
            target = subtotal
        } else if let total = result.printedTotal {
            target = SplitEngine.roundToTwo(total - (result.tax ?? 0) - (result.tip ?? 0))
        } else {
            return
        }
        guard target > 0 else { return }

        let itemsSum = SplitEngine.roundToTwo(result.items.reduce(0) { $0 + $1.price })
        let shortfall = SplitEngine.roundToTwo(target - itemsSum)

        if shortfall >= 0.02 {
            result.items.append(ReceiptItem(name: "Other items", price: shortfall))
        } else if shortfall <= -0.02,
                  let overIndex = result.items.firstIndex(where: { abs($0.price + shortfall) <= 0.02 }) {
            result.items.remove(at: overIndex)
        }
    }

    /// Receipts sometimes print the total with no recognizable label (or OCR garbles it),
    /// so it lands in `items` and doubles the bill. If the single largest "item" equals
    /// the sum of everything else (optionally plus tax/tip), it's that total row — drop it.
    private static func dropUnlabeledTotalRow(_ result: inout ReceiptScanResult) {
        guard result.items.count >= 2,
              let maxIndex = result.items.indices.max(by: { result.items[$0].price < result.items[$1].price })
        else { return }
        let largest = result.items[maxIndex].price
        let restSum = result.items.enumerated()
            .filter { $0.offset != maxIndex }
            .reduce(0.0) { $0 + $1.element.price }
        let withTaxTip = restSum + (result.tax ?? 0) + (result.tip ?? 0)
        if abs(largest - restSum) <= 0.02 || abs(largest - withTaxTip) <= 0.02 {
            result.items.remove(at: maxIndex)
        }
    }

    /// Parses a printed amount that may use either separator convention: the LAST "." or
    /// "," is the decimal point, anything before it is a thousands separator (so both
    /// "1,234.56" and "1.234,56" resolve to 1234.56).
    private static func decimalValue(_ text: String) -> Double? {
        guard let decimalIndex = text.lastIndex(where: { $0 == "." || $0 == "," }) else {
            return Double(text.filter(\.isNumber))
        }
        let whole = text[..<decimalIndex].filter(\.isNumber)
        let fraction = text[text.index(after: decimalIndex)...].filter(\.isNumber)
        return Double("\(whole).\(fraction)")
    }
}

// MARK: - Live camera capture (VisionKit document scanner)

/// Presents Apple's edge-detecting document camera so the user can photograph a receipt
/// directly instead of picking one from their library. Returns the first scanned page as
/// a `UIImage`, or `nil` if the user cancels or scanning fails.
struct DocumentCameraView: UIViewControllerRepresentable {
    var onComplete: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: VNDocumentCameraViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onComplete: onComplete) }

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let onComplete: (UIImage?) -> Void
        init(onComplete: @escaping (UIImage?) -> Void) { self.onComplete = onComplete }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController,
                                          didFinishWith scan: VNDocumentCameraScan) {
            let image = scan.pageCount > 0 ? scan.imageOfPage(at: 0) : nil
            onComplete(image)
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            onComplete(nil)
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController,
                                          didFailWithError error: Error) {
            onComplete(nil)
        }
    }
}

// MARK: - Receipt storage (Supabase Storage)

/// Uploads images (receipts, trip covers, avatars) to a private Supabase Storage bucket
/// and mints short-lived signed URLs to read them back. The bucket is private, so nothing
/// is world-readable: uploads return the object *path* (which is what callers persist),
/// and `signedURL` produces a time-limited URL on demand for display. Run the storage
/// section of `supabase_schema.sql` once to create the `receipts` bucket and its policies.
actor ReceiptStorage {
    static let shared = ReceiptStorage()

    static let bucketName = "receipts"

    private let session = BackendSecurity.secureSession
    private let bucket = ReceiptStorage.bucketName

    /// Pulls a human-readable reason out of a Supabase error body, which is JSON like
    /// `{"statusCode":"400","error":"...","message":"..."}`.
    nonisolated static func messageField(from body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        for key in ["message", "error", "msg"] {
            if let value = json[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    nonisolated static func userFacingUploadError(body: String, statusCode: Int) -> String {
        let normalized = body.lowercased()
        if normalized.contains("permission denied")
            || normalized.contains("row-level security")
            || normalized.contains("storage_attachments") {
            return "Receipt storage is temporarily unavailable. Your scanned items are still here—retry in a moment."
        }
        if statusCode == 401 {
            return "Your session could not authorize this upload. Sign in again and retry."
        }
        if statusCode == 404 || normalized.contains("bucket not found") {
            return "Receipt storage is temporarily unavailable. Your scanned items are still here—try again later."
        }
        if statusCode >= 500 {
            return "Receipt storage is temporarily unavailable. Your scanned items are still here—try again later."
        }
        return messageField(from: body).map { "Receipt upload failed: \($0)" }
            ?? "Receipt upload failed (HTTP \(statusCode))."
    }

    /// Uploads JPEG data at `path` (e.g. "<userID>/<expenseID>.jpg") and returns that
    /// storage `path` (not a URL — the bucket is private). Callers persist the path and
    /// later resolve a signed URL via `signedURL`. The user's token authorizes the write.
    @discardableResult
    func upload(
        _ jpeg: Data,
        path: String,
        assetType: String,
        tripID: UUID? = nil,
        recordID: UUID? = nil,
        accessToken: String
    ) async throws -> String {
        guard jpeg.count <= 5_000_000 else {
            throw AuthError(message: "Receipt photos must be smaller than 5 MB.")
        }
        guard BackendSecurity.isSafeStoragePath(path) else {
            BackendSecurity.log("Blocked unsafe storage path")
            throw AuthError(message: "Receipt upload path is invalid.")
        }
        guard SupabaseConfig.isConfigured,
              let url = URL(string: "\(SupabaseConfig.url)/storage/v1/object/\(bucket)/\(path)") else {
            throw AuthError(message: "Supabase isn't configured.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.setValue("true", forHTTPHeaderField: "x-upsert")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.upload(for: request, from: jpeg)
        } catch {
            BackendSecurity.log("Receipt upload network failure", error: error)
            throw AuthError(message: "Receipt upload failed. Check your connection.")
        }
        guard let http = response as? HTTPURLResponse else {
            BackendSecurity.log("Receipt upload returned no HTTP response")
            throw AuthError(message: "Receipt upload failed.")
        }
        guard (200..<300).contains(http.statusCode) else {
            BackendSecurity.log("Receipt upload rejected", statusCode: http.statusCode)
            let body = String(data: data, encoding: .utf8) ?? ""
            throw AuthError(message: Self.userFacingUploadError(body: body, statusCode: http.statusCode),
                statusCode: http.statusCode)
        }
        do {
            try await registerAttachment(
                path: path,
                assetType: assetType,
                tripID: tripID,
                recordID: recordID,
                accessToken: accessToken
            )
        } catch {
            // An unregistered upload is deliberately unreadable to other accounts. Remove
            // it best-effort so retries do not accumulate inaccessible orphan objects.
            await deleteOwnedObject(path: path, accessToken: accessToken)
            throw error
        }
        // Uploads overwrite objects in place (x-upsert), so drop any cached copy of this
        // path — the uploader should see their new photo immediately, not the stale one.
        await ImageCache.shared.evict(path)
        return path
    }

    private func registerAttachment(
        path: String,
        assetType: String,
        tripID: UUID?,
        recordID: UUID?,
        accessToken: String
    ) async throws {
        guard let url = URL(string: "\(SupabaseConfig.url)/rest/v1/rpc/register_storage_attachment") else {
            throw AuthError(message: "Supabase isn't configured.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["p_path": path, "p_asset_type": assetType]
        body["p_trip_id"] = tripID?.uuidString ?? NSNull()
        body["p_record_id"] = recordID?.uuidString ?? NSNull()
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let body = String(data: data, encoding: .utf8) ?? ""
            throw AuthError(message: Self.userFacingUploadError(body: body, statusCode: status), statusCode: status)
        }
    }

    private func deleteOwnedObject(path: String, accessToken: String) async {
        guard let url = URL(string: "\(SupabaseConfig.url)/storage/v1/object/\(bucket)/\(path)") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        _ = try? await session.data(for: request)
    }

    /// Creates a signed, time-limited URL for reading a private object at `path`. The
    /// user's token must satisfy the attachment-aware Storage SELECT policy. The
    /// URL expires after `expiresIn` seconds, so callers should cache it briefly and
    /// re-sign rather than persist it.
    func signedURL(path: String, expiresIn: Int = 3600, accessToken: String) async throws -> URL {
        guard BackendSecurity.isSafeStoragePath(path) else {
            throw AuthError(message: "Invalid storage path.")
        }
        guard SupabaseConfig.isConfigured,
              let url = URL(string: "\(SupabaseConfig.url)/storage/v1/object/sign/\(bucket)/\(path)") else {
            throw AuthError(message: "Supabase isn't configured.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["expiresIn": expiresIn])

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode
            BackendSecurity.log("Signed URL request rejected", statusCode: status)
            let body = String(data: data, encoding: .utf8) ?? ""
            throw AuthError(message: ReceiptStorage.messageField(from: body) ?? "Couldn't load the image.",
                            statusCode: status ?? -1)
        }

        struct SignResponse: Decodable { let signedURL: String }
        let decoded = try JSONDecoder().decode(SignResponse.self, from: data)
        // The API returns a path relative to `/storage/v1`, e.g. "/object/sign/receipts/…?token=…".
        let relative = decoded.signedURL.hasPrefix("/") ? decoded.signedURL : "/\(decoded.signedURL)"
        guard let signed = URL(string: "\(SupabaseConfig.url)/storage/v1\(relative)") else {
            throw AuthError(message: "Couldn't build the image URL.")
        }
        return signed
    }

    /// Batch-signs multiple private storage object paths in a single HTTP request so grids
    /// of avatars, covers, and feed photos don't fan out into dozens of individual POSTs.
    func signedURLs(paths: [String], expiresIn: Int = 3600, accessToken: String) async throws -> [String: URL] {
        var uniqueSafePaths: [String] = []
        var seen: Set<String> = []
        for path in paths where BackendSecurity.isSafeStoragePath(path) {
            if seen.insert(path).inserted {
                uniqueSafePaths.append(path)
            }
        }
        guard !uniqueSafePaths.isEmpty else { return [:] }
        if uniqueSafePaths.count == 1, let single = uniqueSafePaths.first {
            let url = try await signedURL(path: single, expiresIn: expiresIn, accessToken: accessToken)
            return [single: url]
        }
        guard SupabaseConfig.isConfigured,
              let url = URL(string: "\(SupabaseConfig.url)/storage/v1/object/sign/\(bucket)") else {
            throw AuthError(message: "Supabase isn't configured.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "expiresIn": expiresIn,
            "paths": uniqueSafePaths,
        ])

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AuthError(message: "Couldn't load images.")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw AuthError(
                message: ReceiptStorage.messageField(from: body) ?? "Couldn't authorize image URLs.",
                statusCode: http.statusCode
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            // Fall back to individual signing if an environment doesn't support batch sign.
            var fallback: [String: URL] = [:]
            for path in uniqueSafePaths {
                if let signed = try? await signedURL(path: path, expiresIn: expiresIn, accessToken: accessToken) {
                    fallback[path] = signed
                }
            }
            return fallback
        }

        struct BatchSignItem: Decodable {
            let path: String?
            let signedURL: String?
            let error: String?
        }
        guard let items = try? JSONDecoder().decode([BatchSignItem].self, from: data) else {
            return [:]
        }
        var resolved: [String: URL] = [:]
        resolved.reserveCapacity(items.count)
        for item in items {
            guard let path = item.path,
                  item.error == nil,
                  let rawSigned = item.signedURL,
                  !rawSigned.isEmpty else { continue }
            let relative = rawSigned.hasPrefix("/") ? rawSigned : "/\(rawSigned)"
            if let fullURL = URL(string: "\(SupabaseConfig.url)/storage/v1\(relative)") {
                resolved[path] = fullURL
            }
        }
        return resolved
    }

    /// Normalizes a stored image reference to a bare storage path. Accepts a bare path, a
    /// legacy public URL (`…/object/public/receipts/<path>`), or a signed URL
    /// (`…/object/sign/receipts/<path>?token=…`), so old rows keep resolving after the
    /// switch to a private bucket.
    nonisolated static func storagePath(from stored: String) -> String {
        var value = stored
        if let query = value.firstIndex(of: "?") { value = String(value[..<query]) }
        for marker in ["/object/public/\(bucketName)/",
                       "/object/sign/\(bucketName)/",
                       "/object/authenticated/\(bucketName)/",
                       "/object/\(bucketName)/",
                       "/\(bucketName)/"] {
            if let range = value.range(of: marker) {
                return String(value[range.upperBound...])
            }
        }
        return value
    }
}

// MARK: - Image cache (memory + disk, keyed by storage path)

/// Two-level cache for private-bucket images, keyed by the stable *storage path* rather
/// than the signed URL. Signed URLs rotate every ~50 minutes and embed a per-session
/// token, so `URLCache` (keyed by URL) misses on every relaunch and re-downloads every
/// avatar, cover, and receipt. Caching by path survives URL rotation and works offline.
///
/// Staleness: several paths are overwritten in place on the server (`profile.jpg`,
/// `cover-<tripID>.jpg`, `<expenseID>.jpg`), so a cached copy can go stale when another
/// member changes a photo. `needsRefresh` therefore reports true once per path per
/// launch — callers show the cached image instantly, then re-download in the background
/// and swap only if it changed. The device that uploads a new photo evicts its own path
/// (see `ReceiptStorage.upload`), so its change shows immediately.
actor ImageCache {
    static let shared = ImageCache()

    private let memory = NSCache<NSString, UIImage>()
    /// Paths already re-downloaded this launch (no need to revalidate again).
    private var refreshedPaths: Set<String> = []
    private var downloadTasks: [String: (id: UUID, task: Task<UIImage?, Never>)] = [:]
    private var diskLoadTasks: [String: (id: UUID, task: Task<UIImage?, Never>)] = [:]
    private var cacheEpoch = 0
    private var pathEpochs: [String: Int] = [:]
    private let loader: @Sendable (URL) async -> Data?
    private let directory: URL
    private var didPruneDisk = false
    private var diskBytes = 0

    /// Count alone is a poor proxy for images: a decoded 2,200px square JPEG is about
    /// 19 MiB. Keep the cache within a predictable memory envelope and downsample every
    /// downloaded/disk image to a phone-appropriate maximum before inserting it.
    private let memoryLimit = 96 * 1_024 * 1_024
    private let diskLimit = 200 * 1_024 * 1_024
    private let diskTrimTarget = 180 * 1_024 * 1_024
    private let maxDownloadBytes = 16 * 1_024 * 1_024
    private let maxDecodedPixelSize = 1_600
    private let maxDiskAge: TimeInterval = 30 * 24 * 60 * 60
    private let mutableRevalidationInterval: TimeInterval = 5 * 60

    init(directory: URL? = nil, loader: (@Sendable (URL) async -> Data?)? = nil) {
        self.loader = loader ?? { url in
            guard let (data, response) = try? await BackendSecurity.secureSession.data(from: url),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            return data
        }
        memory.countLimit = 80
        memory.totalCostLimit = memoryLimit
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? caches.appendingPathComponent("StorageImages", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: self.directory.path
        )
    }

    /// One flat file per object: paths reaching here already passed
    /// `BackendSecurity.isSafeStoragePath`, so flattening "/" cannot collide or escape.
    private func fileURL(for path: String) -> URL {
        directory.appendingPathComponent(path.replacingOccurrences(of: "/", with: "_"))
    }

    /// The cached image for a path — memory first, then off-actor disk decode (promoting to memory).
    func image(for path: String) async -> UIImage? {
        if let hit = memory.object(forKey: path as NSString) { return hit }
        pruneDiskIfNeeded()
        if let pending = diskLoadTasks[path] { return await pending.task.value }

        let id = UUID()
        let startCacheEpoch = cacheEpoch
        let startPathEpoch = pathEpochs[path, default: 0]
        let file = fileURL(for: path)
        let maxBytes = maxDownloadBytes
        let pixelSize = maxDecodedPixelSize

        let task = Task<UIImage?, Never> {
            let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let data = try? Data(contentsOf: file),
                      data.count <= maxBytes else { return nil }
                return Self.decodedImage(from: data, maxPixelSize: pixelSize)
            }.value
            guard !Task.isCancelled,
                  self.cacheEpoch == startCacheEpoch,
                  self.pathEpochs[path, default: 0] == startPathEpoch,
                  let decoded else { return nil }
            if let existing = self.memory.object(forKey: path as NSString) {
                return existing
            }
            self.memory.setObject(decoded, forKey: path as NSString, cost: Self.memoryCost(of: decoded))
            return decoded
        }
        diskLoadTasks[path] = (id, task)
        let result = await task.value
        if diskLoadTasks[path]?.id == id { diskLoadTasks[path] = nil }
        return result
    }

    /// Feed post attachments (`<userID>/feed-<postID>-<index>.jpg`) are immutable once uploaded,
    /// unlike `profile.jpg`, `cover-<tripID>.jpg`, or `<expenseID>.jpg`.
    nonisolated private static func isImmutableStoragePath(_ path: String) -> Bool {
        path.contains("/feed-")
    }

    /// Whether a cached path should be revalidated (true at most once per launch for mutable
    /// objects, and false for immutable feed photos or recently fetched disk entries).
    func needsRefresh(_ path: String) -> Bool {
        if refreshedPaths.contains(path) { return false }
        let file = fileURL(for: path)
        if Self.isImmutableStoragePath(path), FileManager.default.fileExists(atPath: file.path) {
            refreshedPaths.insert(path)
            return false
        }
        if let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           Date().timeIntervalSince(modified) < mutableRevalidationInterval {
            refreshedPaths.insert(path)
            return false
        }
        return true
    }

    /// Downloads the object at `url` and caches it under `path`. Returns nil on any
    /// network/decode failure so callers keep whatever they were already showing.
    func download(from url: URL, for path: String) async -> UIImage? {
        if let pending = downloadTasks[path] { return await pending.task.value }
        if refreshedPaths.contains(path), let hit = await image(for: path) { return hit }
        let id = UUID()
        let task = Task { await downloadAndCache(from: url, for: path, operationID: id) }
        downloadTasks[path] = (id, task)
        let image = await task.value
        if downloadTasks[path]?.id == id { downloadTasks[path] = nil }
        return image
    }

    /// A single actor-coordinated operation owns cache updates and disk writes while decoding
    /// runs off the actor's serial executor. Eviction or sign-out invalidates its ID even if
    /// the transport ignores cancellation.
    private func downloadAndCache(from url: URL, for path: String, operationID: UUID) async -> UIImage? {
        let data = await loader(url)
        guard !Task.isCancelled, downloadTasks[path]?.id == operationID else { return nil }
        guard let data, data.count <= maxDownloadBytes else { return nil }
        let pixelSize = maxDecodedPixelSize
        let image = await Task.detached(priority: .userInitiated) {
            Self.decodedImage(from: data, maxPixelSize: pixelSize)
        }.value
        guard !Task.isCancelled, downloadTasks[path]?.id == operationID, let image else { return nil }
        refreshedPaths.insert(path)
        memory.setObject(image, forKey: path as NSString, cost: Self.memoryCost(of: image))

        pruneDiskIfNeeded()
        let destination = fileURL(for: path)
        let previousBytes = Self.fileSize(at: destination)
        do {
            try data.write(to: destination, options: [.atomic, .completeFileProtection])
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: destination.path
            )
            diskBytes += data.count - previousBytes
            if diskBytes > diskLimit { pruneDisk(force: true) }
        } catch {}
        return image
    }

    /// Purges all private media when the account signs out or is deleted.
    func removeAll() {
        cacheEpoch += 1
        memory.removeAllObjects()
        downloadTasks.values.forEach { $0.task.cancel() }
        downloadTasks = [:]
        diskLoadTasks.values.forEach { $0.task.cancel() }
        diskLoadTasks = [:]
        refreshedPaths = []
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: directory.path
        )
        didPruneDisk = true
        diskBytes = 0
    }

    /// Drops a path's cached copies so the next view re-downloads the current object.
    func evict(_ path: String) {
        pathEpochs[path, default: 0] += 1
        memory.removeObject(forKey: path as NSString)
        refreshedPaths.remove(path)
        downloadTasks[path]?.task.cancel()
        downloadTasks[path] = nil
        diskLoadTasks[path]?.task.cancel()
        diskLoadTasks[path] = nil
        let url = fileURL(for: path)
        let removedBytes = Self.fileSize(at: url)
        try? FileManager.default.removeItem(at: url)
        diskBytes = max(0, diskBytes - removedBytes)
    }

    /// Removes expired files once per launch, then trims oldest-first to a lower target so
    /// a burst of new downloads doesn't trigger directory scans after every image.
    private func pruneDiskIfNeeded() {
        guard !didPruneDisk else { return }
        pruneDisk(force: true)
    }

    private func pruneDisk(force: Bool) {
        guard force || !didPruneDisk else { return }
        didPruneDisk = true
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            diskBytes = 0
            return
        }

        let cutoff = Date().addingTimeInterval(-maxDiskAge)
        var entries: [(url: URL, bytes: Int, modified: Date)] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { continue }
            let bytes = values.fileSize ?? 0
            let modified = values.contentModificationDate ?? .distantPast
            if modified < cutoff {
                try? FileManager.default.removeItem(at: url)
            } else {
                entries.append((url, bytes, modified))
            }
        }

        var total = entries.reduce(0) { $0 + $1.bytes }
        if total > diskLimit {
            for entry in entries.sorted(by: { $0.modified < $1.modified }) where total > diskTrimTarget {
                try? FileManager.default.removeItem(at: entry.url)
                total -= entry.bytes
            }
        }
        diskBytes = max(0, total)
    }

    nonisolated private static func fileSize(at url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    nonisolated private static func memoryCost(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 0 }
        return cgImage.bytesPerRow * cgImage.height
    }

    /// ImageIO creates a thumbnail directly from compressed bytes, avoiding the temporary
    /// full-resolution decode caused by `UIImage(data:)` + `preparingForDisplay()`.
    nonisolated private static func decodedImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [
            kCGImageSourceShouldCache: false,
        ] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

/// Replacement for the old AsyncImage-over-signed-URL pattern: renders a storage path
/// through `ImageCache`, so repeat views are instant (and work offline), then silently
/// revalidates once per launch. Mirrors `AsyncImagePhase`-style rendering so call sites
/// keep their loading/failure placeholders.
enum StorageImagePhase {
    case loading
    case success(Image)
    case failure
}

struct CachedStorageImage<Content: View>: View {
    // Not nested in this struct: a type nested in a generic is parameterized by the
    // generic argument, which makes `Content` inference at call sites circular.
    typealias Phase = StorageImagePhase

    @Environment(TripStore.self) private var store
    let path: String
    let content: (Phase) -> Content

    @State private var phase: Phase = .loading

    init(path: String, @ViewBuilder content: @escaping (Phase) -> Content) {
        self.path = path
        self.content = content
    }

    var body: some View {
        content(phase)
            .task(id: path) { await load() }
    }

    private func load() async {
        let normalized = ReceiptStorage.storagePath(from: path)
        guard !normalized.isEmpty else {
            phase = .failure
            return
        }
        let cached = await ImageCache.shared.image(for: normalized)
        if let cached {
            phase = .success(Image(uiImage: cached))
            // Fresh enough for this launch — skip the network entirely.
            guard await ImageCache.shared.needsRefresh(normalized) else { return }
        } else {
            phase = .loading
        }
        guard let url = await store.signedImageURL(for: normalized) else {
            // Offline or signed out: keep the cached image if we had one.
            if cached == nil { phase = .failure }
            return
        }
        if let fresh = await ImageCache.shared.download(from: url, for: normalized) {
            phase = .success(Image(uiImage: fresh))
        } else if cached == nil {
            phase = .failure
        }
    }
}
