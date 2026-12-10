import Combine
import SwiftUI

/// The glasses camera shown live on the phone (about 8 frames a second). Frames are only drawn
/// on screen; nothing is uploaded or shown to Claude.
@MainActor
final class LiveFeed: ObservableObject {
  @Published private(set) var on = false
  @Published private(set) var image: UIImage?
  @Published private(set) var stale = true
  private var timer: Timer?
  private var source: (() -> CGImage?)?
  private var lastCG: CGImage?

  func start(_ source: @escaping () -> CGImage?) {
    self.source = source
    on = true
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: 0.125, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.tick() }
    }
  }

  func stop() {
    timer?.invalidate()
    timer = nil
    source = nil
    on = false
    image = nil
    lastCG = nil
    stale = true
  }

  private func tick() {
    guard let cg = source?() else {
      stale = true
      return
    }
    if cg !== lastCG {   // only redraw when the decoder has a new frame
      lastCG = cg
      image = UIImage(cgImage: cg)
    }
    stale = false
  }
}

/// The live panel on the main screen.
struct LivePanel: View {
  @ObservedObject var live: LiveFeed
  var close: () -> Void

  var body: some View {
    ZStack(alignment: .topTrailing) {
      Group {
        if let img = live.image {
          Image(uiImage: img).resizable().scaledToFit()
        } else {
          VStack(spacing: 8) {
            ProgressView().tint(.white)
            Text("Starting the glasses camera...").font(.footnote).foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .frame(maxWidth: .infinity)
      .frame(height: 300)
      .background(Color(white: 0.06))
      .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

      HStack(spacing: 6) {
        Circle().fill(live.image != nil ? Color.red : Color.gray).frame(width: 7, height: 7)
        Text("LIVE").font(.caption2.weight(.bold))
      }
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(Capsule().fill(Color.black.opacity(0.55)))
      .padding(8)
      .frame(maxWidth: .infinity, alignment: .topLeading)

      Button(action: close) {
        Text("Close").font(.footnote.weight(.semibold))
          .padding(.horizontal, 10).padding(.vertical, 5)
          .background(Capsule().fill(Color.black.opacity(0.55)))
      }
      .buttonStyle(.plain)
      .foregroundStyle(.white)
      .padding(8)
    }
  }
}

/// A picture Claude looked at, shown under the question; tap for full screen.
struct SeenThumb: View {
  let image: AppModel.SeenImage
  var open: () -> Void

  var body: some View {
    Button(action: open) {
      VStack(alignment: .leading, spacing: 4) {
        if let ui = UIImage(data: image.data) {
          Image(uiImage: ui).resizable().scaledToFill()
            .frame(width: 132, height: 132)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.15)))
        }
        Text(image.label).font(.caption2).foregroundStyle(.secondary)
      }
    }
    .buttonStyle(.plain)
  }
}

/// Full-screen picture with pinch to zoom, drag to pan, double tap to zoom in/out.
struct ImageViewer: View {
  let image: AppModel.SeenImage
  @Environment(\.dismiss) private var dismiss
  @State private var scale: CGFloat = 1
  @State private var baseScale: CGFloat = 1
  @State private var offset: CGSize = .zero
  @State private var baseOffset: CGSize = .zero

  var body: some View {
    ZStack(alignment: .topTrailing) {
      Color.black.ignoresSafeArea()
      if let ui = UIImage(data: image.data) {
        Image(uiImage: ui).resizable().scaledToFit()
          .scaleEffect(scale)
          .offset(offset)
          .gesture(
            MagnifyGesture()
              .onChanged { scale = max(1, min(6, baseScale * $0.magnification)) }
              .onEnded { _ in
                baseScale = scale
                if scale == 1 { withAnimation(.easeOut(duration: 0.2)) { offset = .zero }; baseOffset = .zero }
              }
              .simultaneously(with: DragGesture()
                .onChanged { v in
                  guard scale > 1 else { return }
                  offset = CGSize(width: baseOffset.width + v.translation.width,
                                  height: baseOffset.height + v.translation.height)
                }
                .onEnded { _ in baseOffset = offset })
          )
          .onTapGesture(count: 2) {
            withAnimation(.easeOut(duration: 0.2)) {
              if scale > 1 { scale = 1; offset = .zero } else { scale = 2.5 }
            }
            baseScale = scale
            baseOffset = offset
          }
      }
      VStack(alignment: .trailing, spacing: 6) {
        Button("Done") { dismiss() }
          .font(.body.weight(.semibold))
          .padding(.horizontal, 14).padding(.vertical, 8)
          .background(Capsule().fill(Color.white.opacity(0.15)))
          .foregroundStyle(.white)
        Text(image.label).font(.caption).foregroundStyle(.white.opacity(0.7))
      }
      .padding(16)
    }
  }
}
