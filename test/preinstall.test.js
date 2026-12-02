const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const Module = require('node:module');
const ts = require('typescript');

require.extensions['.ts'] = (module, filename) => {
  const { outputText } = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: {
      module: ts.ModuleKind.CommonJS,
      target: ts.ScriptTarget.ES2019,
      esModuleInterop: true,
    },
    fileName: filename,
  });
  module._compile(outputText, filename);
};

const calls = [];
const nativeModule = {
  setPreinstallAttribution: (...args) => {
    calls.push(args);
  },
};
const platform = { OS: 'android', select: (o) => o.default };

const originalLoad = Module._load;
Module._load = function (request, ...rest) {
  if (request === 'react-native') {
    return {
      NativeModules: { LinkrunnerSDK: nativeModule },
      Platform: platform,
    };
  }
  return originalLoad.call(this, request, ...rest);
};

global.__DEV__ = false;
const linkrunner = require('../src/index.ts').default;

test.beforeEach(() => {
  calls.length = 0;
  platform.OS = 'android';
});

test('android: passes campaign, partner and site id to native', () => {
  linkrunner.setPreinstallAttribution('camp_1', 'oem_partner', 'site_9');
  assert.deepEqual(calls, [['camp_1', 'oem_partner', 'site_9']]);
});

test('android: missing partner and site id reach native as null', () => {
  linkrunner.setPreinstallAttribution('camp_1');
  assert.deepEqual(calls, [['camp_1', null, null]]);
});

test('android: works before init, no token needed', () => {
  linkrunner.setPreinstallAttribution('camp_1', undefined, 'site_9');
  assert.deepEqual(calls, [['camp_1', null, 'site_9']]);
});

test('android: non-string campaign is not sent to native', () => {
  const warn = console.warn;
  console.warn = () => {};
  try {
    linkrunner.setPreinstallAttribution(undefined);
    linkrunner.setPreinstallAttribution(null);
  } finally {
    console.warn = warn;
  }
  assert.equal(calls.length, 0);
});

test('ios: no-op, does not call native and does not throw', () => {
  platform.OS = 'ios';
  assert.doesNotThrow(() =>
    linkrunner.setPreinstallAttribution('camp_1', 'oem_partner', 'site_9')
  );
  assert.equal(calls.length, 0);
});

test('native error is caught and not thrown', () => {
  const original = nativeModule.setPreinstallAttribution;
  const error = console.error;
  nativeModule.setPreinstallAttribution = () => {
    throw new Error('boom');
  };
  console.error = () => {};
  try {
    assert.doesNotThrow(() => linkrunner.setPreinstallAttribution('camp_1'));
  } finally {
    nativeModule.setPreinstallAttribution = original;
    console.error = error;
  }
});
