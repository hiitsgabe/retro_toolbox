"""`PYTHONPATH=python_app python3 tool/test_ps4pkg.py` — PS4 fake-PKG unpack and pack.

Needs pycryptodome. Set PS4PKG_BIG=1 to also time a 64 MiB pack.
"""
import hashlib
import io
import os
import random
import struct
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'python_app'))

from ps4pkg import crypto, keys, pfs, pkg, sfo, unpack, pack  # noqa: E402


def test_keysets_consistent():
    for ks in (keys.FAKE, keys.PKG_DERIVED_KEY3, keys.DEBUG_RIF):
        assert ks.n == ks.p * ks.q
        assert ks.e == 65537
        assert pow(pow(12345, ks.e, ks.n), ks.d, ks.n) == 12345
    assert len(keys.PKG_PUBLIC_KEYS) == 7
    assert keys.PKG_SIGN_KEY == keys.PKG_PUBLIC_KEYS[3] == keys.PKG_DERIVED_KEY3.n
    assert all(k.bit_length() in (2047, 2048) for k in keys.PKG_PUBLIC_KEYS)


def test_mt_matches_cpython():
    mt = crypto.MersenneTwister([1, 2, 3])
    ref = random.Random(1 | 2 << 32 | 3 << 64)
    assert [mt.int32() for _ in range(5)] == [ref.getrandbits(32) for _ in range(5)]


def test_rsa_encrypt_key_roundtrip():
    h = hashlib.sha256(b'x').digest()
    enc = crypto.rsa_encrypt_key(keys.FAKE.n, h)
    assert len(enc) == 256
    assert crypto.rsa_decrypt(enc, keys.FAKE) == h


def test_rsa_sign_verify():
    h = hashlib.sha256(b'rif').digest()
    sig = crypto.rsa_sign_sha256(h, keys.DEBUG_RIF)
    assert len(sig) == 256
    assert crypto.rsa_verify_sha256(h, sig, keys.DEBUG_RIF)
    bad = bytes([sig[0] ^ 1]) + sig[1:]
    assert not crypto.rsa_verify_sha256(h, bad, keys.DEBUG_RIF)


def test_xts_roundtrip():
    x = crypto.Xts(b'\x01' * 16, b'\x02' * 16)
    plain = bytes(range(256)) * 16
    c0, c1 = x.encrypt(plain, 0), x.encrypt(plain, 1)
    assert c0 != plain and c1 != plain and c0 != c1
    assert x.decrypt(c0, 0) == plain and x.decrypt(c1, 1) == plain


def _xts_reference(data, data_key, tweak_key, sector):
    from Crypto.Cipher import AES
    t = bytearray(AES.new(tweak_key, AES.MODE_ECB).encrypt(struct.pack('<Q', sector) + bytes(8)))
    ecb = AES.new(data_key, AES.MODE_ECB)
    out = bytearray()
    for off in range(0, len(data), 16):
        x = bytes(a ^ b for a, b in zip(data[off:off + 16], t))
        x = ecb.encrypt(x)
        out += bytes(a ^ b for a, b in zip(x, t))
        feedback = 0
        for k in range(16):
            tmp = t[k]
            t[k] = ((2 * t[k]) | feedback) & 0xFF
            feedback = (tmp & 0x80) >> 7
        if feedback:
            t[0] ^= 0x87
    return bytes(out)


def test_xts_matches_reference():
    dk, tk = bytes(16), bytes(16)
    data = bytes(range(32))
    assert crypto.Xts(dk, tk).encrypt(data, 0) == _xts_reference(data, dk, tk, 0)
    dk, tk = bytes(range(16)), bytes(range(16, 32))
    data = bytes(range(256)) * 16
    assert crypto.Xts(dk, tk).encrypt(data, 7) == _xts_reference(data, dk, tk, 7)


def test_compute_keys_len():
    cid, pc = 'UP0000-TEST00000_00-0000000000000000', '0' * 32
    k0, k1 = crypto.compute_keys(cid, pc, 0), crypto.compute_keys(cid, pc, 1)
    assert len(k0) == 32 and k0 != k1


