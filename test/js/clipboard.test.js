const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const test = require('node:test')
const vm = require('node:vm')

const helpers = readFileSync(require.resolve('../../assets/js/alpine_helpers.js'), 'utf8')

test('a rejected clipboard write does not report success', async () => {
  const window = { isSecureContext: true }
  const navigator = { clipboard: { writeText: () => Promise.reject(new Error('Denied')) } }
  vm.runInNewContext(helpers, { window, navigator })
  assert.equal(await window.copyTextToClipboard('test'), false)
  navigator.clipboard.writeText = () => Promise.resolve()
  assert.equal(await window.copyTextToClipboard('test'), true)
})

test('failed fallback removes the temporary field and skips the success callback', async () => {
  const window = {}
  let removed = false
  const document = {
    body: { prepend() {} },
    createElement: () => ({ style: {}, select() {}, remove: () => (removed = true) }),
    execCommand: () => false
  }
  vm.runInNewContext(helpers, { window, navigator: {}, document })
  await window.copyWithCallbacks('test', assert.fail)
  assert.ok(removed)
})
