import AppKit
import ImageIO
import Metal
import MetalKit
import Syphon

let appName = "SuperCam"

// MARK: - Capture pipeline (USB -> JPEG -> CGImage + Syphon)

final class CaptureController {
    struct Stats { var connected = false; var size = CGSize.zero; var fps = 0.0; var message = "" }

    var onImage: ((CGImage) -> Void)?
    var onStats: ((Stats) -> Void)?
    var onButton: (() -> Void)?

    private let usb = SuperCameraUSB()
    private var thread: Thread?
    private var running = false
    private var stats = Stats()

    // Syphon
    private let device = MTLCreateSystemDefaultDevice()!
    private lazy var queue = device.makeCommandQueue()!
    private lazy var loader = MTKTextureLoader(device: device)
    private lazy var syphon = SyphonMetalServer(name: appName, device: device, options: nil)

    static let debug = ProcessInfo.processInfo.environment["SUPERCAM_DEBUG"] != nil
    private(set) var lastJPEG: Data?
    private let lock = NSLock()

    func start() {
        running = true
        _ = syphon  // announce the server immediately
        let testPattern = ProcessInfo.processInfo.environment["SUPERCAM_TESTPATTERN"] != nil
        let t = Thread { [weak self] in testPattern ? self?.testPatternLoop() : self?.loop() }
        t.name = "usb-capture"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    func stop() {
        running = false
        while thread?.isFinished == false { usleep(10_000) }
        usb.close()
        syphon.stop()
    }

    var latestJPEG: Data? { lock.lock(); defer { lock.unlock() }; return lastJPEG }

    private func report(_ change: (inout Stats) -> Void) {
        change(&stats)
        let s = stats
        DispatchQueue.main.async { self.onStats?(s) }
    }

    private func loop() {
        let capacity = 0x400
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buf.deallocate() }
        var asm = FrameAssembler()
        var frames = 0
        var windowStart = Date()
        var lastData = Date()

        while running {
            if !usb.isOpen {
                do {
                    try usb.open()
                    asm = FrameAssembler()
                    lastData = Date()
                    report { $0.connected = true; $0.message = "Connected" }
                } catch SuperCameraUSB.USBError.notFound {
                    report { $0 = Stats(); $0.message = "Waiting for camera…" }
                    Thread.sleep(forTimeInterval: 1)
                    continue
                } catch {
                    report { $0 = Stats(); $0.message = "\(error)" }
                    Thread.sleep(forTimeInterval: 1)
                    continue
                }
            }

            let (r, n) = usb.read(into: buf, capacity: capacity)
            if r == 0 {
                lastData = Date()
                let (frame, button) = asm.feed(UnsafeBufferPointer(start: buf, count: n))
                if button { DispatchQueue.main.async { self.onButton?() } }
                if let frame, frame.starts(with: [0xFF, 0xD8]) {
                    frames += 1
                    if !Self.hasEOI(frame) { truncated += 1 }
                    enqueue(frame)
                }
            } else if r == SuperCameraUSB.timeoutCode {
                if Date().timeIntervalSince(lastData) > 3 {
                    usb.close()  // stream stalled: reopen and restart
                    report { $0.connected = false; $0.message = "Stream stalled, reconnecting…" }
                }
            } else {
                usb.close()
                report { $0 = Stats(); $0.message = "Disconnected (\(SuperCameraUSB.err(r)))" }
                Thread.sleep(forTimeInterval: 0.5)
            }

            let dt = Date().timeIntervalSince(windowStart)
            if dt >= 1 {
                let fps = Double(frames) / dt
                frames = 0
                windowStart = Date()
                report { $0.fps = fps }
                totalFrames += Int((fps * dt).rounded())
                if Self.debug {
                    FileHandle.standardError.write(String(format: "%.1f fps, frames=%d, truncated=%d, bad packets=%d\n",
                                                          fps, totalFrames, truncated, asm.badPackets).data(using: .utf8)!)
                }
            }
        }
    }

    // Decoding and Syphon upload run off the USB thread: while the USB thread is busy the
    // camera drops packets and frames arrive with holes. Only the newest pending frame is kept.
    private let work = DispatchQueue(label: "frame-processing", qos: .userInteractive)
    private var pending: Data?
    private var busy = false
    private(set) var truncated = 0
    private var totalFrames = 0

