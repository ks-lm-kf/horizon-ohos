import { fileIo as fs } from '@kit.CoreFileKit';

@Concurrent
export function computeCacheBytesTask(gameDir: string, filesDir: string): number {
  const seen = new Set<string>();
  const stack: Array<string> = [
    `${gameDir}/.horizon-cache`,
    `${filesDir}/horizon/cache`,
    `${filesDir}/cache`
  ];
  let total = 0;
  while (stack.length > 0) {
    const cur = stack.pop() as string;
    try {
      if (!fs.accessSync(cur)) {
        continue;
      }
      const stat = fs.statSync(cur);
      if (stat.isDirectory()) {
        const entries = fs.listFileSync(cur);
        for (let i = 0; i < entries.length; i++) {
          stack.push(`${cur}/${entries[i]}`);
        }
      } else {
        const inoKey = stat.ino.toString();
        if (inoKey.length > 0 && inoKey !== '0') {
          if (seen.has(inoKey)) {
            continue;
          }
          seen.add(inoKey);
        }
        total += stat.size;
      }
    } catch (_err) {
      // Ignore transient or unreadable entries.
    }
  }
  return total;
}

@Concurrent
export function clearCachesTask(gameDir: string, filesDir: string): number {
  const roots: Array<string> = [
    `${gameDir}/.horizon-cache`,
    `${filesDir}/horizon/cache`,
    `${filesDir}/cache`
  ];
  const seen = new Set<string>();
  let before = 0;
  for (let r = 0; r < roots.length; r++) {
    const root = roots[r];
    try {
      if (!fs.accessSync(root)) {
        continue;
      }
    } catch (_err) {
      continue;
    }
    const stack: Array<string> = [root];
    const dirsToRemove: Array<string> = [];
    while (stack.length > 0) {
      const cur = stack.pop() as string;
      try {
        const stat = fs.statSync(cur);
        if (stat.isDirectory()) {
          dirsToRemove.push(cur);
          const entries = fs.listFileSync(cur);
          for (let i = 0; i < entries.length; i++) {
            stack.push(`${cur}/${entries[i]}`);
          }
        } else {
          const inoKey = stat.ino.toString();
          if (inoKey.length === 0 || inoKey === '0' || !seen.has(inoKey)) {
            if (inoKey.length > 0 && inoKey !== '0') {
              seen.add(inoKey);
            }
            before += stat.size;
          }
          fs.unlinkSync(cur);
        }
      } catch (_err) {
        // Ignore locked or already-removed entries.
      }
    }
    for (let i = dirsToRemove.length - 1; i >= 0; i--) {
      try {
        fs.rmdirSync(dirsToRemove[i]);
      } catch (_err) {
        // Ignore non-empty or already-removed directories.
      }
    }
  }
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
