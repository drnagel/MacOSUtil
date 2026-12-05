import Foundation
import AppKit
import CryptoKit

/// Apps que se publican como releases de GitHub (un .zip con la .app dentro), sin pasar por Homebrew.
///
/// Lo que tiene que publicar el repositorio:
/// - una release normal (ni borrador ni pre-release), con la etiqueta `vX.Y.Z` o `X.Y.Z`;
/// - un único asset `.zip` con la `.app` en la raíz (`ditto -c -k --keepParent App.app App-X.Y.Z.zip`);
/// - la misma versión en `CFBundleShortVersionString` y el mismo `CFBundleIdentifier` que el catálogo.
///
/// MacOSUtil descarga el .zip, comprueba su SHA-256 con el que da GitHub, que el bundle sea el esperado y su firma,
/// y la deja en /Applications. Al descargarse desde aquí no lleva la marca de cuarentena, así que una app firmada
/// ad hoc (sin notarizar) se abre sin el aviso de Gatekeeper.
public struct GitHubRelease: Sendable, Equatable {
    public let tag: String
    /// La etiqueta sin la «v» inicial.
    public let version: String
    public let assetName: String
    public let assetURL: URL
    /// SHA-256 del asset en hexadecimal, si GitHub lo da (campo `digest`).
    public let sha256: String?
    public let pageURL: URL?

    public typealias RunResult = Homebrew.RunResult

