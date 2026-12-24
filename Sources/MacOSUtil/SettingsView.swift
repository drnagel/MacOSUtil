import SwiftUI
import AppKit

/// Qué hace el botón rojo cuando el widget está en la barra de menús. Sin widget, cerrar la ventana siempre sale.
enum CloseAction: String, CaseIterable, Identifiable {
    case keepInMenuBar, quit
    var id: String { rawValue }

    static let key = "closeAction"
    static let widgetKey = "showMenuBarWidget"

    var title: String {
        switch self {
        case .keepInMenuBar: L("Seguir en la barra de menús")
        case .quit: L("Salir de MacOSUtil")
        }
    }

    static func quits(widgetShown: Bool, action: CloseAction) -> Bool { !widgetShown || action == .quit }

    static var quitsNow: Bool {
        let d = UserDefaults.standard
        return quits(widgetShown: d.object(forKey: widgetKey) as? Bool ?? true,
                     action: d.string(forKey: key).flatMap(CloseAction.init) ?? .keepInMenuBar)
    }
}

/// Ajustes de la propia app (⌘,).
struct SettingsView: View {
    @AppStorage(CloseAction.widgetKey) private var showWidget = true
    @AppStorage(CloseAction.key) private var closeAction: CloseAction = .keepInMenuBar
    @AppStorage(AppUpdateModel.autoCheckKey) private var autoCheck = true
    @AppStorage(AppModel.autoCatalogKey) private var autoCatalog = true

    var body: some View {
        Form {
            Section {
                Toggle("Mostrar el widget en la barra de menús", isOn: $showWidget)
                Picker("Al cerrar la ventana:", selection: $closeAction) {
                    ForEach(CloseAction.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!showWidget)
            } footer: {
                Text(showWidget
                     ? L("Si sigue en la barra de menús, el icono desaparece del Dock hasta que vuelvas a abrir la ventana.")
                     : L("Sin el widget, cerrar la ventana sale de MacOSUtil."))
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Toggle("Actualizar el catálogo automáticamente", isOn: $autoCatalog)
            } footer: {
                Text("Busca apps y ajustes nuevos en la lista una vez al día y al volver a comprobar (⌘R). No instala apps ni cambia ajustes.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Toggle("Avisar cuando haya una versión nueva de MacOSUtil", isOn: $autoCheck)
            } footer: {
                Text("Una vez al día consulta en GitHub cuál es la última versión. No descarga ni instala nada.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
