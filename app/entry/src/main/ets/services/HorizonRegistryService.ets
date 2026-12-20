import { http } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import horizonBridge from 'libhorizon_bridge.so';
import { GameDataStore } from './GameDataStore';

const DOMAIN = 0x1234;
const TAG = 'HorizonRegistry';
const USER_AGENT = 'horizon-rust/horizon-ohos/0.1.0 (HarmonyOS launcher)';
const MAX_PACKAGE_BYTES = 64 * 1024 * 1024;

const ALLOWED_DOWNLOAD_HOSTS: Array<string> = [
  'https://github.com/',
  'https://objects.githubusercontent.com/',
  'https://release-assets.githubusercontent.com/',
  'https://dl.playhorizon.dev/'
];

export type CompatStatus = 'ready' | 'pending' | 'unsupported';

export interface RegistryProject {
  id: string;
  kind: string; // 'mod' | 'resourcepack' | 'shader' | 'shaderpack' | 'datapack' | 'native-mod'
  name: string;
  summary: string;
  authors: string;
  downloads: number;
  version: string;
  gameVersion: string;
  fileName: string;
  fileUrl: string;
  fileSize: number;
  fileSha256: string;
  supportedOnOhos: boolean;
  compatStatus: CompatStatus;
  compatLabel: string;
  compatReason: string;
  hostedUrl: string;
  hostedSha256: string;
  hostedSize: number;
  hostedFile: string;
}

interface HostedWasmEntry {
  status?: string;
  mode?: string;
  reason?: string;
  file?: string;
  url?: string;
  size?: number;
  sha256?: string;
}

interface HostedWasmIndexJson {
  schema?: number;
  upstream_commit?: string;
  entries?: Record<string, HostedWasmEntry>;
}

interface RegistryFileInfo {
  name?: string;
  url?: string;
  size?: number;
  sha256?: string;
}

interface RegistryVersionInfo {
  version?: string;
  game?: string;
  file?: RegistryFileInfo;
}

interface RegistryRawProject {
  id?: string;
  kind?: string;
  name?: string;
  summary?: string;
  authors?: Array<string>;
  downloads?: number;
  versions?: Array<RegistryVersionInfo>;
}

interface RegistryIndexJson {
  schema?: number;
  projects?: Array<RegistryRawProject>;
}

interface BrowserManifestEntry {
  source: string;
  project_id: string;
  version: string;
  kind: string;
  file: string;
  sha256: string;
  world: string;
}

function bytesToHex(bytes: Uint8Array): string {
  const hex = '0123456789abcdef';
  let out = '';
  for (let i = 0; i < bytes.length; i++) {
    const b = bytes[i];
    out += hex.charAt((b >> 4) & 0x0f) + hex.charAt(b & 0x0f);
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
    hilog.error(DOMAIN, TAG, 'SHA-256 failed: %{public}s', JSON.stringify(err));
    throw new Error('SHA256_ERROR');
  }
}

function isAllowedHost(url: string): boolean {
  for (let i = 0; i < ALLOWED_DOWNLOAD_HOSTS.length; i++) {
    if (url.startsWith(ALLOWED_DOWNLOAD_HOSTS[i])) {
      return true;
    }
  }
  return false;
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

function recordEntry(filesDir: string, entry: BrowserManifestEntry): void {
  const game = GameDataStore.gameDir(filesDir);
  const path = `${game}/mod-browser.json`;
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
    ensureDir(game);
    const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
    fs.writeSync(f.fd, JSON.stringify(list, null, 2));
    fs.closeSync(f);
  } catch (err) {
    hilog.error(DOMAIN, TAG, 'Failed writing mod-browser.json: %{public}s', JSON.stringify(err));
  }
}

function formatHttpError(err: Object): string {
  const raw = JSON.stringify(err);
  if (raw.indexOf('2300028') !== -1) {
    return '下载超时（GitHub 直连较慢，请重试或改用「导入 .hmod」）';
  }
  if (raw.indexOf('2300006') !== -1) {
    return 'DNS 解析失败，请检查网络连接';
  }
  if (raw.indexOf('2300007') !== -1) {
    return '无法连接服务器，请检查网络';
  }
  return `下载失败: ${raw}`;
}

