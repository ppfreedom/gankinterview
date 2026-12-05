import { ipcMain } from 'electron'
import { autoUpdater } from 'electron-updater'
import type { AvailableUpdate } from '../shared/update'

/**
 * A new release is announced inside the main window only. A native dialog or
 * a system notification is drawn outside content protection, so one popping
 * up mid-interview would show on the shared screen.
 *
 * Windows downloads and installs it through electron-updater once the user
 * asks. The macOS build does not check at all: it has no Apple signature, so
 * nothing there is installable, and the check would put the repository name
 * into outbound traffic on every launch. Both follow Latest alone: a
 * pre-release is never offered.
 */

const REPO = 'ppfreedom/gankinterview'
// The app is often left running for days, on macOS especially
const CHECK_INTERVAL_MS = 6 * 60 * 60 * 1000

let update: AvailableUpdate | null = null

function releaseUrl(version: string): string {
  return `https://github.com/${REPO}/releases/tag/v${version}`
}

function setUpdate(next: AvailableUpdate): void {
  update = next
  const mainWindow = global.mainWindow
  if (mainWindow && !mainWindow.isDestroyed()) {
    mainWindow.webContents.send('update-status', update)
  }
}

/** A failure stays silent: the next check tries again */
function initInstaller(): void {
  autoUpdater.autoDownload = false

  autoUpdater.on('update-available', (info) => {
    setUpdate({
      version: info.version,
      url: releaseUrl(info.version),
      installable: true,
      phase: 'available'
    })
  })

  autoUpdater.on('download-progress', (progress) => {
    const percent = Math.floor(progress.percent)
    if (update?.phase === 'downloading' && update.percent !== percent) {
      setUpdate({ ...update, percent })
    }
  })

  autoUpdater.on('update-downloaded', () => {
    if (update) setUpdate({ ...update, phase: 'downloaded' })
  })

  // Failed checks land here too (offline, GitHub unreachable); they stay silent
  autoUpdater.on('error', (error) => {
    console.error('Auto update error:', error)
  })
}

function checkForUpdate(): void {
  // A download under way or done is not started over
  if (update?.phase === 'downloading' || update?.phase === 'downloaded') return
  autoUpdater.checkForUpdates().catch((err) => console.error('Update check failed:', err))
}

export function initAutoUpdater(): void {
  // macOS 完全跳过更新检查。checkLatestRelease 会去请求 GitHub 上的 latest.yml，
  // 即使不下载也会把仓库归属暴露在出站流量里；而 macOS 构建只有自签名，
  // 本来就没有可安装的产物。
  if (process.platform === 'darwin') return
  try {
    initInstaller()
  } catch (e) {
    console.error('Failed to initialize auto-updater:', e)
    return
  }
  checkForUpdate()
  setInterval(checkForUpdate, CHECK_INTERVAL_MS)
}

ipcMain.handle('update:get-status', () => update)

ipcMain.handle('update:download', () => {
  if (!update?.installable || (update.phase !== 'available' && update.phase !== 'failed')) return
  setUpdate({ ...update, phase: 'downloading', percent: 0, error: undefined })
  autoUpdater.downloadUpdate().catch((err) => {
    console.error('Update download failed:', err)
    if (update) {
      setUpdate({
        ...update,
        phase: 'failed',
        error: err instanceof Error ? err.message : String(err)
      })
    }
  })
})

ipcMain.handle('update:install', () => {
  if (update?.phase !== 'downloaded') return
  // Not silent, so the installer shows its progress; the app reopens after it
  setImmediate(() => autoUpdater.quitAndInstall(false, true))
})
