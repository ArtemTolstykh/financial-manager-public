import SwiftUI
import VisionKit

func parseReceiptQR(_ raw: String) -> (key: String, amount: Int64)? {
    guard raw.utf8.count <= 256 else { return nil }
    var fields: [String: String] = [:]
    for pair in raw.split(separator: "&", omittingEmptySubsequences: false) {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, fields[String(parts[0])] == nil else { return nil }
        fields[String(parts[0])] = String(parts[1])
    }
    let locale = Locale(identifier: "en_US_POSIX")
    guard fields.count == 6, let date = fields["t"], let amount = fields["s"],
          let fn = fields["fn"], let fd = fields["i"], let fp = fields["fp"],
          let operation = fields["n"], ["1", "2", "3", "4"].contains(operation),
          fn.range(of: #"^[0-9]{16}$"#, options: .regularExpression) != nil,
          [fd, fp].allSatisfy({ $0.range(of: #"^[0-9]{1,20}$"#, options: .regularExpression) != nil }),
          amount.range(of: #"^[0-9]{1,12}(\.[0-9]{1,2})?$"#, options: .regularExpression) != nil,
          let value = Decimal(string: amount, locale: locale), value > 0 else { return nil }
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = date.count == 13 ? "yyyyMMdd'T'HHmm" : "yyyyMMdd'T'HHmmss"
    guard let parsed = formatter.date(from: date), formatter.string(from: parsed) == date else { return nil }
    let key = [fn, fd, fp].map { field -> String in
        let normalized = String(field.drop(while: { $0 == "0" }))
        return normalized.isEmpty ? "0" : normalized
    }.joined(separator: ":")
    return (key, NSDecimalNumber(decimal: value * 100).int64Value)
}

struct ReceiptScanner: UIViewControllerRepresentable {
    let onRead: (String) -> Void
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .accurate,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() }
        catch { Task { @MainActor in onFailure() } }
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
        controller.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let owner: ReceiptScanner
        private var done = false

        init(owner: ReceiptScanner) { self.owner = owner }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done else { return }
            for item in addedItems {
                guard case .barcode(let barcode) = item, let payload = barcode.payloadStringValue,
                      parseReceiptQR(payload) != nil else { continue }
                done = true
                scanner.stopScanning()
                owner.onRead(payload)
                return
            }
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            guard !done else { return }
            done = true
            owner.onFailure()
        }
    }
}
