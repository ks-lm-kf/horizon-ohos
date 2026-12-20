import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x1234;
const TAG = 'HorizonServersDat';

const TAG_END = 0;
const TAG_BYTE = 1;
const TAG_SHORT = 2;
const TAG_INT = 3;
const TAG_LONG = 4;
const TAG_FLOAT = 5;
const TAG_DOUBLE = 6;
const TAG_BYTE_ARRAY = 7;
const TAG_STRING = 8;
const TAG_LIST = 9;
const TAG_COMPOUND = 10;
const TAG_INT_ARRAY = 11;
const TAG_LONG_ARRAY = 12;

const MAX_NBT_BYTES = 4 * 1024 * 1024;
const MAX_DEPTH = 32;

const encoder = new util.TextEncoder();
const decoder = util.TextDecoder.create('utf-8');

class NbtField {
  name: string;
  tag: NbtTag;

  constructor(name: string, tag: NbtTag) {
    this.name = name;
    this.tag = tag;
  }
}

class NbtTag {
  id: number;
  numVal: number = 0;
  strVal: string = '';
  rawVal: Uint8Array = new Uint8Array(0);
  listElemId: number = TAG_END;
  listVal: Array<NbtTag> = [];
  fields: Array<NbtField> = [];

  constructor(id: number) {
    this.id = id;
  }
}

class ByteReader {
  bytes: Uint8Array;
  view: DataView;
  pos: number = 0;

  constructor(buf: ArrayBuffer) {
    this.bytes = new Uint8Array(buf);
    this.view = new DataView(buf);
  }

  ensure(n: number): void {
    if (n < 0 || this.pos + n > this.bytes.length) {
      throw new Error('NBT_EOF');
    }
  }

  readU8(): number {
    this.ensure(1);
    const v = this.view.getUint8(this.pos);
    this.pos += 1;
    return v;
  }

  readI8(): number {
    this.ensure(1);
    const v = this.view.getInt8(this.pos);
    this.pos += 1;
    return v;
  }

  readI16(): number {
    this.ensure(2);
    const v = this.view.getInt16(this.pos, false);
    this.pos += 2;
    return v;
  }

  readU16(): number {
    this.ensure(2);
    const v = this.view.getUint16(this.pos, false);
    this.pos += 2;
    return v;
  }

  readI32(): number {
    this.ensure(4);
    const v = this.view.getInt32(this.pos, false);
    this.pos += 4;
    return v;
  }

  readF32(): number {
    this.ensure(4);
    const v = this.view.getFloat32(this.pos, false);
    this.pos += 4;
    return v;
  }

  readF64(): number {
    this.ensure(8);
    const v = this.view.getFloat64(this.pos, false);
    this.pos += 8;
    return v;
  }

  readBytes(len: number): Uint8Array {
    this.ensure(len);
    const copy = this.bytes.slice(this.pos, this.pos + len);
    this.pos += len;
    return copy;
  }

  readString(): string {
    const len = this.readU16();
    const raw = this.readBytes(len);
    return decoder.decodeToString(raw);
  }
}

class ByteWriter {
  private bytes: Array<number> = [];

  writeU8(v: number): void {
    this.bytes.push(v & 0xff);
  }

  writeI8(v: number): void {
    this.bytes.push(v & 0xff);
  }

  writeI16(v: number): void {
    this.bytes.push((v >>> 8) & 0xff, v & 0xff);
  }

  writeU16(v: number): void {
    this.bytes.push((v >>> 8) & 0xff, v & 0xff);
  }

  writeI32(v: number): void {
    this.bytes.push((v >>> 24) & 0xff, (v >>> 16) & 0xff, (v >>> 8) & 0xff, v & 0xff);
  }

  writeF32(v: number): void {
    const tmp = new ArrayBuffer(4);
    new DataView(tmp).setFloat32(0, v, false);
    this.writeBytes(new Uint8Array(tmp));
  }

  writeF64(v: number): void {
    const tmp = new ArrayBuffer(8);
    new DataView(tmp).setFloat64(0, v, false);
    this.writeBytes(new Uint8Array(tmp));
  }

  writeBytes(data: Uint8Array): void {
    for (let i = 0; i < data.length; i++) {
      this.bytes.push(data[i] & 0xff);
    }
  }

