import AppKit
import Foundation
import Testing
@testable import Ghostty

/// First-launch welcome window: when it shows, what it copies, and its menu item.
struct FloatWelcomeTests {
    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "floatterm-welcome-\(UUID().uuidString)"))
    }

    @Test func showsOnTheVeryFirstLaunch() throws {
        let state = FloatWelcomeState(defaults: try defaults())
        #expect(state.shouldShowOnLaunch)
    }

    @Test func showsOnlyOnceAfterItWasShown() throws {
        let state = FloatWelcomeState(defaults: try defaults())
        state.markShown()
        #expect(!state.shouldShowOnLaunch)
    }

    @Test func plainCloseAlsoKeepsItFromNagging() throws {
        let store = try defaults()
        let state = FloatWelcomeState(defaults: store)
        state.close(dontShowAgain: false)
        #expect(!state.shouldShowOnLaunch)
        #expect(!store.bool(forKey: FloatWelcomeState.dontShowAgainKey))
    }

    @Test func dontShowAgainIsAPersistentOptOut() throws {
        let store = try defaults()
        let state = FloatWelcomeState(defaults: store)
        state.close(dontShowAgain: true)
        #expect(store.bool(forKey: FloatWelcomeState.dontShowAgainKey))
        // Even if the "seen" mark is lost, the explicit opt-out still wins.
        store.removeObject(forKey: FloatWelcomeState.seenKey)
        #expect(!state.shouldShowOnLaunch)
    }

    @Test func stateIsReadBackFromTheSameSuite() throws {
        let store = try defaults()
        FloatWelcomeState(defaults: store).markShown()
        #expect(!FloatWelcomeState(defaults: store).shouldShowOnLaunch)
    }

    @Test func keysAreFloatPrefixed() {
        #expect(FloatWelcomeState.seenKey.hasPrefix("Float"))
        #expect(FloatWelcomeState.dontShowAgainKey.hasPrefix("Float"))
        #expect(FloatWelcomeState.seenKey != FloatWelcomeState.dontShowAgainKey)
    }

    @Test func promptPointsTheAIAtTheSetupGuide() {
        #expect(FloatWelcome.guideURL.absoluteString
            == "https://raw.githubusercontent.com/float1122/floaterm/main/docs/floaterm/SETUP-FOR-AI.md")
        #expect(FloatWelcome.prompt.contains(FloatWelcome.guideURL.absoluteString))
        #expect(!FloatWelcome.prompt.contains("\n"))
        #expect(FloatWelcome.messengerURL.host == "github.com")
        #expect(FloatWelcomeWindowController.title.hasPrefix("Floaterm: Float AGI Project"))
    }

    @Test func menuItemIsAddedOnceAndOpensTheWindow() {
        let menu = NSMenu(title: "Help")
        menu.addItem(NSMenuItem(title: "Ghostty Help", action: nil, keyEquivalent: ""))
        let target = NSObject()
        FloatWelcome.installMenuItem(in: menu, target: target, action: #selector(NSObject.description))
        FloatWelcome.installMenuItem(in: menu, target: target, action: #selector(NSObject.description))
        let items = menu.items.filter { $0.title == FloatWelcome.menuTitle }
        #expect(items.count == 1)
        #expect(FloatWelcome.menuTitle == "Floaterm 시작 안내…")
        #expect(items.first?.target === target)
    }
}
