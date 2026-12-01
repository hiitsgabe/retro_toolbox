"""param.sfo reader and writer (port of LibOrbisPkg SFO/ParamSfo.cs)."""
import struct

INT, UTF8, UTF8_SPECIAL = 0x404, 0x204, 0x4
_MAGIC = b'\0PSF'


class ParamSfo:
    def __init__(self):
        self.values = {}

    @classmethod
    def parse(cls, data):
        start = 0x800 if data[:4] == b'SCEC' else 0
        if data[start:start + 4] != _MAGIC:
            raise ValueError('param.sfo is missing the PSF magic')
        key_table, data_table, count = struct.unpack_from('<III', data, start + 8)
        sfo = cls()
        for i in range(count):
            key_off, fmt, length, max_len, data_off = struct.unpack_from('<HHIII', data, start + 0x14 + i * 0x10)
            name_start = start + key_table + key_off
            name = data[name_start:data.index(b'\0', name_start)].decode('ascii')
            raw = data[start + data_table + data_off:][:max_len]
            if fmt == INT:
                value = struct.unpack_from('<i', raw)[0]
            elif fmt == UTF8:
                value = raw[:length - 1 if length > 0 else 0].decode('utf-8')
            elif fmt == UTF8_SPECIAL:
                value = raw[:length].decode('utf-8')
            else:
                raise ValueError(f'Unknown SFO type {fmt:#x}')
            sfo.values[name] = (fmt, value, max_len)
        sfo.values = dict(sorted(sfo.values.items()))
        return sfo

    def get(self, name):
        v = self.values.get(name)
        return None if v is None else v[1]

    def set_int(self, name, value):
        self.values[name] = (INT, value, 4)
        self.values = dict(sorted(self.values.items()))

    def set_str(self, name, value, max_len):
        self.values[name] = (UTF8, value, max_len)
        self.values = dict(sorted(self.values.items()))

    @staticmethod
    def _encode(fmt, value):
        if fmt == INT:
            return struct.pack('<i', value)
        if fmt == UTF8:
            return value.encode('utf-8') + b'\0'
        return value.encode('utf-8')

    def serialize(self):
        items = sorted(self.values.items())
        key_table = 0x14 + len(items) * 0x10
        key_size = sum(len(n) + 1 for n, _ in items)
        data_table = key_table + key_size
        data_table += (-data_table) % 4
        out = bytearray(data_table + sum(v[2] for _, v in items))
        out[:0x14] = _MAGIC + struct.pack('<IIII', 0x101, key_table, data_table, len(items))
        key_off = data_off = 0
        for i, (name, (fmt, value, max_len)) in enumerate(items):
            encoded = self._encode(fmt, value)
            struct.pack_into('<HHIII', out, 0x14 + i * 0x10, key_off, fmt, len(encoded), max_len, data_off)
            out[key_table + key_off:key_table + key_off + len(name)] = name.encode('ascii')
            out[data_table + data_off:data_table + data_off + len(encoded)] = encoded
            key_off += len(name) + 1
            data_off += max_len
        return bytes(out)

    def _text(self, name):
        v = self.values.get(name)
        if v is None:
            return ''
        return f'0x{v[1] & 0xFFFFFFFF:08x}' if v[0] == INT else v[1]

    def major_param_string(self):
        s = 'ATTRIBUTE' + self._text('ATTRIBUTE')
        if 'ATTRIBUTE2' in self.values:
            s += 'ATTRIBUTE2' + self._text('ATTRIBUTE2')
        return s + 'CATEGORY' + self._text('CATEGORY') + 'FORMAT' + self._text('FORMAT') + 'PUBTOOLVER' + self._text('PUBTOOLVER')
