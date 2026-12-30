import { fileIo as fs } from '@kit.CoreFileKit';

export const BUNDLE = 'com.yl.clashrust';
export const PROFILE = '/active.json';
export const PROFILES_INDEX = '/profiles.json';
export const STATUS = '/state.txt';
export const REQUEST = '/switch.json';

export function profilePath(id: string): string {
  return '/profile_' + id + '.json';
}

export function read(path: string): string {
  try { return fs.readTextSync(path); } catch { return ''; }
}

export function write(path: string, text: string): void {
  const tmp = path + '.tmp';
  try {
    const file = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try { if (text.length > 0) { fs.writeSync(file.fd, text); } }
    finally { fs.closeSync(file); }
    fs.renameSync(tmp, path);
  } catch {
    try { fs.unlinkSync(tmp); } catch {}
    throw new Error('Cannot write application data');
  }
}

export function remove(path: string): void {
  try {
    if (fs.accessSync(path)) { fs.unlinkSync(path); }
    if (fs.accessSync(path + '.tmp')) { fs.unlinkSync(path + '.tmp'); }
  } catch { throw new Error('Cannot remove application data'); }
}

export class Choice {
  selected: string = '';
  global: boolean = false;
  direct: boolean = false;
  picks: Record<string, string> = {};
}

export class Settings extends Choice {
  yaml: string = '';
  sets: Record<string, string> = {};
  profileId: string = '';
}

export class ProfileMeta {
  id: string = '';
  name: string = '';
  updatedAt: number = 0;
  nodes: number = 0;
  total: number = 0;
  rules: number = 0;
  sources: number = 0;
}

export class ProfileIndex {
  activeId: string = '';
  items: ProfileMeta[] = [];
}

export function copyChoice(dst: Choice, src: Choice): void {
  dst.selected = src.selected || '';
  dst.global = src.global === true;
  dst.direct = src.direct === true;
  dst.picks = JSON.parse(JSON.stringify(src.picks || {})) as Record<string, string>;
}

export function loadProfileIndex(dir: string): ProfileIndex {
  const raw = read(dir + PROFILES_INDEX);
  const index = new ProfileIndex();
  if (!raw.startsWith('{')) { return index; }
  try {
    const parsed = JSON.parse(raw) as ProfileIndex;
    index.activeId = typeof parsed.activeId === 'string' ? parsed.activeId : '';
    if (Array.isArray(parsed.items)) {
      const list: ProfileMeta[] = [];
      for (let i = 0; i < parsed.items.length; i++) {
        const item = parsed.items[i];
        if (item && typeof item.id === 'string' && item.id.length > 0) {
          const meta = new ProfileMeta();
          meta.id = item.id;
          meta.name = typeof item.name === 'string' && item.name.trim().length > 0 ? item.name.trim() : '未命名配置';
          meta.updatedAt = typeof item.updatedAt === 'number' ? item.updatedAt : 0;
          meta.nodes = typeof item.nodes === 'number' ? item.nodes : 0;
          meta.total = typeof item.total === 'number' ? item.total : 0;
          meta.rules = typeof item.rules === 'number' ? item.rules : 0;
          meta.sources = typeof item.sources === 'number' ? item.sources : 0;
          list.push(meta);
        }
      }
      index.items = list;
    }
  } catch {}
  return index;
}

export function saveProfileIndex(dir: string, index: ProfileIndex): void {
  write(dir + PROFILES_INDEX, JSON.stringify(index));
}

export function loadProfileSettings(dir: string, id: string): Settings | undefined {
  if (!id) { return undefined; }
  const raw = read(dir + profilePath(id));
  if (!raw.startsWith('{')) { return undefined; }
  try {
    const parsed = JSON.parse(raw) as Settings;
    const settings = new Settings();
    settings.yaml = typeof parsed.yaml === 'string' ? parsed.yaml : '';
    settings.sets = parsed.sets ? JSON.parse(JSON.stringify(parsed.sets)) as Record<string, string> : {};
    settings.profileId = id;
    copyChoice(settings, parsed);
    return settings;
  } catch { return undefined; }
}

export function saveProfileSettings(dir: string, id: string, settings: Settings): void {
  settings.profileId = id;
  write(dir + profilePath(id), JSON.stringify(settings));
}

export function removeProfileSettings(dir: string, id: string): void {
  if (!id) { return; }
  remove(dir + profilePath(id));
}

export class Command extends Choice {
  session: string = '';
  id: string = '';
  retest: boolean = false;
  expires: number = 0;
}

export class Live extends Choice {
  session: string = '';
  stamp: number = 0;
  ack: string = '';
  error: string = '';
  stats: string = '';
}
