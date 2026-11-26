// Test client: connects to the "SuperCam" Syphon server, grabs one frame, writes it as PNG.
// Usage: syphon_check <out.png>
import AppKit
import Metal
import Syphon

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "syphon_frame.png"
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!

func findServer() -> [String: Any]? {
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        if let s = SyphonServerDirectory.shared().servers.first(where: {
            ($0[SyphonServerDescriptionAppNameKey] as? String) == "SuperCam"
        }) { return s }
    }
    return nil
}

guard let desc = findServer() else { print("FAIL: SuperCam server not found"); exit(1) }
print("found server:", desc[SyphonServerDescriptionAppNameKey] ?? "", "/", desc[SyphonServerDescriptionNameKey] ?? "")

var got: MTLTexture?
let client = SyphonMetalClient(serverDescription: desc, device: device, options: nil, newFrameHandler: nil)
let deadline = Date().addingTimeInterval(5)
while got == nil && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    if client.hasNewFrame { got = client.newFrameImage() }
}
guard let tex = got else { print("FAIL: no frame received"); exit(1) }
print("frame: \(tex.width)x\(tex.height) format=\(tex.pixelFormat.rawValue)")

// Copy to a CPU-readable texture.
let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: tex.pixelFormat, width: tex.width, height: tex.height, mipmapped: false)
d.storageMode = .shared
let cpu = device.makeTexture(descriptor: d)!
let cb = queue.makeCommandBuffer()!
let blit = cb.makeBlitCommandEncoder()!
blit.copy(from: tex, to: cpu)
blit.endEncoding()
cb.commit(); cb.waitUntilCompleted()

let bpr = tex.width * 4
var bytes = [UInt8](repeating: 0, count: bpr * tex.height)
cpu.getBytes(&bytes, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
let bgra = tex.pixelFormat == .bgra8Unorm || tex.pixelFormat == .bgra8Unorm_srgb
let info = CGBitmapInfo(rawValue: (bgra ? CGBitmapInfo.byteOrder32Little.rawValue : CGBitmapInfo.byteOrder32Big.rawValue)
                        | CGImageAlphaInfo.premultipliedFirst.rawValue)
let ctx = CGContext(data: &bytes, width: tex.width, height: tex.height, bitsPerComponent: 8, bytesPerRow: bpr,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bgra ? info.rawValue
                        : CGImageAlphaInfo.premultipliedLast.rawValue)!
let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
client.stop()

// Corner samples (texture row 0 = top in Metal convention).
func px(_ x: Int, _ y: Int) -> String {
    let i = y * bpr + x * 4
    let (c0, c1, c2) = (bytes[i], bytes[i + 1], bytes[i + 2])
    let (r, g, b) = bgra ? (c2, c1, c0) : (c0, c1, c2)
    return "(\(r),\(g),\(b))"
}
let (w, h) = (tex.width, tex.height)
print("corners TL \(px(w/4, h/4)) TR \(px(3*w/4, h/4)) BL \(px(w/4, 3*h/4)) BR \(px(3*w/4, 3*h/4))")
