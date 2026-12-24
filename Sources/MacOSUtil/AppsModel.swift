import SwiftUI
import AppCatalog
import TweakEngine

@MainActor
@Observable
final class AppsModel {
    private(set) var catalog: AppCatalogFile?
    private(set) var loadError: String?
    private(set) var info: [String: CaskInfo] = [:]
    private(set) var statuses: [String: AppStatus] = [:]
    private(set) var isChecking = false
    private(set) var brewInstalled = Homebrew.isInstalled

    /// Apps marcadas para instalar.
    var selected: Set<String> = []

    // Trabajo en curso (instalar, actualizar, desinstalar)
    private(set) var isRunning = false
    private(set) var currentTask: String?
    private(set) var log: [String] = []
    var showLog = false
    var banner: AppModel.Banner?

    init() { load() }

    func load() {
        do {
            guard let dir = Catalog.locate() else { throw AppCatalogError.notFound }
            catalog = try AppCatalogFile.load(from: dir)
            loadError = nil
        } catch {
            catalog = nil
            loadError = error.localizedDescription
        }
    }

    /// Tras actualizar el catálogo: vuelve a leerlo y consulta el estado de las apps nuevas. Si nunca se consultó, ya
    /// se hará al abrir la sección; si hay una consulta en marcha, usa la lista vieja y hay que repetirla al acabar.
    func reload() {
        load()
        selected.formIntersection(catalog?.allApps.map(\.id) ?? [])
        if isChecking { checkAgain = true } else if lastChecked != nil { refresh() }
    }

    @ObservationIgnored private var checkAgain = false

    // MARK: Estado

    func status(_ a: AppEntry) -> AppStatus { statuses[a.id] ?? .unknown }

    /// Cuándo se consultó Homebrew por última vez (se muestra junto al botón «Volver a comprobar»).
    private(set) var lastChecked: Date?

    func needsAdmin(_ a: AppEntry) -> Bool { a.cask.flatMap { info[$0]?.needsAdmin } ?? false }

    func latestVersion(_ a: AppEntry) -> String? { a.cask.flatMap { info[$0]?.version } }

    var installedCount: Int { statuses.values.filter(\.isInstalled).count }

    var outdated: [AppEntry] {
        (catalog?.allApps ?? []).filter {
            switch status($0) {
            case .brew(_, true), .github(_, true): true
            default: false
            }
        }
    }

    func canSelect(_ a: AppEntry) -> Bool {
        a.isInstallable && status(a) == .notInstalled && (a.github != nil || brewInstalled) && !isRunning && requiredMacOS(a) == nil
    }

    /// Última release de cada app de GitHub (por id), de la última comprobación.
    private(set) var releases: [String: GitHubRelease] = [:]
    /// Por qué no hay release de una app de GitHub (sin publicar, sin red…), para mostrarlo.
    private(set) var releaseErrors: [String: String] = [:]

    func release(_ a: AppEntry) -> GitHubRelease? { releases[a.id] }

    /// Versión mayor de macOS que pide la app si este Mac no la cumple; nil si es compatible o no se sabe.
    func requiredMacOS(_ a: AppEntry) -> Int? {
        guard let i = a.cask.flatMap({ info[$0] }), i.isTooNew() else { return nil }
        return i.minMacOS
    }

    func toggle(_ a: AppEntry) {
        if selected.contains(a.id) { selected.remove(a.id) } else if canSelect(a) { selected.insert(a.id) }
    }

    /// Consulta Homebrew (una sola llamada para todo el catálogo) y lo que hay en /Applications.
    func refresh() {
        Task { await refreshNow() }
    }

    /// Igual que `refresh()` pero se puede esperar (exportar necesita el estado al día).
    func refreshNow() async {
        guard let catalog, !isChecking else { return }
        brewInstalled = Homebrew.isInstalled
        isChecking = true
        let tokens = catalog.allApps.compactMap(\.cask)
        let info = brewInstalled ? await Homebrew.info(tokens) : [:]
        self.info = info
        // Releases de GitHub, todas a la vez.
        let ghApps = catalog.allApps.filter { $0.github != nil }
        var rel: [String: GitHubRelease] = [:]
        var relErrors: [String: String] = [:]
        await withTaskGroup(of: (String, Result<GitHubRelease, Error>).self) { group in
            for a in ghApps {
                let (id, repo) = (a.id, a.github!)
                group.addTask {
                    do { return (id, .success(try await GitHubRelease.latest(repo: repo))) } catch { return (id, .failure(error)) }
                }
            }
            for await (id, result) in group {
                switch result {
                case .success(let r): rel[id] = r
                case .failure(let e): relErrors[id] = e.localizedDescription
                }
            }
        }
        releases = rel
        releaseErrors = relErrors
        var s: [String: AppStatus] = [:]
        for a in catalog.allApps {
            if a.github != nil {
                s[a.id] = Homebrew.githubStatus(of: a, release: rel[a.id])
            } else if a.cask != nil && !brewInstalled {
                // Sin Homebrew solo se puede saber si la app está en /Applications.
                s[a.id] = .notInstalled
            } else {
                s[a.id] = Homebrew.status(of: a, info: info)
            }
        }
        statuses = s
        selected = selected.filter { id in s[id] == .notInstalled }
        lastChecked = Date()
        isChecking = false
        if checkAgain {
            checkAgain = false
            await refreshNow()
        }
    }

