import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }
}

@main
enum YuTingServerEntry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.first == PDFBookReader.argument {
            exit(PDFBookReader.run(Array(arguments.dropFirst())))
        }
        if arguments.first == PDFBookReader.svgArgument {
            exit(PDFBookReader.rasterizeSVG(Array(arguments.dropFirst())))
        }
        YuTingServerApp.main()
    }
}

struct YuTingServerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store: AppStore

    init() {
        let sharedStore = AppStore()
        _store = StateObject(wrappedValue: sharedStore)
    }

    var body: some Scene {
        Window("鱼听服务", id: "main") {
            MainWindowView(store: store)
                .frame(minWidth: 860, minHeight: 580)
                .onAppear {
                    let s = store
                    appDelegate.onTerminate = {
                        MainActor.assumeIsolated {
                            s.shutdown()
                        }
                    }
                }
        }
        .defaultSize(width: 1020, height: 700)

        MenuBarExtra {
            MenuBarPopoverView(store: store)
                .onAppear {
                    if appDelegate.onTerminate == nil {
                        let s = store
                        appDelegate.onTerminate = {
                            MainActor.assumeIsolated {
                                s.shutdown()
                            }
                        }
                    }
                }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: store.isServerRunning ? "headphones.circle.fill" : "headphones.circle")
                if store.isRunningTask {
                    Image(systemName: "waveform")
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}