def _gd_sfo(content_id='UP0000-TEST00000_00-0000000000000000', category='gd'):
    s = sfo.ParamSfo()
    s.set_int('APP_TYPE', 4)
    s.set_str('APP_VER', '01.00', 8)
    s.set_int('ATTRIBUTE', 0)
    s.set_str('CATEGORY', category, 4)
    s.set_str('CONTENT_ID', content_id, 48)
    s.set_int('DOWNLOAD_DATA_SIZE', 0)
    s.set_str('FORMAT', 'obs', 4)
    s.set_int('PARENTAL_LEVEL', 1)
    s.set_str('TITLE', 'Title', 128)
    s.set_str('TITLE_ID', content_id[7:16], 12)
    s.set_int('SYSTEM_VER', 0)
    s.set_str('VERSION', '01.00', 8)
    return s


def test_sfo_roundtrip():
    s = _gd_sfo()
    data = s.serialize()
    assert data[:4] == b'\0PSF'
    back = sfo.ParamSfo.parse(data)
    assert back.values == s.values
    assert back.get('CONTENT_ID') == 'UP0000-TEST00000_00-0000000000000000'
    assert back.get('APP_TYPE') == 4 and back.get('MISSING') is None
    assert back.serialize() == data
    assert list(back.values) == sorted(back.values)


def test_sfo_major_param_string():
    s = _gd_sfo()
    s.set_int('PUBTOOLVER', 0x02890000)
    assert s.major_param_string() == 'ATTRIBUTE0x00000000CATEGORYgdFORMATobsPUBTOOLVER0x02890000'


def _write_tree(root, files):
    for rel, data in files.items():
        path = os.path.join(root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'wb') as f:
            f.write(data)


def _read_all(reader):
    return {f.path: reader.read_bytes(f) for f in reader.files()}


def _file_reader(path):
    fh = open(path, 'rb')

    def read_at(off, n):
        fh.seek(off)
        return fh.read(n)
    return read_at


INNER_FILES = {
    'a.bin': b'A' * 100,
    'sub/b.bin': bytes(range(256)) * 4096,
    'sce_sys/param.sfo': b'\0PSF' + bytes(60),
}


def test_pfs_inner_roundtrip():
    with tempfile.TemporaryDirectory() as d:
        _write_tree(os.path.join(d, 'src'), INNER_FILES)
        root = pfs.fs_tree_from_folder(os.path.join(d, 'src'), lambda rel: False)
        b = pfs.PfsBuilder(root, sign=False, encrypt=False, file_time=1363348800)
        out = os.path.join(d, 'inner.dat')
        with open(out, 'w+b') as fh:
            fh.truncate(b.size())
            b.write(fh, 0, lambda phase, frac: None)
        assert os.path.getsize(out) == b.size() and b.size() % pfs.BLOCK == 0
        got = _read_all(pfs.PfsReader(_file_reader(out)))
        assert got == INNER_FILES, sorted(got)


def test_pfs_outer_roundtrip():
    ekpfs, seed = b'\x11' * 32, bytes(16)
    with tempfile.TemporaryDirectory() as d:
        _write_tree(os.path.join(d, 'src'), INNER_FILES)
        inner = pfs.PfsBuilder(pfs.fs_tree_from_folder(os.path.join(d, 'src'), lambda rel: False), sign=False, encrypt=False, file_time=1363348800)
        root = pfs.FsDir('')
        root.add(pfs.inner_as_pfsc_file(inner))
        outer = pfs.PfsBuilder(root, sign=True, encrypt=True, ekpfs=ekpfs, seed=seed, file_time=1363348800)
        out = os.path.join(d, 'outer.dat')
        phases = []
        with open(out, 'w+b') as fh:
            fh.truncate(outer.size())
            outer.write(fh, 0, lambda phase, frac: phases.append(phase))
        assert {'write', 'sign', 'encrypt'} <= set(phases)
        read_at = _file_reader(out)
        assert read_at(0x370, 16) == seed
        r = pfs.PfsReader(read_at, ekpfs=ekpfs)
        files = r.files()
        assert [f.path for f in files] == ['pfs_image.dat']
        img = files[0]
        pfsc = pfs.PfscReader(lambda off, n: r.read_range(img, off, n))
        got = _read_all(pfs.PfsReader(pfsc.read_at))
        assert got == INNER_FILES, sorted(got)
        sign_key = crypto.pfs_sign_key(ekpfs, seed)
        checked = 0
        for ino in r.dinodes:
            for blk, sig in zip(ino.db, ino.db_sig):
                if blk > 0 and sig != bytes(32):
                    assert crypto.hmac_sha256(sign_key, r.read_block(blk)) == sig, blk
                    checked += 1
        assert checked >= 3, checked


