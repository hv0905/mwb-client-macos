import Foundation

@MainActor
@Observable
final class VersionChecker {
    static let shared = VersionChecker()
    static let repository = "hv0905/mwb-client-macos"
    static let repositoryURL = URL(string: "https://github.com/\(repository)")!
    private static let latestReleaseURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!

    enum CheckState {
        case idle
        case checking
        case upToDate
        case updateAvailable(version: String, url: URL)
        case failed
    }

    private(set) var state: CheckState = .idle

    private init() {}

    var latestVersion: String? {
        if case .updateAvailable(let v, _) = state { return v }
        return nil
    }

    var releaseURL: URL? {
        if case .updateAvailable(_, let u) = state { return u }
        return nil
    }

    var isUpdateAvailable: Bool {
        if case .updateAvailable = state { return true }
        return false
    }

    var hasFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    func checkIfNeeded() {
        switch state {
        case .idle, .failed:
            break
        case .checking, .upToDate, .updateAvailable:
            return
        }

        state = .checking

        Task {
            guard let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else {
                mwbWarning(MWBLog.coordinator, "Version check: could not read current version from bundle")
                state = .failed
                return
            }

            mwbInfo(MWBLog.coordinator, "Version check: current version is \(current), fetching latest from GitHub")

            var request = URLRequest(url: Self.latestReleaseURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 15

            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await URLSession.shared.data(for: request)
            } catch {
                mwbWarning(MWBLog.coordinator, "Version check: network request failed — \(error.localizedDescription)")
                state = .failed
                return
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                mwbWarning(MWBLog.coordinator, "Version check: unexpected response type")
                state = .failed
                return
            }

            state = Self.releaseState(data: data, statusCode: httpResponse.statusCode, current: current)
        }
    }

    static func releaseState(data: Data, statusCode: Int, current: String) -> CheckState {
        if statusCode == 404 {
            mwbInfo(MWBLog.coordinator, "Version check: no published release found")
            return .upToDate
        }

        guard statusCode == 200 else {
            mwbWarning(MWBLog.coordinator, "Version check: HTTP \(statusCode)")
            return .failed
        }

        let release: GitHubRelease
        do {
            release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            mwbWarning(MWBLog.coordinator, "Version check: failed to decode response — \(error.localizedDescription)")
            return .failed
        }

        let latestVersion = release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
        guard let installed = versionComponents(current), let latest = versionComponents(latestVersion) else {
            mwbWarning(MWBLog.coordinator, "Version check: invalid version (current: \(current), latest: \(release.tagName))")
            return .failed
        }
        guard installed.lexicographicallyPrecedes(latest) else {
            mwbInfo(MWBLog.coordinator, "Version check: up to date (\(current))")
            return .upToDate
        }
        mwbInfo(MWBLog.coordinator, "Version check: update available — \(latestVersion) (current: \(current))")
        return .updateAvailable(version: latestVersion, url: release.htmlURL)
    }

    private static func versionComponents(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.filter { $0.allSatisfy(\.isNumber) }.compactMap { Int($0) }
        return parts.count == 3 && numbers.count == 3 ? numbers : nil
    }

    private struct GitHubRelease: Decodable {
        let tagName: String
        let htmlURL: URL

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
        }
    }
}
