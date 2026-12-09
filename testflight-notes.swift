// Fills in TestFlight's "What to Test" for a release, through the App Store
// Connect API, using the API key set up for app-release.zsh
// (~/.appstoreconnect/api_key.env and private_keys/AuthKey_<id>.p8).
// app-release.zsh runs it in the background after an upload.
//
//   swift ~/Coding/scripts/testflight-notes.swift check <bundle id>
//       Read only: shows the latest builds and whether each has What to Test.
//   swift ~/Coding/scripts/testflight-notes.swift set <bundle id> <version> <build> <notes file> [IOS MAC_OS] [--dry-run]
//       Waits (up to 30 minutes) for that build to appear on each platform,
//       then sets its English What to Test to the file's text. With --dry-run
//       it only says which builds it would change, and doesn't wait.
//
// A build shows up in App Store Connect a few minutes after its upload, while
// Apple is still processing it; What to Test can be set from then on.

import CryptoKit
import Foundation

let usage = "Usage: swift testflight-notes.swift check <bundle id> | set <bundle id> <version> <build> <notes file> [IOS MAC_OS] [--dry-run]"
var arguments = Array(CommandLine.arguments.dropFirst())
let dryRun = arguments.contains("--dry-run")
arguments.removeAll { $0 == "--dry-run" }
guard arguments.count >= 2, ["check", "set"].contains(arguments[0]) else {
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(1)
}
let command = arguments.removeFirst()
let bundleID = arguments.removeFirst()
let api = URL(string: "https://api.appstoreconnect.apple.com/v1/")!

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

// MARK: Sign in

struct Key {
    let id: String
    let issuer: String
    let privateKey: P256.Signing.PrivateKey
}

func loadKey() -> Key {
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".appstoreconnect")
    guard let env = try? String(contentsOf: folder.appendingPathComponent("api_key.env"), encoding: .utf8) else {
        fail("No API key set up (~/.appstoreconnect/api_key.env).")
    }
    var values: [String: String] = [:]
    for line in env.split(whereSeparator: \.isNewline) {
        let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, !parts[0].hasPrefix("#") else { continue }
        values[parts[0]] = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }
    guard let id = values["ASC_KEY_ID"], let issuer = values["ASC_ISSUER_ID"] else {
        fail("ASC_KEY_ID or ASC_ISSUER_ID is missing from ~/.appstoreconnect/api_key.env.")
    }
    let keyURL = folder.appendingPathComponent("private_keys/AuthKey_\(id).p8")
    guard let pem = try? String(contentsOf: keyURL, encoding: .utf8),
          let privateKey = try? P256.Signing.PrivateKey(pemRepresentation: pem) else {
        fail("Couldn't read the API key at \(keyURL.path).")
    }
    return Key(id: id, issuer: issuer, privateKey: privateKey)
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

/// A token App Store Connect accepts for 20 minutes.
func token(_ key: Key) -> String {
    let now = Int(Date().timeIntervalSince1970)
    let header = try! JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": key.id, "typ": "JWT"])
    let claims = try! JSONSerialization.data(withJSONObject: [
        "iss": key.issuer, "iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1",
    ] as [String: Any])
    let signingInput = base64URL(header) + "." + base64URL(claims)
    let signature = try! key.privateKey.signature(for: Data(signingInput.utf8))
    return signingInput + "." + base64URL(signature.rawRepresentation)
}

// MARK: Requests

let key = loadKey()