def test_fpt_collision():
    import itertools
    seen = {}
    pair = None
    for n in (''.join(t) for k in (1, 2, 3) for t in itertools.product('abcdefghijklmnopqrstuvwxyz0123456789', repeat=k)):
        h = pfs.fpt_hash('/' + n)
        if h in seen and seen[h].upper() != n.upper():
            pair = (seen[h], n)
            break
        seen.setdefault(h, n)
    assert pair, 'no collision found'
    files = {pair[0]: b'first', pair[1]: b'second'}
    with tempfile.TemporaryDirectory() as d:
        _write_tree(os.path.join(d, 'src'), files)
        b = pfs.PfsBuilder(pfs.fs_tree_from_folder(os.path.join(d, 'src'), lambda rel: False), sign=False, encrypt=False, file_time=0)
        out = os.path.join(d, 'img.dat')
        with open(out, 'w+b') as fh:
            fh.truncate(b.size())
            b.write(fh, 0, lambda phase, frac: None)
        r = pfs.PfsReader(_file_reader(out))
        assert _read_all(r) == files
        assert 'collision_resolver' in r.superroot_names()


CONTENT_ID = 'UP0000-TEST00000_00-0000000000000000'
GAME_FILES = {
    'sce_sys/icon0.png': b'\x89PNG' + bytes(96),
    'sce_sys/trophy/trophy00.trp': b'T' * 50,
    'eboot.bin': bytes(range(256)) * 4096,
    'data/level.dat': b'L' * 3072,
}


def _game_folder(d, category='gd', files=GAME_FILES, content_id=CONTENT_ID):
    src = os.path.join(d, 'game')
    _write_tree(src, dict(files, **{'sce_sys/param.sfo': _gd_sfo(content_id, category).serialize()}))
    return src


def _sha_range(fh, off, n):
    fh.seek(off)
    h = hashlib.sha256()
    while n > 0:
        chunk = fh.read(min(n, 1 << 20))
        h.update(chunk)
        n -= len(chunk)
    return h.digest()


def validate(path):
    """Every check of LibOrbisPkg's PkgValidator; returns the failing names."""
    bad = []
    with open(path, 'rb') as fh:
        r = pkg.PkgReader(fh)
        by_id = {m.id: m for m in r.metas}

        def check(name, ok):
            if not ok:
                bad.append(name)
        check('size', r.mount_image_size % 0x8000 == 0 and r.mount_image_size >= 0x100000)
        digests = r.entry(by_id[0x1])
        for i, m in enumerate(r.metas):
            if i:
                check(f'digest {m.id:#x}', digests[32 * i:32 * i + 32] == _sha_range(fh, m.offset, m.size))
        check('body', r.body_digest == _sha_range(fh, r.body_offset, r.body_size))
        check('digest table', r.digest_table_hash == hashlib.sha256(digests).digest())
        sc = [by_id[i] for i in (0x10, 0x20, 0x80, 0x100, 0x1)]
        check('sc1', r.sc_entries1_hash == hashlib.sha256(b''.join(r.entry(m, decrypt=False) for m in sc)).digest())
        sc2 = b''.join(r.entry(m, decrypt=False)[:r.sc_entry_count * 0x20 if m.id == 0x100 else None] for m in sc[:4])
        check('sc2', r.sc_entries2_hash == hashlib.sha256(sc2).digest())
        check('pfs signed', r.pfs_signed_digest == _sha_range(fh, r.pfs_image_offset, 0x10000))
        check('pfs image', r.pfs_image_digest == _sha_range(fh, r.pfs_image_offset, r.pfs_image_size))
        check('header digest', r.header_digest == _sha_range(fh, 0, 0xFE0))
        check('header signature', r.header_signature == crypto.rsa_encrypt_key(keys.PKG_SIGN_KEY, _sha_range(fh, 0, 0x1000)))
        gd = r.general_digests()
        check('content digest', gd['content'] == r.compute_content_digest())
        check('header general digest', gd['header'] == r.compute_header_digest())
        check('major param digest', gd['major_param'] == hashlib.sha256(r.param_sfo().major_param_string().encode('ascii')).digest())
        check('param digest', gd['param'] == hashlib.sha256(r.param_sfo().serialize()).digest())
        rif = r.entry(by_id[0x400])
        check('rif signature', crypto.rsa_verify_sha256(hashlib.sha256(rif[:0x300]).digest(), rif[0x300:0x400], keys.DEBUG_RIF))
    return bad


