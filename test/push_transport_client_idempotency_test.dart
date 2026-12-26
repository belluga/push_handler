import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:push_handler/src/infrastructure/services/push_transport_client.dart';
import 'package:push_handler/src/infrastructure/services/push_transport_config.dart';

void main() {
  PushTransportClient buildClient() => PushTransportClient(
    const PushTransportConfig(baseUrl: 'https://example.com'),
  );

  test('buildIdempotencyKey uses messageId when provided', () {
    final client = buildClient();

    final key = client.buildIdempotencyKey(
      pushMessageId: 'push-1',
      messageId: 'msg-1',
      action: 'clicked',
      stepIndex: 0,
      buttonKey: 'cta',
      deviceId: 'device-1',
    );

    expect(key, 'action:msg-1:clicked:0:cta:device-1');
  });

  test('buildIdempotencyKey includes button key when present', () {
    final client = buildClient();

    final first = client.buildIdempotencyKey(
      pushMessageId: 'push-1',
      action: 'clicked',
      stepIndex: 0,
      buttonKey: 'primary',
      deviceId: 'device-1',
    );
    final second = client.buildIdempotencyKey(
      pushMessageId: 'push-1',
      action: 'clicked',
      stepIndex: 0,
      buttonKey: 'secondary',
      deviceId: 'device-1',
    );

    expect(first, isNot(second));
  });

  test('buildIdempotencyKey falls back to none button key', () {
    final client = buildClient();

    final key = client.buildIdempotencyKey(
      pushMessageId: 'push-1',
      action: 'opened',
      stepIndex: 2,
      deviceId: 'device-1',
    );

    expect(key, 'action:push-1:opened:2:none:device-1');
  });

  test('buildIdempotencyKey falls back to unknown deviceId', () {
    final client = buildClient();

    final key = client.buildIdempotencyKey(
      pushMessageId: 'push-1',
      action: 'dismissed',
      stepIndex: 1,
      buttonKey: '',
      deviceId: '',
    );

    expect(key, 'action:push-1:dismissed:1:none:unknown');
  });

  test(
    'valid instance receipt sends only the observed receipt contract',
    () async {
      final dio = Dio();
      RequestOptions? sent;
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            sent = options;
            handler.resolve(Response<void>(requestOptions: options));
          },
        ),
      );
      final client = PushTransportClient(
        const PushTransportConfig(baseUrl: 'https://example.com'),
        dioOverride: dio,
      );
      final observedAt = DateTime.parse('2026-12-23T23:59:57.000Z');

      await client.reportDelivered(
        pushMessageId: 'push-1',
        messageInstanceId: '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
        deviceId: 'device-1',
        observedAt: observedAt,
      );

      expect(sent?.path, 'push/messages/push-1/actions');
      expect(sent?.data, {
        'action': 'delivered',
        'message_instance_id': '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
        'device_id': 'device-1',
        'observed_at': '2026-12-23T23:59:57.000Z',
      });
    },
  );

  test('non receipt interactions keep the legacy idempotency payload', () async {
    final dio = Dio();
    RequestOptions? sent;
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          sent = options;
          handler.resolve(Response<void>(requestOptions: options));
        },
      ),
    );
    final client = PushTransportClient(
      const PushTransportConfig(baseUrl: 'https://example.com'),
      dioOverride: dio,
    );

    await client.reportAction(
      pushMessageId: 'push-1',
      action: 'clicked',
      stepIndex: 2,
      deviceId: 'device-1',
      messageId: '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
      messageInstanceId: '71e13c57-c57d-4b39-93a2-34fe5d168b3b',
    );

    expect(sent?.data, {
      'action': 'clicked',
      'step_index': 2,
      'idempotency_key':
          'action:71e13c57-c57d-4b39-93a2-34fe5d168b3b:clicked:2:none:device-1',
      'device_id': 'device-1',
    });
  });
}