  writeString(s: string): void {
    if (s.length === 0) {
      this.writeU16(0);
      return;
    }
    const encoded = encoder.encodeInto(s);
    if (encoded.length > 65535) {
      throw new Error('NBT_STRING_TOO_LONG');
    }
    this.writeU16(encoded.length);
    this.writeBytes(encoded);
  }

  toArrayBuffer(): ArrayBuffer {
    const out = new Uint8Array(this.bytes.length);
    for (let i = 0; i < this.bytes.length; i++) {
      out[i] = this.bytes[i];
    }
    return out.buffer;
  }
}

function readTagPayload(r: ByteReader, id: number, depth: number): NbtTag {
  if (depth > MAX_DEPTH) {
    throw new Error('NBT_DEPTH');
  }
  const tag = new NbtTag(id);
  if (id === TAG_BYTE) {
    tag.numVal = r.readI8();
  } else if (id === TAG_SHORT) {
    tag.numVal = r.readI16();
  } else if (id === TAG_INT) {
    tag.numVal = r.readI32();
  } else if (id === TAG_LONG) {
    tag.rawVal = r.readBytes(8);
  } else if (id === TAG_FLOAT) {
    tag.numVal = r.readF32();
  } else if (id === TAG_DOUBLE) {
    tag.numVal = r.readF64();
  } else if (id === TAG_BYTE_ARRAY) {
    const len = r.readI32();
    if (len < 0) {
      throw new Error('NBT_NEG_LEN');
    }
    tag.rawVal = r.readBytes(len);
  } else if (id === TAG_STRING) {
    tag.strVal = r.readString();
  } else if (id === TAG_LIST) {
    const elemId = r.readU8();
    const len = r.readI32();
    if (len < 0) {
      throw new Error('NBT_NEG_LEN');
    }
    tag.listElemId = elemId;
    const items: Array<NbtTag> = [];
    for (let i = 0; i < len; i++) {
      items.push(readTagPayload(r, elemId, depth + 1));
    }
    tag.listVal = items;
  } else if (id === TAG_COMPOUND) {
    const fields: Array<NbtField> = [];
    while (true) {
      const childId = r.readU8();
      if (childId === TAG_END) {
        break;
      }
      const name = r.readString();
      const child = readTagPayload(r, childId, depth + 1);
      fields.push(new NbtField(name, child));
    }
    tag.fields = fields;
  } else if (id === TAG_INT_ARRAY) {
    const len = r.readI32();
    if (len < 0) {
      throw new Error('NBT_NEG_LEN');
    }
    tag.numVal = len;
    tag.rawVal = r.readBytes(len * 4);
  } else if (id === TAG_LONG_ARRAY) {
    const len = r.readI32();
    if (len < 0) {
      throw new Error('NBT_NEG_LEN');
    }
    tag.numVal = len;
    tag.rawVal = r.readBytes(len * 8);
  } else {
    throw new Error(`NBT_UNKNOWN_TAG_${id}`);
  }
  return tag;
}

function writeTagPayload(w: ByteWriter, tag: NbtTag): void {
  const id = tag.id;
  if (id === TAG_BYTE) {
    w.writeI8(tag.numVal);
  } else if (id === TAG_SHORT) {
    w.writeI16(tag.numVal);
  } else if (id === TAG_INT) {
    w.writeI32(tag.numVal);
  } else if (id === TAG_LONG) {
    w.writeBytes(tag.rawVal);
  } else if (id === TAG_FLOAT) {
    w.writeF32(tag.numVal);
  } else if (id === TAG_DOUBLE) {
    w.writeF64(tag.numVal);
  } else if (id === TAG_BYTE_ARRAY) {
    w.writeI32(tag.rawVal.length);
    w.writeBytes(tag.rawVal);
  } else if (id === TAG_STRING) {
    w.writeString(tag.strVal);
  } else if (id === TAG_LIST) {
    w.writeU8(tag.listVal.length === 0 ? TAG_END : tag.listElemId);
    w.writeI32(tag.listVal.length);
    for (let i = 0; i < tag.listVal.length; i++) {
      writeTagPayload(w, tag.listVal[i]);
    }
  } else if (id === TAG_COMPOUND) {
    for (let i = 0; i < tag.fields.length; i++) {
      const f = tag.fields[i];
      w.writeU8(f.tag.id);
      w.writeString(f.name);
      writeTagPayload(w, f.tag);
    }
    w.writeU8(TAG_END);
  } else if (id === TAG_INT_ARRAY) {
    w.writeI32(tag.numVal);
    w.writeBytes(tag.rawVal);
  } else if (id === TAG_LONG_ARRAY) {
    w.writeI32(tag.numVal);
    w.writeBytes(tag.rawVal);
  }
}

