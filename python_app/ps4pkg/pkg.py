"""PS4 fake-PKG reader and builder (port of LibOrbisPkg PKG/*, Rif/*, PlayGo/*)."""
import datetime
import hashlib
import os
import re
import struct
import time

from . import crypto, keys, pfs
from .sfo import ParamSfo

PASSCODE = '0' * 32
MAGIC = b'\x7fCNT'
CT_GD, CT_AC, CT_AL, CT_DP = 0x1A, 0x1B, 0x1C, 0x1E
FLAG_GD_AC, FLAG_HAS_DATA, FLAG_SUBSEQUENT_PATCH = 0x02000000, 0x08000000, 0x40000000
E_DIGESTS, E_KEYS, E_IMAGE_KEY, E_GENERAL_DIGESTS, E_METAS, E_NAMES = 0x1, 0x10, 0x20, 0x80, 0x100, 0x200
E_LICENSE_DAT, E_LICENSE_INFO, E_PSRESERVED, E_PARAM_SFO = 0x400, 0x401, 0x409, 0x1000
E_CHUNK_DAT, E_CHUNK_SHA, E_MANIFEST = 0x1001, 0x1002, 0x1003
REGENERATED = frozenset({E_DIGESTS, E_KEYS, E_IMAGE_KEY, E_GENERAL_DIGESTS, E_METAS, E_NAMES,
                         E_LICENSE_DAT, E_LICENSE_INFO, E_PSRESERVED, E_CHUNK_DAT, E_CHUNK_SHA, E_MANIFEST})
_ENCRYPTED = 0x80000000
_FLAGS1 = {E_DIGESTS: 0x40000000, E_KEYS: 0x60000000, E_IMAGE_KEY: 0xE0000000, E_GENERAL_DIGESTS: 0x60000000,
           E_METAS: 0x60000000, E_NAMES: 0x40000000, E_LICENSE_DAT: 0x80000000, E_LICENSE_INFO: 0x80000000}
_FLAGS2 = {E_IMAGE_KEY: 3 << 12, E_LICENSE_DAT: 3 << 12, E_LICENSE_INFO: 2 << 12}
_BODY_OFFSET, _CHUNK = 0x2000, 0x10000
_CONTENT_ID = re.compile(r'[A-Za-z0-9_-]{36}\Z')
_SC_ENTRIES = (E_KEYS, E_IMAGE_KEY, E_GENERAL_DIGESTS, E_METAS, E_DIGESTS)
_GENERAL = {'content': 1 << 1, 'game': 1 << 2, 'header': 1 << 3, 'system': 1 << 4, 'major_param': 1 << 5, 'param': 1 << 6}
_MANIFEST_XML = b'\xef\xbb\xbf' + (
    '<?xml version="1.0" encoding="utf-8" standalone="yes"?>\r\n'
    '<psproject fmt="playgo-manifest" version="0990">\r\n'
    '  <volume>\r\n'
    '    <chunk_info chunk_count="1" scenario_count="1">\r\n'
    '      <scenarios default_id="0">\r\n'
    '        <scenario id="0" type="sp" initial_chunk_count="1" label="Scenario #0">0</scenario>\r\n'
    '      </scenarios>\r\n'
    '    </chunk_info>\r\n'
    '  </volume>\r\n'
    '</psproject>\r\n').encode('ascii')


