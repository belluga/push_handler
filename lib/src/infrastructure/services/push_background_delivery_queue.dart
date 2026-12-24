import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class PushBackgroundDeliveryQueue {
  static const FlutterSecureStorage _storage = FlutterSecureStorage();
  static const String _queueKey = 'push_handler.delivery_queue';
  static const String _receiptKeyPrefix = 'push_handler.receipt.';

  Future<List<PushDeliveryQueueItem>> load() async {
    final raw = await _storage.read(key: _queueKey);
    if (raw == null || raw.isEmpty) return <PushDeliveryQueueItem>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <PushDeliveryQueueItem>[];
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(PushDeliveryQueueItem.fromMap)
          .toList();
    } catch (_) {
      return <PushDeliveryQueueItem>[];
    }
  }

  Future<void> save(List<PushDeliveryQueueItem> items) async {
    final encoded = jsonEncode(items.map((item) => item.toMap()).toList());
    await _storage.write(key: _queueKey, value: encoded);
  }

  Future<void> enqueue(PushDeliveryQueueItem item) async {
    await save([item]);
  }

  Future<void> removeByIds(List<String> ids) async {
    if (ids.isEmpty) return;
    final items = await load();
    final filtered = items
        .where((item) => !ids.contains(item.pushMessageId))
        .toList();
    await save(filtered);
  }

  Future<List<PushReceiptQueueItem>> loadReceipts() async {
    final values = await _storage.readAll();
    final items = <PushReceiptQueueItem>[];
    for (final entry in values.entries) {
      if (!entry.key.startsWith(_receiptKeyPrefix)) continue;
      try {
        final decoded = jsonDecode(entry.value);
        if (decoded is Map<String, dynamic>) {
          items.add(PushReceiptQueueItem.fromMap(decoded));
        }
      } catch (_) {
        await _storage.delete(key: entry.key);
      }
    }
    return items;
  }

  Future<void> enqueueReceipt(PushReceiptQueueItem item) async {
    final key = _receiptStorageKey(item.key);
    if (await _storage.read(key: key) != null) return;
    await _storage.write(key: key, value: jsonEncode(item.toMap()));
  }

  Future<void> removeReceipt(PushReceiptQueueItem item) async {
    await _storage.delete(key: _receiptStorageKey(item.key));
  }

  String _receiptStorageKey(String key) =>
      '$_receiptKeyPrefix${base64Url.encode(utf8.encode(key))}';
}

class PushDeliveryQueueItem {
  PushDeliveryQueueItem({
    required this.pushMessageId,
    required this.receivedAtIso,
    this.messageInstanceId,
    this.legacyMessageId,
    this.deliveryReported = false,
  });

  final String pushMessageId;
  final String receivedAtIso;
  final String? messageInstanceId;
  final String? legacyMessageId;
  final bool deliveryReported;

  factory PushDeliveryQueueItem.fromMap(Map<String, dynamic> map) {
    return PushDeliveryQueueItem(
      pushMessageId: map['push_message_id']?.toString() ?? '',
      receivedAtIso: map['received_at']?.toString() ?? '',
      messageInstanceId: map['message_instance_id']?.toString(),
      legacyMessageId: map['legacy_message_id']?.toString(),
      deliveryReported: map['delivery_reported'] == true,
    );
  }

  Map<String, dynamic> toMap() => {
    'push_message_id': pushMessageId,
    'received_at': receivedAtIso,
    'message_instance_id': messageInstanceId,
    'legacy_message_id': legacyMessageId,
    'delivery_reported': deliveryReported,
  };
}

class PushReceiptQueueItem {
  PushReceiptQueueItem({
    required this.pushMessageId,
    required this.action,
    required this.messageInstanceId,
    required this.legacyMessageId,
    required this.deviceId,
    required this.observedAtIso,
    this.individualDelivery = false,
  });

  final String pushMessageId;
  final String action;
  final String? messageInstanceId;
  final String? legacyMessageId;
  final String deviceId;
  final String observedAtIso;
  final bool individualDelivery;

  String? get receiptInstanceId =>
      individualDelivery ? messageInstanceId : null;

  String? get transportMessageId =>
      legacyMessageId ?? (individualDelivery ? null : messageInstanceId);

  bool get canQueue => individualDelivery || deviceId.isNotEmpty;

  factory PushReceiptQueueItem.fromMessage({
    required RemoteMessage message,
    required String pushMessageId,
    required String action,
    required String? deviceId,
    required DateTime observedAt,
  }) => PushReceiptQueueItem(
    pushMessageId: pushMessageId,
    action: action,
    messageInstanceId: message.data['message_instance_id']?.toString(),
    legacyMessageId: message.messageId,
    deviceId: deviceId ?? '',
    observedAtIso: observedAt.toUtc().toIso8601String(),
    individualDelivery:
        message.data['delivery_topology'] == 'individual_direct',
  );

  String get key {
    final messageReference =
        messageInstanceId != null && messageInstanceId!.isNotEmpty
        ? messageInstanceId
        : legacyMessageId ?? '';
    return '$pushMessageId|$messageReference|$deviceId|$action';
  }

  factory PushReceiptQueueItem.fromMap(Map<String, dynamic> map) =>
      PushReceiptQueueItem(
        pushMessageId: map['push_message_id']?.toString() ?? '',
        action: map['action']?.toString() ?? 'delivered',
        messageInstanceId: map['message_instance_id']?.toString(),
        legacyMessageId: map['legacy_message_id']?.toString(),
        deviceId: map['device_id']?.toString() ?? '',
        observedAtIso: map['observed_at']?.toString() ?? '',
        individualDelivery: map['individual_delivery'] == true,
      );

  Map<String, dynamic> toMap() => {
    'push_message_id': pushMessageId,
    'action': action,
    'message_instance_id': messageInstanceId,
    'legacy_message_id': legacyMessageId,
    'device_id': deviceId,
    'observed_at': observedAtIso,
    'individual_delivery': individualDelivery,
  };
}
