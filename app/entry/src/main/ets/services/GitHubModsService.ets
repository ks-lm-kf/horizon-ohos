import { http } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { GameDataStore } from './GameDataStore';

const DOMAIN = 0x1234;
const TAG = 'HorizonGitHub';
const USER_AGENT = 'horizon-rust/horizon-ohos/0.1.0 (HarmonyOS launcher)';
const MAX_ASSET_BYTES = 64 * 1024 * 1024;

const ALLOWED_ASSET_HOSTS: Array<string> = [
  'https://github.com/',
  'https://objects.githubusercontent.com/',
  'https://release-assets.githubusercontent.com/'
];

export interface GitHubReleaseAsset {
  name: string;
  downloadUrl: string;
  size: number;
  tagName: string;
  repoSlug: string;
  kind: 'mod' | 'resourcepack' | 'shader';
}

interface RawAsset {
  name?: string;
  browser_download_url?: string;
  size?: number;
}

interface RawRelease {
  tag_name?: string;
  assets?: Array<RawAsset>;
}

function bytesToHex(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.length; i++) {
    const h = bytes[i].toString(16);
    out += h.length === 1 ? `0${h}` : h;
  }
  return out;
}

function computeSha256Hex(data: ArrayBuffer): string {
  try {
    const md = cryptoFramework.createMd('SHA256');
    const bytes = new Uint8Array(data);
    const chunk = 65536;
    for (let offset = 0; offset < bytes.length; offset += chunk) {
      const end = Math.min(offset + chunk, bytes.length);
      md.updateSync({ data: bytes.subarray(offset, end) });
    }
    return bytesToHex(md.digestSync().data);
  } catch (err) {
    hilog.error(DOMAIN, TAG, 'SHA-256 compute failed: %{public}s', JSON.stringify(err));
    throw new Error('SHA256_FAILED');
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

function isAllowedAssetUrl(url: string): boolean {
  for (let i = 0; i < ALLOWED_ASSET_HOSTS.length; i++) {
    if (url.startsWith(ALLOWED_ASSET_HOSTS[i])) {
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

export interface ParsedGitHubLink {
  owner: string;
  repo: string;
  tag: string;
}

export function parseGitHubInput(raw: string): ParsedGitHubLink | null {
  let s = raw.trim();
  if (s.length === 0) {
    return null;
  }
  s = s.replace(/^https?:\/\/(www\.)?github\.com\//, '').split('?')[0].split('#')[0];
  s = s.replace(/\/+$/, '');
  const parts = s.split('/');
  if (parts.length < 2) {
    return null;
  }
  const owner = parts[0];
  const repo = parts[1].replace(/\.git$/, '');
  if (!/^[a-zA-Z0-9_.-]+$/.test(owner) || !/^[a-zA-Z0-9_.-]+$/.test(repo)) {
    return null;
  }
  let tag = '';
  if (parts.length >= 5 && parts[2] === 'releases' && parts[3] === 'tag') {
    tag = parts[4];
  }
  return { owner, repo, tag };
}

export class GitHubModsService {
  static async listReleaseAssets(rawInput: string): Promise<Array<GitHubReleaseAsset>> {
    const parsed = parseGitHubInput(rawInput);
    if (!parsed) {
      throw new Error('请输入 owner/repo 或 GitHub 仓库链接');
    }
    const endpoint = parsed.tag.length > 0
      ? `https://api.github.com/repos/${parsed.owner}/${parsed.repo}/releases/tags/${encodeURIComponent(parsed.tag)}`
      : `https://api.github.com/repos/${parsed.owner}/${parsed.repo}/releases/latest`;
    const req = http.createHttp();
    const text = await new Promise<string>((resolve, reject): void => {
      req.request(
        endpoint,
        {
          method: http.RequestMethod.GET,
          header: {
            'User-Agent': USER_AGENT,
            'Accept': 'application/vnd.github+json'
          },
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 15000,
          readTimeout: 30000,
          maxLimit: 2 * 1024 * 1024
        },
        (err, data): void => {
          req.destroy();
          if (err) {
            reject(new Error(`网络错误: ${JSON.stringify(err)}`));
            return;
          }
          if (data.responseCode === 404) {
            reject(new Error('未找到 Release（请确认仓库已发布 Release 附件）'));
            return;
          }
          if (data.responseCode !== 200 || typeof data.result !== 'string') {
            reject(new Error(`GitHub API HTTP ${data.responseCode}`));
            return;
          }
          resolve(data.result);
        }
      );
    });
    const rel = JSON.parse(text) as RawRelease;
    const tagName = rel.tag_name ?? 'latest';
    const assets = rel.assets ?? [];
    const out: Array<GitHubReleaseAsset> = [];
    for (let i = 0; i < assets.length; i++) {
      const a = assets[i];
      const name = a.name ?? '';
      const url = a.browser_download_url ?? '';
      const lower = name.toLowerCase();
      if (!isSafeFilename(name) || !isAllowedAssetUrl(url)) {
        continue;
      }
      let kind: 'mod' | 'resourcepack' | 'shader' | null = null;
      if (lower.endsWith('.hmod')) {
        kind = 'mod';
      } else if (lower.endsWith('.hshader')) {
        kind = 'shader';
      } else if (lower.endsWith('.zip')) {
        kind = 'resourcepack';
      }
      if (kind !== null) {
        out.push({
          name,
          downloadUrl: url,
          size: a.size ?? 0,
          tagName,
          repoSlug: `${parsed.owner}/${parsed.repo}`,
          kind
        });
      }
    }
    return out;
  }

  static async installAsset(filesDir: string, asset: GitHubReleaseAsset): Promise<string> {
    if (!isAllowedAssetUrl(asset.downloadUrl) || !isSafeFilename(asset.name)) {
      throw new Error('UNSAFE_ASSET');
    }
    const req = http.createHttp();
    const bytes = await new Promise<ArrayBuffer>((resolve, reject): void => {
      req.request(
        asset.downloadUrl,
        {
          method: http.RequestMethod.GET,
          header: { 'User-Agent': USER_AGENT },
          expectDataType: http.HttpDataType.ARRAY_BUFFER,
          connectTimeout: 30000,
          readTimeout: 180000,
          maxLimit: MAX_ASSET_BYTES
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
    const sha = computeSha256Hex(bytes);
    const game = GameDataStore.gameDir(filesDir);
    let targetDir = `${game}/horizon-mods`;
    if (asset.kind === 'resourcepack') {
      targetDir = `${game}/resourcepacks`;
    } else if (asset.kind === 'shader') {
      targetDir = `${game}/shaderpacks`;
    }
    ensureDir(targetDir);
    const partPath = `${targetDir}/.${asset.name}.part`;
    const finalPath = `${targetDir}/${asset.name}`;
    try {
      const f = fs.openSync(partPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(f.fd, bytes);
      fs.closeSync(f);
      if (fs.accessSync(finalPath)) {
        fs.unlinkSync(finalPath);
      }
      fs.renameSync(partPath, finalPath);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'GitHub asset write failed: %{public}s', JSON.stringify(err));
      throw new Error(`写入失败: ${JSON.stringify(err)}`);
    }
    if (asset.kind === 'mod') {
      const fallback = asset.name.substring(0, asset.name.length - 5);
      await GameDataStore.resolveHmodIdAndEnable(filesDir, asset.name, fallback);
    } else if (asset.kind === 'resourcepack') {
      GameDataStore.toggleResourcePack(filesDir, asset.name, true);
    } else if (asset.kind === 'shader') {
      GameDataStore.selectShaderPack(filesDir, asset.name);
    }
    hilog.info(DOMAIN, TAG, 'Installed GitHub asset %{public}s (sha256=%{public}s)', asset.name, sha);
    return `${asset.name} (${sha.substring(0, 8)})`;
  }
}
