import UIKit
import SwiftUI

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var host: IOSWebCloudHost?
    private var server: LocalControlServer?
    private var mainWindow: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        LaunchTrace.trace("scene willConnectTo begin")
        guard let windowScene = scene as? UIWindowScene else {
            LaunchTrace.trace("scene willConnectTo: not UIWindowScene")
            return
        }

        LaunchTrace.trace("HostConfig.load begin")
        let cfg = HostConfig.load()
        LaunchTrace.trace("HostConfig.load done mode=\(cfg.mode) debugView=\(cfg.debugView) port=\(cfg.port) ephemeral=\(cfg.ephemeral) storeUUID=\(cfg.storeUUID.prefix(8))")
        LaunchTrace.trace("IOSWebCloudHost.init begin")
        let host = IOSWebCloudHost(config: cfg, windowScene: windowScene)
        LaunchTrace.trace("IOSWebCloudHost.init done")
        self.host = host

        // 主界面窗口：位于宿主网页窗口（.normal）与隐身遮挡窗（.normal+1）之上（.normal+2），
        // 这样用户看到的是助手 UI，而云游戏 WebView 在底层继续渲染（有头但看不见）。
        LaunchTrace.trace("main UIWindow create begin")
        let main = UIWindow(windowScene: windowScene)
        main.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 2)
        main.backgroundColor = UIColor.systemGroupedBackground
        LaunchTrace.trace("AppEnvironment.shared + M7ARootView create begin")
        main.rootViewController = UIHostingController(
            rootView: M7ARootView().environmentObject(AppEnvironment.shared)
        )
        LaunchTrace.trace("M7ARootView create done; main.makeKeyAndVisible")
        main.makeKeyAndVisible()
        self.mainWindow = main
        self.window = main
        LaunchTrace.trace("main UIWindow visible")

        do {
            LaunchTrace.trace("LocalControlServer init begin port=\(cfg.port) bind=\(cfg.bindHost)")
            let server = try LocalControlServer(
                port: cfg.port,
                authToken: cfg.token,
                bindHost: cfg.bindHost,
                host: host
            )
            LaunchTrace.trace("LocalControlServer init done boundPort=\(server.port)")
            server.start()
            LaunchTrace.trace("LocalControlServer.start called")
            self.server = server
            host.setBoundPort(server.port)
            let boundPort = server.port

            LaunchTrace.trace("schedule AppEnvironment.attach")
            Task { @MainActor in
                LaunchTrace.trace("AppEnvironment.attach task start")
                AppEnvironment.shared.attach(host: host, port: boundPort, mainWindow: main)
                LaunchTrace.trace("AppEnvironment.attach task done")
            }

            let ready: [String: Any] = [
                "ready": true,
                "port": Int(server.port),
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
                "token": cfg.token,
                "windowMode": cfg.mode,
                "platform": "ios",
                "ui": "swiftui-full",
            ]
            if let data = try? JSONSerialization.data(withJSONObject: ready, options: [.sortedKeys]),
               let line = String(data: data, encoding: .utf8) {
                NSLog("[m7a-ios-host] READY %@", line)
                print(line)
            }
        } catch {
            LaunchTrace.trace("LocalControlServer ERROR: \(error)")
            NSLog("[m7a-ios-host] ERROR: failed to bind HTTP server: %@", String(describing: error))
        }

        LaunchTrace.trace("host.start begin")
        host.start()
        LaunchTrace.trace("host.start done")
        // host.start() 在 stealth 模式下会把遮挡窗设为 key；这里再把主界面窗口提到最前。
        main.makeKeyAndVisible()
        LaunchTrace.trace("scene willConnectTo done")
    }

    private func bringMainFrontIfNeeded() {
        // 调试视图开启时，宿主网页窗口在主线 UI 之上，不能把主界面窗口强行设成 key 而抢走焦点。
        if host?.debugViewEnabled != true {
            mainWindow?.makeKeyAndVisible()
        }
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        LaunchTrace.trace("sceneWillEnterForeground")
        host?.applicationDidBecomeActive()
        bringMainFrontIfNeeded()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        LaunchTrace.trace("sceneDidBecomeActive")
        bringMainFrontIfNeeded()
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        didUpdate previousCoordinateSpace: UICoordinateSpace,
        interfaceOrientation previousInterfaceOrientation: UIInterfaceOrientation,
        traitCollection previousTraitCollection: UITraitCollection
    ) {
        host?.handleSceneGeometryChange()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        LaunchTrace.trace("sceneWillResignActive")
        host?.applicationWillResignActive()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        LaunchTrace.trace("sceneDidEnterBackground")
        NSLog("[m7a-ios-host] WARNING: app entered background; iOS suspends the app and the cloud game will stall")
        host?.applicationDidEnterBackground()
    }
}
