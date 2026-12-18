import Foundation

/// Fetches the server-hosted ambient "bed" and caches it on disk (build 29, Dec 18 2026).
/// The long track is NOT bundled in the public app — the server advertises it in the `ready`
/// message and the app downloads it once, then plays from the cache. Swapping the bed is a
/// server-side file change (no rebuild): a new `ver` triggers a fresh download.
enum BedSound {
  private static var dir: URL {
    let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("beds", isDirectory: true)
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
  }

  /// Ensure `name` at version `ver` is cached; returns its local URL. Re-downloads only when the
  /// file is missing or the version changed. Returns nil on failure (caller keeps the old bed).
  static func ensureCached(name: String, ver: String, base: URL, token: String) async -> URL? {
    let safe = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
    let local = dir.appendingPathComponent("\(ver)-\(safe)")
    if FileManager.default.fileExists(atPath: local.path) { return local }

    var req = URLRequest(url: base.appendingPathComponent("sound").appendingPathComponent(name))
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.timeoutInterval = 30
    do {
      let (data, resp) = try await URLSession.shared.data(for: req)
      guard let http = resp as? HTTPURLResponse, http.statusCode == 200, data.count > 2048 else { return nil }
      try data.write(to: local, options: .atomic)
      // Drop older versions of this same bed to keep the cache small.
      let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
      for f in files where f.lastPathComponent.hasSuffix("-\(safe)") && f != local {
        try? FileManager.default.removeItem(at: f)
      }
      return local
    } catch {
      return nil
    }
  }
}
