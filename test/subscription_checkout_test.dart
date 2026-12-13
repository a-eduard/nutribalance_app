import 'package:flutter_application_1/services/subscription_service.dart';
import 'package:flutter_rustore_pay/model/purchase.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('отказ разрешает повторную оплату только для той же покупки', () async {
    final savedIds = <String>[];
    final checkout = SubscriptionCheckoutListener(
      SubscriptionService.month,
      remember: (id) async => savedIds.add(id),
      event: (_, _) {},
    );
    checkout.onPurchaseCreated('purchase', 'invoice');
    checkout.onPaymentStarted('purchase', 'invoice');
    checkout.onPaymentFailed('purchase', 'invoice');
    await checkout.saved;

    expect(savedIds, ['purchase']);
    expect(checkout.rejected('purchase'), isTrue);
    expect(checkout.rejected('another purchase'), isFalse);
  });

  test('повтор платежа сбрасывает отказ из предыдущего счёта', () {
    final checkout = SubscriptionCheckoutListener(
      SubscriptionService.month,
      remember: (_) async {},
      event: (_, _) {},
    );
    checkout.onPurchaseCreated('purchase', 'invoice1');
    checkout.onPaymentStarted('purchase', 'invoice1');
    checkout.onPaymentFailed('purchase', 'invoice1');
    expect(checkout.rejected('purchase'), isTrue);

    checkout.onPaymentStarted('purchase', 'invoice2');
    checkout.onPaymentFailed('purchase', 'invoice1');
    expect(checkout.rejected('purchase'), isFalse);
    checkout.onPaymentCompleted('purchase', 'invoice2');
    checkout.onPaymentFailed('purchase', 'invoice2');
    expect(checkout.rejected('purchase'), isFalse);
  });

  test('восстановление освобождает только завершённую оплату', () {
    expect(
      subscriptionStatusAfterFailure(SubscriptionPurchaseStatus.rejected),
      SubscriptionOutcome.rejected,
    );
    expect(
      subscriptionStatusAfterFailure(SubscriptionPurchaseStatus.cancelled),
      SubscriptionOutcome.cancelled,
    );
    for (final status in [
      SubscriptionPurchaseStatus.invoiceCreated,
      SubscriptionPurchaseStatus.processing,
      SubscriptionPurchaseStatus.unknown,
      SubscriptionPurchaseStatus.active,
      SubscriptionPurchaseStatus.paused,
    ]) {
      expect(
        subscriptionStatusAfterFailure(status),
        isNull,
        reason: status.name,
      );
    }
  });
}
