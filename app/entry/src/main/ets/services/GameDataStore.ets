import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { zlib } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x1234;
const TAG = 'HorizonDataStore';

export interface TouchConfig {
  scheme: string;
  leftHanded: boolean;
  dynamicJoystick: boolean;
  sprintWithJoystick: boolean;
  buttonScale: number;
  sensitivity: number;
}

export interface PackEntry {
  name: string;
  enabled: boolean;
  isDir: boolean;
  sizeBytes: number;
}

export interface ModEntry {
  fileName: string;
  modId: string;
  enabled: boolean;
  isDir: boolean;
  sizeBytes: number;
}

export interface WorldEntry {
  folder: string;
  mtimeMs: number;
  sizeBytes: number;
  hasIcon: boolean;
  iconUri: string;
  dataPacks: Array<string>;
}

export interface ScreenshotEntry {
  name: string;
  uri: string;
  mtimeMs: number;
  sizeBytes: number;
}

export interface LogSummary {
  text: string;
  lineCount: number;
  crashCount: number;
  archiveCount: number;
}

export interface InstanceEntry {
  id: string;
  name: string;
  createdMs: number;
}

export interface BrowserManifestRecord {
  source: string;
  project_id: string;
  version: string;
  kind: string;
  file: string;
  world: string;
}

export interface GraphicsSummary {
  api: string;
  preset: string;
  lodDistance: string;
  hdr: boolean;
  resolutionScale: string;
  workers: string;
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

function readTextSafe(path: string): string {
  try {
    if (!fs.accessSync(path)) {
      return '';
    }
    return fs.readTextSync(path);
  } catch (_err) {
    return '';
  }
}

function writeTextSafe(path: string, content: string): boolean {
  try {
    const slash = path.lastIndexOf('/');
    if (slash > 0) {
      ensureDir(path.substring(0, slash));
    }
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
    fs.writeSync(file.fd, content);
    fs.closeSync(file);
    return true;
  } catch (err) {
    hilog.error(DOMAIN, TAG, 'writeTextSafe failed (%{public}s): %{public}s', path, JSON.stringify(err));
    return false;
  }
}

function readKvFile(path: string): Map<string, string> {
  const map = new Map<string, string>();
  const raw = readTextSafe(path);
  if (raw.length === 0) {
    return map;
  }
  const lines = raw.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i].replace(/\r/g, '');
    const colon = line.indexOf(':');
    if (colon > 0) {
      map.set(line.substring(0, colon), line.substring(colon + 1));
    }
  }
  return map;
}

function writeKvUpdates(path: string, updates: Map<string, string>): boolean {
  const raw = readTextSafe(path);
  const lines = raw.length > 0 ? raw.replace(/\r/g, '').split('\n') : [];
  const seen = new Set<string>();
  const out: Array<string> = [];
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (line.length === 0 && i === lines.length - 1) {
      continue;
    }
    const colon = line.indexOf(':');
    if (colon > 0) {
      const k = line.substring(0, colon);
      if (updates.has(k)) {
        out.push(`${k}:${updates.get(k) as string}`);
        seen.add(k);
        continue;
      }
    }
    out.push(line);
  }
  updates.forEach((v: string, k: string): void => {
    if (!seen.has(k)) {
      out.push(`${k}:${v}`);
    }
  });
  return writeTextSafe(path, out.join('\n') + '\n');
}

function dirSize(path: string): number {
  let total = 0;
  try {
    const stat = fs.statSync(path);
    if (!stat.isDirectory()) {
      return stat.size;
    }
    const entries = fs.listFileSync(path);
    for (let i = 0; i < entries.length; i++) {
      total += dirSize(`${path}/${entries[i]}`);
    }
  } catch (_err) {
    // Ignore transient unreadable entries.
  }
  return total;
}

function removeRecursive(path: string): void {
  try {
    if (!fs.accessSync(path)) {
      return;
    }
    const stat = fs.statSync(path);
    if (!stat.isDirectory()) {
      fs.unlinkSync(path);
      return;
    }
    const entries = fs.listFileSync(path);
    for (let i = 0; i < entries.length; i++) {
      removeRecursive(`${path}/${entries[i]}`);
    }
    fs.rmdirSync(path);
  } catch (err) {
    hilog.error(DOMAIN, TAG, 'removeRecursive failed (%{public}s): %{public}s', path, JSON.stringify(err));
  }
}

function copyRecursive(src: string, dst: string, skipName: string): void {
  try {
    const stat = fs.statSync(src);
    if (stat.isDirectory()) {
      ensureDir(dst);
      const entries = fs.listFileSync(src);
      for (let i = 0; i < entries.length; i++) {
        const name = entries[i];
        if (skipName.length > 0 && name === skipName) {
          continue;
        }
        copyRecursive(`${src}/${name}`, `${dst}/${name}`, skipName);
      }
      return;
    }
    fs.copyFileSync(src, dst);
  } catch (err) {
    hilog.error(DOMAIN, TAG, 'copyRecursive failed (%{public}s): %{public}s', src, JSON.stringify(err));
  }
}

function shouldSkipForExport(name: string): boolean {
  const low = name.toLowerCase();
  return name === '.horizon-cache' ||
    name === 'backups' ||
    name === 'logs' ||
    name === 'crash-reports' ||
    name === 'session.lock' ||
    low.endsWith('.part') ||
    low.startsWith('msa_') ||
    low.startsWith('curseforge_api_key');
}

function copyRecursiveForExport(src: string, dst: string): void {
  try {
    if (!fs.accessSync(src)) {
      return;
    }
    const stat = fs.statSync(src);
    if (stat.isDirectory()) {
      ensureDir(dst);
      const entries = fs.listFileSync(src);
      for (let i = 0; i < entries.length; i++) {
        const name = entries[i];
        if (shouldSkipForExport(name)) {
          continue;
        }
        copyRecursiveForExport(`${src}/${name}`, `${dst}/${name}`);
      }
      return;
    }
    fs.copyFileSync(src, dst);
  } catch (err) {
    hilog.error(DOMAIN, TAG, 'copyRecursiveForExport failed (%{public}s): %{public}s', src, JSON.stringify(err));
  }
}

