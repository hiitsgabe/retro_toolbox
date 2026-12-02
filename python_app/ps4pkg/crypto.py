"""Crypto primitives of the PS4 fake-PKG format (port of LibOrbisPkg Util/Crypto.cs)."""
import hashlib
import hmac
import struct

from Crypto.Cipher import AES

_SHA256_DIGEST_INFO = bytes.fromhex('3031300d060960864801650304020105000420')
_GF_MASK = (1 << 128) - 1


def sha256(data):
    return hashlib.sha256(data).digest()


def hmac_sha256(key, data):
    return hmac.new(key, data, hashlib.sha256).digest()


def compute_keys(content_id, passcode, index):
    if len(content_id) != 36 or len(passcode) != 32:
        raise ValueError('Content ID must be 36 and passcode 32 characters')
    data = sha256(struct.pack('>I', index)) + sha256(content_id.encode('ascii').ljust(48, b'\0')) + passcode.encode('ascii')
    return sha256(data)


def pfs_gen_crypto_key(ekpfs, seed, index):
    return hmac_sha256(ekpfs, struct.pack('<I', index) + seed)


def pfs_enc_keys(ekpfs, seed, new_crypt=False):
    key = pfs_gen_crypto_key(hmac_sha256(ekpfs, seed) if new_crypt else ekpfs, seed, 1)
    return key[:16], key[16:32]


def pfs_sign_key(ekpfs, seed):
    return pfs_gen_crypto_key(ekpfs, seed, 2)


class MersenneTwister:
    N, M = 624, 397

    def __init__(self, seed_words):
        mt = [0x12BD6AA]
        for i in range(1, self.N):
            mt.append((i + 0x6C078965 * (mt[i - 1] ^ (mt[i - 1] >> 30))) & 0xFFFFFFFF)
        i, j = 1, 0
        for _ in range(max(self.N, len(seed_words))):
            mt[i] = ((mt[i] ^ ((mt[i - 1] ^ (mt[i - 1] >> 30)) * 0x19660D)) + seed_words[j] + j) & 0xFFFFFFFF
            i, j = i + 1, j + 1
            if i >= self.N:
                mt[0], i = mt[self.N - 1], 1
            if j >= len(seed_words):
                j = 0
        for _ in range(self.N - 1):
            mt[i] = ((mt[i] ^ ((mt[i - 1] ^ (mt[i - 1] >> 30)) * 0x5D588B65)) - i) & 0xFFFFFFFF
            i += 1
            if i >= self.N:
                mt[0], i = mt[self.N - 1], 1
        mt[0] = 0x80000000
        self.mt, self.mti = mt, self.N

    def int32(self):
        mt = self.mt
        if self.mti >= self.N:
            for k in range(self.N):
                y = (mt[k] & 0x80000000) | (mt[(k + 1) % self.N] & 0x7FFFFFFF)
                mt[k] = mt[(k + self.M) % self.N] ^ (y >> 1) ^ (0x9908B0DF if y & 1 else 0)
            self.mti = 0
        y = mt[self.mti]
        self.mti += 1
        y ^= y >> 11
        y ^= (y << 7) & 0x9D2C5680
        y ^= (y << 15) & 0xEFC60000
        y ^= y >> 18
        return y & 0xFFFFFFFF


def rsa_encrypt_key(modulus, hash32):
    seed = sha256(sha256(modulus.to_bytes(256, 'big') + hash32))
    mt = MersenneTwister(list(struct.unpack('>8I', seed)))
    padded = bytearray(256)
    padded[1] = 2
    padded[224:256] = hash32
    k = 2
    while k < 223:
        for r in sha256(struct.pack('>12I', *(mt.int32() for _ in range(12)))):
            if k >= 223:
                break
            if r:
                padded[k] = r
                k += 1
    return pow(int.from_bytes(padded, 'big'), 65537, modulus).to_bytes(256, 'big')


def rsa_decrypt(cipher, keyset):
    plain = pow(int.from_bytes(cipher, 'big'), keyset.d, keyset.n).to_bytes(256, 'big')
    sep = plain.find(b'\0', 2)
    if plain[0] != 0 or plain[1] != 2 or sep < 10:
        raise ValueError('RSA padding check failed')
    return plain[sep + 1:]


def rsa_sign_sha256(hash32, keyset):
    t = _SHA256_DIGEST_INFO + hash32
    em = b'\x00\x01' + b'\xff' * (256 - len(t) - 3) + b'\x00' + t
    return pow(int.from_bytes(em, 'big'), keyset.d, keyset.n).to_bytes(256, 'big')


def rsa_verify_sha256(hash32, signature, keyset):
    t = _SHA256_DIGEST_INFO + hash32
    em = b'\x00\x01' + b'\xff' * (256 - len(t) - 3) + b'\x00' + t
    return pow(int.from_bytes(signature, 'big'), keyset.e, keyset.n).to_bytes(256, 'big') == em


def aes_cbc_encrypt(data, key, iv):
    return AES.new(key, AES.MODE_CBC, iv).encrypt(data)


def aes_cbc_decrypt(data, key, iv):
    return AES.new(key, AES.MODE_CBC, iv).decrypt(data)


class Xts:
    """AES-XTS-128 over whole sectors, tweak = little-endian sector number."""

    def __init__(self, data_key, tweak_key):
        self._data = AES.new(data_key, AES.MODE_ECB)
        self._tweak = AES.new(tweak_key, AES.MODE_ECB)

    def _stream(self, sector, n):
        t = int.from_bytes(self._tweak.encrypt(struct.pack('<Q', sector) + bytes(8)), 'little')
        out = bytearray()
        for _ in range(n // 16):
            out += t.to_bytes(16, 'little')
            t <<= 1
            if t >> 128:
                t = (t & _GF_MASK) ^ 0x87
        return int.from_bytes(out, 'little')

    def _crypt(self, data, sector, fn):
        stream = self._stream(sector, len(data))
        x = (int.from_bytes(data, 'little') ^ stream).to_bytes(len(data), 'little')
        return (int.from_bytes(fn(x), 'little') ^ stream).to_bytes(len(data), 'little')

    def encrypt(self, data, sector):
        return self._crypt(data, sector, self._data.encrypt)

    def decrypt(self, data, sector):
        return self._crypt(data, sector, self._data.decrypt)


def create_keystone(passcode):
    from .keys import KEYSTONE_HMAC_KEY, KEYSTONE_MAC_DATA
    header = bytes.fromhex('6b657973746f6e65020001000000000000000000000000000000000000000000')
    fingerprint = hmac_sha256(KEYSTONE_HMAC_KEY, passcode.encode('ascii'))
    return header + fingerprint + hmac_sha256(KEYSTONE_MAC_DATA, header + fingerprint)