func request(_ method: String, _ path: String, _ query: [String: String] = [:], body: [String: Any]? = nil) async -> [String: Any] {
    var components = URLComponents(url: api.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
    if !query.isEmpty { components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
    var request = URLRequest(url: components.url!)
    request.httpMethod = method
    request.setValue("Bearer \(token(key))", forHTTPHeaderField: "Authorization")
    if let body {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try! JSONSerialization.data(withJSONObject: body)
    }
    let data: Data
    let response: URLResponse
    do {
        (data, response) = try await URLSession.shared.data(for: request)
    } catch {
        fail("Couldn't reach App Store Connect: \(error.localizedDescription)")
    }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
        let detail = String(data: data, encoding: .utf8) ?? ""
        fail("App Store Connect said \(status) to \(method) \(path): \(detail.prefix(500))")
    }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}

func items(_ json: [String: Any], _ key: String = "data") -> [[String: Any]] {
    json[key] as? [[String: Any]] ?? []
}

func attributes(_ item: [String: Any]) -> [String: Any] {
    item["attributes"] as? [String: Any] ?? [:]
}

func appID() async -> String {
    let apps = items(await request("GET", "apps", ["filter[bundleId]": bundleID]))
    guard let id = apps.first?["id"] as? String else { fail("No app with bundle ID \(bundleID) in App Store Connect.") }
    return id
}

func appName(_ id: String) async -> String {
    attributes(await request("GET", "apps/\(id)")["data"] as? [String: Any] ?? [:])["name"] as? String ?? "The app"
}

/// Builds with their platform (IOS, MAC_OS) and marketing version.
func builds(_ query: [String: String]) async -> [(id: String, number: String, platform: String, version: String, state: String)] {
    var query = query
    query["include"] = "preReleaseVersion"
    let json = await request("GET", "builds", query)
    var versions: [String: (platform: String, version: String)] = [:]
    for item in items(json, "included") where item["type"] as? String == "preReleaseVersions" {
        let a = attributes(item)
        versions[item["id"] as? String ?? ""] = (a["platform"] as? String ?? "?", a["version"] as? String ?? "?")
    }
    return items(json).map { build in
        let a = attributes(build)
        let relationship = (build["relationships"] as? [String: Any])?["preReleaseVersion"] as? [String: Any]
        let versionID = (relationship?["data"] as? [String: Any])?["id"] as? String ?? ""
        let info = versions[versionID] ?? ("?", "?")
        return (build["id"] as? String ?? "", a["version"] as? String ?? "?", info.platform, info.version,
                a["processingState"] as? String ?? "?")
    }
}

func englishNotes(buildID: String) async -> (id: String, text: String)? {
    let localizations = items(await request("GET", "builds/\(buildID)/betaBuildLocalizations"))
    guard let english = localizations.first(where: { (attributes($0)["locale"] as? String ?? "").hasPrefix("en") }) else { return nil }
    return (english["id"] as? String ?? "", attributes(english)["whatsNew"] as? String ?? "")
}

func setNotes(buildID: String, text: String) async {
    if let existing = await englishNotes(buildID: buildID) {
        _ = await request("PATCH", "betaBuildLocalizations/\(existing.id)", body: [
            "data": ["type": "betaBuildLocalizations", "id": existing.id, "attributes": ["whatsNew": text]],
        ])
    } else {
        _ = await request("POST", "betaBuildLocalizations", body: [
            "data": [
                "type": "betaBuildLocalizations",
                "attributes": ["locale": "en-US", "whatsNew": text],
                "relationships": ["build": ["data": ["type": "builds", "id": buildID]]],
            ],
        ])
    }
}

func platformName(_ platform: String) -> String {
    switch platform {
    case "IOS": "iPhone/iPad"
    case "MAC_OS": "Mac"
    default: platform
    }
}

// MARK: Commands

switch command {
case "check":
    let app = await appID()
    print("\(await appName(app)) (\(bundleID)) in App Store Connect: app \(app). Latest builds:")
    for build in await builds(["filter[app]": app, "sort": "-uploadedDate", "limit": "6"]) {
        let notes = await englishNotes(buildID: build.id)
        let summary = notes.map { $0.text.isEmpty ? "empty What to Test" : "What to Test: \($0.text.prefix(50).replacingOccurrences(of: "\n", with: " "))…" } ?? "no What to Test"
        print("  \(build.version) (\(build.number)) \(platformName(build.platform)), \(build.state.lowercased()), \(summary)")
    }

case "set":
    guard arguments.count >= 3 else { fail(usage) }
    let (version, number, notesPath) = (arguments[0], arguments[1], arguments[2])
    let platforms = arguments.count > 3 ? Array(arguments[3...]) : ["IOS", "MAC_OS"]
    guard var text = try? String(contentsOfFile: notesPath, encoding: .utf8) else { fail("Can't read \(notesPath).") }
    text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.count > 4000 { text = String(text.prefix(3990)) + "…" }
    guard !text.isEmpty else { fail("\(notesPath) is empty; nothing to set.") }

    let app = await appID()
    var remaining = Set(platforms)
    let deadline = Date().addingTimeInterval(30 * 60)
    while !remaining.isEmpty {
        let found = await builds(["filter[app]": app, "filter[version]": number, "filter[preReleaseVersion.version]": version, "limit": "10"])
        for build in found where remaining.contains(build.platform) {
            if dryRun {
                let current = await englishNotes(buildID: build.id)?.text ?? ""
                print("Would set What to Test for \(version) (\(number)) on \(platformName(build.platform)) (now \(current.isEmpty ? "empty" : "\(current.count) characters")).")
            } else {
                await setNotes(buildID: build.id, text: text)
                print("Set What to Test for \(version) (\(number)) on \(platformName(build.platform)).")
            }
            remaining.remove(build.platform)
        }
        if remaining.isEmpty { break }
        if dryRun {
            print("Not in App Store Connect yet: \(remaining.sorted().map(platformName).joined(separator: " and ")).")
            break
        }
        guard Date() < deadline else {
            fail("Gave up after 30 minutes: \(version) (\(number)) hasn't appeared in App Store Connect for \(remaining.sorted().map(platformName).joined(separator: " and ")).")
        }
        try? await Task.sleep(for: .seconds(30))
    }

default:
    fail(usage)
}
