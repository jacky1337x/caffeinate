import Foundation

// Use a fresh child and only the temporary directory supplied by check-release.
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
if CommandLine.arguments.last == "--hold" {
    let lease = try SessionLease(directory: root)
    precondition(!lease.interrupted)
    withExtendedLifetime(lease) {
        FileHandle.standardOutput.write(Data([1]))
        _ = FileHandle.standardInput.readDataToEndOfFile()
    }
} else {
    let owner = Process()
    let ready = Pipe()
    let gate = Pipe()
    owner.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    owner.arguments = [root.path, "--hold"]
    owner.standardOutput = ready
    owner.standardInput = gate
    try owner.run()
    defer {
        try? gate.fileHandleForWriting.close()
        if owner.isRunning { owner.terminate() }
        owner.waitUntilExit()
    }
    precondition(ready.fileHandleForReading.readData(ofLength: 1) == Data([1]))
    do {
        _ = try SessionLease(directory: root)
        fatalError("A second copy acquired an active session")
    } catch SessionLease.Failure.inUse {}
    owner.terminate()
    owner.waitUntilExit()
    do {
        let replacement = try SessionLease(directory: root)
        precondition(replacement.interrupted)
        replacement.markCleanExit()
    }
    let clean = try SessionLease(directory: root)
    precondition(!clean.interrupted)
    clean.markCleanExit()
    print("Session ownership, interrupted exit and clean restart passed.")
}
