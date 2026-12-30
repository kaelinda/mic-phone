import AVFoundation
import CoreImage
import PhotosUI
import SwiftUI
import Vision
import VisionKit

struct PairingView: View {
    let pair: (String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var photo: PhotosPickerItem?
    @State private var choosingPhoto = false
    @State private var error: String?
    @State private var authorized = false
    @State private var finished = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("在 Mac 的 Mic Phone 中选择「配对 iPhone」，扫描或导入配对二维码。")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                ZStack {
                    if let error {
                        ContentUnavailableView {
                            Label("暂时无法扫码", systemImage: "qrcode.viewfinder")
                        } description: {
                            Text(error)
                        } actions: {
                            if AVCaptureDevice.authorizationStatus(for: .video) == .denied {
                                Link("前往设置", destination: URL(string: UIApplication.openSettingsURLString)!)
                            } else if authorized {
                                Button("重新扫描") { self.error = nil }
                            } else if DataScannerViewController.isSupported,
                                      AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                                Button("打开相机", action: requestCamera)
                            }
                        }
                    } else if !authorized {
                        VStack(spacing: 14) {
                            Image(systemName: "qrcode.viewfinder").font(.largeTitle)
                            Text("相机仅用于扫码。也可以直接选择一张照片，无需打开相机。")
                                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            Button("打开相机", action: requestCamera).buttonStyle(.borderedProminent)
                        }.padding()
                    } else if phase == .active, !choosingPhoto, photo == nil {
                        CameraScanner { value in
                            if let value { submit(value) }
                            else { error = "相机暂时不可用，请稍后重试或从照片选择二维码。" }
                        }
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 24))
                .clipShape(RoundedRectangle(cornerRadius: 24))

                Button { choosingPhoto = true } label: {
                    Label("从照片选择二维码", systemImage: "photo.on.rectangle")
                }
                .buttonStyle(.bordered).controlSize(.large)
                .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
                Text("请允许「本地网络」，以便查找并连接同一网络中的 Mac。")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(24)
            .navigationTitle("配对 Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
        .onChange(of: phase, initial: true) { if phase == .active { checkCamera() } }
        .task(id: photo) {
            guard let photo else { return }
            defer { self.photo = nil }
            guard let data = try? await photo.loadTransferable(type: Data.self),
                  let code = await Self.readCode(data), !Task.isCancelled else {
                if !Task.isCancelled { error = "照片中未找到二维码，请重新选择。" }
                return
            }
            submit(code)
        }
    }

    private func requestCamera() {
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .video)
            checkCamera()
        }
    }

    private func checkCamera() {
        guard DataScannerViewController.isSupported else {
            error = "当前设备不支持相机扫描。可从照片中选择 Mac 的配对二维码。"
            return
        }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .authorized && !authorized { error = nil }
        authorized = status == .authorized
        if status == .denied || status == .restricted {
            error = "相机访问受限，请允许使用相机或从照片选择二维码。"
        }
    }

    private func submit(_ code: String) {
        guard !finished else { return }
        do {
            try pair(code)
            finished = true
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    nonisolated private static func readCode(_ data: Data) async -> String? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? VNImageRequestHandler(data: data).perform([request])
        if let value = request.results?.first?.payloadStringValue { return value }
        // Vision can be unavailable on a simulator without hardware acceleration.
        guard let image = CIImage(data: data),
              let detector = CIDetector(ofType: CIDetectorTypeQRCode,
                                        context: CIContext(options: [.useSoftwareRenderer: true]),
                                        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        else { return nil }
        return detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first
    }
}

private struct CameraScanner: UIViewControllerRepresentable {
    let completion: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            isHighFrameRateTrackingEnabled: false,
            isGuidanceEnabled: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() }
        catch { Task { @MainActor in completion(nil) } }
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.delegate = nil
        scanner.stopScanning()
    }

    final class Coordinator: DataScannerViewControllerDelegate {
        let completion: (String?) -> Void
        init(completion: @escaping (String?) -> Void) { self.completion = completion }

        func dataScanner(_ scanner: DataScannerViewController,
                         didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard case let .barcode(item) = addedItems.first, let code = item.payloadStringValue else { return }
            scanner.stopScanning()
            completion(code)
        }

        func dataScanner(_ scanner: DataScannerViewController,
                         becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            completion(nil)
        }
    }
}
