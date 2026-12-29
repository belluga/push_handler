import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:push_handler/push_handler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  PushTransportConfig buildTransportConfig() {
    return PushTransportConfig(
      baseUrl: 'https://example.com',
      tokenProvider: () async => 'token',
      deviceIdProvider: () async => 'device-id',
    );
  }

  Map<String, dynamic> buildPayload({DateTime? expiresAt}) {
    return {
      'ok': true,
      if (expiresAt != null) 'expires_at': expiresAt.toIso8601String(),
      'payload': {
        'title': 'Hello',
        'body': 'Body',
        'closeBehavior': 'after_action',
        'layoutType': 'fullScreen',
        'backgroundColor': '#FFFFFF',
        'onClickLayoutType': 'fullScreen',
        'image': {
          'path': 'https://example.com/hero.png',
          'width': 100,
          'height': 100,
        },
        'steps': [],
        'buttons': [],
      },
    };
  }

  for (final duplicate in ['none', 'live', 'queued']) {
    test(
      'native storage fallback retains the individual receipt, duplicate=$duplicate',
      () async {
        var rejectReceiptWrite = true;
        mockSecureStorage(
          beforeWrite: (key, _) async {
            if (rejectReceiptWrite && key.startsWith('push_handler.receipt.')) {
              throw PlatformException(code: 'receipt_store_unavailable');
            }
          },
        );
        const instanceId = '71e13c57-c57d-4b39-93a2-34fe5d168b3b';
        const message = RemoteMessage(
          data: {
            'push_message_id': 'fallback-direct',
            'message_instance_id': instanceId,
            'delivery_topology': 'individual_direct',
          },
        );
        await pushHandlerBackgroundEntryPoint(message);
        final queue = PushBackgroundDeliveryQueue();
        final observedAt = DateTime.parse(
          (await queue.load()).single.receivedAtIso,
        );
        expect(await queue.loadReceipts(), isEmpty);
        rejectReceiptWrite = false;

        final client = FakePushTransportClient(fetchResponse: null);
        final repository = PushHandlerRepositoryDefault(
          transportConfig: buildTransportConfig(),
          contextProvider: null,
          navigationResolver: null,
          onBackgroundMessage: (_) async {},
          transportClientOverride: client,
          enableFirebaseMessaging: false,
        );
        if (duplicate == 'live') {
          await repository.handleMessageForTesting(message);
        } else if (duplicate == 'queued') {
          await queue.enqueueReceipt(
            PushReceiptQueueItem.fromMessage(
              message: message,
              pushMessageId: 'fallback-direct',
              action: 'delivered',
              deviceId: 'device-id',
              observedAt: observedAt.add(const Duration(seconds: 1)),
            ),
          );
        }
        await repository.flushBackgroundQueue();
        await repository.flushBackgroundQueue();

        expect(client.actions, hasLength(1));
        expect(client.actions.single['action'], 'delivered');
        expect(client.actions.single['message_instance_id'], instanceId);
        expect(client.actions.single['observed_at'], observedAt);
      },
    );
  }

  test(
    'overlapping writes preserve the first observed individual arrival',
    () async {
      final laterWriting = Completer<void>();
      final earlierWritten = Completer<void>();
      mockSecureStorage(
        beforeWrite: (_, value) async {
          if (value.contains('23:59:57')) {
            await laterWriting.future;
          } else {
            laterWriting.complete();
            await earlierWritten.future;
          }
        },
        afterWrite: (_, value) {
          if (value.contains('23:59:57')) earlierWritten.complete();
        },
      );
      PushReceiptQueueItem observation(String time) => PushReceiptQueueItem(
        pushMessageId: 'overlapping-direct',
        action: 'delivered',
        messageInstanceId: '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
        legacyMessageId: null,
        deviceId: 'device-id',
        observedAtIso: time,
        individualDelivery: true,
      );
      final earlier = observation('2026-12-23T23:59:57.000Z');
      final later = observation('2026-12-23T23:59:59.000Z');
      final queue = PushBackgroundDeliveryQueue();
      await Future.wait([
        queue.enqueueReceipt(earlier),
        queue.enqueueReceipt(later),
      ]);

      expect(
        (await queue.loadReceipts()).first.observedAtIso,
        earlier.observedAtIso,
      );
    },
  );

  test(
    'a live duplicate reuses an earlier unbound queued observation',
    () async {
      final queue = FakePushBackgroundDeliveryQueue();
      const instanceId = '71e13c57-c57d-4b39-93a2-34fe5d168b3b';
      final earlier = DateTime.parse('2026-12-23T23:59:57.000Z');
      queue.receipts = [
        PushReceiptQueueItem(
          pushMessageId: 'repeat-direct',
          action: 'delivered',
          messageInstanceId: instanceId,
          legacyMessageId: null,
          deviceId: '',
          observedAtIso: earlier.toIso8601String(),
          individualDelivery: true,
        ),
      ];
      final client = FakePushTransportClient(fetchResponse: null);
      final repository = PushHandlerRepositoryDefault(
        transportConfig: buildTransportConfig(),
        contextProvider: null,
        navigationResolver: null,
        onBackgroundMessage: (_) async {},
        transportClientOverride: client,
        deliveryQueueOverride: queue,
        enableFirebaseMessaging: false,
      );

      await repository.handleMessageForTesting(
        const RemoteMessage(
          data: {
            'push_message_id': 'repeat-direct',
            'message_instance_id': instanceId,
            'delivery_topology': 'individual_direct',
          },
        ),
      );

      expect(client.actions.single['observed_at'], earlier);
      expect(client.actions.single['message_instance_id'], instanceId);
      expect(client.actions.single['device_id'], 'device-id');
      expect(queue.receipts, isEmpty);
    },
  );

  test(
    'two native arrivals survive missing transport and presentation data',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      final arrivals = {
        'first': '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
        'second': '9a2bd059-f2ba-4570-acbc-1e7773c1acea',
      };
      for (final arrival in arrivals.entries) {
        await pushHandlerBackgroundEntryPoint(
          RemoteMessage(
            data: {
              'push_message_id': arrival.key,
              'message_instance_id': arrival.value,
              'delivery_topology': 'individual_direct',
            },
          ),
        );
      }

      final queue = PushBackgroundDeliveryQueue();
      final observations = <String, DateTime>{
        for (final receipt in await queue.loadReceipts())
          receipt.pushMessageId: DateTime.parse(receipt.observedAtIso),
      };
      expect(observations.keys, unorderedEquals(arrivals.keys));

      final client = FakePushTransportClient(fetchResponse: null);
      final repository = PushHandlerRepositoryDefault(
        transportConfig: buildTransportConfig(),
        contextProvider: null,
        navigationResolver: null,
        onBackgroundMessage: (_) async {},
        transportClientOverride: client,
        enableFirebaseMessaging: false,
      );
      await repository.flushBackgroundQueue();
      await repository.flushBackgroundQueue();

      expect(
        client.actions,
        unorderedEquals([
          for (final arrival in arrivals.entries)
            {
              'push_message_id': arrival.key,
              'action': 'delivered',
              'step_index': 0,
              'message_instance_id': arrival.value,
              'message_id': null,
              'device_id': 'device-id',
              'observed_at': observations[arrival.key],
            },
        ]),
      );
      expect(await queue.loadReceipts(), isEmpty);
    },
  );

  testWidgets('a topic UUID keeps the legacy receipt protocol', (tester) async {
    final client = FakePushTransportClient(fetchResponse: null);
    final repository = PushHandlerRepositoryDefault(
      transportConfig: buildTransportConfig(),
      contextProvider: null,
      navigationResolver: null,
      onBackgroundMessage: (_) async {},
      transportClientOverride: client,
      deliveryQueueOverride: FakePushBackgroundDeliveryQueue(),
      enableFirebaseMessaging: false,
    );
    final message = RemoteMessage(
      data: {
        'push_message_id': 'topic-message',
        'message_instance_id': '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
        'delivery_topology': 'channel_topic',
      },
      messageId: 'fcm-topic-notification',
    );

    await repository.handleMessageForTesting(message);
    await repository.handleNotificationTapForTesting(message);

    expect(client.actions.map((action) => action['action']), [
      'delivered',
      'opened',
    ]);
    for (final action in client.actions) {
      expect(action['message_instance_id'], isNull);
      expect(action['message_id'], 'fcm-topic-notification');
    }
  });

  test(
    'a receipt stored before topology was captured keeps its queue identity',
    () {
      const instanceId = '71e13c57-c57d-4b39-93a2-34fe5d168b3b';
      final receipt = PushReceiptQueueItem.fromMap({
        'push_message_id': 'old-message',
        'message_instance_id': instanceId,
        'action': 'delivered',
        'device_id': 'device-id',
        'observed_at': '2026-12-23T23:59:57.000Z',
      });

      expect(receipt.key, 'old-message|$instanceId|device-id|delivered');
      expect(receipt.receiptInstanceId, isNull);
      expect(receipt.transportMessageId, instanceId);
    },
  );

  testWidgets('flush presents queued message and clears queue', (tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) {
            context = ctx;
            return const SizedBox();
          },
        ),
      ),
    );

    final queue = FakePushBackgroundDeliveryQueue();
    await queue.save([
      PushDeliveryQueueItem(
        pushMessageId: 'msg-1',
        receivedAtIso: DateTime.now().toIso8601String(),
      ),
    ]);
    final client = FakePushTransportClient(fetchResponse: buildPayload());
    final presenter = FakePushMessagePresenter();

    final repository = PushHandlerRepositoryDefault(
      transportConfig: buildTransportConfig(),
      contextProvider: () => context,
      navigationResolver: null,
      onBackgroundMessage: (_) async {},
      transportClientOverride: client,
      deliveryQueueOverride: queue,
      presenterOverride: presenter,
      enableFirebaseMessaging: false,
    );

    await repository.flushBackgroundQueue();

    expect(presenter.presented.length, 1);
    expect(queue.items, isEmpty);
    expect(
      client.actions.where((action) => action['action'] == 'delivered').length,
      1,
    );
  });

  testWidgets('expired queued message is dropped', (tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) {
            context = ctx;
            return const SizedBox();
          },
        ),
      ),
    );

    final queue = FakePushBackgroundDeliveryQueue();
    await queue.save([
      PushDeliveryQueueItem(
        pushMessageId: 'msg-2',
        receivedAtIso: DateTime.now().toIso8601String(),
      ),
    ]);
    final client = FakePushTransportClient(
      fetchResponse: buildPayload(
        expiresAt: DateTime.now().subtract(const Duration(minutes: 5)),
      ),
    );
    final presenter = FakePushMessagePresenter();

    final repository = PushHandlerRepositoryDefault(
      transportConfig: buildTransportConfig(),
      contextProvider: () => context,
      navigationResolver: null,
      onBackgroundMessage: (_) async {},
      transportClientOverride: client,
      deliveryQueueOverride: queue,
      presenterOverride: presenter,
      enableFirebaseMessaging: false,
    );

    await repository.flushBackgroundQueue();

    expect(presenter.presented, isEmpty);
    expect(queue.items, isEmpty);
    expect(client.actions, isEmpty);
  });

  testWidgets('delivery reported once when already flagged', (tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) {
            context = ctx;
            return const SizedBox();
          },
        ),
      ),
    );

    final queue = FakePushBackgroundDeliveryQueue();
    await queue.save([
      PushDeliveryQueueItem(
        pushMessageId: 'msg-3',
        receivedAtIso: DateTime.now().toIso8601String(),
        deliveryReported: true,
      ),
    ]);
    final client = FakePushTransportClient(fetchResponse: buildPayload());
    final presenter = FakePushMessagePresenter();

    final repository = PushHandlerRepositoryDefault(
      transportConfig: buildTransportConfig(),
      contextProvider: () => context,
      navigationResolver: null,
      onBackgroundMessage: (_) async {},
      transportClientOverride: client,
      deliveryQueueOverride: queue,
      presenterOverride: presenter,
      enableFirebaseMessaging: false,
    );

    await repository.flushBackgroundQueue();

    expect(presenter.presented.length, 1);
    expect(queue.items, isEmpty);
    expect(client.actions, isEmpty);
  });

  testWidgets('presentation failure keeps queue entry', (tester) async {
    final queue = FakePushBackgroundDeliveryQueue();
    await queue.save([
      PushDeliveryQueueItem(
        pushMessageId: 'msg-4',
        receivedAtIso: DateTime.now().toIso8601String(),
      ),
    ]);
    final client = FakePushTransportClient(fetchResponse: buildPayload());
    final presenter = FakePushMessagePresenter();

    final repository = PushHandlerRepositoryDefault(
      transportConfig: buildTransportConfig(),
      contextProvider: () => null,
      navigationResolver: null,
      onBackgroundMessage: (_) async {},
      transportClientOverride: client,
      deliveryQueueOverride: queue,
      presenterOverride: presenter,
      enableFirebaseMessaging: false,
    );

    await repository.flushBackgroundQueue();

    expect(presenter.presented, isEmpty);
    expect(queue.items.length, 1);
    expect(queue.items.first.deliveryReported, isTrue);
  });

  testWidgets('foreground presentation clears queued entry', (tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) {
            context = ctx;
            return const SizedBox();
          },
        ),
      ),
    );

    final queue = FakePushBackgroundDeliveryQueue();
    await queue.save([
      PushDeliveryQueueItem(
        pushMessageId: 'msg-5',
        receivedAtIso: DateTime.now().toIso8601String(),
      ),
    ]);
    final client = FakePushTransportClient(fetchResponse: buildPayload());
    final presenter = FakePushMessagePresenter();

    final repository = PushHandlerRepositoryDefault(
      transportConfig: buildTransportConfig(),
      contextProvider: () => context,
      navigationResolver: null,
      onBackgroundMessage: (_) async {},
      transportClientOverride: client,
      deliveryQueueOverride: queue,
      presenterOverride: presenter,
      enableFirebaseMessaging: false,
    );

    final message = RemoteMessage.fromMap({
      'data': {'push_message_id': 'msg-5', 'message_instance_id': 'instance-1'},
      'messageId': 'delivery-1',
    });
    await repository.handleMessageForTesting(message);

    expect(presenter.presented.length, 1);
    expect(queue.items, isEmpty);
    expect(client.actions.map((action) => action['action']), ['delivered']);
  });

  for (final background in [false, true]) {
    testWidgets(
      'distinct legacy FCM IDs each present, background=$background',
      (tester) async {
        late BuildContext context;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (value) {
                context = value;
                return const SizedBox();
              },
            ),
          ),
        );
        var rejectReceiptWrite = background;
        mockSecureStorage(
          beforeWrite: (key, _) async {
            if (rejectReceiptWrite && key.startsWith('push_handler.receipt.')) {
              throw PlatformException(code: 'receipt_store_unavailable');
            }
          },
        );
        final client = FakePushTransportClient(fetchResponse: buildPayload());
        final presenter = FakePushMessagePresenter();
        final repository = PushHandlerRepositoryDefault(
          transportConfig: buildTransportConfig(),
          contextProvider: () => context,
          navigationResolver: null,
          onBackgroundMessage: (_) async {},
          transportClientOverride: client,
          presenterOverride: presenter,
          enableFirebaseMessaging: false,
        );
        for (final id in ['fcm-first', 'fcm-first', 'fcm-second']) {
          final message = RemoteMessage(
            messageId: id,
            data: {'push_message_id': 'same-push'},
          );
          if (background) {
            await pushHandlerBackgroundEntryPoint(message);
          } else {
            await repository.handleMessageForTesting(message);
          }
        }
        if (background) {
          rejectReceiptWrite = false;
          await repository.flushBackgroundQueue();
          expect(client.actions.map((action) => action['message_id']), [
            'fcm-first',
            'fcm-second',
          ]);
        }
        expect(presenter.presented, hasLength(2));
      },
    );
  }

  testWidgets(
    'an overlapping flush cannot restore a host-handled presentation',
    (tester) async {
      mockSecureStorage(beforeWrite: (_, _) async {});
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (value) {
              context = value;
              return const SizedBox();
            },
          ),
        ),
      );
      final queue = PushBackgroundDeliveryQueue();
      final arrivedAt = DateTime.utc(2026, 12, 23);
      await queue.enqueue(
        PushDeliveryQueueItem(
          pushMessageId: 'invite',
          receivedAtIso: arrivedAt.toIso8601String(),
          deliveryReported: true,
        ),
      );
      final enteredGate = Completer<void>();
      final releaseGate = Completer<void>();
      final presenter = FakePushMessagePresenter();
      final repository = PushHandlerRepositoryDefault(
        transportConfig: buildTransportConfig(),
        contextProvider: () => context,
        navigationResolver: null,
        onBackgroundMessage: (_) async {},
        transportClientOverride: FakePushTransportClient(
          fetchResponse: buildPayload(),
        ),
        deliveryQueueOverride: queue,
        presenterOverride: presenter,
        enableFirebaseMessaging: false,
        hostOwnsNotificationTap: true,
        presentationGate: () async {
          if (!enteredGate.isCompleted) enteredGate.complete();
          await releaseGate.future;
        },
      );
      final draining = repository.flushBackgroundQueue();
      await enteredGate.future;
      await queue.enqueue(
        PushDeliveryQueueItem(
          pushMessageId: 'invite',
          receivedAtIso: arrivedAt.toIso8601String(),
          legacyMessageId: 'another-fcm-id',
          deliveryReported: true,
        ),
      );
      repository.handleNotificationTap(
        const RemoteMessage(
          messageId: 'opened-fcm-id',
          data: {'push_message_id': 'invite'},
        ),
        presentMessage: false,
      );
      await tester.pump();
      releaseGate.complete();
      await draining;
      expect(presenter.presented, isEmpty);
      expect((await queue.load()).single.legacyMessageId, 'another-fcm-id');
      await repository.flushBackgroundQueue();
      expect(presenter.presented, hasLength(1));
      expect(await queue.load(), isEmpty);
    },
  );

  testWidgets('a late background arrival is suppressed after a restart', (
    tester,
  ) async {
    mockSecureStorage(beforeWrite: (_, _) async {});
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (value) {
            context = value;
            return const SizedBox();
          },
        ),
      ),
    );
    final presenter = FakePushMessagePresenter();
    final queue = PushBackgroundDeliveryQueue();
    PushHandlerRepositoryDefault createRepository() =>
        PushHandlerRepositoryDefault(
          transportConfig: buildTransportConfig(),
          contextProvider: () => context,
          navigationResolver: null,
          onBackgroundMessage: (_) async {},
          transportClientOverride: FakePushTransportClient(
            fetchResponse: buildPayload(),
          ),
          deliveryQueueOverride: queue,
          presenterOverride: presenter,
          enableFirebaseMessaging: false,
          hostOwnsNotificationTap: true,
        );

    const message = RemoteMessage(
      messageId: 'late-fcm',
      data: {'push_message_id': 'invite'},
    );
    createRepository().handleNotificationTap(message, presentMessage: false);
    await tester.pump();
    await pushHandlerBackgroundEntryPoint(message);
    expect((await queue.load()).single.legacyMessageId, 'late-fcm');
    await createRepository().flushBackgroundQueue();
    expect(presenter.presented, isEmpty);
    expect(await queue.load(), isEmpty);
  });

  testWidgets('host owned tap reports opened once without package presentation', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (value) {
            context = value;
            return const SizedBox();
          },
        ),
      ),
    );
    final queue = FakePushBackgroundDeliveryQueue();
    await queue.save([
      PushDeliveryQueueItem(
        pushMessageId: 'msg-tap',
        receivedAtIso: '2026-12-23T23:59:57.000Z',
        messageInstanceId: '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
        individualDelivery: true,
      ),
    ]);
    final client = FakePushTransportClient(fetchResponse: buildPayload());
    final presenter = FakePushMessagePresenter();
    final reportGate = Completer<void>();
    final reportStarted = Completer<void>();
    client.reportGate = reportGate;
    client.onReportStarted = () {
      if (!reportStarted.isCompleted) reportStarted.complete();
    };
    final observedAt = DateTime.parse('2026-12-23T23:59:57.000Z');
    DateTime? openedEventAt;
    final repository = PushHandlerRepositoryDefault(
      transportConfig: buildTransportConfig(),
      contextProvider: () => context,
      navigationResolver: null,
      onBackgroundMessage: (_) async {},
      transportClientOverride: client,
      deliveryQueueOverride: queue,
      presenterOverride: presenter,
      enableFirebaseMessaging: false,
      hostOwnsNotificationTap: true,
      onPushEvent: (event) {
        if (event.type == 'opened') openedEventAt = event.timestamp;
      },
    );
    final message = RemoteMessage.fromMap({
      'data': {
        'push_message_id': 'msg-tap',
        'message_instance_id': '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
        'delivery_topology': 'individual_direct',
      },
    });

    repository.handleNotificationTap(
      message,
      observedAt: observedAt,
      presentMessage: false,
    );
    await reportStarted.future.timeout(const Duration(seconds: 2));
    try {
      expect(presenter.presented, isEmpty);
      expect(client.actions.map((action) => action['action']), ['opened']);
      expect(
        client.actions.single['message_instance_id'],
        '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
      );
      expect(client.actions.single['device_id'], 'device-id');
      expect(client.actions.single['observed_at'], observedAt);
      expect(openedEventAt, observedAt);
    } finally {
      reportGate.complete();
    }
    await tester.pump();
    await repository.flushBackgroundQueue();
    expect(client.actions.map((action) => action['action']), [
      'opened',
      'delivered',
    ]);
    expect(client.actions.last['observed_at'], observedAt);
    expect(
      presenter.presented,
      isEmpty,
      reason:
          'The package must not present a queued invite whose tap the host handled.',
    );
  });

  testWidgets(
    'standalone mode still presents after the tap and reports only opened',
    (tester) async {
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) {
              context = ctx;
              return const SizedBox();
            },
          ),
        ),
      );
      final queue = FakePushBackgroundDeliveryQueue();
      final client = FakePushTransportClient(fetchResponse: buildPayload());
      final presenter = FakePushMessagePresenter();
      final repository = PushHandlerRepositoryDefault(
        transportConfig: buildTransportConfig(),
        contextProvider: () => context,
        navigationResolver: null,
        onBackgroundMessage: (_) async {},
        transportClientOverride: client,
        deliveryQueueOverride: queue,
        presenterOverride: presenter,
        enableFirebaseMessaging: false,
      );
      final message = RemoteMessage.fromMap({
        'data': {
          'push_message_id': 'msg-standalone-tap',
          'message_instance_id': '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
          'delivery_topology': 'individual_direct',
        },
      });

      await repository.handleNotificationTapForTesting(message);

      expect(presenter.presented.length, 1);
      expect(client.actions.map((action) => action['action']), ['opened']);
    },
  );

  testWidgets(
    'host tap before transport bootstrap persists opened without waiting',
    (tester) async {
      final queue = FakePushBackgroundDeliveryQueue();
      final repository = PushHandlerRepositoryDefault(
        transportConfig: buildTransportConfig(),
        contextProvider: null,
        navigationResolver: null,
        onBackgroundMessage: (_) async {},
        deliveryQueueOverride: queue,
        enableFirebaseMessaging: false,
        hostOwnsNotificationTap: true,
      );
      final observedAt = DateTime.parse('2026-12-23T23:59:57.000Z');
      final message = RemoteMessage.fromMap({
        'data': {
          'push_message_id': 'msg-cold-tap',
          'message_instance_id': '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
          'delivery_topology': 'individual_direct',
        },
        'messageId': 'fcm-cold-tap',
      });

      repository.handleNotificationTap(
        message,
        observedAt: observedAt,
        presentMessage: false,
      );
      await tester.pump();

      expect(queue.receipts, hasLength(1));
      expect(queue.receipts.single.action, 'opened');
      expect(queue.receipts.single.legacyMessageId, 'fcm-cold-tap');
      expect(queue.receipts.single.observedAtIso, observedAt.toIso8601String());
    },
  );

  testWidgets(
    'host tap preserves generic package presentation when requested',
    (tester) async {
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) {
              context = ctx;
              return const SizedBox();
            },
          ),
        ),
      );
      final queue = FakePushBackgroundDeliveryQueue();
      final client = FakePushTransportClient(fetchResponse: buildPayload());
      final presenter = FakePushMessagePresenter();
      final repository = PushHandlerRepositoryDefault(
        transportConfig: buildTransportConfig(),
        contextProvider: () => context,
        navigationResolver: null,
        onBackgroundMessage: (_) async {},
        transportClientOverride: client,
        deliveryQueueOverride: queue,
        presenterOverride: presenter,
        enableFirebaseMessaging: false,
        hostOwnsNotificationTap: true,
      );
      final message = RemoteMessage.fromMap({
        'data': {
          'push_message_id': 'msg-host-generic',
          'message_instance_id': '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
          'delivery_topology': 'individual_direct',
        },
      });

      repository.handleNotificationTap(message);
      await tester.pump();

      expect(client.actions.map((action) => action['action']), ['opened']);
      expect(presenter.presented, hasLength(1));
    },
  );

  testWidgets('failed arrival report replays with its callback timestamp', (
    tester,
  ) async {
    final queue = FakePushBackgroundDeliveryQueue();
    final client = FakePushTransportClient(fetchResponse: buildPayload())
      ..failReports = true;
    DateTime? deliveredEventAt;
    final repository = PushHandlerRepositoryDefault(
      transportConfig: buildTransportConfig(),
      contextProvider: null,
      navigationResolver: null,
      onBackgroundMessage: (_) async {},
      transportClientOverride: client,
      deliveryQueueOverride: queue,
      enableFirebaseMessaging: false,
      onPushEvent: (event) {
        if (event.type == 'delivered') deliveredEventAt = event.timestamp;
      },
    );
    final message = RemoteMessage.fromMap({
      'data': {
        'push_message_id': 'msg-arrival-retry',
        'message_instance_id': '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
        'delivery_topology': 'individual_direct',
      },
    });

    await repository.handleMessageForTesting(message);
    expect(queue.receipts, hasLength(1));
    final observedAtIso = queue.receipts.single.observedAtIso;
    client.failReports = false;

    await repository.flushBackgroundQueue();

    expect(client.actions.single['action'], 'delivered');
    expect(client.actions.single['observed_at'], DateTime.parse(observedAtIso));
    expect(client.actions.single['observed_at'], deliveredEventAt);
    expect(queue.receipts, isEmpty);
  });

  testWidgets(
    'background callback queues only delivered with its original timestamp',
    (tester) async {
      final queue = FakePushBackgroundDeliveryQueue();
      final client = FakePushTransportClient(fetchResponse: null)
        ..failReports = true;
      DateTime? deliveredEventAt;
      final repository = PushHandlerRepositoryDefault(
        transportConfig: buildTransportConfig(),
        contextProvider: null,
        navigationResolver: null,
        onBackgroundMessage: (_) async {},
        transportClientOverride: client,
        deliveryQueueOverride: queue,
        enableFirebaseMessaging: false,
        onPushEvent: (event) {
          if (event.type == 'delivered') deliveredEventAt = event.timestamp;
        },
      );
      final message = RemoteMessage.fromMap({
        'data': {
          'push_message_id': 'msg-background-arrival',
          'message_instance_id': '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
          'delivery_topology': 'individual_direct',
        },
        'messageId': 'fcm-background-message',
      });

      await repository.handleBackgroundMessageForTesting(message);

      expect(queue.receipts, hasLength(1));
      expect(queue.receipts.single.action, 'delivered');
      expect(queue.receipts.single.legacyMessageId, 'fcm-background-message');
      expect(
        DateTime.parse(queue.receipts.single.observedAtIso),
        deliveredEventAt,
      );
      expect(client.actions, isEmpty);
    },
  );

  testWidgets(
    'receipt replay keeps separate actions and original observation times',
    (tester) async {
      final queue = FakePushBackgroundDeliveryQueue();
      queue.receipts = [
        PushReceiptQueueItem(
          pushMessageId: 'msg-receipts',
          action: 'delivered',
          messageInstanceId: '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
          legacyMessageId: null,
          deviceId: 'device-id',
          observedAtIso: '2026-12-23T23:59:57.000Z',
          individualDelivery: true,
        ),
        PushReceiptQueueItem(
          pushMessageId: 'msg-receipts',
          action: 'opened',
          messageInstanceId: '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
          legacyMessageId: null,
          deviceId: 'device-id',
          observedAtIso: '2026-12-24T00:01:03.000Z',
          individualDelivery: true,
        ),
      ];
      final client = FakePushTransportClient(fetchResponse: null);
      final repository = PushHandlerRepositoryDefault(
        transportConfig: buildTransportConfig(),
        contextProvider: null,
        navigationResolver: null,
        onBackgroundMessage: (_) async {},
        transportClientOverride: client,
        deliveryQueueOverride: queue,
        enableFirebaseMessaging: false,
      );

      await repository.flushBackgroundQueue();

      expect(client.actions.map((action) => action['action']), [
        'delivered',
        'opened',
      ]);
      expect(
        client.actions.map(
          (action) => (action['observed_at'] as DateTime).toIso8601String(),
        ),
        ['2026-12-23T23:59:57.000Z', '2026-12-24T00:01:03.000Z'],
      );
      expect(queue.receipts, isEmpty);
    },
  );

  testWidgets(
    'a flush requested during recovery picks up the newly queued receipt',
    (tester) async {
      final queue = FakePushBackgroundDeliveryQueue();
      final delivered = PushReceiptQueueItem(
        pushMessageId: 'msg-racing-receipts',
        action: 'delivered',
        messageInstanceId: '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
        legacyMessageId: null,
        deviceId: 'device-id',
        observedAtIso: '2026-12-23T23:59:57.000Z',
      );
      final opened = PushReceiptQueueItem(
        pushMessageId: 'msg-racing-receipts',
        action: 'opened',
        messageInstanceId: '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
        legacyMessageId: null,
        deviceId: 'device-id',
        observedAtIso: '2026-12-24T00:01:03.000Z',
      );
      queue.receipts = [delivered];
      Future<void>? requestedFlush;
      late final PushHandlerRepositoryDefault repository;
      final client = FakePushTransportClient(fetchResponse: null)
        ..onAction = (action) async {
          if (action['action'] == 'delivered') {
            await queue.enqueueReceipt(opened);
            requestedFlush = repository.flushBackgroundQueue();
          }
        };
      repository = PushHandlerRepositoryDefault(
        transportConfig: buildTransportConfig(),
        contextProvider: null,
        navigationResolver: null,
        onBackgroundMessage: (_) async {},
        transportClientOverride: client,
        deliveryQueueOverride: queue,
        enableFirebaseMessaging: false,
      );

      await repository.flushBackgroundQueue();

      expect(requestedFlush, isNotNull);
      await requestedFlush;

      expect(client.actions.map((action) => action['action']), [
        'delivered',
        'opened',
      ]);
      expect(queue.receipts, isEmpty);
    },
  );

  testWidgets('dedupe prefers message_instance_id when available', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) {
            context = ctx;
            return const SizedBox();
          },
        ),
      ),
    );

    final queue = FakePushBackgroundDeliveryQueue();
    final client = FakePushTransportClient(fetchResponse: buildPayload());
    final presenter = FakePushMessagePresenter();

    final repository = PushHandlerRepositoryDefault(
      transportConfig: buildTransportConfig(),
      contextProvider: () => context,
      navigationResolver: null,
      onBackgroundMessage: (_) async {},
      transportClientOverride: client,
      deliveryQueueOverride: queue,
      presenterOverride: presenter,
      enableFirebaseMessaging: false,
    );

    final first = RemoteMessage.fromMap({
      'data': {
        'push_message_id': 'msg-6',
        'message_instance_id': 'instance-dup',
      },
      'messageId': 'delivery-1',
    });
    await repository.handleMessageForTesting(first);

    final second = RemoteMessage.fromMap({
      'data': {
        'push_message_id': 'msg-7',
        'message_instance_id': 'instance-dup',
      },
      'messageId': 'delivery-2',
    });
    await repository.handleMessageForTesting(second);

    expect(presenter.presented.length, 1);
  });
}

