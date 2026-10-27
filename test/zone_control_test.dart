import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:smart_irrigation/core/http_client.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/irrigation_status.dart';
import 'package:smart_irrigation/providers/dashboard_provider.dart';
import 'package:smart_irrigation/services/api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

const _key = 'kkkkkkkkkkkkkkkkkkkkkkkkkkkkkk';

Map<String, dynamic> _pump(int id, String kind, {bool running = false}) => {
      'pump': kind,
      'pump_id': id,
      'name': kind == 'water' ? 'مضخة المياه $id' : 'مضخة السماد $id',
      'running': running,
      'run_seconds': 0,
      'remaining_seconds': 0,
      'max_run_seconds': 600,
      'cooldown_seconds': 300,
      'cooldown_remaining_seconds': 0,
      'daily_used_liters': 0,
      'daily_cap_liters': 300,
      'flow_liters_per_minute': 12,
    };

Map<String, dynamic> _status(int id, List<Map<String, dynamic>> pumps) => {
      'mode': 'real',
      'zone_id': id,
      'zone_name': 'منطقة $id',
      'auto_mode': false,
      'weather_sync': true,
      'active_plant_id': null,
      'device': {'online': true, 'rebooting': false},
      'pumps': {for (final p in pumps) p['pump'] as String: p},
      'pump_list': pumps,
      'water_saved_liters': 1,
      'baseline_daily_liters': 240,
      'ai_decision': {'text': 'متوقف', 'code': 'auto_off'},
      'active_alerts': 0,
      'server_time': '2026-05-10T06:00:00Z',
    };

Map<String, dynamic> _zone(int id, List<Map<String, dynamic>> pumps) => {
      'zone': {
        'zone_id': id,
        'name': 'منطقة $id',
        'plant_id': null,
        'sensor_ids': [id],
        'pump_ids': [for (final p in pumps) p['pump_id']],
        'area_m2': 10,
        'irrigation_type': 'drip',
        'auto_mode': false,
      },
      'status': _status(id, pumps),
      'reading': null,
      'summary': {
        'zone_id': id,
        'name': 'منطقة $id',
        'plant_id': null,
        'water_liters': 0,
        'fertilizer_liters': 0,
        'water_saved_liters': 1,
        'volumes_estimated': true,
      },
    };

void main() {
  late List<http.Request> requests;
  late DashboardProvider dashboard;

  setUp(() {
    requests = [];
    final client = MockClient((request) async {
      requests.add(request);
      final Object body;
      if (request.url.path == '/api/overview') {
        final zones = [
          _zone(1, [_pump(1, 'water'), _pump(2, 'fertilizer')]),
          _zone(2, [_pump(5, 'water')]),
        ];
        body = {
          'status': zones[0]['status'],
          'sensors': null,
          'weather': null,
          'alerts': [],
          'zones': zones,
          'total_water_saved_liters': 2,
        };
      } else {
        body = {'ok': true, 'message_ar': 'تم', 'status': _status(2, [_pump(5, 'water', running: true)])};
      }
      return http.Response.bytes(utf8.encode(jsonEncode(body)), 200, headers: {'content-type': 'application/json'});
    });
    final locator = ServiceLocator(
      settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
      notifications: NoopNotificationService(),
      apiFactory: (settings, store) => ApiService(
        ApiHttpClient(baseUrl: () => 'http://10.0.2.2:8000', apiKey: () async => _key, client: client),
      ),
    );
    dashboard = DashboardProvider(locator, notificationsEnabled: () => false);
  });

  tearDown(() => dashboard.dispose());

  test('one refresh is one request: the overview', () async {
    await dashboard.refresh();
    expect(requests.map((r) => '${r.method} ${r.url.path}'), ['GET /api/overview']);
    expect(dashboard.zones.length, 2);
    expect(dashboard.zones[1].status.pumps.single.pumpId, 5);
    expect(dashboard.zones[0].status.pumps.length, 2);
  });

  test('a pump switch sends its own zone id and pump id', () async {
    await dashboard.refresh();
    requests.clear();
    final pump = dashboard.zones[1].status.pumps.single;
    final result = await dashboard.setZonePump(2, pump, true);
    expect(result.isSuccess, isTrue);
    final post = requests.firstWhere((r) => r.method == 'POST');
    expect(post.url.path, '/api/pump');
    expect(jsonDecode(post.body), {'pump': 'water', 'on': true, 'zone_id': 2, 'pump_id': 5});
  });

  test('the AI toggle and the zone emergency stop carry the zone id; the global stop carries none', () async {
    await dashboard.refresh();
    requests.clear();
    await dashboard.setZoneAuto(2, true);
    await dashboard.stopZone(2);
    await dashboard.stopAll();
    final posts = requests.where((r) => r.method == 'POST').toList();
    expect(posts[0].url.path, '/api/mode');
    expect(jsonDecode(posts[0].body), {'auto': true, 'zone_id': 2});
    expect(posts[1].url.path, '/api/pump/stop-all');
    expect(jsonDecode(posts[1].body), {'zone_id': 2});
    expect(posts[2].url.path, '/api/pump/stop-all');
    expect(jsonDecode(posts[2].body), isEmpty);
  });

  test('a zone without a fertilizer pump shows no fertilizer switch', () async {
    await dashboard.refresh();
    final kinds = dashboard.zones[1].status.pumps.map((p) => p.pump).toList();
    expect(kinds, [PumpType.water]);
    expect(dashboard.zones[1].status.fertilizer.present, isFalse);
  });
}
