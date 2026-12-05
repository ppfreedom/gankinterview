import { app } from 'electron'
import { join } from 'node:path'

/**
 * The app presents itself as Slack, so its data folder is Slack's own
 * `~/Library/Application Support/Slack`. A folder named anything else next to
 * it (an earlier build used `Slack Desktop`) is one more thing a look at
 * Application Support would give away, so the name has to match exactly and
 * everything the app writes for itself stays inside it.
 *
 * Imported first by index.ts: the single-instance lock is keyed on userData
 * and nothing may open the folder before it is set.
 */
export function setAppIdentityPaths(): void {
  // `--user-data-dir` picks a folder of its own; leave it alone
  if (process.env.ELECTRON_RENDERER_URL) return
  if (app.commandLine.hasSwitch('user-data-dir')) return
  app.setPath('userData', join(app.getPath('appData'), 'Slack'))
}

setAppIdentityPaths()