    /// «dueño/nombre» con los caracteres que admite GitHub.
    public static func isValidRepo(_ repo: String) -> Bool {
        repo.range(of: #"^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
    }

    // MARK: Consultar

    public enum CheckError: LocalizedError, Equatable {
        case noRelease
        case noZip
        case http(Int)
        case invalid

        public var errorDescription: String? {
            switch self {
            case .noRelease: L("El repositorio todavía no ha publicado ninguna versión.")
            case .noZip: L("La última versión no incluye un archivo .zip con la app.")
            case .http(let code): L("GitHub respondió con el error \(code).")
            case .invalid: L("La respuesta de GitHub no se pudo leer.")
            }
        }
    }

    /// Última release publicada del repositorio.
    public static func latest(repo: String) async throws -> GitHubRelease {
        guard isValidRepo(repo), let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")
        else { throw CheckError.invalid }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MacOSUtil", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 { throw CheckError.noRelease }
        guard code == 200 else { throw CheckError.http(code) }
        return try parse(data)
    }

    public static func parse(_ data: Data) throws -> GitHubRelease {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = root["tag_name"] as? String else { throw CheckError.invalid }
        let assets = root["assets"] as? [[String: Any]] ?? []
        guard let zip = assets.first(where: { ($0["name"] as? String)?.lowercased().hasSuffix(".zip") == true }),
              let name = zip["name"] as? String,
              let link = zip["browser_download_url"] as? String, let assetURL = URL(string: link),
              assetURL.scheme == "https", assetURL.host == "github.com"
        else { throw CheckError.noZip }
        let digest = (zip["digest"] as? String).flatMap { d -> String? in
            d.hasPrefix("sha256:") ? String(d.dropFirst(7)).lowercased() : nil
        }
        let version = tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag
        return GitHubRelease(tag: tag, version: version, assetName: name, assetURL: assetURL, sha256: digest,
                             pageURL: (root["html_url"] as? String).flatMap(URL.init(string:)))
    }

    // MARK: Instalar, actualizar y desinstalar

    /// Descarga la release, la comprueba y la deja en /Applications (sustituye la que haya). Sirve para instalar y actualizar.
    public func install(appName: String, bundleId: String, onLine: @escaping @Sendable (String) -> Void) async -> RunResult {
        func fail(_ text: String) -> RunResult {
            onLine("✗ " + text)
            return RunResult(status: 1, output: text)
        }
        guard appName.hasSuffix(".app"), !appName.contains("/") else { return fail(L("Nombre de app no válido")) }
        if isRunning(bundleId) { return fail(L("\(appName) está abierta: ciérrala y vuelve a intentarlo.")) }

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("MacOSUtil-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        do { try fm.createDirectory(at: work, withIntermediateDirectories: true) } catch { return fail(error.localizedDescription) }

        // 1. Descargar
        onLine(L("Descargando \(assetName)…"))
        let zip = work.appendingPathComponent("download.zip")
        do {
            var request = URLRequest(url: assetURL, timeoutInterval: 120)
            request.setValue("MacOSUtil", forHTTPHeaderField: "User-Agent")
            let (tmp, response) = try await URLSession(configuration: .ephemeral).download(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { return fail(L("La descarga falló (error \(code)).")) }
            try fm.moveItem(at: tmp, to: zip)
        } catch {
            return fail(L("La descarga falló: \(error.localizedDescription)"))
        }

        // 2. Comprobar que es el archivo que publicó GitHub
        if let expected = sha256 {
            guard let data = try? Data(contentsOf: zip) else { return fail(L("No se pudo leer la descarga.")) }
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { return fail(L("La descarga no coincide con la que publicó GitHub (SHA-256 distinto).")) }
            onLine(L("SHA-256 comprobado."))
        } else {
            onLine(L("GitHub no da el SHA-256 de este archivo: se omite esa comprobación."))
        }

        // 3. Descomprimir y comprobar la app
        let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
        let unzip = Self.tool("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        guard unzip.ok else { return fail(L("No se pudo descomprimir: \(unzip.output)")) }
        let app = unpacked.appendingPathComponent(appName)
        guard let info = Homebrew.infoPlist(at: app.path) else {
            return fail(L("El .zip no contiene \(appName) en la raíz."))
        }
        guard info["CFBundleIdentifier"] as? String == bundleId else {
            return fail(L("La app descargada no es la esperada (identificador \(info["CFBundleIdentifier"] as? String ?? "?")).") )
        }
        let sign = Self.tool("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        guard sign.ok else { return fail(L("La firma de la app no es válida: \(sign.output)")) }
        let got = info["CFBundleShortVersionString"] as? String ?? "?"
        if got != version { onLine(L("Aviso: la release es la \(version) pero la app dice ser la \(got).")) }
        // Por si el .zip se hubiera hecho desde una copia descargada con navegador.
        _ = Self.tool("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])

        // 4. Ponerla en /Applications (la anterior va a la Papelera)
        let dest = URL(fileURLWithPath: "/Applications").appendingPathComponent(appName)
        do {
            if fm.fileExists(atPath: dest.path) {
                try fm.trashItem(at: dest, resultingItemURL: nil)
                onLine(L("La versión anterior está en la Papelera."))
            }
            try fm.moveItem(at: app, to: dest)
        } catch {
            return fail(L("No se pudo copiar a /Applications: \(error.localizedDescription)"))
        }
        onLine(L("\(appName) \(got) instalada en /Applications."))
        return RunResult(status: 0, output: "")
    }

    /// Lleva la app a la Papelera (se puede recuperar). Sus preferencias y datos se conservan.
    public static func uninstall(appName: String, bundleId: String, onLine: @escaping @Sendable (String) -> Void) async -> RunResult {
        let dest = URL(fileURLWithPath: "/Applications").appendingPathComponent(appName)
        guard appName.hasSuffix(".app"), !appName.contains("/"), FileManager.default.fileExists(atPath: dest.path)
        else { return RunResult(status: 1, output: L("\(appName) no está en /Applications.")) }
        if isRunning(bundleId) {
            let text = L("\(appName) está abierta: ciérrala y vuelve a intentarlo.")
            onLine("✗ " + text)
            return RunResult(status: 1, output: text)
        }
        do {
            try FileManager.default.trashItem(at: dest, resultingItemURL: nil)
            onLine(L("\(appName) está en la Papelera."))
            return RunResult(status: 0, output: "")
        } catch {
            return RunResult(status: 1, output: error.localizedDescription)
        }
    }

    // MARK: Utilidades

    private static func isRunning(_ bundleId: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).isEmpty
    }

    private func isRunning(_ bundleId: String) -> Bool { Self.isRunning(bundleId) }

    /// Ejecuta una herramienta del sistema y espera a que termine.
    static func tool(_ path: String, _ args: [String]) -> RunResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return RunResult(status: -1, output: error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return RunResult(status: p.terminationStatus,
                         output: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
