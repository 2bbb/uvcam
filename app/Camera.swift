import Foundation

/// USB access to the Geek szitman "supercamera" (Useeplus protocol) via libusb.
final class SuperCameraUSB {
    static let deviceIDs: [(UInt16, UInt16)] = [(0x2CE3, 0x3828), (0x0329, 0x2022)]
    private static let magic: [UInt8] = [0xFF, 0x55, 0xFF, 0x55, 0xEE, 0x10]
    private static let start: [UInt8] = [0xBB, 0xAA, 0x05, 0x00, 0x00]

    private var ctx: OpaquePointer?
    private var handle: OpaquePointer?
    private var claimed: [Int32] = []

    enum USBError: Error { case notFound, failed(String) }

    init() {
        libusb_init(&ctx)
    }

    deinit {
        close()
        libusb_exit(ctx)
    }

    var isOpen: Bool { handle != nil }

    func open() throws {
        close()
        var h: OpaquePointer?
        for (vid, pid) in Self.deviceIDs {
            h = libusb_open_device_with_vid_pid(ctx, vid, pid)
            if h != nil { break }
        }
        guard let h else { throw USBError.notFound }
        handle = h
        for intf: Int32 in [0, 1] {
            let r = libusb_claim_interface(h, intf)
            if r == 0 { claimed.append(intf) }
            else if intf == 1 { close(); throw USBError.failed("claim interface 1: \(Self.err(r))") }
        }
        var r = libusb_set_interface_alt_setting(h, 1, 1)
        if r != 0 { close(); throw USBError.failed("set alt: \(Self.err(r))") }
        _ = libusb_clear_halt(h, 0x01)
        if claimed.contains(0) {
            // Times out when a previous session left the device streaming; harmless.
            _ = write(0x02, Self.magic, timeout: 300)
        }
        r = write(0x01, Self.start, timeout: 1000)
        if r != 0 { close(); throw USBError.failed("start stream: \(Self.err(r))") }
    }

    private func write(_ ep: UInt8, _ bytes: [UInt8], timeout: UInt32) -> Int32 {
        var data = bytes
        var transferred: Int32 = 0
        return libusb_bulk_transfer(handle, ep, &data, Int32(data.count), &transferred, timeout)
    }

    /// Returns (libusb status, bytes read).
    func read(into buf: UnsafeMutablePointer<UInt8>, capacity: Int, timeout: UInt32 = 1000) -> (Int32, Int) {
        var transferred: Int32 = 0
        let r = libusb_bulk_transfer(handle, 0x81, buf, Int32(capacity), &transferred, timeout)
        return (r, Int(transferred))
    }

    func close() {
        guard let h = handle else { return }
        for intf in claimed { libusb_release_interface(h, intf) }
        claimed.removeAll()
        libusb_close(h)
        handle = nil
    }

    static func err(_ code: Int32) -> String { String(cString: libusb_error_name(code)) }
    static var timeoutCode: Int32 { LIBUSB_ERROR_TIMEOUT.rawValue }
}

/// Rebuilds JPEG frames from UPP packets (one packet per bulk transfer).
struct FrameAssembler {
    private var buf = Data()
    private var header: (fid: UInt8, cam: UInt8, flags: UInt8)?
    private(set) var badPackets = 0

    /// Returns (completed JPEG frame or nil, button pressed).
    mutating func feed(_ p: UnsafeBufferPointer<UInt8>) -> (Data?, Bool) {
        guard p.count >= 12, p[0] == 0xAA, p[1] == 0xBB, p[2] == 7 || p[2] == 11 else {
            badPackets += 1; return (nil, false)
        }
        let length = Int(p[3]) | Int(p[4]) << 8
        guard 5 + length <= p.count, length >= 7 else { badPackets += 1; return (nil, false) }
        let fid = p[5], cam = p[6], flags = p[7]
        let button = flags & 0x02 != 0
        let stable = flags & ~0x02  // has_g + other bits
        var done: Data?
        if !buf.isEmpty, header?.fid != fid {
            done = buf
            buf = Data()
        }
        if buf.isEmpty {
            guard cam < 2, stable == 0 else { badPackets += 1; return (done, false) }
            header = (fid, cam, stable)
        } else if header?.fid != fid || header?.cam != cam || header?.flags != stable {
            badPackets += 1; return (done, false)
        }
        buf.append(UnsafeBufferPointer(rebasing: p[12 ..< 5 + length]))
        return (done, button)
    }
}
