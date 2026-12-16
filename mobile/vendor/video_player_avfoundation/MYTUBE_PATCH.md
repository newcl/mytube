# Mytube patch

This package is vendored from `video_player_avfoundation` 2.9.4.

Mytube explicitly sets each iOS `AVPlayer` instance's
`audiovisualBackgroundPlaybackPolicy` to `continuesIfPossible`. The upstream
plugin leaves the policy on `automatic`, which allows newer iOS versions to
pause audiovisual playback when the app enters the background.

On iOS, the plugin reports waiting and paused playback separately using
`AVPlayer.timeControlStatus` in `FVPVideoPlayer.m`. The native video view uses
its existing `AVPlayerLayer` for AVKit Picture in Picture, with a per-player
Flutter method channel wired through `FVPNativeVideoViewFactory.m`.

When updating the package, verify background playback, PiP restoration, and
seeking on a physical iPhone.
