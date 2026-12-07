import ExplorerSystem
import Foundation

/// Whether Semantic Search transcribes sound files (songs, recordings) by itself, as it was chosen in Settings:
/// yes until it is switched off. Off, they are found by their names, and one is transcribed when it is asked
/// for (the context menu's Transcribe for Semantic Search). Films are transcribed either way.
public enum SemanticSearchSound {
    /// Where the choice is kept (yes or no), in the app's store; nothing there while nothing was chosen.
    public static let key = "SemanticSearchTranscribesSound"

    /// What was chosen; yes while nothing was.
    public static func chosen(in store: any KeyValueStoring) -> Bool {
        store.object(forKey: key) as? Bool ?? true
    }

    /// Keeps the choice and has the search follow it from now on.
    public static func choose(_ wanted: Bool, services: AppServices) {
        services.store.set(wanted, forKey: key)
        services.semanticSearch?.setTranscribesSound(wanted)
    }
}
