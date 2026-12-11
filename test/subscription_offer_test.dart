import 'package:flutter_application_1/services/subscription_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'старые SKU доступны при восстановлении Premium, а из каталога скрыты',
    () {
      const legacy = {
        'eva_sub_1_month',
        'eva_sub_1_month_promo',
        'eva_sub_1_year',
        'eva_sub_1_year_promo',
      };
      expect(SubscriptionService.premiumProducts, containsAll(legacy));
      expect(SubscriptionService.premiumOffers.intersection(legacy), isEmpty);
    },
  );

  test('сроки подписок отображаются без перевода месяцев в 30 дней', () {
    expect(subscriptionPeriodLabel('P1M'), '1 месяц');
    expect(subscriptionPeriodLabel('P1Y'), '1 год');
    expect(subscriptionPeriodLabel('P2W3D'), '2 недели 3 дня');
    expect(subscriptionPeriodLabel('P21D'), '21 день');
  });

  test('неизвестный и нулевой периоды не считаются тарифом', () {
    expect(subscriptionPeriodLabel(''), isNull);
    expect(subscriptionPeriodLabel('P0D'), isNull);
    expect(subscriptionPeriodLabel('PT2H'), isNull);
  });

  test(
    'текст тарифа показывает условия продления и доступность пробного периода',
    () {
      const offer = SubscriptionOffer(
        price: '449 ₽',
        period: '1 месяц',
        trial: '7 дней',
        promo: '199 ₽ за 1 месяц',
      );
      expect(offer.terms, contains('если доступен: 7 дней бесплатно'));
      expect(offer.terms, contains('если доступно: 199 ₽'));
      expect(offer.terms, contains('449 ₽ за 1 месяц. Автопродление'));
    },
  );
}