export function formatBytes(bytes: number): string {
  if (bytes < 1024) {
    return `${bytes} B`;
  }
  if (bytes < 1024 * 1024) {
    return `${(bytes / 1024).toFixed(1)} KB`;
  }
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

export function formatTime(ms: number): string {
  if (ms <= 0) {
    return '-';
  }
  const d = new Date(ms);
  const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

export class GameDataStore {
  static getActiveInstanceId(filesDir: string): string {
    const raw = readTextSafe(`${filesDir}/horizon/selected_instance.txt`).trim();
    if (raw.length === 0 || raw === 'default' || raw.length > 48) {
      return 'default';
    }
    if (!/^[a-zA-Z0-9_-]+$/.test(raw)) {
      return 'default';
    }
    return raw;
  }

  static setActiveInstanceId(filesDir: string, id: string): boolean {
    const clean = id.trim();
    if (clean === 'default') {
      return writeTextSafe(`${filesDir}/horizon/selected_instance.txt`, 'default');
    }
    if (clean.length === 0 || clean.length > 48 || !/^[a-zA-Z0-9_-]+$/.test(clean)) {
      return false;
    }
    ensureDir(`${filesDir}/horizon/instances/${clean}`);
    return writeTextSafe(`${filesDir}/horizon/selected_instance.txt`, clean);
  }

  static listInstances(filesDir: string): Array<InstanceEntry> {
    const list: Array<InstanceEntry> = [{
      id: 'default',
      name: '默认实例 (26.3)',
      createdMs: 0
    }];
    const raw = readTextSafe(`${filesDir}/horizon/instances.json`);
    if (raw.length === 0) {
      return list;
    }
    try {
      const parsed = JSON.parse(raw) as Array<InstanceEntry>;
      if (Array.isArray(parsed)) {
        for (let i = 0; i < parsed.length; i++) {
          const item = parsed[i];
          if (item && typeof item.id === 'string' && item.id.length > 0 && item.id !== 'default' && /^[a-zA-Z0-9_-]+$/.test(item.id)) {
            list.push({
              id: item.id,
              name: typeof item.name === 'string' && item.name.length > 0 ? item.name : item.id,
              createdMs: typeof item.createdMs === 'number' ? item.createdMs : 0
            });
          }
        }
      }
    } catch (_err) {
      // Keep default entry when instances.json is unreadable.
    }
    return list;
  }

  static createInstance(filesDir: string, displayName: string): InstanceEntry | null {
    const trimmed = displayName.trim();
    if (trimmed.length === 0) {
      return null;
    }
    let slug = trimmed.toLowerCase().replace(/[^a-z0-9_-]+/g, '-').replace(/^-+|-+$/g, '');
    if (slug.length === 0 || slug === 'default') {
      slug = `inst-${Date.now() % 1000000}`;
    }
    if (slug.length > 36) {
      slug = slug.substring(0, 36);
    }
    const existing = GameDataStore.listInstances(filesDir);
    let candidate = slug;
    let suffix = 2;
    while (existing.some((e: InstanceEntry): boolean => e.id === candidate)) {
      candidate = `${slug}-${suffix}`;
      suffix += 1;
    }
    const dir = `${filesDir}/horizon/instances/${candidate}`;
    ensureDir(dir);
    // Write starter mobile balanced configs matching Rust OHOS first-run defaults.
    writeTextSafe(
      `${dir}/horizon-graphics.txt`,
      'preset:custom\nlodDistance:48\nfarDetail:reduced\ncaveCulling:true\nentityCulling:async\nparticleCulling:async\nleafCulling:hidden\nblockEntityCache:true\nbatchTranslucent:true\nresolutionScale:75\ndynamicResolution:true\nworkers:4\npresentMode:mailbox\ntargetFps:90\nfxaa:false\ntaa:false\nhdr:false\nbatteryMode:false\nmsaa4x:false\ngpuCulling:off\ngraphicsApi:vulkan\n'
    );
    writeTextSafe(
      `${dir}/options.txt`,
      'lang:zh_cn\nrenderDistance:12\nsimulationDistance:8\nbiomeBlendRadius:1\nentityDistanceScaling:1.0\nmaxFps:90\nresourcePacks:["vanilla"]\n'
    );
    writeTextSafe(`${dir}/mobile_preset.txt`, 'balanced');
    writeTextSafe(`${dir}/mobile_preset_rev.txt`, '2');

    const created: InstanceEntry = {
      id: candidate,
      name: trimmed,
      createdMs: Date.now()
    };
    const customOnly: Array<InstanceEntry> = existing.filter((e: InstanceEntry): boolean => e.id !== 'default');
    customOnly.push(created);
    writeTextSafe(`${filesDir}/horizon/instances.json`, JSON.stringify(customOnly, null, 2));
    return created;
  }

  static deleteInstance(filesDir: string, id: string): boolean {
    if (id === 'default' || id.length === 0 || !/^[a-zA-Z0-9_-]+$/.test(id)) {
      return false;
    }
    removeRecursive(`${filesDir}/horizon/instances/${id}`);
    const existing = GameDataStore.listInstances(filesDir);
    const remaining = existing.filter((e: InstanceEntry): boolean => e.id !== 'default' && e.id !== id);
    writeTextSafe(`${filesDir}/horizon/instances.json`, JSON.stringify(remaining, null, 2));
    if (GameDataStore.getActiveInstanceId(filesDir) === id) {
      GameDataStore.setActiveInstanceId(filesDir, 'default');
    }
    return true;
  }

  static gameDir(filesDir: string): string {
    const id = GameDataStore.getActiveInstanceId(filesDir);
    if (id !== 'default') {
      return `${filesDir}/horizon/instances/${id}`;
    }
    return `${filesDir}/horizon/game`;
  }

  static readLauncherLang(filesDir: string): string {
    const val = readTextSafe(`${filesDir}/horizon/launcher_lang.txt`).trim().toLowerCase();
    return val === 'en' ? 'en' : 'zh';
  }

  static writeLauncherLang(filesDir: string, lang: string): void {
    writeTextSafe(`${filesDir}/horizon/launcher_lang.txt`, lang === 'en' ? 'en' : 'zh');
  }

  static readTheme(filesDir: string): string {
    const val = readTextSafe(`${filesDir}/horizon/theme.txt`).trim().toLowerCase();
    if (val === 'oled' || val === 'nord' || val === 'forest') {
      return val;
    }
    return 'horizon';
  }

  static writeTheme(filesDir: string, themeId: string): boolean {
    const clean = (themeId === 'oled' || themeId === 'nord' || themeId === 'forest') ? themeId : 'horizon';
    return writeTextSafe(`${filesDir}/horizon/theme.txt`, clean);
  }

  static readCurseForgeKey(filesDir: string): string {
    return readTextSafe(`${filesDir}/horizon/curseforge_api_key.txt`).trim();
  }

  static writeCurseForgeKey(filesDir: string, key: string): boolean {
    return writeTextSafe(`${filesDir}/horizon/curseforge_api_key.txt`, key.trim());
  }

  static copyFilePathToUri(srcPath: string, dstUri: string): boolean {
    try {
      const srcFile = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
      const dstFile = fs.openSync(dstUri, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      const buf = new ArrayBuffer(65536);
      while (true) {
        const read = fs.readSync(srcFile.fd, buf);
        if (read <= 0) {
          break;
        }
        fs.writeSync(dstFile.fd, buf, { length: read });
      }
      fs.closeSync(srcFile);
      fs.closeSync(dstFile);
      return true;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'copyFilePathToUri failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  static async exportActiveInstanceZip(filesDir: string): Promise<string> {
    const id = GameDataStore.getActiveInstanceId(filesDir);
    const list = GameDataStore.listInstances(filesDir);
    let displayName = id;
    for (let i = 0; i < list.length; i++) {
      if (list[i].id === id) {
        displayName = list[i].name;
        break;
      }
    }
    const game = GameDataStore.gameDir(filesDir);
    const d = new Date();
    const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
    const stamp = `${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}_${pad(d.getHours())}${pad(d.getMinutes())}${pad(d.getSeconds())}`;
    const stageDir = `${filesDir}/cache/inst_export_${Date.now()}`;
    const exportDir = `${filesDir}/horizon/exports`;
    ensureDir(stageDir);
    ensureDir(exportDir);
    const outZip = `${exportDir}/${id}_${stamp}.zip`;
    try {
      const filesToCopy: Array<string> = [
        'options.txt',
        'horizon-graphics.txt',
        'horizon-mods.txt',
        'horizon.txt',
        'horizon-touch.json',
        'servers.dat',
        'mobile_preset.txt'
      ];
      for (let i = 0; i < filesToCopy.length; i++) {
        const name = filesToCopy[i];
        const src = `${game}/${name}`;
        if (fs.accessSync(src)) {
          fs.copyFileSync(src, `${stageDir}/${name}`);
        }
      }
      const dirsToCopy: Array<string> = [
        'horizon-mods',
        'resourcepacks',
        'shaderpacks',
        'saves'
      ];
      for (let i = 0; i < dirsToCopy.length; i++) {
        const name = dirsToCopy[i];
        copyRecursiveForExport(`${game}/${name}`, `${stageDir}/${name}`);
      }
      writeTextSafe(
        `${stageDir}/instance.json`,
        JSON.stringify({
          format: 'horizon-ohos-instance-v1',
          id,
          name: displayName,
          gameVersion: '26.3',
          exportedAt: stamp
        }, null, 2)
      );
      await zlib.compressFile(stageDir, outZip, {
        level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION
      });
      return outZip;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'exportActiveInstanceZip failed: %{public}s', JSON.stringify(err));
      throw new Error(`导出失败: ${JSON.stringify(err)}`);
    } finally {
      removeRecursive(stageDir);
    }
  }

  static ensureDefaultGameLang(filesDir: string): void {
    const optPath = `${GameDataStore.gameDir(filesDir)}/options.txt`;
    const kv = readKvFile(optPath);
    if (!kv.has('lang')) {
      const updates = new Map<string, string>();
      updates.set('lang', 'zh_cn');
      writeKvUpdates(optPath, updates);
    }
  }

  static readTouchConfig(filesDir: string): TouchConfig {
    const path = `${GameDataStore.gameDir(filesDir)}/horizon-touch.json`;
    const cfg: TouchConfig = {
      scheme: 'crosshair',
      leftHanded: false,
      dynamicJoystick: false,
      sprintWithJoystick: false,
      buttonScale: 1.0,
      sensitivity: 1.0
    };
    const raw = readTextSafe(path);
    if (raw.length === 0) {
      return cfg;
    }
    try {
      const obj = JSON.parse(raw) as Record<string, Object>;
      const mode = typeof obj['mode'] === 'string' ? obj['mode'] as string : 'crosshair';
      const split = obj['split_controls'] === true;
      if (mode === 'tap') {
        cfg.scheme = 'tap';
      } else if (mode === 'dpad') {
        cfg.scheme = split ? 'dpad_split' : 'dpad_tap';
      } else {
        cfg.scheme = 'crosshair';
      }
      cfg.leftHanded = obj['left_handed'] === true;
      cfg.dynamicJoystick = obj['dynamic_joystick'] === true;
      cfg.sprintWithJoystick = obj['sprint_with_joystick'] === true;
      if (typeof obj['button_scale'] === 'number') {
        cfg.buttonScale = Math.max(0.6, Math.min(1.6, obj['button_scale'] as number));
      }
      if (typeof obj['sensitivity'] === 'number') {
        cfg.sensitivity = Math.max(0.5, Math.min(2.0, obj['sensitivity'] as number));
      }
    } catch (_err) {
      // Keep defaults when JSON is unreadable.
    }
    return cfg;
  }

  static writeTouchConfig(filesDir: string, cfg: TouchConfig): void {
    const path = `${GameDataStore.gameDir(filesDir)}/horizon-touch.json`;
    let obj: Record<string, Object> = {};
    const existing = readTextSafe(path);
    if (existing.length > 0) {
      try {
        obj = JSON.parse(existing) as Record<string, Object>;
      } catch (_err) {
        obj = {};
      }
    }
    if (cfg.scheme === 'tap') {
      obj['mode'] = 'tap';
      obj['split_controls'] = false;
      obj['contextual_interact'] = false;
    } else if (cfg.scheme === 'dpad_tap') {
      obj['mode'] = 'dpad';
      obj['split_controls'] = false;
      obj['contextual_interact'] = false;
    } else if (cfg.scheme === 'dpad_split') {
      obj['mode'] = 'dpad';
      obj['split_controls'] = true;
      obj['contextual_interact'] = false;
    } else {
      obj['mode'] = 'crosshair';
      obj['split_controls'] = false;
      obj['contextual_interact'] = false;
    }
    obj['left_handed'] = cfg.leftHanded;
    obj['dynamic_joystick'] = cfg.dynamicJoystick;
    obj['sprint_with_joystick'] = cfg.sprintWithJoystick;
    obj['button_scale'] = Number(cfg.buttonScale.toFixed(2));
    obj['sensitivity'] = Number(cfg.sensitivity.toFixed(2));
    writeTextSafe(path, JSON.stringify(obj, null, 2));
  }

  static readPerfPreset(filesDir: string): string {
    const game = GameDataStore.gameDir(filesDir);
    let val = readTextSafe(`${game}/mobile_preset.txt`).trim();
    if (val.length === 0 && GameDataStore.getActiveInstanceId(filesDir) === 'default') {
      val = readTextSafe(`${filesDir}/horizon/mobile_preset.txt`).trim();
    }
    if (val === 'battery' || val === 'balanced' || val === 'quality') {
      return val;
    }
    return 'custom';
  }

  // Never modifies graphicsApi / preferredGraphicsBackend: those stay controlled inside the game.
  static applyPerfPreset(filesDir: string, preset: string): boolean {
    const game = GameDataStore.gameDir(filesDir);
    const gfx = new Map<string, string>();
    const opt = new Map<string, string>();
    if (preset === 'battery') {
      gfx.set('hdr', 'false');
      gfx.set('lodDistance', '24');
      gfx.set('farDetail', 'reduced');
      gfx.set('caveCulling', 'true');
      gfx.set('entityCulling', 'async');
      gfx.set('particleCulling', 'async');
      gfx.set('leafCulling', 'solid_aggressive');
      gfx.set('opaqueIce', 'true');
      gfx.set('blockEntityCache', 'true');
      gfx.set('batchTranslucent', 'true');
      gfx.set('gpuCulling', 'off');
      gfx.set('fxaa', 'false');
      gfx.set('taa', 'false');
      gfx.set('resolutionScale', '65');
      gfx.set('dynamicResolution', 'true');
      gfx.set('workers', '3');
      gfx.set('presentMode', 'mailbox');
      gfx.set('targetFps', '60');
      gfx.set('batteryMode', 'true');
      gfx.set('msaa4x', 'false');
      opt.set('enableVsync', 'false');
      opt.set('maxFps', '60');
      opt.set('entityDistanceScaling', '0.75');
      opt.set('biomeBlendRadius', '0');
    } else if (preset === 'quality') {
      gfx.set('hdr', 'true');
      gfx.set('lodDistance', '128');
      gfx.set('caveCulling', 'true');
      gfx.set('entityCulling', 'async');
      gfx.set('particleCulling', 'async');
      gfx.set('leafCulling', 'hidden');
      gfx.set('blockEntityCache', 'true');
      gfx.set('batchTranslucent', 'true');
      gfx.set('fxaa', 'true');
      gfx.set('resolutionScale', '100');
      gfx.set('dynamicResolution', 'false');
      gfx.set('workers', '6');
      gfx.set('presentMode', 'mailbox');
      gfx.set('targetFps', '120');
      gfx.set('batteryMode', 'false');
      opt.set('enableVsync', 'false');
      opt.set('maxFps', '120');
      opt.set('entityDistanceScaling', '1.25');
      opt.set('biomeBlendRadius', '2');
    } else {
      // balanced: avoid FIFO 60->30 lock cliff, Maleoon GPU culling trial hitch,
      // and heavy cutout leaf overdraw while keeping dynamic resolution ready for 90 fps.
      gfx.set('hdr', 'false');
      gfx.set('lodDistance', '48');
      gfx.set('farDetail', 'reduced');
      gfx.set('caveCulling', 'true');
      gfx.set('entityCulling', 'async');
      gfx.set('particleCulling', 'async');
      gfx.set('leafCulling', 'hidden');
      gfx.set('opaqueIce', 'false');
      gfx.set('blockEntityCache', 'true');
      gfx.set('batchTranslucent', 'true');
      gfx.set('gpuCulling', 'off');
      gfx.set('fxaa', 'false');
      gfx.set('taa', 'false');
      gfx.set('resolutionScale', '75');
      gfx.set('dynamicResolution', 'true');
      gfx.set('workers', '4');
      gfx.set('presentMode', 'mailbox');
      gfx.set('targetFps', '90');
      gfx.set('batteryMode', 'false');
      gfx.set('msaa4x', 'false');
      opt.set('enableVsync', 'false');
      opt.set('maxFps', '90');
      opt.set('entityDistanceScaling', '1.0');
      opt.set('biomeBlendRadius', '1');
    }
    const ok1 = writeKvUpdates(`${game}/horizon-graphics.txt`, gfx);
    const ok2 = writeKvUpdates(`${game}/options.txt`, opt);
    writeTextSafe(`${game}/mobile_preset.txt`, preset);
    writeTextSafe(`${game}/mobile_preset_rev.txt`, '2');
    if (GameDataStore.getActiveInstanceId(filesDir) === 'default') {
      writeTextSafe(`${filesDir}/horizon/mobile_preset.txt`, preset);
    }
    return ok1 && ok2;
  }

  static migratePerfPresetIfNeeded(filesDir: string): void {
    const game = GameDataStore.gameDir(filesDir);
    const revPath = `${game}/mobile_preset_rev.txt`;
    if (readTextSafe(revPath).trim() === '2') {
      return;
    }
    const preset = GameDataStore.readPerfPreset(filesDir);
    if (preset === 'battery' || preset === 'balanced' || preset === 'quality') {
      GameDataStore.applyPerfPreset(filesDir, preset);
    } else {
      writeTextSafe(revPath, '2');
    }
  }

  static readGraphicsSummary(filesDir: string): GraphicsSummary {
    const kv = readKvFile(`${GameDataStore.gameDir(filesDir)}/horizon-graphics.txt`);
    return {
      api: kv.get('graphicsApi') ?? 'vulkan',
      preset: GameDataStore.readPerfPreset(filesDir),
      lodDistance: kv.get('lodDistance') ?? '128',
      hdr: (kv.get('hdr') ?? 'false') === 'true',
      resolutionScale: kv.get('resolutionScale') ?? '100',
      workers: kv.get('workers') ?? 'auto'
    };
  }

  static listWorlds(filesDir: string, includeSizes: boolean = true): Array<WorldEntry> {
    const saves = `${GameDataStore.gameDir(filesDir)}/saves`;
    const result: Array<WorldEntry> = [];
    try {
      if (!fs.accessSync(saves)) {
        return result;
      }
      const names = fs.listFileSync(saves);
      for (let i = 0; i < names.length; i++) {
        const folder = names[i];
        const full = `${saves}/${folder}`;
        try {
          const st = fs.statSync(full);
          if (!st.isDirectory()) {
            continue;
          }
          const iconPath = `${full}/icon.png`;
          const hasIcon = fs.accessSync(iconPath);
          const dataPacks = GameDataStore.listDataPacks(filesDir, folder);
          result.push({
            folder,
            mtimeMs: st.mtime * 1000,
            sizeBytes: includeSizes ? dirSize(full) : 0,
            hasIcon,
            iconUri: hasIcon ? `file://${iconPath}` : '',
            dataPacks
          });
        } catch (_err) {
          // Skip unreadable world entry.
        }
      }
    } catch (_err) {
      // Ignore missing saves folder.
    }
    result.sort((a: WorldEntry, b: WorldEntry): number => b.mtimeMs - a.mtimeMs);
    return result;
  }

  static listDataPacks(filesDir: string, folder: string): Array<string> {
    const dpDir = `${GameDataStore.gameDir(filesDir)}/saves/${folder}/datapacks`;
    try {
      if (!fs.accessSync(dpDir)) {
        return [];
      }
      return fs.listFileSync(dpDir)
        .filter((n: string): boolean => !n.startsWith('.'))
        .sort((a: string, b: string): number => a.localeCompare(b));
    } catch (_err) {
      return [];
    }
  }

  static addDataPackFromUri(filesDir: string, folder: string, uri: string): string {
    const targetDir = `${GameDataStore.gameDir(filesDir)}/saves/${folder}/datapacks`;
    ensureDir(targetDir);
    const rawName = uri.substring(uri.lastIndexOf('/') + 1);
    const decoded = decodeURIComponent(rawName).replace(/[\\/:*?"<>|]/g, '_');
    const safeName = decoded.length > 0 ? decoded : `datapack_${Date.now()}.zip`;
    const dst = `${targetDir}/${safeName}`;
    try {
      const srcFile = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      const dstFile = fs.openSync(dst, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      const buf = new ArrayBuffer(65536);
      while (true) {
        const read = fs.readSync(srcFile.fd, buf);
        if (read <= 0) {
          break;
        }
        fs.writeSync(dstFile.fd, buf, { length: read });
      }
      fs.closeSync(srcFile);
      fs.closeSync(dstFile);
      return safeName;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'addDataPackFromUri failed: %{public}s', JSON.stringify(err));
      return '';
    }
  }

  static deleteDataPack(filesDir: string, folder: string, name: string): void {
    removeRecursive(`${GameDataStore.gameDir(filesDir)}/saves/${folder}/datapacks/${name}`);
  }

  private static readModsEnabledMap(filesDir: string): Map<string, boolean> {
    const map = new Map<string, boolean>();
    const raw = readTextSafe(`${GameDataStore.gameDir(filesDir)}/horizon-mods.txt`);
    if (raw.length === 0) {
      return map;
    }
    const lines = raw.replace(/\r/g, '').split('\n');
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      if (line.length === 0) {
        continue;
      }
      const colon = line.lastIndexOf(':');
      if (colon > 0) {
        const key = line.substring(0, colon);
        const val = line.substring(colon + 1) === 'true';
        const modId = key.startsWith('mod.') ? key.substring(4) : key;
        map.set(modId, val);
      }
    }
    return map;
  }

  private static readFolderModId(folderPath: string, fallback: string): string {
    const candidates = ['horizon-mod.toml', 'mod.toml'];
    for (let i = 0; i < candidates.length; i++) {
      const txt = readTextSafe(`${folderPath}/${candidates[i]}`);
      if (txt.length > 0) {
        const m = /^\s*id\s*=\s*"([^"]+)"/m.exec(txt);
        if (m && m[1].length > 0) {
          return m[1];
        }
      }
    }
    return fallback;
  }

  private static readModIdCache(dir: string): Map<string, string> {
    const map = new Map<string, string>();
    const raw = readTextSafe(`${dir}/.mod-ids.json`);
    if (raw.length === 0) {
      return map;
    }
    try {
      const obj = JSON.parse(raw) as Record<string, string>;
      const keys = Object.keys(obj);
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i];
        const v = obj[k];
        if (typeof v === 'string' && v.length > 0) {
          map.set(k, v);
        }
      }
    } catch (_err) {
      // Ignore corrupt cache.
    }
    return map;
  }

  private static writeModIdCacheEntry(dir: string, fileName: string, modId: string): void {
    const map = GameDataStore.readModIdCache(dir);
    map.set(fileName, modId);
    const obj: Record<string, string> = {};
    map.forEach((v: string, k: string): void => {
      obj[k] = v;
    });
    writeTextSafe(`${dir}/.mod-ids.json`, JSON.stringify(obj));
  }

  static listMods(filesDir: string): Array<ModEntry> {
    const dir = `${GameDataStore.gameDir(filesDir)}/horizon-mods`;
    const enabledMap = GameDataStore.readModsEnabledMap(filesDir);
    const cachedIds = GameDataStore.readModIdCache(dir);
    const out: Array<ModEntry> = [];
    try {
      if (!fs.accessSync(dir)) {
        return out;
      }
      const entries = fs.listFileSync(dir);
      for (let i = 0; i < entries.length; i++) {
        const fileName = entries[i];
        if (fileName.startsWith('.')) {
          continue;
        }
        const full = `${dir}/${fileName}`;
        try {
          const st = fs.statSync(full);
          const isDir = st.isDirectory();
          if (!isDir && !fileName.toLowerCase().endsWith('.hmod')) {
            continue;
          }
          const stem = isDir ? fileName : fileName.substring(0, fileName.length - 5);
          const modId = isDir ? GameDataStore.readFolderModId(full, stem) : (cachedIds.get(fileName) ?? stem);
          out.push({
            fileName,
            modId,
            enabled: enabledMap.get(modId) === true,
            isDir,
            sizeBytes: isDir ? dirSize(full) : st.size
          });
        } catch (_err) {
          // Skip unreadable mod entry.
        }
      }
    } catch (_err) {
      // Ignore missing horizon-mods directory.
    }
    out.sort((a: ModEntry, b: ModEntry): number => a.modId.localeCompare(b.modId));
    return out;
  }

  static toggleMod(filesDir: string, modId: string, enable: boolean): void {
    const path = `${GameDataStore.gameDir(filesDir)}/horizon-mods.txt`;
    const targetKey = `mod.${modId}`;
    const raw = readTextSafe(path);
    const lines = raw.length > 0 ? raw.replace(/\r/g, '').split('\n') : [];
    const out: Array<string> = [];
    let found = false;
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      if (line.length === 0) {
        continue;
      }
      if (line.startsWith(`${targetKey}:`) || line.startsWith(`${modId}:`)) {
        if (!found) {
          out.push(`${targetKey}:${enable ? 'true' : 'false'}`);
          found = true;
        }
        continue;
      }
      out.push(line);
    }
    if (!found) {
      out.push(`${targetKey}:${enable ? 'true' : 'false'}`);
    }
    writeTextSafe(path, out.join('\n') + '\n');
  }

  static importModFromUri(filesDir: string, uri: string): ModEntry | null {
    const targetDir = `${GameDataStore.gameDir(filesDir)}/horizon-mods`;
    ensureDir(targetDir);
    const rawName = uri.substring(uri.lastIndexOf('/') + 1);
    const decoded = decodeURIComponent(rawName).replace(/[\\/:*?"<>|]/g, '_');
    const safeName = decoded.toLowerCase().endsWith('.hmod') ? decoded : `${decoded}.hmod`;
    const dst = `${targetDir}/${safeName}`;
    try {
      const srcFile = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      const dstFile = fs.openSync(dst, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      const buf = new ArrayBuffer(65536);
      let total = 0;
      while (true) {
        const read = fs.readSync(srcFile.fd, buf);
        if (read <= 0) {
          break;
        }
        fs.writeSync(dstFile.fd, buf, { length: read });
        total += read;
      }
      fs.closeSync(srcFile);
      fs.closeSync(dstFile);
      const modId = safeName.substring(0, safeName.length - 5);
      return {
        fileName: safeName,
        modId,
        enabled: false,
        isDir: false,
        sizeBytes: total
      };
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'importModFromUri failed: %{public}s', JSON.stringify(err));
      return null;
    }
  }

  static async resolveHmodIdAndEnable(filesDir: string, fileName: string, fallbackId: string): Promise<string> {
    const game = GameDataStore.gameDir(filesDir);
    const hmodPath = `${game}/horizon-mods/${fileName}`;
    const probeDir = `${filesDir}/cache/hmod_probe_${Date.now()}`;
    let modId = fallbackId;
    try {
      ensureDir(probeDir);
      await zlib.decompressFile(hmodPath, probeDir);
      const tomlPath = `${probeDir}/horizon-mod.toml`;
      if (fs.accessSync(tomlPath)) {
        const text = fs.readTextSync(tomlPath);
        const match = /^id\s*=\s*["']([a-zA-Z0-9_-]+)["']/m.exec(text);
        if (match && match[1]) {
          modId = match[1];
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'resolveHmodId probe failed for %{public}s: %{public}s', fileName, JSON.stringify(err));
    } finally {
      try {
        if (fs.accessSync(probeDir)) {
          fs.rmdirSync(probeDir);
        }
      } catch (_ignore) {
        // Ignore cleanup failure.
      }
    }
    GameDataStore.writeModIdCacheEntry(`${game}/horizon-mods`, fileName, modId);
    GameDataStore.toggleMod(filesDir, modId, true);
    return modId;
  }

  static deleteMod(filesDir: string, fileName: string, modId: string): void {
    const path = `${GameDataStore.gameDir(filesDir)}/horizon-mods.txt`;
    const raw = readTextSafe(path);
    if (raw.length > 0) {
      const targetKey = `mod.${modId}`;
      const kept = raw.replace(/\r/g, '').split('\n').filter((line: string): boolean => {
        const t = line.trim();
        return t.length > 0 && !t.startsWith(`${targetKey}:`) && !t.startsWith(`${modId}:`);
      });
      writeTextSafe(path, kept.length > 0 ? kept.join('\n') + '\n' : '');
    }
    removeRecursive(`${GameDataStore.gameDir(filesDir)}/horizon-mods/${fileName}`);
  }

  static copyWorld(filesDir: string, folder: string): string {
    const saves = `${GameDataStore.gameDir(filesDir)}/saves`;
    const src = `${saves}/${folder}`;
    try {
      if (!fs.accessSync(src)) {
        return '';
      }
      let idx = 1;
      let dstName = `${folder} (${idx})`;
      while (fs.accessSync(`${saves}/${dstName}`)) {
        idx++;
        dstName = `${folder} (${idx})`;
      }
      copyRecursive(src, `${saves}/${dstName}`, 'session.lock');
      return dstName;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'copyWorld failed: %{public}s', JSON.stringify(err));
      return '';
    }
  }

  static deleteWorld(filesDir: string, folder: string): void {
    const saves = `${GameDataStore.gameDir(filesDir)}/saves`;
    removeRecursive(`${saves}/${folder}`);
  }

  static async backupWorld(filesDir: string, folder: string): Promise<string> {
    const game = GameDataStore.gameDir(filesDir);
    const src = `${game}/saves/${folder}`;
    const backupsDir = `${game}/backups`;
    ensureDir(backupsDir);
    const d = new Date();
    const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
    const stamp = `${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}_${pad(d.getHours())}${pad(d.getMinutes())}${pad(d.getSeconds())}`;
    const safeName = folder.replace(/[\\/:*?"<>|]/g, '_');
    const outZip = `${backupsDir}/${stamp}_${safeName}.zip`;
    try {
      await zlib.compressFile(src, outZip, {
        level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION
      });
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'backupWorld failed: %{public}s', JSON.stringify(err));
      throw new Error(`backupWorld failed: ${JSON.stringify(err)}`);
    }
    return outZip;
  }

  static countBackups(filesDir: string): number {
    const dir = `${GameDataStore.gameDir(filesDir)}/backups`;
    try {
      if (!fs.accessSync(dir)) {
        return 0;
      }
      return fs.listFileSync(dir).filter((n: string): boolean => n.endsWith('.zip')).length;
    } catch (_err) {
      return 0;
    }
  }

  private static readEnabledResourcePacks(filesDir: string): Array<string> {
    const kv = readKvFile(`${GameDataStore.gameDir(filesDir)}/options.txt`);
    const raw = kv.get('resourcePacks') ?? '["vanilla"]';
    try {
      const parsed = JSON.parse(raw) as Array<string>;
      if (Array.isArray(parsed)) {
        return parsed;
      }
    } catch (_err) {
      // Fallback to vanilla only.
    }
    return ['vanilla'];
  }

  static listResourcePacks(filesDir: string): Array<PackEntry> {
    const dir = `${GameDataStore.gameDir(filesDir)}/resourcepacks`;
    const enabledList = GameDataStore.readEnabledResourcePacks(filesDir);
    const out: Array<PackEntry> = [];
    try {
      if (!fs.accessSync(dir)) {
        return out;
      }
      const entries = fs.listFileSync(dir);
      for (let i = 0; i < entries.length; i++) {
        const name = entries[i];
        const full = `${dir}/${name}`;
        try {
          const st = fs.statSync(full);
          const isDir = st.isDirectory();
          if (!isDir && !name.toLowerCase().endsWith('.zip')) {
            continue;
          }
          const key = `file/${name}`;
          out.push({
            name,
            enabled: enabledList.indexOf(key) !== -1,
            isDir,
            sizeBytes: isDir ? dirSize(full) : st.size
          });
        } catch (_err) {
          // Skip unreadable item.
        }
      }
    } catch (_err) {
      // Ignore missing folder.
    }
    out.sort((a: PackEntry, b: PackEntry): number => a.name.localeCompare(b.name));
    return out;
  }

  static toggleResourcePack(filesDir: string, name: string, enable: boolean): void {
    const current = GameDataStore.readEnabledResourcePacks(filesDir);
    const key = `file/${name}`;
    const filtered = current.filter((item: string): boolean => item !== key);
    if (filtered.length === 0 || filtered[0] !== 'vanilla') {
      const withoutVanilla = filtered.filter((item: string): boolean => item !== 'vanilla');
      withoutVanilla.unshift('vanilla');
      filtered.length = 0;
      for (let i = 0; i < withoutVanilla.length; i++) {
        filtered.push(withoutVanilla[i]);
      }
    }
    if (enable) {
      filtered.push(key);
    }
    const updates = new Map<string, string>();
    updates.set('resourcePacks', JSON.stringify(filtered));
    writeKvUpdates(`${GameDataStore.gameDir(filesDir)}/options.txt`, updates);
  }

  static listShaderPacks(filesDir: string): Array<PackEntry> {
    const dir = `${GameDataStore.gameDir(filesDir)}/shaderpacks`;
    const kv = readKvFile(`${GameDataStore.gameDir(filesDir)}/horizon-graphics.txt`);
    const picked = (kv.get('pickedShaderPack') ?? '').trim();
    const out: Array<PackEntry> = [];
    try {
      if (!fs.accessSync(dir)) {
        return out;
      }
      const entries = fs.listFileSync(dir);
      for (let i = 0; i < entries.length; i++) {
        const name = entries[i];
        const full = `${dir}/${name}`;
        try {
          const st = fs.statSync(full);
          const isDir = st.isDirectory();
          const low = name.toLowerCase();
          if (!isDir && !low.endsWith('.zip') && !low.endsWith('.hshader')) {
            continue;
          }
          out.push({
            name,
            enabled: picked.length > 0 && (picked === name || picked.endsWith(`/${name}`)),
            isDir,
            sizeBytes: isDir ? dirSize(full) : st.size
          });
        } catch (_err) {
          // Skip unreadable item.
        }
      }
    } catch (_err) {
      // Ignore missing folder.
    }
    out.sort((a: PackEntry, b: PackEntry): number => a.name.localeCompare(b.name));
    return out;
  }

  static selectShaderPack(filesDir: string, nameOrEmpty: string): void {
    const updates = new Map<string, string>();
    updates.set('pickedShaderPack', nameOrEmpty);
    writeKvUpdates(`${GameDataStore.gameDir(filesDir)}/horizon-graphics.txt`, updates);
  }

  static copyPackFromUri(filesDir: string, kind: string, uri: string): string {
    const sub = kind === 'shader' ? 'shaderpacks' : 'resourcepacks';
    const targetDir = `${GameDataStore.gameDir(filesDir)}/${sub}`;
    ensureDir(targetDir);
    const rawName = uri.substring(uri.lastIndexOf('/') + 1);
    const decoded = decodeURIComponent(rawName).replace(/[\\/:*?"<>|]/g, '_');
    const safeName = decoded.length > 0 ? decoded : `pack_${Date.now()}.zip`;
    const dst = `${targetDir}/${safeName}`;
    try {
      const srcFile = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      const dstFile = fs.openSync(dst, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      const buf = new ArrayBuffer(65536);
      while (true) {
        const read = fs.readSync(srcFile.fd, buf);
        if (read <= 0) {
          break;
        }
        fs.writeSync(dstFile.fd, buf, { length: read });
      }
      fs.closeSync(srcFile);
      fs.closeSync(dstFile);
      return safeName;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'copyPackFromUri failed: %{public}s', JSON.stringify(err));
      return '';
    }
  }

  static deletePack(filesDir: string, kind: string, name: string): void {
    if (kind === 'shader') {
      const kv = readKvFile(`${GameDataStore.gameDir(filesDir)}/horizon-graphics.txt`);
      const picked = (kv.get('pickedShaderPack') ?? '').trim();
      if (picked === name || picked.endsWith(`/${name}`)) {
        GameDataStore.selectShaderPack(filesDir, '');
      }
      removeRecursive(`${GameDataStore.gameDir(filesDir)}/shaderpacks/${name}`);
      return;
    }
    GameDataStore.toggleResourcePack(filesDir, name, false);
    removeRecursive(`${GameDataStore.gameDir(filesDir)}/resourcepacks/${name}`);
  }

  static listScreenshots(filesDir: string): Array<ScreenshotEntry> {
    const dir = `${GameDataStore.gameDir(filesDir)}/screenshots`;
    const out: Array<ScreenshotEntry> = [];
    try {
      if (!fs.accessSync(dir)) {
        return out;
      }
      const entries = fs.listFileSync(dir);
      for (let i = 0; i < entries.length; i++) {
        const name = entries[i];
        const low = name.toLowerCase();
        if (!low.endsWith('.png') && !low.endsWith('.jpg') && !low.endsWith('.jpeg')) {
          continue;
        }
        const full = `${dir}/${name}`;
        try {
          const st = fs.statSync(full);
          out.push({
            name,
            uri: `file://${full}`,
            mtimeMs: st.mtime * 1000,
            sizeBytes: st.size
          });
        } catch (_err) {
          // Skip unreadable image.
        }
      }
    } catch (_err) {
      // Ignore missing folder.
    }
    out.sort((a: ScreenshotEntry, b: ScreenshotEntry): number => b.mtimeMs - a.mtimeMs);
    return out;
  }

  static deleteScreenshot(filesDir: string, name: string): void {
    removeRecursive(`${GameDataStore.gameDir(filesDir)}/screenshots/${name}`);
  }

  static hasServersDat(filesDir: string): boolean {
    try {
      return fs.accessSync(`${GameDataStore.gameDir(filesDir)}/servers.dat`);
    } catch (_err) {
      return false;
    }
  }

  static readFriendsRelay(filesDir: string): string {
    const kv = readKvFile(`${GameDataStore.gameDir(filesDir)}/horizon.txt`);
    return (kv.get('friendsRelay') ?? '').trim();
  }

  static writeFriendsRelay(filesDir: string, relay: string): boolean {
    const path = `${GameDataStore.gameDir(filesDir)}/horizon.txt`;
    const updates = new Map<string, string>();
    updates.set('friendsRelay', relay.trim());
    return writeKvUpdates(path, updates);
  }

  static readonly DEFAULT_HOSTED_WASM_INDEX: string =
    'https://github.com/ks-lm-kf/horizon-ohos/releases/download/wasm-mods-v1/ohos-wasm-index.json';

  static readHostedWasmIndexUrl(filesDir: string): string {
    const saved = readTextSafe(`${filesDir}/horizon/hosted_wasm_index_url.txt`).trim();
    return saved.length > 0 ? saved : GameDataStore.DEFAULT_HOSTED_WASM_INDEX;
  }

  static writeHostedWasmIndexUrl(filesDir: string, url: string): boolean {
    return writeTextSafe(`${filesDir}/horizon/hosted_wasm_index_url.txt`, url.trim());
  }

  static readWasmBuilderUrl(filesDir: string): string {
    return readTextSafe(`${filesDir}/horizon/wasm_builder_url.txt`).trim();
  }

  static writeWasmBuilderUrl(filesDir: string, url: string): boolean {
    const clean = url.trim().replace(/\/+$/, '');
    return writeTextSafe(`${filesDir}/horizon/wasm_builder_url.txt`, clean);
  }

  static measureCacheBytes(filesDir: string): number {
    const game = GameDataStore.gameDir(filesDir);
    let total = 0;
    total += dirSize(`${game}/.horizon-cache`);
    total += dirSize(`${filesDir}/horizon/cache`);
    total += dirSize(`${filesDir}/cache`);
    return total;
  }

  static clearCaches(filesDir: string): number {
    const before = GameDataStore.measureCacheBytes(filesDir);
    const game = GameDataStore.gameDir(filesDir);
    removeRecursive(`${game}/.horizon-cache`);
    removeRecursive(`${filesDir}/horizon/cache`);
    removeRecursive(`${filesDir}/cache`);
    const logDir = `${filesDir}/horizon/logs`;
    try {
      if (fs.accessSync(logDir)) {
        const files = fs.listFileSync(logDir);
        for (let i = 0; i < files.length; i++) {
          if (files[i].endsWith('.gz')) {
            try {
              fs.unlinkSync(`${logDir}/${files[i]}`);
            } catch (_ignore) {
              // Ignore locked log.
            }
          }
        }
      }
    } catch (_ignore) {
      // Ignore missing logs dir.
    }
    return before;
  }

  static readBrowserManifest(filesDir: string): Array<BrowserManifestRecord> {
    const path = `${GameDataStore.gameDir(filesDir)}/mod-browser.json`;
    const raw = readTextSafe(path);
    if (raw.length === 0) {
      return [];
    }
    try {
      const parsed = JSON.parse(raw) as Array<BrowserManifestRecord>;
      return Array.isArray(parsed) ? parsed : [];
    } catch (_err) {
      return [];
    }
  }

  static readLatestLog(filesDir: string, maxLines: number): LogSummary {
    const logDir = `${filesDir}/horizon/logs`;
    const crashDir = `${GameDataStore.gameDir(filesDir)}/crash-reports`;
    let archiveCount = 0;
    let crashCount = 0;
    try {
      if (fs.accessSync(logDir)) {
        archiveCount = fs.listFileSync(logDir).filter((n: string): boolean => n.endsWith('.gz')).length;
      }
    } catch (_err) {
      archiveCount = 0;
    }
    try {
      if (fs.accessSync(crashDir)) {
        crashCount = fs.listFileSync(crashDir).length;
      }
    } catch (_err) {
      crashCount = 0;
    }
    const logPath = `${logDir}/latest.log`;
    try {
      if (!fs.accessSync(logPath)) {
        return { text: '', lineCount: 0, crashCount, archiveCount };
      }
      const st = fs.statSync(logPath);
      if (st.size <= 0) {
        return { text: '', lineCount: 0, crashCount, archiveCount };
      }
      const tailBytes = 131072;
      const offset = st.size > tailBytes ? st.size - tailBytes : 0;
      const readLen = st.size - offset;
      const buf = new ArrayBuffer(readLen);
      const file = fs.openSync(logPath, fs.OpenMode.READ_ONLY);
      const actual = fs.readSync(file.fd, buf, { offset, length: readLen });
      fs.closeSync(file);
      const decoder = util.TextDecoder.create('utf-8');
      const raw = decoder.decodeToString(new Uint8Array(buf, 0, actual));
      const lines = raw.replace(/\r/g, '').split('\n');
      const start = Math.max(0, lines.length - maxLines);
      return {
        text: lines.slice(start).join('\n'),
        lineCount: lines.length,
        crashCount,
        archiveCount
      };
    } catch (_err) {
      return { text: '', lineCount: 0, crashCount, archiveCount };
    }
  }
}
