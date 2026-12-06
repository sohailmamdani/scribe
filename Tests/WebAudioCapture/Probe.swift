import UIKit

@main
final class Probe: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    let capture = WebAudioCapture()
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        self.window = window
        capture.onReady = { self.write("PASS: WebKit loaded the embedded capture page; no microphone was opened.") }
        capture.attach(to: window.rootViewController!.view)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            if !self.capture.isReady { self.write("FAIL: Embedded capture page never became ready.") }
        }
        return true
    }
    func write(_ result: String) {
        try! result.write(to: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("result.txt"), atomically: true, encoding: .utf8)
    }
}
