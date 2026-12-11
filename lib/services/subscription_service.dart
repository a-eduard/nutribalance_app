import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_rustore_pay/api/flutter_rustore_pay_client.dart';
import 'package:flutter_rustore_pay/api/purchase_event_listener.dart';
import 'package:flutter_rustore_pay/model/preferred_purchase_type.dart';
import 'package:flutter_rustore_pay/model/product.dart';
import 'package:flutter_rustore_pay/model/product_subscription_info.dart';
import 'package:flutter_rustore_pay/model/product_type.dart';
import 'package:flutter_rustore_pay/model/purchase.dart';
import 'package:flutter_rustore_pay/model/purchase_availability.dart';
import 'package:flutter_rustore_pay/model/ru_store_exception.dart';
import 'package:flutter_rustore_pay/model/user_authorization_status.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'analytics_service.dart';
import 'database_service.dart';

enum SubscriptionOutcome {
  active('Доступ подтверждён.'),
  inactive('Активных подписок не найдено.'),
  pending(
    'Проверка покупки ещё не завершена. Нажмите «Восстановить покупки» через несколько минут.',
  ),
  cancelled('Оплата отменена.'),
  checkPurchase(
    'Не удалось получить результат оплаты. Перед повтором нажмите «Восстановить покупки».',
  ),
  alreadyInProgress('Дождитесь завершения текущей операции.'),
  appSignIn('Войдите в аккаунт «Моей Евы».'),
  storeSignIn('Войдите в RuStore через VK ID и повторите проверку.'),
  storeMissing('Установите или обновите RuStore и повторите попытку.'),
  storeUnavailable(
    'RuStore сейчас недоступен. Проверьте подключение и повторите попытку.',
  ),
  serverUnavailable(
    'Не удалось проверить покупку. Проверьте подключение и повторите попытку.',
  ),
  support('Для проверки этой подписки обратитесь в поддержку «Моей Евы».');

  const SubscriptionOutcome(this.message);
  final String message;
}

class SubscriptionOffer {
  const SubscriptionOffer({
    required this.price,
    required this.period,
    this.trial,
    this.promo,
  });

  final String price;
  final String period;
  final String? trial;
  final String? promo;

  String get terms => [
    if (trial != null) 'Пробный период, если доступен: $trial бесплатно.',
    if (promo != null) 'Стартовое предложение, если доступно: $promo.',
    '$price за $period. Автопродление. Отмена в RuStore.',
  ].join(' ');

  static SubscriptionOffer? _fromProduct(Product product) {
    final periods = product.subscriptionInfo?.periods ?? const [];
    final main = periods.whereType<MainPeriod>().firstOrNull;
    final period = main == null ? null : subscriptionPeriodLabel(main.duration);
    if (main == null || period == null || main.currency.isEmpty) return null;
    final trial = periods.whereType<TrialPeriod>().firstOrNull;
    final promo = periods.whereType<PromoPeriod>().firstOrNull;
    final promoPeriod = promo == null
        ? null
        : subscriptionPeriodLabel(promo.duration);
    return SubscriptionOffer(
      price: _currencyLabel(main.price, main.currency),
      period: period,
      trial: trial?.price == 0
          ? subscriptionPeriodLabel(trial!.duration)
          : null,
      promo: promo != null && promoPeriod != null && promo.currency.isNotEmpty
          ? '${_currencyLabel(promo.price, promo.currency)} за $promoPeriod'
          : null,
    );
  }

  static String _currencyLabel(int minorUnits, String currency) {
    final currencyFormat = NumberFormat.simpleCurrency(
      locale: 'ru',
      name: currency,
    );
    final price = minorUnits / math.pow(10, currencyFormat.decimalDigits ?? 2);
    return price == price.truncate()
        ? NumberFormat.simpleCurrency(
            locale: 'ru',
            name: currency,
            decimalDigits: 0,
          ).format(price)
        : currencyFormat.format(price);
  }
}

