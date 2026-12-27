// SDP (RFC 4566) parser/serializer and a compact WebRTC offer/answer helper.
//
// Implemented:
//   - session lines v/o/s/t/c and media lines m/c with arbitrary a=
//   - ICE attributes: ice-ufrag, ice-pwd, fingerprint, candidate, mid, setup,
//     rtcp-mux, rtcp-rsize, end-of-candidates
//   - direction attributes sendrecv / sendonly / recvonly / inactive
//   - RTP codec mapping: rtpmap, fmtp, static payload type catalog and
//     offer/answer codec + direction negotiation
//
// The offer/answer builder is deliberately small (no simulcast/SSRC/FEC
// negotiation, no SDP munging); it produces deterministic, parseable SDP with
// host candidates embedded as `a=candidate:` lines.

import 'ice.dart';
import 'srtp.dart';

class SdpException implements Exception {
  final String message;
  const SdpException(this.message);

  @override
  String toString() => 'SdpException: $message';
}

enum SdpDirection { sendrecv, sendonly, recvonly, inactive }

class SdpAttribute {
  final String name;
  final String? value;

  const SdpAttribute(this.name, [this.value]);

  String toLine() => value == null ? 'a=$name' : 'a=$name:$value';

  static SdpAttribute parse(String raw) {
    final idx = raw.indexOf(':');
    if (idx < 0) return SdpAttribute(raw);
    return SdpAttribute(raw.substring(0, idx), raw.substring(idx + 1));
  }

  @override
  String toString() => toLine();

  @override
  bool operator ==(Object other) =>
      other is SdpAttribute && other.name == name && other.value == value;

  @override
  int get hashCode => Object.hash(name, value);
}

class SdpConnection {
  final String netType;
  final String addrType;
  final String address;

  const SdpConnection({
    this.netType = 'IN',
    this.addrType = 'IP4',
    required this.address,
  });

  String toLine() => 'c=$netType $addrType $address';

