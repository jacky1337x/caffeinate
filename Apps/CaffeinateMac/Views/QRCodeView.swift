import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Renders a crisp, pixel-aligned QR code using CoreImage `CIQRCodeGenerator`.
struct QRCodeView: View {
    let payload: String
    var size: CGFloat = 196

    var body: some View {
        Group {
            if let cgImage = Self.generateQRCode(from: payload) {
                Image(decorative: cgImage, scale: 1.0)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 1)
                    )
            } else {
                ContentUnavailableView(
                    String(localized: "Couldn’t create a QR code"),
                    systemImage: "qrcode",
                    description: Text(String(localized: "Generate a new pairing code below."))
                )
                .frame(width: size, height: size)
            }
        }
    }

    private static func generateQRCode(from string: String) -> CGImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"

        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        return context.createCGImage(scaled, from: scaled.extent)
    }
}
