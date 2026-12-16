import AVFoundation
import Flutter
import MediaPlayer
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  /// Channel used to exchange Now Playing updates and remote-control events
  /// with the Flutter/Dart layer.
  private var nowPlayingChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    configureAudioSession()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "NowPlayingPlugin") else {
      return
    }
    nowPlayingChannel = FlutterMethodChannel(
      name: "com.mytube/nowPlaying",
      binaryMessenger: registrar.messenger()
    )
    nowPlayingChannel?.setMethodCallHandler { [weak self] call, result in
      self?.handleNowPlayingCall(call, result: result)
    }
    setupRemoteCommandCenter()
  }

  // MARK: - Now Playing Info

  private func handleNowPlayingCall(_ call: FlutterMethodCall, result: FlutterResult) {
    switch call.method {
    case "activateAudioSession":
      do {
        try activateAudioSession()
        result(nil)
      } catch {
        result(FlutterError(
          code: "audio_session_activation_failed",
          message: error.localizedDescription,
          details: nil
        ))
      }
    case "update":
      guard let args = call.arguments as? [String: Any] else { result(nil); return }
      let title    = args["title"]     as? String ?? "Mytube"
      let position = args["position"]  as? Double ?? 0
      let duration = args["duration"]  as? Double ?? 0
      let rate = args["rate"] as? Double ?? 0
      let commandCenter = MPRemoteCommandCenter.shared()
      commandCenter.skipForwardCommand.isEnabled = duration > 0
      commandCenter.skipBackwardCommand.isEnabled = duration > 0
      var info: [String: Any] = [
        MPMediaItemPropertyTitle:                  title,
        MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
        MPNowPlayingInfoPropertyPlaybackRate:       rate,
        MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        MPNowPlayingInfoPropertyMediaType:          MPNowPlayingInfoMediaType.video.rawValue,
      ]
      if duration > 0 {
        info[MPMediaItemPropertyPlaybackDuration] = duration
      }
      MPNowPlayingInfoCenter.default().nowPlayingInfo = info
      result(nil)
    case "clear":
      MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
      MPRemoteCommandCenter.shared().skipForwardCommand.isEnabled = false
      MPRemoteCommandCenter.shared().skipBackwardCommand.isEnabled = false
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Audio Session

  private func configureAudioSession() {
    let session = AVAudioSession.sharedInstance()
    do {
      try activateAudioSession()
    } catch {
      NSLog("Failed to configure audio session: \(error)")
    }
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleAudioInterruption(_:)),
      name: AVAudioSession.interruptionNotification,
      object: session
    )
  }

  private func activateAudioSession() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playback, mode: .moviePlayback, options: [])
    try session.setActive(true)
  }

  @objc private func handleAudioInterruption(_ notification: Notification) {
    guard
      let info = notification.userInfo,
      let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
      let type = AVAudioSession.InterruptionType(rawValue: typeValue)
    else { return }
    if type == .ended {
      do {
        try activateAudioSession()
      } catch {
        NSLog("Failed to re-activate audio session after interruption: \(error)")
      }
      let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
      let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
      if options.contains(.shouldResume) {
        nowPlayingChannel?.invokeMethod("audioInterruptionEnded", arguments: nil)
      }
    }
  }

  // MARK: - Remote Command Center

  private func setupRemoteCommandCenter() {
    UIApplication.shared.beginReceivingRemoteControlEvents()
    let center = MPRemoteCommandCenter.shared()
    center.playCommand.isEnabled = true
    center.pauseCommand.isEnabled = true
    center.togglePlayPauseCommand.isEnabled = true
    center.changePlaybackPositionCommand.isEnabled = true
    center.nextTrackCommand.isEnabled = false
    center.previousTrackCommand.isEnabled = false
    center.skipForwardCommand.isEnabled = false
    center.skipBackwardCommand.isEnabled = false
    center.skipForwardCommand.preferredIntervals = [10]
    center.skipBackwardCommand.preferredIntervals = [10]

    center.playCommand.addTarget { [weak self] _ in
      self?.nowPlayingChannel?.invokeMethod("play", arguments: nil)
      return .success
    }
    center.pauseCommand.addTarget { [weak self] _ in
      self?.nowPlayingChannel?.invokeMethod("pause", arguments: nil)
      return .success
    }
    center.togglePlayPauseCommand.addTarget { [weak self] _ in
      self?.nowPlayingChannel?.invokeMethod("togglePlayPause", arguments: nil)
      return .success
    }
    // Scrubbing from the lock screen / Control Center.
    center.changePlaybackPositionCommand.addTarget { [weak self] event in
      if let e = event as? MPChangePlaybackPositionCommandEvent {
        self?.nowPlayingChannel?.invokeMethod("seekTo", arguments: e.positionTime)
      }
      return .success
    }
    center.skipForwardCommand.addTarget { [weak self] event in
      guard let skip = event as? MPSkipIntervalCommandEvent else { return .commandFailed }
      self?.nowPlayingChannel?.invokeMethod("skipBy", arguments: skip.interval)
      return .success
    }
    center.skipBackwardCommand.addTarget { [weak self] event in
      guard let skip = event as? MPSkipIntervalCommandEvent else { return .commandFailed }
      self?.nowPlayingChannel?.invokeMethod("skipBy", arguments: -skip.interval)
      return .success
    }
  }
}
