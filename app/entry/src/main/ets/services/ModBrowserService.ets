import { http } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { GameDataStore } from './GameDataStore';

const DOMAIN = 0x1234;
const TAG = 'HorizonModBrowser';
const MODRINTH_API = 'https://api.modrinth.com/v2';
const CDN_PREFIX = 'https://cdn.modrinth.com/';
const USER_AGENT = 'horizon-rust/horizon-ohos/0.1.0 (HarmonyOS launcher)';
const MAX_DOWNLOAD_BYTES = 64 * 1024 * 1024;

export interface ModrinthHit {
  projectId: string;
  slug: string;
  title: string;
  description: string;
  author: string;
  downloads: number;
  projectType: string;
  iconUrl: string;
}

interface ModrinthSearchResponse {
  hits?: Array<Record<string, Object>>;
}

interface ModrinthVersionFile {
  url?: string;
  filename?: string;
  primary?: boolean;
  size?: number;
  hashes?: Record<string, string>;
}

interface ModrinthVersion {
  id?: string;
  version_number?: string;
  game_versions?: Array<string>;
  files?: Array<ModrinthVersionFile>;
}

interface BrowserManifestEntry {
  source: string;
  project_id: string;
  version: string;
  kind: string;
  file: string;
  sha512: string;
  world: string;
}

function bytesToHex(bytes: Uint8Array): string {
  const hexChars = '0123456789abcdef';
  let out = '';
  for (let i = 0; i < bytes.length; i++) {
    const b = bytes[i];
    out += hexChars.charAt((b >> 4) & 0x0f) + hexChars.charAt(b & 0x0f);
  }
  return out;
}

function computeSha512Hex(data: ArrayBuffer): string {
  try {
    const md = cryptoFramework.createMd('SHA512');
    const bytes = new Uint8Array(data);
    const chunk = 65536;
    for (let offset = 0; offset < bytes.length; offset += chunk) {
      const end = Math.min(offset + chunk, bytes.length);
      md.updateSync({ data: bytes.subarray(offset, end) });
    }
    const digest = md.digestSync();
    return bytesToHex(digest.data);
  } catch (err) {
    hilog.error(DOMAIN, TAG, 'SHA-512 failed: %{public}s', JSON.stringify(err));
    throw new Error('SHA512_ERROR');
  }
}

