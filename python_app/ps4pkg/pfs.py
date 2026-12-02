"""PFS image reader and builder (port of LibOrbisPkg PFS/*)."""
import os
import struct
import zlib

from . import crypto

BLOCK = 0x10000
XTS_SECTOR = 0x1000
_SECTORS_PER_BLOCK = BLOCK // XTS_SECTOR
_MAGIC = 20130315
MODE_SIGNED, MODE_ENCRYPTED, MODE_ALWAYS = 0x1, 0x4, 0x8
INODE_DIR, INODE_FILE, RX_ONLY = 0x4000, 0x8000, 0o555
FLAG_COMPRESSED, FLAG_UNK2, FLAG_UNK3, FLAG_READONLY, FLAG_INTERNAL = 0x1, 0x4, 0x8, 0x10, 0x20000
DT_FILE, DT_DIR, DT_DOT, DT_DOTDOT = 2, 3, 4, 5
_D32, _S32, _S64 = 0xA8, 0x2C8, 0x310
_DIRENT_MAX = 280
_SIG_ENTRY = 36
_HEADER_SIG_RANGE = 0x5A0


def ceil_div(a, b):
    return -(-a // b)


class Dinode:
    def __init__(self, kind):
        self.kind = kind
        self.mode = self.nlink = self.flags = 0
        self.size = self.size_comp = 0
        self.time = 0
        self.uid = self.gid = self.unk1 = self.unk2 = 0
        self.blocks = 0
        self.db = [0] * 12
        self.ib = [0] * 5
        self.db_sig = [bytes(32)] * 12
        self.ib_sig = [bytes(32)] * 5

    @property
    def start_block(self):
        return self.db[0]

    @classmethod
    def read(cls, buf, off, kind):
        d = cls(kind)
        (d.mode, d.nlink, d.flags, d.size, d.size_comp, d.time, _, _, _,
         _, _, _, _, d.uid, d.gid, d.unk1, d.unk2) = struct.unpack_from('<HHIqqqqqqIIIIIIQQ', buf, off)
        pos = off + 0x60
        if kind == _S64:
            d.blocks = struct.unpack_from('<Q', buf, pos)[0]
            pos += 8
            fmt, step, signed = '<q', 40, True
        else:
            d.blocks = struct.unpack_from('<I', buf, pos)[0]
            pos += 4
            fmt, step, signed = '<i', (36 if kind == _S32 else 4), kind == _S32
        for lst, sigs in ((d.db, d.db_sig), (d.ib, d.ib_sig)):
            for i in range(len(lst)):
                if signed:
                    sigs[i] = bytes(buf[pos:pos + 32])
                lst[i] = struct.unpack_from(fmt, buf, pos + (32 if signed else 0))[0]
                pos += step
        return d

    def write(self):
        out = bytearray(struct.pack('<HHIqqqqqqIIIIIIQQ', self.mode, self.nlink, self.flags, self.size, self.size_comp,
                                    self.time, self.time, self.time, self.time, 0, 0, 0, 0, self.uid, self.gid, self.unk1, self.unk2))
        if self.kind == _S64:
            out += struct.pack('<Q', self.blocks)
            for lst, sigs in ((self.db, self.db_sig), (self.ib, self.ib_sig)):
                for b, s in zip(lst, sigs):
                    out += s + struct.pack('<q', b)
        else:
            out += struct.pack('<I', self.blocks)
            for lst, sigs in ((self.db, self.db_sig), (self.ib, self.ib_sig)):
                for b, s in zip(lst, sigs):
                    out += (s if self.kind == _S32 else b'') + struct.pack('<i', b)
        assert len(out) == self.kind
        return bytes(out)


class Header:
    def __init__(self):
        self.mode = MODE_ALWAYS
        self.block_size = BLOCK
        self.dinode_count = self.ndblock = self.dinode_block_count = 0
        self.inode_block_sig = Dinode(_S64)
        self.inode_block_sig.nlink = 1
        self.inode_block_sig.flags = FLAG_READONLY
        self.inode_block_sig.size = self.inode_block_sig.size_comp = BLOCK
        self.inode_block_sig.blocks = 1
        self.seed = None

    @classmethod
    def parse(cls, buf):
        h = cls()
        version, magic = struct.unpack_from('<qq', buf, 0)
        if version != 1 or magic != _MAGIC:
            raise ValueError('Not a PFS image')
        h.mode, = struct.unpack_from('<H', buf, 0x1C)
        h.block_size, = struct.unpack_from('<I', buf, 0x20)
        h.dinode_count, h.ndblock, h.dinode_block_count = struct.unpack_from('<qqq', buf, 0x30)
        h.inode_block_sig = Dinode.read(buf, 0x50, _S64)
        h.seed = bytes(buf[0x370:0x380])
        return h

    @property
    def signed(self):
        return bool(self.mode & MODE_SIGNED)

    @property
    def encrypted(self):
        return bool(self.mode & MODE_ENCRYPTED)

    def serialize(self):
        out = bytearray(BLOCK)
        struct.pack_into('<qqqBBBBHHIIqqqqq', out, 0, 1, _MAGIC, 0, 0, 0, 1, 0, self.mode, 0, self.block_size, 0,
                         1, self.dinode_count, self.ndblock, self.dinode_block_count, 0)
        out[0x50:0x50 + _S64] = self.inode_block_sig.write()
        if self.seed is not None:
            struct.pack_into('<i', out, 0x36C, 1)
            out[0x370:0x380] = self.seed
        else:
            struct.pack_into('<i', out, 0x368, 1)
        return bytes(out)


class Dirent:
    def __init__(self, ino, name, kind):
        self.ino, self.name, self.kind = ino, name, kind

    @property
    def ent_size(self):
        n = len(self.name) + 17
        return n + (-n % 8)

    def write(self):
        return struct.pack('<IIII', self.ino, self.kind, len(self.name), self.ent_size) + self.name.encode('ascii').ljust(self.ent_size - 16, b'\0')

    @staticmethod
    def read(buf, off):
        ino, kind, name_len, ent_size = struct.unpack_from('<IIII', buf, off)
        if ent_size == 0:
            return None, 0
        return Dirent(ino, bytes(buf[off + 16:off + 16 + name_len]).decode('ascii', 'replace'), kind), ent_size


def fpt_hash(name):
    h = 0
    for c in name:
        h = (ord(c.upper()) + 31 * h) & 0xFFFFFFFF
    return h


class PfsFile:
    def __init__(self, path, size, blocks, compressed_size, ino):
        self.path, self.size, self.blocks, self.compressed_size, self.ino = path, size, blocks, compressed_size, ino


class PfsReader:
    def __init__(self, read_at, ekpfs=None, pfs_flags=0):
        self._raw = read_at
        self.hdr = Header.parse(read_at(0, 0x400))
        self._xts = None
        if self.hdr.encrypted:
            if ekpfs is None:
                raise ValueError('PFS image is encrypted but no key was provided')
            tweak, data = crypto.pfs_enc_keys(ekpfs, self.hdr.seed, bool(pfs_flags & 0x2000000000000000))
            self._xts = crypto.Xts(data, tweak)
        kind = _S32 if self.hdr.signed else _D32
        per_block = BLOCK // kind
        self.dinodes = []
        for i in range(self.hdr.dinode_block_count):
            buf = self.read_block(1 + i)
            for j in range(per_block):
                if len(self.dinodes) >= self.hdr.dinode_count:
                    break
                self.dinodes.append(Dinode.read(buf, j * kind, kind))
        self._root = self._load_dir(0, '')
        self._uroot = next((c for c in self._root if isinstance(c, tuple) and c[0] == 'uroot'), None)
        if self._uroot is None:
            raise ValueError('Invalid PFS image (no uroot)')

    def _read(self, off, n):
        if self._xts is None:
            return self._raw(off, n)
        first, last = off // XTS_SECTOR, (off + n - 1) // XTS_SECTOR
        raw = self._raw(first * XTS_SECTOR, (last - first + 1) * XTS_SECTOR)
        out = bytearray()
        for s in range(first, last + 1):
            chunk = raw[(s - first) * XTS_SECTOR:(s - first + 1) * XTS_SECTOR]
            out += chunk if s < _SECTORS_PER_BLOCK or len(chunk) < XTS_SECTOR else self._xts.decrypt(chunk, s)
        return bytes(out[off - first * XTS_SECTOR:][:n])

    def read_block(self, block):
        return self._read(block * BLOCK, BLOCK)

    def _load_dir(self, ino_no, path):
        ino = self.dinodes[ino_no]
        if ino.blocks < 1 or ino.start_block < 1:
            raise ValueError(f'inode {ino_no} is corrupt')
        children = []
        for b in range(ino.start_block, ino.start_block + ino.blocks):
            buf = self.read_block(b)
            pos = 0
            while pos + 16 <= BLOCK:
                d, size = Dirent.read(buf, pos)
                if d is None:
                    break
                child = f'{path}/{d.name}' if path else d.name
                if d.kind == DT_FILE:
                    children.append(self._load_file(d.ino, child))
                elif d.kind == DT_DIR:
                    children.append((d.name, self._load_dir(d.ino, child)))
                pos += size
        return children

    def _blocks_of(self, ino):
        if not self.hdr.signed or ino.blocks <= 1:
            return list(range(ino.start_block, ino.start_block + ino.blocks))
        blocks = ino.db[:min(12, ino.blocks)]
        spb = BLOCK // _SIG_ENTRY
        remaining = ino.blocks - 12
        if remaining > 0:
            buf = self.read_block(ino.ib[0])
            blocks += [struct.unpack_from('<i', buf, i * _SIG_ENTRY + 32)[0] for i in range(min(remaining, spb))]
            remaining -= spb
        if remaining > 0:
            top = self.read_block(ino.ib[1])
            for j in range(ceil_div(remaining, spb)):
                buf = self.read_block(struct.unpack_from('<i', top, j * _SIG_ENTRY + 32)[0])
                blocks += [struct.unpack_from('<i', buf, i * _SIG_ENTRY + 32)[0] for i in range(min(remaining - j * spb, spb))]
        return blocks

    def _load_file(self, ino_no, path):
        ino = self.dinodes[ino_no]
        return PfsFile(path, ino.size, self._blocks_of(ino), ino.size_comp, ino_no)

    def superroot_names(self):
        return [c[0] if isinstance(c, tuple) else c.path for c in self._root]

    def _walk(self):
        files, dirs = [], []

        def walk(children, prefix):
            for c in children:
                if isinstance(c, tuple):
                    dirs.append(prefix + c[0])
                    walk(c[1], prefix + c[0] + '/')
                else:
                    f = PfsFile(prefix + c.path.rsplit('/', 1)[-1], c.size, c.blocks, c.compressed_size, c.ino)
                    files.append(f)
        walk(self._uroot[1], '')
        return files, dirs

    def files(self):
        return self._walk()[0]

    def dirs(self):
        return self._walk()[1]

    def read_range(self, f, off, n):
        out = bytearray()
        end = min(off + n, f.size)
        while off < end:
            b, within = divmod(off, BLOCK)
            take = min(BLOCK - within, end - off)
            out += self._read(f.blocks[b] * BLOCK + within, take)
            off += take
        return bytes(out)

    def read_bytes(self, f):
        return self.read_range(f, 0, f.size)

    def read(self, f, dest, on_bytes=None):
        left = f.size
        for b in f.blocks:
            if left <= 0:
                break
            chunk = self._read(b * BLOCK, min(BLOCK, left))
            dest.write(chunk)
            left -= len(chunk)
            if on_bytes:
                on_bytes(len(chunk))


class PfscReader:
    def __init__(self, read_at):
        self._raw = read_at
        hdr = read_at(0, 0x30)
        if hdr[:4] != b'PFSC':
            raise ValueError('Not a PFSC file')
        self.block_size, block_size2, offsets, _, self.data_length = struct.unpack_from('<iqqQq', hdr, 0x0C)
        if self.block_size != block_size2:
            raise ValueError('Not a PFSC file: block size mismatch')
        n = self.data_length // block_size2
        self._map = struct.unpack('<%dq' % (n + 1), read_at(offsets, (n + 1) * 8))

    def _sector(self, idx):
        start, size = self._map[idx], self._map[idx + 1] - self._map[idx]
        if size == self.block_size:
            return self._raw(start, size)
        if size > self.block_size:
            return bytes(self.block_size)
        return zlib.decompressobj(-15).decompress(self._raw(start + 2, size - 2))[:self.block_size].ljust(self.block_size, b'\0')

    def read_at(self, off, n):
        out = bytearray()
        end = min(off + n, self.data_length)
        while off < end:
            idx, within = divmod(off, self.block_size)
            take = min(self.block_size - within, end - off)
            out += self._sector(idx)[within:within + take]
            off += take
        return bytes(out)


class FsNode:
    def __init__(self, name):
        self.name = name
        self.parent = None
        self.ino = None

    def full_path(self, suffix=''):
        return suffix if self.parent is None else self.parent.full_path('/' + self.name + suffix)


class FsFile(FsNode):
    def __init__(self, name, size, source, compressed_size=None, compress=False):
        super().__init__(name)
        self.size, self.source, self.compress = size, source, compress
        self.compressed_size = size if compressed_size is None else compressed_size

    def write(self, fh, report):
        if callable(self.source):
            self.source(fh, report)
            return
        done = 0
        with open(self.source, 'rb') as src:
            while True:
                chunk = src.read(1 << 20)
                if not chunk:
                    break
                fh.write(chunk)
                done += len(chunk)
                report(done)


class FsDir(FsNode):
    def __init__(self, name):
        super().__init__(name)
        self.dirs, self.files, self.dirents = [], [], []

    @property
    def size(self):
        pos = 0
        for d in self.dirents:
            if pos % BLOCK > BLOCK - _DIRENT_MAX:
                pos += BLOCK - pos % BLOCK
            pos += d.ent_size
        return pos

    def all_dirs(self):
        out = list(self.dirs)
        for d in self.dirs:
            out += d.all_dirs()
        return out

    def all_files(self):
        out = list(self.files)
        for d in self.all_dirs():
            out += d.files
        return out

    def add(self, node):
        node.parent = self
        (self.dirs if isinstance(node, FsDir) else self.files).append(node)
        return node


def fs_tree_from_folder(folder, exclude):
    root = FsDir('')

    def fill(node, path, rel):
        for name in sorted(os.listdir(path)):
            full = os.path.join(path, name)
            child_rel = f'{rel}/{name}' if rel else name
            if not name.isascii():
                raise ValueError(f'File name is not ASCII: {child_rel}')
            if os.path.isdir(full):
                fill(node.add(FsDir(name)), full, child_rel)
            elif not exclude(child_rel):
                node.add(FsFile(name, os.path.getsize(full), full))
    fill(root, folder, '')
    return root


class _FlatPathTable:
    def __init__(self, nodes):
        hashes, groups = {}, {}
        collision = False
        for n in nodes:
            h = fpt_hash(n.full_path())
            if h in hashes:
                hashes[h] = 0x80000000
                groups[h].append(n)
                collision = True
            else:
                hashes[h] = n.ino_number | (0x20000000 if isinstance(n, FsDir) else 0)
                groups[h] = [n]
        self.resolver = None
        if collision:
            offset, ents = 0, []
            for h in sorted(k for k, v in hashes.items() if v == 0x80000000):
                hashes[h] = 0x80000000 | offset
                group = [Dirent(n.ino_number, n.full_path(), DT_DIR if isinstance(n, FsDir) else DT_FILE) for n in groups[h]]
                ents.append(group)
                offset += sum(d.ent_size for d in group) + 0x18
            self.resolver = b''.join(b''.join(d.write() for d in group) + bytes(0x18) for group in ents)
        self.data = b''.join(struct.pack('<II', h, hashes[h]) for h in sorted(hashes))


class PfsBuilder:
    def __init__(self, root, *, sign, encrypt, ekpfs=None, seed=None, file_time, min_blocks=0):
        self.root, self.sign, self.encrypt, self.ekpfs, self.file_time = root, sign, encrypt, ekpfs, file_time
        self.kind = _S32 if sign else _D32
        self.hdr = Header()
        self.hdr.mode = (MODE_SIGNED if sign else 0) | (MODE_ENCRYPTED if encrypt else 0) | MODE_ALWAYS
        self.hdr.seed = seed if (encrypt or sign) else None
        self.inodes = []
        self.final_sigs = [(0, 0x380, _HEADER_SIG_RANGE)]
        self.data_sigs = []
        self.empty_block = 4
        self.all_dirs = sorted(root.all_dirs(), key=lambda d: d.full_path())
        self.all_files = sorted(root.all_files(), key=lambda f: f.full_path())
        self.all_nodes = self.all_dirs + self.all_files
        self._setup_root(len({fpt_hash(n.full_path()) for n in self.all_nodes}) < len(self.all_nodes))
        self._add_dir_inodes()
        self._add_file_inodes()
        for n in self.all_nodes:
            n.ino_number = n.ino.number
        self.fpt = _FlatPathTable(self.all_nodes)
        self.all_nodes.insert(0, root)
        self._layout()
        self.hdr.ndblock = max(self.hdr.ndblock, min_blocks)

    def size(self):
        return self.hdr.ndblock * BLOCK

    def _make_inode(self, mode, blocks, size=0, size_comp=0, nlink=1, number=0, flags=0):
        ino = Dinode(self.kind)
        ino.mode, ino.blocks, ino.size, ino.size_comp, ino.nlink, ino.number = mode, blocks, size, size_comp, nlink, number
        ino.flags = flags | ((FLAG_UNK2 | FLAG_UNK3) if self.sign else 0)
        ino.time = self.file_time
        return ino

    def _setup_root(self, has_collision):
        n = 0
        self.super_root_ino = self._make_inode(INODE_DIR | RX_ONLY, 1, 65536, 65536, 1, n, FLAG_INTERNAL | FLAG_READONLY)
        n += 1
        self.fpt_ino = self._make_inode(INODE_FILE | RX_ONLY, 1, number=n, flags=FLAG_INTERNAL | FLAG_READONLY)
        n += 1
        self.inodes = [self.super_root_ino, self.fpt_ino]
        self.cr_ino = None
        if has_collision:
            self.cr_ino = self._make_inode(INODE_FILE | RX_ONLY, 1, number=n, flags=FLAG_INTERNAL | FLAG_READONLY)
            self.inodes.append(self.cr_ino)
            n += 1
        uroot = self._make_inode(INODE_DIR | RX_ONLY, 1, 65536, 65536, 3, n, FLAG_READONLY)
        self.super_root_dirents = [Dirent(self.fpt_ino.number, 'flat_path_table', DT_FILE)]
        if self.cr_ino:
            self.super_root_dirents.append(Dirent(self.cr_ino.number, 'collision_resolver', DT_FILE))
        self.super_root_dirents.append(Dirent(uroot.number, 'uroot', DT_DIR))
        self.root.name = 'uroot'
        self.root.ino = uroot
        self.root.dirents = [Dirent(uroot.number, '.', DT_DOT), Dirent(uroot.number, '..', DT_DOTDOT)]
        if self.sign:
            for ino in (self.super_root_ino, self.fpt_ino, uroot):
                ino.flags &= ~FLAG_READONLY

    def _add_dir_inodes(self):
        self.inodes.append(self.root.ino)
        for d in self.all_dirs:
            ino = self._make_inode(INODE_DIR | RX_ONLY, 1, 65536, nlink=2, number=len(self.inodes), flags=FLAG_READONLY)
            d.ino = ino
            d.dirents += [Dirent(ino.number, '.', DT_DOT), Dirent(d.parent.ino.number, '..', DT_DOTDOT)]
            d.parent.dirents.append(Dirent(ino.number, d.name, DT_DIR))
            d.parent.ino.nlink += 1
            self.inodes.append(ino)

    def _add_file_inodes(self):
        for f in self.all_files:
            ino = self._make_inode(INODE_FILE | RX_ONLY, ceil_div(f.size, BLOCK), f.size, f.compressed_size, number=len(self.inodes),
                                   flags=FLAG_READONLY | (FLAG_COMPRESSED if f.compress else 0))
            if self.sign:
                ino.flags &= ~FLAG_READONLY
            f.ino = ino
            f.parent.dirents.append(Dirent(ino.number, f.name, DT_FILE))
            self.inodes.append(ino)

    def _ino_offset(self, number, db=0):
        return BLOCK + self.kind * number + 0x64 + _SIG_ENTRY * db

    def _indirect_blocks(self, size):
        spb = BLOCK // _SIG_ENTRY
        blocks, ib = ceil_div(size, BLOCK), 0
        if blocks > 12:
            blocks -= 12
            ib += 1
        if blocks > spb:
            blocks -= spb
            ib += 1 + ceil_div(blocks, spb)
        return ib

    def _layout(self):
        hdr, sig = self.hdr, self.hdr.inode_block_sig
        hdr.ndblock = 1
        hdr.dinode_count = len(self.inodes)
        hdr.dinode_block_count = ceil_div(len(self.inodes), BLOCK // self.kind)
        sig.blocks = hdr.dinode_block_count
        sig.size = sig.size_comp = hdr.dinode_block_count * BLOCK
        sig.time = self.file_time
        fpt_size = len(self.fpt.data)
        if self.sign:
            sig.flags = 0
            for i in range(hdr.dinode_block_count):
                sig.db[i] = 1 + i
                self.final_sigs.append((1 + i, 0xB8 + _SIG_ENTRY * i, BLOCK))
            hdr.ndblock += hdr.dinode_block_count
            self.super_root_ino.db[0] = hdr.dinode_block_count + 1
            self.final_sigs.append((self.super_root_ino.start_block, self._ino_offset(self.super_root_ino.number), BLOCK))
            hdr.ndblock += self.super_root_ino.blocks
            self.fpt_ino.db[0] = self.super_root_ino.start_block + 1
            self.fpt_ino.size = self.fpt_ino.size_comp = fpt_size
            self.fpt_ino.blocks = ceil_div(fpt_size, BLOCK)
            self.final_sigs.append((self.fpt_ino.start_block, self._ino_offset(self.fpt_ino.number), BLOCK))
            for i in range(1, min(self.fpt_ino.blocks, 12)):
                self.fpt_ino.db[i] = hdr.ndblock
                hdr.ndblock += 1
                self.final_sigs.append((self.fpt_ino.start_block, self._ino_offset(self.fpt_ino.number, i), BLOCK))
            hdr.ndblock += 1
            self.empty_block = hdr.ndblock
            hdr.ndblock += 1
            ib_start = hdr.ndblock
            hdr.ndblock += sum(self._indirect_blocks(n.size) for n in self.all_nodes)
            spb = BLOCK // _SIG_ENTRY
            for n in self.all_nodes:
                blocks = self._place(n)
                for i in range(min(blocks, 12)):
                    self.data_sigs.append((hdr.ndblock, self._ino_offset(n.ino.number, i), BLOCK))
                    hdr.ndblock += 1
                if blocks > 12:
                    self.final_sigs.append((ib_start, self._ino_offset(n.ino.number, 12), BLOCK))
                    for i in range(12, min(blocks, 12 + spb)):
                        self.data_sigs.append((hdr.ndblock, ib_start * BLOCK + (i - 12) * _SIG_ENTRY, BLOCK))
                        hdr.ndblock += 1
                    ib_start += 1
                if blocks > 12 + spb:
                    done = 12 + spb
                    self.final_sigs.append((ib_start, self._ino_offset(n.ino.number, 13), BLOCK))
                    ib1 = ib_start
                    for i in range(spb):
                        if done >= blocks:
                            break
                        ib_start += 1
                        self.final_sigs.append((ib_start, ib1 * BLOCK + i * _SIG_ENTRY, BLOCK))
                        for j in range(spb):
                            if done >= blocks:
                                break
                            self.data_sigs.append((hdr.ndblock, ib_start * BLOCK + j * _SIG_ENTRY, BLOCK))
                            hdr.ndblock += 1
                            done += 1
                    ib_start += 1
        else:
            sig.db[0] = hdr.ndblock
            hdr.ndblock += 1
            for i in range(1, hdr.dinode_block_count):
                if i < 12:
                    sig.db[i] = -1
                hdr.ndblock += 1
            self.super_root_ino.db[0] = hdr.ndblock
            hdr.ndblock += self.super_root_ino.blocks
            self.fpt_ino.db[0] = hdr.ndblock
            hdr.ndblock += 1
            self.fpt_ino.size = self.fpt_ino.size_comp = fpt_size
            self.fpt_ino.blocks = ceil_div(fpt_size, BLOCK)
            for i in range(1, min(self.fpt_ino.blocks, 12)):
                self.fpt_ino.db[i] = hdr.ndblock
                hdr.ndblock += 1
            if self.cr_ino is None:
                hdr.ndblock += 1
            else:
                cr_size = len(self.fpt.resolver)
                self.cr_ino.db[0] = hdr.ndblock
                hdr.ndblock += 1
                self.cr_ino.size = self.cr_ino.size_comp = cr_size
                self.cr_ino.blocks = ceil_div(cr_size, BLOCK)
                for i in range(1, min(self.cr_ino.blocks, 12)):
                    self.cr_ino.db[i] = hdr.ndblock
                    hdr.ndblock += 1
            for n in self.all_nodes:
                blocks = self._place(n)
                for i in range(1, min(blocks, 12)):
                    n.ino.db[i] = -1
                hdr.ndblock += blocks

    def _place(self, n):
        blocks = ceil_div(n.size, BLOCK)
        n.ino.db[0] = self.hdr.ndblock
        n.ino.blocks = blocks
        n.ino.size = blocks * BLOCK if isinstance(n, FsDir) else n.size
        if n.ino.size_comp == 0:
            n.ino.size_comp = n.ino.size
        return blocks

    def write(self, fh, base, on_progress):
        self._write_data(fh, base, on_progress)
        if self.sign:
            self._sign(fh, base, on_progress)
        if self.encrypt:
            self._encrypt(fh, base, on_progress)

    def _write_data(self, fh, base, on_progress):
        fh.seek(base)
        fh.write(self.hdr.serialize())
        pos = BLOCK
        for ino in self.inodes:
            if pos % BLOCK > BLOCK - self.kind:
                pos += BLOCK - pos % BLOCK
            fh.seek(base + pos)
            fh.write(ino.write())
            pos += self.kind
        fh.seek(base + BLOCK * (self.hdr.dinode_block_count + 1))
        fh.write(b''.join(d.write() for d in self.super_root_dirents))
        nodes = list(self.all_nodes)
        fpt_file = FsFile('flat_path_table', len(self.fpt.data), lambda f, r: f.write(self.fpt.data))
        fpt_file.ino = self.fpt_ino
        nodes.insert(0, fpt_file)
        if self.cr_ino is not None:
            cr_file = FsFile('collision_resolver', len(self.fpt.resolver), lambda f, r: f.write(self.fpt.resolver))
            cr_file.ino = self.cr_ino
            nodes.insert(1, cr_file)
        total = sum(f.size for f in nodes if isinstance(f, FsFile)) or 1
        done = [0]
        for n in nodes:
            fh.seek(base + n.ino.start_block * BLOCK)
            if isinstance(n, FsDir):
                pos = 0
                for d in n.dirents:
                    if pos % BLOCK > BLOCK - _DIRENT_MAX:
                        pos += BLOCK - pos % BLOCK
                        fh.seek(base + n.ino.start_block * BLOCK + pos)
                    fh.write(d.write())
                    pos += d.ent_size
            else:
                start = done[0]
                n.write(fh, lambda written: on_progress('write', (start + written) / total))
                done[0] = start + n.size
                on_progress('write', done[0] / total)

    def _sign(self, fh, base, on_progress):
        key = crypto.pfs_sign_key(self.ekpfs, self.hdr.seed)
        total = len(self.data_sigs) + len(self.final_sigs)
        for i, (block, off, size) in enumerate(self.data_sigs + list(reversed(self.final_sigs))):
            fh.seek(base + block * BLOCK)
            sig = crypto.hmac_sha256(key, fh.read(size))
            fh.seek(base + off)
            fh.write(sig + struct.pack('<i', block))
            if i % 64 == 0:
                on_progress('sign', i / total)
        on_progress('sign', 1.0)

    def _encrypt(self, fh, base, on_progress):
        tweak, data = crypto.pfs_enc_keys(self.ekpfs, self.hdr.seed)
        xts = crypto.Xts(data, tweak)
        for block in range(1, self.hdr.ndblock):
            if block == self.empty_block:
                continue
            fh.seek(base + block * BLOCK)
            plain = fh.read(BLOCK)
            enc = b''.join(xts.encrypt(plain[i * XTS_SECTOR:(i + 1) * XTS_SECTOR], block * _SECTORS_PER_BLOCK + i) for i in range(_SECTORS_PER_BLOCK))
            fh.seek(base + block * BLOCK)
            fh.write(enc)
            if block % 16 == 0:
                on_progress('encrypt', block / self.hdr.ndblock)
        on_progress('encrypt', 1.0)


def pfsc_header(inner_size):
    num_blocks = ceil_div(inner_size, BLOCK)
    extra = max(0, ((8 + num_blocks * 8 - 0xFC00) + 0xFFFF) // BLOCK)
    header_size = BLOCK + extra * BLOCK
    out = bytearray(header_size)
    out[:0x30] = b'PFSC' + struct.pack('<iiiqqqq', 0, 6, BLOCK, BLOCK, 0x400, header_size, num_blocks * BLOCK)
    struct.pack_into('<%dq' % (num_blocks + 1), out, 0x400, *(header_size + i * BLOCK for i in range(num_blocks + 1)))
    return bytes(out)


def inner_as_pfsc_file(inner):
    header = pfsc_header(inner.size())

    def write(fh, report):
        fh.write(header)
        base = fh.tell()
        inner.write(fh, base, lambda phase, frac: report(len(header) + int(frac * inner.size())))
    return FsFile('pfs_image.dat', len(header) + inner.size(), write, compressed_size=inner.size(), compress=True)
