import Foundation

/// File overview:
/// A searchable index of individual settings that powers Settings search (the sidebar field and
/// the Home hero search). Each item knows its display title, the pane (`SettingsCategory`) that
/// hosts it, an SF Symbol, a one-line summary, and extra keywords so a query like "dark", "tab",
/// or "startup" lands on the right row. Relevance ordering comes from the pure
/// `SettingsSearchRanker`; this file only declares the catalog.
///
/// This is a navigational map, not the rendering source: panes still own their own rows and labels.
/// Keeping the index here means search coverage is reviewed in one place and a new setting is one
/// case away from being findable. Panes mark the matching row with `.settingsItem(_:)` so search
/// can scroll to and highlight it on arrival.
enum SettingsItem: String, CaseIterable, Identifiable {
    // General
    case enableGlobally
    case useScreenContext
    case openAtLogin
    case includeAppContext
    case allowMultiLine
    case suggestWithinWords
    case hideSuggestionsOnTypo
    case onboarding
    case resetAllSettings
    #if DEBUG
    case developmentDebugOverlays
    #endif
    // Appearance
    case suggestionDisplay
    case nextWordOnlyWhileTyping
    case showFieldIndicator
    case showMenuBarIcon
    case showKeyHint
    case ghostTextColor
    case tabAcceptSparks
    case ghostTextOpacity
    // Writing
    case length
    case name
    case languages
    // Context
    case extendedContext
    case typingHistory
    case contextLivePreview
    // Engine & Model
    case engine
    case appleIntelligenceAvailability
    case appleLanguageFallback
    case keepFallbackModelLoaded
    case appleLanguageFallbackModel
    case modelStatus
    case selectedModel
    case lowPowerModeAutoDisable
    case downloadModels
    case huggingFaceBrowser
    case modelsFolder
    case lmStudio
    case endpointBaseURL
    case endpointAPIMode
    case endpointAPIKey
    case endpointStatus
    case endpointModel
    // Shortcuts
    case acceptWord
    case acceptEntireSuggestion
    case tabLeavesSingleLineFields
    case toggleTabby
    // Apps
    case disabledApps
    case suggestInIntegratedTerminals
    // Permissions
    case accessibility
    case screenRecording
    // Performance
    case debugRecording
    case suggestionQualityStats
    case resourceUsage
    case recentRequests
    // About
    case basedOnCotabby
    case githubRepository
    case wiki
    case acknowledgements
    case uninstall

    var id: String { rawValue }

    var title: String {
        switch self {
        case .enableGlobally: return "Enable Globally"
        case .useScreenContext: return "Use screen context"
        case .openAtLogin: return "Open at Login"
        case .includeAppContext: return "Include App Context"
        case .allowMultiLine: return "Allow Multi-line Suggestions"
        case .suggestWithinWords: return "Suggest while typing a word"
        case .hideSuggestionsOnTypo: return "Hide Suggestions on Typo"
        case .onboarding: return "Onboarding"
        case .resetAllSettings: return "Reset All Settings"
        #if DEBUG
        case .developmentDebugOverlays: return "Show Development Debug Overlays"
        #endif
        case .suggestionDisplay: return "Suggestion Display"
        case .nextWordOnlyWhileTyping: return "Only Show the Next Word While Typing Fast"
        case .showFieldIndicator: return "Show Model Status"
        case .showMenuBarIcon: return "Show Tako Tab in Menu Bar"
        case .showKeyHint: return "Show Accept-Key Hint"
        case .ghostTextColor: return "Ghost Text Color"
        case .tabAcceptSparks: return "Sparks on Tab"
        case .ghostTextOpacity: return "Ghost Text Opacity"
        case .length: return "Length"
        case .name: return "Name"
        case .languages: return "Languages"
        case .extendedContext: return "Words and Names to Know"
        case .typingHistory: return "Typing History"
        case .contextLivePreview: return "Live Preview"
        case .engine: return "Engine"
        case .appleIntelligenceAvailability: return "Apple Intelligence Availability"
        case .appleLanguageFallback: return "Fall Back to Open Source Model"
        case .keepFallbackModelLoaded: return "Keep Fallback Model Loaded"
        case .appleLanguageFallbackModel: return "Fallback Model"
        case .modelStatus: return "Model Status"
        case .selectedModel: return "Selected Model"
        case .lowPowerModeAutoDisable: return "Pause in Low Power Mode"
        case .downloadModels: return "Download Models"
        case .huggingFaceBrowser: return "Hugging Face Model Browser"
        case .modelsFolder: return "Models Folder"
        case .lmStudio: return "LM Studio Models"
        case .endpointBaseURL: return "Endpoint Server URL"
        case .endpointAPIMode: return "Endpoint API Format"
        case .endpointAPIKey: return "Endpoint API Key"
        case .endpointStatus: return "Endpoint Status"
        case .endpointModel: return "Endpoint Model"
        case .acceptWord: return "Accept Word"
        case .acceptEntireSuggestion: return "Accept Entire Suggestion"
        case .tabLeavesSingleLineFields: return "Tab Moves to Next Field"
        case .toggleTabby: return "Toggle Tako Tab"
        case .disabledApps: return "Disabled Apps"
        case .suggestInIntegratedTerminals: return "Suggest in Integrated Terminals"
        case .accessibility: return "Accessibility"
        case .screenRecording: return "Screen Recording"
        case .debugRecording: return "Debug Recording"
        case .suggestionQualityStats: return "Typing Saved"
        case .resourceUsage: return "Live Resource Usage"
        case .recentRequests: return "Recent Requests"
        case .basedOnCotabby: return "Based on Cotabby"
        case .githubRepository: return "GitHub Repository"
        case .wiki: return "Contributor Guide"
        case .acknowledgements: return "Acknowledgements"
        case .uninstall: return "Uninstall"
        }
    }

