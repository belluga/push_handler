import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:push_handler/push_handler.dart';

abstract class PushHandlerRepositoryContract with WidgetsBindingObserver {
  PushHandlerRepositoryContract({
    required this.transportConfig,
    required this.contextProvider,
    required this.navigationResolver,
    required this.onBackgroundMessage,
    this.presentationGate,
    this.gatekeeper,
    this.optionsBuilder,
    this.onStepSubmit,
    this.stepValidator,
    this.onCustomAction,
    PushTransportClient? transportClientOverride,
    PushMessagePresenter? presenterOverride,
    PushBackgroundDeliveryQueue? deliveryQueueOverride,
    bool enableFirebaseMessaging = true,
    this.authChangeStream,
    String Function()? platformResolver,
    this.onPushEvent,
    this.hostOwnsNotificationTap = false,
  }) : _platformResolver = platformResolver ?? _defaultPlatformResolver,
       _transportClient = transportClientOverride,
       _deliveryQueue = deliveryQueueOverride ?? PushBackgroundDeliveryQueue(),
       _enableFirebaseMessaging = enableFirebaseMessaging,
       presenter =
           presenterOverride ??
           PushMessagePresenter(
             contextProvider: contextProvider,
             navigationResolver: navigationResolver,
             gatekeeper: gatekeeper,
             optionsBuilder: optionsBuilder,
             onStepSubmit: onStepSubmit,
             stepValidator: stepValidator,
             onCustomAction: onCustomAction,
           );

  final PushTransportConfig transportConfig;
  final BuildContext? Function()? contextProvider;
  final PushNavigationResolver? navigationResolver;
  final Future<void> Function(RemoteMessage) onBackgroundMessage;
  final Future<void> Function()? presentationGate;
  final Future<bool> Function(StepData step)? gatekeeper;
  final Future<List<OptionItem>> Function(OptionSource source)? optionsBuilder;
  final Future<void> Function(AnswerPayload answer, StepData step)?
  onStepSubmit;
  final String? Function(StepData step, String? value)? stepValidator;
  final Future<void> Function(ButtonData button, StepData step)? onCustomAction;
  final void Function(PushEvent event)? onPushEvent;
  final bool hostOwnsNotificationTap;
  final Stream<dynamic>? authChangeStream;
  final String Function() _platformResolver;
  final PushMessagePresenter presenter;
  late PushHandler pushHandler;

  PushTransportClient? _transportClient;
  final PushBackgroundDeliveryQueue _deliveryQueue;
  final bool _enableFirebaseMessaging;
  StreamSubscription<String>? _tokenRefreshSubscription;
  StreamSubscription<dynamic>? _authSubscription;
  bool _lifecycleObserverRegistered = false;
  final StreamController<RemoteMessage> _messageController =
      StreamController<RemoteMessage>.broadcast();
  final StreamController<PushEvent> _pushEventController =
      StreamController<PushEvent>.broadcast();
  final Map<String, DateTime> _presentedPushIds = {};
  final Set<String> _presentingPushIds = {};
  static const Duration _presentationDedupeWindow = Duration(minutes: 2);

  Stream<RemoteMessage> get messageStream => _messageController.stream;
  Stream<PushEvent> get pushEventStream => _pushEventController.stream;

  void _log(String message) {
    if (transportConfig.enableDebugLogs) {
      debugPrint(message);
    }
  }

  void _emitPushEvent(PushEvent event) {
    _pushEventController.add(event);
    final handler = onPushEvent;
    if (handler != null) {
      handler(event);
    }
  }

