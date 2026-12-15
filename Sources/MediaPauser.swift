import Foundation

// Pauses whatever app currently owns the system media session — Spotify, IINA,
// browser video, QuickTime, anything that registers now-playing info. MediaRemote
// is a private framework, so reach it through dlopen/dlsym instead of linking.
//
// The pause is query-then-command, never a blind toggle: an already-paused or
// stopped session is left alone and nothing is ever started by accident.
enum MediaPauser {
    static let pauseCommand: Int32 = 1     // kMRPauseCommand; verified live (0=play, 2=toggle)

    // Chrome videos never register a system media session here, so MediaRemote
    // cannot see them. Pause every tab's media elements directly instead.
    // Needs Chrome > View > Developer > "Allow JavaScript from Apple Events"
    // (one-time). The `is running` guard keeps connect from launching Chrome.
    static let chromePauseScript = """
    if application "Google Chrome" is running then
      tell application "Google Chrome"
        repeat with w in windows
          repeat with t in tabs of w
            try
              execute t javascript "document.querySelectorAll('video,audio').forEach(e=>{if(!e.paused)e.pause()})"
            end try
          end repeat
        end repeat
      end tell
    end if
    """

    // Spotify's AppleScript bridge is slow but `pause` is idempotent: it never
    // resumes an already-paused player. Bounded by the caller's timeout.
    static let spotifyPauseScript = """
    if application "Spotify" is running then
      tell application "Spotify" to pause
    end if
    """

    // Pause the session MediaRemote targets, unconditionally. The query that
    // used to gate this lied whenever several apps held sessions at once
    // (Chrome playing, other players idle -> reported not playing). A bare
    // pause command can never start playback, so dropping the gate is safe.
    static func pauseSystemSession() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY),
              let sendSym = dlsym(h, "MRMediaRemoteSendCommand") else { return }
        defer { dlclose(h) }
        let sendFn = unsafeBitCast(sendSym, to: (@convention(c) (Int32, UnsafeRawPointer?) -> Int32).self)
        _ = sendFn(pauseCommand, nil)
    }
}