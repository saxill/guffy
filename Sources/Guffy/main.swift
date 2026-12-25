import Foundation
import GuffyCore

// With a command it works in the terminal. Without one it is the Mac app.
let arguments = Array(CommandLine.arguments.dropFirst())
if let command = arguments.first, let run = Terminal.commands[command] {
    exit(run(Array(arguments.dropFirst())))
}
#if canImport(AppKit)
MainActor.assumeIsolated { runApp() }
#else
exit(Terminal.help([]))
#endif
