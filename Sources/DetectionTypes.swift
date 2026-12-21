import Foundation

/// How the current track's preset was resolved — carried structurally so the view can
/// render the source label instead of sniffing substrings out of a rendered line.
enum DetectionSourceKind {
    case resolving     // the track is known; the catalog lookup is still running
    case pinned        // the user pinned this exact track ("★")
    case musicBrainz   // MusicBrainz artist genres ("♪")
    case workTitle     // the title itself named a classical work ("♯")
    case catalog       // iTunes / Music.app genre
    case analyzing     // audio-content classifier pending
    case analyzed      // audio-content classifier done
    case prefetch      // came from the Spotify/YT queue pre-fetch cache

    /// Derives the source from the marker the resolver put in its detection tag, so the
    /// call sites don't each re-sniff the string.
    static func forTag(_ tag: String) -> DetectionSourceKind {
        if tag.contains("★") { return .pinned }
        if tag.contains("♪") { return .musicBrainz }
        if tag.contains("♯") { return .workTitle }
        return .catalog
    }

    /// Label shown as the small "· <source>" suffix on the genre line.
    var label: String {
        switch self {
        case .resolving:   return "looking up…"
        case .pinned:      return "pinned"
        case .musicBrainz: return "MusicBrainz"
        case .workTitle:   return "work title"
        case .catalog:     return "catalog"
        case .analyzing:   return "analyzing…"
        case .analyzed:    return "analysis"
        case .prefetch:    return "pre-fetch"
        }
    }
}

/// High-level state of auto-detection, so consumers never parse the display line.
enum DetectionStatus {
    case idle          // auto off / nothing resolved yet
    case playing       // a source + track resolved
    case noSource      // auto on but nothing is playing
    case unreadable    // a source app is active but its track couldn't be read
}
