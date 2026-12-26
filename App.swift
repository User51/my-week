import UIKit
import WebKit
import UserNotifications

@main
class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.overrideUserInterfaceStyle = .dark
        w.rootViewController = PlannerController()
        w.makeKeyAndVisible()
        window = w
        return true
    }

    // Show reminders even while the app is open.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}

/// Saves each part of the planner as its own JSON file on the phone.
enum Store {
    static let keys = ["schedule", "todos", "plan", "prefs", "chat"]

    static func url(_ key: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(key + ".json")
    }

    static func save(_ key: String, _ json: String) {
        guard keys.contains(key) else { return }
        try? Data(json.utf8).write(to: url(key), options: .atomic)
    }

    /// Everything saved so far, as one JavaScript object. Damaged files are skipped.
    static func script() -> String {
        var parts: [String] = []
        for key in keys {
            guard let data = try? Data(contentsOf: url(key)),
                  (try? JSONSerialization.jsonObject(with: data)) != nil,
                  let text = String(data: data, encoding: .utf8) else { continue }
            parts.append("\"\(key)\":\(text)")
        }
        return "window.__saved={" + parts.joined(separator: ",") + "};"
    }
}

/// Serves the planner's files from inside the app, so it works with no internet.
class LocalFiles: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let root = Bundle.main.resourceURL else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let name = url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? "index.html" : url.lastPathComponent
        let file = root.appendingPathComponent("web").appendingPathComponent(name)
        guard let data = try? Data(contentsOf: file) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let types = ["html": "text/html; charset=utf-8", "png": "image/png"]
        let type = types[file.pathExtension] ?? "application/octet-stream"
        let head = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": type, "Content-Length": String(data.count)])!
        task.didReceive(head)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

class PlannerController: UIViewController, WKNavigationDelegate, WKScriptMessageHandler {
    private var web: WKWebView!
    private let ground = UIColor(red: 5 / 255, green: 6 / 255, blue: 15 / 255, alpha: 1)

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = ground
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(LocalFiles(), forURLScheme: "planner")
        config.userContentController.add(self, name: "app")
        web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.isOpaque = false
        web.backgroundColor = ground
        web.scrollView.backgroundColor = ground
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.bounces = false
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        loadPlanner()
    }

    /// Always hands the page the newest saved data, including after iOS restarts the web process.
    private func loadPlanner() {
        let content = web.configuration.userContentController
        content.removeAllUserScripts()
        content.addUserScript(WKUserScript(source: Store.script(), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web.load(URLRequest(url: URL(string: "planner://app/index.html")!))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loadPlanner()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url?.scheme == "planner" ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
              let kind = body["t"] as? String else { return }
        switch kind {
        case "save":
            if let key = body["k"] as? String, let value = body["v"] as? String { Store.save(key, value) }
        case "remind":
            if let items = body["items"] as? [[String: Any]] { schedule(items) }
        case "share":
            if let text = body["v"] as? String { share(text) }
        default:
            break
        }
    }

    /// Replaces every waiting reminder with the current list.
    private func schedule(_ items: [[String: Any]]) {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        guard !items.isEmpty else { return }
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async {
                self.web.evaluateJavaScript("window.onNotify&&window.onNotify(\(granted))", completionHandler: nil)
            }
            guard granted else { return }
            for item in items {
                guard let id = item["id"] as? String, let title = item["title"] as? String,
                      let when = (item["at"] as? NSNumber)?.doubleValue else { continue }
                let date = Date(timeIntervalSince1970: when)
                guard date > Date() else { continue }
                let note = UNMutableNotificationContent()
                note.title = title
                note.body = item["body"] as? String ?? ""
                note.sound = .default
                let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
                let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
                center.add(UNNotificationRequest(identifier: id, content: note, trigger: trigger), withCompletionHandler: nil)
            }
        }
    }

    private func share(_ text: String) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("my-plan.ics")
        guard (try? Data(text.utf8).write(to: file, options: .atomic)) != nil else { return }
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        present(sheet, animated: true)
    }
}
