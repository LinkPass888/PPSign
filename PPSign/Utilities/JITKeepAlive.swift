//
//  JITKeepAlive.swift
//  PPSign
//
//  Keeps PPSign running while it is attached to an app under the debugger:
//  a debugger that iOS suspends leaves the app frozen at its next JIT request.
//  Silent audio (mixable, loops forever) plus a background task, with the
//  audio reclaimed every 2 s in case another app took the audio session.
//

import AVFoundation
import Foundation
import UIKit

@MainActor
final class JITKeepAlive {

	private var engine = AVAudioEngine()
	private var player = AVAudioPlayerNode()
	private var running = false
	private var audioRunning = false
	private var interrupted = false
	private var observers: [NSObjectProtocol] = []
	private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
	private var audioCheck: Timer?
	private var loggedRestart = false
	private var loggedReclaimFailure = false

	func start() {
		guard !running else { return }
		running = true
		startAudio()
		backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "PPSign JIT") { [weak self] in
			Task { @MainActor in
				guard let self else { return }
				FileLogger.log("JIT keep-alive: background task ran out; audio continues", category: "jit")
				self.endBackgroundTask()
			}
		}
		let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
			Task { @MainActor in self?.reclaimAudio() }
		}
		RunLoop.main.add(timer, forMode: .common)
		audioCheck = timer
		FileLogger.log("JIT keep-alive: started", category: "jit")
	}

	func stop() {
		guard running else { return }
		running = false
		audioCheck?.invalidate()
		audioCheck = nil
		endBackgroundTask()
		stopAudio()
		FileLogger.log("JIT keep-alive: stopped", category: "jit")
	}

	private func endBackgroundTask() {
		guard backgroundTask != .invalid else { return }
		UIApplication.shared.endBackgroundTask(backgroundTask)
		backgroundTask = .invalid
	}

	// MARK: - Silent audio

	private func startAudio() {
		guard !audioRunning else { return }
		guard play() else {
			releaseSession()
			FileLogger.log("JIT keep-alive: silent audio didn't start", category: "jit")
			return
		}
		audioRunning = true
		observeAudio()
	}

	private func stopAudio() {
		guard audioRunning else { return }
		audioRunning = false
		interrupted = false
		for observer in observers { NotificationCenter.default.removeObserver(observer) }
		observers = []
		silence()
		if player.engine != nil { engine.detach(player) }
		releaseSession()
	}

	private var isPlaying: Bool { engine.isRunning && player.isPlaying }

	private func play() -> Bool {
		do {
			let session = AVAudioSession.sharedInstance()
			try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
			try session.setActive(true)

			// Read on every start: it follows the output (AirPods can run at
			// another sample rate than the speaker). 0 Hz means no output yet.
			let format = engine.outputNode.inputFormat(forBus: 0)
			guard format.sampleRate > 0, format.channelCount > 0 else { return false }
			if player.engine == nil { engine.attach(player) }
			engine.connect(player, to: engine.mainMixerNode, format: format)

			let frames = AVAudioFrameCount(format.sampleRate)
			guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return false }
			buffer.frameLength = frames
			if let channels = buffer.floatChannelData {
				let bytes = Int(frames) * MemoryLayout<Float>.size
				for channel in 0..<Int(format.channelCount) {
					memset(UnsafeMutableRawPointer(channels[channel]), 0, bytes)
				}
			}

			try engine.start()
			player.scheduleBuffer(buffer, at: nil, options: .loops)
			player.play()
			return true
		} catch {
			silence()
			return false
		}
	}

	private func silence() {
		if player.engine != nil { player.stop() }
		engine.stop()
	}

	private func restart(after cause: String) -> Bool {
		silence()
		guard play() else { return false }
		if !loggedRestart {
			loggedRestart = true
			FileLogger.log("JIT keep-alive: silent audio restarted after \(cause)", category: "jit")
		}
		return true
	}

	private func resume(after cause: String, force: Bool = false) {
		guard audioRunning, !interrupted, force || !isPlaying else { return }
		_ = restart(after: cause)
	}

	private func reclaimAudio() {
		guard audioRunning, !isPlaying else { return }
		interrupted = false
		if restart(after: "another app took the audio") {
			loggedReclaimFailure = false
		} else if !loggedReclaimFailure {
			loggedReclaimFailure = true
			FileLogger.log("JIT keep-alive: silent audio didn't restart; retrying", category: "jit")
		}
	}

	private func observeAudio() {
		let center = NotificationCenter.default
		func observe(_ name: Notification.Name, _ handle: @escaping @MainActor (JITKeepAlive, Notification) -> Void) {
			let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
				Task { @MainActor in
					guard let self else { return }
					handle(self, note)
				}
			}
			observers.append(observer)
		}

		observe(AVAudioSession.interruptionNotification) { me, note in
			let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
			switch type.flatMap(AVAudioSession.InterruptionType.init) {
			case .began:
				guard me.audioRunning, !me.interrupted else { return }
				me.interrupted = true
				FileLogger.log("JIT keep-alive: silent audio interrupted; it restarts when that ends", category: "jit")
			case .ended:
				let wasInterrupted = me.interrupted
				me.interrupted = false
				me.resume(after: "an interruption", force: wasInterrupted)
			default:
				break
			}
		}
		observe(AVAudioSession.routeChangeNotification) { me, note in
			let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
			me.resume(after: Self.describe(reason.flatMap(AVAudioSession.RouteChangeReason.init)))
		}
		observe(.AVAudioEngineConfigurationChange) { me, note in
			guard (note.object as? AVAudioEngine) === me.engine else { return }
			me.resume(after: "the audio output changed")
		}
		observe(AVAudioSession.mediaServicesWereResetNotification) { me, _ in
			guard me.audioRunning else { return }
			me.engine = AVAudioEngine()
			me.player = AVAudioPlayerNode()
			me.interrupted = false
			me.resume(after: "a media services reset", force: true)
		}
		observe(UIApplication.didBecomeActiveNotification) { me, _ in
			me.interrupted = false
			me.resume(after: "PPSign was opened again")
		}
	}

	private static func describe(_ reason: AVAudioSession.RouteChangeReason?) -> String {
		switch reason {
		case .newDeviceAvailable: return "a new audio output connected"
		case .oldDeviceUnavailable: return "an audio output disconnected"
		default: return "an audio route change"
		}
	}

	private func releaseSession() {
		let session = AVAudioSession.sharedInstance()
		try? session.setActive(false, options: [.notifyOthersOnDeactivation])
		try? session.setCategory(.ambient)
	}
}
