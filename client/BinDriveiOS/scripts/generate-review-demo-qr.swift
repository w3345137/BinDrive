import AppKit
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers
import Vision

// Keep this in sync with ReviewDemoCode.payload. It contains no credentials.
let payload = "bindrive://review-demo/v1"
guard CommandLine.arguments.count == 2 else {
    fatalError("Usage: swift generate-review-demo-qr.swift output.png")
}
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let filter = CIFilter.qrCodeGenerator()
filter.message = Data(payload.utf8)
filter.correctionLevel = "H"
guard let qr = filter.outputImage,
      let source = CIContext().createCGImage(qr, from: qr.extent) else {
    fatalError("Cannot generate QR")
}

let side = 1200
let scale = side / (source.width + 8)
let qrSide = source.width * scale
precondition(qrSide + 8 * scale <= side, "QR needs a four-module quiet zone")
guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let canvas = CGContext(data: nil, width: side, height: side,
                             bitsPerComponent: 8, bytesPerRow: 0,
                             space: colorSpace,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    fatalError("Cannot create image")
}
canvas.setFillColor(NSColor.white.cgColor)
canvas.fill(CGRect(x: 0, y: 0, width: side, height: side))
canvas.interpolationQuality = .none
let margin = (side - qrSide) / 2
canvas.draw(source, in: CGRect(x: margin, y: margin, width: qrSide, height: qrSide))
guard let image = canvas.makeImage(),
      let writer = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fatalError("Cannot write image")
}
CGImageDestinationAddImage(writer, image, nil)
guard CGImageDestinationFinalize(writer) else { fatalError("Cannot finalize image") }

// Decode the produced file, not the source text, before it becomes reviewer evidence.
let request = VNDetectBarcodesRequest()
request.symbologies = [.qr]
try VNImageRequestHandler(cgImage: image).perform([request])
guard request.results?.first?.payloadStringValue == payload else {
    fatalError("Produced QR did not round-trip")
}
print("Review demo QR generated and decoded: \(destination.path)")
