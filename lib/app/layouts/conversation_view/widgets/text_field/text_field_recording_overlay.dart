import 'dart:async';
import 'dart:math' as math;

import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/voice_message_recorder.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/platform/shims/native_media.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:record/record.dart';

/// Animated overlay shown on top of the text field while audio is recording or previewing.
///
/// Internally wraps an [Obx] subscribed to [controller.showRecording] and
/// [voicePreviewFor(controller)] so only this subtree rebuilds on recording state changes.
class TextFieldRecordingOverlay extends StatefulWidget {
  const TextFieldRecordingOverlay({
    super.key,
    required this.controller,
    this.recorderController,
    this.audioRecorder,
  });

  final ConversationViewController controller;
  final RecorderController? recorderController;
  final AudioRecorder? audioRecorder;

  @override
  State<TextFieldRecordingOverlay> createState() => _TextFieldRecordingOverlayState();
}

class _TextFieldRecordingOverlayState extends State<TextFieldRecordingOverlay> {
  final ValueNotifier<int> _playPauseSignal = ValueNotifier<int>(0);
  final FocusNode _shortcutFocusNode = FocusNode(debugLabel: 'voice-recording-overlay');
  bool _wasRecording = false;
  bool _hadPreview = false;

  @override
  void dispose() {
    _playPauseSignal.dispose();
    _shortcutFocusNode.dispose();
    super.dispose();
  }

  void _ensureShortcutFocus(bool isRecording, bool hasPreview) {
    if (!(kIsWeb || kIsDesktop)) return;
    if (isRecording && (!_wasRecording || (hasPreview && !_hadPreview))) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.controller.showRecording.value && !_shortcutFocusNode.hasFocus) {
          _shortcutFocusNode.requestFocus();
        }
      });
    }
    _wasRecording = isRecording;
    _hadPreview = hasPreview;
  }

  void _cancelRecording() {
    final preview = voicePreviewFor(widget.controller).value;
    if (preview != null) {
      preview.onDiscard();
      return;
    }
    widget.controller.showRecording.value = false;
    if (kIsWeb || kIsDesktop) {
      unawaited(widget.audioRecorder?.cancel().catchError((_) {}));
    } else {
      unawaited(widget.recorderController?.stop().catchError((_) => null));
    }
  }

  @override
  Widget build(BuildContext context) {
    final previewRx = voicePreviewFor(widget.controller);
    return Obx(() {
      final isRecording = widget.controller.showRecording.value;
      final preview = previewRx.value;
      _ensureShortcutFocus(isRecording, preview != null);
      final bool iOS = SettingsSvc.settings.skin.value == Skins.iOS;
      final bool material = SettingsSvc.settings.skin.value == Skins.Material;
      final bool samsung = SettingsSvc.settings.skin.value == Skins.Samsung;

      return IgnorePointer(
        ignoring: !isRecording,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 150),
          opacity: isRecording ? 1.0 : 0.0,
          child: !isRecording
              ? const SizedBox.shrink()
              : CallbackShortcuts(
                  bindings: <ShortcutActivator, VoidCallback>{
                    const SingleActivator(LogicalKeyboardKey.escape): _cancelRecording,
                    if (preview != null) ...{
                      const SingleActivator(LogicalKeyboardKey.space): () => _playPauseSignal.value++,
                      const SingleActivator(LogicalKeyboardKey.enter): () => unawaited(preview.onSend()),
                    },
                  },
                  child: Focus(
                    focusNode: _shortcutFocusNode,
                    autofocus: true,
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        // Reserve the right 48px on iOS during active recording so the inline
                        // Stop button inside TextFieldComponent's suffixIcon remains unobstructed.
                        final double rightReserve = (iOS && preview == null) ? 48.0 : 0.0;
                        final double availableWidth =
                            math.max(0.0, constraints.maxWidth - rightReserve);
                        final double availableHeight = constraints.maxHeight;
                        final double overlayHeight = iOS
                            ? availableHeight.clamp(0.0, 48.0)
                            : availableHeight;

                        final Widget bar = AnimatedSwitcher(
                          duration: const Duration(milliseconds: 200),
                          switchInCurve: Curves.easeOutCubic,
                          switchOutCurve: Curves.easeInCubic,
                          child: VoiceMessageRecorder(
                            key: ValueKey(preview != null
                                ? '${kIsDesktop ? 'desktop' : 'mobile'}-preview'
                                : '${kIsDesktop ? 'desktop' : 'mobile'}-record'),
                            recorderController: widget.recorderController,
                            audioRecorder: widget.audioRecorder,
                            textFieldSize: Size(availableWidth, overlayHeight),
                            iOS: iOS,
                            samsung: samsung,
                            onCancel: _cancelRecording,
                            preview: preview,
                            playPauseSignal: _playPauseSignal,
                          ),
                        );

                        if (iOS) {
                          return Align(
                            alignment: Alignment.bottomLeft,
                            child: SizedBox(
                              width: constraints.maxWidth,
                              height: overlayHeight,
                              child: Padding(
                                padding: EdgeInsets.fromLTRB(1, 1, rightReserve, 1),
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: context.theme.colorScheme.surface,
                                    borderRadius: preview == null
                                        ? const BorderRadius.horizontal(left: Radius.circular(19))
                                        : BorderRadius.circular(20),
                                  ),
                                  clipBehavior: Clip.antiAlias,
                                  child: bar,
                                ),
                              ),
                            ),
                          );
                        }

                        final radius = BorderRadius.circular(kIsWeb && material ? 26 : 28);
                        return Container(
                          width: availableWidth,
                          height: overlayHeight,
                          decoration: BoxDecoration(
                            color: context.theme.colorScheme.surfaceContainerHigh,
                            borderRadius: radius,
                            border: Border.all(
                              color: context.theme.colorScheme.outlineVariant.withValues(alpha: 0.55),
                              width: 1,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: bar,
                        );
                      },
                    ),
                  ),
                ),
        ),
      );
    });
  }
}
