// UC-style / ReVanced-style custom player UI.
// Every surface (inline card, floating PiP, ReVanced-style fullscreen overlay)
// renders frames from the same PlayerController — the Rust/FFmpeg player keeps
// playing while the presentation switches.

import 'dart:async';

import 'package:flutter/material.dart';

import '../media/eme_mse_bridge.dart';
import '../media/media_capabilities.dart';
import '../media/player_controller.dart';

const Color kAccent = Color(0xFFFF8A00);
const Color kPlayerAccent = Color(0xFFFF2D55);

String _formatTime(double ms) {
  final totalSeconds = (ms / 1000).floor().clamp(0, 359999);
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
  return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
}

class VideoSurface extends StatelessWidget {
  final PlayerController controller;
  /// Optional corner label (for example an MSE readyState/codec badge).
  final String? badge;

  const VideoSurface({super.key, required this.controller, this.badge});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final img = controller.image;
        final Widget content;
        if (img == null) {
          content = Container(
            color: const Color(0xFF05070A),
            child: const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2, color: kAccent),
                  ),
                  SizedBox(height: 8),
                  Text('FFmpeg decoding…',
                      style: TextStyle(color: Colors.white54, fontSize: 11)),
                ],
              ),
            ),
          );
        } else {
          content = RawImage(
            image: img,
            fit: BoxFit.cover,
            filterQuality: FilterQuality.medium,
          );
        }
        final label = badge?.trim() ?? '';
        if (label.isEmpty) return content;
        return Stack(
          fit: StackFit.expand,
          children: [
            content,
            Positioned(
              left: 8,
              top: 8,
              child: IgnorePointer(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: const Color(0xB3000000),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: kAccent.withValues(alpha: 0.5), width: 0.8),
                  ),
                  child: Text(
                    label,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 9.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.3,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Compact optional codec/DRM badge for player surfaces. Purely additive: the
/// existing player widgets work unchanged when no badge is supplied.
class PlayerCapabilityBadge extends StatelessWidget {
  final MediaCodecCapabilities capabilities;
  final String? codecLabel;
  final String? drmLabel;

  /// Optional EME/CDM status suffix (for example from [EmeStatusBadge]).
  final String? emeLabel;

  const PlayerCapabilityBadge({
    super.key,
    required this.capabilities,
    this.codecLabel,
    this.drmLabel,
    this.emeLabel,
  });

  @override
  Widget build(BuildContext context) {
    final base = mediaCapabilityBadgeText(
      capabilities,
      codecLabel: codecLabel,
      drmLabel: drmLabel,
    );
    final eme = emeLabel?.trim() ?? '';
    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: const Color(0xB3000000),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: kAccent.withValues(alpha: 0.5), width: 0.8),
        ),
        child: Text(
          eme.isEmpty ? base : '$base · $eme',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 9.5,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.3,
          ),
        ),
      ),
    );
  }
}

/// Optional EME/CDM status + capability badge. Pass a live
/// [EmeMsePlaybackBridge] (listens for license/key status changes) or a static
/// [EmeStatusSnapshot]. Purely additive: existing player widgets are unchanged.
class EmeStatusBadge extends StatelessWidget {
  final EmeStatusSnapshot? status;
  final EmeMsePlaybackBridge? bridge;
  final bool compact;

  const EmeStatusBadge({
    super.key,
    this.status,
    this.bridge,
    this.compact = false,
  }) : assert(status != null || bridge != null,
            'EmeStatusBadge requires a status snapshot or a bridge');

  Widget _buildBadge(BuildContext context, EmeStatusSnapshot snap) {
    final error = snap.hasError;
    final usable = snap.hasUsableKeys;
    final color = error
        ? kPlayerAccent
        : (usable ? Colors.lightGreenAccent : kAccent);
    return IgnorePointer(
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 6 : 8,
          vertical: compact ? 2 : 4,
        ),
        decoration: BoxDecoration(
          color: const Color(0xCC000000),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: 0.7), width: 0.8),
        ),
        child: Text(
          snap.badgeLabel,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: Colors.white,
            fontSize: compact ? 9.5 : 10.5,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.2,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final b = bridge;
    if (b == null) {
      return _buildBadge(context, status!);
    }
    return AnimatedBuilder(
      animation: b,
      builder: (context, _) => _buildBadge(context, b.status),
    );
  }
}