  static SdpConnection parse(String raw) {
    final parts = raw.trim().split(RegExp(r'\s+'));
    if (parts.length < 3) {
      throw SdpException('invalid c= line: $raw');
    }
    return SdpConnection(
      netType: parts[0],
      addrType: parts[1],
      address: parts[2],
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SdpConnection &&
      other.netType == netType &&
      other.addrType == addrType &&
      other.address == address;

  @override
  int get hashCode => Object.hash(netType, addrType, address);
}

class SdpOrigin {
  final String username;
  final int sessionId;
  final int sessionVersion;
  final String netType;
  final String addrType;
  final String address;

  const SdpOrigin({
    this.username = '-',
    required this.sessionId,
    required this.sessionVersion,
    this.netType = 'IN',
    this.addrType = 'IP4',
    this.address = '127.0.0.1',
  });

  String toLine() =>
      'o=$username $sessionId $sessionVersion $netType $addrType $address';

  static SdpOrigin parse(String raw) {
    final p = raw.trim().split(RegExp(r'\s+'));
    if (p.length < 6) throw SdpException('invalid o= line: $raw');
    final sid = int.tryParse(p[1]);
    final sver = int.tryParse(p[2]);
    if (sid == null || sver == null) {
      throw SdpException('invalid o= session id/version: $raw');
    }
    return SdpOrigin(
      username: p[0],
      sessionId: sid,
      sessionVersion: sver,
      netType: p[3],
      addrType: p[4],
      address: p[5],
    );
  }
}

class SdpTiming {
  final int start;
  final int stop;

  const SdpTiming({this.start = 0, this.stop = 0});

  String toLine() => 't=$start $stop';

  static SdpTiming parse(String raw) {
    final p = raw.trim().split(RegExp(r'\s+'));
    if (p.length < 2) throw SdpException('invalid t= line: $raw');
    final start = int.tryParse(p[0]);
    final stop = int.tryParse(p[1]);
    if (start == null || stop == null) {
      throw SdpException('invalid t= values: $raw');
    }
    return SdpTiming(start: start, stop: stop);
  }
}

class SdpFingerprint {
  final String algorithm;
  final String value;

  const SdpFingerprint(this.algorithm, this.value);

  String get attributeValue => '$algorithm $value';

  static SdpFingerprint parse(String raw) {
    final p = raw.trim().split(RegExp(r'\s+'));
    if (p.length < 2) throw SdpException('invalid fingerprint: $raw');
    return SdpFingerprint(p[0].toLowerCase(), p[1].toUpperCase());
  }

  @override
  bool operator ==(Object other) =>
      other is SdpFingerprint &&
      other.algorithm == algorithm &&
      other.value == value;

  @override
  int get hashCode => Object.hash(algorithm, value);
}

/// SDP `a=use_srtp:` attribute (RFC 5764 / RFC 7714 profile names).
class SdpUseSrtp {
  final List<int> profiles;
  final String? mki;

  const SdpUseSrtp({required this.profiles, this.mki});

  String get attributeValue {
    final names = <String>[];
    for (final id in profiles) {
      final profile = SrtpProtectionProfile.byIanaId(id);
      names
          .add(profile?.sdpName ?? '0x${id.toRadixString(16).padLeft(4, '0')}');
    }
    final base = names.join(' ');
    if (mki == null || mki!.isEmpty) return base;
    return '$base;mki=$mki';
  }

  static SdpUseSrtp parse(String raw) {
    var body = raw.trim();
    String? mki;
    final semi = body.indexOf(';');
    if (semi >= 0) {
      final tail = body.substring(semi + 1).trim();
      body = body.substring(0, semi).trim();
      for (final part in tail.split(';')) {
        final kv = part.trim().split('=');
        if (kv.length == 2 && kv[0].trim().toLowerCase() == 'mki') {
          mki = kv[1].trim();
        }
      }
    }
    final profiles = <int>[];
    for (final token in body.split(RegExp(r'[\s,]+'))) {
      if (token.isEmpty) continue;
      final byName = SrtpProtectionProfile.bySdpName(token);
      if (byName != null) {
        profiles.add(byName.ianaId);
        continue;
      }
      final parsed = int.tryParse(
        token.startsWith('0x') || token.startsWith('0X')
            ? token.substring(2)
            : token,
        radix: 16,
      );
      if (parsed == null) {
        throw SdpException('invalid use_srtp profile: $token');
      }
      profiles.add(parsed & 0xffff);
    }
    return SdpUseSrtp(profiles: profiles, mki: mki);
  }

  /// Picks the first local profile offered by the remote side.
  static int? negotiate(List<int> remoteProfiles, List<int> localProfiles) {
    for (final local in localProfiles) {
      if (remoteProfiles.contains(local)) return local;
    }
    return null;
  }
}

class SdpRtpMap {
  final int payloadType;
  final String encodingName;
  final int clockRate;
  final int? channels;
  final String? extra;

  const SdpRtpMap({
    required this.payloadType,
    required this.encodingName,
    required this.clockRate,
    this.channels,
    this.extra,
  });

  String get attributeValue {
    final sb = StringBuffer('$payloadType $encodingName/$clockRate');
    if (channels != null) sb.write('/$channels');
    if (extra != null && extra!.isNotEmpty) sb.write(' $extra');
    return sb.toString();
  }

  bool matches(SdpCodec codec) =>
      encodingName.toLowerCase() == codec.encodingName.toLowerCase() &&
      clockRate == codec.clockRate &&
      (channels ?? 1) == codec.channels;

  static SdpRtpMap parse(String raw) {
    final p = raw.trim().split(RegExp(r'\s+'));
    if (p.length < 2) throw SdpException('invalid rtpmap: $raw');
    final pt = int.tryParse(p[0]);
    if (pt == null) throw SdpException('invalid rtpmap payload type: $raw');
    final spec = p[1].split('/');
    if (spec.length < 2) throw SdpException('invalid rtpmap encoding: $raw');
    final clock = int.tryParse(spec[1]);
    if (clock == null) throw SdpException('invalid rtpmap clock rate: $raw');
    int? channels;
    if (spec.length >= 3) {
      channels = int.tryParse(spec[2]);
      if (channels == null) {
        throw SdpException('invalid rtpmap channels: $raw');
      }
    }
    final extra = p.length > 2 ? p.sublist(2).join(' ') : null;
    return SdpRtpMap(
      payloadType: pt,
      encodingName: spec[0],
      clockRate: clock,
      channels: channels,
      extra: extra,
    );
  }
}

class SdpFmtp {
  final int payloadType;
  final String parameters;

  const SdpFmtp({required this.payloadType, required this.parameters});

  String get attributeValue => '$payloadType $parameters';

  static SdpFmtp parse(String raw) {
    final trimmed = raw.trim();
    final sp = trimmed.indexOf(' ');
    if (sp < 0) throw SdpException('invalid fmtp: $raw');
    final pt = int.tryParse(trimmed.substring(0, sp));
    if (pt == null) throw SdpException('invalid fmtp payload type: $raw');
    return SdpFmtp(payloadType: pt, parameters: trimmed.substring(sp + 1));
  }
}

/// Combined codec description for one RTP payload type.
class SdpCodec {
  final int payloadType;
  final String encodingName;
  final int clockRate;
  final int channels;
  final String? fmtp;

  const SdpCodec({
    required this.payloadType,
    required this.encodingName,
    required this.clockRate,
    this.channels = 1,
    this.fmtp,
  });

  static const SdpCodec pcmu = SdpCodec(
    payloadType: 0,
    encodingName: 'PCMU',
    clockRate: 8000,
  );
  static const SdpCodec pcma = SdpCodec(
    payloadType: 8,
    encodingName: 'PCMA',
    clockRate: 8000,
  );
  static const SdpCodec g722 = SdpCodec(
    payloadType: 9,
    encodingName: 'G722',
    clockRate: 8000,
  );
  static const SdpCodec opus = SdpCodec(
    payloadType: 111,
    encodingName: 'opus',
    clockRate: 48000,
    channels: 2,
    fmtp: 'minptime=10;useinbandfec=1',
  );
  static const SdpCodec vp8 = SdpCodec(
    payloadType: 96,
    encodingName: 'VP8',
    clockRate: 90000,
  );
  static const SdpCodec vp9 = SdpCodec(
    payloadType: 98,
    encodingName: 'VP9',
    clockRate: 90000,
  );
  static const SdpCodec h264 = SdpCodec(
    payloadType: 102,
    encodingName: 'H264',
    clockRate: 90000,
  );
  static const SdpCodec telephoneEvent = SdpCodec(
    payloadType: 101,
    encodingName: 'telephone-event',
    clockRate: 8000,
  );

  static const List<SdpCodec> defaultAudioCodecs = <SdpCodec>[
    pcmu,
    pcma,
    opus,
  ];
  static const List<SdpCodec> defaultVideoCodecs = <SdpCodec>[vp8];

  static const Map<int, SdpCodec> staticPayloadTypes = <int, SdpCodec>{
    0: pcmu,
    8: pcma,
    9: g722,
  };

  bool sameEncoding(SdpCodec other) =>
      encodingName.toLowerCase() == other.encodingName.toLowerCase() &&
      clockRate == other.clockRate &&
      channels == other.channels;

  SdpRtpMap toRtpMap() => SdpRtpMap(
        payloadType: payloadType,
        encodingName: encodingName,
        clockRate: clockRate,
        channels: channels > 1 ? channels : null,
      );
}

/// One `m=` media section and its attributes.
class SdpMediaDescription {
  final String media;
  final int port;
  final String protocol;
  final List<String> formats;
  SdpConnection? connection;
  final List<SdpAttribute> attributes;

  SdpMediaDescription({
    required this.media,
    required this.port,
    required this.protocol,
    required List<String> formats,
    this.connection,
    List<SdpAttribute> attributes = const <SdpAttribute>[],
  })  : formats = List<String>.from(formats),
        attributes = List<SdpAttribute>.from(attributes);

  String? attributeValue(String name) {
    for (final a in attributes) {
      if (a.name == name) return a.value ?? '';
    }
    return null;
  }

  bool hasAttribute(String name) => attributes.any((a) => a.name == name);

  void addAttribute(String name, [String? value]) {
    attributes.add(SdpAttribute(name, value));
  }

  void setAttribute(String name, String? value) {
    attributes.removeWhere((a) => a.name == name);
    attributes.add(SdpAttribute(name, value));
  }

  SdpDirection? get directionAttribute {
    for (final a in attributes) {
      for (final d in SdpDirection.values) {
        if (a.name == d.name) return d;
      }
    }
    return null;
  }

  SdpDirection get direction => directionAttribute ?? SdpDirection.sendrecv;

  set direction(SdpDirection value) {
    attributes.removeWhere(
      (a) => SdpDirection.values.any((d) => d.name == a.name),
    );
    attributes.add(SdpAttribute(value.name));
  }

  String? get mid => attributeValue('mid');
  String? get iceUfrag => attributeValue('ice-ufrag');
  String? get icePwd => attributeValue('ice-pwd');
  String? get setup => attributeValue('setup');

  SdpUseSrtp? get useSrtp {
    final raw = attributeValue('use_srtp');
    return raw == null ? null : SdpUseSrtp.parse(raw);
  }

  List<int> get srtpProfiles => useSrtp?.profiles ?? const <int>[];

  SdpFingerprint? get fingerprint {
    final raw = attributeValue('fingerprint');
    return raw == null ? null : SdpFingerprint.parse(raw);
  }

  List<IceCandidate> get iceCandidates {
    final out = <IceCandidate>[];
    for (final a in attributes) {
      if (a.name != 'candidate') continue;
      final v = a.value;
      if (v == null || v.isEmpty) continue;
      try {
        out.add(IceCandidate.parse('candidate:$v'));
      } on IceException {
        // Ignore malformed candidate lines rather than rejecting the SDP.
      }
    }
    return out;
  }

  List<SdpRtpMap> get rtpmaps {
    final out = <SdpRtpMap>[];
    for (final a in attributes) {
      if (a.name == 'rtpmap' && a.value != null) {
        out.add(SdpRtpMap.parse(a.value!));
      }
    }
    return out;
  }

  SdpRtpMap? rtpmapFor(int payloadType) {
    for (final r in rtpmaps) {
      if (r.payloadType == payloadType) return r;
    }
    return null;
  }

  List<SdpFmtp> get fmtps {
    final out = <SdpFmtp>[];
    for (final a in attributes) {
      if (a.name == 'fmtp' && a.value != null) {
        out.add(SdpFmtp.parse(a.value!));
      }
    }
    return out;
  }

  String? fmtpFor(int payloadType) {
    for (final f in fmtps) {
      if (f.payloadType == payloadType) return f.parameters;
    }
    return null;
  }

  /// Resolves all declared formats to codecs (rtpmap or static table).
  List<SdpCodec> get codecs {
    final out = <SdpCodec>[];
    for (final fmt in formats) {
      final pt = int.tryParse(fmt);
      if (pt == null) continue;
      final map = rtpmapFor(pt);
      final staticCodec = SdpCodec.staticPayloadTypes[pt];
      if (map != null) {
        out.add(
          SdpCodec(
            payloadType: pt,
            encodingName: map.encodingName,
            clockRate: map.clockRate,
            channels: map.channels ?? 1,
            fmtp: fmtpFor(pt) ?? staticCodec?.fmtp,
          ),
        );
      } else if (staticCodec != null) {
        out.add(
          SdpCodec(
            payloadType: pt,
            encodingName: staticCodec.encodingName,
            clockRate: staticCodec.clockRate,
            channels: staticCodec.channels,
            fmtp: fmtpFor(pt),
          ),
        );
      }
    }
    return out;
  }

  SdpCodec? codecForPayloadType(int pt) {
    for (final c in codecs) {
      if (c.payloadType == pt) return c;
    }
    return null;
  }

  SdpCodec? codecByName(String name) {
    for (final c in codecs) {
      if (c.encodingName.toLowerCase() == name.toLowerCase()) return c;
    }
    return null;
  }

  /// Serializes the `m=` line and media-level attributes.
  List<String> toLines() {
    final lines = <String>[
      'm=$media $port $protocol ${formats.join(' ')}',
    ];
    if (connection != null) lines.add(connection!.toLine());
    for (final a in attributes) {
      lines.add(a.toLine());
    }
    return lines;
  }
}

/// Full SDP session description.
class SdpSession {
  int version;
  SdpOrigin origin;
  String sessionName;
  SdpTiming timing;
  SdpConnection? connection;
  final List<SdpAttribute> attributes;
  final List<SdpMediaDescription> media;

  SdpSession({
    this.version = 0,
    required this.origin,
    this.sessionName = '-',
    this.timing = const SdpTiming(),
    this.connection,
    List<SdpAttribute> attributes = const <SdpAttribute>[],
    List<SdpMediaDescription> media = const <SdpMediaDescription>[],
  })  : attributes = List<SdpAttribute>.from(attributes),
        media = List<SdpMediaDescription>.from(media);

  String? sessionAttributeValue(String name) {
    for (final a in attributes) {
      if (a.name == name) return a.value ?? '';
    }
    return null;
  }

  String? get iceUfrag => sessionAttributeValue('ice-ufrag');
  String? get icePwd => sessionAttributeValue('ice-pwd');
  String? get setup => sessionAttributeValue('setup');

  SdpUseSrtp? get useSrtp {
    final raw = sessionAttributeValue('use_srtp');
    if (raw != null) return SdpUseSrtp.parse(raw);
    for (final m in media) {
      final parsed = m.useSrtp;
      if (parsed != null) return parsed;
    }
    return null;
  }

  List<int> get srtpProfiles => useSrtp?.profiles ?? const <int>[];

  SdpFingerprint? get fingerprint {
    final raw = sessionAttributeValue('fingerprint');
    return raw == null ? null : SdpFingerprint.parse(raw);
  }

  List<IceCandidate> get iceCandidates {
    final out = <IceCandidate>[];
    for (final a in attributes) {
      if (a.name != 'candidate' || a.value == null) continue;
      try {
        out.add(IceCandidate.parse('candidate:${a.value}'));
      } on IceException {
        // ignore malformed
      }
    }
    return out;
  }

  /// Effective ICE credentials, checking session-level then first media.
  String? get effectiveIceUfrag =>
      iceUfrag ?? (media.isNotEmpty ? media.first.iceUfrag : null);
  String? get effectiveIcePwd =>
      icePwd ?? (media.isNotEmpty ? media.first.icePwd : null);

  List<IceCandidate> get allIceCandidates {
    final out = <IceCandidate>[...iceCandidates];
    for (final m in media) {
      out.addAll(m.iceCandidates);
    }
    return out;
  }

  String toSdp() {
    final lines = <String>[
      'v=$version',
      origin.toLine(),
      's=$sessionName',
      timing.toLine(),
      if (connection != null) connection!.toLine(),
      for (final a in attributes) a.toLine(),
    ];
    for (final m in media) {
      lines.addAll(m.toLines());
    }
    return '${lines.join('\r\n')}\r\n';
  }

  @override
  String toString() => toSdp();

  static SdpSession parse(String sdp) {
    final normalized = sdp.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final rawLines = normalized.split('\n');
    int? version;
    SdpOrigin? origin;
    String? sessionName;
    SdpTiming? timing;
    SdpConnection? sessionConnection;
    final sessionAttrs = <SdpAttribute>[];
    final mediaList = <SdpMediaDescription>[];
    SdpMediaDescription? current;

    for (var i = 0; i < rawLines.length; i++) {
      final line = rawLines[i].trim();
      if (line.isEmpty) continue;
      if (line.length < 2 || line[1] != '=') {
        throw SdpException('line ${i + 1} is not <type>=<value>: $line');
      }
      final type = line[0];
      final value = line.substring(2);
      switch (type) {
        case 'v':
          final v = int.tryParse(value.trim());
          if (v == null) throw SdpException('invalid v= line: $line');
          version = v;
          break;
        case 'o':
          origin = SdpOrigin.parse(value);
          break;
        case 's':
          sessionName = value;
          break;
        case 't':
          timing = SdpTiming.parse(value);
          break;
        case 'c':
          final c = SdpConnection.parse(value);
          if (current == null) {
            sessionConnection = c;
          } else {
            current.connection = c;
          }
          break;
        case 'm':
          final parts = value.trim().split(RegExp(r'\s+'));
          if (parts.length < 4) {
            throw SdpException('invalid m= line: $line');
          }
          final portToken = parts[1];
          final port = int.tryParse(portToken.split('/').first);
          if (port == null) {
            throw SdpException('invalid m= port: $line');
          }
          current = SdpMediaDescription(
            media: parts[0],
            port: port,
            protocol: parts[2],
            formats: parts.sublist(3),
          );
          mediaList.add(current);
          break;
        case 'a':
          final attr = SdpAttribute.parse(value);
          if (current == null) {
            sessionAttrs.add(attr);
          } else {
            current.attributes.add(attr);
          }
          break;
        case 'b':
        case 'i':
        case 'u':
        case 'e':
        case 'p':
        case 'z':
        case 'k':
        case 'r':
          // Recognized but not modeled; ignored for compatibility.
          break;
        default:
          throw SdpException('unsupported SDP line type "$type="');
      }
    }

    if (version == null) throw const SdpException('missing v= line');
    if (version != 0) {
      throw SdpException('unsupported SDP version: $version');
    }
    if (origin == null) throw const SdpException('missing o= line');
    if (sessionName == null) throw const SdpException('missing s= line');
    if (timing == null) throw const SdpException('missing t= line');

    return SdpSession(
      version: version,
      origin: origin,
      sessionName: sessionName,
      timing: timing,
      connection: sessionConnection,
      attributes: sessionAttrs,
      media: mediaList,
    );
  }
}

/// Offer/answer helpers over [SdpSession].
class SdpOfferAnswer {
  /// Direction negotiated from an offered direction and the answerer's local
  /// capability direction (RFC 3264 Section 6.1).
  static SdpDirection negotiateDirection(
    SdpDirection offer,
    SdpDirection localCapability,
  ) {
    if (offer == SdpDirection.inactive ||
        localCapability == SdpDirection.inactive) {
      return SdpDirection.inactive;
    }
    bool send;
    bool recv;
    switch (offer) {
      case SdpDirection.sendrecv:
        send = true;
        recv = true;
        break;
      case SdpDirection.sendonly:
        send = false;
        recv = true;
        break;
      case SdpDirection.recvonly:
        send = true;
        recv = false;
        break;
      case SdpDirection.inactive:
        return SdpDirection.inactive;
    }
    final localSend = localCapability == SdpDirection.sendrecv ||
        localCapability == SdpDirection.sendonly;
    final localRecv = localCapability == SdpDirection.sendrecv ||
        localCapability == SdpDirection.recvonly;
    final answerSend = send && localSend;
    final answerRecv = recv && localRecv;
    if (answerSend && answerRecv) return SdpDirection.sendrecv;
    if (answerSend) return SdpDirection.sendonly;
    if (answerRecv) return SdpDirection.recvonly;
    return SdpDirection.inactive;
  }

  static SdpMediaDescription _buildMedia({
    required String kind,
    required int index,
    required String iceUfrag,
    required String icePwd,
    required String fingerprint,
    required String setup,
    required List<IceCandidate> candidates,
    required List<SdpCodec> codecs,
    required SdpDirection direction,
    String? mid,
    String? offerSetup,
    List<int> srtpProfiles = const <int>[],
  }) {
    final formats = codecs.map((c) => '${c.payloadType}').toList();
    final attrs = <SdpAttribute>[
      SdpAttribute('mid', mid ?? '$index'),
      SdpAttribute('ice-ufrag', iceUfrag),
      SdpAttribute('ice-pwd', icePwd),
      SdpAttribute('fingerprint', fingerprint),
      SdpAttribute('setup', setup),
      SdpAttribute('rtcp-mux'),
      SdpAttribute(direction.name),
      if (srtpProfiles.isNotEmpty)
        SdpAttribute(
          'use_srtp',
          SdpUseSrtp(profiles: srtpProfiles).attributeValue,
        ),
      for (final c in codecs)
        SdpAttribute('rtpmap', c.toRtpMap().attributeValue),
      for (final c in codecs)
        if (c.fmtp != null && c.fmtp!.isNotEmpty)
          SdpAttribute('fmtp', '${c.payloadType} ${c.fmtp}'),
      for (final cand in candidates)
        SdpAttribute('candidate', cand.toSdpAttribute()),
    ];
    return SdpMediaDescription(
      media: kind,
      port: 9,
      protocol: kind == 'audio' ? 'UDP/TLS/RTP/SAVPF' : 'UDP/TLS/RTP/SAVPF',
      formats: formats,
      attributes: attrs,
    );
  }

  static SdpSession createOffer({
    required SdpOrigin origin,
    String sessionName = 'rust_browser WebRTC',
    required String iceUfrag,
    required String icePwd,
    required String fingerprint,
    List<IceCandidate> candidates = const <IceCandidate>[],
    String setup = 'actpass',
    List<String> kinds = const <String>['audio', 'video'],
    SdpDirection direction = SdpDirection.sendrecv,
    bool includeVideo = true,
    List<int> srtpProfiles = const <int>[],
  }) {
    final media = <SdpMediaDescription>[];
    var index = 0;
    for (final kind in kinds) {
      if (kind == 'video' && !includeVideo) continue;
      final codecs = kind == 'video'
          ? SdpCodec.defaultVideoCodecs
          : SdpCodec.defaultAudioCodecs;
      media.add(
        _buildMedia(
          kind: kind,
          index: index++,
          iceUfrag: iceUfrag,
          icePwd: icePwd,
          fingerprint: fingerprint,
          setup: setup,
          candidates: candidates,
          codecs: codecs,
          direction: direction,
          srtpProfiles: srtpProfiles,
        ),
      );
    }
    final session = SdpSession(
      origin: origin,
      sessionName: sessionName,
      connection: const SdpConnection(address: '127.0.0.1'),
      attributes: <SdpAttribute>[
        const SdpAttribute('group', 'BUNDLE 0'),
        SdpAttribute('fingerprint', fingerprint),
        SdpAttribute('ice-ufrag', iceUfrag),
        SdpAttribute('ice-pwd', icePwd),
        SdpAttribute('setup', setup),
        SdpAttribute(direction.name),
      ],
      media: media,
    );
    // Rebuild BUNDLE group from actual media mids.
    session.attributes.removeWhere((a) => a.name == 'group');
    if (media.isNotEmpty) {
      final mids = <String>[
        for (var i = 0; i < media.length; i++) media[i].mid ?? '$i',
      ];
      session.attributes.insert(
        0,
        SdpAttribute('group', 'BUNDLE ${mids.join(' ')}'),
      );
    }
    return session;
  }

  static SdpSession createAnswer({
    required SdpSession offer,
    required SdpOrigin origin,
    required String iceUfrag,
    required String icePwd,
    required String fingerprint,
    List<IceCandidate> candidates = const <IceCandidate>[],
    String? setup,
    SdpDirection localCapability = SdpDirection.sendrecv,
    String sessionName = 'rust_browser WebRTC',
    List<SdpCodec>? supportedCodecs,
    List<int> srtpProfiles = const <int>[],
  }) {
    if (offer.media.isEmpty) {
      throw const SdpException('offer has no media sections');
    }
    final supported = supportedCodecs ??
        <SdpCodec>[
          ...SdpCodec.defaultAudioCodecs,
          ...SdpCodec.defaultVideoCodecs,
        ];
    final offerDirection = _sessionDirection(offer);
    final offerSetup = offer.setup ?? offer.media.first.setup ?? 'actpass';
    final answerSetup = setup ??
        (offerSetup == 'active'
            ? 'passive'
            : (offerSetup == 'passive' ? 'active' : 'active'));
    final answerMedia = <SdpMediaDescription>[];
    for (var i = 0; i < offer.media.length; i++) {
      final om = offer.media[i];
      final offeredDirection = om.directionAttribute ?? offerDirection;
      final answerDirection =
          negotiateDirection(offeredDirection, localCapability);
      final offeredCodecs = om.codecs;
      final chosen = <SdpCodec>[];
      for (final offered in offeredCodecs) {
        for (final local in supported) {
          if (offered.sameEncoding(local)) {
            // Keep the offerer's payload type so the answer maps 1:1.
            chosen.add(
              SdpCodec(
                payloadType: offered.payloadType,
                encodingName: offered.encodingName,
                clockRate: offered.clockRate,
                channels: offered.channels,
                fmtp: offered.fmtp ?? local.fmtp,
              ),
            );
            break;
          }
        }
      }
      if (chosen.isEmpty) {
        throw SdpException(
          'no common codec for offered media "${om.media}" '
          '(formats: ${om.formats.join(",")})',
        );
      }
      final offeredSrtp =
          om.srtpProfiles.isNotEmpty ? om.srtpProfiles : offer.srtpProfiles;
      var selectedSrtp = const <int>[];
      if (srtpProfiles.isNotEmpty && offeredSrtp.isNotEmpty) {
        final selected = SdpUseSrtp.negotiate(offeredSrtp, srtpProfiles);
        if (selected == null) {
          throw const SdpException('no mutually supported use_srtp profile');
        }
        selectedSrtp = <int>[selected];
      }
      final media = _buildMedia(
        kind: om.media,
        index: i,
        iceUfrag: iceUfrag,
        icePwd: icePwd,
        fingerprint: fingerprint,
        setup: answerSetup,
        candidates: candidates,
        codecs: chosen,
        direction: answerDirection,
        mid: om.mid ?? '$i',
        offerSetup: offerSetup,
        srtpProfiles: selectedSrtp,
      );
      // Preserve offered rtcp-mux / rtcp-rsize flags if present.
      if (om.hasAttribute('rtcp-mux') && !media.hasAttribute('rtcp-mux')) {
        media.addAttribute('rtcp-mux');
      }
      if (om.hasAttribute('rtcp-rsize')) media.addAttribute('rtcp-rsize');
      answerMedia.add(media);
    }

    final sessionAttrs = <SdpAttribute>[];
    final bundleMids = <String>[
      for (var i = 0; i < answerMedia.length; i++) answerMedia[i].mid ?? '$i',
    ];
    if (bundleMids.isNotEmpty) {
      sessionAttrs.add(SdpAttribute('group', 'BUNDLE ${bundleMids.join(' ')}'));
    }
    sessionAttrs.add(SdpAttribute('fingerprint', fingerprint));
    sessionAttrs.add(SdpAttribute('ice-ufrag', iceUfrag));
    sessionAttrs.add(SdpAttribute('ice-pwd', icePwd));
    sessionAttrs.add(SdpAttribute('setup', answerSetup));

    final answer = SdpSession(
      origin: origin,
      sessionName: sessionName,
      connection: offer.connection ?? const SdpConnection(address: '127.0.0.1'),
      attributes: sessionAttrs,
      media: answerMedia,
    );
    // Bump origin version relative to the offer for a changed description.
    answer.origin = SdpOrigin(
      username: origin.username,
      sessionId: origin.sessionId,
      sessionVersion: origin.sessionVersion,
      netType: origin.netType,
      addrType: origin.addrType,
      address: origin.address,
    );
    return answer;
  }

  static SdpDirection _sessionDirection(SdpSession session) {
    for (final a in session.attributes) {
      for (final d in SdpDirection.values) {
        if (a.name == d.name) return d;
      }
    }
    return SdpDirection.sendrecv;
  }
}