@visibleForTesting
String? subscriptionPeriodLabel(String isoDuration) {
  final date = RegExp(
    r'^P(?:(\d+)Y)?(?:(\d+)M)?(?:(\d+)W)?(?:(\d+)D)?$',
  ).firstMatch(isoDuration);
  if (date == null) return null;
  final units = [
    ('год', 'года', 'лет'),
    ('месяц', 'месяца', 'месяцев'),
    ('неделю', 'недели', 'недель'),
    ('день', 'дня', 'дней'),
  ];
  final parts = <String>[];
  for (var index = 0; index < units.length; index++) {
    final amount = int.tryParse(date.group(index + 1) ?? '') ?? 0;
    if (amount == 0) continue;
    final (one, few, many) = units[index];
    parts.add(
      Intl.plural(
        amount,
        locale: 'ru',
        one: '$amount $one',
        few: '$amount $few',
        other: '$amount $many',
      ),
    );
  }
  return parts.isEmpty ? null : parts.join(' ');
}

/// Оплата и восстановление доступа по подтверждённому сервером состоянию RuStore.
class SubscriptionService {
  SubscriptionService._();
  static final _instance = SubscriptionService._();
  factory SubscriptionService() => _instance;

  static const month = 'eva_pro_month';
  static const year = 'eva_pro_year';
  static const monthPromo = 'eva_pro_month_promo';
  static const yearPromo = 'eva_pro_year_promo';
  static const premiumOffers = {month, year, monthPromo, yearPromo};
  static const premiumProducts = {
    ...premiumOffers,
    'eva_sub_1_month',
    'eva_sub_1_month_promo',
    'eva_sub_1_year',
    'eva_sub_1_year_promo',
  };
  static const _sdkTimeout = Duration(seconds: 12);
  static const _serverTimeout = Duration(seconds: 25);

  final _preferences = SharedPreferencesAsync();
  bool _busy = false;
  String? _lastRefreshUser;

  bool get _hasStore =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  RuStorePayClient get _client => RuStorePayClient.instance;
  String? get _userId => FirebaseAuth.instance.currentUser?.uid;

  Future<Map<String, SubscriptionOffer>> offers(Set<String> productIds) async {
    if (!_hasStore) return {};
    try {
      final products = await _client.productInteractor
          .getProducts(productIds.toList())
          .timeout(_sdkTimeout);
      final offers = <String, SubscriptionOffer>{};
      for (final product in products) {
        if (!productIds.contains(product.productId) ||
            product.type != ProductType.subscription)
          continue;
        final offer = SubscriptionOffer._fromProduct(product);
        if (offer != null) offers[product.productId] = offer;
      }
      return offers;
    } catch (_) {
      Analytics.event('purchase_catalog_unavailable');
      return {};
    }
  }

