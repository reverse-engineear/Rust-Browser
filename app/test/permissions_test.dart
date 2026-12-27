import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/ui/permissions.dart';
import 'package:rust_browser/ui/permissions_sheet.dart';

void main() {
  final t0 = DateTime.utc(2026, 1, 2, 3, 4, 5);
  final t1 = DateTime.utc(2026, 1, 2, 3, 4, 6);

  group('normalizePermissionOrigin', () {
    test('keeps scheme and host, strips path/query/fragment and default port',
        () {
      expect(normalizePermissionOrigin('HTTPS://Example.COM:443/path?x=1#frag'),
          'https://example.com');
      expect(normalizePermissionOrigin('http://Example.com:80/a/b'),
          'http://example.com');
      expect(normalizePermissionOrigin('https://example.com:8443/a'),
          'https://example.com:8443');
      expect(normalizePermissionOrigin('  https://example.com/  '),
          'https://example.com');
    });

    test('normalizes non-URL fallbacks and empty input', () {
      expect(normalizePermissionOrigin(''), '');
      expect(normalizePermissionOrigin('   '), '');
      expect(normalizePermissionOrigin('Example.COM/'), 'example.com');
      expect(normalizePermissionOrigin('engine://home'), 'engine://home');
    });
  });

  group('permission labels and descriptions', () {
    test('known permissions have readable labels and descriptions', () {
      expect(permissionLabel('notifications'), 'Notifications');
      expect(permissionLabel('geolocation'), 'Location');
      expect(permissionLabel('autoplay'), 'Autoplay');
      expect(permissionDescription('camera'), contains('camera'));
      expect(permissionLabel('custom_permission'), 'Custom Permission');
      expect(permissionDescription('custom_permission'),
          contains('custom permission'));
      expect(
          kKnownSitePermissions,
          containsAll([
            'notifications',
            'geolocation',
            'camera',
            'microphone',
            'clipboard',
            'popups',
            'autoplay',
          ]));
    });

    test('PermissionState cycles Ask -> Allow -> Block -> Ask', () {
      expect(PermissionState.ask.next, PermissionState.allow);
      expect(PermissionState.allow.next, PermissionState.block);
      expect(PermissionState.block.next, PermissionState.ask);
      expect(PermissionState.ask.label, 'Ask');
      expect(PermissionState.allow.label, 'Allow');
      expect(PermissionState.block.label, 'Block');
      expect(parsePermissionState('ALLOW'), PermissionState.allow);
      expect(parsePermissionState('block'), PermissionState.block);
      expect(parsePermissionState('nope'), isNull);
    });
  });

  group('SitePermission model', () {
    test('serializes and parses round trip', () {
      final permission = SitePermission(
        origin: 'https://example.com',
        permission: 'notifications',
        state: PermissionState.allow,
        updatedAt: t0,
      );
      final json = permission.toJson();
      expect(json['origin'], 'https://example.com');
      expect(json['permission'], 'notifications');
      expect(json['state'], 'allow');
      expect(json['updatedAt'], t0.toIso8601String());
      final parsed = SitePermission.fromJson(json);
      expect(parsed, permission);
    });

    test('normalizes origin on parse and rejects invalid records', () {
      final parsed = SitePermission.fromJson({
        'origin': 'HTTPS://Example.com:443/path',
        'permission': 'Camera',
        'state': 'block',
        'updatedAt': t1.toIso8601String(),
      });
      expect(parsed.origin, 'https://example.com');
      expect(parsed.permission, 'camera');
      expect(parsed.state, PermissionState.block);
      expect(parsed.updatedAt, t1);

      expect(
        () => SitePermission.fromJson(
            {'origin': '', 'permission': 'camera', 'state': 'allow'}),
        throwsFormatException,
      );
      expect(
        () => SitePermission.fromJson(
            {'origin': 'https://a.test', 'permission': '', 'state': 'allow'}),
        throwsFormatException,
      );
      expect(
        () => SitePermission.fromJson({
          'origin': 'https://a.test',
          'permission': 'camera',
          'state': 'bogus'
        }),
        throwsFormatException,
      );
    });
  });

  group('pure permission helpers', () {
    test('query defaults to ask and returns saved state', () {
      final list = [
        SitePermission(
          origin: 'https://example.com',
          permission: 'notifications',
          state: PermissionState.allow,
          updatedAt: t0,
        ),
      ];
      expect(querySitePermission(list, 'https://example.com', 'notifications'),
          PermissionState.allow);
      expect(
          querySitePermission(
              list, 'https://example.com/about', 'notifications'),
          PermissionState.allow);
      expect(querySitePermission(list, 'https://example.com', 'camera'),
          PermissionState.ask);
      expect(sitePermissionFor(list, 'https://other.test', 'notifications'),
          isNull);
      expect(
          sitePermissionFor(list, 'https://example.com', 'notifications')
              ?.updatedAt,
          t0);
    });

    test('set inserts/replaces entries sorted by origin then permission order',
        () {
      var list = <SitePermission>[];
      list = setSitePermission(
          list, 'https://b.test/x', 'microphone', PermissionState.allow,
          now: t0);
      list = setSitePermission(
          list, 'https://a.test', 'autoplay', PermissionState.block,
          now: t0);
      list = setSitePermission(
          list, 'https://a.test', 'notifications', PermissionState.ask,
          now: t0);
      expect(list.map((p) => '${p.origin}|${p.permission}').toList(), [
        'https://a.test|notifications',
        'https://a.test|autoplay',
        'https://b.test|microphone',
      ]);
      list = setSitePermission(
          list, 'https://a.test/path', 'notifications', PermissionState.allow,
          now: t1);
      expect(list.length, 3);
      final updated =
          sitePermissionFor(list, 'https://a.test', 'notifications')!;
      expect(updated.state, PermissionState.allow);
      expect(updated.updatedAt, t1);
    });

    test('set ignores empty origin or permission', () {
      final list = [
        SitePermission(
          origin: 'https://a.test',
          permission: 'camera',
          state: PermissionState.allow,
          updatedAt: t0,
        ),
      ];
      expect(
          setSitePermission(list, '', 'camera', PermissionState.block), list);
      expect(
          setSitePermission(
              list, 'https://a.test', '  ', PermissionState.block),
          list);
    });

    test('cycle transitions ask -> allow -> block -> ask', () {
      var list = <SitePermission>[];
      list = cycleSitePermission(list, 'https://example.com', 'clipboard',
          now: t0);
      expect(querySitePermission(list, 'https://example.com', 'clipboard'),
          PermissionState.allow);
      list = cycleSitePermission(list, 'https://example.com', 'clipboard',
          now: t1);
      expect(querySitePermission(list, 'https://example.com', 'clipboard'),
          PermissionState.block);
      list = cycleSitePermission(list, 'https://example.com', 'clipboard',
          now: t1);
      expect(querySitePermission(list, 'https://example.com', 'clipboard'),
          PermissionState.ask);
      expect(list.length, 1);
    });

    test('merge keeps unrelated entries and incoming overrides matching', () {
      final existing = [
        SitePermission(
          origin: 'https://a.test',
          permission: 'camera',
          state: PermissionState.allow,
          updatedAt: t0,
        ),
        SitePermission(
          origin: 'https://b.test',
          permission: 'camera',
          state: PermissionState.block,
          updatedAt: t0,
        ),
      ];
      final incoming = [
        SitePermission(
          origin: 'https://a.test',
          permission: 'camera',
          state: PermissionState.block,
          updatedAt: t1,
        ),
        SitePermission(
          origin: 'https://c.test',
          permission: 'popups',
          state: PermissionState.allow,
          updatedAt: t1,
        ),
      ];
      final merged = mergeSitePermissions(existing, incoming);
      expect(merged.length, 3);
      expect(querySitePermission(merged, 'https://a.test', 'camera'),
          PermissionState.block);
      expect(querySitePermission(merged, 'https://b.test', 'camera'),
          PermissionState.block);
      expect(querySitePermission(merged, 'https://c.test', 'popups'),
          PermissionState.allow);
    });

    test('clear per-origin, clear all, origins, grouping and filtering', () {
      var list = <SitePermission>[];
      list = setSitePermission(
          list, 'https://a.test', 'camera', PermissionState.allow,
          now: t0);
      list = setSitePermission(
          list, 'https://a.test', 'microphone', PermissionState.block,
          now: t0);
      list = setSitePermission(
          list, 'https://b.test', 'notifications', PermissionState.allow,
          now: t0);

      expect(permissionOrigins(list), ['https://a.test', 'https://b.test']);
      final grouped = groupPermissionsByOrigin(list);
      expect(grouped.keys.toList(), ['https://a.test', 'https://b.test']);
      expect(grouped['https://a.test']!.map((p) => p.permission).toList(),
          ['camera', 'microphone']);
      expect(filterSitePermissions(list, 'b.test').single.permission,
          'notifications');
      expect(filterSitePermissions(list, 'Microphone').single.origin,
          'https://a.test');
      expect(filterSitePermissions(list, '  ').length, 3);

      list = clearOriginPermissions(list, 'https://a.test/path');
      expect(list.map((p) => p.permission).toList(), ['notifications']);
      expect(clearAllPermissions(), isEmpty);
    });
  });

  group('JSON persistence', () {
    test('encode/decode preserves entries and tolerates corrupt data', () {
      final list = [
        SitePermission(
          origin: 'https://example.com',
          permission: 'notifications',
          state: PermissionState.allow,
          updatedAt: t0,
        ),
        SitePermission(
          origin: 'https://example.com',
          permission: 'geolocation',
          state: PermissionState.block,
          updatedAt: t1,
        ),
      ];
      final raw = encodeSitePermissions(list);
      final decoded = jsonDecode(raw) as List<dynamic>;
      expect(decoded.length, 2);
      expect(decoded.first['state'], 'allow');
      final roundTrip = decodeSitePermissions(raw);
      expect(roundTrip.length, 2);
      expect(roundTrip[0], list[0]);
      expect(roundTrip[1], list[1]);

      expect(sitePermissionsFromJson(raw), roundTrip);
      expect(
        sitePermissionsFromJson([
          {
            'origin': 'https://good.test',
            'permission': 'camera',
            'state': 'allow'
          },
          'not a map',
          {'origin': '', 'permission': 'camera', 'state': 'allow'},
          {
            'origin': 'https://bad.test',
            'permission': 'camera',
            'state': 'bogus'
          },
        ]).single.origin,
        'https://good.test',
      );
      expect(decodeSitePermissions('not json'), isEmpty);
      expect(sitePermissionsFromJson(null), isEmpty);
      expect(sitePermissionsFromJson({'not': 'a list'}), isEmpty);
    });
  });

  group('SitePermissionsSheet', () {
    testWidgets('cycles state, clears origin and clears all', (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var latest = <SitePermission>[
        SitePermission(
          origin: 'https://example.com',
          permission: 'notifications',
          state: PermissionState.ask,
          updatedAt: t0,
        ),
      ];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SitePermissionsSheet(
            initialPermissions: latest,
            currentOrigin: 'https://example.com/page',
            onChanged: (next) => latest = next,
          ),
        ),
      ));
      expect(find.text('Site permissions'), findsOneWidget);
      expect(find.text('Ask'), findsOneWidget);

      await tester.tap(find.text('Ask'));
      await tester.pump();
      expect(latest.single.state, PermissionState.allow);
      expect(find.text('Allow'), findsOneWidget);

      await tester.tap(find.byTooltip('Cycle Ask → Allow → Block').first);
      await tester.pump();
      expect(latest.single.state, PermissionState.block);

      await tester.tap(find.byTooltip('Clear permissions for this site'));
      await tester.pump();
      expect(latest, isEmpty);
      expect(
          find.textContaining('No saved site permissions yet'), findsOneWidget);

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SitePermissionsSheet(
            initialPermissions: [
              SitePermission(
                origin: 'https://a.test',
                permission: 'camera',
                state: PermissionState.allow,
                updatedAt: t0,
              ),
            ],
            onChanged: (next) => latest = next,
          ),
        ),
      ));
      await tester.tap(find.text('Clear all'));
      await tester.pump();
      expect(latest, isEmpty);
    });

    testWidgets('request action invokes callback and records allow decision',
        (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var latest = <SitePermission>[];
      String? requestedOrigin;
      String? requestedPermission;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SitePermissionsSheet(
            initialPermissions: const [],
            currentOrigin: 'https://example.com/page',
            onChanged: (next) => latest = next,
            onRequestPermission: (origin, permission) async {
              requestedOrigin = origin;
              requestedPermission = permission;
              return kPermissionDecisionAllow;
            },
          ),
        ),
      ));

      await tester.tap(find.text('Notifications · Ask'));
      await tester.pump();
      await tester.pump();
      expect(requestedOrigin, 'https://example.com');
      expect(requestedPermission, 'notifications');
      expect(latest.single.origin, 'https://example.com');
      expect(latest.single.permission, 'notifications');
      expect(latest.single.state, PermissionState.allow);
    });
  });
}
