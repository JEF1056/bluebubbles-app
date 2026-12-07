import 'dart:ui';

import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/message_holder.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/send_animation.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/conversation_text_field.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/app/wrappers/bb_scaffold.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:collection/collection.dart';
import 'package:defer_pointer/defer_pointer.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart';

typedef RootReplyTarget = ({String? guid, Message? message, int part});

Message? _safeFindMessageByGuid(String guid) {
  try {
    return Message.findOne(guid: guid);
  } catch (_) {
    return null;
  }
}

/// Resolves the root thread originator and part index for [message].
///
/// Walks `threadOriginatorGuid` upward (with cycle protection) so replying to
/// a reply always attaches to the root thread originator and its target part.
RootReplyTarget resolveRootReplyTarget(
  Message message,
  int partIndex, {
  MessagesService? service,
  bool useDb = true,
}) {
  if (message.threadOriginatorGuid == null) {
    return (guid: message.guid, message: message, part: partIndex);
  }

  final visited = <String>{};
  if (message.guid != null) {
    visited.add(message.guid!);
  }

  Message current = message;
  String rootGuid = current.threadOriginatorGuid!;
  int rootPart = current.normalizedThreadPart;

  while (current.threadOriginatorGuid != null) {
    final parentGuid = current.threadOriginatorGuid!;
    rootGuid = parentGuid;
    rootPart = current.normalizedThreadPart;
    if (!visited.add(parentGuid)) {
      break;
    }

    final parent = service?.struct.getThreadOriginator(parentGuid) ??
        service?.struct.getMessage(parentGuid) ??
        (useDb ? _safeFindMessageByGuid(parentGuid) : null);
    if (parent == null) {
      return (guid: rootGuid, message: null, part: rootPart);
    }
    if (parent.threadOriginatorGuid == null || visited.contains(parent.threadOriginatorGuid)) {
      return (guid: parent.guid ?? rootGuid, message: parent, part: rootPart);
    }
    current = parent;
  }

  return (guid: rootGuid, message: null, part: rootPart);
}

/// Collects the full thread for [message] across [partIds] in chronological
/// order, including the root originator (when [includeOriginator] is true),
/// chained replies, and in-flight `temp-` replies.
List<Message> collectThreadMessages(
  Message message,
  Iterable<int> partIds,
  MessagesService service, {
  bool includeOriginator = true,
  bool useDb = true,
}) {
  final defaultPart = partIds.isEmpty ? 0 : partIds.first;
  final root = resolveRootReplyTarget(message, defaultPart, service: service, useDb: useDb);
  final rootGuid = root.guid;
  if (rootGuid == null) {
    return includeOriginator ? <Message>[message] : <Message>[];
  }

  final targetParts = message.threadOriginatorGuid != null ? <int>{root.part} : partIds.toSet();
  final byKey = <String, Message>{};

  void addMessage(Message m) {
    final key = m.guid ?? '${identityHashCode(m)}';
    byKey.putIfAbsent(key, () => m);
  }

  if (targetParts.isNotEmpty) {
    for (final m in service.struct.threadsForParts(rootGuid, targetParts, returnOriginator: includeOriginator)) {
      addMessage(m);
    }
  } else {
    for (final m in service.struct.threads(rootGuid, root.part, returnOriginator: includeOriginator)) {
      addMessage(m);
    }
  }

  // Also include in-flight temp- replies and chained replies from struct.messages
  // (in-memory only so build-time callers never trigger synchronous DB reads).
  for (final m in service.struct.messages) {
    if (m.associatedMessageGuid != null || m.threadOriginatorGuid == null) continue;
    if (m.threadOriginatorGuid == rootGuid) {
      if (targetParts.isEmpty || targetParts.contains(m.normalizedThreadPart)) {
        addMessage(m);
      }
      continue;
    }
    final mRoot = resolveRootReplyTarget(m, m.normalizedThreadPart, service: service, useDb: false);
    if (mRoot.guid == rootGuid && (targetParts.isEmpty || targetParts.contains(mRoot.part))) {
      addMessage(m);
    }
  }

  if (useDb) {
    try {
      final dbReplies = Message.find(
        cond: Message_.threadOriginatorGuid.equals(rootGuid).and(Message_.dateDeleted.isNull()),
      );
      for (final m in dbReplies) {
        if (m.associatedMessageGuid != null) continue;
        if (targetParts.isEmpty || targetParts.contains(m.normalizedThreadPart)) {
          addMessage(m);
        }
      }
    } catch (_) {}
  }

  if (includeOriginator) {
    final originator = root.message ??
        service.struct.getThreadOriginator(rootGuid) ??
        service.struct.getMessage(rootGuid) ??
        (useDb ? _safeFindMessageByGuid(rootGuid) : null);
    if (originator != null) {
      addMessage(originator);
    }
  }

  final result = byKey.values.toList()..sort((a, b) => Message.sort(a, b, descending: false));
  return result;
}

