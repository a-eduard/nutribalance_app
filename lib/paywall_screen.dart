// Файл: lib/paywall_screen.dart

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'services/subscription_service.dart';
import 'theme/eva_colors.dart';
import 'widgets/eva_ui.dart';
import 'services/analytics_service.dart';
import 'screens/invite_friend_screen.dart';

class PaywallScreen extends StatefulWidget {
  final bool isFromProfile;

  /// Откуда открыт пейвол — для статистики (profile, eva_limit, scan_limit…).
  final String? source;

  const PaywallScreen({super.key, this.isFromProfile = false, this.source});

  @override
  State<PaywallScreen> createState() => _PaywallScreenState();
}

class _PaywallScreenState extends State<PaywallScreen> {
  bool _isLoading = false;
  String _selectedPlan = 'year';
  String? _appliedPromo;

  final _subscriptions = SubscriptionService();
  Map<String, SubscriptionOffer> _offers = {};
  bool _catalogLoading = false;
  bool _awaitingRestore = false;

  String _productId(String plan) => switch ((plan, _appliedPromo != null)) {
    ('month', false) => SubscriptionService.month,
    ('month', true) => SubscriptionService.monthPromo,
    (_, false) => SubscriptionService.year,
    (_, true) => SubscriptionService.yearPromo,
  };

  late final TextEditingController _promoController;

  @override
  void initState() {
    super.initState();
    _promoController = TextEditingController();
    _loadOffers();
    Analytics.event('paywall_view', {'source': widget.source ?? (widget.isFromProfile ? 'profile' : 'other')});
  }

  Future<void> _loadOffers() async {
    if (_catalogLoading) return;
    setState(() => _catalogLoading = true);
    final offers = await _subscriptions.offers(SubscriptionService.premiumOffers);
    if (!mounted) return;
    setState(() {
      _offers = offers;
      _catalogLoading = false;
      _selectAvailablePlan();
    });
  }

  void _selectAvailablePlan() {
    final otherPlan = _selectedPlan == 'month' ? 'year' : 'month';
    if (!_offers.containsKey(_productId(_selectedPlan)) &&
        _offers.containsKey(_productId(otherPlan))) {
      _selectedPlan = otherPlan;
    }
  }

  @override
  void dispose() {
    _promoController.dispose();
    super.dispose();
  }

  void _close() {
    if (Navigator.canPop(context)) Navigator.pop(context);
  }

  // ---------------------------------------------------------------------------
  // Промокоды (проверяются на сервере)
  // ---------------------------------------------------------------------------

