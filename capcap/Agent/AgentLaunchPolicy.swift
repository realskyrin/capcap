import Darwin

enum AgentLaunchPolicy: Equatable {
    case callerAttributed
    case selfAttributed
    case unavailable

    static func evaluate(currentPID: pid_t, responsiblePID: pid_t?) -> Self {
        guard let responsiblePID, responsiblePID > 1 else { return .unavailable }
        return responsiblePID == currentPID ? .selfAttributed : .callerAttributed
    }

    static func responsiblePID() -> pid_t? {
        // macOS does not expose a public query for process responsibility.
        // Resolve the private symbol at runtime, not as a hard link dependency.
        // A missing/invalid result must not authorize a launch.
        guard let system = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        defer { dlclose(system) }
        guard let symbol = dlsym(system, "responsibility_get_pid_responsible_for_pid") else { return nil }
        typealias Lookup = @convention(c) (pid_t) -> pid_t
        return unsafeBitCast(symbol, to: Lookup.self)(getpid())
    }
}
