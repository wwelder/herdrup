import HerdrKit
import SwiftUI
#if targetEnvironment(macCatalyst)
import WebKit
#else
import SafariServices
#endif

/// Opens a tapped web link over the app instead of leaving it. Any other URL (mail, a deep
/// link, the system's Settings) stays the system's to open.
@MainActor
enum InAppBrowser {
    /// The `openURL` of the whole app (`RootView`); sheets inherit it.
    static let action = OpenURLAction { open($0) ? .handled : .systemAction }

    /// Presented by UIKit on whatever is on top, so a link in a sheet opens over that sheet.
    static func open(_ url: URL) -> Bool {
        guard WebLink.isWebPage(url), let top else { return false }
        #if targetEnvironment(macCatalyst)
        // On a Mac, SFSafariViewController hands the page to the default browser.
        let browser = UINavigationController(rootViewController: WebPageController(url: url))
        browser.modalPresentationStyle = .pageSheet
        browser.preferredContentSize = CGSize(width: 1100, height: 900)
        #else
        let browser = SFSafariViewController(url: url)
        #endif
        top.present(browser, animated: true)
        return true
    }

    private static var top: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = (scene?.keyWindow ?? scene?.windows.first)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

#if targetEnvironment(macCatalyst)
/// The Mac's in-app page: back, forward, reload, share, the default browser, and Done.
private final class WebPageController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private let url: URL
    private let web = WKWebView()
    private var observations: [NSKeyValueObservation] = []
    private lazy var back = item("chevron.backward", "Back") { $0.web.goBack() }
    private lazy var forward = item("chevron.forward", "Forward") { $0.web.goForward() }

    init(url: URL) {
        self.url = url
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func loadView() { view = web }

    override func viewDidLoad() {
        super.viewDidLoad()
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.accessibilityIdentifier = "in-app-browser"
        title = url.host
        navigationItem.leftBarButtonItems = [
            UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) }),
            back, forward,
        ]
        let share = item("square.and.arrow.up", "Share") { $0.share() }
        navigationItem.rightBarButtonItems = [
            item("safari", "Open in Browser") { UIApplication.shared.open($0.current) },
            share,
            // A page that failed to load has no address of its own to reload.
            item("arrow.clockwise", "Reload") { $0.web.load(URLRequest(url: $0.current)) },
        ]
        observations = [
            web.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            web.observe(\.canGoBack, options: .initial) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            web.observe(\.canGoForward) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
        ]
        web.load(URLRequest(url: url))
    }

    private var current: URL { web.url ?? url }

    private func refresh() {
        back.isEnabled = web.canGoBack
        forward.isEnabled = web.canGoForward
        title = web.title.flatMap { $0.isEmpty ? nil : $0 } ?? current.host
    }

    private func item(_ symbol: String, _ label: String, _ run: @escaping (WebPageController) -> Void) -> UIBarButtonItem {
        let item = UIBarButtonItem(primaryAction: UIAction(image: UIImage(systemName: symbol)) { [weak self] _ in
            if let self { run(self) }
        })
        item.accessibilityLabel = label
        return item
    }

    private func share() {
        let sheet = UIActivityViewController(activityItems: [current], applicationActivities: nil)
        sheet.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItems?[1]
        present(sheet, animated: true)
    }

    /// A page's own mail, phone or app link is the system's, as it is in the app.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .linkActivated, let url = action.request.url,
           let scheme = url.scheme?.lowercased(), !["http", "https", "about", "blob", "data", "file", "javascript"].contains(scheme) {
            UIApplication.shared.open(url)
            return decisionHandler(.cancel)
        }
        decisionHandler(.allow)
    }

    /// A link to a new window opens in this one: there is no other.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        webView.load(action.request)
        return nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // Replaced by another load, or turned into a download: not a failure to show.
        let code = (error as NSError).code
        guard code != NSURLErrorCancelled, code != 102 else { return }
        let alert = UIAlertController(title: "Can't open the page", message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        present(alert, animated: true)
    }
}
#endif
