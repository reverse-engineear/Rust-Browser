// Reusable MSE playback card/widgets. `MseVideoCard` renders the temp fMP4/WebM
// stream decoded by `MsePlayerController`'s FFmpeg player together with MSE
// state badges (readyState, codec/container size, chunk count, errors).
// `NativeMseVideoCard` renders native frame-bridge frames (for example Linux
// GStreamer appsink RGBA/YUV frames) via `NativeMseVideoSurface`.

import 'package:flutter/material.dart';

import '../media/mse_player.dart';
import '../media/native_mse_channel.dart';
import '../media/native_mse_surface.dart';
export '../media/native_mse_surface.dart' show NativeMseVideoCard;
import 'player_ui.dart';

class MseStatusBadge extends StatelessWidget {
  final MsePlayerController controller;
  final bool compact;

  const MseStatusBadge({
    super.key,
    required this.controller,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final state = controller.state;
        final ready = state?.readyState ?? (controller.sessionReady ? 'open' : 'unavailable');
        final parts = <String>[
          'MSE',
          ready,
          if (state != null && state.width > 0 && state.height > 0)
            '${state.width}x${state.height}',
          if (state != null && state.chunks > 0) '${state.chunks} chunks',
        ];
        final color = controller.error != null
            ? kPlayerAccent
            : (state?.isEnded == true ? Colors.white70 : kAccent);
        return Container(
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
            parts.join(' · '),
            style: TextStyle(
              color: Colors.white,
              fontSize: compact ? 9.5 : 10.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.2,
            ),
          ),
        );
      },
    );
  }
}

/// Inline MSE video card. Pass the same `MsePlayerController` to a fullscreen
/// or PiP surface later; underlying FFmpeg playback state lives in the
/// controller's `player`.
///
/// Use [MseVideoCard.native] (or [MseVideoCard.forController]) to render a
/// [NativeMsePlayerController]; when the native backend transparently falls
/// back to FFmpeg ([NativeMsePlayerController.usingFallback]) the fallback
/// `MsePlayerController` is rendered with the existing FFmpeg surface.
class MseVideoCard extends StatelessWidget {
  final MsePlayerController? controller;
  final NativeMsePlayerController? nativeController;
  final bool showControls;
  final double borderRadius;
  final BoxFit fit;
  final String? badge;

  const MseVideoCard({
    super.key,
    required MsePlayerController controller,
    this.showControls = true,
    this.borderRadius = 14,
  })  : controller = controller,
        nativeController = null,
        fit = BoxFit.contain,
        badge = null;

  const MseVideoCard.native({
    super.key,
    required NativeMsePlayerController nativeController,
    this.showControls = true,
    this.borderRadius = 14,
    this.fit = BoxFit.contain,
    this.badge,
  })  : controller = null,
        nativeController = nativeController;

  /// Selects the native frame-bridge card or the FFmpeg card based on the
  /// concrete controller returned by `createMseController*`.
  factory MseVideoCard.forController({
    Key? key,
    required MseControllerLike controller,
    bool showControls = true,
    double borderRadius = 14,
    BoxFit fit = BoxFit.contain,
    String? badge,
  }) {
    if (controller is NativeMsePlayerController) {
      return MseVideoCard.native(
        key: key,
        nativeController: controller,
        showControls: showControls,
        borderRadius: borderRadius,
        fit: fit,
        badge: badge,
      );
    }
    if (controller is MsePlayerController) {
      return MseVideoCard(
        key: key,
        controller: controller,
        showControls: showControls,
        borderRadius: borderRadius,
      );
    }
    throw ArgumentError.value(
      controller,
      'controller',
      'MseVideoCard.forController requires MsePlayerController or '
          'NativeMsePlayerController',
    );
  }

  Widget _buildFfmpeg(BuildContext context, MsePlayerController controller) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final player = controller.player;
        final state = controller.state;
        final badge = state == null
            ? 'MSE'
            : 'MSE ${state.readyState}${state.width > 0 && state.height > 0 ? ' · ${state.width}x${state.height}' : ''}';
        final Widget surface;
        if (player == null) {
          surface = Container(
            color: const Color(0xFF05070A),
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!controller.supported)
                      const Icon(Icons.videocam_off_rounded, color: Colors.white54)
                    else if (controller.error == null)
                      const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2, color: kAccent),
                      ),
                    const SizedBox(height: 8),
                    Text(
                      controller.error ??
                          (controller.supported
                              ? 'Waiting for MSE init segment…'
                              : 'MSE backend unavailable in this engine build'),
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white60, fontSize: 11),
                    ),
                  ],
                ),
              ),
            ),
          );
        } else {
          surface = VideoSurface(controller: player, badge: badge);
        }
        return DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(borderRadius),
            boxShadow: const [
              BoxShadow(
                color: Color(0x66000000),
                blurRadius: 16,
                offset: Offset(0, 8),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(borderRadius),
            child: Stack(
              fit: StackFit.expand,
              children: [
                surface,
                if (player != null && !player.playing)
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
                        child: const Icon(
                          Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 34,
                        ),
                      ),
                    ),
                  ),
                if (state != null && player != null)
                  Positioned(
                    right: 8,
                    top: 8,
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xB3000000),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '${state.decoding ? 'decoding' : 'buffering'} · '
                          '${state.duration.toStringAsFixed(1)}s',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 9.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                if (controller.error != null && player != null)
                  Positioned(
                    left: 8,
                    right: 8,
                    bottom: showControls ? 46 : 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: const Color(0xCC2A0000),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        controller.error!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                        ),
                      ),
                    ),
                  ),
                if (showControls && player != null)
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: PlayerControls(controller: player, expanded: false),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final native = nativeController;
    if (native != null) {
      return AnimatedBuilder(
        animation: native,
        builder: (context, _) {
          final fallback = native.fallbackController;
          if (native.usingFallback && fallback is MsePlayerController) {
            return _buildFfmpeg(context, fallback);
          }
          return NativeMseVideoCard(
            controller: native,
            showControls: showControls,
            borderRadius: borderRadius,
            fit: fit,
            badge: badge,
          );
        },
      );
    }
    return _buildFfmpeg(context, controller!);
  }
}
