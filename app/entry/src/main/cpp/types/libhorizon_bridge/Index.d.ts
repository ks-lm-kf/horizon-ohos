export declare const configure: (filesDir: string, scaleFactor: number, autoStart?: boolean) => void;
export declare const startEngine: () => number;
export declare const setFocus: (focused: boolean) => void;
export declare const getStatus: () => string;

export declare const authSetClientId: (clientId: string) => void;
export declare const authStart: () => void;
export declare const authCancel: () => void;
export declare const authSignOut: () => void;
export declare const authRestore: (profileJson: string, secretsJson: string) => void;
export declare const authGetState: () => string;
export declare const authTakeSecrets: () => string;

export declare const dlStart: () => number;
export declare const dlCancel: () => void;
export declare const dlGetState: () => string;

export declare const sendMouseMotion: (dx: number, dy: number) => void;
export declare const sendMouseButton: (button: number, pressed: boolean) => void;
export declare const sendKey: (code: number, pressed: boolean) => void;
export declare const sendText: (text: string) => void;
export declare const isImeWanted: () => boolean;
export declare const setKeyboardHeight: (heightPx: number) => void;
export declare const requestExit: () => void;
export declare const importResourcesZip: (zipPath: string) => number;
export declare const importGetState: () => string;
export declare const registrySync: () => number;
export declare const registryGetState: () => string;
export declare const portJar: (jarPath: string) => number;
export declare const importMrpack: (mrpackPath: string) => number;
export declare const portGetState: () => string;