def _entry_names():
    names = {
        E_DIGESTS: '.digests', E_KEYS: '.entry_keys', E_IMAGE_KEY: '.image_key', E_GENERAL_DIGESTS: '.general_digests',
        E_METAS: '.metas', E_NAMES: '.entry_names', E_LICENSE_DAT: 'license.dat', E_LICENSE_INFO: 'license.info',
        0x402: 'nptitle.dat', 0x403: 'npbind.dat', 0x404: 'selfinfo.dat', 0x406: 'imageinfo.dat',
        0x407: 'target-deltainfo.dat', 0x408: 'origin-deltainfo.dat', E_PSRESERVED: 'psreserved.dat',
        E_PARAM_SFO: 'param.sfo', E_CHUNK_DAT: 'playgo-chunk.dat', E_CHUNK_SHA: 'playgo-chunk.sha',
        E_MANIFEST: 'playgo-manifest.xml', 0x1004: 'pronunciation.xml', 0x1005: 'pronunciation.sig', 0x1006: 'pic1.png',
        0x1007: 'pubtoolinfo.dat', 0x1008: 'app/playgo-chunk.dat', 0x1009: 'app/playgo-chunk.sha',
        0x100A: 'app/playgo-manifest.xml', 0x100B: 'shareparam.json', 0x100C: 'shareoverlayimage.png',
        0x100D: 'save_data.png', 0x100E: 'shareprivacyguardimage.png', 0x1200: 'icon0.png', 0x1220: 'pic0.png',
        0x1240: 'snd0.at9', 0x1260: 'changeinfo/changeinfo.xml', 0x1280: 'icon0.dds', 0x12A0: 'pic0.dds', 0x12C0: 'pic1.dds',
    }
    for i in range(31):
        names[0x1201 + i] = f'icon0_{i:02d}.png'
        names[0x1281 + i] = f'icon0_{i:02d}.dds'
        names[0x1241 + i] = f'pic1_{i:02d}.png'
        names[0x12C1 + i] = f'pic1_{i:02d}.dds'
        names[0x1261 + i] = f'changeinfo/changeinfo_{i:02d}.xml'
        if i < 10:
            names[0x1600 + i] = f'keymap_rp/0{i + 1:02d}.png'
        for j in range(10):
            names[0x1610 + 16 * i + j] = f'keymap_rp/{i:02d}/0{j + 1:02d}.png'
    for i in range(100):
        names[0x1400 + i] = f'trophy/trophy{i:02d}.trp'
    return names


ENTRY_NAMES = _entry_names()
NAME_TO_ID = {v: k for k, v in ENTRY_NAMES.items()}


def _align(v, a):
    return v + (-v % a)


def _sha_range(fh, off, n):
    fh.seek(off)
    h = hashlib.sha256()
    while n > 0:
        chunk = fh.read(min(n, 1 << 20))
        if not chunk:
            break
        h.update(chunk)
        n -= len(chunk)
    return h.digest()


class Meta:
    def __init__(self, id_, name_off, flags1, flags2, offset, size):
        self.id, self.name_off, self.flags1, self.flags2, self.offset, self.size = id_, name_off, flags1, flags2, offset, size

    @property
    def key_index(self):
        return (self.flags2 & 0xF000) >> 12

    @property
    def encrypted(self):
        return bool(self.flags1 & _ENCRYPTED)

    def raw(self):
        return struct.pack('>IIIIII', self.id, self.name_off, self.flags1, self.flags2, self.offset, self.size) + bytes(8)

    @classmethod
    def parse(cls, buf):
        return cls(*struct.unpack_from('>IIIIII', buf))


def _entry_iv_key(meta, key):
    iv_key = crypto.sha256(meta.raw() + key)
    return iv_key[16:32], iv_key[:16]