  Future<void> init() async {
    _log('[Push] Repository init start.');
    PushTransportRegistry.configure(transportConfig);
    _transportClient ??= PushTransportClient(transportConfig);
    if (_enableFirebaseMessaging) {
      await PushHandler.requestPermission();
      FirebaseMessaging.onBackgroundMessage(pushHandlerBackgroundEntryPoint);
      pushHandler = PushHandler(
        onbackgroundStartMessage: _handleBackgroundMessage,
        onMessage: (message) => _handleMessage(message, source: 'in_app'),
        onMessageOpenedApp: (message) =>
            _handleMessage(message, source: 'notification_tap'),
        dispatchOpenedAppToOnMessage: false,
        listenForNotificationTaps: !hostOwnsNotificationTap,
        registerBackgroundHandler: false,
      );
      await pushHandler.init();
    }
    await _persistTransportConfig();
    await _registerTokenIfAvailable();
    _listenForTokenRefresh();
    _listenForAuthChanges();
    _ensureLifecycleObserver();
    _log('[Push] Repository init flush queue.');
    unawaited(flushBackgroundQueue());
  }

  static String _defaultPlatformResolver() => 'web';

  void _ensureLifecycleObserver() {
    if (_lifecycleObserverRegistered) return;
    WidgetsBinding.instance.addObserver(this);
    _lifecycleObserverRegistered = true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(flushBackgroundQueue());
    }
  }

  @visibleForTesting
  Future<void> handleMessageForTesting(RemoteMessage message) async {
    await _handleMessage(message, source: 'in_app');
  }

  @visibleForTesting
  Future<void> handleNotificationTapForTesting(RemoteMessage message) async {
    await _handleMessage(message, source: 'notification_tap');
  }

  void handleNotificationTap(
    RemoteMessage message, {
    DateTime? observedAt,
    bool presentMessage = true,
  }) {
    if (!hostOwnsNotificationTap) {
      throw StateError(
        'The host can only delegate taps when hostOwnsNotificationTap is enabled.',
      );
    }
    unawaited(
      _handleMessage(
        message,
        source: 'notification_tap',
        observedAtOverride: observedAt,
        presentDelegatedTap: presentMessage,
      ).catchError((Object error) {
        _log('[Push] Delegated tap handling failed: $error');
      }),
    );
  }

  @visibleForTesting
  Future<void> handleBackgroundMessageForTesting(RemoteMessage message) async {
    await _handleBackgroundMessage(message);
  }

  Future<void> _handleBackgroundMessage(RemoteMessage message) async {
    final pushMessageId = message.data['push_message_id']?.toString();
    if (pushMessageId == null || pushMessageId.isEmpty) return;
    final observedAt = DateTime.now().toUtc();
    final messageInstanceId = message.data['message_instance_id']?.toString();
    await _reportReceipt(
      client: _transportClient,
      message: message,
      pushMessageId: pushMessageId,
      action: 'delivered',
      observedAt: observedAt,
    );
    _emitPushEvent(
      PushEvent(
        type: 'delivered',
        pushId: pushMessageId,
        appState: 'background',
        source: 'background_delivery',
        timestamp: observedAt,
        messageInstanceId: messageInstanceId,
      ),
    );
    await onBackgroundMessage(message);
  }

  Future<void> _handleMessage(
    RemoteMessage message, {
    required String source,
    DateTime? observedAtOverride,
    bool presentDelegatedTap = true,
  }) async {
    final client = _transportClient;
    final observedAt = (observedAtOverride ?? DateTime.now()).toUtc();
    final pushMessageId = message.data['push_message_id']?.toString();
    if (pushMessageId == null || pushMessageId.isEmpty) {
      _messageController.add(message);
      return;
    }
    final messageInstanceId = message.data['message_instance_id']?.toString();
    final presentationKey = _resolvePresentationKey(
      pushMessageId,
      messageInstanceId,
      message.messageId,
    );
    if (source == 'notification_tap') {
      final hostHandled = hostOwnsNotificationTap && !presentDelegatedTap;
      if (hostHandled) {
        _markPresented(presentationKey);
        _markPresented(pushMessageId);
      }
      final consumeTap = hostHandled
          ? _recordHandledTap(pushMessageId, presentationKey)
          : null;
      _emitPushEvent(
        PushEvent(
          type: 'opened',
          pushId: pushMessageId,
          appState: 'foreground',
          source: source,
          timestamp: observedAt,
          messageInstanceId: messageInstanceId,
        ),
      );
      await _reportReceipt(
        client: client,
        message: message,
        pushMessageId: pushMessageId,
        action: 'opened',
        observedAt: observedAt,
      );
      if (consumeTap != null) {
        _messageController.add(message);
        await consumeTap;
        return;
      }
    } else {
      _emitPushEvent(
        PushEvent(
          type: 'delivered',
          pushId: pushMessageId,
          appState: 'foreground',
          source: source,
          timestamp: observedAt,
          messageInstanceId: messageInstanceId,
        ),
      );
      await _reportReceipt(
        client: client,
        message: message,
        pushMessageId: pushMessageId,
        action: 'delivered',
        observedAt: observedAt,
      );
    }
    await _consumeQueuedPresentation(pushMessageId, presentationKey);
    if (client == null) {
      if (source != 'notification_tap' || presentDelegatedTap) {
        await _deliveryQueue.enqueue(
          PushDeliveryQueueItem(
            pushMessageId: pushMessageId,
            receivedAtIso: observedAt.toIso8601String(),
            messageInstanceId: messageInstanceId,
            legacyMessageId: message.messageId,
            deliveryReported: true,
          ),
        );
      }
      return;
    }
    final payload = await _fetchPayload(client, pushMessageId);
    final mergedMessage = payload == null
        ? message
        : _mergePayloadIntoMessage(message, payload.payload);
    _messageController.add(mergedMessage);
    if (payload == null) return;
    final deviceId = await transportConfig.deviceIdProvider?.call();
    if (deviceId == null || deviceId.isEmpty) return;
    final presented = await _presentMessageData(
      payload.messageData,
      pushMessageId: pushMessageId,
      messageInstanceId: messageInstanceId,
      legacyMessageId: message.messageId,
      client: client,
      deviceId: deviceId,
      deliveryId: messageInstanceId,
      source: source,
    );
    if (presented) {
      await _consumeQueuedPresentation(pushMessageId, presentationKey);
    }
  }

  Future<void> _recordHandledTap(
    String pushMessageId,
    String presentationKey,
  ) async {
    try {
      await _deliveryQueue.recordHandledTap(pushMessageId, presentationKey);
      if (presentationKey != pushMessageId) {
        await _deliveryQueue.recordHandledTap(pushMessageId, pushMessageId);
      }
    } catch (error) {
      _log('[Push] Handled tap recording failed: $error');
    }
  }

  Future<void> _consumeQueuedPresentation(
    String pushMessageId,
    String presentationKey,
  ) async {
    final items = await _deliveryQueue.load();
    for (final item in items) {
      final itemKey = _resolvePresentationKey(
        item.pushMessageId,
        item.messageInstanceId,
        item.legacyMessageId,
      );
      final matches =
          item.pushMessageId == pushMessageId &&
          (itemKey == presentationKey || itemKey == pushMessageId);
      if (matches) await _deliveryQueue.remove(item);
    }
  }

  void _listenForTokenRefresh() {
    if (!_enableFirebaseMessaging) return;
    final client = _transportClient;
    if (client == null) return;
    _tokenRefreshSubscription = FirebaseMessaging.instance.onTokenRefresh
        .listen((token) {
          debugPrint(
            '[Push] Token refreshed; registering token_len=${token.length}.',
          );
          unawaited(_registerToken(token, client));
        });
  }

  void _listenForAuthChanges() {
    final stream = authChangeStream;
    final client = _transportClient;
    if (stream == null || client == null) return;
    _authSubscription = stream.listen((_) {
      unawaited(_registerTokenIfAvailable());
    });
  }

  Future<void> _registerTokenIfAvailable() async {
    if (!_enableFirebaseMessaging) return;
    final client = _transportClient;
    if (client == null) return;
    _log('[Push] Token register flow start.');
    final token = await PushHandler.getToken();
    if (token == null || token.isEmpty) {
      _log('[Push] Token unavailable; skip register.');
      return;
    }
    _log('[Push] Token acquired; token_len=${token.length}.');
    final authToken = await transportConfig.tokenProvider?.call();
    if (authToken == null || authToken.isEmpty) {
      _log('[Push] Auth token missing; skip register.');
      return;
    }
    await _persistTransportConfig();
    await _registerToken(token, client);
  }

  Future<void> _persistTransportConfig() async {
    final authToken = await transportConfig.tokenProvider?.call();
    final deviceId = await transportConfig.deviceIdProvider?.call();
    if (authToken == null ||
        authToken.isEmpty ||
        deviceId == null ||
        deviceId.isEmpty) {
      return;
    }
    final storage = PushTransportStorage();
    await storage.persist(
      baseUrl: transportConfig.resolvedBaseUrl,
      authToken: authToken,
      deviceId: deviceId,
      enableDebugLogs: transportConfig.enableDebugLogs,
    );
  }

  Future<void>? _activeFlush;
  bool _flushRequested = false;

  Future<void> flushBackgroundQueue() {
    final active = _activeFlush;
    if (active != null) {
      _flushRequested = true;
      return active;
    }
    return _activeFlush = _drainBackgroundQueue().whenComplete(
      () => _activeFlush = null,
    );
  }

  Future<void> _drainBackgroundQueue() async {
    do {
      _flushRequested = false;
      await _flushBackgroundQueue();
    } while (_flushRequested);
  }

  Future<void> _flushBackgroundQueue() async {
    final client = _transportClient;
    if (client == null) return;
    final items = await _deliveryQueue.load();
    final pendingReceipts = [
      ...await _deliveryQueue.loadReceipts(),
      for (final item in items)
        if (item.individualDelivery && !item.deliveryReported)
          item.deliveryReceipt(deviceId: ''),
    ];
    pendingReceipts.sort((a, b) {
      final first = DateTime.tryParse(a.observedAtIso);
      final second = DateTime.tryParse(b.observedAtIso);
      if (first == null) return second == null ? 0 : 1;
      if (second == null) return -1;
      return first.compareTo(second);
    });
    _log('[Push] Background queue size: ${items.length}.');
    if (items.isEmpty && pendingReceipts.isEmpty) return;
    final deviceId = await transportConfig.deviceIdProvider?.call();
    final authToken = await transportConfig.tokenProvider?.call();
    if (deviceId == null ||
        deviceId.isEmpty ||
        authToken == null ||
        authToken.isEmpty) {
      return;
    }

    final reported = <(bool, String), bool>{};
    for (final receipt in pendingReceipts) {
      if (receipt.deviceId.isNotEmpty && receipt.deviceId != deviceId) {
        continue;
      }
      final observedAt = DateTime.tryParse(receipt.observedAtIso);
      if (observedAt == null) {
        await _deliveryQueue.removeReceipt(receipt);
        continue;
      }
      final receiptKey = (
        receipt.individualDelivery,
        receipt.keyForDevice(deviceId),
      );
      final previous = reported[receiptKey];
      if (previous != null) {
        if (previous) await _deliveryQueue.removeReceipt(receipt);
        continue;
      }
      try {
        await client.reportAction(
          pushMessageId: receipt.pushMessageId,
          action: receipt.action,
          stepIndex: 0,
          deviceId: deviceId,
          messageId: receipt.transportMessageId,
          messageInstanceId: receipt.receiptInstanceId,
          observedAt: observedAt,
        );
        await _deliveryQueue.removeReceipt(receipt);
        reported[receiptKey] = true;
      } catch (_) {
        // Keep both the observation and its later duplicates for a retry.
        reported[receiptKey] = false;
      }
    }

    if (items.isEmpty) return;

    for (final item in items) {
      final receivedAt = DateTime.tryParse(item.receivedAtIso);
      if (receivedAt == null) {
        await _deliveryQueue.remove(item);
        continue;
      }
      _log(
        '[Push] Background queue processing ${item.pushMessageId} instance=${item.messageInstanceId ?? '-'}.',
      );
      final receipt = item.deliveryReceipt(deviceId: deviceId);
      final receiptKey = (item.individualDelivery, receipt.key);
      var deliveryReported =
          item.deliveryReported || reported[receiptKey] == true;
      final payload = await _fetchPayload(client, item.pushMessageId);
      final expiresAt = payload?.expiresAt;
      if (expiresAt != null && receivedAt.isAfter(expiresAt)) {
        _log(
          '[Push] Background queue expired ${item.pushMessageId} instance=${item.messageInstanceId ?? '-'}.',
        );
        await _deliveryQueue.remove(item);
        continue;
      }

      if (!deliveryReported &&
          !item.individualDelivery &&
          payload != null &&
          !reported.containsKey(receiptKey)) {
        deliveryReported = await _sendOrQueueReceipt(client, receipt);
        reported[receiptKey] = deliveryReported;
      }

      final presented =
          payload != null &&
          deliveryReported &&
          await _presentMessageData(
            payload.messageData,
            pushMessageId: item.pushMessageId,
            messageInstanceId: item.messageInstanceId,
            legacyMessageId: item.legacyMessageId,
            client: client,
            deviceId: deviceId,
            deliveryId: null,
            source: 'background_delivery',
          );
      if (presented) {
        _log(
          '[Push] Background queue sent ${item.pushMessageId} instance=${item.messageInstanceId ?? '-'}.',
        );
        await _deliveryQueue.remove(item);
        continue;
      }

      if (deliveryReported && !item.deliveryReported) {
        await _deliveryQueue.markDeliveryReported(item);
      }
      _log(
        '[Push] Background queue failed ${item.pushMessageId} instance=${item.messageInstanceId ?? '-'}.',
      );
    }
  }

  Future<void> debugInjectMessageId(String messageId) async {
    final client = _transportClient;
    if (client == null) return;
    final payload = await _fetchPayload(client, messageId);
    if (payload == null) return;
    final deviceId = await transportConfig.deviceIdProvider?.call();
    if (deviceId == null || deviceId.isEmpty) return;
    await _presentMessageData(
      payload.messageData,
      pushMessageId: messageId,
      client: client,
      deviceId: deviceId,
      source: 'in_app',
    );
  }

  Future<_PushMessagePayload?> _fetchPayload(
    PushTransportClient client,
    String pushMessageId,
  ) async {
    try {
      final response = await client.fetchMessagePayload(
        pushMessageId: pushMessageId,
      );
      if (response == null) return null;
      final payload = response['payload'];
      if (payload is! Map<String, dynamic>) return null;
      const messageDataService = PushMessageDataService();
      final messageData = messageDataService.fromApiResponse(response);
      if (messageData == null) return null;
      return _PushMessagePayload(
        messageData: messageData,
        payload: Map<String, dynamic>.from(payload),
        expiresAt: _extractExpiresAt(response),
      );
    } catch (_) {
      return null;
    }
  }

  DateTime? _extractExpiresAt(Map<String, dynamic> response) {
    final direct = _parseDate(response['expires_at']);
    if (direct != null) return direct;
    final delivery = response['delivery'];
    if (delivery is Map<String, dynamic>) {
      final nested = _parseDate(delivery['expires_at']);
      if (nested != null) return nested;
    }
    final data = response['data'];
    if (data is Map<String, dynamic>) {
      final nested = _parseDate(data['expires_at']);
      if (nested != null) return nested;
    }
    return null;
  }

  DateTime? _parseDate(dynamic value) {
    if (value == null) return null;
    final text = value.toString();
    if (text.isEmpty) return null;
    return DateTime.tryParse(text);
  }

  Future<void> _registerToken(String token, PushTransportClient client) async {
    final deviceId = await transportConfig.deviceIdProvider?.call();
    if (deviceId == null || deviceId.isEmpty) {
      _log('[Push] Device id missing; skip register.');
      return;
    }
    final platform = _platformResolver();
    final resolvedPlatform = (platform == 'android' || platform == 'ios')
        ? platform
        : 'web';
    _log(
      '[Push] Registering device: device_id=$deviceId platform=$resolvedPlatform '
      'token_len=${token.length}.',
    );
    await client.registerDevice(
      deviceId: deviceId,
      platform: resolvedPlatform,
      pushToken: token,
    );
  }

  Future<void> _reportReceipt({
    required PushTransportClient? client,
    required RemoteMessage message,
    required String pushMessageId,
    required String action,
    required DateTime observedAt,
  }) async {
    final deviceId = await transportConfig.deviceIdProvider?.call();
    final receipt = PushReceiptQueueItem.fromMessage(
      message: message,
      pushMessageId: pushMessageId,
      action: action,
      deviceId: deviceId,
      observedAt: observedAt,
    );
    await _sendOrQueueReceipt(client, receipt);
  }

  Future<bool> _sendOrQueueReceipt(
    PushTransportClient? client,
    PushReceiptQueueItem observation,
  ) async {
    var receipt = observation;
    if (client != null && observation.deviceId.isNotEmpty) {
      try {
        final pending = await _deliveryQueue.pendingIndividualReceipt(
          observation,
        );
        receipt = pending ?? observation;
        await client.reportAction(
          pushMessageId: receipt.pushMessageId,
          action: receipt.action,
          stepIndex: 0,
          deviceId: observation.deviceId,
          messageId: receipt.transportMessageId,
          messageInstanceId: receipt.receiptInstanceId,
          observedAt: DateTime.parse(receipt.observedAtIso),
        );
        if (pending != null) await _deliveryQueue.removeReceipt(pending);
        return true;
      } catch (_) {
        // The observation stays eligible for retry independently of its UI.
      }
    }
    if (!receipt.canQueue) return false;
    try {
      await _deliveryQueue.enqueueReceipt(receipt);
      return true;
    } catch (_) {
      _log('[Push] Receipt retry queue unavailable.');
      return false;
    }
  }

  RemoteMessage _mergePayloadIntoMessage(
    RemoteMessage message,
    Map<String, dynamic> payload,
  ) {
    final pushMessageId = message.data['push_message_id']?.toString();
    final messageInstanceId = message.data['message_instance_id']?.toString();
    final mergedData = Map<String, dynamic>.from(payload);
    if (pushMessageId != null && pushMessageId.isNotEmpty) {
      mergedData['push_message_id'] = pushMessageId;
    }
    if ((mergedData['message_instance_id'] == null ||
            mergedData['message_instance_id'].toString().isEmpty) &&
        messageInstanceId != null &&
        messageInstanceId.isNotEmpty) {
      mergedData['message_instance_id'] = messageInstanceId;
    }
    final map = message.toMap();
    map['data'] = mergedData;
    return RemoteMessage.fromMap(map);
  }

  Future<bool> _presentMessageData(
    MessageData messageData, {
    required String pushMessageId,
    String? messageInstanceId,
    String? legacyMessageId,
    required PushTransportClient client,
    required String deviceId,
    String? deliveryId,
    required String source,
  }) async {
    final presentationKey = _resolvePresentationKey(
      pushMessageId,
      messageInstanceId,
      legacyMessageId,
    );
    if (_shouldSkipPresentation(presentationKey)) {
      _log('[Push] Presentation skipped (dedupe) for $presentationKey.');
      return true;
    }
    if (!_markPresenting(presentationKey)) {
      _log('[Push] Presentation skipped (in-flight) for $presentationKey.');
      return true;
    }
    final gate = presentationGate;
    if (gate != null) {
      try {
        _log('[Push] Presentation gate wait start for $presentationKey.');
        await gate();
        _log('[Push] Presentation gate released for $presentationKey.');
      } catch (_) {
        // Ignore gating errors to avoid blocking delivery.
      }
    }
    try {
      if (source == 'background_delivery' &&
          await _deliveryQueue.wasTapHandled(pushMessageId, presentationKey)) {
        _clearPresenting(presentationKey);
        return true;
      }
    } catch (_) {
      _clearPresenting(presentationKey);
      return false;
    }
    if (_shouldSkipPresentation(presentationKey)) {
      _clearPresenting(presentationKey);
      return true;
    }
    final context = contextProvider?.call();
    if (context == null) {
      _clearPresenting(presentationKey);
      return false;
    }
    _log('[Push] Presenting message $presentationKey.');
    _markPresented(presentationKey);
    try {
      await presenter.present(
        messageData: messageData,
        deviceId: deviceId,
        reportAction:
            ({
              required String action,
              required int stepIndex,
              required StepData step,
              String? buttonKey,
              ButtonData? button,
              String? deviceId,
            }) {
              _log(
                '[Push] action report queued: action=$action step_index=$stepIndex'
                ' button_key=${buttonKey ?? '-'} message_id=${deliveryId ?? '-'}',
              );
              _emitPushEvent(
                PushEvent(
                  type: _resolveEventType(action),
                  pushId: pushMessageId,
                  appState: 'foreground',
                  source: source,
                  timestamp: DateTime.now().toUtc(),
                  messageInstanceId: deliveryId ?? messageInstanceId,
                  stepSlug: step.slug.isEmpty ? null : step.slug,
                  stepType: step.type.isEmpty ? null : step.type,
                  buttonKey: buttonKey,
                  actionType: button?.routeType.value?.name,
                  routeKey: button?.routeKey.value.isEmpty == true
                      ? null
                      : button?.routeKey.value,
                  metadata: {'step_slug': step.slug, 'step_type': step.type},
                ),
              );
              unawaited(
                client
                    .reportAction(
                      pushMessageId: pushMessageId,
                      action: action,
                      stepIndex: stepIndex,
                      buttonKey: buttonKey,
                      deviceId: deviceId,
                      messageId: deliveryId ?? messageInstanceId,
                      metadata: {
                        'step_slug': step.slug,
                        'step_type': step.type,
                        if ((deliveryId ?? messageInstanceId) != null)
                          'message_instance_id':
                              (deliveryId ?? messageInstanceId),
                      },
                    )
                    .catchError((_) {}),
              );
              return Future.value();
            },
      );
    } finally {
      _clearPresenting(presentationKey);
    }
    return true;
  }

  String _resolvePresentationKey(
    String pushMessageId,
    String? messageInstanceId,
    String? legacyMessageId,
  ) {
    if (messageInstanceId != null && messageInstanceId.isNotEmpty) {
      return messageInstanceId;
    }
    if (legacyMessageId != null && legacyMessageId.isNotEmpty) {
      return legacyMessageId;
    }
    return pushMessageId;
  }

  bool _shouldSkipPresentation(String presentationKey) {
    final lastPresented = _presentedPushIds[presentationKey];
    if (lastPresented == null) {
      return false;
    }
    return DateTime.now().difference(lastPresented) < _presentationDedupeWindow;
  }

  void _markPresented(String presentationKey) {
    _presentedPushIds[presentationKey] = DateTime.now();
    _cleanupPresentedIds();
  }

  void _cleanupPresentedIds() {
    final threshold = DateTime.now().subtract(_presentationDedupeWindow);
    _presentedPushIds.removeWhere((_, value) => value.isBefore(threshold));
  }

  bool _markPresenting(String presentationKey) {
    if (_presentingPushIds.contains(presentationKey)) {
      return false;
    }
    _presentingPushIds.add(presentationKey);
    return true;
  }

  void _clearPresenting(String presentationKey) {
    _presentingPushIds.remove(presentationKey);
  }

  String _resolveEventType(String action) {
    switch (action) {
      case 'opened':
        return 'opened';
      case 'step_viewed':
        return 'step_viewed';
      case 'dismissed':
        return 'dismissed';
      case 'clicked':
        return 'button_tap';
      case 'submit':
        return 'submit';
      case 'gate_blocked':
        return 'gate_blocked';
      case 'error':
        return 'error';
      default:
        return action;
    }
  }

  Future<void> dispose() async {
    await _tokenRefreshSubscription?.cancel();
    await _authSubscription?.cancel();
    await _messageController.close();
    await _pushEventController.close();
  }
}

class _PushMessagePayload {
  _PushMessagePayload({
    required this.messageData,
    required this.payload,
    this.expiresAt,
  });

  final MessageData messageData;
  final Map<String, dynamic> payload;
  final DateTime? expiresAt;
}
