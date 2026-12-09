import Foundation
import CoreLocation

/// iOS chỉ trả về SSID/BSSID khi app có quyền Vị trí (chính xác).
@MainActor
final class LocationPermission: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var status: CLAuthorizationStatus = .notDetermined
    @Published private(set) var isPrecise = false
    private let manager = CLLocationManager()
    var onChange: (() -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        refresh()
    }

    var isGranted: Bool {
        (status == .authorizedWhenInUse || status == .authorizedAlways) && isPrecise
    }

    func requestIfNeeded() {
        if status == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if status == .authorizedWhenInUse || status == .authorizedAlways, !isPrecise {
            manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "WiFiInfo")
        }
    }

    private func refresh() {
        status = manager.authorizationStatus
        isPrecise = manager.accuracyAuthorization == .fullAccuracy
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.refresh()
            self.onChange?()
        }
    }
}
