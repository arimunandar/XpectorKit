import UIKit

/// A "MOCK n" label over the app while any mock rule is active, so nobody
/// mistakes fixture data on a screen or in a screenshot for the backend's.
final class XPMockBadge {
    static let shared = XPMockBadge()

    private var window: UIWindow?
    private weak var label: UILabel?

    private init() {}

    static func install() {
        XPMockStore.shared.onCountChange = { count in
            DispatchQueue.main.async { XPMockBadge.shared.show(count: count) }
        }
    }

    private func show(count: Int) {
        guard count > 0 else {
            window?.isHidden = true
            window = nil
            return
        }
        if window == nil { makeWindow() }
        label?.text = " MOCK \(count) "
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
            label.topAnchor.constraint(equalTo: root.view.safeAreaLayoutGuide.topAnchor, constant: 2),
            label.centerXAnchor.constraint(equalTo: root.view.centerXAnchor),
        ])

        // Above alerts, and deaf to touches, so the app underneath works as usual.
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.isUserInteractionEnabled = false
        window.backgroundColor = .clear
        window.rootViewController = root
        window.isHidden = false

        self.window = window
        self.label = label
    }
}