    var systemImage: String {
        switch self {
        case .enableGlobally: return "power"
        case .useScreenContext: return "text.viewfinder"
        case .openAtLogin: return "arrow.right.circle"
        case .includeAppContext: return "macwindow"
        case .allowMultiLine: return "text.alignleft"
        case .suggestWithinWords: return "text.cursor"
        case .hideSuggestionsOnTypo: return "eye.slash"
        case .onboarding: return "graduationcap"
        case .resetAllSettings: return "arrow.counterclockwise"
        #if DEBUG
        case .developmentDebugOverlays: return "ladybug"
        #endif
        case .suggestionDisplay: return "text.cursor"
        case .nextWordOnlyWhileTyping: return "hare"
        case .showFieldIndicator: return "dot.viewfinder"
        case .showMenuBarIcon: return "menubar.rectangle"
        case .showKeyHint: return "keyboard"
        case .ghostTextColor: return "paintpalette"
        case .tabAcceptSparks: return "flame"
        case .ghostTextOpacity: return "circle.lefthalf.filled"
        case .length: return "ruler"
        case .name: return "person"
        case .languages: return "globe"
        case .extendedContext: return "doc.text"
        case .typingHistory: return "clock.arrow.circlepath"
        case .contextLivePreview: return "text.cursor"
        case .engine: return "cpu"
        case .appleIntelligenceAvailability: return "apple.logo"
        case .appleLanguageFallback: return "arrow.triangle.branch"
        case .keepFallbackModelLoaded: return "memorychip"
        case .appleLanguageFallbackModel: return "shippingbox"
        case .modelStatus: return "info.circle"
        case .selectedModel: return "shippingbox"
        case .lowPowerModeAutoDisable: return "bolt.slash.circle"
        case .downloadModels: return "arrow.down.circle"
        case .huggingFaceBrowser: return "magnifyingglass"
        case .modelsFolder: return "folder"
        case .lmStudio: return "square.stack.3d.up"
        case .endpointBaseURL: return "network"
        case .endpointAPIMode: return "arrow.left.arrow.right"
        case .endpointAPIKey: return "key"
        case .endpointStatus: return "info.circle"
        case .endpointModel: return "shippingbox"
        case .acceptWord: return "arrow.right.to.line"
        case .acceptEntireSuggestion: return "text.insert"
        case .tabLeavesSingleLineFields: return "arrow.right.to.line.compact"
        case .toggleTabby: return "power.circle"
        case .disabledApps: return "nosign"
        case .suggestInIntegratedTerminals: return "terminal"
        case .accessibility: return "accessibility"
        case .screenRecording: return "camera.viewfinder"
        case .debugRecording: return "record.circle"
        case .suggestionQualityStats: return "checkmark.seal"
        case .resourceUsage: return "chart.line.uptrend.xyaxis"
        case .recentRequests: return "list.bullet.clipboard"
        case .basedOnCotabby: return "heart"
        case .githubRepository: return "chevron.left.forwardslash.chevron.right"
        case .wiki: return "book"
        case .acknowledgements: return "doc.text"
        case .uninstall: return "trash"
        }
    }

