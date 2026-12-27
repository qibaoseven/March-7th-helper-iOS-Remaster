import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    override init() {
        super.init()
        LaunchTrace.install()
        LaunchTrace.trace("AppDelegate.init")
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        LaunchTrace.trace("AppDelegate.didFinishLaunching begin")
        LaunchTrace.trace("AppDelegate.didFinishLaunching end")
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        LaunchTrace.trace("AppDelegate.configurationForConnecting")
        let config = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}
