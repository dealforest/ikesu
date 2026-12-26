import Network
import IkesuFeatures

/// 回線の監視（設計 4章の表）。pathUpdateHandler のたびに、path.status == .satisfied を MainActor で渡す（同じ値が続いても渡す）
@MainActor final class NWPathMonitorAdapter: PathMonitoring {
    var onChange: ((Bool) -> Void)?
    private var monitor: NWPathMonitor?

    func start() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            Task { @MainActor in self?.onChange?(up) }
        }
        m.start(queue: DispatchQueue(label: "ikesu.path-monitor"))
        monitor = m
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }
}