    var category: SettingsCategory {
        switch self {
        #if DEBUG
        case .developmentDebugOverlays: return .debug
        #endif
        case .enableGlobally, .openAtLogin, .showMenuBarIcon, .onboarding, .resetAllSettings:
            return .general
        case .length, .nextWordOnlyWhileTyping, .suggestWithinWords, .allowMultiLine, .hideSuggestionsOnTypo, .languages:
            return .suggestions
        case .suggestionDisplay, .showFieldIndicator, .showKeyHint, .ghostTextColor, .tabAcceptSparks,
             .ghostTextOpacity:
            return .appearance
        case .useScreenContext, .includeAppContext, .name, .extendedContext, .contextLivePreview, .typingHistory:
            return .context
        case .engine, .appleIntelligenceAvailability, .appleLanguageFallback, .keepFallbackModelLoaded,
             .appleLanguageFallbackModel, .modelStatus, .selectedModel, .lowPowerModeAutoDisable,
             .downloadModels, .huggingFaceBrowser, .modelsFolder, .lmStudio,
             .endpointBaseURL, .endpointAPIMode, .endpointAPIKey, .endpointStatus, .endpointModel:
            return .engineAndModel
        case .acceptWord, .acceptEntireSuggestion, .tabLeavesSingleLineFields, .toggleTabby:
            return .shortcuts
        case .disabledApps, .suggestInIntegratedTerminals:
            return .apps
        case .accessibility, .screenRecording:
            return .permissions
        case .suggestionQualityStats:
            return .statistics
        case .debugRecording, .resourceUsage, .recentRequests:
            return .debug
        case .basedOnCotabby, .githubRepository, .wiki,
             .acknowledgements, .uninstall:
            return .about
        }
    }

    /// One-line caption shown under the title in search results, and searched for descriptive
    /// phrasing the title doesn't carry ("looks too big", "on every keystroke").
    var summary: String {
        switch self {
        case .enableGlobally: return "Turn Tako Tab on or off everywhere without quitting."
        case .useScreenContext: return "Help suggestions understand surrounding text using screenshots of the focused window."
        case .openAtLogin: return "Start Tako Tab automatically when you log in."
        case .includeAppContext: return "Tell the model which app and window you are typing in."
        case .allowMultiLine: return "Allow continuations that span more than one line."
        case .suggestWithinWords: return "Show new suggestions inside a word, or wait for a space or punctuation."
        case .hideSuggestionsOnTypo: return "Pause completions while a word looks misspelled."
        case .onboarding: return "Replay the first-run setup walkthrough."
        case .resetAllSettings: return "Restore every Tako Tab setting to its original default."
        #if DEBUG
        case .developmentDebugOverlays: return "Show caret, field, focus polling, and screen-context debug panels."
        #endif
        case .suggestionDisplay: return "Inline ghost text, popup card, or automatic per app."
        case .nextWordOnlyWhileTyping: return "Show just the next word while you type quickly; the rest appears when you pause."
        case .showFieldIndicator: return "Show whether Tako Tab is thinking or has nothing to suggest."
        case .showMenuBarIcon: return "Hide menu bar clutter while Tako Tab keeps running."
        case .showKeyHint: return "Show the accept-key badge beside the ghost text."
        case .ghostTextColor: return "Pick the color of the inline suggestion."
        case .tabAcceptSparks: return "Throw a few sparks off each word Tab accepts."
        case .ghostTextOpacity: return "How faint the suggestion looks before you accept it."
        case .length: return "How many tokens of a suggestion to show, in whole words."
        case .name: return "What Tako Tab should call you."
        case .languages: return "Languages suggestions should be written in."
        case .extendedContext: return "Names, terms and spellings the model should know."
        case .typingHistory: return "Learn from what you type, and import Cotypist history."
        case .contextLivePreview: return "A real field that exercises the full pipeline."
        case .engine: return "Apple Intelligence, bundled Open Source, or a local endpoint."
        case .appleIntelligenceAvailability: return "Whether this Mac can run Apple Intelligence."
        case .appleLanguageFallback: return "Use the local model for languages Apple Intelligence doesn't support."
        case .keepFallbackModelLoaded: return "Preload the fallback model so its first suggestion is fast."
        case .appleLanguageFallbackModel: return "Which downloaded model the language fallback uses."
        case .modelStatus: return "Whether the local model is loaded and ready."
        case .selectedModel: return "Which downloaded model generates suggestions."
        case .lowPowerModeAutoDisable: return "Pause suggestions while Low Power Mode is active."
        case .downloadModels: return "Curated models you can download and run."
        case .huggingFaceBrowser: return "Search Hugging Face for GGUF models."
        case .modelsFolder: return "Where downloaded model files live on this Mac."
        case .lmStudio: return "Also load models from your LM Studio library."
        case .endpointBaseURL: return "The OpenAI-compatible server address; /v1 is added when omitted."
        case .endpointAPIMode: return "Choose Chat Completions or Text Completions for this model."
        case .endpointAPIKey: return "Optional bearer token stored securely in Keychain."
        case .endpointStatus: return "Whether Tako Tab can reach the server and list its models."
        case .endpointModel: return "The model identifier sent to the configured endpoint."
        case .acceptWord: return "The key that inserts the next word."
        case .acceptEntireSuggestion: return "The key, or the Accept Word key pressed twice, that inserts the whole suggestion."
        case .tabLeavesSingleLineFields: return "Let Tab move between form fields instead of accepting in one-line fields."
        case .toggleTabby: return "A global hotkey that turns Tako Tab on or off."
        case .disabledApps: return "Apps where Tako Tab never autocompletes."
        case .suggestInIntegratedTerminals: return "Ghost text in VS Code and Cursor terminals."
        case .accessibility: return "Required to read the focused field, typing, and the accept key."
        case .screenRecording: return "Optional visual context from the focused window."
        case .debugRecording: return "Keep request timings and recent completions for debugging."
        case .suggestionQualityStats: return "Keystrokes Tab saved and Tab presses kept, by day and app, with insights."
        case .resourceUsage: return "Live CPU, memory, and GPU graphs for the app."
        case .recentRequests: return "Latency log of the most recent generations."
        case .basedOnCotabby: return "Tako Tab is a fork of Cotabby by Jacob Fu."
        case .githubRepository: return "Browse the source code and issues."
        case .wiki: return "Documentation and the contributor guide."
        case .acknowledgements: return "Third-party packages Tako Tab ships with."
        case .uninstall: return "Remove Tako Tab and its data from this Mac."
        }
    }

