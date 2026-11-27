//
//  ReaderGamepad.swift
//  Comic Reader
//
//  Game controller input for the reader (Xbox, PlayStation, MFi and the like, through the
//  GameController framework). It only turns presses into reader commands; what a command does
//  is the reader's business: a zoom is exactly a pinch, a step is a page change.
//
//  Everything is discrete on purpose. The sticks act like the D-pad, one step per push, rather
//  than scrolling freely: a free scroll would need a per-frame loop on the main thread, and the
//  reader's movement stays on the render server (UIView.animate) like every gesture's does.
//

import GameController
import UIKit

/// What a controller asks of the reader, in the reader's own terms.
enum ReaderGamepadCommand: Equatable {
    /// The next or previous page: the facing half of a zoomed spread, else a turn. Never a
    /// scroll within the page, even where an edge tap would scroll first.
    case step(forward: Bool)
    /// A whole page (or spread) on or back, whatever the zoom.
    case turn(forward: Bool)
    /// Up or down within a page taller than the screen; nothing when it fits.
    case scroll(down: Bool)
    /// One rung of the fit ladder, as a pinch: `closer` = more page, less of it on screen.
    case zoom(closer: Bool)
    case toggleChrome
    case toggleBookmark
    case toggleLandscape
    case close
}

@MainActor
final class ReaderGamepad {

    /// Gets every command, on the main thread. Set by the owner before `start()`.
    var onCommand: ((ReaderGamepadCommand) -> Void)?

    private var observers: [NSObjectProtocol] = []
    /// Which way each stick is currently pushed, so a held push counts once.
    private var stickState: [ObjectIdentifier: (x: Int, y: Int)] = [:]

    /// How far a stick has to go to count as a push, and how far back to count as released.
    /// The gap keeps a stick resting near the threshold from firing over and over.
    private static let pushThreshold: Float = 0.6
    private static let releaseThreshold: Float = 0.3

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            MainActor.assumeIsolated { self?.attach(controller) }
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            MainActor.assumeIsolated { self?.detach(controller) }
        })
        GCController.controllers().forEach(attach)
    }

    /// Lets go of every controller, so a closed reader leaves nothing wired to the buttons.
    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        GCController.controllers().forEach(detach)
        stickState.removeAll()
    }

    // MARK: Wiring

    private func attach(_ controller: GCController) {
        controller.handlerQueue = .main
        guard let pad = controller.extendedGamepad else {
            if let micro = controller.microGamepad { attach(micro) }
            return
        }
        on(pad.dpad.left) { .step(forward: false) }
        on(pad.dpad.right) { .step(forward: true) }
        on(pad.dpad.up) { .scroll(down: false) }
        on(pad.dpad.down) { .scroll(down: true) }
        on(pad.leftShoulder) { .turn(forward: false) }
        on(pad.rightShoulder) { .turn(forward: true) }
        on(pad.leftTrigger) { .zoom(closer: false) }
        on(pad.rightTrigger) { .zoom(closer: true) }
        on(pad.buttonA) { .toggleChrome }
        on(pad.buttonB) { .close }
        on(pad.buttonX) { .toggleLandscape }
        on(pad.buttonY) { .toggleBookmark }
        // The sticks: sideways steps like the D-pad, up and down scrolls. Either stick works,
        // so the reader can hold the controller however is comfortable.
        onStick(pad.leftThumbstick)
        onStick(pad.rightThumbstick)
    }

    /// A Siri Remote style pad (no shoulders, no triggers): just the steps and the chrome.
    private func attach(_ micro: GCMicroGamepad) {
        micro.reportsAbsoluteDpadValues = false
        on(micro.dpad.left) { .step(forward: false) }
        on(micro.dpad.right) { .step(forward: true) }
        on(micro.dpad.up) { .scroll(down: false) }
        on(micro.dpad.down) { .scroll(down: true) }
        on(micro.buttonA) { .toggleChrome }
        on(micro.buttonX) { .close }
    }

    private func detach(_ controller: GCController) {
        if let pad = controller.extendedGamepad {
            for button in [pad.dpad.left, pad.dpad.right, pad.dpad.up, pad.dpad.down,
                           pad.leftShoulder, pad.rightShoulder, pad.leftTrigger, pad.rightTrigger,
                           pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY] {
                button.pressedChangedHandler = nil
            }
            for stick in [pad.leftThumbstick, pad.rightThumbstick] {
                stick.valueChangedHandler = nil
                stickState[ObjectIdentifier(stick)] = nil
            }
        }
        if let micro = controller.microGamepad {
            for button in [micro.dpad.left, micro.dpad.right, micro.dpad.up, micro.dpad.down,
                           micro.buttonA, micro.buttonX] {
                button.pressedChangedHandler = nil
            }
        }
    }

    /// Fires on the press, not the release, so a held button counts once.
    private func on(_ button: GCControllerButtonInput, _ command: @escaping () -> ReaderGamepadCommand) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            MainActor.assumeIsolated { self?.onCommand?(command()) }
        }
    }

    private func onStick(_ stick: GCControllerDirectionPad) {
        let key = ObjectIdentifier(stick)
        stick.valueChangedHandler = { [weak self] _, x, y in
            MainActor.assumeIsolated { self?.stickMoved(key, x: x, y: y) }
        }
    }

    /// A push is one step. It only counts once the stick has come back near the middle, and only
    /// along its main axis, so a slightly diagonal push doesn't do two things at once.
    private func stickMoved(_ key: ObjectIdentifier, x: Float, y: Float) {
        var state = stickState[key] ?? (0, 0)
        if abs(x) < Self.releaseThreshold { state.x = 0 }
        if abs(y) < Self.releaseThreshold { state.y = 0 }
        var command: ReaderGamepadCommand?
        if abs(x) >= Self.pushThreshold, abs(x) >= abs(y), state.x == 0, state.y == 0 {
            state.x = x > 0 ? 1 : -1
            command = .step(forward: x > 0)
        } else if abs(y) >= Self.pushThreshold, abs(y) > abs(x), state.y == 0, state.x == 0 {
            state.y = y > 0 ? 1 : -1
            command = .scroll(down: y < 0)   // the stick's y is up-positive
        }
        stickState[key] = state
        if let command { onCommand?(command) }
    }
}
