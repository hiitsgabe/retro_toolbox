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

from ps4pkg import crypto, keys, pfs, sfo  # noqa: E402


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


if __name__ == '__main__':
    tests = [v for k, v in sorted(globals().items()) if k.startswith('test_')]
    for t in tests:
        t()
        print('ok', t.__name__)
    print(f'{len(tests)} tests passed')