def _tree(folder):
    out = {}
    for root, _, files in os.walk(folder):
        for f in files:
            full = os.path.join(root, f)
            with open(full, 'rb') as fh:
                out[os.path.relpath(full, folder).replace(os.sep, '/')] = fh.read()
    return out


def test_pack_unpack_gd():
    with tempfile.TemporaryDirectory() as d:
        src = _game_folder(d)
        out = os.path.join(d, 'out')
        os.makedirs(out)
        progress, statuses = [], []
        path = pack(src, out, progress.append, statuses.append)
        assert path == os.path.join(out, CONTENT_ID + '.pkg') and os.path.exists(path)
        assert not os.path.exists(path + '.part')
        assert validate(path) == []
        with open(path, 'rb') as fh:
            r = pkg.PkgReader(fh)
            assert r.content_type == 0x1A and r.content_flags & 0x02000000 and r.content_flags & 0x08000000
            assert {m.id for m in r.metas} >= {0x1001, 0x1002, 0x1003, 0x1200, 0x1400, 0x400, 0x401, 0x409}
        assert progress == sorted(progress) and progress[-1] == 1.0 and 0.0 < progress[len(progress) // 2] < 1.0
        assert any(s.startswith('Encrypting') for s in statuses) and any(s.startswith('Signing') for s in statuses)
        progress.clear()
        got_dir = unpack(path, os.path.join(d, 'unpacked'), progress.append, statuses.append)
        assert got_dir == os.path.join(d, 'unpacked', CONTENT_ID)
        got = _tree(got_dir)
        back = sfo.ParamSfo.parse(got.pop('sce_sys/param.sfo'))
        assert back.get('CONTENT_ID') == CONTENT_ID and (back.get('PUBTOOLINFO') or '').startswith('c_date=')
        keystone = got.pop('sce_sys/keystone')
        assert keystone == crypto.create_keystone(pkg.PASSCODE)
        assert got == GAME_FILES, sorted(got)
        assert progress == sorted(progress) and progress[-1] == 1.0


def test_pack_ac_and_gp_content_types():
    with tempfile.TemporaryDirectory() as d:
        for category, ctype, flag in (('ac', 0x1B, 0x02000000), ('gp', 0x1E, 0x40000000)):
            out = os.path.join(d, category)
            os.makedirs(out)
            path = pack(_game_folder(os.path.join(d, 'src_' + category), category), out, lambda p: None, lambda s: None)
            assert validate(path) == [], category
            with open(path, 'rb') as fh:
                r = pkg.PkgReader(fh)
            assert r.content_type == ctype and r.content_flags & flag, category
            assert not {0x1001, 0x1002, 0x1003} & {m.id for m in r.metas}, category


def test_pack_never_overwrites():
    with tempfile.TemporaryDirectory() as d:
        src = _game_folder(d)
        existing = os.path.join(d, CONTENT_ID + '.pkg')
        with open(existing, 'wb') as f:
            f.write(b'keep me')
        path = pack(src, d, lambda p: None, lambda s: None)
        assert path == os.path.join(d, CONTENT_ID + ' (2).pkg') and os.path.exists(path)
        with open(existing, 'rb') as f:
            assert f.read() == b'keep me'


def test_pack_requires_param_sfo():
    with tempfile.TemporaryDirectory() as d:
        src = os.path.join(d, 'game')
        _write_tree(src, {'eboot.bin': b'x'})
        out = os.path.join(d, 'out')
        os.makedirs(out)
        try:
            pack(src, out, lambda p: None, lambda s: None)
            assert False, 'expected ValueError'
        except ValueError as e:
            assert 'param.sfo' in str(e)
        assert os.listdir(out) == []


def test_unpack_rejects_non_fake():
    with tempfile.TemporaryDirectory() as d:
        path = pack(_game_folder(d), d, lambda p: None, lambda s: None)
        with open(path, 'rb') as fh:
            r = pkg.PkgReader(fh)
            keys_meta = next(m for m in r.metas if m.id == 0x10)
        with open(path, 'r+b') as fh:
            pos = keys_meta.offset + 32 + 7 * 32 + 3 * 256 + 100
            fh.seek(pos)
            byte = fh.read(1)[0]
            fh.seek(pos)
            fh.write(bytes([byte ^ 0xFF]))
        out = os.path.join(d, 'u')
        try:
            unpack(path, out, lambda p: None, lambda s: None)
            assert False, 'expected ValueError'
        except ValueError as e:
            assert 'Not a fake PKG' in str(e)
        assert not os.path.exists(os.path.join(out, CONTENT_ID))


def test_unpack_rejects_bad_content_id():
    with tempfile.TemporaryDirectory() as d:
        path = pack(_game_folder(d), d, lambda p: None, lambda s: None)
        with open(path, 'r+b') as fh:
            fh.seek(0x40)
            fh.write(b'../../escaped-X'.ljust(36, b'A') + bytes(12))
        out = os.path.join(d, 'out', 'deep')
        os.makedirs(out)
        try:
            unpack(path, out, lambda p: None, lambda s: None)
            assert False, 'expected ValueError'
        except ValueError as e:
            assert 'Not a PS4 PKG' in str(e), e
        assert os.listdir(out) == [] and not os.path.exists(os.path.join(d, 'escaped-X'))
        with open(path, 'r+b') as fh:
            fh.seek(0x40)
            fh.write(b'\xff' * 36)
        try:
            unpack(path, out, lambda p: None, lambda s: None)
            assert False, 'expected ValueError'
        except ValueError as e:
            assert 'Not a PS4 PKG' in str(e), e


def test_pack_rejects_non_ascii_name():
    with tempfile.TemporaryDirectory() as d:
        src = _game_folder(d, files=dict(GAME_FILES, **{'data/caf\u00e9.bin': b'x'}))
        out = os.path.join(d, 'out')
        os.makedirs(out)
        statuses = []
        try:
            pack(src, out, lambda p: None, statuses.append)
            assert False, 'expected ValueError'
        except ValueError as e:
            assert 'caf\u00e9.bin' in str(e) and 'ASCII' in str(e), e
        assert os.listdir(out) == [] and 'Writing files' not in statuses


def test_worker_job():
    import main as worker
    with tempfile.TemporaryDirectory() as d:
        src = _game_folder(d)
        pf = os.path.join(d, 'progress.txt')
        open(pf, 'w').close()
        worker.run_job({'type': 'ps4pkg', 'mode': 'pack', 'input': src, 'output_dir': d, 'progress_file': pf})
        lines = open(pf).read().splitlines()
        assert lines[-1] == 'DONE', lines[-3:]
        assert 'STATUS:Encrypting' in lines and any(l.startswith('PROGRESS:') for l in lines), lines[:5]
        assert all(0 <= int(l[9:]) <= 99 for l in lines if l.startswith('PROGRESS:'))
        pkg_path = os.path.join(d, CONTENT_ID + '.pkg')
        assert os.path.exists(pkg_path)
        open(pf, 'w').close()
        worker.run_job({'type': 'ps4pkg', 'mode': 'unpack', 'input': pkg_path, 'output_dir': os.path.join(d, 'u'), 'progress_file': pf})
        lines = open(pf).read().splitlines()
        assert lines[-1] == 'DONE' and os.path.isdir(os.path.join(d, 'u', CONTENT_ID)), lines[-3:]
        open(pf, 'w').close()
        worker.run_job({'type': 'ps4pkg', 'mode': 'shred', 'input': src, 'output_dir': d, 'progress_file': pf})
        assert open(pf).read().startswith('ERROR:')
        open(pf, 'w').close()
        worker.run_job({'type': 'ps4pkg', 'mode': 'pack', 'input': os.path.join(d, 'nope'), 'output_dir': d, 'progress_file': pf})
        lines = open(pf).read().splitlines()
        assert lines[-1].startswith('ERROR:') and 'param.sfo' in lines[-1] and 'DONE' not in lines, lines


if __name__ == '__main__':
    import time
    tests = [v for k, v in sorted(globals().items()) if k.startswith('test_')]
    for t in tests:
        t()
        print('ok', t.__name__)
    if os.environ.get('PS4PKG_BIG'):
        with tempfile.TemporaryDirectory() as d:
            src = _game_folder(d, files={'big.bin': os.urandom(1 << 20) * 64})
            t0 = time.time()
            path = pack(src, d, lambda p: None, print)
            dt = time.time() - t0
            print(f'packed 64 MiB in {dt:.1f}s = {64 / dt:.1f} MB/s; validate: {validate(path) or "ok"}')
    print(f'{len(tests)} tests passed')
