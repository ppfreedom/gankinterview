import { app } from 'electron'
import { join } from 'node:path'

/**
 * The app presents itself as Slack, whose data folder (this one is Electron
 * too) is `~/Library/Application Support/Slack`. Sharing it would put both
 * apps' localStorage and caches in one place, so this app keeps its own
 * folder next to it.
 *
 * Imported first by index.ts: the single-instance lock is keyed on userData
 * and nothing may open the folder before it is set.
 */
export function setAppIdentityPaths(): void {
  // `--user-data-dir` picks a folder of its own; leave it alone
  if (process.env.ELECTRON_RENDERER_URL) return
  if (app.commandLine.hasSwitch('user-data-dir')) return
  app.setPath('userData', join(app.getPath('appData'), 'Slack Desktop'))
}

setAppIdentityPaths()
