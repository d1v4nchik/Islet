import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: IslandController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = CalendarModel()
        controller = IslandController(model: model)
        model.start()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let args = CommandLine.arguments
    if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
        // Renders design previews with sample events, no calendar access needed.
        Snapshot.run(into: args[i + 1])
        exit(0)
    }

    // Maintainer tools for signed updates (see release.sh).
    if let i = args.firstIndex(of: "--make-update-key"), i + 1 < args.count {
        do { print(try Updater.makeKey(in: args[i + 1])) } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
        exit(0)
    }
    if let i = args.firstIndex(of: "--sign-update"), i + 2 < args.count {
        do { print(try Updater.sign(args[i + 1], keyFile: args[i + 2])) } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
        exit(0)
    }
    if let i = args.firstIndex(of: "--update-dry-run"), i + 1 < args.count {
        let from = args[i + 1]
        Task {
            do { print(try await Updater.dryRun(from: from)) } catch { print("failed:", error.localizedDescription) }
            exit(0)
        }
        RunLoop.main.run()
    }
    // Tries an update without the internet: --apply-update Islet.zip Islet.zip.sig /path/to/Islet.app
    if let i = args.firstIndex(of: "--apply-update"), i + 3 < args.count {
        do {
            let zip = try Data(contentsOf: URL(fileURLWithPath: args[i + 1]))
            let sig = try String(contentsOfFile: args[i + 2], encoding: .utf8)
            let fresh = try Updater.prepare(zip: zip, signature: sig)
            print("installed:", try Updater.place(fresh, at: URL(fileURLWithPath: args[i + 3])).path)
        } catch {
            fputs("refused: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        exit(0)
    }

    if let i = args.firstIndex(of: "--icon"), i + 1 < args.count {
        Snapshot.icon(to: args[i + 1])
        exit(0)
    }

    if args.contains("--debug-colors") {
        Task { await DebugDump.colors(); exit(0) }
        RunLoop.main.run()
    }

    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
