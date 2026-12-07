import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:bluebubbles/helpers/ui/recent_emojis.dart';

import 'package:bluebubbles/app/components/blur_fade_switcher.dart';
import 'package:bluebubbles/platform/shims/native_media.dart';
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/interactive/open_pigeon_view.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/media_picker/text_field_attachment_picker.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/send_animation.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/conversation_text_field_local_controller.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/helpers/text_field_match_helper.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_component.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_effect_picker.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_icon_bar.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_recording_overlay.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_suffix.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/handlers/web_input_interop.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/voice_message_recorder.dart';
import 'package:bluebubbles/app/wrappers/stateful_boilerplate.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/helpers/ui/route_transition_helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/ui/chat/send_data.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' hide context;
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart';
import 'package:universal_io/io.dart';

export 'text_field_component.dart' show TextFieldComponent, TextFieldComponentState;

class ConversationTextField extends CustomStateful<ConversationViewController> {
  const ConversationTextField({
    super.key,
    required super.parentController,
    this.autoFocus = false,
  });

  final bool autoFocus;

  static ConversationTextFieldState? of(BuildContext context) {
    return context.findAncestorStateOfType<ConversationTextFieldState>();
  }

  @override
  ConversationTextFieldState createState() => ConversationTextFieldState();
}

class ConversationTextFieldState extends CustomState<ConversationTextField, void, ConversationViewController>
    with TickerProviderStateMixin {
  final recorderController = kIsWeb ? null : RecorderController();
  final AudioRecorder? audioRecorder = kIsWeb ? AudioRecorder() : null;
  final localController = ConversationTextFieldLocalController();
  final RxBool _isScheduling = false.obs;
  bool _suppressInteractionOnTextChange = false;
  VoidCallback? _cancelAutoFocusTransition;

  // Persist in-memory web attachment drafts (which have bytes != null, path == null) across chat switches.
  static final Map<String, List<PlatformFile>> _webAttachmentDrafts = <String, List<PlatformFile>>{};

  static void syncWebAttachmentDraft(String chatGuid, List<PlatformFile> files, {bool isWeb = kIsWeb}) {
    if (!isWeb) return;
    if (files.isEmpty) {
      _webAttachmentDrafts.remove(chatGuid);
    } else {
      _webAttachmentDrafts[chatGuid] = files;
    }
  }

  @visibleForTesting
  static List<PlatformFile>? webAttachmentDraftFor(String chatGuid) => _webAttachmentDrafts[chatGuid];

  Chat get chat => controller.chat;

  String get chatGuid => chat.guid;

  bool get showAttachmentPicker => controller.showAttachmentPicker.value;

  @override
  void initState() {
    super.initState();
    forceDelete = false;

    // Load the initial chat drafts (main composer only; thread composers stay clean).
    if (!controller.isThreadComposer) {
      getDrafts();
    }

    // Save state
    localController.oldTextFieldSelection.value = controller.textController.selection;

    if (controller.isThreadComposer) {
      if (widget.autoFocus) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) controller.focusNode.requestFocus();
        });
      }
    } else if (controller.fromChatCreator) {
      controller.focusNode.requestFocus();
    } else if (SettingsSvc.settings.autoOpenKeyboard.value && !controller.fromSearchResult) {
      _cancelAutoFocusTransition = runAfterRouteTransition(context, () {
        if (mounted) controller.focusNode.requestFocus();
      });
    }

    controller.focusNode.addListener(_onFocusChange);
    controller.subjectFocusNode.addListener(_onSubjectFocusChange);

    controller.textController.addListener(_onTextChange);
    controller.subjectTextController.addListener(_onSubjectTextChange);
    _matchDraft();
  }

  /// A draft loads before the text listener that suggests for a partial :emoji or @mention
  void _matchDraft() {
    final text = controller.textController;
    if (text.text.contains(":")) TextFieldMatchHelper.processEmojiMatches(controller, text, false);
    if (SettingsSvc.settings.enablePrivateAPI.value) TextFieldMatchHelper.processMentionMatches(controller, text, false);
  }

  void getDrafts() async {
    getTextDraft();
    localController.oldText.value =
        "${controller.subjectTextController.text}\n${controller.textController.text}";
    await getAttachmentDrafts();
  }

  void getTextDraft({String? text}) {
    // Skip restoring a draft when navigating from the chat creator — the send path
    // clears both the text controller and the persisted draft before navigating, so
    // any non-empty value here would be a stale artifact on the CVC's chat object.
    if (controller.fromChatCreator) return;
    // Read from ChatState — it is the source of truth and is always up-to-date,
    // even before the async DB write from a previous session has completed.
    final state = ChatsSvc.getChatState(chatGuid);
    final incomingText = text ?? state?.textFieldText.value ?? chat.textFieldText;
    if (incomingText != null && incomingText.isNotEmpty && incomingText != controller.textController.text) {
      final storedRuns = text != null ? null : (state != null ? state.textFieldRuns.value : chat.textFieldRuns);
      // Drafts saved before runs existed hold mentions as escape sequences in the text itself
      final (draft, runs) = storedRuns == null
          ? MentionTextEditingController.parseLegacyDraft(incomingText, controller.textController.mentionables)
          : (incomingText, (jsonDecode(storedRuns) as List).map((r) => Run.fromMap((r as Map).cast())).toList());
      _suppressInteractionOnTextChange = true;
      try {
        controller.textController.setTextAndRuns(draft, runs);
      } finally {
        _suppressInteractionOnTextChange = false;
      }
    }
  }

  Future<void> getAttachmentDrafts({List<String> attachments = const []}) async {
    if (kIsWeb && attachments.isEmpty) {
      final webDrafts = _webAttachmentDrafts[chatGuid];
      if (webDrafts != null && webDrafts.isNotEmpty && controller.pickedAttachments.isEmpty) {
        controller.pickedAttachments.assignAll(webDrafts);
      }
      return;
    }
    // Read from ChatState — it is the source of truth and is always up-to-date.
    // Fall back to chat.textFieldAttachments for the first load after a cold start
    // (before ChatState has been updated by any setChatTextFieldAttachments call).
    final incomingAttachments = attachments.isNotEmpty
        ? attachments
        : (ChatsSvc.getChatState(chatGuid)?.textFieldAttachments.toList() ?? chat.textFieldAttachments);
    final currentPicked = controller.pickedAttachments.map((element) => element.path).toList();
    if (incomingAttachments.any((element) => !currentPicked.contains(element))) {
      controller.pickedAttachments.clear();
    }

    for (String s in incomingAttachments) {
      final file = File(s);
      if (!currentPicked.contains(s) && await file.exists()) {
        final bytes = await file.readAsBytes();
        controller.pickedAttachments.add(PlatformFile(
          name: basename(file.path),
          bytes: bytes,
          size: bytes.length,
          path: s,
        ));
      }
    }
  }

  // Named methods rather than inline closures so dispose() can remove them: tear-offs of the same method on the
  // same object compare ==, which is how removeListener matches. The focus nodes and text controllers belong to
  // the ConversationViewController, which can outlive this widget and hand them to the next one.
  void _onFocusChange() => focusListener(false);
  void _onSubjectFocusChange() => focusListener(true);
  void _onTextChange() => textListener(false);
  void _onSubjectTextChange() => textListener(true);

  void focusListener(bool subject) async {
    final _focusNode = subject ? controller.subjectFocusNode : controller.focusNode;
    // OPTIMIZATION: Only update if state actually needs to change
    if (_focusNode.hasFocus && controller.showAttachmentPicker.value) {
      controller.showAttachmentPicker.value = false;
    }
    if (_focusNode.hasFocus && controller.showGamePicker.value) controller.showGamePicker.value = false;
    if (!subject && !_focusNode.hasFocus) controller.showTextFormattingPanel.value = false;
  }

  void textListener(bool subject) {
    // OPTIMIZATION: Debounce draft saving to avoid database writes on every keystroke
    if (!subject && !controller.isThreadComposer) {
      localController.debounceDraftSave?.cancel();
      localController.debounceDraftSave = Timer(const Duration(milliseconds: 500), () {
        unawaited(ChatsSvc.setChatTextFieldText(chat, controller.textController.text,
            runs: controller.textController.runs));
      });
    }

    // typing indicators and text change detection
    final newText = "${controller.subjectTextController.text}\n${controller.textController.text}";

    // OPTIMIZATION: Early exit if only selection changed (cursor moved), not text content
    if (newText == localController.oldText.value) {
      // Text unchanged, only update selection tracking for mentions
      if (!subject) {
        localController.oldTextFieldSelection.value = controller.textController.selection;
      }
      return;
    }

    if (!subject) {
      // Handle people arrow-keying or clicking into mentions
      TextSelection selection = controller.textController.selection;

      // Work around an Android IME quirk where tapping the field while it already has
      // a collapsed cursor can report the new selection as a range anchored at the old
      // cursor position instead of collapsing to the tapped location. A plain tap should
      // never turn a collapsed cursor into a range, so treat this specific shape (base
      // pinned at the previous collapsed offset) as spurious and collapse it to the tap point.
      if (!selection.isCollapsed &&
          localController.oldTextFieldSelection.value.isCollapsed &&
          localController.oldTextFieldSelection.value.baseOffset == selection.baseOffset) {
        selection = TextSelection.collapsed(offset: selection.extentOffset);
        controller.textController.selection = selection;
      }

      localController.oldTextFieldSelection.value = controller.textController.selection;
    }

    localController.debounceTyping?.cancel();
    localController.oldText.value = newText;
    if (!_suppressInteractionOnTextChange) {
      controller.onUserChatInteraction();
    }
    // don't send a bunch of duplicate events for every typing change
    if (SettingsSvc.settings.enablePrivateAPI.value &&
        (chat.autoSendTypingIndicators ?? SettingsSvc.settings.privateSendTypingIndicators.value)) {
      if (localController.debounceTyping == null) {
        unawaited(TypingIndicatorSvc.startTyping(chatGuid));
      }
      localController.debounceTyping = Timer(const Duration(seconds: 3), () {
        unawaited(TypingIndicatorSvc.stopTyping(chatGuid));
        localController.debounceTyping = null;
      });
    }

    // OPTIMIZATION: Only run expensive emoji/mention matching if relevant characters present
    final _controller = subject ? controller.subjectTextController : controller.textController;
    final newEmojiText = _controller.text;

    // Debounce emoji search to avoid running regex on every keystroke
    if (newEmojiText.contains(":")) {
      localController.debounceEmojiSearch?.cancel();
      localController.debounceEmojiSearch = Timer(const Duration(milliseconds: 150), () {
        TextFieldMatchHelper.processEmojiMatches(controller, _controller, subject);
      });
    } else {
      localController.debounceEmojiSearch?.cancel();
      controller.emojiMatches.setIfChanged([]);
      controller.emojiSelectedIndex.value = 0;
    }

    // Debounce mention search to avoid running regex on every keystroke
    if (SettingsSvc.settings.enablePrivateAPI.value && !subject) {
      localController.debounceMentionSearch?.cancel();
      localController.debounceMentionSearch = Timer(const Duration(milliseconds: 150), () {
        TextFieldMatchHelper.processMentionMatches(controller, _controller, subject);
      });
    } else {
      localController.debounceMentionSearch?.cancel();
      controller.mentionMatches.setIfChanged([]);
      controller.mentionSelectedIndex.value = 0;
    }
  }

  @override
  void dispose() {
    _cancelAutoFocusTransition?.call();
    _cancelAutoFocusTransition = null;
    if (!controller.isThreadComposer) {
      final hasDraft = controller.textController.text.trim().isNotEmpty;
      final draftAttachments = controller.pickedAttachments.where((e) => e.path != null).map((e) => e.path!).toList();
      if (kIsWeb) {
        syncWebAttachmentDraft(chatGuid, controller.pickedAttachments.toList());
      }
      final draftText = hasDraft ? controller.textController.text : '';
      final draftRuns = hasDraft ? controller.textController.runs : const <Run>[];
      final draftChat = chat;
      // The tree is locked during dispose, and updating ChatState here would rebuild Obx widgets (the chat tile's
      // draft line) mid-finalize, so defer the update until after the frame's teardown.
      Future.microtask(() {
        unawaited(ChatsSvc.setChatTextFieldText(draftChat, draftText, runs: draftRuns));
        unawaited(ChatsSvc.setChatTextFieldAttachments(draftChat, draftAttachments));
      });
    }

    controller.focusNode.removeListener(_onFocusChange);
    controller.subjectFocusNode.removeListener(_onSubjectFocusChange);
    controller.textController.removeListener(_onTextChange);
    controller.subjectTextController.removeListener(_onSubjectTextChange);

    final recordingCtrl = recorderController;
    final webRecorder = audioRecorder;
    final previewRx = voicePreviewFor(controller);
    final pendingPreview = previewRx.value;
    final wasRecording = controller.showRecording.value || (recordingCtrl?.isRecording ?? false);

    if (pendingPreview != null && pendingPreview.path.isNotEmpty) {
      if (kIsWeb) {
        revokeWebObjectUrl(pendingPreview.path);
      } else {
        final f = File(pendingPreview.path);
        unawaited(f.delete().catchError((_) => f));
      }
    }

    if (recordingCtrl != null) {
      if (recordingCtrl.isRecording) {
        unawaited(recordingCtrl.stop().then((path) {
          if (path != null && path.isNotEmpty) {
            final f = File(path);
            unawaited(f.delete().catchError((_) => f));
          }
        }).catchError((_) => null).whenComplete(recordingCtrl.dispose));
      } else {
        recordingCtrl.dispose();
      }
    }

    if (webRecorder != null) {
      if (wasRecording) {
        unawaited(webRecorder.cancel().catchError((_) {}).whenComplete(webRecorder.dispose));
      } else {
        webRecorder.dispose();
      }
    }

    if (wasRecording || pendingPreview != null) {
      final ctrl = controller;
      Future.microtask(() {
        ctrl.showRecording.value = false;
        previewRx.value = null;
      });
    }

    controller.showAttachmentPicker.value = false;
    unawaited(controller.stopDictation?.call());
    localController.cancelAllTimers();
    Get.delete<ConversationTextFieldLocalController>();
    if (chat.autoSendTypingIndicators ?? SettingsSvc.settings.privateSendTypingIndicators.value) {
      unawaited(TypingIndicatorSvc.stopTyping(chatGuid));
    }

    super.dispose();
  }

  Future<void> sendMessage({String? effect}) async {
    if (_isScheduling.value) return;
    controller.onUserChatInteraction(immediate: true);
    if (controller.isDictating.value) {
      await controller.stopDictation?.call();
    }
    final text = controller.textController.text;
    final game = controller.pendingGame.value;
    if (game != null && controller.scheduledDate.value != null) {
      return showSnackbar("Error", "Games can't be scheduled!", type: SnackbarType.error);
    }
    if (game != null) {
      controller.pendingGame.value = null;
      // Queued like any send, so it's drawn sending at once and a failure can be retried
      unawaited(OpenPigeon.sendGame(chat, game));
      if (text.isEmpty && controller.subjectTextController.text.isEmpty && controller.pickedAttachments.isEmpty) {
        // Nothing else to send, but the send is still done with whatever it was replying to, as a text send is
        controller.replyToMessage = null;
        return;
      }
    }
    if (controller.scheduledDate.value != null) {
      final date = controller.scheduledDate.value!;
      if (date.isBefore(DateTime.now())) {
        return showSnackbar("Error", "Pick a date in the future!", type: SnackbarType.error);
      }
      if (controller.textController.mentionRuns.isNotEmpty) {
        return showSnackbar("Error", "Mentions are not allowed in scheduled messages!", type: SnackbarType.error);
      }
      // A scheduled message is sent as plain text, so its formatting would be dropped
      if (controller.textController.sendableRuns.isNotEmpty) {
        return showSnackbar("Error", "Formatting is not allowed in scheduled messages!", type: SnackbarType.error);
      }
      _isScheduling.value = true;
      try {
        final response = await HttpSvc.message.createScheduled(chat.guid, text, date.toUtc(), {"type": "once"});
        if (response.statusCode == 200 && response.data != null) {
          showSnackbar("Notice", "Message scheduled successfully for ${buildFullDate(date)}");
        } else {
          Logger.error("Scheduled message error: ${response.statusCode}");
          Logger.error(response.data);
          showSnackbar("Error", "Something went wrong!", type: SnackbarType.error);
        }
      } finally {
        _isScheduling.value = false;
      }
    } else {
      if (text.isEmpty &&
          controller.subjectTextController.text.isEmpty &&
          !SettingsSvc.settings.privateAPIAttachmentSend.value) {
        if (controller.effectiveReplyGuid != null) {
          return showSnackbar("Error", "Turn on Private API Attachment Send to send replies with media!",
              type: SnackbarType.error);
        } else if (effect != null) {
          return showSnackbar("Error", "Turn on Private API Attachment Send to send effects with media!",
              type: SnackbarType.error);
        }
      }
      if (effect == null && SettingsSvc.settings.enablePrivateAPI.value) {
        final cleansed = text.replaceAll("!", "").toLowerCase();
        switch (cleansed) {
          case "congratulations":
          case "congrats":
            effect = effectMap["confetti"];
            break;
          case "happy birthday":
            effect = effectMap["balloons"];
            break;
          case "happy new year":
            effect = effectMap["fireworks"];
            break;
          case "happy chinese new year":
          case "happy lunar new year":
            effect = effectMap["celebration"];
            break;
          case "pew pew":
            effect = effectMap["lasers"];
            break;
        }
      }
      final replyTarget = controller.replyToMessage;
      final isRcs = chat.isRCS;
      final isNestedReply = !isRcs && replyTarget?.message.threadOriginatorGuid != null;
      await controller.send(SendData(
        attachments: controller.pickedAttachments,
        text: text,
        runs: controller.textController.sendableRuns,
        subject: controller.subjectTextController.text,
        replyGuid: controller.pinnedReplyGuid ??
            (isRcs
                ? replyTarget?.message.guid
                : (replyTarget?.message.threadOriginatorGuid ?? replyTarget?.message.guid)),
        replyPart: controller.pinnedReplyGuid != null
            ? (controller.pinnedReplyPart ?? 0)
            : (isNestedReply ? replyTarget!.message.normalizedThreadPart : replyTarget?.partIndex),
        effectId: effect,
      ));
    }
    // The composer's picker records what's picked in it; typed and pasted emoji only get here
    unawaited(RecentEmojis.addFromText("${controller.subjectTextController.text} $text"));
    controller.pickedAttachments.clear();
    _suppressInteractionOnTextChange = true;
    try {
      controller.textController.clear();
      controller.subjectTextController.clear();
    } finally {
      _suppressInteractionOnTextChange = false;
    }
    controller.replyToMessage = null;
    controller.scheduledDate.value = null;
    localController.debounceTyping = null;
    if (!controller.isThreadComposer) {
      // Clear the draft now that the message has been sent.
      _webAttachmentDrafts.remove(chatGuid);
      unawaited(ChatsSvc.setChatTextFieldText(chat, ''));
      unawaited(ChatsSvc.setChatTextFieldAttachments(chat, []));
    }
  }

  Future<void> openFullCamera({String type = 'camera'}) async {
    if (kIsWeb) {
      showSnackbar("Unsupported", "Camera capture is not available on web.", type: SnackbarType.info);
      return;
    }
    bool granted = (await Permission.camera.request()).isGranted;
    if (!granted) {
      showSnackbar("Error", "Camera access was denied!", type: SnackbarType.error);
      return;
    }

    if (type == 'video') {
      final micGranted = (await Permission.microphone.request()).isGranted;
      if (!micGranted) {
        showSnackbar("Error", "Microphone access was denied!", type: SnackbarType.error);
        return;
      }
    }

    final XFile? file;
    if (type == 'video') {
      file = await ImagePicker().pickVideo(source: ImageSource.camera);
    } else {
      file = await ImagePicker().pickImage(source: ImageSource.camera);
    }

    if (file != null) {
      controller.pickedAttachments.add(PlatformFile(
        path: file.path,
        name: file.path.split('/').last,
        size: await file.length(),
        bytes: await file.readAsBytes(),
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget content = Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => controller.onUserChatInteraction(),
      child: Obx(() => Padding(
          padding: EdgeInsets.only(
            bottom: showAttachmentPicker ? 0 : (material ? 8.0 : 10.0),
            top: material ? 8.0 : 10.0,
          ),
          child: LayoutBuilder(builder: (context, constraints) {
            // Capture width outside the Obx lambda so the reactive builder does not
            // register a MediaQuery.of dependency and rebuild on keyboard animation frames.
            // sizeOf only notifies on actual display-size changes (rotation / resize).
            final pickerWidth = MediaQuery.sizeOf(context).width;
            final maxPickerHeight = constraints.hasBoundedHeight
                ? math.max(0.0, constraints.maxHeight - 76.0)
                : null;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  fit: FlexFit.loose,
                  child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  if (!material) TextFieldIconBar(controller: controller, localController: localController),
                  if (material) const SizedBox(width: 8),
                  Expanded(
                    child: Stack(
                      alignment: Alignment.centerLeft,
                      clipBehavior: Clip.none,
                      children: [
                        TextFieldComponent(
                          key: controller.textFieldKey,
                          subjectTextController: controller.subjectTextController,
                          textController: controller.textController,
                          controller: controller,
                          recorderController: recorderController,
                          audioRecorder: audioRecorder,
                          sendMessage: sendMessage,
                        ),
                        Positioned.fill(
                          child: TextFieldRecordingOverlay(
                            controller: controller,
                            recorderController: recorderController,
                            audioRecorder: audioRecorder,
                          ),
                        ),
                        if (!controller.isThreadComposer) SendAnimation(parentController: controller),
                      ],
                    ),
                  ),
                  if (iOS) const SizedBox(width: 10),
                  if (iOS)
                    Obx(() => _isScheduling.value
                        ? Padding(
                            padding: const EdgeInsets.only(right: 6, bottom: 4),
                            child: Tooltip(
                              message: "Scheduling message…",
                              child: SizedBox.square(
                                dimension: 32,
                                child: Center(
                                  child: SizedBox.square(
                                    dimension: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.2,
                                      color: context.theme.colorScheme.primary,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          )
                        : const SizedBox.shrink()),
                  if (material) const SizedBox(width: 8),
                  if (samsung || material)
                    Padding(
                      // Center 48dp Send/Mic vertically beside the 56dp Material pill.
                      padding: EdgeInsets.only(right: material ? 8.0 : 5.0, bottom: material ? 4.0 : 0.0),
                      child: Obx(() {
                        if (_isScheduling.value) {
                          final scheme = context.theme.colorScheme;
                          return Tooltip(
                            message: "Scheduling message…",
                            child: SizedBox.square(
                              dimension: 48,
                              child: DecoratedBox(
                                decoration: ShapeDecoration(
                                  shape: const CircleBorder(),
                                  color: scheme.primaryContainer,
                                ),
                                child: Center(
                                  child: SizedBox.square(
                                    dimension: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.5,
                                      color: scheme.onPrimaryContainer,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        }
                        return TextFieldSuffix(
                          subjectTextController: controller.subjectTextController,
                          textController: controller.textController,
                          controller: controller,
                          recorderController: recorderController,
                          audioRecorder: audioRecorder,
                          sendMessage: sendMessage,
                        );
                      }),
                    ),
                ]),
              ),
              Obx(() {
                final pickerOpen = controller.showGamePicker.value ||
                    controller.showTextFormattingPanel.value ||
                    showAttachmentPicker;
                Widget pickerChild = controller.showGamePicker.value
                    ? OpenPigeonKeyboard(controller: controller)
                    : controller.showTextFormattingPanel.value
                        ? TextFormattingPanel(
                            controller: controller.textController,
                            height: controller.textFormattingPanelHeight,
                          )
                        : !showAttachmentPicker
                            ? SizedBox(width: pickerWidth)
                            : Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const SizedBox(height: 8),
                                  AttachmentPicker(
                                    controller: controller,
                                  ),
                                ],
                              );
                if (maxPickerHeight != null && pickerOpen) {
                  pickerChild = ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: maxPickerHeight),
                    child: SingleChildScrollView(
                      physics: const ClampingScrollPhysics(),
                      child: pickerChild,
                    ),
                  );
                }
                return AnimatedSize(
                  duration: motionDuration(context, const Duration(milliseconds: 200)),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.bottomCenter,
                  child: pickerChild,
                );
              }),
            ],
          );
        }),
        )),
    );
    return content;
  }
}
