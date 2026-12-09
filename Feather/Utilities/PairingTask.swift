//
//  PairingTask.swift
//  Feather
//

import Foundation
import BackgroundTasks

#if targetEnvironment(macCatalyst)
enum PairingTask {
	static let isRunning = false
	@discardableResult static func begin(title: String, subtitle: String) -> Bool { false }
	static func update(subtitle: String, progress: Int64) {}
	static func end(success: Bool) {}
}
#else
@MainActor
enum PairingTask {
	private static let _identifier = (Bundle.main.bundleIdentifier ?? "thewonderofyou.Feather") + ".pairing"
	private static var _isRegistered = false
	private static var _requestIdentifier: String?
	private static var _task: BGTask?
	private static var _subtitle = ""
	private static var _progress: Int64 = 0

	static var isRunning: Bool { _requestIdentifier != nil }

	static func register() {
		guard #available(iOS 26, *) else { return }
		_isRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: _identifier + ".*", using: .main) { task in
			MainActor.assumeIsolated { _attach(task) }
		}
	}

	@discardableResult
	static func begin(title: String, subtitle: String) -> Bool {
		guard #available(iOS 26, *), _isRegistered else { return false }
		end(success: false)

		let identifier = "\(_identifier).\(UUID().uuidString)"
		let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
		request.strategy = .fail
		_requestIdentifier = identifier
		_subtitle = subtitle
		_progress = 10

		do {
			try BGTaskScheduler.shared.submit(request)
			return true
		} catch {
			_requestIdentifier = nil
			return false
		}
	}

	static func update(subtitle: String, progress: Int64) {
		_subtitle = subtitle
		_progress = progress
		_apply()
	}

	static func end(success: Bool) {
		if let task = _task {
			task.setTaskCompleted(success: success)
		} else if let identifier = _requestIdentifier {
			BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
		}
		_task = nil
		_requestIdentifier = nil
	}

	private static func _attach(_ task: BGTask) {
		guard task.identifier == _requestIdentifier else {
			task.setTaskCompleted(success: false)
			return
		}
		_task = task
		// expiry only drops the system UI, the silent audio keeps pairing alive
		task.expirationHandler = { @Sendable in
			task.setTaskCompleted(success: false)
			Task { @MainActor in
				guard _task === task else { return }
				_task = nil
				_requestIdentifier = nil
			}
		}
		_apply()
	}

	private static func _apply() {
		guard #available(iOS 26, *), let task = _task as? BGContinuedProcessingTask else { return }
		task.updateTitle(task.title, subtitle: _subtitle)
		task.progress.totalUnitCount = 100
		task.progress.completedUnitCount = _progress
	}
}
#endif
