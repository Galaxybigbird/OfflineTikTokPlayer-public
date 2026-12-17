import Network
import Observation

@MainActor @Observable
final class NetworkStatus {
    private(set) var isConnected = false
    private(set) var isWiFi = false
    @ObservationIgnored private let monitor = NWPathMonitor()
    var didChange: (() -> Void)?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor in
                guard let self, self.isConnected != connected || self.isWiFi != wifi else { return }
                self.isConnected = connected
                self.isWiFi = wifi
                self.didChange?()
            }
        }
        monitor.start(queue: DispatchQueue(label: "player.network"))
    }
    deinit { monitor.cancel() }
}
