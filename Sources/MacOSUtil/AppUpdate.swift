import Foundation
import AppKit
import AppCatalog

/// Aviso de versiones nuevas de la propia MacOSUtil: consulta la última release de GitHub y, si es más nueva que la
/// que se está ejecutando, lo dice. No descarga ni instala nada: el botón abre la página de la release.
@MainActor
@Observable
final class AppUpdateModel {
    static let repo = "drnagel/MacOSUtil"
    static let downloadPage = URL(string: "https://github.com/drnagel/MacOSUtil/releases/latest")!
    static let autoCheckKey = "checkAppUpdates"
    private static let lastCheckKey = "lastAppUpdateCheck"
    /// Última versión vista: así el aviso sigue al reabrir la app sin volver a preguntar a GitHub.
    private static let latestSeenKey = "latestAppVersion"
    nonisolated static let interval: TimeInterval = 24 * 60 * 60

    /// Versión publicada más nueva que esta, si la hay.
    private(set) var available: String?
    private(set) var isChecking = false
    @ObservationIgnored private var timer: Timer?

    /// nil al ejecutar el binario suelto (sin .app): entonces no se comprueba nada.
    static var currentVersion: String? { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String }

    static var autoCheck: Bool { UserDefaults.standard.object(forKey: autoCheckKey) as? Bool ?? true }

    enum Outcome { case available(String), upToDate(String) }

    /// `latest` si es más nueva que `current`; nil si no lo es o si no se pueden comparar.
    nonisolated static func newer(_ latest: String, than current: String) -> String? {
        Homebrew.isOlder(current, than: latest) ? latest : nil
    }

    /// ¿Toca la comprobación diaria? Una fecha futura (reloj cambiado) no la bloquea.
    nonisolated static func isDue(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return last > now || now.timeIntervalSince(last) >= interval
    }

    /// Al arrancar y después cada hora mira si ya pasó un día: la app puede llevar semanas en la barra de menús.
    func start() {
        guard timer == nil, let current = Self.currentVersion else { return }
        available = UserDefaults.standard.string(forKey: Self.latestSeenKey).flatMap { Self.newer($0, than: current) }
        autoCheckIfDue()
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            Task { @MainActor in AppModel.shared.update.autoCheckIfDue() }
        }
    }

    private func autoCheckIfDue() {
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date
        guard Self.autoCheck, !isChecking, Self.isDue(last: last, now: Date()) else { return }
        Task { _ = try? await check() }   // sin conexión no se molesta: se reintenta más tarde
    }

    func check() async throws -> Outcome {
        let current = Self.currentVersion ?? "0"
        isChecking = true
        defer { isChecking = false }
        let latest = try await GitHubRelease.latest(repo: Self.repo)
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
        UserDefaults.standard.set(latest.version, forKey: Self.latestSeenKey)
        available = Self.newer(latest.version, than: current)
        return available.map(Outcome.available) ?? .upToDate(current)
    }

    func openDownloadPage() { NSWorkspace.shared.open(Self.downloadPage) }
}