    /// Extra terms a user might type that are not in the title, so search still finds the row.
    /// Lean toward generous synonyms (UI vocab, common typos, prior names, related features) so
    /// search behaves more like "find anything that mentions this" than strict label matching.
    var keywords: [String] {
        switch self {
        #if DEBUG
        case .developmentDebugOverlays:
            return ["development", "developer", "debug", "overlays", "caret", "outline", "focus", "ocr", "diagnostics"]
        #endif
        case .enableGlobally:
            return ["on", "off", "disable", "toggle", "global", "pause", "resume",
                    "active", "status", "stop", "start", "turn off", "turn on"]
        case .useScreenContext:
            return ["speed", "fast", "screenshot", "ocr", "context", "vision",
                    "quick", "performance", "screen", "image"]
        case .openAtLogin:
            return ["startup", "launch", "boot", "login", "start", "autostart",
                    "auto-start", "launch at login", "login items", "open at startup"]
        case .includeAppContext:
            return ["app", "window", "title", "surface", "domain", "site", "context",
                    "privacy", "metadata", "application"]
        case .hideSuggestionsOnTypo:
            return ["typo", "misspell", "spelling", "hide", "suppress", "error", "mistake"]
        case .allowMultiLine:
            return ["multiline", "multi-line", "line", "newline", "wrap", "paragraph",
                    "long", "multiple lines", "line break"]
        case .suggestWithinWords:
            return ["typing", "mid word", "midword", "unfinished", "word boundary", "space", "pause",
                    "wait", "complete word", "word ending", "autocomplete"]
        case .onboarding:
            return ["welcome", "guide", "tutorial", "intro", "help", "getting started",
                    "first run", "walkthrough"]
        case .resetAllSettings:
            return ["reset", "defaults", "default", "restore", "factory reset", "factory settings",
                    "clear settings", "start over", "revert", "wipe", "erase", "restore defaults",
                    "reset everything"]
        case .suggestionDisplay:
            return ["inline", "popup", "ghost", "card", "display", "mirror", "auto",
                    "appearance", "style", "show suggestion", "rendering", "ui"]
        case .nextWordOnlyWhileTyping:
            return ["next word", "one word", "typing fast", "fast", "pause", "debounce", "distracting",
                    "flicker", "calm", "while typing", "reveal", "rest of the suggestion"]
        case .showFieldIndicator:
            return ["indicator", "icon", "field", "ready", "dot", "marker", "badge",
                    "show", "hide", "status", "thinking", "working", "busy", "no suggestion"]
        case .showMenuBarIcon:
            return ["menu bar", "menubar", "status item", "icon", "hide", "hidden",
                    "clutter", "launch", "reopen", "settings"]
        case .showKeyHint:
            return ["hint", "badge", "keycap", "accept key", "tip", "label", "key hint",
                    "show key"]
        case .ghostTextColor:
            return ["color", "ghost", "theme", "dark", "light", "tint", "appearance",
                    "highlight", "shade", "white"]
        case .tabAcceptSparks:
            return ["sparks", "effect", "animation", "celebration", "accept", "tab", "fun",
                    "particles", "typing effect"]
        case .ghostTextOpacity:
            return ["opacity", "transparency", "fade", "alpha", "translucent", "dim",
                    "brightness", "visibility"]
        case .length:
            return ["length", "words", "short", "long", "count", "verbose", "brief",
                    "tokens", "size", "concise", "min", "max", "range", "custom"]
        case .name:
            return ["name", "persona", "profile", "you", "user", "first name",
                    "what to call", "identity"]
        case .languages:
            return ["language", "locale", "translate", "multilingual", "english", "spanish",
                    "french", "german", "japanese", "chinese", "lang", "bilingual"]
        case .extendedContext:
            return ["extended context", "context", "glossary", "reference", "notes", "jargon", "names",
                    "spelling", "acronym", "terms", "memory", "background", "vocabulary"]
        case .typingHistory:
            return ["history", "typing history", "personalize", "personalization", "learn", "record",
                    "cotypist", "import", "phrases", "my writing", "privacy", "delete"]
        case .contextLivePreview:
            return ["live", "preview", "test", "ghost", "try", "playground", "sandbox",
                    "demo", "try it", "test field"]
        case .engine:
            return ["engine", "apple intelligence", "open source", "llama", "backend",
                    "provider", "runtime", "foundation models", "oss", "local", "endpoint",
                    "ollama", "openai compatible", "lm studio", "vllm",
                    "on-device", "model engine"]
        case .appleLanguageFallbackModel:
            return ["fallback model", "fallback", "model", "gemma", "gguf", "local model", "choose model"]
        case .appleLanguageFallback:
            return ["fallback", "fall back", "unsupported language", "language", "macedonian",
                    "open source", "local model", "gemma", "llama"]
        case .keepFallbackModelLoaded:
            return ["keep loaded", "preload", "warm", "memory", "ram", "resident", "fallback",
                    "first suggestion", "load time"]
        case .appleIntelligenceAvailability:
            return ["apple intelligence", "availability", "available", "supported",
                    "compatibility", "status", "macos", "device support"]
        case .modelStatus:
            return ["status", "loaded", "ready", "runtime", "running", "health",
                    "model loaded", "loading"]
        case .selectedModel:
            return ["model", "gguf", "pick", "selected", "active model", "choose model",
                    "current model", "default model"]
        case .lowPowerModeAutoDisable:
            return ["low power mode", "battery saver", "pause", "power", "automatic", "auto disable"]
        case .downloadModels:
            return ["download", "models", "catalog", "fetch", "install model",
                    "get model", "downloadable", "library"]
        case .huggingFaceBrowser:
            return ["hugging face", "huggingface", "hf", "browse", "search models",
                    "discover", "find model", "model hub"]
        case .modelsFolder:
            return ["folder", "path", "directory", "models", "open folder", "reveal",
                    "finder", "location", "storage", "refresh"]
        case .lmStudio:
            return ["lm studio", "lmstudio", "import", "library", "external", "source",
                    "third party"]
        case .endpointBaseURL:
            return ["endpoint", "url", "server", "host", "ollama", "localhost", "openai", "v1"]
        case .endpointAPIMode:
            return ["completion", "chat completion", "text completion", "api", "format",
                    "mode", "request", "openai"]
        case .endpointAPIKey:
            return ["api key", "token", "bearer", "credential", "keychain", "authentication"]
        case .endpointStatus:
            return ["connect", "connection", "server", "status", "refresh", "health", "models"]
        case .endpointModel:
            return ["model", "identifier", "ollama", "lm studio", "vllm", "endpoint"]
        case .acceptWord:
            return ["accept", "word", "tab", "key", "shortcut", "keybind", "binding",
                    "hotkey", "accept word", "next word"]
        case .acceptEntireSuggestion:
            return ["accept all", "entire", "full", "shortcut", "complete", "all",
                    "whole", "everything", "keybind", "binding", "double tap", "double-tap",
                    "twice", "tab tab", "press twice"]
        case .tabLeavesSingleLineFields:
            return ["tab", "form", "forms", "next field", "field navigation", "single line",
                    "one line", "input", "move focus", "tab order"]
        case .toggleTabby:
            return ["toggle", "global", "on off", "shortcut", "hotkey", "pause",
                    "enable", "disable", "keybind", "binding", "tabby"]
        case .disabledApps:
            return ["apps", "disable", "exclude", "block", "ignore", "blacklist",
                    "deny list", "exception", "app exclusion", "skip", "off in"]
        case .suggestInIntegratedTerminals:
            return ["terminal", "terminals", "integrated terminal", "vscode", "vs code",
                    "cursor", "shell", "xterm", "command line", "cli", "console",
                    "ghost text in terminal"]
        case .accessibility:
            return ["accessibility", "ax", "permission", "access", "system settings",
                    "privacy", "grant", "allow", "input", "monitoring", "keystrokes", "keyboard"]
        case .screenRecording:
            return ["screen", "recording", "screenshot", "permission", "ocr", "vision",
                    "privacy", "system settings", "grant", "allow"]
        case .debugRecording:
            return ["performance", "tracking", "latency", "metrics", "timing", "debug", "record",
                    "completions", "telemetry", "analytics", "diagnostics", "measure"]
        case .suggestionQualityStats:
            return ["quality", "acceptance", "accepted", "shown", "suppressed", "withheld", "keystrokes",
                    "saved", "kept", "rate", "stats", "counters", "suggestions", "statistics"]
        case .resourceUsage:
            return ["cpu", "memory", "ram", "gpu", "graphics", "metal", "usage", "resource", "graph",
                    "chart", "live", "load", "monitor"]
        case .recentRequests:
            return ["recent", "requests", "history", "log", "completions", "latency",
                    "clear", "list", "past"]
        case .basedOnCotabby:
            return ["cotabby", "credit", "upstream", "fork", "original", "jacob fu", "support"]
        case .githubRepository:
            return ["github", "repo", "repository", "source code", "code", "git",
                    "contribute", "issues", "open source"]
        case .wiki:
            return ["wiki", "docs", "documentation", "contributor", "guide", "help",
                    "manual", "readme"]
        case .acknowledgements:
            return ["licenses", "credits", "open source", "acknowledgements", "thanks",
                    "attribution", "third party", "notices"]
        case .uninstall:
            return ["uninstall", "remove", "delete", "wipe", "reset", "clean up",
                    "application support", "remove app"]
        }
    }

