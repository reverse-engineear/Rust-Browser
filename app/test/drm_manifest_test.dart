import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/drm/drm_downloader.dart';

void main() {
  const manifestUriText = 'https://cdn.test/dash/manifest.mpd';
  const mpd = '''<?xml version="1.0"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT7S">
  <Period duration="PT7S">
    <AdaptationSet mimeType="video/mp4" contentType="video">
      <SegmentTemplate timescale="1000" media="v-\$Time\$.m4s" initialization="v-init.mp4" startNumber="1"/>
      <Representation id="v1" bandwidth="900000" codecs="avc1.64001f">
        <SegmentTimeline>
          <S t="0" d="2000" r="1"/>
          <S t="4000" d="1000" r="-1"/>
        </SegmentTimeline>
      </Representation>
    </AdaptationSet>
    <AdaptationSet mimeType="audio/mp4" contentType="audio">
      <SegmentTemplate timescale="44100" duration="42000" initialization="a-init.mp4" media="a-\$Number\$.m4s" startNumber="1"/>
      <Representation id="a1" bandwidth="128000" codecs="mp4a.40.2"/>
    </AdaptationSet>
  </Period>
</MPD>''';

  test('SegmentTimeline plan: r repeat count and r=-1 until period end', () {
    final plan = buildVideoPlanFromMpd(mpd, Uri.parse(manifestUriText));
    expect(
      plan.map((u) => u.toString()).toList(),
      [
        'https://cdn.test/dash/v-init.mp4',
        'https://cdn.test/dash/v-0.m4s',
        'https://cdn.test/dash/v-2000.m4s',
        'https://cdn.test/dash/v-4000.m4s',
        'https://cdn.test/dash/v-5000.m4s',
        'https://cdn.test/dash/v-6000.m4s',
      ],
    );
  });

  test('audio AdaptationSet picked and duration-based \$Number\$ plan built', () {
    final plan = buildAudioPlanFromMpd(mpd, Uri.parse(manifestUriText));
    // ceil(7 * 44100 / 42000) = ceil(7.35) = 8 segments + init
    expect(plan.length, 9);
    expect(plan.first.toString(), 'https://cdn.test/dash/a-init.mp4');
    expect(plan[1].toString(), 'https://cdn.test/dash/a-1.m4s');
    expect(plan.last.toString(), 'https://cdn.test/dash/a-8.m4s');
  });

  test('SegmentTimeline with r=-1 bounded by next @t and \$Number%05d\$ formatting', () {
    const mpd2 = '''<MPD mediaPresentationDuration="PT10S"><Period>
      <AdaptationSet mimeType="video/mp4">
        <SegmentTemplate timescale="1000" media="seg-\$Number%05d\$.m4s" initialization="init.mp4" startNumber="1"/>
        <Representation id="v" bandwidth="100" codecs="avc1">
          <SegmentTimeline>
            <S t="0" d="1000" r="-1"/>
            <S t="3000" d="1000" r="0"/>
          </SegmentTimeline>
        </Representation>
      </AdaptationSet>
    </Period></MPD>''';
    final plan = buildVideoPlanFromMpd(mpd2, Uri.parse(manifestUriText));
    expect(plan.length, 5); // init + 3 (0,1000,2000) + 1 (3000)
    expect(plan.map((u) => u.uri.path.split('/').last).toList(), [
      'init.mp4',
      'seg-00001.m4s',
      'seg-00002.m4s',
      'seg-00003.m4s',
      'seg-00004.m4s',
    ]);
  });

  test('headers, filename sanitizing and iso8601 durations', () {
    final h = parseHeaderLines('User-Agent: Test/1\nCookie: a=b; c=d\n\nReferer: https://x.test/');
    expect(h['User-Agent'], 'Test/1');
    expect(h['Cookie'], 'a=b; c=d');
    expect(h['Referer'], 'https://x.test/');
    expect(sanitizeFileName('my:video/name'), 'my_video_name.mp4');
    expect(sanitizeFileName('clip.MP4'), 'clip.MP4');
    expect(parseIso8601Duration('PT1H2M3.5S'), closeTo(3723.5, 0.001));
    expect(parseIso8601Duration('PT7S'), 7.0);
    expect(parseIso8601Duration('P0DT0H0M30S'), 30.0);
  });

  test('DASH SegmentList: Initialization + SegmentURL + mediaRange', () {
    const mpdSl = '''<MPD mediaPresentationDuration="PT24S"><Period>
      <AdaptationSet mimeType="video/mp4">
        <Representation id="v" bandwidth="100" codecs="avc1">
          <BaseURL>video/</BaseURL>
          <SegmentList timescale="1" duration="8">
            <Initialization sourceURL="init.mp4"/>
            <SegmentURL media="seg-1.m4s" mediaRange="bytes=0-99"/>
            <SegmentURL media="seg-2.m4s" mediaRange="bytes=100-199"/>
          </SegmentList>
        </Representation>
      </AdaptationSet>
    </Period></MPD>''';
    final plan = buildVideoPlanFromMpd(mpdSl, Uri.parse(manifestUriText));
    expect(plan.map((s) => s.uri.toString()).toList(), [
      'https://cdn.test/dash/video/init.mp4',
      'https://cdn.test/dash/video/seg-1.m4s',
      'https://cdn.test/dash/video/seg-2.m4s',
    ]);
    expect(plan[1].range, 'bytes=0-99');
    expect(plan[2].range, 'bytes=100-199');
  });

  test('DASH multi-Period: match Representation per Period, dedupe init', () {
    const mpdMulti = '''<MPD mediaPresentationDuration="PT8S">
      <Period duration="PT4S">
        <AdaptationSet mimeType="video/mp4" contentType="video">
          <SegmentTemplate timescale="1" duration="2" initialization="init-\$RepresentationID\$.mp4" media="p1-\$Number\$.m4s" startNumber="1"/>
          <Representation id="v720" bandwidth="800000" codecs="avc1.64001f"/>
          <Representation id="v360" bandwidth="400000" codecs="avc1.64001e"/>
        </AdaptationSet>
        <AdaptationSet mimeType="audio/mp4" contentType="audio">
          <SegmentTemplate timescale="1" duration="4" initialization="a-init.mp4" media="a1-\$Number\$.m4s" startNumber="1"/>
          <Representation id="a1" bandwidth="128000" codecs="mp4a.40.2"/>
        </AdaptationSet>
      </Period>
      <Period duration="PT4S">
        <AdaptationSet mimeType="video/mp4" contentType="video">
          <SegmentTemplate timescale="1" duration="2" initialization="init-\$RepresentationID\$.mp4" media="p2-\$Number\$.m4s" startNumber="1"/>
          <Representation id="v720" bandwidth="900000" codecs="avc1.64001f"/>
        </AdaptationSet>
        <AdaptationSet mimeType="audio/mp4" contentType="audio">
          <SegmentTemplate timescale="1" duration="4" initialization="a-init.mp4" media="a2-\$Number\$.m4s" startNumber="1"/>
          <Representation id="a1" bandwidth="128000" codecs="mp4a.40.2"/>
        </AdaptationSet>
      </Period>
    </MPD>''';
    final vp = buildVideoPlanFromMpd(mpdMulti, Uri.parse(manifestUriText));
    expect(vp.map((s) => s.uri.pathSegments.last).toList(), [
      'init-v720.mp4',
      'p1-1.m4s',
      'p1-2.m4s',
      'p2-1.m4s',
      'p2-2.m4s',
    ]);
    final ap = buildAudioPlanFromMpd(mpdMulti, Uri.parse(manifestUriText));
    expect(ap.map((s) => s.uri.pathSegments.last).toList(), [
      'a-init.mp4',
      'a1-1.m4s',
      'a2-1.m4s',
    ]);
  });

  test('HLS master: highest bandwidth variant + DEFAULT audio rendition', () {
    const master = '''#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="low",DEFAULT=NO,AUTOSELECT=YES,URI="audio_low.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="main",DEFAULT=YES,AUTOSELECT=YES,URI="audio_main.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=320x180,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aud"
low/video.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2",AUDIO="aud"
high/video.m3u8
''';
    final m = parseHlsMaster(master, Uri.parse('https://cdn.test/hls/master.m3u8'));
    expect(m.isMaster, isTrue);
    expect(m.videoUri.toString(), 'https://cdn.test/hls/high/video.m3u8');
    expect(m.audioUri.toString(), 'https://cdn.test/hls/audio_main.m3u8');
    expect(m.variantCodecs, contains('mp4a'));
  });

  test('HLS media playlist: key rotation, IV, byte ranges, map, SAMPLE-AES flag', () {
    const media = '''#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:6
#EXT-X-MEDIA-SEQUENCE:5
#EXT-X-MAP:URI="init.mp4",BYTERANGE="720@0"
#EXT-X-KEY:METHOD=AES-128,URI="keys/k1.key",IV=0x0000000000000000000000000000000a
#EXTINF:4.0,
#EXT-X-BYTERANGE:1000@720
a.m4s
#EXTINF:4.0,
b.m4s
#EXT-X-KEY:METHOD=AES-128,URI="keys/k2.key"
#EXTINF:4.0,
c.m4s
#EXT-X-KEY:METHOD=NONE
#EXTINF:4.0,
d.m4s
#EXT-X-ENDLIST
''';
    final pl = parseHlsMediaPlaylist(media, Uri.parse('https://cdn.test/hls/video/playlist.m3u8'));
    expect(pl.hasSampleAes, isFalse);
    expect(pl.isTs, isFalse);
    expect(pl.mapUri.toString(), 'https://cdn.test/hls/video/init.mp4');
    expect(pl.mapRange, 'bytes=0-719');
    expect(pl.segments.length, 4);
    expect(pl.segments[0].sequence, 5);
    expect(pl.segments[0].range, 'bytes=720-1719');
    expect(pl.segments[0].key!.uri.toString(), 'https://cdn.test/hls/video/keys/k1.key');
    expect(pl.segments[0].key!.ivHex, '0x0000000000000000000000000000000a');
    expect(pl.segments[2].key!.uri.toString(), 'https://cdn.test/hls/video/keys/k2.key');
    expect(pl.segments[3].key, isNull);

    const sampleAes = '''#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:3
#EXT-X-KEY:METHOD=SAMPLE-AES,URI="v.key",KEYFORMAT="identity"
#EXT-X-MAP:URI="v_init.mp4"
#EXTINF:3.0,
v_1.m4s
#EXT-X-ENDLIST
''';
    final sa = parseHlsMediaPlaylist(sampleAes, Uri.parse('https://cdn.test/hls/v.m3u8'));
    expect(sa.hasSampleAes, isTrue);
    expect(sa.mapUri.toString(), 'https://cdn.test/hls/v_init.mp4');
    expect(sa.segments.single.key!.method, 'SAMPLE-AES');
    expect(parseHlsAttributes('URI="a,b.m3u8",METHOD=AES-128')['URI'], 'a,b.m3u8');
  });

  test('SegmentBase: sidx parsing and byte-range plan', () {
    final refs = [1000, 2500];
    final boxSize = 32 + 12 * refs.length;
    final data = Uint8List(boxSize);
    final bd = ByteData.sublistView(data);
    bd.setUint32(0, boxSize);
    data.setAll(4, 'sidx'.codeUnits);
    data[8] = 0;
    bd.setUint32(12, 1);
    bd.setUint32(16, 1000);
    bd.setUint32(20, 0);
    bd.setUint32(24, 0);
    bd.setUint16(28, 0);
    bd.setUint16(30, refs.length);
    var off = 32;
    for (final size in refs) {
      bd.setUint32(off, size);
      bd.setUint32(off + 4, 3000);
      bd.setUint32(off + 8, 0);
      off += 12;
    }
    final info = parseSidxBox(data);
    expect(info.boxSize, boxSize);
    expect(info.timescale, 1000);
    expect(info.referenceSizes, refs);
    final plan = segmentBasePlanFromIndex(
      baseUri: Uri.parse('https://cdn.test/dash/video.mp4'),
      initRange: '0-999',
      indexRange: '1000-${1000 + boxSize - 1}',
      indexBytes: data,
    );
    expect(plan.length, 3);
    expect(plan[0].range, 'bytes=0-999');
    expect(plan[1].range, 'bytes=1056-2055'); // 1000 + 56
    expect(plan[2].range, 'bytes=2056-4555');
  });

  test('TTML to WebVTT conversion', () {
    const ttml = '''<?xml version="1.0"?><tt><body><div>
      <p begin="00:00:01.000" end="00:00:03.500">Hello <span>world</span><br/>line two</p>
      <p begin="00:00:04.000" dur="2s">Second &amp; cue</p>
    </div></body></tt>''';
    final vtt = ttmlToVtt(ttml);
    expect(vtt.startsWith('WEBVTT\n\n'), isTrue);
    expect(vtt.contains('00:00:01.000 --> 00:00:03.500'), isTrue);
    expect(vtt.contains('Hello world\nline two'), isTrue);
    expect(vtt.contains('00:00:04.000 --> 00:00:06.000'), isTrue);
    expect(vtt.contains('Second & cue'), isTrue);
  });

  test('HLS master subtitle rendition selection', () {
    const master = '''#EXTM3U
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="French",LANGUAGE="fr",DEFAULT=NO,AUTOSELECT=YES,URI="fr.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="en.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=1000000,CODECS="avc1.64001f,mp4a.40.2",SUBTITLES="subs"
video.m3u8
''';
    final m = parseHlsMaster(master, Uri.parse('https://cdn.test/hls/master.m3u8'));
    expect(m.subtitleUri.toString(), 'https://cdn.test/hls/en.m3u8');
  });

  test('DASH dynamic MPD: \$Number\$ live window snapshot', () {
    const liveMpd = '''<MPD type="dynamic" availabilityStartTime="2026-01-01T00:00:00Z" timeShiftBufferDepth="PT10S" suggestedPresentationDelay="PT4S" minimumUpdatePeriod="PT2S">
      <Period>
        <AdaptationSet mimeType="video/mp4" contentType="video">
          <SegmentTemplate timescale="1000" duration="2000" startNumber="1" initialization="init.mp4" media="seg-\$Number\$.m4s"/>
          <Representation id="v" bandwidth="1000" codecs="avc1.64001f"/>
        </AdaptationSet>
      </Period>
    </MPD>''';
    final plan = buildLivePlanFromMpd(
      liveMpd,
      Uri.parse(manifestUriText),
      video: true,
      now: DateTime.utc(2026, 1, 1, 0, 0, 31),
    );
    // elapsed=31s, liveEdge=27s, window=[17s,27s], segDur=2s => idx 9..13 => numbers 10..14
    expect(plan.map((s) => s.uri.pathSegments.last).toList(), [
      'init.mp4',
      'seg-10.m4s',
      'seg-11.m4s',
      'seg-12.m4s',
      'seg-13.m4s',
      'seg-14.m4s',
    ]);
  });

  test('DASH dynamic MPD: SegmentTimeline r=-1 bounded by live edge + window', () {
    const liveTimeline = '''<MPD type="dynamic" availabilityStartTime="2026-01-01T00:00:00Z" timeShiftBufferDepth="PT10S" suggestedPresentationDelay="PT3S">
      <Period>
        <AdaptationSet mimeType="video/mp4">
          <SegmentTemplate timescale="1000" initialization="init.mp4" media="v-\$Time\$.m4s"/>
          <Representation id="v" bandwidth="1000" codecs="avc1.64001f">
            <SegmentTimeline>
              <S t="0" d="2000" r="4"/>
              <S t="10000" d="2000" r="-1"/>
            </SegmentTimeline>
          </Representation>
        </AdaptationSet>
      </Period>
    </MPD>''';
    final plan = buildLivePlanFromMpd(
      liveTimeline,
      Uri.parse(manifestUriText),
      video: true,
      now: DateTime.utc(2026, 1, 1, 0, 0, 20),
    );
    // elapsed=20s, liveEdge=17s, window start=7s (threshold 5s):
    // explicit 0..8000 keeps 6000,8000; r=-1 from 10000 keeps 10000..16000.
    expect(plan.map((s) => s.uri.pathSegments.last).toList(), [
      'init.mp4',
      'v-6000.m4s',
      'v-8000.m4s',
      'v-10000.m4s',
      'v-12000.m4s',
      'v-14000.m4s',
      'v-16000.m4s',
    ]);
  });

  test('HLS live playlist without ENDLIST is a snapshot', () {
    const live = '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:42\n'
        '#EXTINF:4.0,\nseg42.ts\n#EXTINF:4.0,\nseg43.ts\n';
    final pl = parseHlsMediaPlaylist(live, Uri.parse('https://cdn.test/live/playlist.m3u8'));
    expect(pl.hasEndList, isFalse);
    expect(pl.segments.length, 2);
    expect(pl.segments.first.sequence, 42);
    expect(pl.segments.last.uri.toString(), 'https://cdn.test/live/seg43.ts');
    const vod = '#EXTM3U\n#EXTINF:4.0,\nseg.ts\n#EXT-X-ENDLIST\n';
    expect(parseHlsMediaPlaylist(vod, Uri.parse('https://cdn.test/v.m3u8')).hasEndList, isTrue);
  });

  test('MP4-wrapped wvtt subtitle extraction (fMP4 fixture)', () {
    String fixturePath(String name) {
      for (final base in <String>['../testdata/mp4_subs', 'testdata/mp4_subs']) {
        final candidate = File('$base/$name');
        if (candidate.existsSync()) return candidate.path;
      }
      throw StateError('testdata/mp4_subs/$name not found');
    }
    final init = File(fixturePath('s_init.mp4')).readAsBytesSync();
    final seg = File(fixturePath('s_1.m4s')).readAsBytesSync();
    final data = Uint8List(init.length + seg.length)
      ..setAll(0, init)
      ..setAll(init.length, seg);
    final vtt = extractTextSubtitleFromFmp4(data);
    expect(vtt, isNotNull);
    expect(vtt!, startsWith('WEBVTT'));
    expect(vtt, contains('Hello MP4 subtitle'));
    expect(vtt, contains('-->'));
  });

  test('MP4-wrapped stpp subtitle extraction (synthetic fMP4)', () {
    List<int> u32(int v) {
      final b = ByteData(4)..setUint32(0, v);
      return b.buffer.asUint8List();
    }

    List<int> u64(int v) {
      final b = ByteData(8)..setUint64(0, v);
      return b.buffer.asUint8List();
    }

    Uint8List box(String type, List<int> body) {
      final out = Uint8List(8 + body.length);
      final bd = ByteData.sublistView(out);
      bd.setUint32(0, out.length);
      out.setAll(4, type.codeUnits);
      out.setAll(8, body);
      return out;
    }

    Uint8List concat(List<List<int>> parts) {
      final b = BytesBuilder(copy: false);
      for (final p in parts) {
        b.add(p);
      }
      return b.takeBytes();
    }

    final tkhd = box('tkhd', [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0]);
    final mdhd = box('mdhd', [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x03, 0xE8, 0, 0, 0, 0]);
    final entry = box('stpp', List<int>.filled(8, 0));
    final stsd = box('stsd', <int>[0, 0, 0, 0, 0, 0, 0, 1, ...entry]);
    final stbl = box('stbl', stsd);
    final minf = box('minf', stbl);
    final mdia = box('mdia', concat([mdhd, minf]));
    final trak = box('trak', concat([tkhd, mdia]));
    final moov = box('moov', trak);
    final ttml =
        '<tt><body><div><p begin="00:00:00.500" end="00:00:02.000">Synthetic stpp cue</p></div></body></tt>';
    final payload = utf8.encode(ttml);

    // moof = 8 + traf(8 + tfhd(8+24) + tfdt(8+8) + trun(8+8)) = 80; mdat body at moof + 8 = 88
    final baseOffset = 88;
    final tfhd = box('tfhd',
        <int>[0, 0, 0, 0x19, 0, 0, 0, 1, ...u64(baseOffset), ...u32(2000), ...u32(payload.length)]);
    final tfdt = box('tfdt', <int>[0, 0, 0, 0, ...u32(0)]);
    final trun = box('trun', <int>[0, 0, 0, 0, ...u32(1)]);
    final moof = box('moof', box('traf', concat([tfhd, tfdt, trun])));
    expect(moof.length, 80);
    final mdat = box('mdat', payload);
    final full = concat([moov, moof, mdat]);
    final vtt = extractTextSubtitleFromFmp4(full);
    expect(vtt, isNotNull);
    expect(vtt!, contains('WEBVTT'));
    expect(vtt, contains('00:00:00.500 --> 00:00:02.000'));
    expect(vtt, contains('Synthetic stpp cue'));
  });
}
