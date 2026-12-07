import ArgumentParser
import Foundation

let soflVersion = "1.7.10"

// launchd points stdout at a file, which is block-buffered: log lines showed up minutes late.
setvbuf(stdout, nil, _IOLBF, 0)

// Use ParsableCommand (not Async) so `service start` executes on main thread
struct Sofl: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sofl",
        abstract: "Local speech-to-text daemon powered by parakeet CoreML",
        version: soflVersion,
        subcommands: [Service.self, Test.self, Devices.self, ShowConfig.self],
        defaultSubcommand: Service.self
    )
}

Sofl.main()
