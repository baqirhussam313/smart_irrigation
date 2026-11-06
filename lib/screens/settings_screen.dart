import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/env_config.dart';
import '../app/theme.dart';
import '../core/validators.dart';
import '../providers/dashboard_provider.dart';
import '../providers/settings_provider.dart';
import '../services/irrigation_timing.dart' show MockWeather;
import '../services/mock_api_service.dart';
import '../services/service_locator.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/confirm_dialog.dart';
import '../widgets/glow_card.dart';
import 'devices_screen.dart';
import 'location_screen.dart';
import 'operations_screen.dart';

/// الإعدادات — connection, API key, notifications, weather and system actions.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _urlForm = GlobalKey<FormState>();
  final _keyForm = GlobalKey<FormState>();
  late final TextEditingController _url;
  final _apiKey = TextEditingController();
  bool _obscure = true;

  @override
  void initState() {
    super.initState();
    _url = TextEditingController(text: context.read<SettingsProvider>().settings.baseUrl);
  }

  @override
  void dispose() {
    _url.dispose();
    _apiKey.dispose();
    super.dispose();
  }

  Future<void> _saveUrl() async {
    if (!(_urlForm.currentState?.validate() ?? false)) return;
    final result = await context.read<SettingsProvider>().saveBaseUrl(_url.text);
    if (!mounted) return;
    _url.text = context.read<SettingsProvider>().settings.baseUrl;
    FocusScope.of(context).unfocus();
    AppSnackbar.result(context, result, onSuccess: (m) => m);
  }

  Future<void> _saveKey() async {
    if (!(_keyForm.currentState?.validate() ?? false)) return;
    final result = await context.read<SettingsProvider>().saveApiKey(_apiKey.text);
    if (!mounted) return;
    if (result.isSuccess) _apiKey.clear();
    FocusScope.of(context).unfocus();
    AppSnackbar.result(context, result, onSuccess: (m) => m);
  }

  Future<void> _clearKey() async {
    final ok = await showConfirmDialog(
      context,
      title: 'حذف مفتاح API',
      message: 'سيتم حذف المفتاح من التخزين الآمن على هذا الجهاز ولن يعمل الاتصال بالخادم حتى إدخاله مجدداً.',
      confirmLabel: 'حذف',
      destructive: true,
      icon: Icons.key_off_rounded,
    );
    if (!ok || !mounted) return;
    final result = await context.read<SettingsProvider>().clearApiKey();
    if (mounted) AppSnackbar.result(context, result, onSuccess: (m) => m);
  }

  Future<void> _sync() async {
    final ok = await showConfirmDialog(
      context,
      title: 'مزامنة النظام يدوياً',
      message: 'سيتم تحديث بيانات الحساسات والطقس من الجهاز والخادم الآن.',
      confirmLabel: 'مزامنة',
      icon: Icons.sync_rounded,
    );
    if (!ok || !mounted) return;
    final result = await context.read<SettingsProvider>().syncSystem();
    if (!mounted) return;
    AppSnackbar.result(context, result, onSuccess: (r) => r.message);
    if (result.isSuccess) context.read<DashboardProvider>().refresh();
  }

  Future<void> _reboot() async {
    final ok = await showConfirmDialog(
      context,
      title: 'إعادة تشغيل الجهاز',
      message: 'سيتم إيقاف جميع المضخات وإعادة تشغيل وحدة التحكم في الحديقة. قد ينقطع الاتصال لعدة ثوانٍ. هل أنت متأكد؟',
      confirmLabel: 'إعادة التشغيل',
      destructive: true,
      icon: Icons.restart_alt_rounded,
    );
    if (!ok || !mounted) return;
    final result = await context.read<SettingsProvider>().rebootHardware();
    if (!mounted) return;
    AppSnackbar.result(context, result, onSuccess: (r) => r.message);
    if (result.isSuccess) context.read<DashboardProvider>().refresh();
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final textTheme = Theme.of(context).textTheme;
    final mock = settings.mockMode;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Text('الإعدادات', style: textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800)),
        const SizedBox(height: 16),
        const SectionTitle('الاتصال', icon: Icons.lan_rounded),
        GlowCard(
          active: !mock,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: mock,
                onChanged: (v) async {
                  await settings.setMockMode(v);
                  if (context.mounted) {
                    AppSnackbar.success(
                      context,
                      v ? 'تم التبديل إلى وضع المحاكاة (بدون خادم).' : 'تم التبديل إلى الخادم الحقيقي.',
                    );
                  }
                },
                title: const Text('وضع المحاكاة'),
                subtitle: Text(
                  mock
                      ? 'بيانات تجريبية داخل التطبيق، لا حاجة لخادم أو أجهزة.'
                      : 'التطبيق متصل بالخادم الحقيقي على العنوان أدناه.',
                  style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
                ),
              ),
              const Divider(height: 24),
              Form(
                key: _urlForm,
                child: TextFormField(
                  controller: _url,
                  keyboardType: TextInputType.url,
                  textDirection: TextDirection.ltr,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'عنوان الخادم (Base URL)',
                    hintText: 'http://192.168.1.10:8000',
                    helperText: 'المحاكي: http://10.0.2.2:8000 — الهاتف: IP الحاسوب على نفس الشبكة',
                    helperMaxLines: 2,
                    prefixIcon: Icon(Icons.link_rounded),
                  ),
                  validator: validateBaseUrl,
                  onFieldSubmitted: (_) => _saveUrl(),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _saveUrl,
                      icon: const Icon(Icons.save_rounded),
                      label: const Text('حفظ العنوان'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: settings.busy
                          ? null
                          : () async {
                              final result = await settings.testConnection();
                              if (context.mounted) AppSnackbar.result(context, result, onSuccess: (m) => m);
                            },
                      icon: const Icon(Icons.network_check_rounded),
                      label: const Text('اختبار الاتصال'),
                    ),
                  ),
                ],
              ),
              const Divider(height: 28),
              Row(
                children: [
                  Icon(
                    settings.hasApiKey ? Icons.verified_user_rounded : Icons.key_rounded,
                    color: settings.hasApiKey ? AppColors.accent : AppColors.warning,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      settings.hasApiKey
                          ? 'مفتاح API محفوظ في التخزين الآمن للجهاز.'
                          : 'لم يتم إدخال مفتاح API (مطلوب للاتصال بالخادم الحقيقي).',
                      style: textTheme.bodySmall,
                    ),
                  ),
                  if (settings.hasApiKey)
                    TextButton(
                      onPressed: _clearKey,
                      style: TextButton.styleFrom(foregroundColor: AppColors.danger),
                      child: const Text('حذف'),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              Form(
                key: _keyForm,
                child: TextFormField(
                  controller: _apiKey,
                  obscureText: _obscure,
                  textDirection: TextDirection.ltr,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.visiblePassword,
                  decoration: InputDecoration(
                    labelText: settings.hasApiKey ? 'استبدال مفتاح API' : 'مفتاح API',
                    helperText: 'يُخزّن مشفراً عبر flutter_secure_storage ولا يُعرض مرة أخرى.',
                    prefixIcon: const Icon(Icons.vpn_key_rounded),
                    suffixIcon: IconButton(
                      tooltip: _obscure ? 'إظهار' : 'إخفاء',
                      icon: Icon(_obscure ? Icons.visibility_rounded : Icons.visibility_off_rounded),
                      onPressed: () => setState(() => _obscure = !_obscure),
                    ),
                  ),
                  validator: validateApiKey,
                  onFieldSubmitted: (_) => _saveKey(),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _saveKey,
                  icon: const Icon(Icons.lock_rounded),
                  label: const Text('حفظ المفتاح بأمان'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        const SectionTitle('الأجهزة', icon: Icons.memory_rounded),
        GlowCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const DevicesScreen())),
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.developer_board_rounded, color: AppColors.accent),
            title: const Text('إدارة الأجهزة'),
            subtitle: Text('إضافة الأجهزة والحساسات والمضخات وتعديلها وحذفها',
                style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
            trailing: const Icon(Icons.chevron_left_rounded),
          ),
        ),
        const SizedBox(height: 12),
        GlowCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const OperationsScreen())),
          child: ListTile(
            key: const ValueKey('open-operations'),
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.history_rounded, color: AppColors.accent),
            title: const Text('سجل العمليات'),
            subtitle: Text('تشغيل وإيقاف المضخات، القرارات والتنبيهات، مع تصدير CSV',
                style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
            trailing: const Icon(Icons.chevron_left_rounded),
          ),
        ),
        const SizedBox(height: 20),
        const SectionTitle('الموقع وتوقيت الري', icon: Icons.place_rounded),
        GlowCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const LocationScreen())),
          child: ListTile(
            key: const ValueKey('open-location'),
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.place_rounded, color: AppColors.accent),
            title: const Text('الموقع'),
            subtitle: Text('الطقس ووقت الشروق والفصل يُحسبون لهذا المكان',
                style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
            trailing: const Icon(Icons.chevron_left_rounded),
          ),
        ),
        if (mock) ...[const SizedBox(height: 12), const _MockWeatherCard()],
        const SizedBox(height: 12),
        GlowCard(
          key: const ValueKey('satellite-setting'),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: false,
            onChanged: null,
            title: const Text('صور الأقمار الصناعية (اختياري)'),
            subtitle: Text(
              'غير مفعّلة ولا يوجد مزوّد مدمج. الخريطة تعرض بلاطات OpenStreetMap وصورتك الجوية الخاصة فقط. '
              'أي مزوّد مستقبلي يُضبط على الخادم ومفتاحه في backend/.env فقط، ولا يوضع مفتاح داخل التطبيق.',
              style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
            ),
          ),
        ),
        const SizedBox(height: 20),
        const SectionTitle('الإشعارات والطقس', icon: Icons.notifications_active_rounded),
        GlowCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Column(
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: settings.notificationsEnabled,
                onChanged: (v) async {
                  final result = await settings.setNotifications(v);
                  if (context.mounted) AppSnackbar.result(context, result, onSuccess: (m) => m);
                },
                secondary: const Icon(Icons.notifications_rounded),
                title: const Text('الإشعارات الفورية'),
                subtitle: Text('تنبيهات التسرب وأعطال المضخات وانقطاع الحساسات',
                    style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
              ),
              const Divider(height: 1),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: settings.settings.weatherSyncEnabled,
                onChanged: (v) async {
                  final result = await settings.setWeatherSync(v);
                  if (context.mounted) AppSnackbar.result(context, result, onSuccess: (m) => m);
                },
                secondary: const Icon(Icons.cloud_sync_rounded),
                title: const Text('مزامنة الطقس تلقائياً'),
                subtitle: Text('يستخدم الذكاء الاصطناعي توقعات المطر لتأجيل الري',
                    style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        const SectionTitle('النظام', icon: Icons.memory_rounded),
        GlowCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FilledButton.icon(
                onPressed: settings.busy ? null : _sync,
                icon: const Icon(Icons.sync_rounded),
                label: const Text('مزامنة النظام يدوياً'),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.danger,
                  side: const BorderSide(color: AppColors.danger),
                ),
                onPressed: settings.busy ? null : _reboot,
                icon: const Icon(Icons.restart_alt_rounded),
                label: const Text('إعادة تشغيل الجهاز'),
              ),
              if (settings.busy) ...[
                const SizedBox(height: 12),
                const LinearProgressIndicator(),
              ],
            ],
          ),
        ),
        const SizedBox(height: 24),
        Center(
          child: Text(
            'نظام الري الذكي المستدام · الإصدار ${EnvConfig.appVersion}',
            style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted),
          ),
        ),
      ],
    );
  }
}