function httpGetBytesOnce(url: string, maxLimit: number): Promise<ArrayBuffer> {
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
        connectTimeout: 30000,
        readTimeout: 180000,
        maxLimit
      },
      (err, data): void => {
        req.destroy();
        if (err) {
          reject(new Error(formatHttpError(err as Object)));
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

async function httpGetBytes(url: string, maxLimit: number): Promise<ArrayBuffer> {
  try {
    return await httpGetBytesOnce(url, maxLimit);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    if (msg.indexOf('下载超时') !== -1) {
      hilog.warn(DOMAIN, TAG, 'HTTP timeout on %{public}s, retrying once', url);
      return await httpGetBytesOnce(url, maxLimit);
    }
    throw (err instanceof Error ? err : new Error(msg));
  }
}

async function httpGetStringOnce(url: string): Promise<string> {
  return new Promise<string>((resolve, reject): void => {
    const req = http.createHttp();
    req.request(
      url,
      {
        method: http.RequestMethod.GET,
        header: { 'User-Agent': USER_AGENT },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 30000,
        readTimeout: 60000,
        maxLimit: 4 * 1024 * 1024
      },
      (err, data): void => {
        req.destroy();
        if (err) {
          reject(new Error(formatHttpError(err as Object)));
          return;
        }
        if (data.responseCode !== 200 || typeof data.result !== 'string') {
          reject(new Error(`HTTP ${data.responseCode}`));
          return;
        }
        resolve(data.result);
      }
    );
  });
}

function parseHostedWasmJson(text: string): Map<string, HostedWasmEntry> {
  const map = new Map<string, HostedWasmEntry>();
  const parsed = JSON.parse(text) as HostedWasmIndexJson;
  if (parsed.entries) {
    const keys = Object.keys(parsed.entries);
    for (let i = 0; i < keys.length; i++) {
      const k = keys[i];
      map.set(k, parsed.entries[k]);
    }
  }
  return map;
}

async function fetchHostedWasmMap(filesDir: string, indexUrl: string): Promise<Map<string, HostedWasmEntry>> {
  const clean = indexUrl.trim();
  const cachePath = `${filesDir}/horizon/ohos-wasm-index.json`;
  if (clean.length > 0 && (clean.startsWith('https://') || clean.startsWith('http://'))) {
    for (let attempt = 0; attempt < 2; attempt++) {
      try {
        const text = await httpGetStringOnce(clean);
        const map = parseHostedWasmJson(text);
        if (map.size > 0) {
          try {
            ensureDir(`${filesDir}/horizon`);
            const f = fs.openSync(cachePath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
            fs.writeSync(f.fd, text);
            fs.closeSync(f);
          } catch (_writeErr) {
            // Keep in-memory index even if cache write fails.
          }
          hilog.info(DOMAIN, TAG, 'Loaded hosted Wasm index (live): %{public}d entries', map.size);
          return map;
        }
      } catch (err) {
        const msg = err instanceof Error ? err.message : JSON.stringify(err);
        hilog.warn(DOMAIN, TAG, 'Hosted Wasm index fetch attempt %{public}d failed: %{public}s', attempt + 1, msg);
      }
    }
  }
  try {
    if (fs.accessSync(cachePath)) {
      const cached = fs.readTextSync(cachePath);
      const map = parseHostedWasmJson(cached);
      if (map.size > 0) {
        hilog.info(DOMAIN, TAG, 'Loaded hosted Wasm index (cache): %{public}d entries', map.size);
        return map;
      }
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : JSON.stringify(err);
    hilog.warn(DOMAIN, TAG, 'Hosted Wasm index cache read failed: %{public}s', msg);
  }
  hilog.warn(DOMAIN, TAG, 'Hosted Wasm index unavailable (fallback classification)');
  return new Map<string, HostedWasmEntry>();
}

function parseProjects(indexText: string, hosted: Map<string, HostedWasmEntry>): Array<RegistryProject> {
  const parsed = JSON.parse(indexText) as RegistryIndexJson;
  const raw = parsed.projects ?? [];
  const out: Array<RegistryProject> = [];
  for (let i = 0; i < raw.length; i++) {
    const p = raw[i];
    const id = p.id ?? '';
    const kind = p.kind ?? '';
    const versions = p.versions ?? [];
    if (id.length === 0 || versions.length === 0) {
      continue;
    }
    const v = versions[0];
    const file = v.file;
    if (!file || !file.name || !file.url || !file.sha256) {
      continue;
    }
    let compatStatus: CompatStatus = 'pending';
    let compatLabel = '待编译';
    let compatReason = '';
    let hostedUrl = '';
    let hostedSha256 = '';
    let hostedSize = 0;
    let hostedFile = '';
    const isPack = kind === 'resourcepack' || kind === 'shader' || kind === 'shaderpack' || kind === 'datapack';
    const h = hosted.get(id);
    if (isPack) {
      compatStatus = 'ready';
      compatLabel = '可用';
    } else if (h) {
      if (h.status === 'ready') {
        compatStatus = 'ready';
        if (h.mode === 'hosted_wasm' && h.url && h.sha256) {
          compatLabel = '可用·Wasm';
          hostedUrl = h.url;
          hostedSha256 = h.sha256.toLowerCase();
          hostedSize = h.size ?? 0;
          hostedFile = h.file ?? `${id}.hmod`;
        } else {
          compatLabel = '可用·内容';
        }
      } else if (h.status === 'unsupported') {
        compatStatus = 'unsupported';
        compatLabel = '暂不支持';
        compatReason = h.reason ?? '含 Mixin 或原生专属接口';
      } else {
        compatStatus = 'pending';
        compatLabel = '待编译';
        compatReason = h.reason ?? '等待 GitHub 托管构建或本地编译服务';
      }
    } else if (kind === 'mod') {
      compatStatus = 'pending';
      compatLabel = '待校验';
      compatReason = '尚未获取到托管索引，可尝试直接下载或等待构建';
    } else {
      compatStatus = 'pending';
      compatLabel = '待编译';
      compatReason = '仅含 Rust 源码，等待托管 Wasm 构建';
    }
    const supported = compatStatus === 'ready' || (kind === 'mod' && !h);
    out.push({
      id,
      kind,
      name: p.name && p.name.length > 0 ? p.name : id,
      summary: p.summary ?? '',
      authors: p.authors ? p.authors.join(', ') : '',
      downloads: p.downloads ?? 0,
      version: v.version ?? '',
      gameVersion: v.game ?? '',
      fileName: file.name,
      fileUrl: file.url,
      fileSize: file.size ?? 0,
      fileSha256: file.sha256.toLowerCase(),
      supportedOnOhos: supported,
      compatStatus,
      compatLabel,
      compatReason,
      hostedUrl,
      hostedSha256,
      hostedSize,
      hostedFile
    });
  }
  out.sort((a: RegistryProject, b: RegistryProject): number => b.downloads - a.downloads);
  return out;
}

export interface RegistryVerifiedMeta {
  verified: boolean;
  epoch: number;
  seq: number;
  issuedAt: string;
}

interface NativeRegistryState {
  phase?: string;
  verified?: boolean;
  epoch?: number;
  seq?: number;
  message?: string;
  error?: string;
}

let memoryCache: Array<RegistryProject> = [];

function waitMs(ms: number): Promise<void> {
  return new Promise<void>((resolve): void => {
    setTimeout((): void => {
      resolve();
    }, ms);
  });
}

async function requestWasmBuild(
  builderBaseUrl: string,
  project: RegistryProject
): Promise<ArrayBuffer> {
  const endpoint = `${builderBaseUrl.replace(/\/+$/, '')}/build`;
  const payload = JSON.stringify({
    url: project.fileUrl,
    sha256: project.fileSha256,
    id: project.id,
    kind: project.kind
  });
  return new Promise<ArrayBuffer>((resolve, reject): void => {
    const req = http.createHttp();
    req.request(
      endpoint,
      {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'application/json',
          'User-Agent': USER_AGENT
        },
        extraData: payload,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 15000,
        readTimeout: 360000,
        maxLimit: MAX_PACKAGE_BYTES
      },
      (err, data): void => {
        req.destroy();
        if (err) {
          reject(new Error(`编译服务连接失败: ${JSON.stringify(err)}`));
          return;
        }
        if (data.responseCode === 200 && data.result instanceof ArrayBuffer) {
          resolve(data.result);
          return;
        }
        let detail = `HTTP ${data.responseCode}`;
        if (data.result instanceof ArrayBuffer) {
          try {
            const view = new Uint8Array(data.result);
            let text = '';
            for (let i = 0; i < Math.min(view.length, 1024); i++) {
              text += String.fromCharCode(view[i]);
            }
            const parsed = JSON.parse(text) as Record<string, string>;
            const code = parsed['code'] ?? '';
            const message = parsed['error'] ?? text;
            if (code === 'MIXIN_REQUIRES_HAP_REBUILD') {
              detail = '该模组含 [[native.mixin]] 源码注入，需 PC 重编 HAP（桌面端同样需重编）';
            } else if (code === 'NATIVE_CAP_ONLY') {
              detail = '该模组请求 http/websocket 原生能力，无法运行于 Wasm 沙箱';
            } else {
              detail = message;
            }
          } catch (_ignore) {
            // Keep HTTP code.
          }
        }
        reject(new Error(detail));
      }
    );
  });
}

export class HorizonRegistryService {
  static readVerifiedMeta(filesDir: string): RegistryVerifiedMeta {
    const path = `${filesDir}/horizon/cache/registry_verified.json`;
    try {
      if (!fs.accessSync(path)) {
        return { verified: false, epoch: 0, seq: 0, issuedAt: '' };
      }
      const raw = JSON.parse(fs.readTextSync(path)) as Record<string, Object>;
      return {
        verified: raw['verified'] === true,
        epoch: typeof raw['epoch'] === 'number' ? raw['epoch'] as number : 0,
        seq: typeof raw['seq'] === 'number' ? raw['seq'] as number : 0,
        issuedAt: typeof raw['issued_at'] === 'string' ? raw['issued_at'] as string : ''
      };
    } catch (_err) {
      return { verified: false, epoch: 0, seq: 0, issuedAt: '' };
    }
  }

  static async fetchProjects(filesDir: string, forceRefresh: boolean): Promise<Array<RegistryProject>> {
    if (!forceRefresh && memoryCache.length > 0) {
      return memoryCache;
    }
    const hostedUrl = GameDataStore.readHostedWasmIndexUrl(filesDir);
    const cacheDir = `${filesDir}/horizon/cache`;
    const cachePath = `${cacheDir}/registry_index.json`;
    if (!forceRefresh) {
      try {
        if (fs.accessSync(cachePath) && HorizonRegistryService.readVerifiedMeta(filesDir).verified) {
          const cached = fs.readTextSync(cachePath);
          const hosted = await fetchHostedWasmMap(filesDir, hostedUrl);
          const projects = parseProjects(cached, hosted);
          if (projects.length > 0) {
            memoryCache = projects;
            return projects;
          }
        }
      } catch (_err) {
        // Ignore stale cache and verify live.
      }
    }

    // Use upstream Rust `horizon-release-sign` (`Anchor::built_in()`) for full
    // Ed25519 root-chain + roles-*.json + anti-rollback checkpoint verification.
    const rc = horizonBridge.registrySync();
    if (rc !== 0) {
      throw new Error(`REGISTRY_START_${rc}`);
    }
    for (let attempt = 0; attempt < 90; attempt++) {
      await waitMs(400);
      const rawState = horizonBridge.registryGetState();
      if (rawState.length === 0) {
        continue;
      }
      const st = JSON.parse(rawState) as NativeRegistryState;
      if (st.phase === 'done' && st.verified === true) {
        let indexText = '';
        try {
          indexText = fs.readTextSync(cachePath);
        } catch (err) {
          throw new Error(`READ_CACHE_FAILED: ${err instanceof Error ? err.message : String(err)}`);
        }
        const hosted = await fetchHostedWasmMap(filesDir, hostedUrl);
        const projects = parseProjects(indexText, hosted);
        memoryCache = projects;
        return projects;
      }
      if (st.phase === 'error') {
        throw new Error(st.error ?? 'ED25519_VERIFY_FAILED');
      }
    }
    throw new Error('REGISTRY_TIMEOUT');
  }

  static async installProject(
    filesDir: string,
    project: RegistryProject,
    worldFolder: string,
    wasmBuilderUrl: string = ''
  ): Promise<string> {
    const hasHosted = project.hostedUrl.length > 0 && project.hostedSha256.length === 64;
    const useBuilder = !hasHosted && wasmBuilderUrl.trim().length > 0 &&
      (project.kind === 'native-mod' || project.kind === 'mod');
    if (project.compatStatus === 'unsupported') {
      throw new Error(project.compatReason.length > 0 ? project.compatReason : 'UNSUPPORTED_NATIVE_MOD');
    }
    if (!hasHosted && !project.supportedOnOhos && !useBuilder) {
      throw new Error('UNSUPPORTED_NATIVE_MOD');
    }
    if (project.kind === 'datapack' && worldFolder.length === 0) {
      throw new Error('NO_WORLD');
    }
    const downloadUrl = hasHosted ? project.hostedUrl : project.fileUrl;
    const targetFileName = hasHosted && project.hostedFile.length > 0 ? project.hostedFile : project.fileName;
    const expectedSha = hasHosted ? project.hostedSha256 : project.fileSha256;
    const expectedSize = hasHosted ? project.hostedSize : project.fileSize;
    if (!isAllowedHost(downloadUrl)) {
      throw new Error('UNTRUSTED_HOST');
    }
    if (!isSafeFilename(targetFileName)) {
      throw new Error('UNSAFE_FILENAME');
    }
    if (!useBuilder && expectedSha.length !== 64) {
      throw new Error('MISSING_SHA256');
    }

    let bytes: ArrayBuffer;
    let actualSha = '';
    if (useBuilder) {
      bytes = await requestWasmBuild(wasmBuilderUrl.trim(), project);
      actualSha = computeSha256Hex(bytes);
    } else {
      bytes = await httpGetBytes(downloadUrl, MAX_PACKAGE_BYTES);
      if (expectedSize > 0 && bytes.byteLength !== expectedSize) {
        throw new Error('SIZE_MISMATCH');
      }
      actualSha = computeSha256Hex(bytes);
      if (actualSha !== expectedSha) {
        throw new Error('SHA256_MISMATCH');
      }
    }

    const game = GameDataStore.gameDir(filesDir);
    let targetDir = `${game}/horizon-mods`;
    if (project.kind === 'resourcepack') {
      targetDir = `${game}/resourcepacks`;
    } else if (project.kind === 'shader' || project.kind === 'shaderpack') {
      targetDir = `${game}/shaderpacks`;
    } else if (project.kind === 'datapack') {
      targetDir = `${game}/saves/${worldFolder}/datapacks`;
    }
    ensureDir(targetDir);
    const outFileName = (useBuilder || hasHosted) && !targetFileName.toLowerCase().endsWith('.hmod')
      ? `${project.id}.hmod`
      : targetFileName;
    const partPath = `${targetDir}/.${outFileName}.part`;
    const finalPath = `${targetDir}/${outFileName}`;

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

    if (project.kind === 'mod' || project.kind === 'native-mod') {
      await GameDataStore.resolveHmodIdAndEnable(filesDir, outFileName, project.id);
    } else if (project.kind === 'resourcepack') {
      GameDataStore.toggleResourcePack(filesDir, outFileName, true);
    } else if (project.kind === 'shader' || project.kind === 'shaderpack') {
      GameDataStore.selectShaderPack(filesDir, outFileName);
    }

    recordEntry(filesDir, {
      source: useBuilder ? 'horizon-wasm-builder' : 'horizon-registry',
      project_id: project.id,
      version: project.version,
      kind: project.kind,
      file: outFileName,
      sha256: actualSha,
      world: project.kind === 'datapack' ? worldFolder : ''
    });
    return outFileName;
  }
}
