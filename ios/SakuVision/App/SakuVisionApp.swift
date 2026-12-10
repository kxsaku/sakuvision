import MWDATCore
import SwiftUI

@main
struct SakuVisionApp: App {
  @StateObject private var model: AppModel
  @Environment(\.scenePhase) private var scenePhase

  init() {
    do {
      try Wearables.configure()
    } catch {
      NSLog("[SakuVision] Wearables.configure failed: \(error)")
    }
    _model = StateObject(wrappedValue: AppModel())
  }

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environmentObject(model)
        .environmentObject(model.server)
        .environmentObject(model.glasses)
        .environmentObject(model.listener)
        .environmentObject(model.phoneCamera)
        .onAppear { model.start() }
        // Callback from the Meta AI app after registration / permission prompts.
        .onOpenURL { url in model.glasses.handle(url: url) }
        .preferredColorScheme(.dark)
    }
    .onChange(of: scenePhase) { _, phase in
      // .inactive (app switcher, Control Centre) is not "closed"; only .active / .background count.
      if phase == .active { model.sceneChanged(onScreen: true) }
      if phase == .background { model.sceneChanged(onScreen: false) }
    }
  }
}