  Future<SubscriptionOutcome> purchase(String productId) async {
    if (!_hasStore || !premiumOffers.contains(productId))
      return SubscriptionOutcome.storeUnavailable;
    final userId = _userId;
    if (userId == null) return SubscriptionOutcome.appSignIn;
    if (_busy) return SubscriptionOutcome.alreadyInProgress;
    _busy = true;
    final key = _pendingKey(userId);
    final event = {'product_id': productId};
    Analytics.event('purchase_attempt', event);
    try {
      if (await _preferences.getString(key) != null) {
        return SubscriptionOutcome.checkPurchase;
      }
      final availability = await _storeAvailability();
      if (availability != null) {
        Analytics.event('purchase_sdk_error', {
          ...event,
          'reason': availability.name,
        });
        return availability;
      }

      final String appUserId;
      try {
        final response = await _call(
          'startRuStorePayPurchase',
          event: {'productId': productId},
        );
        final id = response['appUserId'];
        if (id is! String || id.isEmpty || id.length > 128)
          return SubscriptionOutcome.serverUnavailable;
        appUserId = id;
      } on FirebaseFunctionsException catch (error) {
        Analytics.event('purchase_start_failed', {
          ...event,
          'reason': error.code,
        });
        return error.code == 'unauthenticated'
            ? SubscriptionOutcome.appSignIn
            : SubscriptionOutcome.serverUnavailable;
      }
      if (_userId != userId) return SubscriptionOutcome.appSignIn;

      await _preferences.setString(key, '$productId:');
      if (_userId != userId) {
        await _preferences.remove(key);
        return SubscriptionOutcome.appSignIn;
      }
      final listener = _CheckoutListener(
        productId,
        remember: (purchaseId) =>
            _preferences.setString(key, '$productId:$purchaseId'),
      );
      try {
        final result = await _client.purchaseInteractor.purchase(
          productId,
          appUserId: appUserId,
          preferredPurchaseType: PreferredPurchaseType.oneStep,
          purchaseEventListener: listener,
        );
        await listener.saved;
        await _preferences.setString(key, '$productId:${result.purchaseId}');
        if (_userId != userId) return SubscriptionOutcome.appSignIn;

        final outcome = await _verify(
          userId,
          productId,
          result.purchaseId,
          invoiceId: result.invoiceId,
        );
        await _clearResolvedPending(key, outcome);
        if (_userId != userId) return SubscriptionOutcome.appSignIn;
        Analytics.event(
          switch (outcome) {
            SubscriptionOutcome.active => 'purchase_access_granted',
            SubscriptionOutcome.pending => 'purchase_verification_pending',
            _ => 'purchase_verification_error',
          },
          {...event, 'outcome': outcome.name},
        );
        return outcome;
      } on RuStorePurchaseCancelledException {
        await listener.saved;
        await _preferences.remove(key);
        Analytics.event('purchase_cancelled', event);
        return SubscriptionOutcome.cancelled;
      } catch (error) {
        await listener.saved;
        if (error case RuStoreProductPurchaseException(
          purchaseId: final String id,
        ) when id.isNotEmpty) {
          await _preferences.setString(key, '$productId:$id');
        }
        Analytics.event('purchase_sdk_error', {
          ...event,
          'reason': _sdkError(error),
        });
        if (error is RuStoreUserUnauthorizedException)
          return SubscriptionOutcome.storeSignIn;
        if (error is RuStoreNotInstalledException ||
            error is RuStoreOutdatedException) {
          return SubscriptionOutcome.storeMissing;
        }
        return SubscriptionOutcome.checkPurchase;
      }
    } catch (_) {
      Analytics.event('purchase_start_failed', {
        ...event,
        'reason': 'local_or_network',
      });
      return SubscriptionOutcome.serverUnavailable;
    } finally {
      _busy = false;
    }
  }

  Future<SubscriptionOutcome> restorePurchases({
    Set<String> productIds = premiumProducts,
  }) async {
    final userId = _userId;
    if (userId == null) return SubscriptionOutcome.appSignIn;
    if (_busy) return SubscriptionOutcome.alreadyInProgress;
    _busy = true;
    try {
      final result = await _restore(userId, productIds);
      Analytics.event('purchase_restore', {'outcome': result.name});
      return result;
    } catch (_) {
      Analytics.event('purchase_restore', {
        'outcome': SubscriptionOutcome.serverUnavailable.name,
      });
      return SubscriptionOutcome.serverUnavailable;
    } finally {
      _busy = false;
    }
  }