String formatReplyCountLabel(int count) => "$count Repl${count == 1 ? 'y' : 'ies'}";

/// Returns `true` when [message] at [partIndex] already belongs to a thread
/// (either as a reply with `threadOriginatorGuid != null` or as an originator
/// that has replies).
bool isMessageInThread(
  Message message,
  int partIndex,
  MessagesService service, {
  Iterable<int>? coveredPartIds,
  bool useDb = true,
}) {
  if (message.threadOriginatorGuid != null) return true;
  if (message.guid == null) return false;
  final parts = (coveredPartIds != null && coveredPartIds.isNotEmpty)
      ? coveredPartIds.toSet()
      : <int>{partIndex};
  return collectThreadMessages(
    message,
    parts,
    service,
    includeOriginator: false,
    useDb: useDb,
  ).isNotEmpty;
}

/// Always opens the reply thread view for [message] at [partIndex] (instead of
/// expanding the main chat bar). If the same thread modal is already open,
/// focuses its thread composer instead of pushing a duplicate modal.
bool triggerReplyOrOpenThread(
  BuildContext context,
  Message message,
  int partIndex,
  MessagesService service,
  ConversationViewController cvController, {
  MessagePart? part,
  String? attachmentGuid,
  bool autoFocusComposer = true,
}) {
  final targetRoot = message.threadOriginatorGuid != null
      ? resolveRootReplyTarget(message, message.normalizedThreadPart, service: service)
      : (guid: message.guid, message: message, part: part?.part ?? partIndex);

  if (cvController.openThreadRootGuid != null &&
      targetRoot.guid != null &&
      cvController.openThreadRootGuid == targetRoot.guid) {
    cvController.focusOpenThreadComposer?.call();
    return true;
  }

  if (message.threadOriginatorGuid != null) {
    final rootGuid = targetRoot.guid;
    final rootMsg = targetRoot.message ??
        (rootGuid != null
            ? (service.struct.getThreadOriginator(rootGuid) ??
                service.struct.getMessage(rootGuid) ??
                _safeFindMessageByGuid(rootGuid))
            : null);
    if (rootMsg != null) {
      final mwc = (rootMsg.guid != null ? service.getMessageStateIfExists(rootMsg.guid!) : null) ??
          service.getOrCreateState(rootMsg);
      final originatorPart = mwc.partById(targetRoot.part);
      if (originatorPart != null) {
        showReplyThread(
          context,
          mwc.message,
          originatorPart,
          service,
          cvController,
          autoFocusComposer: autoFocusComposer,
        );
        return true;
      }
    }
  }

  _showReplyThreadForPart(
    context,
    message,
    partIndex,
    service,
    cvController,
    part: part,
    autoFocusComposer: autoFocusComposer,
  );
  return true;
}

void showReplyThread(
  BuildContext context,
  Message message,
  MessagePart part,
  MessagesService service,
  ConversationViewController cvController, {
  bool autoFocusComposer = false,
}) {
  _showReplyThreadForPart(
    context,
    message,
    part.part,
    service,
    cvController,
    part: part,
    autoFocusComposer: autoFocusComposer,
  );
}

void _showReplyThreadForPart(
  BuildContext context,
  Message message,
  int partIndex,
  MessagesService service,
  ConversationViewController cvController, {
  MessagePart? part,
  bool autoFocusComposer = false,
}) {
  final root = resolveRootReplyTarget(message, part?.part ?? partIndex, service: service);
  final originatorGuid = root.guid;
  final originatorPart = root.part;
  final partIds = message.threadOriginatorGuid != null
      ? <int>{originatorPart}
      : (part != null && part.coveredPartIds.isNotEmpty ? part.coveredPartIds.toSet() : <int>{partIndex});
  final initialMessages = collectThreadMessages(message, partIds, service);
  _buildThreadView(
    initialMessages,
    originatorPart,
    cvController,
    context,
    originatorGuid: originatorGuid,
    partIds: partIds,
    service: service,
    anchorMessage: message,
    autoFocusComposer: autoFocusComposer,
  );
}

