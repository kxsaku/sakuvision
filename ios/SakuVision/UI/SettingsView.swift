import AVFoundation
import MWDATCore
import SwiftUI

struct SettingsView: View {
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var glasses: GlassesManager
  @Environment(\.dismiss) private var dismiss
  @State private var draft = AppSettings()
  @State private var voices: [AVSpeechSynthesisVoice] = []
  @State private var confirmUnregister = false

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Server address", text: $draft.host)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
          Stepper("Port \(draft.port)", value: $draft.port, in: 1...65535)
          SecureField("Token", text: $draft.token)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          Button("Paste token from clipboard") {
            if let s = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) {
              draft.token = s
            }
          }
        } header: {
          Text("Server")
        } footer: {
          Text("docker-host over Tailscale: 100.77.187.77, port 18790.")
        }

        Section {
          Toggle("Keep working when the app is closed", isOn: Binding(
            get: { draft.keepsRunning }, set: { draft.backgroundMode = $0 }))
        } header: {
          Text("Background")
        } footer: {
          Text(
            "Say \"Hey Claude\" (or \"Jarvis\") any time, even with SakuVision closed or the phone locked. The microphone stays open, so iOS shows the microphone indicator and glasses audio stays at call quality. With the app closed, pictures come only from the glasses and only when you ask it to look. Open SakuVision once after the phone restarts or after you swipe it away. \"Hey Meta\" still goes to Meta AI."
          )
        }

        Section {
          // Background mode needs the wake word, so it is shown on (and locked) while that is on.
          Toggle("Always listen for \"Hey Claude\"", isOn: Binding(
            get: { draft.wakeWordMode || draft.keepsRunning }, set: { draft.wakeWordMode = $0 }))
            .disabled(draft.keepsRunning)
          Toggle("Attach what the camera sees", isOn: $draft.useCamera)
          Picker("Camera", selection: Binding(
            get: { draft.usesPhoneCamera ? "phone" : "glasses" },
            set: { draft.cameraSource = $0 })) {
            Text("Glasses").tag("glasses")
            Text("iPhone back camera").tag("phone")
          }
          Toggle("\"Hey Claude\" over an answer stops it", isOn: $draft.voiceBargeIn)
          Toggle("Hi-fi voice in the glasses", isOn: Binding(
            get: { draft.usesHiFiVoice }, set: { draft.hiFiVoice = $0 }))
          Toggle("Greet me when I put the glasses on", isOn: Binding(
            get: { draft.greets }, set: { draft.greetOnWear = $0 }))
          Picker("Thinking sound", selection: Binding(
            get: { draft.thinkingSoundName }, set: { draft.thinkingSound = $0 })) {
            Text("Calm Ambient Dreamscape").tag("dreamscape")
            Text("Dark lo-fi").tag("darklofi")
            Text("Deep purr").tag("deeppurr")
            Text("Orb").tag("orb")
            Text("Off").tag("off")
          }
          .onChange(of: draft.thinkingSoundName) { _, name in
            ThinkingSound.shared.preview(name, volume: Float(draft.thinkingSoundVolume))
          }
          if draft.thinkingSoundName != "off" {
            HStack {
              Text("Volume")
              Slider(value: Binding(
                get: { draft.thinkingSoundVolume }, set: { draft.thinkingVolume = $0 }), in: 0.05...1,
                onEditingChanged: { editing in
                  if !editing { ThinkingSound.shared.preview(draft.thinkingSoundName, volume: Float(draft.thinkingSoundVolume)) }
                })
            }
          }
          Toggle("Activity cues", isOn: Binding(
            get: { draft.activityCuesOn }, set: { draft.activityCues = $0 }))
            .onChange(of: draft.activityCuesOn) { _, on in
              ThinkingSound.shared.cuesEnabled = on
              if on { ThinkingSound.shared.previewCue("read") }
            }
        } header: {
          Text("Behaviour")
        } footer: {
          Text(
            "Off: double-tap the glasses (or press the capture button) to talk. On: the glasses microphone stays open, which switches glasses audio to call quality. The iPhone camera works only while SakuVision is on screen."
          )
        }

        Section("Timing") {
          LabeledSlider(
            title: "End of sentence after", value: $draft.silenceSeconds, range: 0.3...1.5, step: 0.05, unit: "s")
          LabeledSlider(
            title: "Follow-up window", value: $draft.followUpSeconds, range: 0...20, step: 1, unit: "s")
          LabeledSlider(
            title: "Camera stays on for", value: $draft.cameraIdleSeconds, range: 0...120, step: 5, unit: "s")
        }

        Section {
          Picker("Voice engine", selection: engineBinding) {
            ForEach(model.voiceEngines) { e in
              Text("\(e.name) (\(e.device))").tag(e.id)
            }
            if draft.engine != "iphone" && !model.voiceEngines.contains(where: { $0.id == draft.engine }) {
              Text(draft.engine.capitalized).tag(draft.engine)
            }
            Text("iPhone (on-device)").tag("iphone")
          }
          if draft.usesServerVoice {
            let serverVoices = model.voiceEngines.first { $0.id == draft.engine }?.voices ?? []
            Picker("Voice", selection: serverVoiceBinding) {
              ForEach(serverVoices) { v in Text(v.name).tag(v.id) }
              if serverVoices.isEmpty { Text("Default").tag("") }
            }
            Button("Play sample") { previewServer() }
            LabeledSlider(
              title: "Speed",
              value: Binding(get: { draft.serverSpeed ?? 1.0 }, set: { draft.serverSpeed = $0 }),
              range: 0.7...1.4, step: 0.05, unit: "x")
          } else {
            Picker("Voice", selection: $draft.voiceIdentifier) {
              Text("Best available").tag("")
              ForEach(voices, id: \.identifier) { v in
                Text("\(v.name) (\(qualityName(v.quality)))").tag(v.identifier)
              }
            }
            .onChange(of: draft.voiceIdentifier) { _, id in
              model.speaker.preview(voiceIdentifier: id, rate: draft.speechRate)
            }
            Button("Play sample") {
              model.speaker.preview(voiceIdentifier: draft.voiceIdentifier, rate: draft.speechRate)
            }
            LabeledSlider(
              title: "Speed",
              value: Binding(get: { Double(draft.speechRate) }, set: { draft.speechRate = Float($0) }),
              range: 0.4...0.65, step: 0.01, unit: "")
          }
          if !model.voiceStatus.isEmpty {
            Text(model.voiceStatus).font(.footnote).foregroundStyle(.secondary)
          }
        } header: {
          Text("Voice")
        } footer: {
          Text(
            "GPU and CPU voices run on saku-server. Only the selected engine is loaded; switching unloads the others. The first sample after switching can take up to a minute while the model loads."
          )
        }

        Section("Glasses") {
          LabeledContent("Registration", value: glasses.registration.description)
          LabeledContent("Session", value: glasses.sessionState.description)
          LabeledContent("Buttons", value: glasses.inputsActive ? "Active" : "Not active")
          Button("Connect glasses in Meta AI") { Task { await glasses.register() } }
          Button("Allow glasses camera") { Task { await glasses.requestCameraPermission() } }
          Button("Disconnect this app from the glasses", role: .destructive) { confirmUnregister = true }
        }
      }
      .navigationTitle("Settings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            model.settings = draft
            dismiss()
          }
          .fontWeight(.semibold)
        }
      }
      .confirmationDialog("Disconnect SakuVision from your glasses?", isPresented: $confirmUnregister) {
        Button("Disconnect", role: .destructive) { Task { await glasses.unregister() } }
      }
      .onAppear {
        draft = model.settings
        voices = Speaker.availableVoices()
        model.requestVoices()
      }
      .onDisappear { model.settingsClosed() }
    }
  }

  private var engineBinding: Binding<String> {
    Binding(
      get: { draft.engine },
      set: { new in
        guard new != draft.engine else { return }
        draft.voiceEngine = new
        draft.serverVoice = nil
        if new == "iphone" {
          model.speaker.preview(voiceIdentifier: draft.voiceIdentifier, rate: draft.speechRate)
        } else {
          previewServer()
        }
      })
  }

  private var serverVoiceBinding: Binding<String> {
    Binding(
      get: {
        draft.serverVoice ?? model.voiceEngines.first { $0.id == draft.engine }?.voices.first?.id ?? ""
      },
      set: { new in
        draft.serverVoice = new
        previewServer()
      })
  }

  private func previewServer() {
    let voice = draft.serverVoice ?? model.voiceEngines.first { $0.id == draft.engine }?.voices.first?.id ?? ""
    model.previewServerVoice(engine: draft.engine, voice: voice, speed: draft.serverSpeed ?? 1.0)
  }

  private func qualityName(_ q: AVSpeechSynthesisVoiceQuality) -> String {
    switch q {
    case .premium: return "Premium"
    case .enhanced: return "Enhanced"
    default: return "Default"
    }
  }
}

struct LabeledSlider: View {
  let title: String
  @Binding var value: Double
  let range: ClosedRange<Double>
  let step: Double
  let unit: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(title)
        Spacer()
        Text(String(format: step < 1 ? "%.2f%@" : "%.0f%@", value, unit.isEmpty ? "" : " " + unit))
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }
      Slider(value: $value, in: range, step: step)
    }
  }
}
