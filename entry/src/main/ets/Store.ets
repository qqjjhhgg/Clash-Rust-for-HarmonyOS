import { fileIo as fs } from '@kit.CoreFileKit';

export const BUNDLE = 'com.yl.clashrust';
export const PROFILE = '/active.json';
export const STATUS = '/state.txt';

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

export const REQUEST = '/switch.json';

export class Choice {
  selected: string = '';
  global: boolean = false;
  direct: boolean = false;
  picks: Record<string, string> = {};
}
export class Settings extends Choice {
  yaml: string = '';
  sets: Record<string, string> = {};
}
export function copyChoice(dst: Choice, src: Choice): void {
  dst.selected = src.selected || '';
  dst.global = src.global === true;
  dst.direct = src.direct === true;
  dst.picks = JSON.parse(JSON.stringify(src.picks || {})) as Record<string, string>;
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
