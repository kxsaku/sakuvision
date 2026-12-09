import Foundation

/// Reads the expiry date of the provisioning profile the app was signed with
/// (embedded.mobileprovision). With a free Apple ID this is ~7 days out; the
/// server alerts if it gets close and the auto-refresh hasn't happened.
enum ProvisioningInfo {
  static func expirationDate() -> Date? {
    guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
      let data = try? Data(contentsOf: url)
    else { return nil }
    // The profile is a CMS-signed blob with a plain XML plist inside it.
    guard let start = data.range(of: Data("<?xml".utf8)),
      let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
    else { return nil }
    let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
    guard
      let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)
        as? [String: Any]
    else { return nil }
    return plist["ExpirationDate"] as? Date
  }

  static func expirationISO() -> String? {
    guard let d = expirationDate() else { return nil }
    return ISO8601DateFormatter().string(from: d)
  }

  static func daysLeft() -> Int? {
    guard let d = expirationDate() else { return nil }
    return Int(floor(d.timeIntervalSinceNow / 86_400))
  }
}
