import SwiftUI
import AppKit

@main
struct MacOSUtilApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app: AppModel
    @State private var monitor = MonitorModel.shared
    /// Widget de la barra de menús (CPU, memoria y disco). Activado por defecto.
    @AppStorage(CloseAction.widgetKey) private var showWidget = true
    @AppStorage("menuBarLabel") private var labelMode: MenuBarLabelMode = .cpuAndMemory
    @Environment(\.openWindow) private var openWindow

    init() {
        // Modo diagnóstico sin interfaz: `MacOSUtil --selftest`
        if CommandLine.arguments.contains("--selftest") {
            exit(SelfTest.run() ? 0 : 1)
        }
        // Herramienta del catálogo: `MacOSUtil --catalog validate|keygen|bundle|verify`
        if let i = CommandLine.arguments.firstIndex(of: "--catalog") {
            exit(CatalogTool.run(Array(CommandLine.arguments[(i + 1)...])))
        }
        _app = State(initialValue: AppModel.shared)
    }

    var body: some Scene {
        Window("MacOSUtil", id: "main") {
            RootView()
                .environment(app)
                .frame(minWidth: 820, minHeight: 560)
        }
        .defaultSize(width: 1040, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Buscar actualizaciones de MacOSUtil…") { app.checkAppUpdate() }
            }
            CommandMenu("Configuración") {
                Button("Asistente de configuración…") { app.openWizard() }.keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("Exportar configuración…") { app.exportSetup() }.keyboardShortcut("e", modifiers: [.command, .shift])
                Button("Importar configuración…") { app.importSetup() }.keyboardShortcut("i", modifiers: [.command, .shift])
                Divider()
                Button("Reaplicar última configuración") { app.reapplyLast() }
            }
            CommandMenu("Ajustes") {
                Button("Volver a comprobar") { app.refreshAll() }.keyboardShortcut("r", modifiers: .command)
                Button("Recargar catálogo") { app.load(); app.apps.load(); app.apps.refresh() }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Buscar actualizaciones del catálogo…") { app.checkCatalogUpdate() }
                Divider()
                Button("Abrir DiskTree") { DiskTreeLink.open() }.disabled(DiskTreeLink.appURL == nil)
                Divider()
                Toggle("Mostrar el widget en la barra de menús", isOn: $showWidget)
            }
        }

        MenuBarExtra(isInserted: $showWidget) {
            MenuBarPanel(monitor: monitor, mode: $labelMode, isShown: $showWidget)
                .environment(app)
        } label: {
            MenuBarLabel(monitor: monitor, mode: labelMode)
        }
        .menuBarExtraStyle(.window)
        // Si se quita el widget con la ventana cerrada, la app quedaría abierta sin nada a la vista.
        .onChange(of: showWidget) { _, shown in
            guard !shown, !AppDelegate.hasOpenWindow else { return }
            openWindow(id: "main")
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }

        Settings { SettingsView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        Task { @MainActor in
            MonitorModel.shared.start()
            AppModel.shared.update.start()
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowsChanged), name: NSWindow.willCloseNotification, object: nil)
        center.addObserver(self, selector: #selector(windowsChanged), name: NSWindow.didBecomeMainNotification, object: nil)
        // F5 también vuelve a comprobar, como en Windows. Un menú solo admite un atajo (⌘R), así que se escucha aquí.
        // Sin Fn pulsado, F5 solo llega si en Ajustes de Teclado se usan F1, F2… como teclas de función estándar.
        f5Monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard event.keyCode == 96, mods.isEmpty
            else { return event }
            MainActor.assumeIsolated { AppModel.shared.refreshAll() }
            return nil
        }
    }

    private var f5Monitor: Any?

    /// ¿Hay alguna ventana normal abierta (también minimizada)? No cuenta el panel ni el icono de la barra de menús.
    static var hasOpenWindow: Bool {
        NSApp.windows.contains { ($0.isVisible || $0.isMiniaturized) && $0.styleMask.contains(.titled) && !($0 is NSPanel) }
    }

    /// Cuando solo queda el widget, la app deja el Dock; vuelve al abrir una ventana.
    @objc private func windowsChanged(_ notification: Notification) {
        // En `willClose` la ventana todavía figura como visible: se mira en la siguiente vuelta.
        DispatchQueue.main.async {
            let policy: NSApplication.ActivationPolicy = Self.hasOpenWindow || CloseAction.quitsNow ? .regular : .accessory
            guard NSApp.activationPolicy() != policy else { return }
            NSApp.setActivationPolicy(policy)
            if policy == .regular { NSApp.activate(ignoringOtherApps: true) }
        }
    }

    /// Con el widget en la barra de menús, cerrar la ventana no cierra la app, salvo que se elija en Ajustes (⌘,).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { CloseAction.quitsNow }
}
