import Foundation

/// Another app (a tab mover, say) can ask Window Shepherd to hold still while it moves
/// windows for a few seconds, through the distributed notification
/// `com.windowshepherd.WindowShepherd.hold` ("1" starts or renews, "0" ends). While held:
/// no restores, no new windows placed, no app spots learned. Your own hotkey and menu
/// moves still work. A hold is not a pause: it never touches `paused`, the hotkeys, or
/// the "active" notice, so your own Pause survives it either way.
extension Shepherd {
    /// The longest a hold lasts without a fresh "1", so an app that stops mid-move
    /// can't leave Window Shepherd held.
    public static let holdLimit: Double = 60
    /// Seconds after a hold ends in which a move that shows up is the other app's
    /// (two sightings take ~4 s), never learned as an app spot unless you drag it.
    static let afterHold: Double = 10

    /// Held for another app's move (and nothing automatic happens).
    public var held: Bool { holdUntil != nil }

    /// "1" (true) starts a hold or restarts its 60 s; "0" (false) ends it.
    public func hold(_ on: Bool) {
        guard on else { endHold(byLimit: false); return }
        let starting = holdUntil == nil
        holdUntil = nowSeconds + Self.holdLimit
        guard starting else { return }
        Log.info("hold started: another app is moving windows (ends in 60 s at most)")
        standStill()
    }

    /// Each tick (paused or not): a hold past its limit ends.
    func expireHold() {
        guard let until = holdUntil, nowSeconds >= until else { return }
        endHold(byLimit: true)
    }

    /// Nothing automatic may move a window from here: scheduled restore passes and a
    /// running restore or placement stop (a restore picks up after the hold). Your own
    /// move, if one is running, finishes.
    private func standStill() {
        if pendingPasses > 0 { resumeRestore = true }
        cancelRestores()
        if let job = runner.current, job.kind != .move {
            if job.kind == .restore { resumeRestore = true }
            Log.info("stopped a \(job.kind.rawValue) for a hold")
            runner.stopCurrent(reportAs: nil)
            releasePlacing()
        }
        updateBusy()
    }

    private func endHold(byLimit: Bool) {
        guard holdUntil != nil else { return }
        holdUntil = nil
        heldEndedAt = nowSeconds
        Log.info(byLimit ? "hold ended (60-second limit)" : "hold ended (asked)")
        guard !paused else { return }   // your Pause stays; Resume does what follows itself
        leaveOpenWindowsWhereTheyAre()  // opened during the hold: the other app's, not new
        if resumeRestore {
            resumeRestore = false
            schedulePass(after: 0.1)
            updateBusy()
        }
    }
}