class PkgReader:
    def __init__(self, fh):
        self.fh = fh
        fh.seek(0)
        hdr = fh.read(0x1100)
        if hdr[:4] != MAGIC:
            raise ValueError('Not a PS4 PKG (bad magic)')
        self.flags, = struct.unpack_from('>I', hdr, 4)
        self.entry_count, self.sc_entry_count, _, self.entry_table_offset, self.main_ent_data_size, self.body_offset, self.body_size = \
            struct.unpack_from('>IHHIIQQ', hdr, 0x10)
        self.content_id = hdr[0x40:0x70].split(b'\0')[0].decode('ascii', 'replace')
        if not _CONTENT_ID.match(self.content_id):
            raise ValueError('Not a PS4 PKG (bad content ID)')
        self.drm_type, self.content_type, self.content_flags, self.promote_size = struct.unpack_from('>IIII', hdr, 0x70)
        self.sc_entries1_hash, self.sc_entries2_hash, self.digest_table_hash, self.body_digest = \
            (hdr[o:o + 32] for o in (0x100, 0x120, 0x140, 0x160))
        (self.pfs_image_count, self.pfs_flags, self.pfs_image_offset, self.pfs_image_size, self.mount_image_offset,
         self.mount_image_size, self.package_size, self.pfs_signed_size, self.pfs_cache_size) = struct.unpack_from('>IQQQQQQII', hdr, 0x404)
        self.pfs_image_digest, self.pfs_signed_digest = hdr[0x440:0x460], hdr[0x460:0x480]
        self.header_digest, self.header_signature = hdr[0xFE0:0x1000], hdr[0x1000:0x1100]
        fh.seek(self.entry_table_offset)
        table = fh.read(self.entry_count * 32)
        self.metas = [Meta.parse(table[i * 32:]) for i in range(self.entry_count)]
        self._dk3 = None

    def meta(self, id_):
        return next((m for m in self.metas if m.id == id_), None)

    def name(self, meta):
        return ENTRY_NAMES.get(meta.id)

    def _raw(self, meta):
        self.fh.seek(meta.offset)
        return self.fh.read(meta.size)

    def dk3(self):
        if self._dk3 is None:
            m = self.meta(E_KEYS)
            if m is None:
                raise ValueError('Not a fake PKG (no entry keys)')
            data = self._raw(m)
            try:
                self._dk3 = crypto.rsa_decrypt(data[32 + 7 * 32 + 3 * 256:][:256], keys.PKG_DERIVED_KEY3)
            except ValueError:
                raise ValueError('Not a fake PKG (entry keys do not decrypt)') from None
        return self._dk3

    def ekpfs(self):
        m = self.meta(E_IMAGE_KEY)
        if m is None:
            raise ValueError('Not a fake PKG (no image key)')
        key, iv = _entry_iv_key(m, self.dk3())
        try:
            return crypto.rsa_decrypt(crypto.aes_cbc_decrypt(self._raw(m), key, iv), keys.FAKE)
        except ValueError:
            raise ValueError('Not a fake PKG (image key does not decrypt)') from None

    def entry(self, meta, decrypt=True):
        data = self._raw(meta)
        if not (decrypt and meta.encrypted and meta.key_index == 3):
            return data
        key, iv = _entry_iv_key(meta, self.dk3())
        padded = data + bytes(-len(data) % 16)
        return crypto.aes_cbc_decrypt(padded, key, iv)[:len(data)]

    def param_sfo(self):
        return ParamSfo.parse(self.entry(self.meta(E_PARAM_SFO)))

    def general_digests(self):
        data = self.entry(self.meta(E_GENERAL_DIGESTS))
        return {name: data[0x20 + i * 32:0x40 + i * 32] for i, name in enumerate(_GENERAL)}

    def compute_header_digest(self):
        self.fh.seek(0)
        head = self.fh.read(0x480)
        return crypto.sha256(head[:64] + head[0x400:0x480])

    def compute_content_digest(self):
        data = self.content_id.encode('ascii').ljust(48, b'\0') + struct.pack('>ii', self.drm_type, self.content_type)
        if self.content_type in (CT_AC, CT_GD) or self.content_flags & FLAG_GD_AC:
            data += self.pfs_image_digest
        data += crypto.sha256(self.param_sfo().major_param_string().encode('ascii'))
        return crypto.sha256(data)

    def pfs(self):
        base, ekpfs = self.pfs_image_offset, self.ekpfs()

        def read_at(off, n):
            self.fh.seek(base + off)
            return self.fh.read(n)
        return pfs.PfsReader(read_at, ekpfs=ekpfs, pfs_flags=self.pfs_flags)

    def inner(self):
        outer = self.pfs()
        image = next((f for f in outer.files() if f.path == 'pfs_image.dat'), None)
        if image is None:
            raise ValueError('PKG has no pfs_image.dat')
        return pfs.PfsReader(pfs.PfscReader(lambda off, n: outer.read_range(image, off, n)).read_at)


def _safe_join(root, rel):
    parts = rel.replace('\\', '/').split('/')
    if any(p in ('', '.', '..') or '\0' in p for p in parts):
        raise ValueError(f'Unsafe path in package: {rel!r}')
    return os.path.join(root, *parts)


def unpack(pkg_path, out_dir, on_progress, on_status):
    on_status('Reading package')
    on_progress(0.0)
    with open(pkg_path, 'rb') as fh:
        r = PkgReader(fh)
        inner = r.inner()
        content_dir = os.path.join(out_dir, r.content_id)
        os.makedirs(content_dir, exist_ok=True)
        on_status('Extracting metadata')
        on_progress(0.02)
        for m in r.metas:
            name = r.name(m)
            if name is None or m.id in REGENERATED:
                continue
            path = _safe_join(content_dir, 'sce_sys/' + name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, 'wb') as out:
                out.write(r.entry(m))
        on_progress(0.05)
        files = inner.files()
        for d in inner.dirs():
            os.makedirs(_safe_join(content_dir, d), exist_ok=True)
        total = sum(f.size for f in files) or 1
        done = [0]
        last = [-1]

        def on_bytes(n):
            done[0] += n
            pct = int(done[0] * 1000 / total)
            if pct != last[0]:
                last[0] = pct
                on_progress(0.05 + 0.95 * done[0] / total)
        for i, f in enumerate(files, 1):
            on_status(f'Extracting {f.path} ({i} of {len(files)})')
            path = _safe_join(content_dir, f.path)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, 'wb') as out:
                inner.read(f, out, on_bytes)
    on_progress(1.0)
    return content_dir