/// Mock mode only: switches the simulated weather scenario and the simulated hour of day, so the
/// timing rules (hot summer, freezing winter, rain, midday) can be demonstrated without waiting.
class _MockWeatherCard extends StatefulWidget {
  const _MockWeatherCard();

  @override
  State<_MockWeatherCard> createState() => _MockWeatherCardState();
}

class _MockWeatherCardState extends State<_MockWeatherCard> {
  static const _hours = [3, 5, 8, 12, 19];

  @override
  Widget build(BuildContext context) {
    final api = context.read<ServiceLocator>().api;
    if (api is! MockApiService) return const SizedBox.shrink();
    final textTheme = Theme.of(context).textTheme;
    void changed() {
      setState(() {});
      context.read<DashboardProvider>().refresh(silent: true);
    }

    return GlowCard(
      key: const ValueKey('mock-weather-card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('محاكاة الطقس (وضع المحاكاة)', style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(
            'الصيف الحار = بغداد في تموز، الشتاء المتجمد = موسكو في كانون الثاني.',
            style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final scenario in MockWeather.values)
                ChoiceChip(
                  key: ValueKey('mock-weather-${scenario.apiName}'),
                  label: Text(scenario.labelAr),
                  selected: api.weatherScenario == scenario,
                  onSelected: (_) {
                    api.setWeatherScenario(scenario);
                    changed();
                  },
                ),
            ],
          ),
          const SizedBox(height: 10),
          Text('ساعة المحاكاة', style: textTheme.labelLarge),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final hour in _hours)
                ChoiceChip(
                  key: ValueKey('mock-hour-$hour'),
                  label: Text('${hour % 12 == 0 ? 12 : hour % 12}:00 ${hour < 12 ? 'ص' : 'م'}'),
                  selected: api.simulatedHour == hour,
                  onSelected: (_) {
                    api.setSimulatedHour(hour);
                    changed();
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }
}