class _CtrlIcon extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;
  final String tooltip;

  const _CtrlIcon({required this.icon, required this.onTap, required this.tooltip});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Icon(icon, color: Colors.white, size: 22),
          ),
        ),
      ),
    );
  }
}

void _showPlayerSnack(BuildContext context, String message,
    {Duration duration = const Duration(milliseconds: 1800)}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger.clearSnackBars();
  messenger.showSnackBar(
    SnackBar(
      content: Text(message, style: const TextStyle(color: Colors.white, fontSize: 12)),
      duration: duration,
      backgroundColor: const Color(0xE61A1A1A),
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
    ),
  );
}

Future<void> _toggleRecording(BuildContext context, PlayerController controller) async {
  if (controller.isRecording) {
    try {
      final saved = await controller.stopRecording();
      if (!context.mounted) return;
      _showPlayerSnack(
        context,
        saved == null ? 'Recording stopped' : 'Recording saved: $saved',
        duration: const Duration(seconds: 3),
      );
    } catch (e) {
      if (!context.mounted) return;
      _showPlayerSnack(
        context,
        'Recording failed: ${controller.recordingError ?? e}',
        duration: const Duration(seconds: 3),
      );
    }
  } else {
    try {
      await controller.startRecording();
      if (!context.mounted) return;
      _showPlayerSnack(context, 'Recording started');
    } catch (e) {
      if (!context.mounted) return;
      _showPlayerSnack(
        context,
        'Recording failed: ${controller.recordingError ?? e}',
        duration: const Duration(seconds: 3),
      );
    }
  }
}

class _RecordButton extends StatelessWidget {
  final PlayerController controller;
  final VoidCallback onTap;
  final double iconSize;
  final double padding;
  final double fontSize;
  final bool showTime;

  const _RecordButton({
    required this.controller,
    required this.onTap,
    this.iconSize = 22,
    this.padding = 6,
    this.fontSize = 10.5,
    this.showTime = true,
  });

  @override
  Widget build(BuildContext context) {
    final recording = controller.isRecording;
    final elapsed = _formatTime(controller.recordingElapsedMs);
    return Tooltip(
      message: recording ? 'Stop recording' : 'Record',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Padding(
            padding: EdgeInsets.all(padding),
            child: recording
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: (iconSize * 0.45).clamp(6.0, 12.0).toDouble(),
                        height: (iconSize * 0.45).clamp(6.0, 12.0).toDouble(),
                        decoration: const BoxDecoration(
                          color: kPlayerAccent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        showTime ? 'REC $elapsed' : 'REC',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: fontSize,
                          fontWeight: FontWeight.w700,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  )
                : Icon(Icons.fiber_manual_record_rounded,
                    color: kPlayerAccent, size: iconSize),
          ),
        ),
      ),
    );
  }
}

class _SpeedButton extends StatelessWidget {
  final PlayerController controller;

  const _SpeedButton({required this.controller});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: controller.cycleRate,
      behavior: HitTestBehavior.opaque,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: const Color(0x33FFFFFF),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            '${controller.rate}x',
            style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
          ),
        ),
      ),
    );
  }
}

class PlayerControls extends StatelessWidget {
  final PlayerController controller;
  final bool expanded;