class _Entry:
    def __init__(self, id_, name, size, data=None, source=None):
        self.id, self.name, self.size, self.data, self.source = id_, name, size, data, source
        self.meta = None

    def write(self, fh):
        if self.source is not None:
            with open(self.source, 'rb') as src:
                while True:
                    chunk = src.read(1 << 20)
                    if not chunk:
                        break
                    fh.write(chunk)
        else:
            fh.write(self.data)


def _license_dat(content_id, content_type):
    tmp = crypto.sha256(content_id.encode('ascii').ljust(48, b'\0'))
    secret_iv, secret = tmp[:16], tmp[16:32] + bytes(128)
    secret = crypto.aes_cbc_encrypt(secret, keys.RIF_DEBUG_KEY, secret_iv)
    body = struct.pack('>ihhQqq', 0x52494600, 1, -1, 0, 1364222275, 0x7FFFFFFFFFFFFFFF)
    body += content_id.encode('ascii').ljust(48, b'\0')
    body += struct.pack('>hhhhiiiii', 0x200, 0xF, content_type, 3 if content_type == CT_GD else 0, 0, 0, 0, 1, 0)
    body += bytes(468) + bytes(32) + secret_iv + secret
    assert len(body) == 0x300
    return body + crypto.rsa_sign_sha256(crypto.sha256(body), keys.DEBUG_RIF)


def _license_info(content_id, content_type):
    return (content_id.encode('ascii').ljust(48, b'\0') + bytes(16) + struct.pack('>iiii', 0, content_type, 0, 1)).ljust(0x200, b'\0')


def _chunk_dat(content_id, package_size, inner_size):
    out = bytearray(416)
    out[:0x40] = struct.pack('<IHHHHHHIHHIHH', 0x6f676c70, 0, 0, 1, 1, 1, 1, 416, 0, 1, 0, 0, 0) + b'\xff' * 32
    out[0x40:0x40 + 36] = content_id.encode('ascii')
    struct.pack_into('<16I', out, 0xC0, 256, 32, 288, 2, 304, 9, 320, 16, 352, 32, 384, 2, 400, 12, 336, 16)
    out[0x100:0x120] = struct.pack('<BBB', 0x80, 0, 3) + bytes(0xB) + struct.pack('<HQII', 1, 0xFFFFFFFFFFFFFFFF, 0, 0)
    out[0x130:0x138] = b'Chunk #0'
    struct.pack_into('<QQ', out, 0x140, 0, package_size)
    struct.pack_into('<QQ', out, 0x150, 0, inner_size)
    out[0x160:0x180] = struct.pack('<B', 1) + bytes(0x13) + struct.pack('<HHII', 1, 1, 0, 0)
    out[0x190:0x19B] = b'Scenario #0'
    return bytes(out)


def _keys_entry(content_id, passcode):
    seed_digest = crypto.sha256(content_id.encode('ascii').ljust(48, b'\0'))
    digests, enc = [], []
    for i in range(7):
        k = crypto.compute_keys(content_id, passcode, i)
        digests.append(bytes(a ^ b for a, b in zip(crypto.sha256(k), k)))
        enc.append(crypto.rsa_encrypt_key(keys.PKG_PUBLIC_KEYS[i], passcode.encode('ascii') if i == 0 else k))
    return seed_digest + b''.join(digests) + b''.join(enc)


def _general_digests(values):
    out = struct.pack('>HH', 0xD256, 0x100) + bytes(24) + struct.pack('>I', sum(_GENERAL[k] for k in values))
    out += b''.join(values.get(name, bytes(32)) for name in _GENERAL)
    return out.ljust(0x180, b'\0')


