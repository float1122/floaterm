import Foundation
import UIKit
import UserNotifications

extension AppModel {
    func loadTodos() async {
        #if DEBUG
        if fakeData {
            todos = [["id": "example-todo", "title": "폰에서 할 일 확인", "holder": "controller", "owner": "controller",
                      "status": "open", "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z",
                      "note": NSNull(), "source": "app"]].compactMap(RemoteTodo.init)
            return
        }
        #endif
        guard let client, !locked else { return }
        guard !todosLoading else { todosRefreshAgain = true; return }
        todosLoading = true
        defer {
            todosLoading = false
            if todosRefreshAgain { todosRefreshAgain = false; Task { await self.loadTodos() } }
        }
        do {
            let latest = try await client.todos()
            guard self.client === client, !locked else { return }
            todos = latest
            todosProblem = nil
        } catch {
            guard self.client === client else { return }
            todosProblem = Self.describe(error)
        }
    }

    func addTodo(_ draft: RemoteTodoAdd, target: PairedMac?) async -> String? {
        #if DEBUG
        if fakeData {
            guard let todo = RemoteTodo(["id": draft.clientID, "title": draft.title, "holder": draft.holder, "owner": "controller",
                                         "status": "open", "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z",
                                         "note": draft.note, "source": "app"]) else { return "할 일을 확인해 줘" }
            todos.append(todo)
            return nil
        }
        #endif
        guard target == mac, !locked, let client, link == .connected else { return "맥 연결을 다시 확인해 줘" }
        do {
            _ = try await client.addTodo(draft)
            guard self.client === client, !locked else { return "연결이 바뀌었어, 다시 확인해 줘" }
            await loadTodos()
            return nil
        } catch { return Self.describeCommand(error) }
    }

    func unpairMac() async {
        guard let client, let mac, !locked else { return }
        do {
            _ = try await client.request("DELETE", "/v1/devices/" + mac.device, write: true)
            guard self.client === client, self.mac == mac else { return }
            forgetMac()
        } catch { settingsProblem = Self.describeCommand(error) }
    }

    func enableNotifications() async {
        guard mac != nil, !fakeData else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        do {
            if settings.authorizationStatus == .notDetermined {
                guard try await center.requestAuthorization(options: [.alert, .sound, .badge]) else { return }
            } else if settings.authorizationStatus == .denied {
                pushProblem = "폰 설정에서 알림을 허용해 줘"
                return
            }
            UIApplication.shared.registerForRemoteNotifications()
            await registerPushIfNeeded()
        } catch { pushProblem = "알림 권한을 요청하지 못했어" }
    }

    /// Check existing permission on connection without showing a permission prompt.
    func restoreNotifications() async {
        guard mac != nil, !fakeData else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func registerPushIfNeeded() async {
        guard !fakeData, !locked, !pushRegistering, link == .connected, let client, let mac,
              let token = MobileNotifications.shared.token else { return }
        let registration = RemotePushRegistration(token: RemotePushRegistration.hex(token), environment: Self.pushEnvironment, preview: pushPreview)
        guard pushBook.needsRegistration(registration, mac: mac) else { return }
        pushRegistering = true
        defer { pushRegistering = false }
        do {
            try await client.registerPush(registration)
            guard self.client === client, self.mac == mac, !locked else { return }
            pushBook.accepted(registration, mac: mac)
            UserDefaults.standard.set(pushBook.registered, forKey: "PushRegistrationDigest")
            pushProblem = nil
            // A token or toggle may have changed while Face ID was on screen.
            Task { await self.registerPushIfNeeded() }
        } catch { pushProblem = Self.describeCommand(error) }
    }

    static var pushEnvironment: String {
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }

    func routeNotification(_ route: RemoteNotificationRoute) {
        guard mac != nil else { return }
        // An alert push opens the 알림 tab; the chat's scroll-to-card route is not used for it.
        if route.destination == .alerts {
            selectedTab = AppTab.alerts.rawValue
            return
        }
        // 「대화하기」 and the cards open the 컨트롤러 room directly, past the room list.
        // The route itself is set below: a host route only once the host is checked against the hosts list.
        openControllerRoom()
        chatMode = route.destination == .screens ? .screens : .talk
        if let host = route.host {
            showHostNotification(route, host: host)
            // A host not in the hosts list opens only the 컨트롤러 room, even over another host's open chat.
            if hosts != nil, selectedChatHost != host {
                selectedChatHost = nil
                notificationRoute = nil
                pendingHostNotification = nil
            }
        } else {
            pendingHostNotification = nil
            selectedChatHost = nil
            notificationRoute = route
            if route.destination == .screens { open(pane: route.id) }
        }
    }
}
