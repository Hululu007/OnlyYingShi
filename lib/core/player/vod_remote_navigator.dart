import 'package:flutter/services.dart';

/// VOD remote-control key routing (extracted from the removed live channel
/// navigator during the Only影视 fork; behaviour unchanged).
enum VodRemoteAction {
  seekLeft,
  seekRight,
  playPause,
  prevEpisode,
  nextEpisode,
  focusOsd,
  openEpisodeDrawer,
  openMenu,
  volumeUp,
  volumeDown,
  hideOsd,
  back,
  ignored,
}

abstract final class VodRemoteNavigator {
  static bool isMenuKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.contextMenu ||
      key == LogicalKeyboardKey.info ||
      key == LogicalKeyboardKey.tvContentsMenu ||
      key == LogicalKeyboardKey.mediaTopMenu;

  static VodRemoteAction routeVodKey(
    LogicalKeyboardKey key, {
    required bool isTvMode,
    required bool focusedOnOsdChild,
    required bool osdVisible,
    required bool isRepeat,
  }) {
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      if (focusedOnOsdChild) return VodRemoteAction.ignored;
      return key == LogicalKeyboardKey.arrowLeft
          ? VodRemoteAction.seekLeft
          : VodRemoteAction.seekRight;
    }
    if (isRepeat) return VodRemoteAction.ignored;
    if (key == LogicalKeyboardKey.mediaTrackPrevious ||
        key == LogicalKeyboardKey.channelUp) {
      return VodRemoteAction.prevEpisode;
    }
    if (key == LogicalKeyboardKey.mediaTrackNext ||
        key == LogicalKeyboardKey.channelDown) {
      return VodRemoteAction.nextEpisode;
    }
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.goBack) {
      return focusedOnOsdChild && osdVisible
          ? VodRemoteAction.hideOsd
          : VodRemoteAction.back;
    }
    if (isMenuKey(key)) {
      return isTvMode ? VodRemoteAction.focusOsd : VodRemoteAction.openMenu;
    }
    if (key == LogicalKeyboardKey.mediaPlayPause ||
        key == LogicalKeyboardKey.space) {
      return VodRemoteAction.playPause;
    }
    if (focusedOnOsdChild) {
      return isTvMode && key == LogicalKeyboardKey.arrowUp
          ? VodRemoteAction.hideOsd
          : VodRemoteAction.ignored;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      return isTvMode
          ? VodRemoteAction.openEpisodeDrawer
          : VodRemoteAction.volumeUp;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      return isTvMode ? VodRemoteAction.focusOsd : VodRemoteAction.volumeDown;
    }
    if (key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA) {
      return VodRemoteAction.playPause;
    }
    return VodRemoteAction.ignored;
  }
}
