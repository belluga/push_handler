import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:push_handler/push_handler.dart';

@pragma('vm:entry-point')
Future<void> pushHandlerBackgroundEntryPoint(RemoteMessage message) async {
  final receivedAt = DateTime.now().toUtc();
  final pushMessageId = message.data['push_message_id']?.toString();
  if (pushMessageId == null || pushMessageId.isEmpty) return;

  PushTransportStoredConfig? stored;
  var enableDebugLogs = true;
  try {
    stored = await PushTransportStorage().load();
    enableDebugLogs = stored?.enableDebugLogs ?? true;
  } catch (error) {
    debugPrint('[Push] Background storage unavailable: $error');
  }
  void log(String value) {
    if (enableDebugLogs) {
      debugPrint(value);
    }
  }

  log('[Push] Background entrypoint invoked.');
  final queue = PushBackgroundDeliveryQueue();
  final resolvedStored = stored;
  var receipt = PushReceiptQueueItem.fromMessage(
    message: message,
    pushMessageId: pushMessageId,
    action: 'delivered',
    deviceId: resolvedStored?.deviceId,
    observedAt: receivedAt,
  );
  var receiptHandled = false;
  if (resolvedStored != null) {
    final config = PushTransportConfig(
      baseUrl: resolvedStored.baseUrl,
      tokenProvider: () async => resolvedStored.authToken,
      deviceIdProvider: () async => resolvedStored.deviceId,
      enableDebugLogs: enableDebugLogs,
    );
    PushTransportRegistry.configure(config);
    try {
      final client = PushTransportClient(config);
      final pending = await queue.pendingIndividualReceipt(receipt);
      receipt = pending ?? receipt;
      await client.reportDelivered(
        pushMessageId: pushMessageId,
        deviceId: resolvedStored.deviceId,
        messageId: receipt.transportMessageId,
        messageInstanceId: receipt.receiptInstanceId,
        observedAt: DateTime.parse(receipt.observedAtIso),
      );
      if (pending != null) await queue.removeReceipt(pending);
      receiptHandled = true;
    } catch (_) {
      log('[Push] Background delivery failed; enqueueing.');
    }
  }
  if (!receiptHandled && receipt.canQueue) {
    try {
      await queue.enqueueReceipt(receipt);
      receiptHandled = true;
    } catch (_) {
      log('[Push] Background receipt queue unavailable.');
    }
  }

  try {
    await queue.enqueue(
      PushDeliveryQueueItem(
        pushMessageId: pushMessageId,
        receivedAtIso: receipt.observedAtIso,
        messageInstanceId: receipt.messageInstanceId,
        legacyMessageId: receipt.legacyMessageId,
        deliveryReported: receiptHandled,
        individualDelivery: receipt.individualDelivery,
      ),
    );
  } catch (error) {
    log('[Push] Background queue unavailable; skipping.');
  }
}