  Future<void> _applyPromoCode(String code) async {
    final cleanCode = code.trim().toUpperCase();
    if (cleanCode.isEmpty) return;

    setState(() => _isLoading = true);
    try {
      final res = await FirebaseFunctions.instance
          .httpsCallable('redeemPromo', options: HttpsCallableOptions(timeout: const Duration(seconds: 25)))
          .call({'code': cleanCode});
      if (!mounted) return;
      final data = res.data is Map ? res.data as Map : const {};
      final bool referral = data['referral'] == true;
      if (data['type'] == 'discount') {
        var offers = _offers;
        if (!offers.containsKey(SubscriptionService.monthPromo) &&
            !offers.containsKey(SubscriptionService.yearPromo)) {
          offers = await _subscriptions.offers(SubscriptionService.premiumOffers);
          if (!mounted) return;
        }
        if (!offers.containsKey(SubscriptionService.monthPromo) &&
            !offers.containsKey(SubscriptionService.yearPromo)) {
          EvaSnack.show(context, 'Тариф по этому промокоду сейчас недоступен в RuStore.', type: EvaSnackType.info);
          return;
        }
        setState(() {
          _offers = offers;
          _appliedPromo = (data['code'] ?? 'SALE50').toString();
          _selectAvailablePlan();
        });
        Analytics.event('promo_redeemed', {'type': 'discount'});
        EvaSnack.show(context, 'Промокод применён. Проверьте стоимость тарифа.', type: EvaSnackType.success);
      } else {
        Analytics.event('promo_redeemed', {'type': referral ? 'referral' : 'trial'});
        EvaSnack.show(
          context,
          referral ? 'Код подруги принят! PRO на ${data['days'] ?? 7} дн. вам обеим 💗' : 'Промокод активирован! Premium на ${data['days'] ?? 3} дн. ✨',
          type: EvaSnackType.success,
        );
        _close();
      }
    } on FirebaseFunctionsException catch (e) {
      if (!mounted) return;
      final String msg = switch (e.code) {
        'already-exists' => 'Вы уже использовали этот промокод',
        'not-found' => 'Неверный промокод',
        'failed-precondition' => e.message ?? 'Этот код нельзя применить',
        'unauthenticated' => 'Войдите в аккаунт, чтобы применить промокод',
        _ => 'Не удалось проверить промокод. Попробуйте позже.',
      };
      EvaSnack.show(context, msg, type: EvaSnackType.error);
    } catch (e) {
      if (mounted) EvaSnack.show(context, 'Нет соединения. Попробуйте позже.', type: EvaSnackType.error);
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _showPromoDialog() {
    _promoController.clear();
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Промокод'),
        content: TextField(
          controller: _promoController,
          autofocus: true,
          textCapitalization: TextCapitalization.characters,
          decoration: const InputDecoration(hintText: 'Например, START3'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(
            onPressed: () {
              final code = _promoController.text;
              Navigator.pop(ctx);
              _applyPromoCode(code);
            },
            child: const Text('Применить'),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Покупка через RuStore
  // ---------------------------------------------------------------------------

  Future<void> _processPayment() async {
    final product = _productId(_selectedPlan);
    if (!_offers.containsKey(product) || _isLoading || _catalogLoading) return;
    await _runCheckout(restore: false, product: product);
  }

  Future<void> _restorePurchases() => _runCheckout(restore: true);

  Future<void> _runCheckout({required bool restore, String? product}) async {
    if (_isLoading) return;
    setState(() => _isLoading = true);
    try {
      final result = restore
          ? await _subscriptions.restorePurchases(productIds: SubscriptionService.premiumProducts)
          : await _subscriptions.purchase(product!);
      if (!mounted) return;
      if (result == SubscriptionOutcome.active) {
        EvaSnack.show(
          context,
          restore ? 'Подписка Premium восстановлена ✨' : 'Моя Ева Premium подключён ✨',
          type: EvaSnackType.success,
        );
        _close();
      } else {
        if (result == SubscriptionOutcome.pending || result == SubscriptionOutcome.checkPurchase) {
          setState(() => _awaitingRestore = true);
        } else if (result == SubscriptionOutcome.inactive || result == SubscriptionOutcome.cancelled || result == SubscriptionOutcome.rejected) {
          setState(() => _awaitingRestore = false);
        }
        EvaSnack.show(context, result.message, type: EvaSnackType.info);
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final offer = _offers[_productId(_selectedPlan)];

    return PopScope(
      canPop: true,
      child: Scaffold(
        body: EvaBackground(
          child: SafeArea(
            child: Column(
              children: [
                Align(
                  alignment: Alignment.topRight,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(0, 8, 16, 0),
                    child: EvaCircleButton(icon: Icons.close_rounded, size: 40, onTap: _close, tooltip: 'Закрыть'),
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
                    children: [
                      EvaOverline('Моя Ева Premium', color: context.eva.gold),
                      const SizedBox(height: 10),
                      Text('Забота о себе,\nа не строгие диеты', style: theme.textTheme.displaySmall),
                      const SizedBox(height: 10),
                      Text(
                        'Личный ИИ-нутрициолог и подруга: питание, женское здоровье и мотивация — без ругани за калории.',
                        style: theme.textTheme.bodyLarge?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 24),
                      _feature(theme, Icons.auto_awesome_rounded, 'Ева без ограничений', 'Чат, калории по фото и рецепты каждый день'),
                      _feature(theme, Icons.face_retouching_natural_rounded, 'Ева-косметолог', 'Уход за кожей по фазе цикла и разбор составов'),
                      _feature(theme, Icons.graphic_eq_rounded, 'Голос Евы', 'Ева читает ответы вслух — тёплым живым голосом'),
                      if (const bool.fromEnvironment('EVA_LIVE_PRO_AVAILABLE'))
                        _feature(
                          theme,
                          Icons.call_outlined,
                          'Звонки Еве',
                          '30 минут в месяц, до 5 минут за разговор',
                        ),
                      _feature(theme, Icons.qr_code_scanner_rounded, 'Сканер состава', 'Продукты и косметика: брать или нет'),
                      _feature(theme, Icons.local_florist_rounded, 'Курс «30 дней с Евой»', 'Привычки без диет — урок на 3 минуты в день'),
                      _feature(theme, Icons.description_outlined, 'Расшифровка анализов', 'PDF с результатами — простым языком'),
                      _feature(theme, Icons.insights_rounded, 'Итоги недели', 'Разбор привычек и персональные советы'),
                      const SizedBox(height: 22),
                      IntrinsicHeight(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(child: _planCard(theme, 'month', 'Месячный тариф')),
                            const SizedBox(width: 12),
                            Expanded(child: _planCard(theme, 'year', 'Годовой тариф')),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 12),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface,
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
                    border: Border(top: BorderSide(color: context.eva.hairline)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      EvaPrimaryButton(
                        label: _awaitingRestore
                            ? 'Восстановить покупки'
                            : offer == null ? 'Загрузить тарифы' : 'Оформить подписку',
                        loading: _isLoading || _catalogLoading,
                        onPressed: _awaitingRestore
                            ? _restorePurchases
                            : offer == null ? _loadOffers : _processPayment,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        offer?.terms ?? (_catalogLoading
                            ? 'Загружаем условия из RuStore.'
                            : 'Условия тарифа пока недоступны. Попробуйте загрузить их снова.'),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall,
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        alignment: WrapAlignment.center,
                        children: [
                          TextButton(onPressed: _isLoading ? null : _showPromoDialog, child: Text(_appliedPromo != null ? 'Промокод $_appliedPromo ✓' : 'Промокод')),
                          if (!_awaitingRestore)
                            TextButton(onPressed: _isLoading ? null : _restorePurchases, child: const Text('Восстановить покупки')),
                          if (_appliedPromo != null)
                            TextButton(onPressed: _isLoading ? null : () => setState(() {
                              _appliedPromo = null;
                              _selectAvailablePlan();
                            }), child: const Text('Убрать промокод')),
                          TextButton(
                            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const InviteFriendScreen())),
                            child: const Text('Неделя PRO за подругу 💗'),
                          ),
                          TextButton(
                            onPressed: () => launchUrl(
                              Uri.parse('https://docs.google.com/document/d/1GpHL1IbLlklUrKQ2jShjlNIrXd2V4V1H/edit?usp=sharing'),
                              mode: LaunchMode.externalApplication,
                            ),
                            child: const Text('Условия'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _feature(ThemeData theme, IconData icon, String title, String subtitle) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Row(
        children: [
          EvaIconBubble(icon: icon, size: 42, iconSize: 21),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.titleMedium),
                const SizedBox(height: 1),
                Text(subtitle, style: theme.textTheme.bodySmall),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _planCard(ThemeData theme, String planId, String title) {
    final bool selected = _selectedPlan == planId;
    final offer = _offers[_productId(planId)];
    final palette = context.eva;

    return EvaPressable(
      onTap: _isLoading || _catalogLoading ? null : () => setState(() => _selectedPlan = planId),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          gradient: selected ? palette.hero : null,
          color: selected ? null : palette.hairline,
          borderRadius: BorderRadius.circular(24),
          boxShadow: selected ? [BoxShadow(color: theme.colorScheme.primary.withValues(alpha: 0.2), blurRadius: 20, offset: const Offset(0, 8))] : null,
        ),
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
          decoration: BoxDecoration(color: theme.colorScheme.surface, borderRadius: BorderRadius.circular(22)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: theme.textTheme.titleMedium?.copyWith(color: selected ? theme.colorScheme.primary : theme.colorScheme.onSurface)),
              const SizedBox(height: 6),
              Text(
                offer == null ? (_catalogLoading ? 'Загрузка…' : 'Недоступен') : offer.price,
                style: offer == null ? theme.textTheme.bodyMedium : theme.textTheme.titleLarge,
              ),
              if (offer != null)
                Text('за ${offer.period}', style: theme.textTheme.bodySmall),
            ],
          ),
        ),
      ),
    );
  }
}
