import UIKit

/// A "MOCK n" label over the app while any mock rule is active, so nobody
/// mistakes fixture data on a screen or in a screenshot for the backend's.
final class XPMockBadge {
    static let shared = XPMockBadge()

    private static let height: CGFloat = 20

    private var window: UIWindow?
    private weak var label: UILabel?
    private var geometryObservation: NSKeyValueObservation?
    private var orientationObserver: NSObjectProtocol?

    private init() {}

    static func install() {
        XPMockStore.shared.onChange = {
            DispatchQueue.main.async { XPMockBadge.shared.refresh() }
        }
    }

    /// Reads the count here, on the main thread, rather than taking it from the
    /// change: two changes on two threads can arrive in either order.
    private func refresh() {
        let count = XPMockStore.shared.all().count
        guard count > 0 else {
            window?.isHidden = true
            window = nil
            geometryObservation = nil
            orientationObserver.map(NotificationCenter.default.removeObserver)
            orientationObserver = nil
            return
        }
        if window == nil { makeWindow() }
        label?.text = " MOCK \(count) "
    }

    /// UIKit resizes full-screen windows on rotation, not this strip, so it
    /// follows the scene itself.
    private func layout() {
        guard let window, let scene = window.windowScene else { return }
        let top = scene.statusBarManager?.statusBarFrame.maxY ?? 0
        window.frame = CGRect(x: 0, y: top, width: scene.coordinateSpace.bounds.width, height: Self.height)
    }

    private func followGeometry(of scene: UIWindowScene) {
        if #available(iOS 16.0, *) {
            geometryObservation = scene.observe(\.effectiveGeometry) { _, _ in
                DispatchQueue.main.async { XPMockBadge.shared.layout() }
            }
        } else {
            orientationObserver = NotificationCenter.default.addObserver(
                forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
            ) { _ in XPMockBadge.shared.layout() }
        }
    }

    private func makeWindow() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }

        let label = UILabel()
        label.font = .monospacedSystemFont(ofSize: 11, weight: .bold)
        label.textColor = .white
        label.backgroundColor = .systemRed
        label.layer.cornerRadius = 4
        label.layer.masksToBounds = true
        label.translatesAutoresizingMaskIntoConstraints = false

        let root = UIViewController()
        root.view.backgroundColor = .clear
        root.view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: root.view.centerYAnchor),
            label.centerXAnchor.constraint(equalTo: root.view.centerXAnchor),
        ])

        // A strip just below the status bar, not a full-screen window: a window
        // over the status bar can take over its style. Above alerts, and deaf to
        // touches, so the app underneath works as usual.
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.isUserInteractionEnabled = false
        window.backgroundColor = .clear
        window.rootViewController = root
        window.isHidden = false

        self.window = window
        self.label = label
        layout()
        followGeometry(of: scene)
    }
}