  Future<SubscriptionOutcome> _restore(
    String userId,
    Set<String> products,
  ) async {
    var pending = false;
    var active = false;
    var needsSupport = false;
    final unknownCheckouts = <String>[];
    for (final key in _relevantPendingKeys(userId, products)) {
      final saved = await _preferences.getString(key);
      if (saved == null) continue;
      final parts = saved.split(':');
      if (parts.length != 2 || !products.contains(parts.first)) continue;
      if (parts.last.isEmpty) {
        unknownCheckouts.add(key);
        continue;
      }
      final outcome = await _verify(userId, parts.first, parts.last);
      await _clearResolvedPending(key, outcome);
      active |= outcome == SubscriptionOutcome.active;
      pending |= outcome == SubscriptionOutcome.pending;
      needsSupport |= outcome == SubscriptionOutcome.support;
    }
    if (_userId != userId) return SubscriptionOutcome.appSignIn;
    if (active) return SubscriptionOutcome.active;

    try {
      final response = await _call('restoreRuStorePayPurchases');
      if (_userId != userId) return SubscriptionOutcome.appSignIn;
      final activeIds = response['activeProductIds'];
      if (activeIds is List && activeIds.any(products.contains))
        return SubscriptionOutcome.active;
      final pendingIds = response['pendingProductIds'];
      if (pendingIds is List && pendingIds.any(products.contains))
        pending = true;
    } catch (_) {
      // Список из RuStore остаётся доступен, если не работает запрос истории на сервере приложения.
    }
    if (_userId != userId) return SubscriptionOutcome.appSignIn;

    final availability = await _storeAvailability();
    if (availability != null) {
      return pending
          ? SubscriptionOutcome.pending
          : needsSupport
          ? SubscriptionOutcome.support
          : availability;
    }
    final store = _client.purchaseInteractor;
    final purchasesQuery = _readStore(
      () => store.getPurchases(productType: ProductType.subscription),
    );
    final legacyQuery = _readStore(store.getBillingSubscriptions);
    final purchases = await purchasesQuery;
    final legacy = await legacyQuery;
    for (final item
        in (purchases ?? const []).whereType<SubscriptionPurchase>().where(
          (item) => products.contains(item.productId),
        )) {
      final outcome = await _verify(
        userId,
        item.productId,
        item.purchaseId,
        invoiceId: item.invoiceId,
      );
      active |= outcome == SubscriptionOutcome.active;
      pending |= outcome == SubscriptionOutcome.pending;
      needsSupport |= outcome == SubscriptionOutcome.support;
    }
    for (final item in (legacy ?? const <BillingSubscription>[]).where(
      (item) => products.contains(item.productId),
    )) {
      final outcome = await _verify(
        userId,
        item.productId,
        item.purchaseId,
        invoiceId: item.invoiceId,
        legacyToken: item.subscriptionToken,
      );
      active |= outcome == SubscriptionOutcome.active;
      pending |= outcome == SubscriptionOutcome.pending;
      needsSupport |= outcome == SubscriptionOutcome.support;
    }
    if (_userId != userId) return SubscriptionOutcome.appSignIn;
    if (active) return SubscriptionOutcome.active;
    if (pending) return SubscriptionOutcome.pending;
    if (needsSupport) return SubscriptionOutcome.support;
    if (purchases == null || legacy == null) {
      return SubscriptionOutcome.storeUnavailable;
    }
    for (final key in unknownCheckouts) {
      await _preferences.remove(key);
    }
    return _userId == userId
        ? SubscriptionOutcome.inactive
        : SubscriptionOutcome.appSignIn;
  }

  Future<List<T>?> _readStore<T>(Future<List<T>> Function() read) async {
    try {
      return await read().timeout(_sdkTimeout);
    } catch (_) {
      return null;
    }
  }

  Future<SubscriptionOutcome?> _storeAvailability() async {
    if (!_hasStore) return SubscriptionOutcome.storeUnavailable;
    try {
      final installed = await _client.ruStoreUtils.isRuStoreInstalled().timeout(
        _sdkTimeout,
      );
      if (!installed) return SubscriptionOutcome.storeMissing;
      final auth = await _client.userInteractor
          .getUserAuthorizationStatus()
          .timeout(_sdkTimeout);
      if (auth is Unauthorized) return SubscriptionOutcome.storeSignIn;
      final availability = await _client.purchaseInteractor
          .getPurchaseAvailability()
          .timeout(_sdkTimeout);
      return availability is Available
          ? null
          : SubscriptionOutcome.storeUnavailable;
    } catch (_) {
      return SubscriptionOutcome.storeUnavailable;
    }
  }

  Future<Map<Object?, Object?>> _call(
    String name, {
    Map<String, dynamic> event = const {},
  }) async {
    final response = await FirebaseFunctions.instance
        .httpsCallable(
          name,
          options: HttpsCallableOptions(timeout: _serverTimeout),
        )
        .call(event);
    return response.data is Map
        ? Map<Object?, Object?>.from(response.data as Map)
        : const {};
  }

