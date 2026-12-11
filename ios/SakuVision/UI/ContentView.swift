import MWDATCore
import SwiftUI

struct ContentView: View {
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var server: ServerLink
  @EnvironmentObject var glasses: GlassesManager
  @EnvironmentObject var listener: SpeechListener
  @EnvironmentObject var phoneCam: PhoneCamera
  @State private var showSettings = false
  @State private var viewing: AppModel.SeenImage?
  /// Auto-scroll with the answer; off while he has scrolled up to read something earlier.
  @State private var followTranscript = true
  @State private var bottomVisible = true

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        statusPanel
        toolsBar
        Divider().opacity(0.3)
        transcriptView
        talkButton
      }
      .background(Color.black.ignoresSafeArea())
      .navigationTitle("SakuVision")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("Settings") { showSettings = true }
            .font(.callout.weight(.medium))
        }
      }
      .fullScreenCover(item: $viewing) { img in ImageViewer(image: img) }
      .sheet(isPresented: $showSettings) {
        SettingsView().environmentObject(model).environmentObject(glasses)
      }
    }
  }

  // MARK: - Status

  private var statusPanel: some View {
    VStack(alignment: .leading, spacing: 8) {
      StatusRow(label: "Server", value: server.statusText, good: server.isConnected)
      StatusRow(label: "Glasses", value: glassesText, good: glassesGood)
      if let b = glasses.battery {
        StatusRow(label: "Glasses battery", value: "\(b)%", good: b > 20)
      }
      if model.settings.usesPhoneCamera {
        StatusRow(label: "Camera", value: phoneCam.running ? "iPhone camera on" : "iPhone camera off",
                  good: phoneCam.running)
      } else {
        StatusRow(label: "Camera", value: cameraText, good: glasses.cameraPermission == .granted)
      }
      if let days = model.profileDaysLeft {
        StatusRow(label: "App signature", value: days <= 0 ? "Expires today" : "\(days) days left", good: days >= 2)
      }
      if !model.lastLatency.isEmpty {
        StatusRow(label: "Last answer", value: model.lastLatency, good: true)
      }
      if let err = glasses.lastError {
        Text(err).font(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      actionButtons
    }
    .padding(16)
  }

  @ViewBuilder private var actionButtons: some View {
    HStack(spacing: 12) {
      if glasses.registration != .registered {
        Button(glasses.registration == .registering ? "Connecting..." : "Connect glasses") {
          Task { await glasses.register() }
        }
        .buttonStyle(.borderedProminent)
      } else if glasses.cameraPermission == .denied || (glasses.cameraPermission == nil && glasses.deviceAvailable) {
        Button("Allow glasses camera") { Task { await glasses.requestCameraPermission() } }
          .buttonStyle(.borderedProminent)
      }
      if glasses.needsGlassesUpdate {
        Button("Update glasses") { Task { await glasses.openGlassesUpdate() } }
          .buttonStyle(.bordered)
      }
    }
    .font(.callout.weight(.semibold))
  }

  private var glassesGood: Bool {
    glasses.registration == .registered && glasses.deviceAvailable && glasses.sessionState == .started
  }

  private var glassesText: String {
    switch glasses.registration {
    case .unavailable: return "Meta AI app not available"
    case .available: return "Not connected to this app"
    case .registering: return "Connecting in Meta AI"
    case .registered:
      if !glasses.deviceAvailable { return "Registered, glasses not nearby" }
      let buttons = glasses.inputsActive ? "tap to talk" : "use the button below"
      return "\(glasses.deviceName.isEmpty ? "Connected" : glasses.deviceName) - \(glasses.sessionState.description), \(buttons)"
    @unknown default: return "Unknown"
    }
  }

  private var cameraText: String {
    switch glasses.cameraPermission {
    case .granted?: return glasses.streamState == .streaming ? "On" : "Ready (off until you ask)"
    case .denied?: return "Not allowed in Meta AI"
    default: return "Not checked yet"
    }
  }

  // MARK: - Mode, camera, quick questions

  private var toolsBar: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        Menu {
          Picker("Mode", selection: Binding(get: { model.settings.mode }, set: { model.setMode($0) })) {
            ForEach(model.modes) { m in Text(m.name).tag(m.id) }
          }
        } label: {
          HStack(spacing: 6) {
            Text("Mode").foregroundStyle(.secondary)
            Text(model.currentMode?.name ?? "General").foregroundStyle(.white)
            Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
          }
          .font(.subheadline.weight(.medium))
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
          .background(Capsule().fill(Color(white: 0.14)))
        }
        .disabled(model.modes.isEmpty)
        Spacer(minLength: 0)
        Picker("Camera", selection: Binding(
          get: { model.settings.usesPhoneCamera ? "phone" : "glasses" },
          set: { model.setCameraSource($0) })) {
          Text("Glasses").tag("glasses")
          Text("iPhone").tag("phone")
        }
        .pickerStyle(.segmented)
        .frame(width: 170)
      }
      if model.settings.usesPhoneCamera && model.settings.useCamera {
        CameraPreview(session: model.phoneCamera.session)
          .frame(height: 210)
          .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
          .overlay(alignment: .bottomLeading) {
            if let err = phoneCam.lastError {
              Text(err).font(.footnote).padding(8).foregroundStyle(.orange)
            }
          }
      }
      if !model.settings.usesPhoneCamera {
        LiveSection(live: model.live, glassesReady: glasses.cameraUsable) { model.setLiveView($0) }
      }
      if let quick = model.currentMode?.quick, !quick.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            ForEach(quick, id: \.self) { q in
              Button(q) { model.quickAsk(q) }
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().strokeBorder(Color.white.opacity(0.18)))
                .foregroundStyle(.white)
                .buttonStyle(.plain)
            }
          }
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 12)
  }

  // MARK: - Transcript

  /// Changes whenever anything at the end of the conversation grows.
  private var transcriptScrollKey: String {
    let last = model.transcript.last
    return "\(model.transcript.count)|\(last?.text.count ?? 0)|\(last?.images.count ?? 0)|\(listener.partial.count)"
  }

  private var transcriptView: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 14) {
          ForEach(model.transcript) { line in
            VStack(alignment: .leading, spacing: 3) {
              Text(line.fromUser ? "You" : "Claude")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
              if !line.text.isEmpty {
                Text(line.text)
                  .font(.body)
                  .foregroundStyle(line.fromUser ? Color.white.opacity(0.75) : Color.white)
                  .textSelection(.enabled)
              }
              if let status = line.status {
                // build 21: a message not yet delivered to the server
                Text(status)
                  .font(.caption)
                  .foregroundStyle(status == "Not sent" ? Color.red.opacity(0.8) : Color.orange.opacity(0.9))
              }
              if !line.images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                  HStack(spacing: 10) {
                    ForEach(line.images) { img in SeenThumb(image: img) { viewing = img } }
                  }
                }
                .padding(.top, 4)
              }
            }
            .id(line.id)
          }
          if !listener.partial.isEmpty {
            Text(listener.partial)
              .font(.body.italic())
              .foregroundStyle(.secondary)
              .id("partial")
          }
          // Bottom marker: on screen again = he is back at the end, so follow new text again.
          Color.clear
            .frame(height: 1)
            .id("bottom")
            .onAppear {
              bottomVisible = true
              followTranscript = true
            }
            .onDisappear { bottomVisible = false }
        }
        .padding(16)
      }
      // Dragging the list (reading something earlier) stops the auto-follow until he
      // scrolls back to the end.
      .simultaneousGesture(
        DragGesture(minimumDistance: 12)
          .onChanged { _ in followTranscript = false }
          .onEnded { _ in followTranscript = bottomVisible })
      // Follow the answer as it grows sentence by sentence, not only when a new message starts.
      .onChange(of: transcriptScrollKey) { _, _ in
        guard followTranscript else { return }
        withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
      }
    }
  }

  // MARK: - Talk button

  private var talkButton: some View {
    Button {
      model.wake()
    } label: {
      VStack(spacing: 4) {
        Text(buttonTitle)
          .font(.title3.weight(.semibold))
        Text(model.phase.rawValue)
          .font(.footnote)
          .foregroundStyle(.white.opacity(0.7))
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 20)
      .background(
        RoundedRectangle(cornerRadius: 18, style: .continuous)
          .fill(buttonColor)
      )
      .foregroundStyle(.white)
      .animation(.easeInOut(duration: 0.2), value: model.phase)
    }
    .buttonStyle(.plain)
    .padding(16)
  }

  private var buttonTitle: String {
    switch model.phase {
    case .idle: return model.settings.alwaysListening ? "Say \"Hey Claude\" or tap" : "Tap to talk"
    case .listening: return "Listening - tap to cancel"
    case .thinking: return "Thinking - tap to stop"
    case .speaking: return "Tap to interrupt"
    }
  }

  private var buttonColor: Color {
    switch model.phase {
    case .idle: return Color(white: 0.16)
    case .listening: return Color(red: 0.13, green: 0.42, blue: 0.85)
    case .thinking: return Color(red: 0.35, green: 0.30, blue: 0.70)
    case .speaking: return Color(red: 0.12, green: 0.55, blue: 0.40)
    }
  }
}

struct StatusRow: View {
  let label: String
  let value: String
  let good: Bool

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Circle()
        .fill(good ? Color.green : Color.orange)
        .frame(width: 7, height: 7)
      Text(label)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.secondary)
        .frame(width: 118, alignment: .leading)
      Text(value)
        .font(.subheadline)
        .foregroundStyle(.white)
        .lineLimit(2)
      Spacer(minLength: 0)
    }
  }
}

/// "Live view" button, or the live panel while it is open.
private struct LiveSection: View {
  @ObservedObject var live: LiveFeed
  let glassesReady: Bool
  var set: (Bool) -> Void

  var body: some View {
    if live.on {
      LivePanel(live: live) { set(false) }
    } else {
      Button { set(true) } label: {
        Text("Live view from glasses")
          .font(.footnote.weight(.medium))
          .padding(.horizontal, 12).padding(.vertical, 7)
          .background(Capsule().strokeBorder(Color.white.opacity(0.18)))
      }
      .buttonStyle(.plain)
      .foregroundStyle(glassesReady ? .white : .secondary)
      .disabled(!glassesReady)
    }
  }
}
