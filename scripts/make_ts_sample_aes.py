#!/usr/bin/env python3
import os, subprocess, sys, shutil, struct

KEY = bytes.fromhex('00112233445566778899aabbccddeeff')
IV = bytes.fromhex('11223344556677889900112233445566')
TS = 188

def aes_cbc_encrypt(data, iv):
    if not data:
        return b''
    p = subprocess.run(['openssl', 'enc', '-aes-128-cbc', '-nopad', '-K', KEY.hex(), '-iv', iv.hex()],
                       input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        raise RuntimeError(p.stderr.decode())
    return p.stdout

def parse_ts(data):
    packets = []
    assert len(data) % TS == 0
    for off in range(0, len(data), TS):
        p = bytearray(data[off:off+TS])
        assert p[0] == 0x47
        pid = ((p[1] & 0x1f) << 8) | p[2]
        pusi = (p[1] >> 6) & 1
        afc = (p[3] >> 4) & 3
        idx = 4
        if afc in (2, 3):
            afl = p[4]
            idx = 5 + afl
        poff = idx if (afc in (1, 3) and idx < TS) else None
        packets.append({'pid': pid, 'pusi': pusi, 'poff': poff, 'data': p})
    return packets

def find_pids(packets):
    # PAT
    pmt_pid = None
    for pk in packets:
        if pk['pid'] == 0 and pk['pusi'] and pk['poff'] is not None:
            payload = pk['data'][pk['poff']:]
            ptr = payload[0]
            sec = payload[1+ptr:]
            if sec[0] != 0x00:
                continue
            # program loop at offset 8
            pos = 8 + ((sec[6] & 0x0f) << 8 | sec[7])
            end = 3 + (((sec[1] & 0x0f) << 8) | sec[2]) - 4
            while pos + 4 <= end and pos + 4 <= len(sec):
                prog = (sec[pos] << 8) | sec[pos+1]
                pid = ((sec[pos+2] & 0x1f) << 8) | sec[pos+3]
                if prog != 0:
                    pmt_pid = pid
                    break
                pos += 4
            break
    assert pmt_pid is not None, 'no PMT'
    streams = {}
    for pk in packets:
        if pk['pid'] == pmt_pid and pk['pusi'] and pk['poff'] is not None:
            payload = pk['data'][pk['poff']:]
            ptr = payload[0]
            sec = payload[1+ptr:]
            assert sec[0] == 0x02, hex(sec[0])
            sec_len = ((sec[1] & 0x0f) << 8) | sec[2]
            pi_len = ((sec[10] & 0x0f) << 8) | sec[11]
            pos = 12 + pi_len
            end = 3 + sec_len - 4
            while pos + 5 <= end and pos + 5 <= len(sec):
                st = sec[pos]
                pid = ((sec[pos+1] & 0x1f) << 8) | sec[pos+2]
                es_len = ((sec[pos+3] & 0x0f) << 8) | sec[pos+4]
                streams[st] = pid
                pos += 5 + es_len
            break
    return streams

def process_pid(packets, pid, modify_pes):
    units = []
    cur = []
    for i, pk in enumerate(packets):
        if pk['pid'] != pid:
            continue
        if pk['pusi']:
            if cur:
                units.append(cur)
            cur = [(i, pk)]
        elif cur:
            cur.append((i, pk))
    if cur:
        units.append(cur)
    touched = 0
    for unit in units:
        chunks = []
        buf = bytearray()
        for (i, pk) in unit:
            off = pk['poff']
            if off is None:
                continue
            ln = TS - off
            chunks.append((i, off, ln))
            buf.extend(pk['data'][off:TS])
        if len(buf) < 9 or buf[0:3] != b'\x00\x00\x01':
            continue
        if modify_pes(buf):
            touched += 1
        bi = 0
        for (i, off, ln) in chunks:
            packets[i]['data'][off:TS] = buf[bi:bi+ln]
            bi += ln
    return touched

def make_video_modifier(iv_mode):
    state = {'iv': IV}
    def modify(buf):
        ps = 9 + buf[8]
        if ps >= len(buf):
            return False
        payload = buf[ps:]
        # find start codes
        starts = []
        i = 0
        n = len(payload)
        while i < n - 4:
            if payload[i:i+4] == b'\x00\x00\x00\x01':
                starts.append((i, 4)); i += 4
            elif payload[i:i+3] == b'\x00\x00\x01':
                starts.append((i, 3)); i += 3
            else:
                i += 1
        touched = False
        for k, (pos, sc) in enumerate(starts):
            end = starts[k+1][0] if k + 1 < len(starts) else n
            hdr_end = pos + sc
            if hdr_end >= n:
                continue
            t = payload[hdr_end] & 0x1f
            length = end - hdr_end
            if t in (1, 5) and length > 48:
                if b'\x00\x00\x03' in payload[hdr_end:end]:
                    continue  # would be modified by FFmpeg SCEP removal; skip this NAL
                rem = length - 32
                p = hdr_end + 32
                blocks = []
                while rem > 0:
                    if rem > 16:
                        blocks.append(p); p += 16; rem -= 16
                    skip = min(144, rem); p += skip; rem -= skip
                if not blocks:
                    continue
                plain = b''.join(bytes(payload[o:o+16]) for o in blocks)
                if iv_mode == 'chain_nal':
                    enc = aes_cbc_encrypt(plain, IV)
                elif iv_mode == 'chain_all':
                    enc = aes_cbc_encrypt(plain, state['iv'])
                    state['iv'] = enc[-16:]
                else:
                    raise ValueError(iv_mode)
                for idx, o in enumerate(blocks):
                    payload[o:o+16] = enc[idx*16:(idx+1)*16]
                touched = True
        buf[ps:] = payload
        return touched
    return modify

def make_audio_modifier(iv_mode):
    state = {'iv': IV}
    def modify(buf):
        ps = 9 + buf[8]
        if ps >= len(buf):
            return False
        payload = buf[ps:]
        pos = 0
        n = len(payload)
        touched = False
        local_iv = IV
        while pos + 7 <= n:
            if not (payload[pos] == 0xFF and (payload[pos+1] & 0xF0) == 0xF0):
                pos += 1
                continue
            frame_len = ((payload[pos+3] & 3) << 11) | (payload[pos+4] << 3) | (payload[pos+5] >> 5)
            header_len = 7 if (payload[pos+1] & 1) else 9
            if frame_len < header_len or pos + frame_len > n:
                break
            if frame_len - header_len > 31:
                off = pos + header_len + 16
                num_blocks = (frame_len - header_len - 16) // 16
                block_data = bytes(payload[off:off+num_blocks*16])
                if iv_mode == 'const':
                    enc = aes_cbc_encrypt(block_data, IV)
                elif iv_mode == 'chain_all':
                    enc = aes_cbc_encrypt(block_data, state['iv'])
                    state['iv'] = enc[-16:]
                elif iv_mode == 'chain_pes':
                    enc = aes_cbc_encrypt(block_data, local_iv)
                    local_iv = enc[-16:]
                else:
                    raise ValueError(iv_mode)
                payload[off:off+num_blocks*16] = enc
                touched = True
            pos += frame_len
        buf[ps:] = payload
        return touched
    return modify

def encrypt_ts(path_in, path_out, vmode, amode):
    data = open(path_in, 'rb').read()
    packets = parse_ts(data)
    streams = find_pids(packets)
    video_pid = streams.get(0x1b)
    audio_pid = streams.get(0x0f)
    tv = ta = 0
    if video_pid is not None:
        tv = process_pid(packets, video_pid, make_video_modifier(vmode))
    if audio_pid is not None:
        ta = process_pid(packets, audio_pid, make_audio_modifier(amode))
    out = b''.join(bytes(p['data']) for p in packets)
    open(path_out, 'wb').write(out)
    return tv, ta

def gen():
    base = '/tmp/tsgen'
    if os.path.exists(base + '/work'):
        shutil.rmtree(base + '/work')
    os.makedirs(base + '/work/v')
    os.makedirs(base + '/work/a')
    # video-only TS
    subprocess.run(['ffmpeg','-v','error','-y','-f','lavfi','-i','testsrc2=size=160x90:rate=15:duration=3',
                    '-c:v','libx264','-pix_fmt','yuv420p','-g','15','-keyint_min','15','-sc_threshold','0',
                    '-x264-params','bframes=0','-an','-f','hls','-hls_time','3','-hls_playlist_type','vod',
                    '-hls_segment_filename', base+'/work/v/v%d.ts', base+'/work/v/raw.m3u8'], check=True)
    # audio-only TS
    subprocess.run(['ffmpeg','-v','error','-y','-f','lavfi','-i','sine=frequency=440:duration=3',
                    '-c:a','aac','-b:a','96k','-vn','-f','hls','-hls_time','3','-hls_playlist_type','vod',
                    '-hls_segment_filename', base+'/work/a/a%d.ts', base+'/work/a/raw.m3u8'], check=True)

if __name__ == '__main__':
    gen()
    vmode = sys.argv[1] if len(sys.argv) > 1 else 'chain_nal'
    amode = sys.argv[2] if len(sys.argv) > 2 else 'const'
    work = '/tmp/tsgen/work'
    tv, ta = encrypt_ts(work+'/v/v0.ts', work+'/v/v_1.ts', vmode, amode)
    _, ta2 = encrypt_ts(work+'/a/a0.ts', work+'/a/a_1.ts', vmode, amode)
    _, ta3 = encrypt_ts(work+'/a/a1.ts', work+'/a/a_2.ts', vmode, amode)
    ta = ta2 + ta3
    for p in [work+'/v/v0.ts', work+'/a/a0.ts', work+'/a/a1.ts']:
        try: os.remove(p)
        except OSError: pass
    print('touched video', tv, 'audio', ta)
    open(work+'/v/v.key','wb').write(KEY)
    open(work+'/a/a.key','wb').write(KEY)
    hdr = '#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:4\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI="%s",IV=0x%s,KEYFORMAT="identity"\n'
    open(work+'/v/playlist.m3u8','w').write((hdr % ('v.key', IV.hex())) + '#EXTINF:3.0,\nv_1.ts\n#EXT-X-ENDLIST\n')
    open(work+'/a/playlist.m3u8','w').write((hdr % ('a.key', IV.hex())) + '#EXTINF:3.0,\na_1.ts\n#EXTINF:0.023,\na_2.ts\n#EXT-X-ENDLIST\n')
    open(work+'/master.m3u8','w').write('#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="main",DEFAULT=YES,AUTOSELECT=YES,URI="a/playlist.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=500000,CODECS="avc1.64000a,mp4a.40.2",AUDIO="aud"\nv/playlist.m3u8\n')
