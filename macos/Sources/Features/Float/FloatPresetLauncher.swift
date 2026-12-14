import AppKit

/// Opens terminals from presets. The command is sent as initial shell input
/// (not as the surface command) so the login shell stays alive after the
/// command exits and the pane never closes unexpectedly.
enum FloatPresetLauncher {
    enum Target {
        case tab
        case window
        case split(SplitTree<Ghostty.SurfaceView>.NewDirection)
    }

    static func surfaceConfiguration(for preset: FloatPreset,
                                     tokenStore: FloatClaudeTokenStore = .shared,
                                     profileStore: FloatProfileStore = .shared,
                                     autoMemoryOff: Bool = FloatAutoMemory.isOff(),
                                     hasLogin: @escaping (FloatProfile) -> Bool = { FloatClaudeLoginCache.shared.hasLogin($0) }) -> Ghostty.SurfaceConfiguration {
        configuration(for: preset, tokenStore: tokenStore, profileStore: profileStore,
                      autoMemoryOff: autoMemoryOff, hasLogin: hasLogin).config
    }

    /// The surface for a preset, and whether its claude line types the stored token (recorded on the launch).
    static func configuration(for preset: FloatPreset,
                              tokenStore: FloatClaudeTokenStore = .shared,
                              profileStore: FloatProfileStore = .shared,
                              autoMemoryOff: Bool = FloatAutoMemory.isOff(),
                              hasLogin: @escaping (FloatProfile) -> Bool = { FloatClaudeLoginCache.shared.hasLogin($0) },
                              trustFolder shouldTrustFolder: Bool = true)
        -> (config: Ghostty.SurfaceConfiguration, tokenInjected: Bool) {
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = preset.resolvedFolder
        guard let adapter = FloatClientAdapters.launch(for: preset.client) else { return (config, false) }
        if FloatClientAdapters.isNonClaude(preset.client) {
            config.client = preset.client
            config.clientCommand = preset.command
            config.initialInput = adapter.nonClaudeInput(command: preset.command, client: preset.client)
            return (config, false)
        }
        let profile = profileStore.profile(id: preset.profileID)
        let tokenFile = FloatClaudeLoginPolicy.launchTokenFile(for: profile, store: tokenStore, hasLogin: hasLogin)
        config.initialInput = adapter.initialInput(command: preset.command, profile: profile, designated: profileStore.designated,
                                           tokenFile: tokenFile, autoMemoryOff: autoMemoryOff)
        adapter.applyProfile(preset.profileID, store: profileStore, to: &config)
        if shouldTrustFolder {
            trustFolder(command: preset.command, folder: config.workingDirectory, profile: profile)
        }
        return (config, typesToken(command: preset.command, tokenFile: tokenFile))
    }

    /// Restore path: re-run a saved launch command in the restored surface.
    static func surfaceConfiguration(restoring launch: FloatLaunch, workingDirectory: String?,
                                     autoMemoryOff: Bool = FloatAutoMemory.isOff(),
                                     trustFolder: Bool = true) -> Ghostty.SurfaceConfiguration {
        restoration(of: launch, workingDirectory: workingDirectory, autoMemoryOff: autoMemoryOff,
                    trustFolder: trustFolder).config
    }

    /// Restore path: the saved launch is re-run with today's login decision, so its token flag is re-decided too.
    /// `trustFolder` false (a launch whose saved MAC did not verify, FloatLayoutIntegrity): the folder is not
    /// auto-trusted, so a forged folder's project settings still meet Claude's own trust question.
    static func restoration(of launch: FloatLaunch, workingDirectory: String?,
                            autoMemoryOff: Bool = FloatAutoMemory.isOff(), trustFolder: Bool = true)
        -> (config: Ghostty.SurfaceConfiguration, launch: FloatLaunch) {
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = workingDirectory
        guard let adapter = FloatClientAdapters.launch(for: launch.client) else { return (config, launch) }
        if FloatClientAdapters.isNonClaude(launch.client) {
            config.client = launch.client
            config.clientCommand = launch.command
            config.initialInput = adapter.nonClaudeInput(command: launch.command, client: launch.client)
            var restored = launch
            restored.tokenInjected = false
            restored.tokenCarried = false
            return (config, restored)
        }
        let store = FloatProfileStore.shared
        let profile = store.profile(id: launch.profileID)
        let tokenFile = FloatClaudeLoginPolicy.launchTokenFile(for: profile)
        config.initialInput = adapter.initialInput(command: launch.command, profile: profile, designated: store.designated,
                                           tokenFile: tokenFile, autoMemoryOff: autoMemoryOff)
        adapter.applyProfile(launch.profileID, store: store, to: &config)
        if trustFolder {
            Self.trustFolder(command: launch.command, folder: workingDirectory, profile: profile)
        }
        var restored = launch
        restored.tokenInjected = typesToken(command: launch.command, tokenFile: tokenFile)
        // A saved fallback flag says nothing about this launch: re-decided like the injected one.
        restored.tokenCarried = restored.tokenInjected
        return (config, restored)
    }

