import Foundation
import Observation

@MainActor
@Observable
final class ConnectionModel {
    var draft = ""
    private(set) var health: LoadState<ServerHealth> = .idle
    private(set) var validationMessage: String?

    @ObservationIgnored private let policy: TransportSecurityPolicy
    @ObservationIgnored private var checkGeneration = 0
    @ObservationIgnored private var checkTask: Task<Void, Never>?

    init(policy: TransportSecurityPolicy = .main) {
        self.policy = policy
    }

    func start(with settings: ServerSettings) async {
        if draft.isEmpty {
            draft = settings.address.text
        }
        if health == .idle {
            await check(settings)
        }
    }

    /// Saves the typed address (stopping playback and dropping the old server's state when it changes) and
    /// checks it.
    func apply(settings: ServerSettings, onServerChange: () -> Void) async {
        guard let address = ServerAddress(draft) else {
            validationMessage = "Enter an http:// or https:// address with a host, and no password in it."
            return
        }
        guard policy.allows(address) else {
            validationMessage = policy.refusalMessage
            return
        }
        validationMessage = nil
        draft = address.text
        if settings.update(to: address) {
            onServerChange()
        }
        await check(settings)
    }

    /// Only the latest check publishes, and only while the settings still point at the server it asked.
    private func check(_ settings: ServerSettings) async {
        checkGeneration += 1
        let generation = checkGeneration
        let api = settings.api
        checkTask?.cancel()
        health = .loading
        let task = Task {
            let result: LoadState<ServerHealth>
            do {
                result = .loaded(try await api.health())
            } catch {
                result = .failed(error.localizedDescription)
            }
            guard generation == self.checkGeneration, settings.address == api.server else { return }
            self.health = result
        }
        checkTask = task
        await task.value
    }
}