def _output_path(out_dir, content_id):
    path = os.path.join(out_dir, content_id + '.pkg')
    n = 2
    while os.path.exists(path) or os.path.exists(path + '.part'):
        path = os.path.join(out_dir, f'{content_id} ({n}).pkg')
        n += 1
    return path


_PHASES = (('Writing files', 1), ('Signing', 1), ('Encrypting', 5), ('Hashing', 2))


def pack(folder, out_dir, on_progress, on_status):
    on_status('Scanning files')
    on_progress(0.0)
    sfo_path = os.path.join(folder, 'sce_sys', 'param.sfo')
    if not os.path.isfile(sfo_path):
        raise ValueError('The folder has no sce_sys/param.sfo')
    with open(sfo_path, 'rb') as f:
        sfo = ParamSfo.parse(f.read())
    content_id = sfo.get('CONTENT_ID')
    if not isinstance(content_id, str) or len(content_id) != 36:
        raise ValueError('param.sfo has no 36-character CONTENT_ID')
    category = sfo.get('CATEGORY') or ''
    content_type = CT_GD if category == 'gd' else CT_DP if category == 'gp' else CT_AC
    content_flags = FLAG_HAS_DATA | (FLAG_SUBSEQUENT_PATCH if content_type == CT_DP else FLAG_GD_AC)
    ekpfs = crypto.compute_keys(content_id, PASSCODE, 1)
    now = int(time.time())

    def is_entry(rel):
        return rel.startswith('sce_sys/') and rel[len('sce_sys/'):] in NAME_TO_ID
    root = pfs.fs_tree_from_folder(folder, is_entry)
    if content_type == CT_GD:
        sce_sys = next((d for d in root.dirs if d.name == 'sce_sys'), None) or root.add(pfs.FsDir('sce_sys'))
        if not any(f.name == 'keystone' for f in sce_sys.files):
            keystone = crypto.create_keystone(PASSCODE)
            sce_sys.add(pfs.FsFile('keystone', len(keystone), lambda fh, report: fh.write(keystone)))
    inner = pfs.PfsBuilder(root, sign=False, encrypt=False, file_time=now, min_blocks=0x55 if content_type == CT_GD else 0)
    outer_root = pfs.FsDir('')
    outer_root.add(pfs.inner_as_pfsc_file(inner))
    outer = pfs.PfsBuilder(outer_root, sign=True, encrypt=True, ekpfs=ekpfs, seed=bytes(16), file_time=now)
    pfs_size = outer.size()

    sfo.set_int('PUBTOOLVER', 0x02890000)
    sfo.set_str('PUBTOOLINFO', '', 0x200)
    entries = [
        _Entry(E_KEYS, None, 2048), _Entry(E_IMAGE_KEY, None, 256), _Entry(E_GENERAL_DIGESTS, None, 0x180),
        _Entry(E_METAS, None, 0), _Entry(E_DIGESTS, None, 0), _Entry(E_NAMES, None, 0),
    ]
    if content_type == CT_GD:
        entries += [_Entry(E_CHUNK_DAT, 'playgo-chunk.dat', 416), _Entry(E_CHUNK_SHA, 'playgo-chunk.sha', 0),
                    _Entry(E_MANIFEST, 'playgo-manifest.xml', len(_MANIFEST_XML), _MANIFEST_XML)]
    entries += [_Entry(E_LICENSE_DAT, None, 0x400), _Entry(E_LICENSE_INFO, None, 0x200),
                _Entry(E_PARAM_SFO, 'param.sfo', len(sfo.serialize())), _Entry(E_PSRESERVED, None, 0x2000, bytes(0x2000))]
    sce_sys_dir = os.path.join(folder, 'sce_sys')
    for dirpath, _, files in os.walk(sce_sys_dir):
        for name in sorted(files):
            rel = os.path.relpath(os.path.join(dirpath, name), sce_sys_dir).replace(os.sep, '/')
            id_ = NAME_TO_ID.get(rel)
            if id_ is None or id_ in REGENERATED or id_ == E_PARAM_SFO:
                continue
            full = os.path.join(dirpath, name)
            entries.append(_Entry(id_, rel, os.path.getsize(full), source=full))
    by_id = {e.id: e for e in entries}
    by_id[E_METAS].size = by_id[E_DIGESTS].size = len(entries) * 32
    names = [''] + sorted(e.name for e in entries if e.name)
    name_off = {}
    off = 0
    for n in names:
        name_off[n] = off
        off += len(n) + 1
    by_id[E_NAMES].data = b''.join(n.encode('ascii') + b'\0' for n in names)
    by_id[E_NAMES].size = len(by_id[E_NAMES].data)

    data_offset = _BODY_OFFSET
    for e in entries:
        size = e.size
        if e.id == E_CHUNK_SHA:
            est = _align(_BODY_OFFSET + sum(_align(x.size, 16) for x in entries), 0x80000) + pfs_size
            est += ((est + 16) // _CHUNK) * 4
            size = (est // _CHUNK) * 4
        e.meta = Meta(e.id, name_off.get(e.name or '', 0), _FLAGS1.get(e.id, 0), _FLAGS2.get(e.id, 0), data_offset, size)
        data_offset = _align(data_offset + size, 16)
    entries.sort(key=lambda e: e.id)
    body_size = _align(data_offset, 0x80000) - _BODY_OFFSET
    pfs_image_offset = _BODY_OFFSET + body_size
    package_size = pfs_image_offset + pfs_size
    main_ent_data_size = sum(by_id[i].meta.size for i in _SC_ENTRIES)
    if content_type == CT_GD:
        sha_size = 4 * (package_size // _CHUNK)
        if sha_size > by_id[E_CHUNK_SHA].meta.size:
            raise RuntimeError('PlayGo chunk hash table was not allocated enough space')
        by_id[E_CHUNK_SHA].meta.size = sha_size
        by_id[E_CHUNK_DAT].data = _chunk_dat(content_id, package_size, inner.size())
    stamp = datetime.datetime.now(datetime.timezone.utc)
    sfo.set_str('PUBTOOLINFO', f'c_date={stamp:%Y%m%d},c_time={stamp:%H%M%S},img0_l0_size={(package_size + 0xFFFFF) // (1 << 20)},'
                'img0_l1_size=0,img0_sc_ksize=512,img0_pc_ksize=832', 0x200)
    sfo_bytes = sfo.serialize()
    assert len(sfo_bytes) == by_id[E_PARAM_SFO].size
    by_id[E_PARAM_SFO].data = sfo_bytes
    by_id[E_KEYS].data = _keys_entry(content_id, PASSCODE)
    by_id[E_IMAGE_KEY].data = crypto.rsa_encrypt_key(keys.FAKE.n, ekpfs)
    by_id[E_LICENSE_DAT].data = _license_dat(content_id, content_type)
    by_id[E_LICENSE_INFO].data = _license_info(content_id, content_type)
    by_id[E_METAS].data = b''.join(e.meta.raw() for e in entries)

    header = {
        'content_type': content_type, 'content_flags': content_flags, 'entry_count': len(entries),
        'main_ent_data_size': main_ent_data_size, 'body_size': body_size, 'pfs_image_offset': pfs_image_offset,
        'pfs_image_size': pfs_size, 'package_size': package_size, 'content_id': content_id,
        'promote_size': _BODY_OFFSET + body_size if content_type == CT_GD else 0,
    }
    weights = dict(_PHASES)
    total_weight = sum(weights.values())
    done_weight = [0]
    last_pct = [-1]

    def report(frac):
        pct = int((done_weight[0] + frac) * 1000 / total_weight)
        if pct != last_pct[0]:
            last_pct[0] = pct
            on_progress(min(0.999, (done_weight[0] + frac) / total_weight))

    def phase(name):
        on_status(name)
        report(0.0)
    phase_of = {'write': 'Writing files', 'sign': 'Signing', 'encrypt': 'Encrypting'}
    current = [None]

    def pfs_progress(p, frac):
        name = phase_of[p]
        if current[0] != name:
            if current[0] is not None:
                done_weight[0] += weights[current[0]]
            current[0] = name
            phase(name)
        report(frac * weights[name])

    out_path = _output_path(out_dir, content_id)
    part = out_path + '.part'
    try:
        with open(part, 'w+b') as fh:
            fh.truncate(package_size)
            outer.write(fh, pfs_image_offset, pfs_progress)
            done_weight[0] += weights[current[0]]
            phase('Hashing')
            hashing = weights['Hashing']
            chunks = package_size // _CHUNK
            first_chunk = pfs_image_offset // _CHUNK
            if content_type == CT_GD:
                sha = bytearray(by_id[E_CHUNK_SHA].meta.size)
                for i in range(first_chunk, chunks):
                    sha[i * 4:i * 4 + 4] = _sha_range(fh, i * _CHUNK, _CHUNK)[:4]
                    if i % 64 == 0:
                        report(hashing * 0.5 * (i - first_chunk) / max(1, chunks - first_chunk))
                by_id[E_CHUNK_SHA].data = bytes(sha)
            header['pfs_signed_digest'] = _sha_range(fh, pfs_image_offset, 0x10000)
            header['pfs_image_digest'] = _sha_range(fh, pfs_image_offset, pfs_size)
            report(hashing * 0.9)
            head = _header_bytes(header)
            general = {
                'header': crypto.sha256(head[:64] + head[0x400:0x480]),
                'game': header['pfs_image_digest'],
                'major_param': crypto.sha256(sfo.major_param_string().encode('ascii')),
                'param': crypto.sha256(sfo_bytes),
            }
            content = content_id.encode('ascii').ljust(48, b'\0') + struct.pack('>ii', 0xF, content_type)
            if content_type in (CT_AC, CT_GD) or content_flags & FLAG_GD_AC:
                content += header['pfs_image_digest']
            general['content'] = crypto.sha256(content + general['major_param'])
            by_id[E_GENERAL_DIGESTS].data = _general_digests(general)
            by_id[E_DIGESTS].data = bytes(by_id[E_DIGESTS].meta.size)
            for e in entries:
                fh.seek(e.meta.offset)
                if e.meta.encrypted:
                    key, iv = _entry_iv_key(e.meta, crypto.compute_keys(content_id, PASSCODE, e.meta.key_index))
                    fh.write(crypto.aes_cbc_encrypt(e.data, key, iv))
                else:
                    e.write(fh)
            done_weight[0] += hashing
            phase('Finishing')
            digests = bytearray(by_id[E_DIGESTS].meta.size)
            for i, e in enumerate(entries):
                if i:
                    digests[32 * i:32 * i + 32] = _sha_range(fh, e.meta.offset, e.meta.size)
            fh.seek(by_id[E_DIGESTS].meta.offset)
            fh.write(digests)
            header['body_digest'] = _sha_range(fh, _BODY_OFFSET, body_size)
            header['digest_table_hash'] = crypto.sha256(digests)
            sc = []
            for id_ in _SC_ENTRIES:
                fh.seek(by_id[id_].meta.offset)
                sc.append(fh.read(by_id[id_].meta.size))
            header['sc_entries1_hash'] = crypto.sha256(b''.join(sc))
            header['sc_entries2_hash'] = crypto.sha256(b''.join(sc[:3]) + sc[3][:6 * 0x20])
            fh.seek(0)
            fh.write(_header_bytes(header))
            fh.seek(0xFE0)
            fh.write(_sha_range(fh, 0, 0xFE0))
            signature = crypto.rsa_encrypt_key(keys.PKG_SIGN_KEY, _sha_range(fh, 0, 0x1000))
            fh.seek(0x1000)
            fh.write(signature)
        os.replace(part, out_path)
    except BaseException:
        try:
            os.remove(part)
        except OSError:
            pass
        raise
    on_progress(1.0)
    return out_path


def _header_bytes(h):
    out = bytearray(0x490)
    out[:4] = MAGIC
    struct.pack_into('>IIIIHHIIQQ', out, 4, 1, 0, 0xF, h['entry_count'], 6, h['entry_count'], 0x2A80,
                     h['main_ent_data_size'], _BODY_OFFSET, h['body_size'])
    out[0x40:0x40 + 36] = h['content_id'].encode('ascii')
    struct.pack_into('>IIIIII', out, 0x70, 0xF, h['content_type'], h['content_flags'], h['promote_size'], 0x20161020, 0x1738551)
    struct.pack_into('>II', out, 0x98, 0, 1)
    for off, key in ((0x100, 'sc_entries1_hash'), (0x120, 'sc_entries2_hash'), (0x140, 'digest_table_hash'), (0x160, 'body_digest'),
                     (0x440, 'pfs_image_digest'), (0x460, 'pfs_signed_digest')):
        out[off:off + 32] = h.get(key, bytes(32))
    struct.pack_into('>IIQQQQQQII', out, 0x400, 1, 1, 0x80000000000003CC, h['pfs_image_offset'], h['pfs_image_size'], 0,
                     h['package_size'], h['package_size'], 0x10000, 0xD0000)
    return bytes(out)
