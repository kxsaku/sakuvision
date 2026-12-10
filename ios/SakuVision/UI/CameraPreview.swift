import AVFoundation
import SwiftUI

/// Live view of the iPhone camera, so he can aim it.
struct CameraPreview: UIViewRepresentable {
  let session: AVCaptureSession

  final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
  }

  func makeUIView(context: Context) -> PreviewView {
    let v = PreviewView()
    v.previewLayer.session = session
    v.previewLayer.videoGravity = .resizeAspectFill
    v.backgroundColor = .black
    return v
  }

  func updateUIView(_ uiView: PreviewView, context: Context) {}
}
