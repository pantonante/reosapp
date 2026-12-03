// The app version lives in package.json (tauri.conf.json reads it from there
// too, so the macOS bundle and this label always agree). Bump the PATCH there
// with each commit. Vite inlines just this field, not the whole file.
import { version } from '../../package.json';

export const APP_VERSION: string = version;
