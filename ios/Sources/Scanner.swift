// SPDX-License-Identifier: GPL-3.0-or-later
// Pairing: the QR code from the bridge (Mac: Settings → Bridge) or its link typed in.
import DPSBridgeKit
import SwiftUI
import VisionKit

struct QRScanner: UIViewControllerRepresentable {
    let onLink: (String) -> Void

    static var supported: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }

    func makeCoordinator() -> Coordinator { Coordinator(onLink) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let c = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                          isHighlightingEnabled: true)
        c.delegate = context.coordinator
        try? c.startScanning()
        return c
    }

    func updateUIViewController(_ c: DataScannerViewController, context: Context) {}

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onLink: (String) -> Void
        init(_ onLink: @escaping (String) -> Void) { self.onLink = onLink }

        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let b) in items { if let text = b.payloadStringValue { onLink(text) } }
        }
    }
}

struct PairView: View {
    let app: AppState
    @State private var link = ""
    @State private var scanning = false
    @State private var bad = false

    private func tryPair(_ text: String) {
        guard let a = BridgeAddress(link: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            bad = true
            return
        }
        scanning = false
        app.pair(a)
    }

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "bolt.horizontal.circle").font(.system(size: 80)).foregroundStyle(cV)
            Text("DPS-150").font(.system(size: 44, weight: .bold))
            Text("На Mac откройте DPS-150 Control → Настройки → Мост, включите режим моста и отсканируйте QR-код.")
                .multilineTextAlignment(.center).foregroundStyle(cDim).frame(maxWidth: 520)
            if QRScanner.supported {
                Button { scanning = true } label: {
                    Label("Сканировать QR-код", systemImage: "qrcode.viewfinder")
                        .font(.title2.bold()).padding(.horizontal, 24).frame(height: 64)
                }
                .buttonStyle(.borderedProminent)
            }
            HStack {
                TextField("dpsbridge://…", text: $link)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .onSubmit { tryPair(link) }
                Button("Подключить") { tryPair(link) }.frame(minHeight: 44)
            }
            .frame(maxWidth: 520)
            if bad { Text("Это не ссылка моста (dpsbridge://…)").foregroundStyle(cBad) }
            if app.adding { Button("Отмена") { app.adding = false }.frame(minHeight: 44) }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .sheet(isPresented: $scanning) {
            QRScanner(onLink: tryPair).ignoresSafeArea()
        }
    }
}