    /// Items matching the query, most relevant first. Empty for a blank query. Relevance and
    /// typo tolerance come from `SettingsSearchRanker`, so this stays a thin catalog accessor.
    static func results(for query: String) -> [SettingsItem] {
        SettingsSearchRanker.rank(query, in: allCases)
    }
}

/// The text typed into a settings search field. Both search surfaces (the sidebar and Home) hold
/// one, so "is there a query" and "what does it match" are answered by the same rule and the two
/// cannot disagree about whitespace-only input.
struct SettingsSearchQuery: Equatable {
    var text = ""

    var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whitespace alone is not a query: the surface keeps showing its idle content.
    var isBlank: Bool {
        trimmed.isEmpty
    }

    /// Matches most relevant first, optionally capped. The list a surface renders and the item its
    /// Return key opens must both come from here so the key always opens what the list shows.
    func results(limit: Int? = nil) -> [SettingsItem] {
        let ranked = SettingsItem.results(for: trimmed)
        guard let limit else { return ranked }
        return Array(ranked.prefix(limit))
    }
}

/// Feeds the catalog's fields to the pure ranker without the ranker importing this UI type.
extension SettingsItem: SettingsSearchable {
    var searchTitle: String { title }
    var searchKeywords: [String] { keywords }
    var searchGroupLabel: String { category.label }
    var searchSummary: String { summary }
}
