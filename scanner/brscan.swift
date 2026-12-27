// brscan - scan from a Brother DCP-T420W (and other eSCL scanners) on macOS.
//
// A native client with no runtime dependencies: no Python, no sips, no SANE,
// no ICA plugin. Discovery uses Bonjour, transport is URLSession, and the
// image work is ImageIO/CoreGraphics.
//
// Build:  make -C scanner        (or: swiftc -O -swift-version 6 brscan.swift -o brscan)
//
// The DCP-T420W firmware ignores eSCL scan settings entirely - it returns
// HTTP 201 even for a body of "this is not xml at all", and always scans the
// full platen in colour as JPEG. brscan sends a correct request anyway, then
// applies mode, crop, rotation and format locally.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Errors

struct ScanError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

struct ScanInterrupted: Error {
    let signal: Int32
}

/// Handle signals on a dispatch queue, never run Foundation or HTTP in a
/// POSIX signal handler. The synchronous HTTP wait checks this flag so normal
/// stack unwinding can release the eSCL job before the process exits.
private final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var received: Int32?
    private var sources: [DispatchSourceSignal] = []

    init() {
        let queue = DispatchQueue(label: "brscan.signals")
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.lock()
                if self.received == nil { self.received = number }
                self.lock.unlock()
            }
            source.resume()
            sources.append(source)
        }
    }

    func check() throws {
        lock.lock()
        let number = received
        lock.unlock()
        if let number { throw ScanInterrupted(signal: number) }
    }
}

private let cancellation = Cancellation()

// MARK: - Constants

let unitsPerInch = 300.0  // eSCL regions are three-hundredths of an inch
let mmPerInch = 25.4

enum ColorMode: String {
    case color, gray, lineart
    var escl: String {
        switch self {
        case .color: return "RGB24"
        case .gray: return "Grayscale8"
        case .lineart: return "BlackAndWhite1"
        }
    }
}

enum OutputFormat: String {
    case pdf, jpeg, png
    var ext: String { self == .jpeg ? "jpg" : rawValue }
}

let cropPresets: [String: (Double, Double)] = [
    "a4": (210, 297), "letter": (215.9, 279.4), "a5": (148, 210),
    "a6": (105, 148), "4x6": (101.6, 152.4), "5x7": (127, 177.8),
]

// MARK: - Bonjour discovery

final class Discovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Found {
        let name: String
        let host: String
        let port: Int
        let rs: String
    }

    private let browser = NetServiceBrowser()
    private var pending: [NetService] = []
    private var results: [Found] = []
    private var done = false

    func run(timeout: TimeInterval) throws -> [Found] {
        browser.delegate = self
        browser.searchForServices(ofType: "_uscan._tcp.", inDomain: "local.")
        defer { browser.stop() }
        let deadline = Date().addingTimeInterval(timeout)
        while !done, Date() < deadline,
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.2))
        {
            try cancellation.check()
        }
        try cancellation.check()
        return results
    }

    func netServiceBrowser(
        _ b: NetServiceBrowser, didFind service: NetService,
        moreComing: Bool
    ) {
        service.delegate = self
        pending.append(service)
        service.resolve(withTimeout: 4.0)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        var rs = "eSCL"
        if let data = sender.txtRecordData() {
            let txt = NetService.dictionary(fromTXTRecord: data)
            if let v = txt["rs"], let s = String(data: v, encoding: .utf8), !s.isEmpty {
                rs = s
            }
        }
        var host = sender.hostName ?? ""
        if host.hasSuffix(".") { host.removeLast() }
        if !host.isEmpty {
            results.append(
                Found(
                    name: sender.name, host: host,
                    port: sender.port, rs: rs))
        }
        finish(sender)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        finish(sender)
    }

    private func finish(_ service: NetService) {
        pending.removeAll { $0 === service }
        // Stop early once the first batch has resolved.
        if pending.isEmpty && !results.isEmpty { done = true }
    }
}

