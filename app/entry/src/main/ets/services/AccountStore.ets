import { asset } from '@kit.AssetStoreKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x1234;
const TAG = 'HorizonAssetStore';
const SECRET_ALIAS = 'horizon_ohos_msa_secrets_v1';
const SECRET_ALIAS_PREFIX = 'horizon_ohos_msa_secrets_v2_';

export interface SavedAccountEntry {
  uuid: string;
  name: string;
  ownsJava: boolean;
  profileJson: string;
  lastUsedMs: number;
}

export interface SavedSession {
  profileJson: string;
  secretsJson: string;
}

const encoder = new util.TextEncoder();
const decoder = util.TextDecoder.create('utf-8');

function toBytes(text: string): Uint8Array {
  return encoder.encodeInto(text);
}

function fromBytes(bytes: Uint8Array): string {
  return decoder.decodeToString(bytes);
}

export class AccountStore {
  static async saveSecrets(secretsJson: string): Promise<boolean> {
    if (secretsJson.length === 0) {
      return false;
    }
    const attr: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    attr.set(asset.Tag.SECRET, toBytes(secretsJson));
    attr.set(asset.Tag.ALIAS, toBytes(SECRET_ALIAS));
    attr.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    attr.set(asset.Tag.IS_PERSISTENT, true);
    attr.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
    try {
      await asset.add(attr);
      hilog.info(DOMAIN, TAG, 'Saved MSA secrets to AssetStoreKit');
      return true;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'AssetStoreKit save failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  static async loadSecrets(): Promise<string> {
    const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    query.set(asset.Tag.ALIAS, toBytes(SECRET_ALIAS));
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    try {
      const results: Array<asset.AssetMap> = await asset.query(query);
      if (results.length === 0) {
        return '';
      }
      const secretVal = results[0].get(asset.Tag.SECRET);
      if (secretVal instanceof Uint8Array) {
        return fromBytes(secretVal);
      }
      return '';
    } catch (err) {
      return '';
    }
  }

  static async clearSecrets(): Promise<void> {
    const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    query.set(asset.Tag.ALIAS, toBytes(SECRET_ALIAS));
    try {
      await asset.remove(query);
      hilog.info(DOMAIN, TAG, 'Removed MSA secrets from AssetStoreKit');
    } catch (_err) {
      // Ignore missing entry on sign-out.
    }
  }

  static savePublicProfile(filesDir: string, profileJson: string): void {
    const dir = `${filesDir}/horizon`;
    const path = `${dir}/accounts.json`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(file.fd, profileJson);
      fs.closeSync(file);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed saving accounts.json: %{public}s', JSON.stringify(err));
    }
  }

  static loadPublicProfile(filesDir: string): string {
    const path = `${filesDir}/horizon/accounts.json`;
    try {
      if (!fs.accessSync(path)) {
        return '';
      }
      return fs.readTextSync(path);
    } catch (_err) {
      return '';
    }
  }

  static clearPublicProfile(filesDir: string): void {
    const path = `${filesDir}/horizon/accounts.json`;
    try {
      if (fs.accessSync(path)) {
        fs.unlinkSync(path);
      }
    } catch (_err) {
      // Ignore missing file.
    }
  }

  static listAccounts(filesDir: string): Array<SavedAccountEntry> {
    const path = `${filesDir}/horizon/accounts_list.json`;
    try {
      if (!fs.accessSync(path)) {
        const legacy = AccountStore.loadPublicProfile(filesDir);
        if (legacy.length > 0) {
          const obj = JSON.parse(legacy) as Record<string, Object>;
          const uuid = typeof obj['uuid'] === 'string' ? obj['uuid'] as string : '';
          const name = typeof obj['name'] === 'string' ? obj['name'] as string : '';
          const ownsJava = obj['owns_java'] === true;
          if (uuid.length > 0 && name.length > 0) {
            return [{
              uuid,
              name,
              ownsJava,
              profileJson: legacy,
              lastUsedMs: Date.now()
            }];
          }
        }
        return [];
      }
      const parsed = JSON.parse(fs.readTextSync(path)) as Array<SavedAccountEntry>;
      if (!Array.isArray(parsed)) {
        return [];
      }
      return parsed.filter((a: SavedAccountEntry): boolean => typeof a.uuid === 'string' && a.uuid.length > 0);
    } catch (_err) {
      return [];
    }
  }