    private func enqueue(_ jpeg: Data) {
        lock.lock()
        pending = jpeg
        let start = !busy
        busy = true
        lock.unlock()
        guard start else { return }
        work.async { [weak self] in self?.drain() }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let next = pending else { busy = false; lock.unlock(); return }
            pending = nil
            lock.unlock()
            handle(jpeg: next)
        }
    }

    static func hasEOI(_ d: Data) -> Bool {
        // EOI (FF D9) at the end, allowing a few bytes of padding.
        let tail = d.suffix(16)
        var prev: UInt8 = 0
        for b in tail { if prev == 0xFF && b == 0xD9 { return true }; prev = b }
        return false
    }

    /// Debug: feeds a JPEG test pattern (TL red, TR green, BL blue, BR white) through the same path.
    private func testPatternLoop() {
        let w = 640, h = 480
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        // CGContext origin is bottom-left.
        let quads: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (0, CGFloat(h / 2), 1, 0, 0), (CGFloat(w / 2), CGFloat(h / 2), 0, 1, 0),
            (0, 0, 0, 0, 1), (CGFloat(w / 2), 0, 1, 1, 1),
        ]
        for (x, y, r, g, b) in quads {
            ctx.setFillColor(red: r, green: g, blue: b, alpha: 1)
            ctx.fill(CGRect(x: x, y: y, width: CGFloat(w / 2), height: CGFloat(h / 2)))
        }
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        report { $0.connected = true; $0.message = "Test pattern" }
        while running {
            enqueue(data as Data)
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func handle(jpeg: Data) {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
        lock.lock(); lastJPEG = jpeg; lock.unlock()
        let size = CGSize(width: image.width, height: image.height)
        if size != stats.size { report { $0.size = size } }
        DispatchQueue.main.async { self.onImage?(image) }
        publishSyphon(image)
    }

    private func publishSyphon(_ image: CGImage) {
        guard syphon.hasClients else { return }
        let opts: [MTKTextureLoader.Option: Any] = [
            .SRGB: false,
            .textureUsage: MTLTextureUsage.shaderRead.rawValue,
            .textureStorageMode: MTLStorageMode.private.rawValue,
        ]
        guard let tex = try? loader.newTexture(cgImage: image, options: opts),
              let cb = queue.makeCommandBuffer() else { return }
        syphon.publishFrameTexture(tex, on: cb,
                                   imageRegion: NSRect(x: 0, y: 0, width: tex.width, height: tex.height),
                                   flipped: false)
        cb.commit()
    }
}

// MARK: - UI

final class PreviewView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .linear
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(_ image: CGImage) { layer?.contents = image }
    func clear() { layer?.contents = nil }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private let preview = PreviewView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
    private let status = NSTextField(labelWithString: "Starting…")
    private let capture = CaptureController()

    private var snapshotDir: URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent(appName)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildWindow()
        capture.onImage = { [weak self] in self?.preview.show($0) }
        capture.onStats = { [weak self] in self?.updateStatus($0) }
        capture.onButton = { [weak self] in self?.saveSnapshot(nil) }
        capture.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) { capture.stop() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func buildWindow() {
        let snapshot = NSButton(title: "Snapshot", target: self, action: #selector(saveSnapshot(_:)))
        snapshot.bezelStyle = .rounded
        status.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let bar = NSStackView(views: [status, snapshot])
        bar.orientation = .horizontal
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 8)
        bar.setHuggingPriority(.defaultHigh, for: .vertical)

        let root = NSStackView(views: [preview, bar])
        root.orientation = .vertical
        root.spacing = 0
        root.alignment = .width
        preview.setContentHuggingPriority(.defaultLow, for: .vertical)
        preview.addConstraint(preview.widthAnchor.constraint(greaterThanOrEqualToConstant: 320))
        preview.addConstraint(preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 240))

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 512),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = appName
        window.contentView = root
        window.setFrameAutosaveName("SuperCamMain")
        if !window.setFrameUsingName("SuperCamMain") { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About \(appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let fileItem = NSMenuItem(); main.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Save Snapshot", action: #selector(saveSnapshot(_:)), keyEquivalent: "s").target = self
        fileMenu.addItem(withTitle: "Show Snapshots in Finder", action: #selector(revealSnapshots(_:)), keyEquivalent: "").target = self
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu

        let windowItem = NSMenuItem(); main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = main
    }

    private func updateStatus(_ s: CaptureController.Stats) {
        if !s.connected { preview.clear() }
        var parts = [s.connected ? "● " + s.message : "○ " + s.message]
        if s.connected && s.size != .zero {
            parts.append("\(Int(s.size.width))×\(Int(s.size.height))")
            parts.append(String(format: "%.1f fps", s.fps))
        }
        parts.append("Syphon: \(appName)")
        status.stringValue = parts.joined(separator: "   ")
    }

    @objc func saveSnapshot(_ sender: Any?) {
        guard let jpeg = capture.latestJPEG else { NSSound.beep(); return }
        let fm = FileManager.default
        try? fm.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss_SSS"
        let url = snapshotDir.appendingPathComponent("SuperCam_\(f.string(from: Date())).jpg")
        do {
            try jpeg.write(to: url)
            status.stringValue = "Saved \(url.lastPathComponent)"
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc func revealSnapshots(_ sender: Any?) {
        try? FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([snapshotDir])
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