    /// A Claude launch in one of our work folders must not stop at the trust dialog (FloatTrustCarryOver.ensure).
    private static func trustFolder(command: String, folder: String?, profile: FloatProfile) {
        guard FloatClaudeCommand.isClaude(command.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        FloatTrustCarryOver.ensure(cwd: folder.map { ($0 as NSString).expandingTildeInPath }, accountFile: profile.accountFile)
    }

    /// The launch line types the stored token only into a claude command.
    static func typesToken(command: String, tokenFile: URL?) -> Bool {
        FloatClaudeCommand.isClaude(command.trimmingCharacters(in: .whitespacesAndNewlines)) && tokenFile != nil
    }

    /// Points Claude Code at the profile's own login via CLAUDE_CONFIG_DIR, and gives it that
    /// login's long-lived token (if any) through the environment.
    /// A nil profile ID resolves to the designated default at launch time.
    static func applyProfile(_ profileID: String?, store: FloatProfileStore = .shared, to config: inout Ghostty.SurfaceConfiguration) {
        let profile = store.profile(id: profileID)
        if let dir = profile.configDirectory {
            try? store.prepare(profile)
            config.environmentVariables["CLAUDE_CONFIG_DIR"] = dir.path
        }
        FloatClaudeToken.applyEnvironment(for: profile, to: &config.environmentVariables)
    }

    /// Plain panes (no preset, no explicit login) run on the designated login.
    /// Called for every new surface; an explicit CLAUDE_CONFIG_DIR is never overwritten.
    /// The token always follows the config dir that is actually used.
    static func addDesignatedLogin(to environment: inout [String: String]) {
        guard environment["CLAUDE_CONFIG_DIR"] == nil else { return }
        let store = FloatProfileStore.shared
        let designated = store.designated
        if let dir = designated.configDirectory {
            try? store.prepare(designated)
            environment["CLAUDE_CONFIG_DIR"] = dir.path
        }
        FloatClaudeToken.applyEnvironment(for: designated, to: &environment)
    }

    /// Typed before a command that must run on the built-in login while another login is designated
    /// (the surface inherits the designated CLAUDE_CONFIG_DIR and token otherwise).
    static func loginPrefix(profile: FloatProfile, designated: FloatProfile, store: FloatClaudeTokenStore = .shared) -> String {
        guard profile.isDefault && !designated.isDefault else { return "" }
        return "unset CLAUDE_CONFIG_DIR; "
    }

    static func initialInput(for command: String) -> String? {
        initialInput(for: command, profileID: FloatProfile.defaultID)
    }

    static func initialInput(for command: String, profileID: String?,
                             store: FloatProfileStore = .shared,
                             tokenStore: FloatClaudeTokenStore = .shared,
                             autoMemoryOff: Bool = FloatAutoMemory.isOff(),
                             hasLogin: @escaping (FloatProfile) -> Bool = { FloatClaudeLoginCache.shared.hasLogin($0) }) -> String? {
        let profile = store.profile(id: profileID)
        let tokenFile = FloatClaudeLoginPolicy.launchTokenFile(for: profile, store: tokenStore, hasLogin: hasLogin)
        return initialInput(for: command, profile: profile, designated: store.designated, tokenFile: tokenFile,
                            autoMemoryOff: autoMemoryOff)
    }

    /// The token goes only to the claude command itself (`VAR=… claude …`), never into the shell.
    static func initialInput(for command: String, profile: FloatProfile, designated: FloatProfile, tokenFile: URL?,
                             autoMemoryOff: Bool = FloatAutoMemory.isOff()) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let prefix = loginPrefix(profile: profile, designated: designated)
        let token = FloatClaudeCommand.isClaude(trimmed) && tokenFile != nil ? FloatClaudeToken.assignment(tokenFile: tokenFile) : ""
        let memory = FloatAutoMemory.prefix(for: trimmed, off: autoMemoryOff)
        return prefix + token + memory + trimmed + "\n"
    }