    // MARK: Acciones

    func installSelected() {
        guard let catalog, !isRunning else { return }
        let apps = catalog.allApps.filter { selected.contains($0.id) && $0.isInstallable }
        let direct = apps.filter { !needsAdmin($0) }
        let admin = apps.filter { needsAdmin($0) }
        if !admin.isEmpty {
            Homebrew.openInTerminal(admin.compactMap(\.cask).map { ["install", "--cask", $0] },
                                    title: L("MacOSUtil: instalando \(admin.map(\.name).joined(separator: ", ")) (pide contraseña)"))
        }
        selected = []
        guard !direct.isEmpty else {
            if !admin.isEmpty { banner = .init(text: adminNote(admin), isError: false) }
            return
        }
        runJobs(direct.map { installJob($0) }, note: admin.isEmpty ? nil : adminNote(admin))
    }

    func upgrade(_ apps: [AppEntry]) {
        let list = apps.filter(\.isInstallable)
        let admin = list.filter { needsAdmin($0) }
        if !admin.isEmpty {
            Homebrew.openInTerminal(admin.compactMap(\.cask).map { ["upgrade", "--cask", "--greedy-auto-updates", $0] },
                                    title: L("MacOSUtil: actualizando \(admin.map(\.name).joined(separator: ", "))"))
        }
        let direct = list.filter { !needsAdmin($0) }
        guard !direct.isEmpty else { return }
        runJobs(direct.map { a in
            if a.github != nil { return githubJob(a, title: L("Actualizando \(a.name)")) }
            return (L("Actualizando \(a.name)"), { await Homebrew.upgrade(a.cask!, onLine: $0) })
        }, note: nil)
    }

    /// Instalar con Homebrew o, si es de GitHub, descargando su última release.
    private func installJob(_ a: AppEntry) -> Job {
        if a.github != nil { return githubJob(a, title: L("Instalando \(a.name)")) }
        return (L("Instalando \(a.name)"), { await Homebrew.install(a.cask!, onLine: $0) })
    }

    private func githubJob(_ a: AppEntry, title: String) -> Job {
        let release = releases[a.id], appName = a.appName ?? a.name + ".app", bundleId = a.bundleId ?? ""
        return (title, { onLine in
            guard let release else { return Homebrew.RunResult(status: 1, output: L("No hay ninguna versión publicada en GitHub.")) }
            return await release.install(appName: appName, bundleId: bundleId, onLine: onLine)
        })
    }

    func uninstall(_ a: AppEntry) {
        if a.github != nil {
            let appName = a.appName ?? a.name + ".app", bundleId = a.bundleId ?? ""
            runJobs([(L("Desinstalando \(a.name)"), { await GitHubRelease.uninstall(appName: appName, bundleId: bundleId, onLine: $0) })], note: nil)
            return
        }
        guard let token = a.cask else { return }
        if needsAdmin(a) {
            Homebrew.openInTerminal([["uninstall", "--cask", token]], title: L("MacOSUtil: desinstalando \(a.name)"))
            return
        }
        runJobs([(L("Desinstalando \(a.name)"), { await Homebrew.uninstall(token, onLine: $0) })], note: nil)
    }

    // MARK: Pasar a Homebrew

    /// Plan para pasar a Homebrew una app instalada a mano (nil si no aplica: App Store, sin info de brew…).
    func adoptPlan(_ a: AppEntry) -> Adopt.Plan? {
        guard brewInstalled, let token = a.cask, case .manual(let path) = status(a), let i = info[token] else { return nil }
        return Adopt.plan(token: token, path: path, info: i)
    }

    /// Apps del catálogo instaladas a mano que se pueden pasar a Homebrew.
    var adoptable: [AppEntry] { (catalog?.allApps ?? []).filter { adoptPlan($0) != nil } }