// MARK: - HTTP

struct HTTPReply: Sendable {
    let status: Int
    let location: String?
    let data: Data
}

// Each GET of the same NextDocument URL consumes a different page.
// Keep scan data out of the shared URL cache, even for cacheable replies.
private let scannerSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
}()

/// Hands the URLSession callback's result to the thread waiting on it.
private final class Completion: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<HTTPReply, Error>?

    var result: Result<HTTPReply, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func finish(_ value: Result<HTTPReply, Error>) {
        lock.lock()
        defer { lock.unlock() }
        stored = value
    }
}

@discardableResult
func http(
    _ method: String, _ url: URL, body: Data? = nil,
    contentType: String? = nil, timeout: TimeInterval = 300,
    interruptible: Bool = true
) throws -> HTTPReply {
    if interruptible { try cancellation.check() }
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = method
    req.httpBody = body
    req.setValue("brscan/1.0", forHTTPHeaderField: "User-Agent")
    if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }

    let sem = DispatchSemaphore(value: 0)
    let completion = Completion()
    let task = scannerSession.dataTask(with: req) { data, response, error in
        if let error {
            completion.finish(.failure(error))
        } else if let r = response as? HTTPURLResponse {
            completion.finish(
                .success(
                    HTTPReply(
                        status: r.statusCode,
                        location: r.value(forHTTPHeaderField: "Location"),
                        data: data ?? Data())))
        }
        sem.signal()
    }
    task.resume()

    let deadline = DispatchTime.now() + timeout + 5
    while sem.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
        do {
            if interruptible { try cancellation.check() }
            if DispatchTime.now() >= deadline {
                throw ScanError("\(method) \(url.path) timed out")
            }
        } catch {
            task.cancel()
            throw error
        }
    }
    switch completion.result {
    case .success(let reply)?:
        return reply
    case .failure(let failure)?:
        throw ScanError(
            "Cannot reach \(url.host ?? "scanner"): "
                + failure.localizedDescription)
    case nil:
        throw ScanError("No response from \(url)")
    }
}

// MARK: - eSCL

struct PlatenCaps {
    var makeAndModel = "?"
    var version = "2.63"
    var maxWidth = 2550, maxHeight = 3507
    var colorModes: [String] = []
    var formats: [String] = []
    var resolutions: [String] = []
    var intents: [String] = []
    var opticalX = "", opticalY = ""
    var hasADF = false
}

