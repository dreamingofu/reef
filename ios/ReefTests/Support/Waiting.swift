/// Lets main-actor tasks (the controller's retry task, the sleeper's cancel hop) run until `condition` holds.
@MainActor
func waitUntil(_ condition: () -> Bool, turns: Int = 200) async -> Bool {
    for _ in 0..<turns {
        if condition() {
            return true
        }
        await Task.yield()
    }
    return condition()
}