    /// Runs the transient command, then leaves the user in their login shell like a Claude pane does.
    /// `trap : INT` keeps the wrapper alive when Ctrl-C ends the engine; a handler (unlike an ignore)
    /// is reset to default in the engine, so the engine still receives Ctrl-C.
    static let transientCommand = #"/bin/sh -c 'line=$FLOATTERM_ALT_ENGINE_COMMAND; shell=${FLOATTERM_RETURN_SHELL:-/bin/zsh}; unset FLOATTERM_ALT_ENGINE_COMMAND FLOATTERM_RETURN_SHELL; trap : INT; /bin/sh -c "exec $line"; trap - INT; exec "$shell" -l'"#

    /// The account's login shell from the user database; GUI launches may lack $SHELL.
    static func userShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/zsh"
    }

    /// - Parameter pane: split next to this pane instead of the focused one.
    /// - Parameter transient: run the quoted command in the surface without recording it for restoration.
    /// - Returns: the surface the preset started in, or nil when none could be created.
    /// A preset from presets.json whose MAC did not verify runs only in the safe shape, without folder
    /// auto-trust (FloatPresetStore.launchable); `source` names the caller in its event.
    @discardableResult
    static func launch(_ requested: FloatPreset, target: Target, at pane: Ghostty.SurfaceView? = nil,
                       transient: Bool = false, source: String = "preset_launch") -> Ghostty.SurfaceView? {
        let checked = FloatPresetStore.shared.launchable(requested)
        let preset = checked.preset
        guard FloatClientAdapters.launch(for: preset.client) != nil else { return nil }
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return nil }
        if let reason = checked.reason { FloatPresetIntegrity.record(requested, reason: reason, source: source) }
        let ghostty = appDelegate.ghostty
        let config: Ghostty.SurfaceConfiguration
        let tokenInjected: Bool
        if transient {
            guard preset.client == .custom else { return nil }
            var surface = Ghostty.SurfaceConfiguration()
            surface.client = .custom
            surface.workingDirectory = preset.folder
            // Bypass shell line editing and keep argv out of Ghostty's subprocess command log.
            // The wrapper removes its transport variable before starting the engine.
            surface.environmentVariables["FLOATTERM_ALT_ENGINE_COMMAND"] = preset.command
            surface.environmentVariables["FLOATTERM_RETURN_SHELL"] = userShell()
            surface.command = transientCommand
            config = surface
            tokenInjected = false
        } else {
            (config, tokenInjected) = configuration(for: preset, trustFolder: checked.trustFolder)
        }
        let launch = FloatLaunch(
            presetName: preset.name,
            command: transient ? "" : preset.command,
            profileID: transient ? nil : preset.profileID,
            homeProfileID: FloatClientAdapters.isNonClaude(preset.client) ? nil : FloatProfileStore.shared.profile(id: preset.profileID).id,
            tokenInjected: tokenInjected,
            tokenCarried: tokenInjected,
            client: preset.client)
        let keyController = pane?.window?.windowController as? BaseTerminalController
            ?? NSApp.keyWindow?.windowController as? BaseTerminalController
            ?? NSApp.mainWindow?.windowController as? BaseTerminalController

        switch target {
        case .split(let direction):
            if let controller = keyController,
               let focused = pane ?? controller.focusedSurface ?? controller.surfaceTree.root?.leftmostLeaf(),
               let view = controller.newSplit(at: focused, direction: direction, baseConfig: config) {
                view.floatLaunch = launch
                return view
            }
            return openInNewWindow(config, launch, ghostty)

        case .window:
            return openInNewWindow(config, launch, ghostty)

        case .tab:
            let parent = keyController?.window
            guard let controller = TerminalController.newTab(ghostty, from: parent, withBaseConfig: config) else { return nil }
            let leaf = controller.surfaceTree.root?.leftmostLeaf()
            leaf?.floatLaunch = launch
            return leaf
        }
    }

    /// Fresh window for `.window`, and for a split with no terminal to split.
    private static func openInNewWindow(_ config: Ghostty.SurfaceConfiguration, _ launch: FloatLaunch, _ ghostty: Ghostty.App) -> Ghostty.SurfaceView? {
        let controller = TerminalController.newWindow(ghostty, withBaseConfig: config)
        let leaf = controller.surfaceTree.root?.leftmostLeaf()
        leaf?.floatLaunch = launch
        return leaf
    }
}
