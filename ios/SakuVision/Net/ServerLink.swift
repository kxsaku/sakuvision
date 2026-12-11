import Foundation
import Combine
import Network
import UIKit

/// WebSocket link to the SakuVision server (docs/PROTOCOL.md).
/// Reconnects forever: backoff 1, 2, 4, 8, 15 s, and immediately on network change
/// or when the app comes to the foreground.
@MainActor
final class ServerLink: NSObject, ObservableObject {
  @Published private(set) var isConnected = false
  @Published private(set) var statusText = "Not connected"
  @Published private(set) var lastModel = ""

  /// Every decoded server message (`t` + fields).
  var onMessage: (([String: Any]) -> Void)?
  /// Called each time the socket (re)opens, after `hello` was sent.
  var onConnected: (() -> Void)?

  private var settings: AppSettings
  private var session: URLSession?
  private var task: URLSessionWebSocketTask?
  /// Bumped on every connect so callbacks from an old socket are ignored.
  private var generation = 0
  private var backoff: Double = 1
  private var reconnectWork: DispatchWorkItem?
  private var pingTimer: Timer?
  private var lastPong = Date()
  private let pathMonitor = NWPathMonitor()
  private var lastPathStatus: NWPath.Status?

  init(settings: AppSettings) {
    self.settings = settings
    super.init()
    pathMonitor.pathUpdateHandler = { [weak self] path in
      let status = path.status
      Task { @MainActor in self?.pathChanged(status) }
    }
    pathMonitor.start(queue: DispatchQueue(label: "sakuvision.path"))
    NotificationCenter.default.addObserver(
      forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.reconnectNowIfNeeded() }
    }
  }

  func update(settings: AppSettings) {
    let changed = settings.host != self.settings.host || settings.port != self.settings.port
      || settings.token != self.settings.token
    self.settings = settings
    if changed { reconnectNow() }
  }

  // MARK: - Connect

  func start() { connect() }

  private func connect() {
    reconnectWork?.cancel()
    reconnectWork = nil
    teardownSocket()
    guard let url = settings.webSocketURL, !settings.token.isEmpty else {
      statusText = settings.token.isEmpty ? "Add the server token in Settings" : "Bad server address"
      return
    }
    generation += 1
    let gen = generation
    var request = URLRequest(url: url)
    request.timeoutInterval = 10
    request.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
    let config = URLSessionConfiguration.default
    config.waitsForConnectivity = false
    let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    session = s
    let t = s.webSocketTask(with: request)
    t.maximumMessageSize = 16 * 1024 * 1024
    task = t
    statusText = "Connecting"
    t.resume()
    receive(gen)
  }

  private func teardownSocket() {
    pingTimer?.invalidate()
    pingTimer = nil
    task?.cancel(with: .goingAway, reason: nil)
    task = nil
    session?.invalidateAndCancel()
    session = nil
    isConnected = false
  }

  private func scheduleReconnect() {
    guard reconnectWork == nil else { return }
    let delay = backoff
    backoff = min(backoff * 2, 15)
    statusText = "Reconnecting in \(Int(delay)) s"
    let work = DispatchWorkItem { [weak self] in
      Task { @MainActor in
        self?.reconnectWork = nil
        self?.connect()
      }
    }
    reconnectWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  func reconnectNow() {
    backoff = 1
    connect()
  }

  private func reconnectNowIfNeeded() {
    if !isConnected { reconnectNow() }
  }

  private func pathChanged(_ status: NWPath.Status) {
    defer { lastPathStatus = status }
    guard status == .satisfied, lastPathStatus != nil, lastPathStatus != status || !isConnected else { return }
    reconnectNow()
  }

  private func opened(_ gen: Int) {
    guard gen == generation else { return }
    isConnected = true
    backoff = 1
    statusText = "Connected"
    lastPong = Date()
    send([
      "t": "hello",
      "app": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
      "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
      "device": UIDevice.current.model + " " + UIDevice.current.systemVersion,
      "profileExpires": ProvisioningInfo.expirationISO() ?? NSNull(),
    ])
    pingTimer?.invalidate()
    // Every 5 s (was 20): with the 12 s limit below a dead link is found in ~12-17 s, not 65 s
    // (Dec 10 23:47: a question was sent into a link that had been dead for a minute).
    pingTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.pingTick() }
    }
    onConnected?()
  }

  private func pingTick() {
    guard isConnected else { return }
    if Date().timeIntervalSince(lastPong) > 12 {
      // Server went silent: treat the socket as dead.
      failed(generation, reason: "Server stopped answering")
      return
    }
    send(["t": "ping"])
  }

  /// The app suspects the link is dead (e.g. no receipt for a question): drop it and reconnect now.
  func forceReconnect(reason: String) {
    statusText = reason
    reconnectNow()   // connect() tears the old socket down first
  }

  private func failed(_ gen: Int, reason: String) {
    guard gen == generation else { return }
    teardownSocket()
    statusText = reason
    scheduleReconnect()
  }

  // MARK: - Receive / send

  private func receive(_ gen: Int) {
    task?.receive { [weak self] result in
      Task { @MainActor in
        guard let self, gen == self.generation else { return }
        switch result {
        case .success(let message):
          var text: String?
          switch message {
          case .string(let s): text = s
          case .data(let d): text = String(data: d, encoding: .utf8)
          @unknown default: break
          }
          if let text { self.handle(text) }
          self.receive(gen)
        case .failure(let error):
          self.failed(gen, reason: "Disconnected: \(error.localizedDescription)")
        }
      }
    }
  }

  private func handle(_ text: String) {
    guard let data = text.data(using: .utf8),
      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let t = obj["t"] as? String
    else { return }
    lastPong = Date()
    if t == "pong" { return }
    if t == "ready", let model = obj["model"] as? String { lastModel = model }
    onMessage?(obj)
  }

  func send(_ obj: [String: Any]) {
    guard let task, let data = try? JSONSerialization.data(withJSONObject: obj),
      let text = String(data: data, encoding: .utf8)
    else { return }
    let gen = generation
    task.send(.string(text)) { [weak self] error in
      if let error {
        Task { @MainActor in self?.failed(gen, reason: "Send failed: \(error.localizedDescription)") }
      }
    }
  }
}

extension ServerLink: URLSessionWebSocketDelegate {
  nonisolated func urlSession(
    _ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?
  ) {
    Task { @MainActor in
      guard webSocketTask === self.task else { return }
      self.opened(self.generation)
    }
  }

  nonisolated func urlSession(
    _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
  ) {
    Task { @MainActor in
      guard webSocketTask === self.task else { return }
      let why = closeCode == .policyViolation ? "Server refused the token" : "Server closed the connection"
      self.failed(self.generation, reason: why)
    }
  }

  nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let error else { return }
    Task { @MainActor in
      guard task === self.task else { return }
      let code = (task.response as? HTTPURLResponse)?.statusCode
      let why = code == 401 ? "Server refused the token" : "Can't reach server: \(error.localizedDescription)"
      self.failed(self.generation, reason: why)
    }
  }
}