void showBookmarksThread(ConversationViewController cvController, BuildContext context) async {
  final _messages = (Database.messages.query(Message_.isBookmarked.equals(true))
        ..link(Message_.chat, Chat_.guid.equals(cvController.chat.guid))
        ..order(Message_.dateCreated, flags: Order.descending))
      .build()
      .find();
  if (_messages.isEmpty) {
    return showSnackbar("Error", "There are no bookmarked messages in this chat!", type: SnackbarType.error);
  }
  for (Message m in _messages) {
    m.realAttachments;
    m.fetchAssociatedMessages();
  }
  _messages.sort((a, b) => Message.sort(a, b, descending: false));
  _buildThreadView(_messages, null, cvController, context);
}

void _buildThreadView(
  List<Message> initialMessages,
  int? originatorPart,
  ConversationViewController cvController,
  BuildContext context, {
  String? originatorGuid,
  Set<int> partIds = const <int>{},
  MessagesService? service,
  Message? anchorMessage,
  bool autoFocusComposer = false,
}) {
  if (cvController.openThreadRootGuid != null &&
      originatorGuid != null &&
      cvController.openThreadRootGuid == originatorGuid) {
    cvController.focusOpenThreadComposer?.call();
    return;
  }

  // Capture the conversation's theme before pushing the route — if adaptive
  // theming is active, context.theme is already the per-chat theme.
  final capturedTheme = context.theme;
  final capturedIsM3 = ThemeSvc.isMaterialYouActive(context);
  final capturedBubbleExt = capturedTheme.extensions[BubbleColors] as BubbleColors?;
  // Capture the ChatState so it can be re-provided inside the new route,
  // which has its own widget tree without a ChatStateScope.
  final capturedChatState = ChatsSvc.getOrCreateChatState(cvController.chat);
  Navigator.push(
    context,
    PageRouteBuilder(
      transitionDuration: const Duration(milliseconds: 150),
      pageBuilder: (routeCtx, animation, secondaryAnimation) {
        return FadeTransition(
          opacity: animation,
          child: ChatStateScope(
            chatState: capturedChatState,
            child: Theme(
              data: capturedTheme.copyWith(
                // in case some components still use legacy theming
                primaryColor: capturedBubbleExt?.iMessageBubbleColor ?? capturedTheme.colorScheme.primary,
                colorScheme: capturedTheme.colorScheme.copyWith(
                  primary: capturedBubbleExt?.iMessageBubbleColor ?? capturedTheme.colorScheme.primary,
                  onPrimary: capturedBubbleExt?.oniMessageBubbleColor ?? capturedTheme.colorScheme.onPrimary,
                  surface: capturedIsM3 ? null : capturedBubbleExt?.receivedBubbleColor,
                  onSurface: capturedIsM3 ? null : capturedBubbleExt?.onReceivedBubbleColor,
                ),
              ),
              child: DeferredPointerHandler(
                child: _ReplyThreadView(
                  initialMessages: initialMessages,
                  originatorPart: originatorPart,
                  cvController: cvController,
                  originatorGuid: originatorGuid,
                  partIds: partIds,
                  service: service,
                  anchorMessage: anchorMessage,
                  autoFocusComposer: autoFocusComposer,
                ),
              ),
            ),
          ),
        );
      },
      fullscreenDialog: true,
      opaque: false,
    ),
  ).then((_) {
    if (kIsDesktop || kIsWeb) {
      cvController.focusNode.requestFocus();
    }
  });
}

class _ReplyThreadView extends StatefulWidget {
  const _ReplyThreadView({
    required this.initialMessages,
    required this.originatorPart,
    required this.cvController,
    this.originatorGuid,
    this.partIds = const <int>{},
    this.service,
    this.anchorMessage,
    this.autoFocusComposer = false,
  });

  final List<Message> initialMessages;
  final int? originatorPart;
  final ConversationViewController cvController;
  final String? originatorGuid;
  final Set<int> partIds;
  final MessagesService? service;
  final Message? anchorMessage;
  final bool autoFocusComposer;

  @override
  State<_ReplyThreadView> createState() => _ReplyThreadViewState();
}

class _ReplyThreadViewState extends State<_ReplyThreadView> {
  final ScrollController _scrollController = ScrollController();
  final RxInt _localSendTick = 0.obs;
  ConversationViewController? _threadController;
  VoidCallback? _focusThreadCallback;
  int _lastRenderedCount = 0;

  bool get _isInteractiveThread => widget.originatorGuid != null && widget.service != null;

