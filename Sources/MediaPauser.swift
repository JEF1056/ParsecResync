import Foundation

// System-level media pause through the now-playing daemon (MediaRemote).
//
// macOS 15.4+ gates direct MRMediaRemote access to processes whose bundle id
// starts with com.apple. and carries the now-playing read entitlements, so an
// ordinary app's reads come back empty and its sends silently no-op. The fix
// (ungive/mediaremote-adapter, vendored) runs the MR call inside Apple's
// signed /usr/bin/perl, which macOS identifies as com.apple.perl and the
// daemon trusts. One "send 1" (kMRPause) pauses whatever owns now playing:
// Spotify, Apple Music, QuickTime, IINA, Safari — and Chrome/YouTube, which
// does register a media session (the old "Chrome never registers" note was
// wrong; verified live on macOS 27.3).
//
// No TCC prompts, no per-app AppleScript, no Chrome JS toggle.
enum MediaPauser {
    static let kMRPause: Int32 = 1

    // The /usr/bin/perl argv that pauses the now-playing app, or nil when the
    // bundled adapter is missing (then pausing is skipped, never guessed).
    static func pauseArguments() -> [String]? {
        let res = Bundle.main.resourcePath ?? ""
        let script = res + "/mediaremote-adapter.pl"
        let framework = res + "/MediaRemoteAdapter.framework"
        guard FileManager.default.fileExists(atPath: framework + "/MediaRemoteAdapter"),
              FileManager.default.isReadableFile(atPath: script) else { return nil }
        return [script, framework, "send", String(kMRPause)]
    }
}