function isSafeFilename(name: string): boolean {
  if (name.length === 0 || name.startsWith('.') || name.indexOf('..') !== -1) {
    return false;
  }
  if (name.indexOf('/') !== -1 || name.indexOf('\\') !== -1) {
    return false;
  }
  return !/[<>:"|?*]/.test(name);
}

function ensureDir(dir: string): void {
  try {
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
  } catch (err) {
    hilog.error(DOMAIN, TAG, 'ensureDir failed: %{public}s', JSON.stringify(err));
  }
}

function recordInstalledEntry(filesDir: string, entry: BrowserManifestEntry): void {
  const path = `${GameDataStore.gameDir(filesDir)}/mod-browser.json`;
  let list: Array<BrowserManifestEntry> = [];
  try {
    if (fs.accessSync(path)) {
      const parsed = JSON.parse(fs.readTextSync(path)) as Array<BrowserManifestEntry>;
      if (Array.isArray(parsed)) {
        list = parsed.filter((e: BrowserManifestEntry): boolean => !(e.project_id === entry.project_id && e.world === entry.world));
      }
    }
  } catch (_err) {
    list = [];
  }
  list.push(entry);
  try {
    ensureDir(GameDataStore.gameDir(filesDir));
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
    fs.writeSync(file.fd, JSON.stringify(list, null, 2));
    fs.closeSync(file);
  } catch (err) {
    hilog.error(DOMAIN, TAG, 'Failed writing mod-browser.json: %{public}s', JSON.stringify(err));
  }
}

function httpGetText(url: string): Promise<string> {
  return new Promise<string>((resolve, reject): void => {
    const req = http.createHttp();
    req.request(
      url,
      {
        method: http.RequestMethod.GET,
        header: {
          'User-Agent': USER_AGENT,
          'Accept': 'application/json'
        },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 10000,
        readTimeout: 15000,
        maxLimit: 4 * 1024 * 1024
      },
      (err, data): void => {
        req.destroy();
        if (err) {
          reject(new Error(`HTTP error: ${JSON.stringify(err)}`));
          return;
        }
        if (data.responseCode < 200 || data.responseCode >= 300) {
          reject(new Error(`HTTP ${data.responseCode}`));
          return;
        }
        resolve(typeof data.result === 'string' ? data.result : String(data.result));
      }
    );
  });
}

function httpGetBytes(url: string): Promise<ArrayBuffer> {
  return new Promise<ArrayBuffer>((resolve, reject): void => {
    const req = http.createHttp();
    req.request(
      url,
      {
        method: http.RequestMethod.GET,
        header: {
          'User-Agent': USER_AGENT
        },
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 15000,
        readTimeout: 60000,
        maxLimit: MAX_DOWNLOAD_BYTES
      },
      (err, data): void => {
        req.destroy();
        if (err) {
          reject(new Error(`Download failed: ${JSON.stringify(err)}`));
          return;
        }
        if (data.responseCode < 200 || data.responseCode >= 300) {
          reject(new Error(`Download HTTP ${data.responseCode}`));
          return;
        }
        if (data.result instanceof ArrayBuffer) {
          resolve(data.result);
        } else {
          reject(new Error('Unexpected binary response'));
        }
      }
    );
  });
}

export class ModBrowserService {
  static async searchModrinth(
    query: string,
    kind: string,
    only263: boolean,
    limit: number
  ): Promise<Array<ModrinthHit>> {
    const facets: Array<Array<string>> = [[`project_type:${kind}`]];
    if (only263) {
      facets.push(['versions:26.3']);
    }
    const q = encodeURIComponent(query.trim());
    const f = encodeURIComponent(JSON.stringify(facets));
    const url = `${MODRINTH_API}/search?facets=${f}&index=downloads&limit=${limit}&query=${q}`;
    const body = await httpGetText(url);
    const parsed = JSON.parse(body) as ModrinthSearchResponse;
    const rawHits = parsed.hits ?? [];
    const out: Array<ModrinthHit> = [];
    for (let i = 0; i < rawHits.length; i++) {
      const h = rawHits[i];
      out.push({
        projectId: typeof h['project_id'] === 'string' ? h['project_id'] as string : '',
        slug: typeof h['slug'] === 'string' ? h['slug'] as string : '',
        title: typeof h['title'] === 'string' ? h['title'] as string : '',
        description: typeof h['description'] === 'string' ? h['description'] as string : '',
        author: typeof h['author'] === 'string' ? h['author'] as string : '',
        downloads: typeof h['downloads'] === 'number' ? h['downloads'] as number : 0,
        projectType: typeof h['project_type'] === 'string' ? h['project_type'] as string : kind,
        iconUrl: typeof h['icon_url'] === 'string' ? h['icon_url'] as string : ''
      });
    }
    return out;
  }

  static async installFromModrinth(
    filesDir: string,
    projectId: string,
    kind: string,
    only263: boolean,
    worldFolder: string
  ): Promise<string> {
    if (kind === 'datapack' && worldFolder.length === 0) {
      throw new Error('NO_WORLD');
    }
    const versionsRaw = await httpGetText(`${MODRINTH_API}/project/${encodeURIComponent(projectId)}/version`);
    const versions = JSON.parse(versionsRaw) as Array<ModrinthVersion>;
    if (!Array.isArray(versions) || versions.length === 0) {
      throw new Error('NO_VERSION');
    }
    let chosen: ModrinthVersion | null = null;
    if (only263) {
      for (let i = 0; i < versions.length; i++) {
        const gv = versions[i].game_versions ?? [];
        if (gv.indexOf('26.3') !== -1) {
          chosen = versions[i];
          break;
        }
      }
    }
    if (!chosen) {
      if (only263) {
        throw new Error('NO_26_3_VERSION');
      }
      chosen = versions[0];
    }
    const files = chosen.files ?? [];
    if (files.length === 0) {
      throw new Error('NO_FILE');
    }
    let targetFile: ModrinthVersionFile = files[0];
    for (let i = 0; i < files.length; i++) {
      if (files[i].primary === true) {
        targetFile = files[i];
        break;
      }
    }
    const url = targetFile.url ?? '';
    const filename = targetFile.filename ?? '';
    const hashes = targetFile.hashes;
    const expectedSha512 = (hashes && hashes['sha512'] ? hashes['sha512'] : '').toLowerCase();

    if (!url.startsWith(CDN_PREFIX)) {
      throw new Error('UNTRUSTED_HOST');
    }
    if (!isSafeFilename(filename)) {
      throw new Error('UNSAFE_FILENAME');
    }
    if (expectedSha512.length !== 128) {
      throw new Error('MISSING_SHA512');
    }

    const bytes = await httpGetBytes(url);
    if (typeof targetFile.size === 'number' && bytes.byteLength !== targetFile.size) {
      throw new Error('SIZE_MISMATCH');
    }
    const actualSha512 = computeSha512Hex(bytes);
    if (actualSha512 !== expectedSha512) {
      throw new Error('SHA512_MISMATCH');
    }

    const targetDir = kind === 'datapack'
      ? `${GameDataStore.gameDir(filesDir)}/saves/${worldFolder}/datapacks`
      : `${GameDataStore.gameDir(filesDir)}/resourcepacks`;
    ensureDir(targetDir);
    const partPath = `${targetDir}/.${filename}.part`;
    const finalPath = `${targetDir}/${filename}`;

    try {
      const f = fs.openSync(partPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(f.fd, bytes);
      fs.closeSync(f);
      if (fs.accessSync(finalPath)) {
        fs.unlinkSync(finalPath);
      }
      fs.renameSync(partPath, finalPath);
    } catch (err) {
      try {
        if (fs.accessSync(partPath)) {
          fs.unlinkSync(partPath);
        }
      } catch (_ignore) {
        // Ignore cleanup failure.
      }
      throw new Error(`WRITE_FAILED: ${JSON.stringify(err)}`);
    }

    if (kind === 'resourcepack') {
      GameDataStore.toggleResourcePack(filesDir, filename, true);
    }
    recordInstalledEntry(filesDir, {
      source: 'modrinth',
      project_id: projectId,
      version: chosen.version_number ?? chosen.id ?? 'unknown',
      kind,
      file: filename,
      sha512: actualSha512,
      world: kind === 'datapack' ? worldFolder : ''
    });
    return filename;
  }
}