  @override
  void initState() {
    super.initState();
    _lastRenderedCount = widget.initialMessages.length;
    if (_isInteractiveThread) {
      final originatorGuid = widget.originatorGuid!;
      final replyGuid = widget.cvController.chat.isRCS
          ? (widget.anchorMessage?.guid ?? originatorGuid)
          : originatorGuid;
      final replyPart = widget.originatorPart ?? 0;
      final tag = '${widget.cvController.chat.guid}::thread::$originatorGuid::${identityHashCode(this)}';
      final threadController = Get.put(
        ConversationViewController(
          widget.cvController.chat,
          tag_: tag,
          isThreadComposer: true,
          pinnedReplyGuid: replyGuid,
          pinnedReplyPart: replyPart,
        ),
        tag: tag,
      );
      threadController.sendFunc = (data) async {
        final parentSend = widget.cvController.sendFunc;
        if (parentSend != null && !widget.cvController.hasSendAnimation) {
          await parentSend(data);
          return;
        }
        await SendAnimation.dispatchSend(threadController, data);
      };
      threadController.onAfterSend = (_) {
        if (!mounted) return;
        _localSendTick.value++;
        widget.service?.triggerMessageUpdate(originatorGuid);
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
      };
      _threadController = threadController;

      _focusThreadCallback = () {
        if (mounted) {
          _threadController?.focusNode.requestFocus();
        }
      };
      widget.cvController.openThreadRootGuid = originatorGuid;
      widget.cvController.focusOpenThreadComposer = _focusThreadCallback;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollToBottom(jump: true);
    });
  }

  @override
  void dispose() {
    if (identical(widget.cvController.focusOpenThreadComposer, _focusThreadCallback)) {
      widget.cvController.openThreadRootGuid = null;
      widget.cvController.focusOpenThreadComposer = null;
    }
    final threadController = _threadController;
    _threadController = null;
    _scrollController.dispose();
    super.dispose();
    if (threadController != null) {
      threadController.onAfterSend = null;
      threadController.deleteIfCurrent();
      if (threadController.isClosed) {
        threadController.disposeComposer();
      }
    }
  }

  void _scrollToBottom({bool jump = false}) {
    if (!mounted || !_scrollController.hasClients) return;
    final target = _scrollController.position.maxScrollExtent;
    if (jump) {
      _scrollController.jumpTo(target);
    } else {
      _scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
      );
    }
  }

  List<Message> _resolveMessages() {
    if (!_isInteractiveThread) {
      return widget.initialMessages;
    }
    _localSendTick.value;
    final service = widget.service!;
    // Observe per-message update counters so incoming/outgoing/confirmed replies update live
    // without subscribing to the service-wide messageUpdateTrigger RxMap.
    final guid = widget.originatorGuid!;
    final originatorState = service.getMessageStateIfExists(guid);
    originatorState?.updateVersion.value;
    originatorState?.threadReplyCount.value;

    final anchor = widget.anchorMessage ??
        service.struct.getThreadOriginator(guid) ??
        service.struct.getMessage(guid) ??
        widget.initialMessages.firstOrNull;
    if (anchor == null) {
      return widget.initialMessages;
    }
    final resolved = collectThreadMessages(anchor, widget.partIds, service);
    for (final msg in resolved) {
      if (msg.guid != null && msg.guid != guid) {
        service.getMessageStateIfExists(msg.guid!)?.updateVersion.value;
      }
    }
    return resolved.isEmpty ? widget.initialMessages : resolved;
  }

  bool _closeOpenComposerPicker() {
    final ctrl = _threadController;
    if (ctrl == null) return false;
    if (ctrl.showAttachmentPicker.value) {
      ctrl.showAttachmentPicker.value = false;
      return true;
    }
    if (ctrl.showGamePicker.value) {
      ctrl.showGamePicker.value = false;
      return true;
    }
    if (ctrl.showTextFormattingPanel.value) {
      ctrl.showTextFormattingPanel.value = false;
      return true;
    }
    return false;
  }

  void _dismiss() {
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route?.isCurrent ?? true) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.theme;
    final isIOS = SettingsSvc.settings.skin.value == Skins.iOS;
    final blurDisabled = kIsDesktop && SettingsSvc.settings.windowEffect.value != WindowEffect.disabled;

    Widget constrainDesktop(Widget child) {
      if (!kIsWeb && !kIsDesktop) return child;
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: child,
        ),
      );
    }

    final scaffold = BBScaffold(
      backgroundColor: blurDisabled ? theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.9) : Colors.transparent,
      safeAreaTop: false,
      safeAreaBottom: false,
      safeAreaLeft: false,
      safeAreaRight: false,
      body: Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _dismiss,
            child: BackdropFilter(
              filter: ImageFilter.blur(
                sigmaX: blurDisabled ? 0 : 30,
                sigmaY: blurDisabled ? 0 : 30,
              ),
              child: Container(
                color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
              ),
            ),
          ),
          SafeArea(
            left: false,
            right: false,
            child: Column(
              children: [
                if (_isInteractiveThread) constrainDesktop(_buildHeader(context, theme, isIOS)),
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: _dismiss,
                    child: Center(
                      child: SingleChildScrollView(
                        controller: _scrollController,
                        padding: const EdgeInsets.symmetric(vertical: 8.0, horizontal: 5.0),
                        child: constrainDesktop(
                          _isInteractiveThread
                              ? Obx(() => _buildMessageList(context, _resolveMessages()))
                              : _buildMessageList(context, widget.initialMessages),
                        ),
                      ),
                    ),
                  ),
                ),
                if (_isInteractiveThread && _threadController != null)
                  constrainDesktop(_buildComposer(context)),
              ],
            ),
          ),
        ],
      ),
    );

    final popAwareScaffold = _threadController == null
        ? scaffold
        : Obx(() {
            final ctrl = _threadController!;
            final hasOpenPicker = ctrl.showAttachmentPicker.value ||
                ctrl.showGamePicker.value ||
                ctrl.showTextFormattingPanel.value;
            return PopScope(
              canPop: !hasOpenPicker,
              onPopInvokedWithResult: (didPop, _) {
                if (!didPop) {
                  _closeOpenComposerPicker();
                }
              },
              child: scaffold,
            );
          });

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (!_closeOpenComposerPicker()) {
            _dismiss();
          }
        },
      },
      child: Focus(
        autofocus: !widget.autoFocusComposer,
        child: popAwareScaffold,
      ),
    );
  }

  Widget _buildHeader(BuildContext context, ThemeData theme, bool isIOS) {
    return Obx(() {
      final messages = _resolveMessages();
      final replyCount = messages.where((m) => m.threadOriginatorGuid != null).length;
      final title = replyCount > 0 ? formatReplyCountLabel(replyCount) : "Thread";

      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 12, 4),
        child: Row(
          children: [
            const SizedBox(width: 48),
            Expanded(
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHigh.withValues(alpha: 0.85),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    title,
                    textAlign: TextAlign.center,
                    textHeightBehavior: const TextHeightBehavior(
                      applyHeightToFirstAscent: true,
                      applyHeightToLastDescent: true,
                      leadingDistribution: TextLeadingDistribution.even,
                    ),
                    style: theme.textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: 'Close thread',
              onPressed: _dismiss,
              icon: Icon(
                isIOS ? CupertinoIcons.xmark_circle_fill : Icons.close,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    });
  }

  Widget _buildMessageList(BuildContext context, List<Message> messages) {
    if (messages.length != _lastRenderedCount) {
      final grew = messages.length > _lastRenderedCount;
      _lastRenderedCount = messages.length;
      if (grew) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
      }
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: messages.mapIndexed((index, e) {
        final messageHolder = MessageHolder(
          cvController: widget.cvController,
          message: messages[index],
          oldMessage: index > 0 ? messages[index - 1] : null,
          newMessage: index < messages.length - 1 ? messages[index + 1] : null,
          isReplyThread: true,
          replyPart: index == 0 ? widget.originatorPart : null,
        );

        // Interactive reply threads keep bubbles interactive (links, selection, taps) while preventing background dismiss.
        if (_isInteractiveThread) {
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {},
            child: messageHolder,
          );
        }

        return GestureDetector(
          onTap: () {
            _dismiss();
            if (widget.originatorPart == null && SettingsSvc.settings.skin.value == Skins.iOS) {
              // pop twice to remove convo details page
              Navigator.of(context).pop();
            }
            if (e.guid != null) {
              MessagesSvc(widget.cvController.chat.guid).jumpToMessage.call(e.guid!);
            }
          },
          child: AbsorbPointer(
            absorbing: true,
            child: messageHolder,
          ),
        );
      }).toList(),
    );
  }

  Widget _buildComposer(BuildContext context) {
    final threadController = _threadController!;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.65),
        child: ConversationTextField(
          parentController: threadController,
          autoFocus: widget.autoFocusComposer,
        ),
      ),
    );
  }
}