void mockSecureStorage({
  required Future<void> Function(String key, String value) beforeWrite,
  void Function(String key, String value)? afterWrite,
}) {
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final values = <String, String>{};
  messenger.setMockMethodCallHandler(channel, (call) async {
    final arguments = call.arguments as Map;
    switch (call.method) {
      case 'read':
        return values[arguments['key']];
      case 'readAll':
        return Map.of(values);
      case 'write':
        final key = arguments['key'] as String;
        final value = arguments['value'] as String;
        await beforeWrite(key, value);
        values[key] = value;
        afterWrite?.call(key, value);
        return null;
      case 'delete':
        values.remove(arguments['key']);
        return null;
    }
    throw MissingPluginException(call.method);
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

class FakePushTransportClient extends PushTransportClient {
  FakePushTransportClient({required this.fetchResponse})
    : super(
        PushTransportConfig(
          baseUrl: 'https://example.com',
          tokenProvider: () async => 'token',
          deviceIdProvider: () async => 'device-id',
        ),
      );

  Map<String, dynamic>? fetchResponse;
  final List<Map<String, dynamic>> actions = [];
  bool failReports = false;
  Completer<void>? reportGate;
  void Function()? onReportStarted;
  Future<void> Function(Map<String, dynamic>)? onAction;

  @override
  Future<Map<String, dynamic>?> fetchMessagePayload({
    required String pushMessageId,
    String? tokenOverride,
  }) async {
    return fetchResponse;
  }

  @override
  Future<void> reportAction({
    required String pushMessageId,
    required String action,
    required int stepIndex,
    String? buttonKey,
    String? deviceId,
    Map<String, dynamic>? metadata,
    String? idempotencyKey,
    String? messageId,
    String? messageInstanceId,
    DateTime? observedAt,
    String? tokenOverride,
  }) async {
    if (failReports) throw StateError('simulated receipt transport failure');
    actions.add({
      'push_message_id': pushMessageId,
      'action': action,
      'step_index': stepIndex,
      'message_instance_id': messageInstanceId,
      'message_id': messageId,
      'device_id': deviceId,
      'observed_at': observedAt,
    });
    onReportStarted?.call();
    await reportGate?.future;
    await onAction?.call(actions.last);
  }

  @override
  Future<void> registerDevice({
    required String deviceId,
    required String platform,
    required String pushToken,
    String? tokenOverride,
  }) async {}
}

class FakePushMessagePresenter extends PushMessagePresenter {
  FakePushMessagePresenter() : super(contextProvider: () => null);

  final List<MessageData> presented = [];

  @override
  Future<void> present({
    required MessageData messageData,
    required PushActionReporter reportAction,
    String? deviceId,
  }) async {
    presented.add(messageData);
  }
}

class FakePushBackgroundDeliveryQueue extends PushBackgroundDeliveryQueue {
  List<PushDeliveryQueueItem> items = [];
  List<PushReceiptQueueItem> receipts = [];

  @override
  Future<List<PushDeliveryQueueItem>> load() async => List.of(items);

  @override
  Future<void> save(List<PushDeliveryQueueItem> items) async {
    this.items = List.of(items);
  }

  @override
  Future<void> enqueue(PushDeliveryQueueItem item) async {
    items = [
      for (final existing in items)
        if (existing.pushMessageId != item.pushMessageId) existing,
      item,
    ];
  }

  @override
  Future<void> removeByIds(List<String> ids) async {
    if (ids.isEmpty) return;
    items = items.where((item) => !ids.contains(item.pushMessageId)).toList();
  }

  @override
  Future<void> remove(PushDeliveryQueueItem item) async {
    items.remove(item);
  }

  @override
  Future<void> markDeliveryReported(PushDeliveryQueueItem item) async {
    final index = items.indexOf(item);
    if (index != -1) items[index] = item.withDeliveryReported();
  }

  final handledTaps = <(String, String)>{};

  @override
  Future<void> recordHandledTap(
    String pushMessageId,
    String presentationKey,
  ) async {
    handledTaps.add((pushMessageId, presentationKey));
  }

  @override
  Future<bool> wasTapHandled(
    String pushMessageId,
    String presentationKey,
  ) async => handledTaps.contains((pushMessageId, presentationKey));

  @override
  Future<List<PushReceiptQueueItem>> loadReceipts() async => List.of(receipts);

  @override
  Future<void> enqueueReceipt(PushReceiptQueueItem item) async {
    if (receipts.any((existing) => existing.key == item.key)) return;
    receipts = [...receipts, item];
  }

  @override
  Future<void> removeReceipt(PushReceiptQueueItem item) async {
    receipts = receipts.where((existing) => existing.key != item.key).toList();
  }
}