  Future<SubscriptionOutcome> _verify(
    String userId,
    String productId,
    String purchaseId, {
    String? invoiceId,
    String? legacyToken,
  }) async {
    if (_userId != userId) return SubscriptionOutcome.appSignIn;
    try {
      final response = await _call(
        'verifyRuStorePayPurchase',
        event: {
          'productId': productId,
          'purchaseId': purchaseId,
          if (invoiceId != null && invoiceId.isNotEmpty) 'invoiceId': invoiceId,
          if (legacyToken != null) 'legacySubscriptionToken': legacyToken,
        },
      );
      if (_userId != userId) return SubscriptionOutcome.appSignIn;
      if (response['active'] == true) return SubscriptionOutcome.active;
      if (response['pending'] == true) return SubscriptionOutcome.pending;
      if (response['active'] == false && response['pending'] == false)
        return SubscriptionOutcome.inactive;
      return SubscriptionOutcome.pending;
    } on FirebaseFunctionsException catch (error) {
      return switch (error.code) {
        'unauthenticated' => SubscriptionOutcome.appSignIn,
        'permission-denied' => SubscriptionOutcome.support,
        'failed-precondition' when legacyToken != null =>
          SubscriptionOutcome.support,
        _ => SubscriptionOutcome.pending,
      };
    } catch (_) {
      return SubscriptionOutcome.pending;
    }
  }

  static String _pendingKey(String userId) =>
      'rustore_pending_${userId}_premium';

  static Set<String> _relevantPendingKeys(
    String userId,
    Set<String> products,
  ) => products.isEmpty ? const {} : {_pendingKey(userId)};

  Future<void> _clearResolvedPending(
    String key,
    SubscriptionOutcome outcome,
  ) async {
    if (outcome == SubscriptionOutcome.active ||
        outcome == SubscriptionOutcome.inactive) {
      await _preferences.remove(key);
    }
  }

  Future<void> refreshIfNeeded(Map<String, dynamic>? userData) async {
    final userId = _userId;
    if (!_hasStore ||
        userId == null ||
        userData == null ||
        _busy ||
        _lastRefreshUser == userId)
      return;
    _lastRefreshUser = userId;
    try {
      final until = DatabaseService.proUntil(userData);
      final due =
          until != null &&
          until.difference(DateTime.now()) <= const Duration(days: 3);
      final pending = await _preferences.getString(_pendingKey(userId));
      if (_userId == userId && (due || pending != null)) {
        await restorePurchases();
      }
    } catch (_) {
      // Сохраняем доступ до уже подтверждённого срока, если сеть недоступна.
    }
  }

  static String _sdkError(Object error) => switch (error) {
    RuStorePaymentNetworkException() => 'network',
    RuStoreUserUnauthorizedException() => 'store_auth',
    RuStoreNotInstalledException() ||
    RuStoreOutdatedException() => 'store_install',
    RuStoreProductPurchaseException() => 'purchase_failed',
    _ => 'other',
  };
}

class _CheckoutListener implements PurchaseEventListener {
  _CheckoutListener(this.productId, {required this.remember});

  final String productId;
  final Future<void> Function(String) remember;
  Future<void> saved = Future.value();

  @override
  void onPurchaseCreated(String purchaseId, String invoiceId) {
    if (purchaseId.isNotEmpty) {
      saved = remember(purchaseId).catchError((Object _) {});
    }
    Analytics.event('purchase_created', {'product_id': productId});
  }

  @override
  void onPaymentStarted(String purchaseId, String invoiceId) {
    Analytics.event('purchase_payment_started', {'product_id': productId});
  }

  @override
  void onPaymentCompleted(String purchaseId, String invoiceId) {}

  @override
  void onPaymentFailed(String purchaseId, String invoiceId) {}

  @override
  void onPurchaseCancelled(String purchaseId, String invoiceId) {}
}