/// Text of every element with this local name, optionally under an ancestor.
/// eSCL documents are small and regular, so matching by name is enough and
/// sidesteps namespace prefixes that vary between firmwares.
func values(in doc: XMLDocument, _ name: String, under ancestor: String? = nil) -> [String] {
    let path =
        (ancestor.map { "//*[local-name()='\($0)']" } ?? "")
        + "//*[local-name()='\(name)']"
    return ((try? doc.nodes(forXPath: path)) ?? []).compactMap {
        $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

func parseCaps(_ data: Data) throws -> PlatenCaps {
    guard let doc = try? XMLDocument(data: data) else {
        throw ScanError("Could not parse ScannerCapabilities.")
    }
    func first(_ name: String) -> String? { values(in: doc, name).first }
    func platen(_ name: String) -> [String] {
        values(in: doc, name, under: "PlatenInputCaps")
    }
    guard !values(in: doc, "PlatenInputCaps", under: "Platen").isEmpty else {
        throw ScanError("Scanner reports no platen; brscan only drives the flatbed.")
    }
    func dimension(_ name: String, default fallback: Int) throws -> Int {
        guard let text = platen(name).first else { return fallback }
        guard let value = Int(text), (1...Int(Int32.max)).contains(value) else {
            throw ScanError("ScannerCapabilities has invalid platen dimensions.")
        }
        return value
    }

    var c = PlatenCaps()
    c.makeAndModel = first("MakeAndModel") ?? c.makeAndModel
    c.version = first("Version") ?? c.version
    c.maxWidth = try dimension("MaxWidth", default: c.maxWidth)
    c.maxHeight = try dimension("MaxHeight", default: c.maxHeight)
    c.colorModes = platen("ColorMode")
    c.formats = Array(Set(platen("DocumentFormat"))).sorted()
    c.resolutions = platen("XResolution")
    c.intents = platen("Intent")
    c.opticalX = first("MaxOpticalXResolution") ?? ""
    c.opticalY = first("MaxOpticalYResolution") ?? ""
    c.hasADF = !values(in: doc, "Adf").isEmpty
    return c
}

func scanSettings(
    version: String, mode: ColorMode, mime: String, dpi: Int,
    intent: String, width: Int, height: Int
) -> Data {
    // Element order follows the eSCL schema sequence and the region carries
    // MustHonor, because scanners that do read the body can be strict about
    // both. The DCP-T420W reads none of it.
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <scan:ScanSettings xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm" \
    xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03">
      <pwg:Version>\(version)</pwg:Version>
      <scan:Intent>\(intent)</scan:Intent>
      <pwg:ScanRegions pwg:MustHonor="true">
        <pwg:ScanRegion>
          <pwg:Height>\(height)</pwg:Height>
          <pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>
          <pwg:Width>\(width)</pwg:Width>
          <pwg:XOffset>0</pwg:XOffset>
          <pwg:YOffset>0</pwg:YOffset>
        </pwg:ScanRegion>
      </pwg:ScanRegions>
      <pwg:InputSource>Platen</pwg:InputSource>
      <scan:ColorMode>\(mode.escl)</scan:ColorMode>
      <scan:XResolution>\(dpi)</scan:XResolution>
      <scan:YResolution>\(dpi)</scan:YResolution>
      <pwg:DocumentFormat>\(mime)</pwg:DocumentFormat>
      <scan:DocumentFormatExt>\(mime)</scan:DocumentFormatExt>
    </scan:ScanSettings>
    """.data(using: .utf8)!
}

func scannerState(base: URL) throws -> String {
    let reply = try http("GET", base.appendingPathComponent("ScannerStatus"), timeout: 15)
    guard reply.status == 200 else {
        throw ScanError("ScannerStatus returned HTTP \(reply.status).")
    }
    guard let doc = try? XMLDocument(data: reply.data),
        let state = values(in: doc, "State", under: "ScannerStatus").first, !state.isEmpty
    else {
        throw ScanError("ScannerStatus did not contain a readable state.")
    }
    return state
}

func runScan(base: URL, settings: Data, verbose: Bool) throws -> [Data] {
    let created = try http(
        "POST", base.appendingPathComponent("ScanJobs"),
        body: settings, contentType: "text/xml", timeout: 60)
    guard created.status == 200 || created.status == 201 else {
        throw ScanError("Scanner refused the job (HTTP \(created.status)).")
    }
    guard let location = created.location else {
        throw ScanError("Scanner accepted the job but returned no Location header.")
    }

    // Some firmwares put an unreachable host in Location; keep ours.
    guard let resolved = URL(string: location, relativeTo: base.appendingPathComponent("ScanJobs")),
        let target = URLComponents(url: resolved, resolvingAgainstBaseURL: true),
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
    else {
        throw ScanError("Bad job URL: \(location)")
    }
    comps.percentEncodedPath = target.percentEncodedPath
    while comps.percentEncodedPath.hasSuffix("/") { comps.percentEncodedPath.removeLast() }
    comps.percentEncodedQuery = target.percentEncodedQuery
    guard let job = comps.url else { throw ScanError("Bad job URL: \(location)") }
    if verbose { err("  job \(job)") }
    // Cancellation must not suppress the cleanup request itself.
    defer { _ = try? http("DELETE", job, timeout: 15, interruptible: false) }

    let next = job.appendingPathComponent("NextDocument")
    var pages: [Data] = []
    while true {
        let page = try http("GET", next)
        // 404/410 is the documented end-of-pages signal.
        if page.status == 404 || page.status == 410 { break }
        guard page.status == 200 else {
            throw ScanError("NextDocument returned HTTP \(page.status).")
        }
        guard !page.data.isEmpty else { throw ScanError("NextDocument returned an empty page.") }
        pages.append(page.data)
    }

    if pages.isEmpty { throw ScanError("Scanner returned no pages.") }
    return pages
}

// MARK: - Image processing

func loadImage(_ data: Data) throws -> CGImage {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
        let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else {
        throw ScanError("Scanner returned data that is not a readable image.")
    }
    return img
}

func cropped(
    _ img: CGImage, widthMM: Double, heightMM: Double,
    platenWmm: Double, platenHmm: Double
) -> CGImage {
    // Pixels are not square on this scanner, so scale each axis separately.
    let w = max(1, Int((min(1, widthMM / platenWmm) * Double(img.width)).rounded()))
    let h = max(1, Int((min(1, heightMM / platenHmm) * Double(img.height)).rounded()))
    // Origin is the top-left of the glass.
    return img.cropping(to: CGRect(x: 0, y: 0, width: w, height: h)) ?? img
}

func rotated(_ img: CGImage, degreesClockwise: Int) throws -> CGImage {
    let d = ((degreesClockwise % 360) + 360) % 360
    if d == 0 { return img }
    let w = img.width, h = img.height
    let swap = (d == 90 || d == 270)
    let outW = swap ? h : w, outH = swap ? w : h

    guard
        let ctx = CGContext(
            data: nil, width: outW, height: outH,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: img.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else {
        throw ScanError("Could not allocate a context for rotation.")
    }
    ctx.translateBy(x: CGFloat(outW) / 2, y: CGFloat(outH) / 2)
    // CoreGraphics rotates counter-clockwise, so negate for clockwise.
    ctx.rotate(by: -CGFloat(d) * .pi / 180)
    ctx.draw(
        img,
        in: CGRect(
            x: -CGFloat(w) / 2, y: -CGFloat(h) / 2,
            width: CGFloat(w), height: CGFloat(h)))
    guard let out = ctx.makeImage() else {
        throw ScanError("Rotation failed.")
    }
    return out
}

func toGray(_ img: CGImage, threshold: Int?) throws -> CGImage {
    let w = img.width, h = img.height
    guard
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue)
    else {
        throw ScanError("Could not allocate a greyscale context.")
    }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))

    if let threshold {
        guard let buf = ctx.data else { throw ScanError("No pixel buffer to threshold.") }
        let cutoff = UInt8(max(1, min(254, threshold)))
        let pixels = buf.bindMemory(to: UInt8.self, capacity: w * h)
        for i in 0..<(w * h) {
            pixels[i] = pixels[i] < cutoff ? 0 : 255
        }
    }
    guard let out = ctx.makeImage() else { throw ScanError("Greyscale conversion failed.") }
    return out
}

func write(
    _ img: CGImage, to url: URL, format: OutputFormat,
    widthMM: Double, heightMM: Double
) throws {
    // Finish encoding before replacing any existing scan. In particular,
    // closePDF() cannot report a filesystem write error to its caller.
    let encoded = NSMutableData()
    if format == .pdf {
        // PDF coordinates are points (1/72 inch), not scanner pixels. The
        // platen supplies the physical size even when the firmware ignores DPI.
        var box = CGRect(
            x: 0, y: 0, width: widthMM / mmPerInch * 72,
            height: heightMM / mmPerInch * 72)
        guard let consumer = CGDataConsumer(data: encoded),
            let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)
        else {
            throw ScanError("Could not create \(url.lastPathComponent).")
        }
        ctx.beginPDFPage(nil)
        ctx.draw(img, in: box)
        ctx.endPDFPage()
        ctx.closePDF()
    } else {
        let type = (format == .png ? UTType.png : UTType.jpeg).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(encoded, type, 1, nil) else {
            throw ScanError("Could not create \(url.lastPathComponent).")
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        CGImageDestinationAddImage(dest, img, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ScanError("Could not encode \(url.lastPathComponent).")
        }
    }
    try cancellation.check()
    try Data(referencing: encoded).write(to: url, options: .atomic)
}

// MARK: - CLI

func err(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

func platenMM(_ units: Int) -> Double { Double(units) / unitsPerInch * mmPerInch }

func describe(_ caps: PlatenCaps) -> String {
    var lines = [
        "Model        \(caps.makeAndModel)",
        "eSCL version \(caps.version)",
        "Sources      Platen\(caps.hasADF ? " + ADF" : " only (no document feeder)")",
        String(
            format: "Max area     %.0f x %.0f mm",
            platenMM(caps.maxWidth), platenMM(caps.maxHeight)),
    ]
    func list(_ label: String, _ items: [String], _ suffix: String = "") {
        if !items.isEmpty { lines.append(label + items.joined(separator: ", ") + suffix) }
    }
    list("Colour modes ", caps.colorModes)
    list("Formats      ", caps.formats)
    list("Resolutions  ", caps.resolutions, " dpi")
    list("Intents      ", caps.intents)
    if !caps.opticalX.isEmpty {
        lines.append("Optical      \(caps.opticalX) x \(caps.opticalY) dpi")
    }
    lines += [
        "",
        "Note: on the DCP-T420W these are claims only - the firmware",
        "ignores the settings you send and always scans the full platen",
        "in colour as JPEG. brscan applies the rest locally.",
    ]
    return lines.joined(separator: "\n")
}

/// The output format a file name implies, if any.
func inferredFormat(of path: String) -> OutputFormat? {
    switch (path as NSString).pathExtension.lowercased() {
    case "pdf": return .pdf
    case "jpg", "jpeg": return .jpeg
    case "png": return .png
    default: return nil
    }
}

/// scan.pdf, scan-2.pdf, scan-3.pdf, ...
func pageName(_ base: String, index: Int) -> String {
    guard index > 0 else { return base }
    let ns = base as NSString
    guard !ns.pathExtension.isEmpty else { return "\(base)-\(index + 1)" }
    return "\(ns.deletingPathExtension)-\(index + 1).\(ns.pathExtension)"
}

func parseCrop(_ spec: String) throws -> (Double, Double) {
    if let preset = cropPresets[spec.lowercased()] { return preset }
    let parts = spec.lowercased().split(separator: "x", omittingEmptySubsequences: false)
    guard parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]),
        w.isFinite, h.isFinite, w > 0, h > 0
    else {
        throw ScanError("Cannot parse --crop \(spec); use a preset or positive, finite WxH in mm.")
    }
    return (w, h)
}

let usage = """
    brscan - scan from a Brother DCP-T420W over eSCL

      brscan                                full platen, colour, PDF
      brscan --mode gray --out receipt.pdf
      brscan --mode lineart --rotate 180 --out doc.pdf
      brscan --crop a6 --out photo.jpg
      brscan --raw                          exactly what the scanner sent

    Options
      --host HOST        scanner address (default: discover over Bonjour)
      --port N           default 80
      --path P           eSCL root, from the TXT rs= key (default eSCL)
      --out FILE         default scan-<timestamp>.<ext>
      --format F         pdf, jpeg or png (default pdf, or from --out)
      --mode M           color, gray or lineart (default color)
      --threshold N      black/white cutoff 1-254 for lineart (default 128)
      --crop C           a4, letter, a5, a6, 4x6, 5x7, or WxH in mm
      --rotate D         0, 90, 180 or 270 clockwise
      --dpi N            requested of the device (default 300)
      --intent I         Document, TextAndGraphic, Photo, Preview
      --raw              save the scanner's bytes untouched
      --caps             show what the scanner claims, and exit
      --list             list scanners, and exit
      --status           print scanner state, exit 1 if unavailable
      -v, --verbose

    The DCP-T420W firmware ignores eSCL scan settings, so --mode, --crop,
    --rotate and --format are applied locally after the scan.
    """

struct ScanOptions {
    var host: String?, outPath: String?, cropSize: (Double, Double)?
    var port = 80, path = "eSCL", dpi = 300, rotate = 0, threshold = 128
    var mode = ColorMode.color, format: OutputFormat?, intent = "Document"
    var raw = false, wantCaps = false, wantList = false, wantStatus = false
    var verbose = false, showHelp = false

    var outputFormat: OutputFormat {
        format ?? outPath.flatMap(inferredFormat(of:)) ?? .pdf
    }

    init(_ arguments: ArraySlice<String>) throws {
        var args = arguments
        func value(_ flag: String) throws -> String {
            guard let next = args.popFirst(), !next.isEmpty, !next.hasPrefix("--") else {
                throw ScanError("\(flag) requires a value.")
            }
            return next
        }

        func integer(_ flag: String, in range: ClosedRange<Int>) throws -> Int {
            let text = try value(flag)
            guard let n = Int(text), range.contains(n) else {
                throw ScanError(
                    "Invalid \(flag): \(text) (expected \(range.lowerBound)-\(range.upperBound)).")
            }
            return n
        }

        while let a = args.popFirst() {
            switch a {
            case "--host": host = try value(a)
            case "--port": port = try integer(a, in: 1...65535)
            case "--path": path = try value(a)
            case "--out": outPath = try value(a)
            case "--format":
                let v = try value(a)
                guard let f = OutputFormat(rawValue: v == "jpg" ? "jpeg" : v)
                else { throw ScanError("bad --format") }
                format = f
            case "--mode":
                guard let m = ColorMode(rawValue: try value(a))
                else { throw ScanError("bad --mode") }
                mode = m
            case "--threshold": threshold = try integer(a, in: 1...254)
            case "--crop": cropSize = try parseCrop(value(a))
            case "--rotate":
                rotate = try integer(a, in: 0...270)
                guard rotate % 90 == 0 else {
                    throw ScanError("--rotate must be 0, 90, 180 or 270.")
                }
            case "--dpi": dpi = try integer(a, in: 1...Int(Int32.max))
            case "--intent":
                intent = try value(a)
                guard ["Document", "TextAndGraphic", "Photo", "Preview"].contains(intent) else {
                    throw ScanError("--intent must be Document, TextAndGraphic, Photo or Preview.")
                }
            case "--raw": raw = true
            case "--caps": wantCaps = true
            case "--list": wantList = true
            case "--status": wantStatus = true
            case "-v", "--verbose": verbose = true
            case "-h", "--help":
                showHelp = true
                return
            default: throw ScanError("unknown option \(a)")
            }
        }
    }
}

func savePage(_ data: Data, to url: URL, options: ScanOptions, caps: PlatenCaps) throws {
    try cancellation.check()
    if options.raw || data.starts(with: "%PDF".utf8) {
        if !options.raw {
            guard options.outputFormat == .pdf else {
                throw ScanError("Scanner returned a PDF instead of the requested image.")
            }
            guard let provider = CGDataProvider(data: data as CFData),
                let document = CGPDFDocument(provider), document.page(at: 1) != nil
            else {
                throw ScanError("Scanner returned an unreadable PDF.")
            }
        }
        try data.write(to: url, options: .atomic)
        return
    }

    var img = try loadImage(data)
    var widthMM = platenMM(caps.maxWidth), heightMM = platenMM(caps.maxHeight)
    if let size = options.cropSize {
        let originalWidth = img.width, originalHeight = img.height
        img = cropped(
            img, widthMM: size.0, heightMM: size.1,
            platenWmm: widthMM, platenHmm: heightMM)
        widthMM *= Double(img.width) / Double(originalWidth)
        heightMM *= Double(img.height) / Double(originalHeight)
        if options.verbose { err("  cropped to \(img.width)x\(img.height)px") }
    }
    if options.rotate != 0 { img = try rotated(img, degreesClockwise: options.rotate) }
    if options.rotate == 90 || options.rotate == 270 { swap(&widthMM, &heightMM) }
    switch options.mode {
    case .color: break
    case .gray: img = try toGray(img, threshold: nil)
    case .lineart: img = try toGray(img, threshold: options.threshold)
    }
    try cancellation.check()
    try write(img, to: url, format: options.outputFormat, widthMM: widthMM, heightMM: heightMM)
}

func main() -> Int32 {
    // Install signal sources before discovery or creating a scanner job.
    _ = cancellation
    let options: ScanOptions
    do {
        options = try ScanOptions(CommandLine.arguments.dropFirst())
    } catch {
        err("brscan: \(error)")
        return 2
    }
    if options.showHelp {
        print(usage)
        return 0
    }

    do {
        if options.wantList {
            let found = try Discovery().run(timeout: 6)
            if found.isEmpty {
                print("No eSCL scanners found.")
                return 1
            }
            for f in found { print("\(f.name)\n  http://\(f.host):\(f.port)/\(f.rs)") }
            return 0
        }

        var h = options.host, p = options.port, rs = options.path
        if h == nil {
            let found = try Discovery().run(timeout: 6)
            guard let first = found.first else {
                throw ScanError("No eSCL scanner found. Pass --host.")
            }
            h = first.host
            p = first.port
            rs = first.rs
            if options.verbose { err("Using \(first.name) at \(first.host):\(first.port)") }
        }

        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = h
        if p != 80 { comps.port = p }
        comps.path = "/" + rs.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let base = comps.url else { throw ScanError("Bad scanner address.") }

        if options.wantStatus {
            let state = try scannerState(base: base)
            try cancellation.check()
            print(state)
            return 0
        }

        let reply = try http("GET", base.appendingPathComponent("ScannerCapabilities"), timeout: 20)
        guard reply.status == 200 else {
            throw ScanError("ScannerCapabilities returned HTTP \(reply.status).")
        }
        let caps = try parseCaps(reply.data)
        if options.wantCaps {
            print(describe(caps))
            return 0
        }

        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let defaultName =
            "scan-\(stamp.string(from: Date()))."
            + (options.raw ? "jpg" : options.outputFormat.ext)
        let baseName = options.outPath ?? defaultName

        // A status query is advisory when the user requested a scan.
        if let state = try? scannerState(base: base), state != "Idle" && state != "Unknown" {
            err("Scanner state is \(state); trying anyway...")
        }
        try cancellation.check()

        let mime = options.outputFormat == .pdf ? "application/pdf" : "image/jpeg"
        let settings = scanSettings(
            version: caps.version, mode: options.mode, mime: mime,
            dpi: options.dpi, intent: options.intent,
            width: caps.maxWidth, height: caps.maxHeight)
        if options.verbose { err(String(data: settings, encoding: .utf8) ?? "") }

        err("Scanning...")
        let started = Date()
        let pages = try runScan(base: base, settings: settings, verbose: options.verbose)
        err(
            String(
                format: "Scanner returned %d page(s) in %.1fs",
                pages.count, Date().timeIntervalSince(started)))

        for (i, data) in pages.enumerated() {
            let name = pageName(baseName, index: i)
            let url = URL(fileURLWithPath: name)
            try savePage(data, to: url, options: options, caps: caps)

            let size =
                (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]
                    as? Int) ?? 0
            print("Wrote \(name) (\(size / 1024) KB)")
        }
        return 0

    } catch let e as ScanInterrupted {
        err("brscan: interrupted")
        return 128 + e.signal
    } catch let e as ScanError {
        err("brscan: \(e.description)")
        return 1
    } catch {
        err("brscan: \(error.localizedDescription)")
        return 1
    }
}

exit(main())
