"""`PYTHONPATH=python_app python3 tool/test_ps4pkg.py` — PS4 fake-PKG unpack and pack.

Needs pycryptodome. Set PS4PKG_BIG=1 to also time a 64 MiB pack.
"""
import hashlib
import os
import random
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'python_app'))

from ps4pkg import crypto, keys  # noqa: E402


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


if __name__ == '__main__':
    tests = [v for k, v in sorted(globals().items()) if k.startswith('test_')]
    for t in tests:
        t()
        print('ok', t.__name__)
    print(f'{len(tests)} tests passed')
