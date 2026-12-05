const { test } = require('node:test')
const assert = require('node:assert/strict')
const { EventEmitter } = require('node:events')
const fs = require('node:fs')
const path = require('node:path')
const load = require('./load-source.cjs')

function makeMockApp(lockGranted) {
  const emitter = new EventEmitter()
  let quitCalls = 0
  let lockCalls = 0
  return {
    app: Object.assign(emitter, {
      requestSingleInstanceLock() {
        lockCalls++
        return lockGranted
      },
      quit() {
        quitCalls++
      }
    }),
    stats: () => ({ quitCalls, lockCalls })
  }
}

test('second instance quits immediately without listening for second-instance', () => {
  const { app, stats } = makeMockApp(false)
  const mod = load('src/main/single-instance.ts', { electron: { app } })
  let invoked = 0

  const acquired = mod.ensureSingleInstance(() => {
    invoked++
  })

  assert.equal(acquired, false)
  assert.deepEqual(stats(), { quitCalls: 1, lockCalls: 1 })
  assert.equal(app.listenerCount('second-instance'), 0)
  app.emit('second-instance')
  assert.equal(invoked, 0)
})

test('primary instance keeps lock and handles second-instance events', () => {
  const { app, stats } = makeMockApp(true)
  const mod = load('src/main/single-instance.ts', { electron: { app } })
  let invoked = 0

  const acquired = mod.ensureSingleInstance(() => {
    invoked++
  })

  assert.equal(acquired, true)
  assert.deepEqual(stats(), { quitCalls: 0, lockCalls: 1 })
  assert.equal(app.listenerCount('second-instance'), 1)

  app.emit('second-instance')
  app.emit('second-instance')
  assert.equal(invoked, 2)
})

test('restoreExistingWindow restores minimized windows and skips missing or destroyed ones', () => {
  const { app } = makeMockApp(true)
  const mod = load('src/main/single-instance.ts', { electron: { app } })
  const events = []

  // Missing and destroyed windows must be safe no-ops
  mod.restoreExistingWindow(undefined, () => events.push('unexpected'))
  mod.restoreExistingWindow(
    { isDestroyed: () => true, isMinimized: () => true, restore: () => events.push('restore') },
    () => events.push('reveal')
  )
  assert.deepEqual(events, [])

  // Minimized window is restored before reveal
  const minimizedWin = {
    isDestroyed: () => false,
    isMinimized: () => true,
    restore: () => events.push('restore')
  }
  mod.restoreExistingWindow(minimizedWin, (win) => {
    assert.equal(win, minimizedWin)
    events.push('reveal')
  })
  assert.deepEqual(events, ['restore', 'reveal'])

  // Non-minimized window goes straight to reveal
  events.length = 0
  const hiddenWin = {
    isDestroyed: () => false,
    isMinimized: () => false,
    restore: () => events.push('restore')
  }
  mod.restoreExistingWindow(hiddenWin, (win) => {
    assert.equal(win, hiddenWin)
    events.push('reveal')
  })
  assert.deepEqual(events, ['reveal'])
})

test('main entry sets the userData folder, takes the lock, then calls whenReady', () => {
  const indexSource = fs.readFileSync(path.resolve(__dirname, '../src/main/index.ts'), 'utf8')
  const identityImport = indexSource.indexOf("import './app-identity'")
  const lockCall = indexSource.indexOf('ensureSingleInstance(')
  const whenReady = indexSource.indexOf('app.whenReady()')

  assert.ok(identityImport >= 0, 'app-identity import should exist')
  assert.ok(lockCall > identityImport, 'single-instance lock must run after userData is set')
  assert.ok(whenReady > lockCall, 'app.whenReady() must be guarded by the single-instance lock')
})