  private static writeAccountsList(filesDir: string, list: Array<SavedAccountEntry>): void {
    const dir = `${filesDir}/horizon`;
    const path = `${dir}/accounts_list.json`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(file.fd, JSON.stringify(list, null, 2));
      fs.closeSync(file);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed writing accounts_list.json: %{public}s', JSON.stringify(err));
    }
  }

  static async saveAccountSecret(uuid: string, secretsJson: string): Promise<boolean> {
    if (uuid.length === 0 || secretsJson.length === 0) {
      return false;
    }
    const attr: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    attr.set(asset.Tag.SECRET, toBytes(secretsJson));
    attr.set(asset.Tag.ALIAS, toBytes(`${SECRET_ALIAS_PREFIX}${uuid}`));
    attr.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    attr.set(asset.Tag.IS_PERSISTENT, true);
    attr.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
    try {
      await asset.add(attr);
      return true;
    } catch (_err) {
      return false;
    }
  }

  static async loadAccountSecret(uuid: string): Promise<string> {
    if (uuid.length === 0) {
      return '';
    }
    const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    query.set(asset.Tag.ALIAS, toBytes(`${SECRET_ALIAS_PREFIX}${uuid}`));
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    try {
      const results: Array<asset.AssetMap> = await asset.query(query);
      if (results.length > 0) {
        const val = results[0].get(asset.Tag.SECRET);
        if (val instanceof Uint8Array) {
          return fromBytes(val);
        }
      }
    } catch (_err) {
      // Fallback to legacy single-account secret alias below.
    }
    return AccountStore.loadSecrets();
  }

  static async upsertAccount(filesDir: string, profileJson: string, secretsJson: string): Promise<void> {
    try {
      const obj = JSON.parse(profileJson) as Record<string, Object>;
      const uuid = typeof obj['uuid'] === 'string' ? obj['uuid'] as string : '';
      const name = typeof obj['name'] === 'string' ? obj['name'] as string : '';
      const ownsJava = obj['owns_java'] === true;
      if (uuid.length === 0 || name.length === 0) {
        return;
      }
      if (secretsJson.length > 0) {
        await AccountStore.saveAccountSecret(uuid, secretsJson);
      }
      const list = AccountStore.listAccounts(filesDir).filter((a: SavedAccountEntry): boolean => a.uuid !== uuid);
      list.unshift({
        uuid,
        name,
        ownsJava,
        profileJson,
        lastUsedMs: Date.now()
      });
      AccountStore.writeAccountsList(filesDir, list);
    } catch (_err) {
      // Ignore malformed profile json.
    }
  }

  static async switchAccount(filesDir: string, uuid: string): Promise<SavedSession | null> {
    const list = AccountStore.listAccounts(filesDir);
    let target: SavedAccountEntry | null = null;
    for (let i = 0; i < list.length; i++) {
      if (list[i].uuid === uuid) {
        target = list[i];
        break;
      }
    }
    if (!target) {
      return null;
    }
    const secretsJson = await AccountStore.loadAccountSecret(uuid);
    if (secretsJson.length === 0) {
      return null;
    }
    AccountStore.savePublicProfile(filesDir, target.profileJson);
    await AccountStore.saveSecrets(secretsJson);
    return {
      profileJson: target.profileJson,
      secretsJson
    };
  }

  static async removeAccount(filesDir: string, uuid: string): Promise<void> {
    const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    query.set(asset.Tag.ALIAS, toBytes(`${SECRET_ALIAS_PREFIX}${uuid}`));
    try {
      await asset.remove(query);
    } catch (_err) {
      // Ignore missing alias.
    }
    const remaining = AccountStore.listAccounts(filesDir).filter((a: SavedAccountEntry): boolean => a.uuid !== uuid);
    AccountStore.writeAccountsList(filesDir, remaining);
  }

  static readGraphicsApi(filesDir: string): string {
    const path = `${filesDir}/horizon/graphics_api.txt`;
    try {
      if (!fs.accessSync(path)) {
        return 'vulkan';
      }
      const val = fs.readTextSync(path).trim();
      return val === 'opengl' ? 'opengl' : 'vulkan';
    } catch (_err) {
      return 'vulkan';
    }
  }

  static writeGraphicsApi(filesDir: string, api: string): void {
    const dir = `${filesDir}/horizon`;
    const path = `${dir}/graphics_api.txt`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      if (api === 'vulkan' || api === 'auto') {
        if (fs.accessSync(path)) {
          fs.unlinkSync(path);
        }
        return;
      }
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(file.fd, api);
      fs.closeSync(file);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed writing graphics_api.txt: %{public}s', JSON.stringify(err));
    }
  }

  static readClientId(filesDir: string): string {
    const path = `${filesDir}/horizon/msa_client_id.txt`;
    try {
      if (!fs.accessSync(path)) {
        return '';
      }
      return fs.readTextSync(path).trim();
    } catch (_err) {
      return '';
    }
  }

  static writeClientId(filesDir: string, clientId: string): void {
    const dir = `${filesDir}/horizon`;
    const path = `${dir}/msa_client_id.txt`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      const trimmed = clientId.trim();
      if (trimmed.length === 0) {
        if (fs.accessSync(path)) {
          fs.unlinkSync(path);
        }
        return;
      }
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(file.fd, trimmed);
      fs.closeSync(file);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed writing msa_client_id.txt: %{public}s', JSON.stringify(err));
    }
  }

  static readTouchScheme(filesDir: string): string {
    const path = `${filesDir}/horizon/game/horizon-touch.json`;
    try {
      if (!fs.accessSync(path)) {
        return 'crosshair';
      }
      const raw = JSON.parse(fs.readTextSync(path)) as Record<string, Object>;
      const mode = typeof raw['mode'] === 'string' ? raw['mode'] as string : 'crosshair';
      const split = raw['split_controls'] === true;
      if (mode === 'tap') {
        return 'tap';
      }
      if (mode === 'dpad') {
        return split ? 'dpad_split' : 'dpad_tap';
      }
      return 'crosshair';
    } catch (_err) {
      return 'crosshair';
    }
  }

  static writeTouchScheme(filesDir: string, scheme: string): void {
    const dir = `${filesDir}/horizon/game`;
    const path = `${dir}/horizon-touch.json`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      let obj: Record<string, Object> = {};
      if (fs.accessSync(path)) {
        try {
          obj = JSON.parse(fs.readTextSync(path)) as Record<string, Object>;
        } catch (_err) {
          obj = {};
        }
      }
      if (scheme === 'tap') {
        obj['mode'] = 'tap';
        obj['split_controls'] = false;
        obj['dynamic_joystick'] = true;
        obj['contextual_interact'] = true;
      } else if (scheme === 'dpad_tap') {
        obj['mode'] = 'dpad';
        obj['split_controls'] = false;
        obj['dynamic_joystick'] = false;
        obj['contextual_interact'] = true;
      } else if (scheme === 'dpad_split') {
        obj['mode'] = 'dpad';
        obj['split_controls'] = true;
        obj['dynamic_joystick'] = false;
        obj['contextual_interact'] = false;
      } else {
        obj['mode'] = 'crosshair';
        obj['split_controls'] = false;
        obj['dynamic_joystick'] = false;
        obj['contextual_interact'] = false;
      }
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(file.fd, JSON.stringify(obj, null, 2));
      fs.closeSync(file);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed writing horizon-touch.json: %{public}s', JSON.stringify(err));
    }
  }
}
