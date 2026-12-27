import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/security/sandbox_policy.dart';
import 'package:rust_browser/security/site_isolation.dart';

void main() {
  group('SiteKey derivation', () {
    test('derives schemeful eTLD+1 approximation and ignores ports/paths', () {
      final key = siteKeyFor('https://a.b.example.com:8443/path?q=1#frag');
      expect(key.isOpaque, isFalse);
      expect(key.scheme, 'https');
      expect(key.host, 'a.b.example.com');
      expect(key.site, 'example.com');
      expect(key.serialized, 'https://example.com');
      expect(key.key, 'https://example.com');

      expect(siteKeyFor('https://example.com').serialized, 'https://example.com');
      expect(
        siteKeyFor('http://example.com:8080/').serialized,
        'http://example.com',
      );
      expect(
        siteKeyFor('https://example.com').isSameSite(
              siteKeyFor('https://www.example.com'),
            ),
        isTrue,
      );
      expect(
        siteKeyFor('http://example.com').isSameSite(
              siteKeyFor('https://example.com'),
            ),
        isFalse,
      );
    });

    test('handles multi-label public suffix approximation', () {
      expect(
        siteKeyFor('https://shop.example.co.uk/cart').serialized,
        'https://example.co.uk',
      );
      expect(
        siteKeyFor('https://a.b.example.com.au/').serialized,
        'https://example.com.au',
      );
      expect(
        siteKeyFor('https://user.github.io/repo').serialized,
        'https://user.github.io',
      );
      expect(
        siteKeyFor('https://a.b.blogspot.com/').serialized,
        'https://b.blogspot.com',
      );
      expect(siteKeyFor('https://intranet/').serialized, 'https://intranet');
    });

    test('normalizes IDN hosts with punycode and lowercasing', () {
      final key = siteKeyFor('https://BÜCHER.example/a');
      expect(key.host, 'xn--bcher-kva.example');
      expect(key.site, 'xn--bcher-kva.example');
      expect(key.serialized, 'https://xn--bcher-kva.example');
      expect(
        siteKeyFor('HTTPS://WWW.XN--BCHER-KVA.DE./').host,
        'www.xn--bcher-kva.de',
      );
      expect(
        siteKeyFor('HTTPS://WWW.XN--BCHER-KVA.DE./').site,
        'xn--bcher-kva.de',
      );
      expect(
        siteKeyFor('https://www。bücher。de/').host,
        'www.xn--bcher-kva.de',
      );
      expect(
        siteKeyFor('https://www。bücher。de/').isSameSite(
              siteKeyFor('https://www.xn--bcher-kva.de'),
            ),
        isTrue,
      );
    });

    test('handles localhost, IPv4 and IPv6 literals', () {
      final local = siteKeyFor('http://localhost:3000/a');
      expect(local.serialized, 'http://localhost');
      expect(
        siteKeyFor('http://localhost:8080').isSameSite(local),
        isTrue,
      );
      expect(
        isSameSite('http://localhost:3000', 'http://localhost:9999'),
        isTrue,
      );
      expect(
        isCrossOrigin('http://localhost:3000', 'http://localhost:9999'),
        isTrue,
      );

      final ipv4 = siteKeyFor('http://127.0.0.1:8080/');
      expect(ipv4.serialized, 'http://127.0.0.1');
      expect(ipv4.site, '127.0.0.1');
      expect(
        siteKeyFor('http://127.0.0.1:9090').isSameSite(ipv4),
        isTrue,
      );
      expect(
        isSameSite('http://127.0.0.1', 'http://127.0.0.2'),
        isFalse,
      );

      final ipv6 = siteKeyFor('http://[::1]:8080/');
      expect(ipv6.host, '[::1]');
      expect(ipv6.serialized, 'http://[::1]');
      expect(
        isSameSite('http://[::1]:8080', 'http://[::1]:9090'),
        isTrue,
      );
      expect(
        isCrossOrigin('http://[::1]:8080', 'http://[::1]:9090'),
        isTrue,
      );
      expect(
        isSameSite('http://[::1]', 'http://127.0.0.1'),
        isFalse,
      );
    });

    test('treats about/data/file/javascript as opaque origins', () {
      for (final url in [
        'about:blank',
        'data:text/html,hello',
        'javascript:alert(1)',
        'file:///etc/passwd',
        '',
      ]) {
        final key = siteKeyFor(url);
        expect(key.isOpaque, isTrue, reason: url);
        expect(key.isSameSite(siteKeyFor('https://example.com')), isFalse);
      }
      // Anonymous opaque keys are never same-site with each other.
      expect(isSameSite('about:blank', 'about:blank'), isFalse);
      expect(isCrossOrigin('about:blank', 'about:blank'), isTrue);
      expect(
        siteKeyFor('about:blank', opaqueNonce: 'doc-1').isSameSite(
              siteKeyFor('data:text/html,x', opaqueNonce: 'doc-1'),
            ),
        isTrue,
      );
      expect(
        siteKeyFor('about:blank', opaqueNonce: 'doc-1').isSameSite(
              siteKeyFor('about:blank', opaqueNonce: 'doc-2'),
            ),
        isFalse,
      );
    });

    test('derives blob site keys from the inner URL', () {
      final key = siteKeyFor('blob:https://sub.example.com/abc-123');
      expect(key.isOpaque, isFalse);
      expect(key.serialized, 'https://example.com');
    });

    test('origin checks include scheme, host and effective port', () {
      expect(
        isCrossOrigin('https://example.com', 'https://example.com:443'),
        isFalse,
      );
      expect(
        isCrossOrigin('http://example.com:80', 'http://example.com'),
        isFalse,
      );
      expect(
        isCrossOrigin('https://example.com:8443', 'https://example.com'),
        isTrue,
      );
      expect(
        isCrossOrigin('http://example.com', 'https://example.com'),
        isTrue,
      );
      expect(
        isCrossOrigin('https://www.example.com', 'https://api.example.com'),
        isTrue,
      );
      expect(
        isSameSite('https://www.example.com', 'https://api.example.com'),
        isTrue,
      );
      expect(
        canonicalOriginForUrl('HTTPS://Example.COM:443/a?b=1'),
        'https://example.com',
      );
      expect(
        canonicalOriginForUrl('https://example.com:8443/a'),
        'https://example.com:8443',
      );
      expect(canonicalOriginForUrl('about:blank'), isNull);
      expect(isSameOriginValue('https://example.com:443', 'https://EXAMPLE.com'),
          isTrue);
      expect(isSameOriginValue('null', 'null'), isFalse);
      expect(SiteKey.opaqueInvalid().isOpaque, isTrue);
      expect(jsonEncode(siteKeyFor('https://example.com').toJson()),
          contains('https://example.com'));
    });
  });

  group('CrossOriginIsolationContext', () {
    test('requires COOP same-origin and COEP require-corp/credentialless', () {
      final isolated = CrossOriginIsolationContext.fromHeaders({
        'Cross-Origin-Opener-Policy': 'same-origin',
        'Cross-Origin-Embedder-Policy': 'require-corp',
      });
      expect(isolated.crossOriginIsolated, isTrue);
      expect(isolated.allowsSharedArrayBuffer, isTrue);
      expect(isolated.allowsHighResolutionTimers, isTrue);
      expect(isolated.allowsPerformanceMeasureUserAgentSpecificMemory, isTrue);
      expect(isolated.requiresCorpForSubresources, isTrue);
      expect(isolated.capabilities, containsAll(IsolationCapability.values));
      expect(isolated.allows(IsolationCapability.sharedArrayBuffer), isTrue);
      expect(isolated.capabilityDenyReason(IsolationCapability.sharedArrayBuffer),
          isNull);

      final credentialless = CrossOriginIsolationContext.fromHeaderValues(
        coopHeader: 'same-origin',
        coepHeader: 'credentialless',
      );
      expect(credentialless.crossOriginIsolated, isTrue);
      expect(credentialless.requiresCorpForSubresources, isFalse);

      final coopOnly = CrossOriginIsolationContext.fromHeaders({
        'cross-origin-opener-policy': 'same-origin',
      });
      expect(coopOnly.crossOriginIsolated, isFalse);
      expect(coopOnly.capabilities, isEmpty);
      expect(coopOnly.allows(IsolationCapability.sharedArrayBuffer), isFalse);
      expect(coopOnly.capabilityDenyReason(
              IsolationCapability.highResolutionTimers),
          contains('cross-origin isolation'));

      final coepOnly = CrossOriginIsolationContext.fromHeaders({
        'cross-origin-embedder-policy': 'require-corp',
      });
      expect(coepOnly.crossOriginIsolated, isFalse);
      expect(
        CrossOriginIsolationContext.fromBooleans(
          coopSameOrigin: true,
          coepRequireCorp: true,
        ).crossOriginIsolated,
        isTrue,
      );
      expect(
        CrossOriginIsolationContext.fromBooleans(
          coopSameOrigin: false,
          coepRequireCorp: true,
        ).crossOriginIsolated,
        isFalse,
      );
      expect(jsonEncode(isolated.toJson()), contains('require-corp'));
    });

    test('computes frame isolation from ancestor state and frame COEP', () {
      expect(
        CrossOriginIsolationContext.frameCrossOriginIsolated(
          {'cross-origin-embedder-policy': 'require-corp'},
          ancestorCrossOriginIsolated: true,
        ),
        isTrue,
      );
      expect(
        CrossOriginIsolationContext.frameCrossOriginIsolated(
          {'cross-origin-embedder-policy': 'require-corp'},
          ancestorCrossOriginIsolated: false,
        ),
        isFalse,
      );
      expect(
        CrossOriginIsolationContext.frameCrossOriginIsolated(
          {'cross-origin-embedder-policy': 'unsafe-none'},
          ancestorCrossOriginIsolated: true,
        ),
        isFalse,
      );
      expect(
        CrossOriginIsolationContext.frameCrossOriginIsolated(
          const {},
          ancestorCrossOriginIsolated: true,
        ),
        isFalse,
      );
    });
  });

  group('postMessage and COOP helpers', () {
    test('postMessage target origin checks', () {
      expect(
        postMessageAllowed(
          senderOrigin: 'https://a.example',
          targetOriginSpec: 'https://b.example',
          receiverOrigin: 'https://b.example/frame',
        ),
        isTrue,
      );
      expect(
        postMessageAllowed(
          senderOrigin: 'https://a.example',
          targetOriginSpec: 'https://b.example:8443',
          receiverOrigin: 'https://b.example',
        ),
        isFalse,
      );
      expect(
        postMessageAllowed(
          senderOrigin: 'https://a.example',
          targetOriginSpec: 'http://b.example',
          receiverOrigin: 'https://b.example',
        ),
        isFalse,
      );
      expect(
        postMessageAllowed(
          senderOrigin: 'https://a.example',
          targetOriginSpec: '*',
          receiverOrigin: 'https://b.example',
        ),
        isTrue,
      );
      expect(
        postMessageAllowed(
          senderOrigin: 'https://a.example',
          targetOriginSpec: '/',
          receiverOrigin: 'https://a.example:443/x',
        ),
        isTrue,
      );
      expect(
        postMessageAllowed(
          senderOrigin: 'https://a.example',
          targetOriginSpec: '/',
          receiverOrigin: 'https://b.example',
        ),
        isFalse,
      );
      expect(postMessageAllowed(
        senderOrigin: 'https://a.example',
        targetOriginSpec: 'null',
        receiverOrigin: 'null',
      ), isTrue);
      expect(postMessageAllowed(
        senderOrigin: 'https://a.example',
        targetOriginSpec: '',
        receiverOrigin: 'https://a.example',
      ), isFalse);
    });

    test('postMessage sender origin checks are exact and reject wildcards', () {
      expect(
        postMessageSenderAllowed(
          eventOrigin: 'https://a.example',
          expectedSenderOrigin: 'https://a.example:443',
        ),
        isTrue,
      );
      expect(
        postMessageSenderAllowed(
          eventOrigin: 'https://evil.example',
          expectedSenderOrigin: 'https://a.example',
        ),
        isFalse,
      );
      expect(
        postMessageSenderAllowed(
          eventOrigin: 'https://a.example',
          expectedSenderOrigin: '*',
        ),
        isFalse,
      );
      expect(
        postMessageSenderAllowed(
          eventOrigin: 'null',
          expectedSenderOrigin: 'null',
        ),
        isTrue,
      );
      expect(
        postMessageSenderBlockReason(
          eventOrigin: 'https://a.example',
          expectedSenderOrigin: 'https://a.example',
          eventSourceOrigin: 'https://b.example',
        ),
        contains('source origin'),
      );
      expect(
        decidePostMessage(
          senderOrigin: 'https://a.example',
          targetOriginSpec: 'https://b.example',
          receiverOrigin: 'https://b.example',
        ).allowed,
        isTrue,
      );
      final mismatch = decidePostMessage(
        senderOrigin: 'https://a.example',
        targetOriginSpec: 'https://c.example',
        receiverOrigin: 'https://b.example',
      );
      expect(mismatch.allowed, isFalse);
      expect(mismatch.code, SiteIsolationDecisionCode.postMessageTargetMismatch);
      final senderMismatch = decidePostMessage(
        senderOrigin: 'https://a.example',
        targetOriginSpec: 'https://b.example',
        receiverOrigin: 'https://b.example',
        expectedSenderOrigin: 'https://a.example',
        eventOrigin: 'https://evil.example',
      );
      expect(senderMismatch.allowed, isFalse);
      expect(
        senderMismatch.code,
        SiteIsolationDecisionCode.postMessageSenderMismatch,
      );
    });

    test('COOP same-origin severs cross-origin opener; unsafe-none shares', () {
      final shared = evaluateOpenerPolicy(
        documentPolicy: CoopPolicy.unsafeNone,
        openerPolicy: CoopPolicy.unsafeNone,
        sameOrigin: false,
      );
      expect(shared.openerRetained, isTrue);
      expect(shared.browsingContextGroupIsolated, isFalse);

      final severed = evaluateOpenerPolicy(
        documentPolicy: CoopPolicy.sameOrigin,
        openerPolicy: CoopPolicy.unsafeNone,
        sameOrigin: false,
      );
      expect(severed.openerRetained, isFalse);
      expect(severed.browsingContextGroupIsolated, isTrue);

      final sameOrigin = evaluateOpenerPolicy(
        documentPolicy: CoopPolicy.sameOrigin,
        openerPolicy: CoopPolicy.sameOrigin,
        sameOrigin: true,
      );
      expect(sameOrigin.openerRetained, isTrue);
      expect(sameOrigin.browsingContextGroupIsolated, isTrue);

      final popupAllowed = evaluateOpenerPolicy(
        documentPolicy: CoopPolicy.sameOriginAllowPopups,
        openerPolicy: CoopPolicy.unsafeNone,
        sameOrigin: false,
        isPopup: true,
      );
      expect(popupAllowed.openerRetained, isTrue);
      final nonPopup = evaluateOpenerPolicy(
        documentPolicy: CoopPolicy.sameOriginAllowPopups,
        openerPolicy: CoopPolicy.unsafeNone,
        sameOrigin: false,
      );
      expect(nonPopup.openerRetained, isFalse);

      final decision = decideOpenerRelation(
        documentUrl: 'https://b.example/popup',
        openerUrl: 'https://a.example/',
        documentResponseHeaders: {
          'Cross-Origin-Opener-Policy': 'same-origin',
        },
      );
      expect(decision.allowed, isTrue);
      expect(decision.openerRetained, isFalse);
      expect(decision.code, SiteIsolationDecisionCode.openerSevered);
      expect(decision.requiresSeparateProcess, isTrue);
    });
  });

  group('Frame embedding and permission decisions', () {
    test('same-site frames may share, cross-site frames require isolation', () {
      final same = decideFrameEmbedding(
        frameUrl: 'https://static.example.com/frame',
        ancestorUrl: 'https://www.example.com/',
      );
      expect(same.allowed, isTrue);
      expect(same.crossSite, isFalse);
      expect(same.requiresSeparateProcess, isFalse);

      final cross = decideFrameEmbedding(
        frameUrl: 'https://ads.other.net/frame',
        ancestorUrl: 'https://www.example.com/',
      );
      expect(cross.allowed, isTrue);
      expect(cross.crossSite, isTrue);
      expect(cross.requiresSeparateProcess, isTrue);

      final deniedByXfo = decideFrameEmbedding(
        frameUrl: 'https://b.example/frame',
        ancestorUrl: 'https://a.example/',
        frameResponseHeaders: {'X-Frame-Options': 'DENY'},
      );
      expect(deniedByXfo.allowed, isFalse);
      expect(
        deniedByXfo.code,
        SiteIsolationDecisionCode.frameAncestorsBlocked,
      );

      final sameOriginXfo = decideFrameEmbedding(
        frameUrl: 'https://a.example/frame',
        ancestorUrl: 'https://a.example/',
        frameResponseHeaders: {'X-Frame-Options': 'SAMEORIGIN'},
      );
      expect(sameOriginXfo.allowed, isTrue);

      final cspDenied = decideFrameEmbedding(
        frameUrl: 'https://b.example/frame',
        ancestorUrl: 'https://a.example/',
        frameResponseHeaders: {
          'Content-Security-Policy': "frame-ancestors 'self'",
        },
      );
      expect(cspDenied.allowed, isFalse);

      final isolatedFrame = decideFrameEmbedding(
        frameUrl: 'https://b.example/frame',
        ancestorUrl: 'https://a.example/',
        frameResponseHeaders: {
          'Cross-Origin-Embedder-Policy': 'require-corp',
        },
        ancestorCrossOriginIsolated: true,
      );
      expect(isolatedFrame.crossOriginIsolated, isTrue);

      final requiresIsolation = decideFrameEmbedding(
        frameUrl: 'https://b.example/frame',
        ancestorUrl: 'https://a.example/',
        requireCrossOriginIsolation: true,
      );
      expect(requiresIsolation.allowed, isFalse);
      expect(
        requiresIsolation.code,
        SiteIsolationDecisionCode.crossOriginIsolationRequired,
      );
    });

    test('site permission checks honor grants and Permissions-Policy', () {
      final granted = decideSitePermission(
        origin: 'https://example.com',
        permission: 'camera',
        grantedPermissions: const ['camera'],
      );
      expect(granted.allowed, isTrue);

      final notGranted = decideSitePermission(
        origin: 'https://example.com',
        permission: 'camera',
        grantedPermissions: const ['microphone'],
      );
      expect(notGranted.allowed, isFalse);
      expect(
        notGranted.code,
        SiteIsolationDecisionCode.permissionNotGranted,
      );

      final policyBlocked = decideSitePermission(
        origin: 'https://example.com',
        permission: 'camera',
        grantedPermissions: const ['camera'],
        permissionsPolicyHeader: 'camera=()',
        selfOrigin: 'https://example.com',
      );
      expect(policyBlocked.allowed, isFalse);
      expect(
        policyBlocked.code,
        SiteIsolationDecisionCode.permissionsPolicyBlocked,
      );

      final policyAllowed = decideSitePermission(
        origin: 'https://example.com',
        permission: 'camera',
        grantedPermissions: const ['camera'],
        permissionsPolicyHeader: 'camera=(self)',
        selfOrigin: 'https://example.com',
      );
      expect(policyAllowed.allowed, isTrue);

      final clipboard = decideSitePermission(
        origin: 'https://example.com',
        permission: 'clipboard',
        grantedPermissions: const ['clipboard'],
      );
      expect(clipboard.allowed, isTrue);

      final invalid = decideSitePermission(
        origin: '',
        permission: 'camera',
        grantedPermissions: const ['camera'],
      );
      expect(invalid.allowed, isFalse);
      expect(invalid.code, SiteIsolationDecisionCode.invalidUrl);
      expect(jsonEncode(granted.toJson()), contains('"allowed":true'));
    });
  });

  group('SiteInstanceManager', () {
    test('isolates cross-site iframes and reuses same-site processes', () {
      var now = DateTime.utc(2026, 1, 1, 12);
      final events = <SiteIsolationEvent>[];
      final manager = SiteInstanceManager(clock: () => now);
      manager.addListener(events.add);

      final top = manager.assign(
        url: 'https://www.example.com/',
        documentId: 'top',
        tabId: 'tab1',
      );
      expect(top.processId, greaterThan(0));
      expect(top.siteKey.serialized, 'https://example.com');
      expect(top.isCrossSiteFrame, isFalse);
      expect(manager.processCount, 1);
      expect(manager.siteCount, 1);
      expect(manager.documentCount, 1);
      expect(manager.processIdForUrl('https://www.example.com/'), top.processId);
      expect(manager.urlToProcess['https://www.example.com/'], top.processId);

      final sameSiteNav = manager.assign(
        url: 'https://api.example.com/v1',
        documentId: 'top2',
        tabId: 'tab2',
      );
      expect(sameSiteNav.processId, top.processId);
      expect(manager.processCount, 1);
      expect(manager.documentCount, 2);
      expect(
        manager.processById(top.processId)!.navigationCount,
        2,
      );

      final crossFrame = manager.assign(
        url: 'https://ads.other.net/frame',
        documentId: 'frame-cross',
        tabId: 'tab1',
        parentDocumentId: 'top',
      );
      expect(crossFrame.processId, isNot(top.processId));
      expect(crossFrame.isCrossSiteFrame, isTrue);
      expect(manager.processCount, 2);
      expect(manager.siteCount, 2);
      expect(manager.documentById('frame-cross'), crossFrame);

      final sameSiteFrame = manager.assign(
        url: 'https://static.example.com/widget',
        documentId: 'frame-same',
        tabId: 'tab1',
        parentDocumentId: 'top',
      );
      expect(sameSiteFrame.processId, top.processId);
      expect(sameSiteFrame.isCrossSiteFrame, isFalse);
      expect(manager.processCount, 2);

      expect(
        events.where((e) => e.type == SiteIsolationEventType.processCreated),
        hasLength(2),
      );
      expect(
        events.where((e) => e.type == SiteIsolationEventType.processReused),
        isNotEmpty,
      );
    });

    test('processPerTab does not share same-site processes across tabs', () {
      final manager = SiteInstanceManager(model: ProcessModel.processPerTab);
      final tab1 = manager.assign(
        url: 'https://example.com/',
        documentId: 'tab1-top',
        tabId: 'tab1',
      );
      final tab2 = manager.assign(
        url: 'https://example.com/',
        documentId: 'tab2-top',
        tabId: 'tab2',
      );
      expect(tab2.processId, isNot(tab1.processId));
      expect(manager.processCount, 2);

      final tab1SameSite = manager.assign(
        url: 'https://www.example.com/frame',
        documentId: 'tab1-frame',
        tabId: 'tab1',
        parentDocumentId: 'tab1-top',
      );
      expect(tab1SameSite.processId, tab1.processId);

      final tab1CrossSite = manager.assign(
        url: 'https://other.net/frame',
        documentId: 'tab1-cross',
        tabId: 'tab1',
        parentDocumentId: 'tab1-top',
      );
      expect(tab1CrossSite.processId, isNot(tab1.processId));
      expect(tab1CrossSite.processId, isNot(tab2.processId));
      expect(manager.processCount, 3);
      expect(
        manager.processById(tab1CrossSite.processId)!.tabId,
        'tab1',
      );
    });

    test('isolates opaque origins per document unless nonce is shared', () {
      final manager = SiteInstanceManager();
      final about = manager.assign(url: 'about:blank', documentId: 'about');
      final data = manager.assign(
        url: 'data:text/html,<p>hi</p>',
        documentId: 'data',
      );
      expect(about.siteKey.isOpaque, isTrue);
      expect(data.siteKey.isOpaque, isTrue);
      expect(about.siteKey.serialized, isNot(data.siteKey.serialized));
      expect(about.processId, isNot(data.processId));
      expect(manager.processCount, 2);

      final sharedNonce1 = manager.assign(
        url: 'about:srcdoc',
        documentId: 'srcdoc-1',
        opaqueNonce: 'sandbox-1',
      );
      final sharedNonce2 = manager.assign(
        url: 'data:text/html,<p>frame</p>',
        documentId: 'srcdoc-2',
        opaqueNonce: 'sandbox-1',
      );
      expect(sharedNonce1.siteKey.serialized, 'opaque:sandbox-1');
      expect(sharedNonce2.processId, sharedNonce1.processId);
      expect(
        manager.events.where(
          (e) => e.type == SiteIsolationEventType.opaqueOriginIsolated,
        ),
        hasLength(2),
      );
    });

    test('evictOnClose kills processes when their last document closes', () {
      final manager = SiteInstanceManager(
        reusePolicy: ProcessReusePolicy.evictOnClose,
      );
      final assignment = manager.assign(
        url: 'https://example.com/',
        documentId: 'doc',
      );
      expect(manager.processCount, 1);
      expect(manager.closeDocument('doc'), isTrue);
      expect(manager.closeDocument('doc'), isFalse);
      expect(manager.processCount, 0);
      expect(manager.documentCount, 0);
      expect(manager.urlToProcess, isEmpty);
      expect(
        manager.events.any((e) =>
            e.type == SiteIsolationEventType.processEvicted &&
            e.processId == assignment.processId),
        isTrue,
      );
    });

    test('reuseWithinIdleTimeout reuses warm processes and evicts expired ones',
        () {
      var now = DateTime.utc(2026, 1, 1, 12);
      final manager = SiteInstanceManager(
        reusePolicy: ProcessReusePolicy.reuseWithinIdleTimeout,
        idleTimeout: const Duration(seconds: 30),
        clock: () => now,
      );
      final first = manager.assign(
        url: 'https://example.com/',
        documentId: 'a1',
      );
      manager.closeDocument('a1');
      expect(manager.processById(first.processId)!.isIdle, isTrue);

      now = now.add(const Duration(seconds: 10));
      final warm = manager.assign(
        url: 'https://example.com/a2',
        documentId: 'a2',
      );
      expect(warm.processId, first.processId);

      manager.closeDocument('a2');
      now = now.add(const Duration(seconds: 31));
      final fresh = manager.assign(
        url: 'https://example.com/a3',
        documentId: 'a3',
      );
      expect(fresh.processId, isNot(first.processId));
      expect(manager.processCount, 1);
      expect(
        manager.events.any((e) =>
            e.type == SiteIsolationEventType.processEvicted &&
            e.message == 'idleTimeoutExpired'),
        isTrue,
      );
    });

    test('evictIdle removes expired idle processes but keeps active ones', () {
      var now = DateTime.utc(2026, 1, 1, 12);
      final manager = SiteInstanceManager(
        idleTimeout: const Duration(seconds: 30),
        clock: () => now,
      );
      final active = manager.assign(
        url: 'https://a.example/',
        documentId: 'a',
      );
      final idle = manager.assign(
        url: 'https://b.example/',
        documentId: 'b',
      );
      manager.closeDocument('b');
      expect(manager.idleProcessCount, 1);
      expect(manager.evictIdle(now: now.add(const Duration(seconds: 10))), 0);
      expect(manager.processById(idle.processId), isNotNull);
      expect(
        manager.evictIdle(now: now.add(const Duration(seconds: 31))),
        1,
      );
      expect(manager.processById(idle.processId), isNull);
      expect(manager.processById(active.processId), isNotNull);
      expect(manager.processCount, 1);
      expect(manager.killProcess(active.processId), isFalse);
      expect(manager.killProcess(active.processId, force: true), isTrue);
      expect(manager.documentCount, 0);
      expect(manager.processCount, 0);
    });

    test('maxProcesses evicts idle LRU or rejects when all active', () {
      final manager = SiteInstanceManager(maxProcesses: 2);
      final a = manager.assign(url: 'https://a.example/', documentId: 'a');
      final b = manager.assign(url: 'https://b.example/', documentId: 'b');
      expect(manager.processCount, 2);

      expect(
        () => manager.assign(url: 'https://c.example/', documentId: 'c'),
        throwsA(isA<ProcessLimitExceededException>()),
      );
      expect(
        manager.events.any((e) => e.type == SiteIsolationEventType.limitReached),
        isTrue,
      );
      expect(manager.processCount, 2);

      // Closing A makes its process idle, allowing eviction for C.
      manager.closeDocument('a');
      final c = manager.assign(url: 'https://c.example/', documentId: 'c');
      expect(c.processId, isNot(a.processId));
      expect(c.processId, isNot(b.processId));
      expect(manager.processById(a.processId), isNull);
      expect(manager.processById(b.processId), isNotNull);
      expect(manager.processCount, 2);
      expect(manager.siteCount, 2);
    });

    test('allowActiveEviction kills LRU active process at the limit', () {
      final manager = SiteInstanceManager(
        maxProcesses: 1,
        allowActiveEviction: true,
      );
      final a = manager.assign(url: 'https://a.example/', documentId: 'a');
      final b = manager.assign(url: 'https://b.example/', documentId: 'b');
      expect(manager.processById(a.processId), isNull);
      expect(manager.processById(b.processId), isNotNull);
      expect(manager.documentById('a'), isNull);
      expect(manager.documentCount, 1);
    });

    test('handles COOP/COEP cross-origin isolation flags per document/frame',
        () {
      final manager = SiteInstanceManager();
      final isolatedHeaders = {
        'Cross-Origin-Opener-Policy': 'same-origin',
        'Cross-Origin-Embedder-Policy': 'require-corp',
      };
      final top = manager.assign(
        url: 'https://example.com/',
        documentId: 'top',
        responseHeaders: isolatedHeaders,
      );
      expect(top.crossOriginIsolated, isTrue);
      expect(
        manager.processById(top.processId)!.anyCrossOriginIsolated,
        isTrue,
      );

      final plain = manager.assign(
        url: 'https://example.com/other',
        documentId: 'plain',
      );
      expect(plain.processId, top.processId);
      expect(plain.crossOriginIsolated, isFalse);
      expect(
        manager
            .processById(top.processId)!
            .crossOriginIsolatedDocumentCount,
        1,
      );

      final isolatedFrame = manager.assign(
        url: 'https://frame.other/f',
        documentId: 'iso-frame',
        parentDocumentId: 'top',
        responseHeaders: {
          'Cross-Origin-Embedder-Policy': 'require-corp',
        },
      );
      expect(isolatedFrame.crossOriginIsolated, isTrue);
      expect(isolatedFrame.processId, isNot(top.processId));

      final plainFrame = manager.assign(
        url: 'https://frame.other/f2',
        documentId: 'plain-frame',
        parentDocumentId: 'plain',
        responseHeaders: {
          'Cross-Origin-Opener-Policy': 'same-origin',
          'Cross-Origin-Embedder-Policy': 'require-corp',
        },
      );
      expect(plainFrame.crossOriginIsolated, isFalse);

      final explicit = manager.assign(
        url: 'https://explicit.example/',
        documentId: 'explicit',
        crossOriginIsolated: true,
      );
      expect(explicit.crossOriginIsolated, isTrue);
      final explicitFrame = manager.assign(
        url: 'https://explicit.example/frame',
        documentId: 'explicit-frame',
        parentDocumentId: 'explicit',
        crossOriginIsolated: true,
      );
      expect(explicitFrame.crossOriginIsolated, isTrue);
      expect(explicitFrame.processId, explicit.processId);
    });

    test('navigation with same documentId replaces old assignment', () {
      final manager = SiteInstanceManager();
      final first = manager.assign(
        url: 'https://example.com/one',
        documentId: 'tab-doc',
        tabId: 't1',
      );
      final second = manager.assign(
        url: 'https://other.net/two',
        documentId: 'tab-doc',
        tabId: 't1',
      );
      expect(second.processId, isNot(first.processId));
      expect(manager.documentCount, 1);
      expect(manager.documentById('tab-doc')!.url, 'https://other.net/two');
      expect(manager.processById(first.processId)!.isIdle, isTrue);
      expect(manager.urlToProcess.containsKey('https://example.com/one'), isFalse);
      // The idle same-site process is still a live reuse candidate.
      expect(manager.processIdForUrl('https://example.com/one'), first.processId);
      expect(manager.processIdForUrl('https://other.net/two'), second.processId);
      expect(manager.urlToProcess['https://other.net/two'], second.processId);
    });

    test('snapshot JSON is deterministic and complete', () {
      final manager = SiteInstanceManager(maxProcesses: 5);
      manager.assign(url: 'https://example.com/a', documentId: 'a', tabId: 't');
      manager.assign(
        url: 'https://ads.other.net/f',
        documentId: 'f',
        parentDocumentId: 'a',
      );
      final snapshot = manager.snapshot();
      expect(snapshot['model'], 'processPerSite');
      expect(snapshot['maxProcesses'], 5);
      expect(snapshot['processCount'], 2);
      expect(snapshot['siteCount'], 2);
      expect(snapshot['documentCount'], 2);
      expect(snapshot['sites'], ['https://example.com', 'https://other.net']);
      expect((snapshot['processes'] as List), hasLength(2));
      expect((snapshot['assignments'] as List), hasLength(2));
      expect(snapshot['urlToProcess'], isA<Map>());
      final decoded = jsonDecode(manager.snapshotJson()) as Map<String, dynamic>;
      expect(decoded['processes'], isA<List>());
      expect(decoded['events'], isA<List>());
      expect((snapshot['processes'] as List).first, contains('siteKey'));
    });
  });

  group('SandboxPolicy defaults and capabilities', () {
    test('every platform has restrictive defaults for all roles', () {
      for (final platform in SandboxPlatform.values) {
        final policy = SandboxPolicy.defaults(platform);
        expect(policy.platform, platform);
        expect(policy.validate(), isEmpty, reason: platform.name);
        expect(policy.isValid, isTrue);
        expect(policy.profiles.keys,
            containsAll([ProcessRole.browser, ProcessRole.renderer, ProcessRole.gpu]));

        final renderer = policy.profileFor(ProcessRole.renderer);
        expect(renderer.platform, platform);
        expect(renderer.role, ProcessRole.renderer);
        expect(renderer.capabilities.network, isFalse);
        expect(renderer.networkViaBroker, isTrue);
        expect(renderer.capabilities.filesystemRead, isTrue);
        expect(renderer.capabilities.filesystemReadPaths, isNotEmpty);
        expect(renderer.capabilities.filesystemWrite, isFalse);
        expect(renderer.filesystemWriteViaBroker, isTrue);
        expect(renderer.capabilities.camera, isFalse);
        expect(renderer.capabilities.microphone, isFalse);
        expect(renderer.capabilities.geolocation, isFalse);
        expect(renderer.capabilities.notifications, isFalse);
        expect(renderer.capabilities.media, isFalse);
        expect(renderer.capabilities.clipboardRead, isFalse);
        expect(renderer.capabilities.clipboardWrite, isFalse);
        expect(renderer.capabilities.gpu, isFalse);
        expect(renderer.capabilities.sharedMemory, isFalse);
        expect(renderer.grantableCapabilities, contains(SandboxCapability.camera));
        expect(renderer.grantableCapabilities, contains(SandboxCapability.microphone));
        expect(renderer.grantableCapabilities, isNot(contains(SandboxCapability.network)));
        expect(renderer.grantableCapabilities, isNot(contains(SandboxCapability.filesystemWrite)));
        expect(renderer.grantableCapabilities, isNot(contains(SandboxCapability.gpu)));

        final browser = policy.profileFor(ProcessRole.browser);
        expect(browser.capabilities.network, isTrue);
        expect(browser.capabilities.filesystemWrite, isTrue);
        expect(browser.capabilities.filesystemWritePaths, isNotEmpty);
        expect(browser.capabilities.clipboardRead, isTrue);
        expect(browser.capabilities.clipboardWrite, isTrue);
        expect(browser.capabilities.media, isTrue);
        expect(browser.capabilities.notifications, isTrue);
        expect(browser.capabilities.gpu, isTrue);
        expect(browser.capabilities.sharedMemory, isTrue);
        expect(browser.capabilities.camera, isFalse);

        final gpu = policy.profileFor(ProcessRole.gpu);
        expect(gpu.capabilities.gpu, isTrue);
        expect(gpu.capabilities.sharedMemory, isTrue);
        expect(gpu.capabilities.network, isFalse);
        expect(gpu.capabilities.filesystemWrite, isFalse);
        expect(gpu.capabilities.clipboard, isFalse);
        expect(gpu.capabilities.camera, isFalse);
        expect(gpu.grantableCapabilities, isEmpty);
      }
    });

    test('platform-specific sandbox flags reflect each OS', () {
      final linux = SandboxPolicy.defaults(SandboxPlatform.linux);
      final linuxRenderer = linux.profileFor(ProcessRole.renderer);
      expect(linuxRenderer.seccomp, isTrue);
      expect(linuxRenderer.noNewPrivs, isTrue);
      expect(linuxRenderer.dropAllCapabilities, isTrue);
      expect(linuxRenderer.userNamespace, isTrue);
      expect(linuxRenderer.networkNamespace, isTrue);
      expect(linuxRenderer.mountNamespace, isTrue);
      expect(linuxRenderer.pidNamespace, isTrue);
      expect(linuxRenderer.ipcNamespace, isTrue);
      expect(linuxRenderer.utsNamespace, isTrue);
      expect(linuxRenderer.cgroupNamespace, isTrue);
      expect(linuxRenderer.jobObject, isFalse);
      expect(linuxRenderer.namespaceNames,
          ['user', 'network', 'mount', 'pid', 'ipc', 'uts', 'cgroup']);
      expect(linux.profileFor(ProcessRole.browser).seccomp, isTrue);
      expect(linux.profileFor(ProcessRole.browser).userNamespace, isFalse);
      expect(linux.profileFor(ProcessRole.browser).networkNamespace, isFalse);
      expect(linux.profileFor(ProcessRole.gpu).seccomp, isTrue);
      expect(linux.profileFor(ProcessRole.gpu).networkNamespace, isTrue);

      final android = SandboxPolicy.defaults(SandboxPlatform.android);
      expect(android.profileFor(ProcessRole.renderer).isolatedProcess, isTrue);
      expect(android.profileFor(ProcessRole.renderer).seccomp, isTrue);
      expect(android.profileFor(ProcessRole.renderer).noNewPrivs, isTrue);
      expect(android.profileFor(ProcessRole.gpu).isolatedProcess, isTrue);

      final windows = SandboxPolicy.defaults(SandboxPlatform.windows);
      final winRenderer = windows.profileFor(ProcessRole.renderer);
      expect(winRenderer.jobObject, isTrue);
      expect(winRenderer.lowIntegrity, isTrue);
      expect(winRenderer.appContainer, isTrue);
      expect(winRenderer.seccomp, isFalse);
      expect(winRenderer.userNamespace, isFalse);
      expect(windows.profileFor(ProcessRole.gpu).jobObject, isTrue);
      expect(windows.profileFor(ProcessRole.gpu).lowIntegrity, isTrue);

      for (final apple in [SandboxPlatform.macos, SandboxPlatform.ios]) {
        final policy = SandboxPolicy.defaults(apple);
        expect(policy.profileFor(ProcessRole.renderer).appSandbox, isTrue);
        expect(policy.profileFor(ProcessRole.renderer).seccomp, isFalse);
        expect(policy.profileFor(ProcessRole.gpu).appSandbox, isTrue);
      }
      expect(
        SandboxPolicy.defaults(SandboxPlatform.ios)
            .profileFor(ProcessRole.browser)
            .appSandbox,
        isTrue,
      );
    });

    test('effectiveCapabilities gates permissions and never escalates', () {
      final policy = SandboxPolicy.defaults(SandboxPlatform.linux);
      final renderer = policy.profileFor(ProcessRole.renderer);

      final none = policy.effectiveCapabilities(ProcessRole.renderer, const []);
      expect(none.camera, isFalse);
      expect(none.microphone, isFalse);
      expect(none.geolocation, isFalse);
      expect(none.notifications, isFalse);
      expect(none.clipboardRead, isFalse);
      expect(none.clipboardWrite, isFalse);
      expect(none.media, isFalse);
      expect(none.sharedMemory, isFalse);
      expect(none.network, isFalse);
      expect(none.filesystemWrite, isFalse);
      expect(none.gpu, isFalse);
      expect(none.filesystemRead, isTrue);

      final granted = policy.effectiveCapabilities(
        ProcessRole.renderer,
        const [
          'camera',
          'microphone',
          'clipboard',
          'autoplay',
          'crossOriginIsolated',
          // Attempts to escalate below must be ignored.
          'network',
          'filesystemWrite',
          'filesystemRead',
          'gpu',
          'unknown-permission',
        ],
      );
      expect(granted.camera, isTrue);
      expect(granted.microphone, isTrue);
      expect(granted.clipboardRead, isTrue);
      expect(granted.clipboardWrite, isTrue);
      expect(granted.media, isTrue);
      expect(granted.sharedMemory, isTrue);
      expect(granted.geolocation, isFalse);
      expect(granted.notifications, isFalse);
      expect(granted.network, isFalse);
      expect(granted.filesystemWrite, isFalse);
      expect(granted.gpu, isFalse);
      expect(
        renderer.allows(SandboxCapability.camera),
        isFalse,
      );
      expect(
        renderer.allows(
          SandboxCapability.camera,
          grantedPermissions: const ['camera'],
        ),
        isTrue,
      );
      expect(
        renderer.allows(
          SandboxCapability.filesystemWrite,
          grantedPermissions: const ['filesystemWrite'],
        ),
        isFalse,
      );
      expect(
        policy.allows(
          ProcessRole.renderer,
          SandboxCapability.clipboardRead,
          grantedPermissions: const ['clipboard-read'],
        ),
        isTrue,
      );
      expect(
        policy.allows(
          ProcessRole.renderer,
          SandboxCapability.clipboardWrite,
          grantedPermissions: const ['clipboard-read'],
        ),
        isFalse,
      );

      final browser = policy.effectiveCapabilities(
        ProcessRole.browser,
        const ['camera'],
      );
      expect(browser.network, isTrue);
      expect(browser.filesystemWrite, isTrue);
      expect(browser.camera, isTrue);
      expect(browser.microphone, isFalse);
      expect(policy.allowsNetworkViaBroker(ProcessRole.renderer), isTrue);
      expect(policy.allowsNetworkViaBroker(ProcessRole.browser), isFalse);
      expect(
        policy.allowsFilesystemWriteViaBroker(ProcessRole.renderer),
        isTrue,
      );
    });

    test('validation and normalization reject unsafe/relative paths', () {
      final raw = SandboxProfile(
        platform: SandboxPlatform.linux,
        role: ProcessRole.renderer,
        capabilities: SandboxCapabilities(
          network: true,
          filesystemRead: true,
          filesystemReadPaths: const [
            '/usr//lib/./x/',
            'relative/path',
            '/usr/share/fonts',
            '/usr/share/fonts',
            '/tmp/../etc',
          ],
          filesystemWrite: true,
          filesystemWritePaths: const ['/etc/passwd', '/tmp/downloads/'],
          camera: true,
        ),
        grantableCapabilities: const {
          SandboxCapability.network,
          SandboxCapability.filesystemWrite,
          SandboxCapability.camera,
        },
      );
      final issues = raw.validate();
      expect(issues, isNotEmpty);
      expect(issues.any((e) => e.contains('sensitive filesystem write path')),
          isTrue);
      expect(issues.any((e) => e.contains('must be absolute')), isTrue);
      expect(issues.any((e) => e.contains('cannot be granted')), isTrue);
      expect(issues.any((e) => e.contains('direct network')), isTrue);

      final normalized = raw.normalized();
      expect(normalized.capabilities.filesystemReadPaths,
          ['/usr/lib/x', '/usr/share/fonts']);
      expect(normalized.capabilities.filesystemWritePaths, ['/etc/passwd', '/tmp/downloads']);
      expect(normalized.grantableCapabilities,
          {SandboxCapability.camera});
      // Normalization does not silently add missing least-privilege flags.
      expect(normalized.validate(), isNotEmpty);

      final safe = SandboxPolicy.defaults(SandboxPlatform.linux)
          .profileFor(ProcessRole.renderer)
          .normalized();
      expect(safe.validate(), isEmpty);
      expect(safe.capabilities.filesystemReadPaths, isNotEmpty);
    });

    test('profile and policy JSON round trip', () {
      final policy = SandboxPolicy.defaults(SandboxPlatform.linux);
      final renderer = policy.profileFor(ProcessRole.renderer);
      final profileJson = jsonDecode(jsonEncode(renderer.toJson()))
          as Map<String, dynamic>;
      final restoredProfile = SandboxProfile.fromJson(profileJson);
      expect(restoredProfile.toJson(), renderer.toJson());
      expect(restoredProfile.platform, SandboxPlatform.linux);
      expect(restoredProfile.role, ProcessRole.renderer);
      expect(restoredProfile.capabilities.filesystemReadPaths,
          renderer.capabilities.filesystemReadPaths);
      expect(restoredProfile.networkViaBroker, isTrue);
      expect(restoredProfile.noNewPrivs, isTrue);
      expect(restoredProfile.userNamespace, isTrue);
      expect(restoredProfile.seccompProfile, 'rust_browser_renderer');

      final policyJson = jsonDecode(jsonEncode(policy.toJson()))
          as Map<String, dynamic>;
      final restoredPolicy = SandboxPolicy.fromJson(policyJson);
      expect(restoredPolicy.platform, SandboxPlatform.linux);
      expect(restoredPolicy.validate(), isEmpty);
      expect(restoredPolicy.toJson(), policy.toJson());
      expect(
        () => SandboxProfile.fromJson({...profileJson, 'platform': 'nope'}),
        throwsFormatException,
      );
    });

    test('generates descriptive Linux seccomp/namespace config and args', () {
      final policy = SandboxPolicy.defaults(SandboxPlatform.linux);
      final rendererConfig =
          policy.linuxSeccompNamespaceConfig(ProcessRole.renderer);
      expect(rendererConfig['descriptiveOnly'], isTrue);
      expect(rendererConfig['kind'], 'pseudo-sandbox-profile');
      expect(rendererConfig['applicableToLinux'], isTrue);
      expect(rendererConfig['noNewPrivs'], isTrue);
      final seccomp = rendererConfig['seccomp'] as Map<String, dynamic>;
      expect(seccomp['enabled'], isTrue);
      expect(seccomp['defaultAction'], 'SCMP_ACT_ERRNO');
      expect(seccomp['defaultErrnoRet'], 'EPERM');
      final syscalls = seccomp['syscalls'] as List;
      final allow = (syscalls[0] as Map)['names'] as List;
      final deny = (syscalls[1] as Map)['names'] as List;
      expect(allow, contains('read'));
      expect(allow, isNot(contains('socket')));
      expect(deny, containsAll(['ptrace', 'mount', 'bpf', 'socket', 'connect']));
      expect(rendererConfig['namespaces'],
          containsAll(['user', 'network', 'mount', 'pid', 'ipc', 'uts', 'cgroup']));
      final caps = rendererConfig['capabilities'] as Map;
      expect(caps['bounding'], isEmpty);
      expect((rendererConfig['filesystem'] as Map)['writePaths'], isEmpty);
      expect((rendererConfig['filesystem'] as Map)['writeViaBroker'], isTrue);
      expect((rendererConfig['network'] as Map)['direct'], isFalse);
      expect((rendererConfig['network'] as Map)['viaBroker'], isTrue);

      final browserConfig =
          policy.linuxSeccompNamespaceConfig(ProcessRole.browser);
      final browserAllow =
          (((browserConfig['seccomp'] as Map)['syscalls'] as List)[0]
              as Map)['names'] as List;
      expect(browserAllow, containsAll(['socket', 'connect', 'openat']));
      expect(browserConfig['namespaces'], isNot(contains('network')));
      final gpuAllow = (((policy
                  .linuxSeccompNamespaceConfig(ProcessRole.gpu)['seccomp']
              as Map)['syscalls'] as List)[0] as Map)['names'] as List;
      expect(gpuAllow, containsAll(['ioctl', 'memfd_create']));

      final rendererArgs =
          policy.linuxSandboxArgs(ProcessRole.renderer, executable: 'engine');
      expect(rendererArgs, containsAll([
        '--role=renderer',
        '--no-new-privs',
        '--drop-all-capabilities',
        '--seccomp-profile=rust_browser_renderer',
        '--unshare-user',
        '--unshare-net',
        '--unshare-mount',
        '--unshare-pid',
        '--unshare-ipc',
        '--unshare-uts',
        '--unshare-cgroup',
        '--network-via-broker',
        '--filesystem-write-via-broker',
        '--die-with-parent',
        '--',
        'engine',
      ]));
      expect(rendererArgs, contains('--ro-bind'));
      expect(rendererArgs, isNot(contains('--bind')));

      final browserArgs = policy.linuxSandboxArgs(ProcessRole.browser);
      expect(browserArgs, contains('--role=browser'));
      expect(browserArgs, isNot(contains('--unshare-net')));
      expect(browserArgs, contains('--bind'));
      expect(browserArgs, contains('/tmp'));

      final script = policy.linuxSandboxScript(ProcessRole.renderer);
      expect(script, startsWith('#!/bin/sh'));
      expect(script, contains('DESCRIPTIVE PSEUDO-PROFILE ONLY'));
      expect(script, contains('set -eu'));
      expect(script, contains('exec bwrap'));
      expect(script, contains('--unshare-net'));
      expect(script, contains('--seccomp-profile=rust_browser_renderer'));
      expect(script, contains('rust_browser_engine'));
      // Should still be valid JSON when combined for tooling.
      final json = jsonDecode(
        policy.linuxSandboxScriptJson(ProcessRole.renderer),
      ) as Map<String, dynamic>;
      expect(json['config'], isA<Map>());
      expect(json['args'], isA<List>());
      expect(json['script'], isA<String>());
    });
  });

  group('SandboxEnforcer', () {
    late DateTime now;
    late SandboxPolicy policy;
    late InMemorySandboxBackend backend;
    late SandboxEnforcer enforcer;

    setUp(() {
      now = DateTime.utc(2026, 2, 1, 10);
      policy = SandboxPolicy.defaults(SandboxPlatform.linux);
      backend = InMemorySandboxBackend();
      enforcer = SandboxEnforcer(
        policy: policy,
        backend: backend,
        clock: () => now,
      );
    });

    SandboxLaunchRequest rendererRequest({
      int processId = 100,
      String? origin,
      Set<SandboxCapability> requested = const {},
      bool usesNetworkBroker = true,
    }) {
      return SandboxLaunchRequest(
        processId: processId,
        role: ProcessRole.renderer,
        origin: origin,
        requestedCapabilities: requested,
        usesNetworkBroker: usesNetworkBroker,
        executable: 'rust_browser_engine',
        args: const ['--type=renderer'],
      );
    }

    test('allows least-privilege renderer launch and applies backend profile',
        () async {
      final request = rendererRequest(
        origin: 'https://example.com',
        requested: const {SandboxCapability.filesystemRead},
      );
      final decision = await enforcer.launch(request);
      expect(decision.allowed, isTrue);
      expect(decision.reason, isNull);
      expect(decision.profile, policy.profileFor(ProcessRole.renderer));
      expect(decision.effectiveCapabilities.network, isFalse);
      expect(backend.appliedProfiles.keys, [100]);
      expect(backend.appliedProfiles[100]!.role, ProcessRole.renderer);
      expect(backend.appliedRequests.single['role'], 'renderer');
      expect(enforcer.activeProfiles.keys, [100]);
      expect(enforcer.auditLog.last.action, 'launch');
      expect(enforcer.auditLog.last.allowed, isTrue);
      expect(enforcer.auditLog.last.backend, 'in-memory');

      final verified = enforcer.verifyLaunch(rendererRequest(processId: 101));
      expect(verified.allowed, isTrue);
      expect(enforcer.activeProfiles.containsKey(101), isFalse);
      expect(enforcer.auditLog.last.action, 'verify');
      expect(jsonEncode(decision.toJson()), contains('"allowed":true'));
      expect(jsonEncode(request.toJson()), contains('"role":"renderer"'));
      final snapshot = jsonDecode(enforcer.snapshotJson()) as Map<String, dynamic>;
      expect(snapshot['platform'], 'linux');
      expect((snapshot['audit'] as List), isNotEmpty);
    });

    test('rejects impossible escalation versus missing permissions', () async {
      final directNetwork = await enforcer.launch(rendererRequest(
        processId: 1,
        origin: 'https://example.com',
        requested: const {SandboxCapability.network},
      ));
      expect(directNetwork.allowed, isFalse);
      expect(directNetwork.reason, SandboxDenialReason.escalationRejected);
      expect(directNetwork.detail, contains('network'));
      expect(directNetwork.deniedCapabilities, {SandboxCapability.network});
      expect(backend.appliedProfiles, isEmpty);

      final write = await enforcer.launch(rendererRequest(
        processId: 2,
        origin: 'https://example.com',
        requested: const {SandboxCapability.filesystemWrite},
      ));
      expect(write.allowed, isFalse);
      expect(write.reason, SandboxDenialReason.escalationRejected);
      expect(write.detail, contains('filesystemWrite'));

      final camera = await enforcer.launch(rendererRequest(
        processId: 3,
        origin: 'https://example.com',
        requested: const {SandboxCapability.camera},
      ));
      expect(camera.allowed, isFalse);
      expect(camera.reason, SandboxDenialReason.capabilityNotGranted);
      expect(camera.detail, contains('camera'));
      expect(camera.deniedCapabilities, {SandboxCapability.camera});

      // Even with a camera grant, a simultaneous filesystemWrite escalation
      // wins and is rejected.
      enforcer.grantPermission(
        'https://example.com',
        SandboxCapability.camera,
        const Duration(minutes: 5),
      );
      final mixed = await enforcer.launch(rendererRequest(
        processId: 4,
        origin: 'https://example.com',
        requested: const {
          SandboxCapability.camera,
          SandboxCapability.filesystemWrite,
        },
      ));
      expect(mixed.allowed, isFalse);
      expect(mixed.reason, SandboxDenialReason.escalationRejected);
    });

    test('rejects broker misuse and unsupported platform/role/profile/backend',
        () async {
      final noBroker = await enforcer.launch(rendererRequest(
        processId: 1,
        origin: 'https://example.com',
        usesNetworkBroker: false,
        requested: const {}, // offline renderer without broker is allowed.
      ));
      expect(noBroker.allowed, isTrue);

      final browserBroker = await enforcer.launch(SandboxLaunchRequest(
        processId: 2,
        role: ProcessRole.browser,
        usesNetworkBroker: true,
      ));
      expect(browserBroker.allowed, isFalse);
      expect(browserBroker.reason, SandboxDenialReason.escalationRejected);

      final missingRolePolicy = SandboxPolicy(
        platform: SandboxPlatform.linux,
        profiles: {
          ProcessRole.renderer: policy.profileFor(ProcessRole.renderer),
        },
      );
      final roleEnforcer = SandboxEnforcer(
        policy: missingRolePolicy,
        backend: InMemorySandboxBackend(),
        clock: () => now,
      );
      final unsupportedRole = await roleEnforcer.launch(SandboxLaunchRequest(
        processId: 1,
        role: ProcessRole.gpu,
      ));
      expect(unsupportedRole.allowed, isFalse);
      expect(unsupportedRole.reason, SandboxDenialReason.unsupportedRole);

      final windowsPolicy = SandboxPolicy.defaults(SandboxPlatform.windows);
      final linuxOnlyBackend = InMemorySandboxBackend(
        supportedPlatforms: const {SandboxPlatform.linux},
      );
      final platformEnforcer = SandboxEnforcer(
        policy: windowsPolicy,
        backend: linuxOnlyBackend,
      );
      final unsupportedPlatform =
          await platformEnforcer.launch(SandboxLaunchRequest(
        processId: 1,
        role: ProcessRole.renderer,
      ));
      expect(unsupportedPlatform.allowed, isFalse);
      expect(unsupportedPlatform.reason, SandboxDenialReason.unsupportedPlatform);

      final mismatchedPlatform = await enforcer.launch(SandboxLaunchRequest(
        processId: 3,
        role: ProcessRole.renderer,
        platform: SandboxPlatform.windows,
      ));
      expect(mismatchedPlatform.allowed, isFalse);
      expect(
        mismatchedPlatform.reason,
        SandboxDenialReason.unsupportedPlatform,
      );

      final invalidProfile = SandboxProfile(
        platform: SandboxPlatform.linux,
        role: ProcessRole.renderer,
        capabilities: SandboxCapabilities(network: true),
        seccomp: true,
        noNewPrivs: true,
        dropAllCapabilities: true,
        mountNamespace: true,
        pidNamespace: true,
      );
      expect(invalidProfile.validate(), isNotEmpty);
      final invalidPolicy = SandboxPolicy(
        platform: SandboxPlatform.linux,
        profiles: {ProcessRole.renderer: invalidProfile},
      );
      final invalidEnforcer = SandboxEnforcer(
        policy: invalidPolicy,
        backend: InMemorySandboxBackend(),
        clock: () => now,
      );
      final invalidDecision = await invalidEnforcer.launch(
        SandboxLaunchRequest(processId: 1, role: ProcessRole.renderer),
      );
      expect(invalidDecision.allowed, isFalse);
      expect(invalidDecision.reason, SandboxDenialReason.invalidProfile);
      expect(invalidDecision.validationErrors, isNotEmpty);
      expect(jsonEncode(invalidDecision.toJson()),
          contains('validationErrors'));

      final zeroPid = await enforcer.launch(SandboxLaunchRequest(
        processId: 0,
        role: ProcessRole.renderer,
      ));
      expect(zeroPid.allowed, isFalse);
      expect(zeroPid.reason, SandboxDenialReason.invalidRequest);
    });

    test('permission grants are origin-scoped, expiring and revocable', () async {
      enforcer.grantPermission(
        'HTTPS://Example.COM:443/path',
        SandboxCapability.camera,
        const Duration(minutes: 5),
      );
      expect(
        enforcer.isPermissionGranted(
          'https://example.com',
          SandboxCapability.camera,
        ),
        isTrue,
      );
      expect(
        enforcer.isPermissionGranted(
          'https://other.example',
          SandboxCapability.camera,
        ),
        isFalse,
      );
      expect(
        enforcer.grantedPermissionsFor('https://example.com'),
        ['camera'],
      );

      final allowed = await enforcer.launch(rendererRequest(
        processId: 10,
        origin: 'https://example.com',
        requested: const {SandboxCapability.camera},
      ));
      expect(allowed.allowed, isTrue);
      expect(allowed.effectiveCapabilities.camera, isTrue);

      final otherOrigin = await enforcer.launch(rendererRequest(
        processId: 11,
        origin: 'https://other.example',
        requested: const {SandboxCapability.camera},
      ));
      expect(otherOrigin.allowed, isFalse);
      expect(otherOrigin.reason, SandboxDenialReason.capabilityNotGranted);

      // Advance to exactly the expiry instant: the grant is expired.
      now = now.add(const Duration(minutes: 5));
      expect(
        enforcer.isPermissionGranted(
          'https://example.com',
          SandboxCapability.camera,
        ),
        isFalse,
      );
      expect(
        enforcer.grantedPermissionsFor('https://example.com'),
        isEmpty,
      );
      final expired = await enforcer.launch(rendererRequest(
        processId: 12,
        origin: 'https://example.com',
        requested: const {SandboxCapability.camera},
      ));
      expect(expired.allowed, isFalse);
      expect(expired.reason, SandboxDenialReason.capabilityNotGranted);
      expect(
        enforcer.auditLog.any((e) => e.action == 'permissionExpired'),
        isTrue,
      );

      // Fresh grant then revoke.
      enforcer.grantPermission(
        'https://example.com',
        SandboxCapability.microphone,
        const Duration(minutes: 1),
      );
      final micBefore = await enforcer.launch(rendererRequest(
        processId: 13,
        origin: 'https://example.com',
        requested: const {SandboxCapability.microphone},
      ));
      expect(micBefore.allowed, isTrue);
      expect(
        await enforcer.revokePermission(
          'https://example.com',
          SandboxCapability.microphone,
        ),
        isTrue,
      );
      expect(
        backend.revokedCapabilities.any((e) =>
            e['processId'] == 13 && e['capability'] == 'microphone'),
        isTrue,
      );
      expect(
        await enforcer.revokePermission(
          'https://example.com',
          SandboxCapability.microphone,
        ),
        isFalse,
      );
      final micAfter = await enforcer.launch(rendererRequest(
        processId: 14,
        origin: 'https://example.com',
        requested: const {SandboxCapability.microphone},
      ));
      expect(micAfter.allowed, isFalse);
      expect(micAfter.reason, SandboxDenialReason.capabilityNotGranted);
      expect(
        enforcer.auditLog.any((e) =>
            e.action == 'permissionRevoke' && e.allowed),
        isTrue,
      );

      enforcer.grantPermission(
        'https://example.com',
        SandboxCapability.geolocation,
        const Duration(minutes: 1),
      );
      enforcer.grantPermission(
        'https://example.com',
        SandboxCapability.notifications,
        const Duration(minutes: 1),
      );
      expect(await enforcer.revokeAllPermissions('https://example.com'), 2);
    });

    test('granting OS-level capabilities is rejected as escalation', () {
      for (final capability in [
        SandboxCapability.network,
        SandboxCapability.filesystemRead,
        SandboxCapability.filesystemWrite,
        SandboxCapability.gpu,
      ]) {
        expect(
          () => enforcer.grantPermission(
            'https://example.com',
            capability,
            const Duration(minutes: 1),
          ),
          throwsA(isA<SandboxEscalationException>()),
          reason: capability.name,
        );
      }
      expect(
        enforcer.auditLog.any((e) =>
            e.action == 'permissionGrant' &&
            !e.allowed &&
            e.reason == SandboxDenialReason.escalationRejected),
        isTrue,
      );
      expect(
        () => enforcer.grantPermission(
          'https://example.com',
          SandboxCapability.camera,
          Duration.zero,
        ),
        throwsArgumentError,
      );
      expect(
        () => enforcer.grantPermission(
          'https://example.com',
          SandboxCapability.camera,
          const Duration(seconds: -1),
        ),
        throwsArgumentError,
      );
      expect(
        () => enforcer.grantPermission(
          '',
          SandboxCapability.camera,
          const Duration(minutes: 1),
        ),
        throwsArgumentError,
      );
    });

    test('browser and gpu roles receive role-appropriate capabilities',
        () async {
      final browser = await enforcer.launch(SandboxLaunchRequest(
        processId: 200,
        role: ProcessRole.browser,
        origin: 'https://example.com',
        requestedCapabilities: const {
          SandboxCapability.network,
          SandboxCapability.filesystemRead,
          SandboxCapability.filesystemWrite,
          SandboxCapability.clipboardRead,
          SandboxCapability.clipboardWrite,
          SandboxCapability.media,
          SandboxCapability.notifications,
          SandboxCapability.gpu,
          SandboxCapability.sharedMemory,
        },
      ));
      expect(browser.allowed, isTrue);
      expect(browser.effectiveCapabilities.network, isTrue);

      final browserCamera = await enforcer.launch(SandboxLaunchRequest(
        processId: 201,
        role: ProcessRole.browser,
        origin: 'https://example.com',
        requestedCapabilities: const {SandboxCapability.camera},
      ));
      expect(browserCamera.allowed, isFalse);
      expect(browserCamera.reason, SandboxDenialReason.capabilityNotGranted);

      final gpu = await enforcer.launch(SandboxLaunchRequest(
        processId: 202,
        role: ProcessRole.gpu,
        requestedCapabilities: const {
          SandboxCapability.gpu,
          SandboxCapability.sharedMemory,
        },
      ));
      expect(gpu.allowed, isTrue);
      expect(gpu.effectiveCapabilities.gpu, isTrue);
      expect(gpu.effectiveCapabilities.network, isFalse);

      final gpuNetwork = await enforcer.launch(SandboxLaunchRequest(
        processId: 203,
        role: ProcessRole.gpu,
        requestedCapabilities: const {SandboxCapability.network},
      ));
      expect(gpuNetwork.allowed, isFalse);
      expect(gpuNetwork.reason, SandboxDenialReason.escalationRejected);

      final gpuCamera = await enforcer.launch(SandboxLaunchRequest(
        processId: 204,
        role: ProcessRole.gpu,
        origin: 'https://example.com',
        requestedCapabilities: const {SandboxCapability.camera},
      ));
      expect(gpuCamera.allowed, isFalse);
      expect(gpuCamera.reason, SandboxDenialReason.escalationRejected);
    });

    test('handles duplicate active processes, backend failure and termination',
        () async {
      final first = await enforcer.launch(rendererRequest(processId: 300));
      expect(first.allowed, isTrue);
      final duplicate = await enforcer.launch(rendererRequest(processId: 300));
      expect(duplicate.allowed, isFalse);
      expect(duplicate.reason, SandboxDenialReason.invalidRequest);

      backend.failNextApply = true;
      final failed = await enforcer.launch(rendererRequest(processId: 301));
      expect(failed.allowed, isFalse);
      expect(failed.reason, SandboxDenialReason.backendFailure);
      expect(failed.detail, contains('apply failure'));
      expect(enforcer.activeProfiles.containsKey(301), isFalse);

      expect(await enforcer.terminateProcess(300), isTrue);
      expect(backend.terminatedProcessIds, contains(300));
      expect(enforcer.activeProfiles.containsKey(300), isFalse);
      expect(await enforcer.terminateProcess(300), isFalse);
      expect(enforcer.auditLog.last.action, 'terminate');

      final relaunched =
          await enforcer.launch(rendererRequest(processId: 300));
      expect(relaunched.allowed, isTrue);
    });
  });
}
