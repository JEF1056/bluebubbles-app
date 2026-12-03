import 'dart:io';

import 'package:bluebubbles/app/components/wallpaper/wallpaper_contrast.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/timestamp/delivered_indicator.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

class _FakeLogger extends BaseLogger {
  @override
  void info(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}

  @override
  void debug(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}

  @override
  void warn(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}
}

void main() {
  late SettingsService settingsService;

  setUpAll(() {
    Get.testMode = true;
    if (!GetIt.I.isRegistered<FilesystemService>()) {
      final fs = FilesystemService()..appDocDir = Directory.systemTemp;
      GetIt.I.registerSingleton<FilesystemService>(fs);
    }
    if (!GetIt.I.isRegistered<BaseLogger>()) {
      GetIt.I.registerSingleton<BaseLogger>(_FakeLogger());
    }
    if (!GetIt.I.isRegistered<LifecycleService>()) {
      GetIt.I.registerSingleton<LifecycleService>(LifecycleService());
    }
    if (!GetIt.I.isRegistered<ChatsService>()) {
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
    }
    if (!GetIt.I.isRegistered<ThemesService>()) {
      GetIt.I.registerSingleton<ThemesService>(ThemesService());
    }
    settingsService = SettingsService()..settings = Settings();
    if (GetIt.I.isRegistered<SettingsService>()) {
      GetIt.I.unregister<SettingsService>();
    }
    GetIt.I.registerSingleton<SettingsService>(settingsService);
  });

  tearDown(() {
    Get.reset();
  });

  testWidgets('DeliveredIndicator gates Notify Anyway by focus mode & last quiet message and styles it as a pill',
      (tester) async {
    settingsService.settings.skin.value = Skins.Material;
    settingsService.settings.showDeliveryTimestamps.value = false;

    final cvController = ConversationViewController(Chat(guid: 'iMessage;-;+15551234567'));
    addTearDown(cvController.onClose);

    final tDelivered = DateTime.now().subtract(const Duration(minutes: 5));
    final state = MessageState(
      Message(
        guid: 'm-quiet-1',
        text: 'Quiet',
        isFromMe: true,
        dateCreated: tDelivered,
        dateDelivered: tDelivered,
        wasDeliveredQuietly: true,
        didNotifyRecipient: false,
      ),
    )
      ..cvController = cvController
      ..showDeliveredIndicator.value = true;

    final theme = ThemeData(useMaterial3: true);
    await tester.pumpWidget(
      GetMaterialApp(
        theme: theme,
        home: MessageStateScope(
          messageState: state,
          child: const Scaffold(
            body: DeliveredIndicator(forceShow: false),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Hidden when recipient is not currently in a silencing focus mode.
    expect(find.text('Notify Anyway'), findsNothing);

    // Shown with reply-count pill Material background when recipientNotifsSilenced is true.
    cvController.recipientNotifsSilenced.value = true;
    await tester.pumpAndSettle();
    expect(find.text('Notify Anyway'), findsOneWidget);
    expect(find.textContaining('has notifications silenced'), findsNothing);

    final pillMaterial = tester.widget<Material>(
      find.ancestor(of: find.text('Notify Anyway'), matching: find.byType(Material)).first,
    );
    expect(pillMaterial.color, theme.colorScheme.secondaryContainer.withValues(alpha: 0.8));

    // Hidden on older quietly-delivered messages (showDeliveredIndicator == false), even with forceShow: true.
    state.showDeliveredIndicator.value = false;
    await tester.pumpWidget(
      GetMaterialApp(
        theme: theme,
        home: MessageStateScope(
          messageState: state,
          child: const Scaffold(
            body: DeliveredIndicator(forceShow: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Notify Anyway'), findsNothing);

    // Restore showDeliveredIndicator = true.
    state.showDeliveredIndicator.value = true;
    await tester.pumpAndSettle();
    expect(find.text('Notify Anyway'), findsOneWidget);

    // Flipping recipientNotifsSilenced back to false hides Notify Anyway.
    cvController.recipientNotifsSilenced.value = false;
    await tester.pumpAndSettle();
    expect(find.text('Notify Anyway'), findsNothing);

    // Restore focus mode, then verify didNotifyRecipient hides Notify Anyway.
    cvController.recipientNotifsSilenced.value = true;
    await tester.pumpAndSettle();
    expect(find.text('Notify Anyway'), findsOneWidget);

    state.updateDidNotifyRecipientInternal(true);
    await tester.pumpAndSettle();
    expect(find.text('Notify Anyway'), findsNothing);

    // Reset and verify dateRead also hides Notify Anyway.
    state.didNotifyRecipient.value = false;
    await tester.pumpAndSettle();
    expect(find.text('Notify Anyway'), findsOneWidget);

    state.updateDateReadInternal(DateTime.now());
    await tester.pumpAndSettle();
    expect(find.text('Notify Anyway'), findsNothing);
  });

  testWidgets('DeliveredIndicator drops pill and uses WallpaperContrast style when wallpaper is active', (tester) async {
    final wallpaperChat = Chat(guid: 'iMessage;-;+15551234567');
    final chatState = ChatState(wallpaperChat)..customBackgroundPath.value = 'wallpaper.jpg';
    final cvController = ConversationViewController(wallpaperChat)..recipientNotifsSilenced.value = true;
    addTearDown(cvController.onClose);

    final tDelivered = DateTime.now().subtract(const Duration(minutes: 5));
    final state = MessageState(
      Message(
        guid: 'm-quiet-wp',
        text: 'Quiet',
        isFromMe: true,
        dateCreated: tDelivered,
        dateDelivered: tDelivered,
        wasDeliveredQuietly: true,
        didNotifyRecipient: false,
      ),
    )
      ..cvController = cvController
      ..showDeliveredIndicator.value = true;

    final theme = ThemeData(useMaterial3: true);
    await tester.pumpWidget(
      GetMaterialApp(
        theme: theme,
        home: ChatStateScope(
          chatState: chatState,
          child: MessageStateScope(
            messageState: state,
            child: const Scaffold(
              body: DeliveredIndicator(forceShow: false),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Notify Anyway'), findsOneWidget);
    final textWidget = tester.widget<Text>(find.text('Notify Anyway'));
    expect(textWidget.style?.color, WallpaperContrast.unbubbledTextColor);
    expect(textWidget.style?.shadows, WallpaperContrast.unbubbledTextShadows);

    final materials = tester
        .widgetList<Material>(find.ancestor(of: find.text('Notify Anyway'), matching: find.byType(Material)))
        .where((m) => m.color == theme.colorScheme.secondaryContainer.withValues(alpha: 0.8));
    expect(materials, isEmpty);
  });
}
