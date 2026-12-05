const { test } = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const load = require('./load-source.cjs')

/** settings.ts with app.getPath() answering folders under `home` */
function loadSettings(home) {
  const dialogCalls = []
  const handlers = new Map()
  const electron = {
    app: { getPath: (name) => path.join(home, name) },
    dialog: {
      showOpenDialog: async (options) => {
        dialogCalls.push(options)
        return { canceled: true, filePaths: [] }
      }
    },
    ipcMain: { handle: (channel, fn) => handlers.set(channel, fn) }
  }
  const mocks = {
    electron,
    './toolbar-window': {},
    './window-privacy': {},
    './mini-bar-window': {}
  }
  return { ...load('src/main/settings.ts', mocks), dialogCalls, handlers }
}

function withTempDir(run) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'dialog-start-'))
  return Promise.resolve(run(root)).finally(() => {
    fs.rmSync(root, { recursive: true, force: true })
  })
}

test('a file dialog opens at the folder, else its nearest existing parent', () =>
  withTempDir((root) => {
    const { dialogStartDir } = loadSettings(root)
    assert.equal(dialogStartDir(root), root)
    // A folder the user removed since: start where it was
    assert.equal(dialogStartDir(path.join(root, 'gone', 'deeper')), root)
    assert.equal(dialogStartDir(''), undefined)
    assert.equal(dialogStartDir(undefined), undefined)
    assert.equal(dialogStartDir('relative/dir'), undefined)
  }))

test('the folder pickers open at the folder in use, the default one included', () =>
  withTempDir(async (root) => {
    const { settings, dialogCalls, handlers } = loadSettings(root)
    const chosen = path.join(root, 'saved-code')
    fs.mkdirSync(chosen)
    settings.codeSaveDir = chosen
    assert.equal(await handlers.get('selectCodeDir')(), null)
    assert.equal(dialogCalls.at(-1).defaultPath, chosen)

    // Nothing chosen: the default folder, or the part of it that exists
    settings.screenshotDir = ''
    fs.mkdirSync(path.join(root, 'userData', 'screenshots'), { recursive: true })
    await handlers.get('selectScreenshotDir')()
    assert.equal(dialogCalls.at(-1).defaultPath, path.join(root, 'userData', 'screenshots'))

    settings.conversationSaveDir = ''
    fs.mkdirSync(path.join(root, 'userData', 'conversations'), { recursive: true })
    await handlers.get('selectConversationDir')()
    assert.equal(dialogCalls.at(-1).defaultPath, path.join(root, 'userData', 'conversations'))

    settings.codeSaveDir = ''
    fs.mkdirSync(path.join(root, 'userData', 'code'), { recursive: true })
    await handlers.get('selectCodeDir')()
    assert.equal(dialogCalls.at(-1).defaultPath, path.join(root, 'userData', 'code'))
  }))

// 文稿、图片、下载是 macOS 的受保护目录: 往那里存东西会弹 TCC 授权，和真 Slack 不一样
test('every default save folder stays inside the app data folder', () =>
  withTempDir((root) => {
    const { settings, screenshotSaveDir, conversationSaveDir, codeSaveDir } = loadSettings(root)
    const userData = path.join(root, 'userData')
    assert.equal(screenshotSaveDir(), path.join(userData, 'screenshots'))
    assert.equal(conversationSaveDir(), path.join(userData, 'conversations'))
    assert.equal(codeSaveDir(), path.join(userData, 'code'))

    // 用户自己选的目录照旧生效
    settings.screenshotDir = path.join(root, 'pictures')
    assert.equal(screenshotSaveDir(), path.join(root, 'pictures'))
  }))
