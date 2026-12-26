import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class PushBackgroundDeliveryQueue {
  static const FlutterSecureStorage _storage = FlutterSecureStorage();
  static const String _queueKey = 'push_handler.delivery_queue';
  static const String _deliveryKeyPrefix = 'push_handler.delivery.';
  static const String _handledTapKeyPrefix = 'push_handler.handled_tap.';
  static const Duration _handledTapRetention = Duration(days: 30);
  static const String _receiptKeyPrefix = 'push_handler.receipt.';
  Future<void> _deliveryMutation = Future<void>.value();

  Future<List<PushDeliveryQueueItem>> load() async {
    final values = await _storage.readAll();
    final cutoff = DateTime.now().toUtc().subtract(_handledTapRetention);
    for (final entry in values.entries) {
      if (entry.key.startsWith(_handledTapKeyPrefix) &&
          (DateTime.tryParse(entry.value)?.isBefore(cutoff) ?? true)) {
        await _storage.delete(key: entry.key);
      }
    }
    return [
      ..._decodeLegacyQueue(values[_queueKey]),
      for (final entry in values.entries)
        if (entry.key.startsWith(_deliveryKeyPrefix))
          if (_decodeDelivery(entry.value) case final item?) item,
    ]..sort((a, b) => a.receivedAtIso.compareTo(b.receivedAtIso));
  }

  List<PushDeliveryQueueItem> _decodeLegacyQueue(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(PushDeliveryQueueItem.fromMap)
          .toList();
    } catch (_) {
      return [];
    }
  }

  PushDeliveryQueueItem? _decodeDelivery(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic>
          ? PushDeliveryQueueItem.fromMap(decoded)
          : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> save(List<PushDeliveryQueueItem> items) async {
    for (final item in await load()) {
      await remove(item);
    }
    for (final item in items) {
      await enqueue(item);
    }
  }

  Future<void> enqueue(PushDeliveryQueueItem item) => _storage.write(
    key: _deliveryStorageKey(item),
    value: jsonEncode(item.toMap()),
  );

  Future<void> removeByIds(List<String> ids) async {
    if (ids.isEmpty) return;
    for (final item in await load()) {
      if (ids.contains(item.pushMessageId)) await remove(item);
    }
  }

  Future<void> remove(PushDeliveryQueueItem item) =>
      _updateDelivery(item, null);

  Future<void> markDeliveryReported(PushDeliveryQueueItem item) =>
      _updateDelivery(item, item.withDeliveryReported());

  Future<void> _updateDelivery(
    PushDeliveryQueueItem item,
    PushDeliveryQueueItem? replacement,
  ) {
    final key = _deliveryStorageKey(item);
    final operation = _deliveryMutation.then((_) async {
      if (replacement == null) {
        await _storage.delete(key: key);
      } else if (await _storage.read(key: key) != null) {
        await _storage.write(key: key, value: jsonEncode(replacement.toMap()));
      }

      final legacy = _decodeLegacyQueue(await _storage.read(key: _queueKey));
      if (!legacy.any((entry) => _deliveryStorageKey(entry) == key)) return;
      final remaining = [
        for (final entry in legacy)
          if (_deliveryStorageKey(entry) != key)
            entry.toMap()
          else if (replacement != null)
            replacement.toMap(),
      ];
      if (remaining.isEmpty) {
        await _storage.delete(key: _queueKey);
      } else {
        await _storage.write(key: _queueKey, value: jsonEncode(remaining));
      }
    });
    // A failed storage write must not prevent later queue operations.
    _deliveryMutation = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  String _deliveryStorageKey(PushDeliveryQueueItem item) =>
      '$_deliveryKeyPrefix${base64Url.encode(utf8.encode(jsonEncode(item.storageIdentity)))}';

  Future<void> recordHandledTap(String pushMessageId, String presentationKey) =>
      _storage.write(
        key: _handledTapStorageKey(pushMessageId, presentationKey),
        value: DateTime.now().toUtc().toIso8601String(),
      );

  Future<bool> wasTapHandled(
    String pushMessageId,
    String presentationKey,
  ) async {
    final raw = await _storage.read(
      key: _handledTapStorageKey(pushMessageId, presentationKey),
    );
    final recordedAt = DateTime.tryParse(raw ?? '');
    return recordedAt != null &&
        DateTime.now().toUtc().difference(recordedAt) <= _handledTapRetention;
  }

  String _handledTapStorageKey(String pushMessageId, String presentationKey) =>
      '$_handledTapKeyPrefix${base64Url.encode(utf8.encode(jsonEncode([pushMessageId, presentationKey])))}';

  Future<List<PushReceiptQueueItem>> loadReceipts() async {
    final values = await _storage.readAll();
    final items = <PushReceiptQueueItem>[];
    for (final entry in values.entries) {
      if (!entry.key.startsWith(_receiptKeyPrefix)) continue;
      try {
        final decoded = jsonDecode(entry.value);
        if (decoded is Map<String, dynamic>) {
          final item = PushReceiptQueueItem.fromMap(decoded);
          if (DateTime.tryParse(item.observedAtIso) != null) {
            items.add(item);
          } else {
            await _storage.delete(key: entry.key);
          }
        }
      } catch (_) {
        await _storage.delete(key: entry.key);
      }
    }
    items.sort(
      (a, b) => DateTime.parse(
        a.observedAtIso,
      ).compareTo(DateTime.parse(b.observedAtIso)),
    );
    return items;
  }

  Future<PushReceiptQueueItem?> pendingIndividualReceipt(
    PushReceiptQueueItem observation,
  ) async {
    if (!observation.individualDelivery) return null;
    final pendingReceipts = [...await loadReceipts()];
    if (observation.action == 'delivered') {
      for (final item in await load()) {
        if (item.individualDelivery && !item.deliveryReported) {
          pendingReceipts.add(item.deliveryReceipt(deviceId: ''));
        }
      }
    }
    var earliestAt = DateTime.parse(observation.observedAtIso);
    PushReceiptQueueItem? earliest;
    for (final pending in pendingReceipts) {
      if (!pending.individualDelivery ||
          (pending.deviceId.isNotEmpty &&
              pending.deviceId != observation.deviceId) ||
          pending.keyForDevice(observation.deviceId) != observation.key) {
        continue;
      }
      final pendingAt = DateTime.tryParse(pending.observedAtIso);
      if (pendingAt != null && !pendingAt.isAfter(earliestAt)) {
        earliest = pending;
        earliestAt = pendingAt;
      }
    }
    return earliest;
  }

  Future<void> enqueueReceipt(PushReceiptQueueItem item) async {
    final key = _receiptStorageKey(item);
    if (!item.individualDelivery && await _storage.read(key: key) != null) {
      return;
    }
    await _storage.write(key: key, value: jsonEncode(item.toMap()));
  }

  Future<void> removeReceipt(PushReceiptQueueItem item) async {
    await _storage.delete(key: _receiptStorageKey(item));
  }

  String _receiptStorageKey(PushReceiptQueueItem item) {
    // Separate observations can arrive from different isolates. Keeping their
    // keys distinct prevents a later storage write from replacing an arrival.
    final key = item.individualDelivery
        ? '${item.key}|${item.observedAtIso}'
        : item.key;
    return '$_receiptKeyPrefix${base64Url.encode(utf8.encode(key))}';
  }
}

class PushDeliveryQueueItem {
  PushDeliveryQueueItem({
    required this.pushMessageId,
    required this.receivedAtIso,
    this.messageInstanceId,
    this.legacyMessageId,
    this.deliveryReported = false,
    this.individualDelivery = false,
  });

  final String pushMessageId;
  final String receivedAtIso;
  final String? messageInstanceId;
  final String? legacyMessageId;
  final bool deliveryReported;
  final bool individualDelivery;

  List<String?> get storageIdentity => [
    pushMessageId,
    messageInstanceId,
    legacyMessageId,
    receivedAtIso,
  ];

  PushDeliveryQueueItem withDeliveryReported() => PushDeliveryQueueItem(
    pushMessageId: pushMessageId,
    receivedAtIso: receivedAtIso,
    messageInstanceId: messageInstanceId,
    legacyMessageId: legacyMessageId,
    deliveryReported: true,
    individualDelivery: individualDelivery,
  );

  PushReceiptQueueItem deliveryReceipt({required String deviceId}) =>
      PushReceiptQueueItem(
        pushMessageId: pushMessageId,
        action: 'delivered',
        messageInstanceId: messageInstanceId,
        legacyMessageId: legacyMessageId,
        deviceId: deviceId,
        observedAtIso: receivedAtIso,
        individualDelivery: individualDelivery,
      );

  factory PushDeliveryQueueItem.fromMap(Map<String, dynamic> map) {
    return PushDeliveryQueueItem(
      pushMessageId: map['push_message_id']?.toString() ?? '',
      receivedAtIso: map['received_at']?.toString() ?? '',
      messageInstanceId: map['message_instance_id']?.toString(),
      legacyMessageId: map['legacy_message_id']?.toString(),
      deliveryReported: map['delivery_reported'] == true,
      individualDelivery: map['individual_delivery'] == true,
    );
  }

  Map<String, dynamic> toMap() => {
    'push_message_id': pushMessageId,
    'received_at': receivedAtIso,
    'message_instance_id': messageInstanceId,
    'legacy_message_id': legacyMessageId,
    'delivery_reported': deliveryReported,
    'individual_delivery': individualDelivery,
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

  String get key => keyForDevice(deviceId);

  String keyForDevice(String installation) {
    final messageReference =
        messageInstanceId != null && messageInstanceId!.isNotEmpty
        ? messageInstanceId
        : legacyMessageId ?? '';
    return '$pushMessageId|$messageReference|$installation|$action';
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