function getField(compound: NbtTag, name: string): NbtTag | null {
  for (let i = 0; i < compound.fields.length; i++) {
    if (compound.fields[i].name === name) {
      return compound.fields[i].tag;
    }
  }
  return null;
}

function setField(compound: NbtTag, name: string, tag: NbtTag): void {
  for (let i = 0; i < compound.fields.length; i++) {
    if (compound.fields[i].name === name) {
      compound.fields[i].tag = tag;
      return;
    }
  }
  compound.fields.push(new NbtField(name, tag));
}

function removeField(compound: NbtTag, name: string): void {
  compound.fields = compound.fields.filter((f: NbtField): boolean => f.name !== name);
}

function makeStringTag(v: string): NbtTag {
  const t = new NbtTag(TAG_STRING);
  t.strVal = v;
  return t;
}

function makeByteTag(v: number): NbtTag {
  const t = new NbtTag(TAG_BYTE);
  t.numVal = v;
  return t;
}

function makeIntTag(v: number): NbtTag {
  const t = new NbtTag(TAG_INT);
  t.numVal = v;
  return t;
}

export interface ServerEntry {
  name: string;
  ip: string;
  // -1 = prompt, 0 = disabled, 1 = enabled
  acceptTextures: number;
  icon: string;
  acceptedCodeOfConduct: number;
}

function isHiddenEntry(tag: NbtTag): boolean {
  const h = getField(tag, 'hidden');
  if (!h) {
    return false;
  }
  if (h.id === TAG_BYTE || h.id === TAG_SHORT || h.id === TAG_INT) {
    return (h.numVal & 0xff) !== 0;
  }
  if (h.id === TAG_LONG && h.rawVal.length === 8) {
    return h.rawVal[7] !== 0;
  }
  return false;
}

function readRootCompound(path: string): NbtTag | null {
  try {
    if (!fs.accessSync(path)) {
      return null;
    }
    const stat = fs.statSync(path);
    if (stat.size <= 0 || stat.size > MAX_NBT_BYTES) {
      return null;
    }
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    const buf = new ArrayBuffer(stat.size);
    const read = fs.readSync(file.fd, buf);
    fs.closeSync(file);
    if (read <= 0) {
      return null;
    }
    const r = new ByteReader(buf.slice(0, read));
    const rootId = r.readU8();
    if (rootId !== TAG_COMPOUND) {
      return null;
    }
    r.readString(); // root name (typically "")
    return readTagPayload(r, TAG_COMPOUND, 0);
  } catch (err) {
    const msg = err instanceof Error ? err.message : JSON.stringify(err);
    hilog.error(DOMAIN, TAG, 'Failed reading servers.dat: %{public}s', msg);
    return null;
  }
}

export class ServersDatStore {
  static isValidAddress(raw: string): boolean {
    const text = raw.trim();
    if (text.length === 0 || text.indexOf(' ') !== -1) {
      return false;
    }
    if (text.startsWith('[')) {
      const close = text.indexOf(']');
      if (close <= 1) {
        return false;
      }
      const host = text.substring(1, close);
      if (host.indexOf(':') === -1) {
        return false;
      }
      const tail = text.substring(close + 1);
      if (tail.length === 0) {
        return true;
      }
      if (!tail.startsWith(':')) {
        return false;
      }
      const p = tail.substring(1);
      if (!/^\d+$/.test(p)) {
        return false;
      }
      const port = Number(p);
      return port >= 1 && port <= 65535;
    }
    const colon = text.lastIndexOf(':');
    if (colon !== -1 && text.indexOf(':') === colon) {
      const host = text.substring(0, colon);
      const p = text.substring(colon + 1);
      if (host.length === 0 || !/^\d+$/.test(p)) {
        return false;
      }
      const port = Number(p);
      return port >= 1 && port <= 65535;
    }
    return true;
  }

