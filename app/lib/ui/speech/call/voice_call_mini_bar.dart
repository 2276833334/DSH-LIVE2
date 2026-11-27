import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../speech/call/voice_call.dart';
import '../../theme/app_icons.dart';
import '../voice_call_page.dart' show reopenVoiceCall;
import 'call_parts.dart';
import 'call_visuals.dart';
import 'voice_call_session.dart';

/// Mounts the in-app floating voice call bar in the root overlay so it stays
/// visible across the main chat, independent task sessions, and settings pages.
class VoiceCallMiniHost extends ConsumerStatefulWidget {
  const VoiceCallMiniHost({super.key});

  @override
  ConsumerState<VoiceCallMiniHost> createState() => _VoiceCallMiniHostState();
}

class _VoiceCallMiniHostState extends ConsumerState<VoiceCallMiniHost> {
  OverlayEntry? _entry;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _entry != null) return;
      final overlay = Overlay.maybeOf(context, rootOverlay: true);
      final navigator = Navigator.maybeOf(context, rootNavigator: true);
      if (overlay == null || navigator == null) return;
      _entry = OverlayEntry(builder: (_) => VoiceCallMiniBar(navigator: navigator));
      overlay.insert(_entry!);
    });
  }

  @override
  void dispose() {
    _entry?.remove();
    _entry?.dispose();
    _entry = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

/// Draggable floating frosted pill shown when an active call is minimized.
class VoiceCallMiniBar extends ConsumerStatefulWidget {
  const VoiceCallMiniBar({super.key, required this.navigator});

  final NavigatorState navigator;

  @override
  ConsumerState<VoiceCallMiniBar> createState() => _VoiceCallMiniBarState();
}

class _VoiceCallMiniBarState extends ConsumerState<VoiceCallMiniBar> {
  Offset? _offset;

  String _shortStatus(VoiceCallController call) {
    if (call.muted && call.phase != CallPhase.speaking && call.phase != CallPhase.thinking) {
      return '已静音';
    }
    return switch (call.phase) {
      CallPhase.speaking => '在说',
      CallPhase.thinking => '思考',
      CallPhase.hearing => '在听',
      CallPhase.starting => '连接中',
      CallPhase.listening => '通话中',
      CallPhase.ended => '已结束',
    };
  }

  @override
  Widget build(BuildContext context) {
    final sessions = ref.watch(voiceCallSessionsProvider);
    final media = MediaQuery.of(context);
    final size = media.size;
    final safeTop = media.viewPadding.top + 12;
    final safeBottom = media.viewPadding.bottom + 80;
    const pillWidth = 228.0;
    const pillHeight = 46.0;

    return ListenableBuilder(
      listenable: sessions,
      builder: (context, _) {
        final session = sessions.minimizedSession;
        if (session == null) return const SizedBox.shrink();
        final defaultOffset = Offset(
          (size.width - pillWidth - 12).clamp(12.0, size.width - pillWidth),
          (safeTop + 56).clamp(safeTop, size.height - safeBottom - pillHeight),
        );
        final current = _offset ?? defaultOffset;
        final left = current.dx.clamp(12.0, (size.width - pillWidth - 12).clamp(12.0, size.width));
        final top = current.dy.clamp(safeTop, (size.height - safeBottom - pillHeight).clamp(safeTop, size.height));

        return Positioned(
          left: left,
          top: top,
          child: Material(
            type: MaterialType.transparency,
            child: ListenableBuilder(
              listenable: session.call,
              builder: (context, _) {
                final call = session.call;
                if (call.phase == CallPhase.ended) return const SizedBox.shrink();
                final theme = Theme.of(context);
                final dark = theme.brightness == Brightness.dark;
                final dotColor = call.muted
                    ? const Color(0xFFF59E0B)
                    : (call.phase == CallPhase.thinking ? const Color(0xFF60A5FA) : const Color(0xFF3FCB8E));
                final bg = dark ? const Color(0xCC111827) : const Color(0xE6FFFFFF);
                final border = dark ? Colors.white.withValues(alpha: 0.14) : Colors.black.withValues(alpha: 0.08);
                final fg = dark ? Colors.white : const Color(0xFF111827);
                final dim = dark ? Colors.white70 : const Color(0xFF4B5563);

                return GestureDetector(
                  onPanUpdate: (details) {
                    setState(() {
                      _offset = Offset(left + details.delta.dx, top + details.delta.dy);
                    });
                  },
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(24),
                    child: BackdropFilter(
                      filter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                      child: Container(
                        width: pillWidth,
                        height: pillHeight,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: bg,
                          borderRadius: BorderRadius.circular(24),
                          border: Border.all(color: border),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: dark ? 0.32 : 0.12),
                              blurRadius: 16,
                              offset: const Offset(0, 6),
                            ),
                          ],
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: GestureDetector(
                                key: const ValueKey('mini-call-pill'),
                                behavior: HitTestBehavior.opaque,
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  unawaited(reopenVoiceCall(widget.navigator, session));
                                },
                                child: CallInk(
                                  dark: dark,
                                  child: Row(
                                    children: [
                                      Container(
                                        width: 8,
                                        height: 8,
                                        decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                                      ),
                                      const SizedBox(width: 8),
                                      CallTimer(since: session.since, live: session.since != null),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          _shortStatus(call),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.labelMedium?.copyWith(
                                            color: dim,
                                            fontWeight: FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            IconButton(
                              key: const ValueKey('mini-call-mute'),
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                              icon: Icon(call.muted ? AppIcons.micMuted : AppIcons.voice, size: 17, color: fg),
                              onPressed: () {
                                HapticFeedback.selectionClick();
                                call.setMuted(!call.muted);
                              },
                            ),
                            const SizedBox(width: 4),
                            GestureDetector(
                              key: const ValueKey('mini-call-hang-up'),
                              onTap: () {
                                HapticFeedback.heavyImpact();
                                sessions.endActive();
                              },
                              child: Container(
                                width: 30,
                                height: 30,
                                decoration: const BoxDecoration(color: Color(0xFFEF4444), shape: BoxShape.circle),
                                child: const Icon(AppIcons.hangUp, size: 15, color: Colors.white),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }
}
