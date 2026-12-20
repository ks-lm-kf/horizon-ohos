import { http } from '@kit.NetworkKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { GameDataStore } from './GameDataStore';

const DOMAIN = 0x1234;
const TAG = 'HorizonCurseForge';
const API_BASE = 'https://api.curseforge.com/v1';
const USER_AGENT = 'horizon-rust/horizon-ohos/0.1.0 (HarmonyOS launcher)';
const MAX_FILE_BYTES = 64 * 1024 * 1024;
const ALLOWED_HOSTS: Array<string> = [
  'https://edge.forgecdn.net/',
  'https://mediafilez.forgecdn.net/'
];

export interface CurseForgeHit {
  id: number;
  name: string;
  summary: string;
  downloadCount: number;
  fileName: string;
  downloadUrl: string;
  fileLength: number;
  kind: 'resourcepack' | 'shader' | 'datapack';
}

interface CfFile {
  fileName?: string;
  downloadUrl?: string;
  fileLength?: number;
}

interface CfMod {
  id?: number;
  name?: string;
  summary?: string;
  downloadCount?: number;
  latestFiles?: Array<CfFile>;
}

interface CfSearchResp {
  data?: Array<CfMod>;
}

function classIdFor(kind: 'resourcepack' | 'shader' | 'datapack'): number {
  if (kind === 'shader') {
    return 6552;
  }
  if (kind === 'datapack') {
    return 6945;
  }
  return 12; // resource packs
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

function isAllowedHost(url: string): boolean {
  for (let i = 0; i < ALLOWED_HOSTS.length; i++) {
    if (url.startsWith(ALLOWED_HOSTS[i])) {
      return true;
    }
  }
  return false;
}

function ensureDir(dir: string): void {
  try {
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
  } catch (err) {
    hilog.error(DOMAIN, TAG, 'ensureDir failed (%{public}s): %{public}s', dir, JSON.stringify(err));
  }
}

export class CurseForgeService {
  static async search(
    apiKey: string,
    query: string,
    kind: 'resourcepack' | 'shader' | 'datapack'
  ): Promise<Array<CurseForgeHit>> {
    const key = apiKey.trim();
    if (key.length === 0) {
      throw new Error('请先在设置中填写你自己的 CurseForge API Key');
    }
    const url = `${API_BASE}/mods/search?gameId=432&classId=${classIdFor(kind)}&pageSize=15&sortField=2&sortOrder=desc&searchFilter=${encodeURIComponent(query.trim())}`;
    const req = http.createHttp();
    const text = await new Promise<string>((resolve, reject): void => {
      req.request(
        url,
        {
          method: http.RequestMethod.GET,
          header: {
            'User-Agent': USER_AGENT,
            'Accept': 'application/json',
            'x-api-key': key
          },
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 15000,
          readTimeout: 30000,
          maxLimit: 4 * 1024 * 1024
        },
        (err, data): void => {
          req.destroy();
          if (err) {
            reject(new Error(`网络错误: ${JSON.stringify(err)}`));
            return;
          }
          if (data.responseCode === 403) {
            reject(new Error('CurseForge API Key 无效或被拒绝 (HTTP 403)'));
            return;
          }
          if (data.responseCode !== 200 || typeof data.result !== 'string') {
            reject(new Error(`CurseForge HTTP ${data.responseCode}`));
            return;
          }
          resolve(data.result);
        }
      );
    });
    const parsed = JSON.parse(text) as CfSearchResp;
    const raw = parsed.data ?? [];
    const out: Array<CurseForgeHit> = [];
    for (let i = 0; i < raw.length; i++) {
      const m = raw[i];
      const files = m.latestFiles ?? [];
      if (!m.id || files.length === 0) {
        continue;
      }
      const f = files[0];
      if (!f.fileName || !f.downloadUrl || !isSafeFilename(f.fileName) || !isAllowedHost(f.downloadUrl)) {
        continue;
      }
      out.push({
        id: m.id,
        name: m.name ?? `${m.id}`,
        summary: m.summary ?? '',
        downloadCount: m.downloadCount ?? 0,
        fileName: f.fileName,
        downloadUrl: f.downloadUrl,
        fileLength: f.fileLength ?? 0,
        kind
      });
    }
    return out;
  }

  static async install(filesDir: string, hit: CurseForgeHit, worldFolder: string): Promise<string> {
    if (!isAllowedHost(hit.downloadUrl) || !isSafeFilename(hit.fileName)) {
      throw new Error('UNSAFE_FILE');
    }
    if (hit.kind === 'datapack' && worldFolder.length === 0) {
      throw new Error('NO_WORLD');
    }
    const req = http.createHttp();
    const bytes = await new Promise<ArrayBuffer>((resolve, reject): void => {
      req.request(
        hit.downloadUrl,
        {
          method: http.RequestMethod.GET,
          header: { 'User-Agent': USER_AGENT },
          expectDataType: http.HttpDataType.ARRAY_BUFFER,
          connectTimeout: 30000,
          readTimeout: 180000,
          maxLimit: MAX_FILE_BYTES
        },
        (err, data): void => {
          req.destroy();
          if (err) {
            reject(new Error(`下载失败: ${JSON.stringify(err)}`));
            return;
          }
          if (data.responseCode < 200 || data.responseCode >= 300 || !(data.result instanceof ArrayBuffer)) {
            reject(new Error(`下载失败 HTTP ${data.responseCode}`));
            return;
          }
          resolve(data.result);
        }
      );
    });
    const game = GameDataStore.gameDir(filesDir);
    let targetDir = `${game}/resourcepacks`;
    if (hit.kind === 'shader') {
      targetDir = `${game}/shaderpacks`;
    } else if (hit.kind === 'datapack') {
      targetDir = `${game}/saves/${worldFolder}/datapacks`;
    }
    ensureDir(targetDir);
    const partPath = `${targetDir}/.${hit.fileName}.part`;
    const finalPath = `${targetDir}/${hit.fileName}`;
    try {
      const f = fs.openSync(partPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(f.fd, bytes);
      fs.closeSync(f);
      if (fs.accessSync(finalPath)) {
        fs.unlinkSync(finalPath);
      }
      fs.renameSync(partPath, finalPath);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'CurseForge write failed: %{public}s', JSON.stringify(err));
      throw new Error(`写入失败: ${JSON.stringify(err)}`);
    }
    if (hit.kind === 'resourcepack') {
      GameDataStore.toggleResourcePack(filesDir, hit.fileName, true);
    } else if (hit.kind === 'shader') {
      GameDataStore.selectShaderPack(filesDir, hit.fileName);
    }
    return hit.fileName;
  }
}