    /// La app está abierta ahora (sustituirla con ella abierta puede dejarla a medias).
    func isOpen(_ a: AppEntry) -> Bool {
        guard case .manual(let path) = status(a) else { return false }
        return NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.path == path }
    }

    func adopt(_ apps: [AppEntry]) {
        guard !isRunning else { return }
        let plans = apps.compactMap { a in adoptPlan(a).map { (a, $0) } }
        let terminal = plans.filter { $0.1.needsTerminal }
        let direct = plans.filter { !$0.1.needsTerminal }
        if !terminal.isEmpty {
            Homebrew.openInTerminal(terminal.map { $0.1.arguments },
                                    title: L("MacOSUtil: pasando a Homebrew \(terminal.map(\.0.name).joined(separator: ", ")) (pide contraseña)"))
        }
        let note = terminal.isEmpty ? nil
            : L("\(terminal.map(\.0.name).joined(separator: ", ")) se pasa a Homebrew en Terminal porque su instalador pide tu contraseña. Cuando termine, pulsa «Volver a comprobar».")
        guard !direct.isEmpty else {
            if let note { banner = .init(text: note, isError: false) }
            return
        }
        runJobs(direct.map { a, plan in
            (plan.mode == .adopt ? L("Adoptando \(a.name)") : L("Pasando a Homebrew \(a.name)"), { await Homebrew.adopt(plan, onLine: $0) })
        }, note: note)
    }

    func openAppStore(_ a: AppEntry) {
        if let url = a.appStoreURL { NSWorkspace.shared.open(url) }
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func adminNote(_ apps: [AppEntry]) -> String {
        L("\(apps.map(\.name).joined(separator: ", ")) se instala en Terminal porque pide tu contraseña de administrador. Cuando termine, pulsa «Volver a comprobar».")
    }

    private typealias Job = (title: String, run: (@escaping @Sendable (String) -> Void) async -> Homebrew.RunResult)

    /// Ejecuta trabajos de brew uno detrás de otro, con la salida en vivo en `log`, y muestra el resultado.
    private func runJobs(_ jobs: [Job], note: String?) {
        guard !isRunning else { return }
        Task {
            let results = await executeJobs(jobs)
            let failed = zip(jobs, results).filter { !$1 }.map(\.0.title)
            let done = results.filter { $0 }.count
            var text = done == 1 ? L("1 tarea completada.") : L("\(done) tareas completadas.")
            if !failed.isEmpty { text += "\n" + L("Con error: \(failed.joined(separator: ", ")). Mira el registro para ver el motivo.") }
            if let note { text += "\n\n" + note }
            banner = .init(text: text, isError: !failed.isEmpty)
            refresh()
        }
    }

    /// Núcleo de `runJobs`: devuelve, por cada trabajo, si terminó bien.
    private func executeJobs(_ jobs: [Job]) async -> [Bool] {
        isRunning = true
        log = []
        var results: [Bool] = []
        for job in jobs {
            currentTask = job.title
            append("==> \(job.title)")
            let result = await job.run { line in Task { @MainActor in self.append(line) } }
            results.append(result.ok)
            if !result.ok {
                // brew explica el error en sus últimas líneas
                let tail = result.output.split(separator: "\n").suffix(3).joined(separator: " ")
                append("✗ \(tail)")
            }
        }
        currentTask = nil
        isRunning = false
        return results
    }

    /// Resultado de instalar un lote desde el asistente.
    struct InstallOutcome {
        var installed: [String] = []
        var failed: [String] = []
        /// Se abrieron en Terminal porque piden contraseña.
        var inTerminal: [String] = []
    }

    /// Instala un lote y espera a que termine (lo usa el asistente). Las que piden contraseña van a Terminal.
    func install(_ apps: [AppEntry]) async -> InstallOutcome {
        var outcome = InstallOutcome()
        let list = apps.filter { $0.isInstallable && !status($0).isInstalled }
        let admin = list.filter { needsAdmin($0) }
        let direct = list.filter { !needsAdmin($0) }
        if !admin.isEmpty {
            Homebrew.openInTerminal(admin.compactMap(\.cask).map { ["install", "--cask", $0] },
                                    title: L("MacOSUtil: instalando \(admin.map(\.name).joined(separator: ", ")) (pide contraseña)"))
            outcome.inTerminal = admin.map(\.name)
        }
        guard !direct.isEmpty, !isRunning else { return outcome }
        let results = await executeJobs(direct.map { installJob($0) })
        for (a, ok) in zip(direct, results) { if ok { outcome.installed.append(a.name) } else { outcome.failed.append(a.name) } }
        refresh()
        return outcome
    }

    private func append(_ line: String) {
        log.append(line)
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }
}