  const PlayerControls({super.key, required this.controller, this.expanded = false});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final dur = controller.durationMs > 1.0 ? controller.durationMs : 1.0;
        final pos = controller.positionMs.clamp(0.0, dur);
        return Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Color(0xCC000000)],
            ),
          ),
          padding: const EdgeInsets.fromLTRB(8, 18, 8, 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (expanded)
                SliderTheme(
                  data: SliderThemeData(
                    trackHeight: 3,
                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                    activeTrackColor: kPlayerAccent,
                    inactiveTrackColor: Colors.white24,
                    thumbColor: kPlayerAccent,
                  ),
                  child: Slider(
                    value: pos,
                    max: dur,
                    onChanged: (v) => controller.seekTo(v),
                  ),
                ),
              Row(
                children: [
                  _CtrlIcon(
                    icon: controller.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    onTap: controller.togglePlay,
                    tooltip: controller.playing ? 'Pause' : 'Play',
                  ),
                  const SizedBox(width: 2),
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '${_formatTime(pos)} / ${_formatTime(controller.durationMs)}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11.5,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                  const Spacer(),
                  _RecordButton(
                    controller: controller,
                    onTap: () => _toggleRecording(context, controller),
                    showTime: expanded,
                  ),
                  _CtrlIcon(
                    icon: controller.muted || controller.volume == 0.0
                        ? Icons.volume_off_rounded
                        : (controller.volume > 1.0
                            ? Icons.volume_up_rounded
                            : Icons.volume_down_rounded),
                    onTap: controller.toggleMute,
                    tooltip: controller.muted ? 'Unmute' : 'Mute',
                  ),
                  if (expanded) ...[
                    _SpeedButton(controller: controller),
                    const SizedBox(width: 2),
                  ],
                  _CtrlIcon(
                    icon: controller.pip
                        ? Icons.picture_in_picture_alt_rounded
                        : Icons.picture_in_picture_alt_outlined,
                    onTap: () => controller.setPip(!controller.pip),
                    tooltip: 'Floating player',
                  ),
                  _CtrlIcon(
                    icon: controller.fullscreen
                        ? Icons.fullscreen_exit_rounded
                        : Icons.fullscreen_rounded,
                    onTap: () => controller.setFullscreen(!controller.fullscreen),
                    tooltip: 'Fullscreen player',
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Inline video card placed at the layout rect computed by the Rust engine.
class InlineVideoCard extends StatelessWidget {
  final PlayerController controller;
  final String? badge;

  const InlineVideoCard({super.key, required this.controller, this.badge});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        return DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            boxShadow: const [
              BoxShadow(color: Color(0x66000000), blurRadius: 16, offset: Offset(0, 8)),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: Stack(
              fit: StackFit.expand,
              children: [
                VideoSurface(controller: controller, badge: badge),
                if (!controller.playing)
                  Center(
                    child: GestureDetector(
                      onTap: controller.togglePlay,
                      child: Container(
                        width: 52,
                        height: 52,
                        decoration: const BoxDecoration(
                          color: Color(0xAA000000),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.play_arrow_rounded,
                            color: Colors.white, size: 34),
                      ),
                    ),
                  ),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: PlayerControls(controller: controller, expanded: false),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// ReVanced / YouTube-style fullscreen player:
///  - top bar: collapse chevron, title + channel, cast, CC, settings, audio,
///    more menu
///  - center: rewind 10s, big play/pause, forward 10s
///  - bottom: current/total time, pink seek bar, fullscreen exit
///  - tap toggles chrome, double-tap left/right skips ±10s, controls auto-hide
/// All of it drives the same Rust player instance (no surface re-init).
class FullscreenPlayer extends StatefulWidget {
  final PlayerController controller;
  final String? badge;

  const FullscreenPlayer({super.key, required this.controller, this.badge});

  @override
  State<FullscreenPlayer> createState() => _FullscreenPlayerState();
}

class _FullscreenPlayerState extends State<FullscreenPlayer> {
  bool _controlsVisible = true;
  Timer? _hideTimer;
  bool _seeking = false;
  double? _dragValue;

  PlayerController get _c => widget.controller;

  @override
  void initState() {
    super.initState();
    _scheduleHide();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (!mounted) return;
      if (_c.playing && !_seeking) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _showControls() {
    _hideTimer?.cancel();
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
    }
    _scheduleHide();
  }

  void _togglePlay() {
    _c.togglePlay();
    _showControls();
  }

  void _skip(double deltaMs) {
    _c.skipBy(deltaMs);
    _showControls();
  }

  void _toast(String message) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 12)),
        duration: const Duration(milliseconds: 800),
        backgroundColor: const Color(0xCC1A1A1A),
        behavior: SnackBarBehavior.floating,
        width: 230,
      ),
    );
  }

  void _onDoubleTap(TapDownDetails details, double width) {
    final dx = details.localPosition.dx;
    if (dx < width * 0.35) {
      _skip(-10000);
      _toast('Rewind 10 seconds');
    } else if (dx > width * 0.65) {
      _skip(10000);
      _toast('Forward 10 seconds');
    } else {
      _togglePlay();
    }
  }

  Future<void> _openSettings() async {
    _hideTimer?.cancel();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF17191C),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return AnimatedBuilder(
          animation: _c,
          builder: (ctx, _) {
            return SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.fromLTRB(20, 16, 20, 2),
                    child: Text('Playback settings',
                        style: TextStyle(
                            color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700)),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(20, 10, 20, 2),
                    child: Text('Playback speed',
                        style: TextStyle(color: Colors.white60, fontSize: 12)),
                  ),
                  for (final r in PlayerController.rates)
                    ListTile(
                      dense: true,
                      leading: Icon(
                        _c.rate == r
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_off_rounded,
                        color: _c.rate == r ? kPlayerAccent : Colors.white38,
                        size: 20,
                      ),
                      title: Text(
                        '${r}x',
                        style: TextStyle(
                            color: _c.rate == r ? Colors.white : Colors.white70, fontSize: 13.5),
                      ),
                      onTap: () {
                        _c.setRate(r);
                        Navigator.pop(ctx);
                        _showControls();
                      },
                    ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(20, 10, 20, 0),
                    child: Text('Volume',
                        style: TextStyle(color: Colors.white60, fontSize: 12)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      children: [
                        Icon(
                          _c.muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                          color: Colors.white70,
                          size: 20,
                        ),
                        Expanded(
                          child: Slider(
                            value: _c.muted ? 0.0 : _c.volume.clamp(0.0, 2.0),
                            max: 2.0,
                            divisions: 20,
                            activeColor: kPlayerAccent,
                            inactiveColor: Colors.white24,
                            label: '${((_c.muted ? 0.0 : _c.volume) * 100).round()}%',
                            onChanged: (v) => _c.setVolume(v),
                          ),
                        ),
                        Text(
                          '${((_c.muted ? 0.0 : _c.volume) * 100).round()}%',
                          style: const TextStyle(color: Colors.white70, fontSize: 12),
                        ),
                        const SizedBox(width: 8),
                      ],
                    ),
                  ),
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.closed_caption_outlined,
                        color: Colors.white54, size: 20),
                    title: const Text('Captions',
                        style: TextStyle(color: Colors.white70, fontSize: 13.5)),
                    subtitle: const Text('subtitle tracks: backend hook pending',
                        style: TextStyle(color: Colors.white38, fontSize: 11)),
                    onTap: () {
                      Navigator.pop(ctx);
                      _toast('Subtitle tracks need a backend hook');
                    },
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            );
          },
        );
      },
    );
    _scheduleHide();
  }

  Widget _iconButton(IconData icon, double size, VoidCallback onTap, {String? tooltip}) {
    final child = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Icon(icon, color: Colors.white, size: size),
        ),
      ),
    );
    if (tooltip == null) return child;
    return Tooltip(message: tooltip, child: child);
  }

  Widget _roundButton(IconData icon, double iconSize, VoidCallback onTap, {bool big = false}) {
    final diameter = big ? 64.0 : 46.0;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Container(
          width: diameter,
          height: diameter,
          decoration: const BoxDecoration(
            color: Color(0x66000000),
            shape: BoxShape.circle,
          ),
          child: Icon(icon, color: Colors.white, size: iconSize),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        return ColoredBox(
          color: Colors.black,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth;
              final dur = _c.durationMs > 1.0 ? _c.durationMs : 1.0;
              final pos = _c.positionMs.clamp(0.0, dur).toDouble();
              final shownPos = _dragValue ?? pos;
              final topInset = MediaQuery.of(context).padding.top;
              final bottomInset = MediaQuery.of(context).padding.bottom;
              // The gesture layer sits *below* the controls so taps on
              // buttons are never stolen by the show/hide + double-tap layer.
              return Stack(
                fit: StackFit.expand,
                children: [
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      if (_controlsVisible) {
                        _hideTimer?.cancel();
                        setState(() => _controlsVisible = false);
                      } else {
                        _showControls();
                      }
                    },
                    onDoubleTapDown: (details) => _onDoubleTap(details, width),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Center(
                          child: AspectRatio(
                            aspectRatio: 16 / 9,
                            child: VideoSurface(controller: _c, badge: widget.badge),
                          ),
                        ),
                      ],
                    ),
                  ),
                  IgnorePointer(
                    ignoring: !_controlsVisible,
                    child: AnimatedOpacity(
                      opacity: _controlsVisible ? 1 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                            // ---- top bar -------------------------------------
                            Positioned(
                              top: 0,
                              left: 0,
                              right: 0,
                              child: Container(
                                padding: EdgeInsets.only(top: topInset),
                                decoration: const BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [Color(0xCC000000), Colors.transparent],
                                  ),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(4, 2, 4, 16),
                                  child: Row(
                                    children: [
                                      _iconButton(
                                        Icons.keyboard_arrow_down_rounded,
                                        30,
                                        () => _c.setFullscreen(false),
                                        tooltip: 'Exit fullscreen',
                                      ),
                                      const SizedBox(width: 2),
                                      const Expanded(
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              'Rust Engine Demo Clip',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: Colors.white,
                                                fontSize: 15.5,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                            Text(
                                              'Anime Official · FFmpeg backend',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: Colors.white60,
                                                fontSize: 11.5,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      _RecordButton(
                                        controller: _c,
                                        iconSize: 20,
                                        padding: 8,
                                        fontSize: 10.5,
                                        onTap: () {
                                          _toggleRecording(context, _c);
                                          _showControls();
                                        },
                                      ),
                                      _iconButton(Icons.cast_rounded, 20,
                                          () => _toast('Cast: not connected'),
                                          tooltip: 'Cast'),
                                      _iconButton(Icons.closed_caption_outlined, 21,
                                          () => _toast('Subtitles: backend pending'),
                                          tooltip: 'Captions'),
                                      _iconButton(Icons.settings_outlined, 21, _openSettings,
                                          tooltip: 'Settings'),
                                      _iconButton(Icons.headphones_rounded, 20,
                                          () => _toast('Audio-only: audio pipeline is next'),
                                          tooltip: 'Audio only'),
                                      _iconButton(Icons.more_vert_rounded, 21,
                                          () => _toast('More options'), tooltip: 'More'),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            // ---- center controls -----------------------------
                            Center(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  _roundButton(Icons.replay_10_rounded, 36,
                                      () => _skip(-10000)),
                                  const SizedBox(width: 26),
                                  _roundButton(
                                    _c.playing
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                    42,
                                    _togglePlay,
                                    big: true,
                                  ),
                                  const SizedBox(width: 26),
                                  _roundButton(Icons.forward_10_rounded, 36,
                                      () => _skip(10000)),
                                ],
                              ),
                            ),
                            // ---- bottom bar ----------------------------------
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: Container(
                                padding: EdgeInsets.only(bottom: bottomInset),
                                decoration: const BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.bottomCenter,
                                    end: Alignment.topCenter,
                                    colors: [Color(0xCC000000), Colors.transparent],
                                  ),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(16, 22, 10, 6),
                                  child: Row(
                                    children: [
                                      Text(
                                        _formatTime(shownPos),
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          fontFeatures: [FontFeature.tabularFigures()],
                                        ),
                                      ),
                                      const Text(' / ',
                                          style: TextStyle(color: Colors.white54, fontSize: 12)),
                                      Text(
                                        _formatTime(_c.durationMs),
                                        style: const TextStyle(
                                          color: Colors.white54,
                                          fontSize: 12,
                                          fontFeatures: [FontFeature.tabularFigures()],
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: SliderTheme(
                                          data: SliderThemeData(
                                            trackHeight: 3.5,
                                            activeTrackColor: kPlayerAccent,
                                            inactiveTrackColor: Colors.white30,
                                            thumbColor: kPlayerAccent,
                                            thumbShape: const RoundSliderThumbShape(
                                                enabledThumbRadius: 7),
                                            overlayShape: const RoundSliderOverlayShape(
                                                overlayRadius: 16),
                                            overlayColor: kPlayerAccent.withValues(alpha: 0.2),
                                          ),
                                          child: Slider(
                                            value: shownPos,
                                            max: dur,
                                            onChangeStart: (v) {
                                              _hideTimer?.cancel();
                                              setState(() {
                                                _seeking = true;
                                                _dragValue = v;
                                              });
                                            },
                                            onChanged: (v) => setState(() => _dragValue = v),
                                            onChangeEnd: (v) {
                                              setState(() {
                                                _seeking = false;
                                                _dragValue = null;
                                              });
                                              _c.seekTo(v);
                                              _showControls();
                                            },
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 2),
                                      _iconButton(
                                        Icons.fullscreen_exit_rounded,
                                        22,
                                        () => _c.setFullscreen(false),
                                        tooltip: 'Exit fullscreen',
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_c.isRecording && !_controlsVisible)
                      Positioned(
                        top: topInset + 12,
                        right: 14,
                        child: IgnorePointer(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                            decoration: BoxDecoration(
                              color: const Color(0xB3000000),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 8,
                                  height: 8,
                                  decoration: const BoxDecoration(
                                    color: kPlayerAccent,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  'REC ${_formatTime(_c.recordingElapsedMs)}',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    fontFeatures: [FontFeature.tabularFigures()],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                );
            },
          ),
        );
      },
    );
  }
}

class FloatingPiP extends StatelessWidget {
  final PlayerController controller;
  final String? badge;

  const FloatingPiP({super.key, required this.controller, this.badge});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        return Container(
          width: 176,
          height: 104,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: kAccent.withValues(alpha: 0.7), width: 1.2),
            boxShadow: const [BoxShadow(color: Color(0x99000000), blurRadius: 18)],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(15),
            child: Stack(
              fit: StackFit.expand,
              children: [
                VideoSurface(controller: controller, badge: badge),
                Positioned(
                  left: 0,
                  top: 0,
                  child: GestureDetector(
                    onTap: controller.togglePlay,
                    child: Container(
                      padding: const EdgeInsets.all(5),
                      color: const Color(0x66000000),
                      child: Icon(
                        controller.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 16,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  right: 0,
                  top: 0,
                  child: GestureDetector(
                    onTap: () => controller.setPip(false),
                    child: Container(
                      padding: const EdgeInsets.all(5),
                      color: const Color(0x66000000),
                      child: const Icon(Icons.close_rounded, color: Colors.white, size: 16),
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  bottom: 0,
                  child: Container(
                    color: const Color(0x66000000),
                    child: _RecordButton(
                      controller: controller,
                      iconSize: 16,
                      padding: 5,
                      fontSize: 9.5,
                      onTap: () => _toggleRecording(context, controller),
                    ),
                  ),
                ),
                Positioned(
                  right: 2,
                  bottom: 2,
                  child: GestureDetector(
                    onTap: () => controller.setFullscreen(true),
                    child: Container(
                      padding: const EdgeInsets.all(5),
                      color: const Color(0x66000000),
                      child: const Icon(Icons.fullscreen_rounded, color: Colors.white, size: 16),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
