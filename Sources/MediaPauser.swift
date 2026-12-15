import Foundation

// Pauses whatever app currently owns the system media session — Spotify, IINA,
// browser video, QuickTime, anything that registers now-playing info. MediaRemote
// is a private framework, so reach it through dlopen/dlsym instead of linking.
//
// The pause is query-then-command, never a blind toggle: an already-paused or
// stopped session is left alone and nothing is ever started by accident.
enum MediaPauser {
    static let pauseCommand: Int32 = 1     // kMRPauseCommand; verified live (0=play, 2=toggle)

    static func pauseIfPlaying() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY),
              let getSym = dlsym(h, "MRMediaRemoteGetNowPlayingApplicationIsPlaying"),
              let sendSym = dlsym(h, "MRMediaRemoteSendCommand") else { return }
        defer { dlclose(h) }

        let getFn = unsafeBitCast(getSym, to: (@convention(c) (DispatchQueue?, AnyObject) -> Void).self)
        let sendFn = unsafeBitCast(sendSym, to: (@convention(c) (Int32, UnsafeRawPointer?) -> Int32).self)

        // The callback runs on the main queue; SessionMachine is main-thread only.
        var playing = false
        let cb: @convention(block) (Bool) -> Void = { v in playing = v }
        getFn(DispatchQueue.main, unsafeBitCast(cb, to: AnyObject.self))
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        guard playing else { return }
        _ = sendFn(pauseCommand, nil)
    }
}