  static load(gameDir: string): Array<ServerEntry> {
    const path = `${gameDir}/servers.dat`;
    const root = readRootCompound(path);
    if (!root) {
      return [];
    }
    const listTag = getField(root, 'servers');
    if (!listTag || listTag.id !== TAG_LIST) {
      return [];
    }
    const out: Array<ServerEntry> = [];
    for (let i = 0; i < listTag.listVal.length; i++) {
      const entry = listTag.listVal[i];
      if (entry.id !== TAG_COMPOUND || isHiddenEntry(entry)) {
        continue;
      }
      const ipTag = getField(entry, 'ip');
      if (!ipTag || ipTag.id !== TAG_STRING || ipTag.strVal.length === 0) {
        continue;
      }
      const nameTag = getField(entry, 'name');
      const iconTag = getField(entry, 'icon');
      const acceptTag = getField(entry, 'acceptTextures');
      const cocTag = getField(entry, 'acceptedCodeOfConduct');
      let acceptTextures = -1;
      if (acceptTag && acceptTag.id === TAG_BYTE) {
        acceptTextures = acceptTag.numVal !== 0 ? 1 : 0;
      }
      out.push({
        name: nameTag && nameTag.id === TAG_STRING ? nameTag.strVal : ipTag.strVal,
        ip: ipTag.strVal,
        acceptTextures,
        icon: iconTag && iconTag.id === TAG_STRING ? iconTag.strVal : '',
        acceptedCodeOfConduct: cocTag && cocTag.id === TAG_INT ? cocTag.numVal : 0
      });
    }
    return out;
  }

  static save(gameDir: string, shown: Array<ServerEntry>): boolean {
    const path = `${gameDir}/servers.dat`;
    const existing = readRootCompound(path);
    const hiddenTags: Array<NbtTag> = [];
    if (existing) {
      const listTag = getField(existing, 'servers');
      if (listTag && listTag.id === TAG_LIST) {
        for (let i = 0; i < listTag.listVal.length; i++) {
          const t = listTag.listVal[i];
          if (t.id === TAG_COMPOUND && isHiddenEntry(t)) {
            hiddenTags.push(t);
          }
        }
      }
    }

    const outList = new NbtTag(TAG_LIST);
    outList.listElemId = TAG_COMPOUND;
    const allTags: Array<NbtTag> = [];
    for (let i = 0; i < shown.length; i++) {
      const s = shown[i];
      const c = new NbtTag(TAG_COMPOUND);
      setField(c, 'name', makeStringTag(s.name.length > 0 ? s.name : s.ip));
      setField(c, 'ip', makeStringTag(s.ip));
      if (s.icon.length > 0) {
        setField(c, 'icon', makeStringTag(s.icon));
      }
      if (s.acceptTextures === 0 || s.acceptTextures === 1) {
        setField(c, 'acceptTextures', makeByteTag(s.acceptTextures));
      } else {
        removeField(c, 'acceptTextures');
      }
      if (s.acceptedCodeOfConduct !== 0) {
        setField(c, 'acceptedCodeOfConduct', makeIntTag(s.acceptedCodeOfConduct));
      }
      setField(c, 'hidden', makeByteTag(0));
      allTags.push(c);
    }
    for (let i = 0; i < hiddenTags.length; i++) {
      allTags.push(hiddenTags[i]);
    }
    outList.listVal = allTags;

    const root = new NbtTag(TAG_COMPOUND);
    setField(root, 'servers', outList);

    try {
      if (!fs.accessSync(gameDir)) {
        fs.mkdirSync(gameDir, true);
      }
      const w = new ByteWriter();
      w.writeU8(TAG_COMPOUND);
      w.writeString('');
      writeTagPayload(w, root);
      const data = w.toArrayBuffer();
      const tmp = `${gameDir}/servers.dat_tmp`;
      const f = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(f.fd, data);
      fs.closeSync(f);
      if (fs.accessSync(path)) {
        fs.unlinkSync(path);
      }
      fs.renameSync(tmp, path);
      return true;
    } catch (err) {
      const msg = err instanceof Error ? `${err.name}: ${err.message}` : JSON.stringify(err);
      hilog.error(DOMAIN, TAG, 'Failed writing servers.dat: %{public}s', msg);
      return false;
    }
  }
}
