import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

import {
  DEFAULT_POSTHOG_PROJECT_TOKEN,
  buildFingerprint,
  buildIssueMetadata,
  buildPostHogExceptionPayload,
  cmdEnroll,
  cmdFetch,
  cmdIngest,
  cmdRecordTicket,
  cmdSweep,
  descriptionContainsExactFingerprint,
  parseAppleCrashLog,
  redactSecrets,
  toPostHogStoredFingerprint,
} from './ios-crashes.mjs';

const execFileAsync = promisify(execFile);
const SCRIPT_PATH = fileURLToPath(new URL('./ios-crashes.mjs', import.meta.url));

const { privateKey: TEST_ASC_PRIVATE_KEY, publicKey: TEST_ASC_PUBLIC_KEY } =
  crypto.generateKeyPairSync('ec', {
    namedCurve: 'prime256v1',
    privateKeyEncoding: { type: 'pkcs8', format: 'pem' },
    publicKeyEncoding: { type: 'spki', format: 'pem' },
  });

function makeRunningboardTextCrash({
  incidentId = '11111111-2222-3333-4444-555555555555',
  pid = 41234,
  versionLine = '0.2.1 (27)',
  dateTime = '2026-12-29 23:18:31.4809 -0500',
  deviceModel = 'iPhone19,4',
  kernelAddr0 = '0x0000000253aaacb0',
  kernelAddr1 = '0x0000000253aae288',
  includeUnknownDylib = false,
} = {}) {
  const extraFrame = includeUnknownDylib
    ? '11  UnlistedFramework             \t0x0000000300001234 BogusSwiftSymbol() + 44 (Ghost.swift:99)\n'
    : '';
  return [
    `Incident Identifier: ${incidentId}`,
    'Distributor ID:      com.apple.TestFlight',
    `Hardware Model:      ${deviceModel}`,
    `Process:             MeatboxiOS [${pid}]`,
    'Path:                /private/var/containers/Bundle/Application/SYNTHETIC/MeatboxiOS.app/MeatboxiOS',
    'Identifier:          app.meatbox.ios',
    `Version:             ${versionLine}`,
    'Beta:                YES',
    'Code Type:           ARM-64 (Native)',
    `Date/Time:           ${dateTime}`,
    'OS Version:          iPhone OS 27.3.1 (24C101)',
    'Report Version:      104',
    '',
    'Exception Type:  EXC_CRASH (SIGKILL)',
    'Exception Codes: 0x0000000000000000, 0x0000000000000000',
    'Termination Reason: RUNNINGBOARD 0xdead10cc   ',
    '',
    'Triggered by Thread:  0',
    '',
    'Thread 0 name:',
    'Thread 0 Crashed:',
    `0   libsystem_kernel.dylib        \t${kernelAddr0} 0x253aaa000 + 3248`,
    `1   libsystem_kernel.dylib        \t${kernelAddr1} SyntheticAppType.wrongMethod() + 136 (WrongFile.swift:14)`,
    '2   CoreFoundation                \t0x0000000195ee12fc closure #1 in SyntheticStage.body() + 2580 (Stage.swift:248)',
    '3   Foundation                    \t0x00000001965830d0 SyntheticForm.getter + 604 (Form.swift:88)',
    '4   UIKitCore                     \t0x000000019a05e6ec SyntheticWidget.copy() + 220 (Widget.swift:12)',
    '5   CFNetwork                     \t0x00000001a26a9ab0 SyntheticSwitch.side() + 296 (Switch.swift:41)',
    '6   MeatboxiOS                    \t0x0000000104c04a90 static MeatboxiOSApp.$main() + 28 (MeatboxiOSApp.swift:10)',
    '7   MeatboxNotificationService    \t0x0000000105104200 NotificationService.didReceive(_:) + 64 (NotificationService.swift:32)',
    '8   MeatboxWidgets                \t0x0000000105204100 StatusWidget.body.getter + 12 (StatusWidget.swift:19)',
    '9   dyld                          \t0x0000000195d3a4d0 SyntheticController.clock.setter + 24 (Clock.swift:15)',
    extraFrame.trimEnd(),
    '',
    'Binary Images:',
    '        0x1049c8000 -         0x105073fff MeatboxiOS arm64  <11111111111111111111111111111111> /MeatboxiOS',
    '        0x105100000 -         0x10515ffff MeatboxNotificationService arm64  <22222222222222222222222222222222> /MeatboxNotificationService',
    '        0x105200000 -         0x10525ffff MeatboxWidgets arm64  <33333333333333333333333333333333> /MeatboxWidgets',
    '        0x195d35000 -         0x195de8547 dyld arm64e.x1  <44444444444444444444444444444444> /usr/lib/dyld',
    '        0x195ea7000 -         0x196385cdf CoreFoundation arm64e.x1  <55555555555555555555555555555555> /System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
    '        0x196386000 -         0x197484267 Foundation arm64e.x1  <66666666666666666666666666666666> /System/Library/Frameworks/Foundation.framework/Foundation',
    '        0x199fa8000 -         0x19c0013eb UIKitCore arm64e.x1  <77777777777777777777777777777777> /System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore',
    '        0x1a25cb000 -         0x1a293a08b CFNetwork arm64e.x1  <88888888888888888888888888888888> /System/Library/Frameworks/CFNetwork.framework/CFNetwork',
    '        0x253aaa000 -         0x253ae6e83 libsystem_kernel.dylib arm64e.x1  <99999999999999999999999999999999> /usr/lib/system/libsystem_kernel.dylib',
    '',
    'EOF',
  ]
    .filter((line, idx, arr) => !(line === '' && arr[idx - 1] === '' && idx > 20))
    .join('\n');
}

function makeSwiftCrash({
  incidentId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
  pid = 1020,
  versionLine = '0.2.1 (27)',
  deviceModel = 'iPhone19,4',
  symbolOffset = 48,
  lineNumber = 84,
  topSymbol = 'InboxStore.applyDelta(_:)',
  secondSymbol = 'SyncCoordinator.handlePush(_:)',
  terminationReason = 'SIGNAL 5 Trace/BPT trap: 5',
  includeInApp = true,
} = {}) {
  const frames = includeInApp
    ? [
        `0   MeatboxiOS                    \t0x0000000104a01048 ${topSymbol} + ${symbolOffset} (InboxStore.swift:${lineNumber})`,
        `1   MeatboxiOS                    \t0x0000000104a02100 ${secondSymbol} + 112 (SyncCoordinator.swift:204)`,
        '2   CoreFoundation                \t0x0000000195ee12fc BogusCoreFoundationSymbol + 20 (Bogus.swift:7)',
      ]
    : [
        '0   UIKitCore                     \t0x000000019a05e6ec BogusUIKitSymbol + 16 (Fake.swift:3)',
      ];
  return [
    `Incident Identifier: ${incidentId}`,
    `Hardware Model:      ${deviceModel}`,
    `Process:             MeatboxiOS [${pid}]`,
    'Identifier:          app.meatbox.ios',
    `Version:             ${versionLine}`,
    'Date/Time:           2026-12-30 01:10:05.1234 -0500',
    'OS Version:          iPhone OS 27.3.1 (24C101)',
    'Report Version:      104',
    '',
    'Exception Type:  EXC_BREAKPOINT (SIGTRAP)',
    'Exception Codes: 0x0000000000000001, 0x0000000104a01048',
    ...(terminationReason ? [`Termination Reason: ${terminationReason}`] : []),
    '',
    'Triggered by Thread:  2',
    '',
    'Thread 2 Crashed:',
    ...frames,
    '',
    'Binary Images:',
    '        0x1049c8000 -         0x105073fff MeatboxiOS arm64  <11111111111111111111111111111111> /MeatboxiOS',
    '        0x195ea7000 -         0x196385cdf CoreFoundation arm64e.x1  <55555555555555555555555555555555> /CoreFoundation',
    '        0x199fa8000 -         0x19c0013eb UIKitCore arm64e.x1  <77777777777777777777777777777777> /UIKitCore',
  ].join('\n');
}

function makeIpsCrash() {
  const header = {
    app_name: 'MeatboxiOS',
    timestamp: '2026-12-29 23:18:31.00 -0500',
    app_version: '0.2.1',
    build_version: '27',
    bundleID: 'app.meatbox.ios',
    incident_id: '99999999-8888-7777-6666-555555555555',
    os_version: 'iPhone OS 27.3.1 (24C101)',
  };
  const payload = {
    incident: '99999999-8888-7777-6666-555555555555',
    captureTime: '2026-12-29 23:18:31.4809 -0500',
    procName: 'MeatboxiOS',
    pid: 7777,
    modelCode: 'iPhone19,4',
    bundleInfo: {
      CFBundleIdentifier: 'app.meatbox.ios',
      CFBundleShortVersionString: '0.2.1',
      CFBundleVersion: '27',
    },
    osVersion: {
      train: 'iPhone OS 27.3.1',
      build: '24C101',
    },
    exception: {
      type: 'EXC_CRASH',
      signal: 'SIGKILL',
      codes: '0x0000000000000000, 0x0000000000000000',
    },
    termination: {
      namespace: 'RUNNINGBOARD',
      code: 0xdead10cc,
      indicator: '0xdead10cc',
    },
    faultingThread: 0,
    threads: [
      {
        triggered: true,
        frames: [
          {
            imageIndex: 0,
            imageOffset: 17032,
            symbol: 'BogusIpsSymbol()',
            symbolLocation: 136,
            sourceFile: 'Bogus.swift',
            sourceLine: 42,
          },
          {
            imageIndex: 1,
            imageOffset: 248464,
            symbol: 'static MeatboxiOSApp.$main()',
            symbolLocation: 28,
            sourceFile: 'MeatboxiOSApp.swift',
            sourceLine: 10,
          },
        ],
      },
    ],
    usedImages: [
      {
        base: 0x253aaa000,
        size: 0x3c000,
        name: 'libsystem_kernel.dylib',
        path: '/usr/lib/system/libsystem_kernel.dylib',
      },
      {
        base: 0x1049c8000,
        size: 0x6ac000,
        name: 'MeatboxiOS',
        path: '/MeatboxiOS.app/MeatboxiOS',
      },
    ],
  };
  return `${JSON.stringify(header)}\n${JSON.stringify(payload, null, 2)}`;
}

function verifyAscBearerJwt(authHeader) {
  assert.ok(authHeader && authHeader.startsWith('Bearer '), 'Expected Bearer JWT');
  const token = authHeader.slice('Bearer '.length);
  const parts = token.split('.');
  assert.equal(parts.length, 3);
  const header = JSON.parse(Buffer.from(parts[0], 'base64url').toString('utf8'));
  const payload = JSON.parse(Buffer.from(parts[1], 'base64url').toString('utf8'));
  assert.equal(header.alg, 'ES256');
  assert.equal(payload.aud, 'appstoreconnect-v1');
  const verified = crypto.verify(
    'sha256',
    Buffer.from(`${parts[0]}.${parts[1]}`),
    { key: TEST_ASC_PUBLIC_KEY, dsaEncoding: 'ieee-p1363' },
    Buffer.from(parts[2], 'base64url'),
  );
  assert.equal(verified, true, 'ASC JWT signature must verify');
}

async function startMockServer(handler) {
  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) {
      chunks.push(chunk);
    }
    const rawBody = Buffer.concat(chunks).toString('utf8');
    const url = new URL(req.url, 'http://127.0.0.1');
    try {
      const result = await handler({
        method: req.method,
        path: url.pathname,
        searchParams: url.searchParams,
        headers: req.headers,
        body: rawBody ? JSON.parse(rawBody) : null,
        rawBody,
      });
      res.writeHead(result.status ?? 200, {
        'Content-Type': 'application/json',
        ...result.headers,
      });
      res.end(result.rawBody ?? JSON.stringify(result.body ?? {}));
    } catch (err) {
      res.writeHead(500, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: err.message }));
    }
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const addr = server.address();
  return {
    baseUrl: `http://127.0.0.1:${addr.port}`,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

function makeTestEnv(serverBaseUrl, overrides = {}) {
  return {
    ASC_KEY_ID: 'TESTKEY123',
    ASC_ISSUER_ID: '00000000-0000-0000-0000-000000000001',
    ASC_PRIVATE_KEY: TEST_ASC_PRIVATE_KEY,
    ASC_API_BASE_URL: `${serverBaseUrl}/asc`,
    POSTHOG_CAPTURE_URL: `${serverBaseUrl}/posthog/i/v0/e/`,
    POSTHOG_API_BASE_URL: `${serverBaseUrl}/posthog`,
    POSTHOG_PROJECT_ID: '836202',
    LINEAR_API_URL: `${serverBaseUrl}/linear/graphql`,
    LINEAR_API_KEY: 'lin_api_synthetic_test_key',
    ...overrides,
  };
}

function makeTempStateDir() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'meatbox-crashes-test-'));
  return path.join(dir, 'state');
}

test('parseAppleCrashLog parses text crash report and applies iOS 27.3.1 symbolicator guard', () => {
  const parsed = parseAppleCrashLog(makeRunningboardTextCrash({ includeUnknownDylib: true }));

  assert.equal(parsed.format, 'text');
  assert.equal(parsed.incidentId, '11111111-2222-3333-4444-555555555555');
  assert.equal(parsed.process, 'MeatboxiOS');
  assert.equal(parsed.pid, 41234);
  assert.equal(parsed.bundleId, 'app.meatbox.ios');
  assert.equal(parsed.appVersion, '0.2.1');
  assert.equal(parsed.appBuild, '27');
  assert.equal(parsed.crashedAt, '2026-12-30T04:18:31.480Z');
  assert.equal(parsed.osVersion, 'iPhone OS 27.3.1 (24C101)');
  assert.equal(parsed.deviceModel, 'iPhone19,4');
  assert.equal(parsed.exceptionType, 'EXC_CRASH (SIGKILL)');
  assert.equal(parsed.exceptionCodes, '0x0000000000000000, 0x0000000000000000');
  assert.equal(parsed.terminationReason, 'RUNNINGBOARD 0xdead10cc');
  assert.equal(parsed.triggeredByThread, 0);

  const byImage = new Map();
  for (const frame of parsed.frames) {
    if (!byImage.has(frame.image)) {
      byImage.set(frame.image, []);
    }
    byImage.get(frame.image).push(frame);
  }

  for (const sysImage of [
    'libsystem_kernel.dylib',
    'CoreFoundation',
    'Foundation',
    'UIKitCore',
    'CFNetwork',
    'dyld',
  ]) {
    const sysFrames = byImage.get(sysImage);
    assert.ok(sysFrames && sysFrames.length > 0, `Expected frames for ${sysImage}`);
    for (const f of sysFrames) {
      assert.equal(f.in_app, false, `${sysImage} must not be in_app`);
      assert.equal(f.symbol, undefined, `${sysImage} must strip bogus symbol`);
      assert.equal(f.filename, undefined, `${sysImage} must strip bogus filename`);
      assert.equal(f.lineno, undefined, `${sysImage} must strip bogus lineno`);
      assert.ok(f.address.startsWith('0x'), `${sysImage} keeps address`);
      assert.equal(typeof f.imageOffset, 'number', `${sysImage} keeps Binary Images offset`);
    }
  }

  assert.equal(byImage.get('libsystem_kernel.dylib')[0].imageOffset, 3248);
  assert.equal(byImage.get('libsystem_kernel.dylib')[1].imageOffset, 17032);

  const unlisted = byImage.get('UnlistedFramework')[0];
  assert.equal(unlisted.in_app, false);
  assert.equal(unlisted.symbol, undefined);
  assert.equal(unlisted.filename, undefined);
  assert.equal(unlisted.lineno, undefined);
  assert.equal(unlisted.imageOffset, undefined);

  for (const appImage of ['MeatboxiOS', 'MeatboxNotificationService', 'MeatboxWidgets']) {
    const appFrame = byImage.get(appImage)[0];
    assert.equal(appFrame.in_app, true, `${appImage} must be in_app`);
    assert.ok(appFrame.symbol, `${appImage} retains symbol`);
    assert.ok(appFrame.filename, `${appImage} retains filename`);
    assert.equal(typeof appFrame.lineno, 'number', `${appImage} retains lineno`);
  }
});

test('parseAppleCrashLog parses .ips JSON format and matches text RUNNINGBOARD fingerprint', () => {
  const textParsed = parseAppleCrashLog(makeRunningboardTextCrash());
  const ipsParsed = parseAppleCrashLog(makeIpsCrash());

  assert.equal(ipsParsed.format, 'ips');
  assert.equal(ipsParsed.incidentId, '99999999-8888-7777-6666-555555555555');
  assert.equal(ipsParsed.process, 'MeatboxiOS');
  assert.equal(ipsParsed.appVersion, '0.2.1');
  assert.equal(ipsParsed.appBuild, '27');
  assert.equal(ipsParsed.crashedAt, '2026-12-30T04:18:31.480Z');
  assert.equal(ipsParsed.terminationReason, 'RUNNINGBOARD 0xdead10cc');
  assert.equal(ipsParsed.frames.length, 2);

  assert.equal(ipsParsed.frames[0].in_app, false);
  assert.equal(ipsParsed.frames[0].image, 'libsystem_kernel.dylib');
  assert.equal(ipsParsed.frames[0].imageOffset, 17032);
  assert.equal(ipsParsed.frames[0].symbol, undefined);
  assert.equal(ipsParsed.frames[0].filename, undefined);
  assert.equal(ipsParsed.frames[0].lineno, undefined);

  assert.equal(ipsParsed.frames[1].in_app, true);
  assert.equal(ipsParsed.frames[1].symbol, 'static MeatboxiOSApp.$main()');
  assert.equal(ipsParsed.frames[1].filename, 'MeatboxiOSApp.swift');
  assert.equal(ipsParsed.frames[1].lineno, 10);

  assert.equal(buildFingerprint(ipsParsed), buildFingerprint(textParsed));
});

test('fingerprinting is deterministic across dynamic fields and groups Swift crashes accurately', () => {
  const rb1 = parseAppleCrashLog(
    makeRunningboardTextCrash({
      incidentId: '11111111-0000-0000-0000-000000000001',
      pid: 1001,
      versionLine: '0.2.1 (27)',
      dateTime: '2026-12-29 22:39:32.0000 -0500',
      deviceModel: 'iPhone19,4',
      kernelAddr1: '0x0000000253aae288',
    }),
  );
  const rb2 = parseAppleCrashLog(
    makeRunningboardTextCrash({
      incidentId: '22222222-0000-0000-0000-000000000002',
      pid: 9999,
      versionLine: '0.2.2 (29)',
      dateTime: '2026-12-30 02:12:20.0000 -0500',
      deviceModel: 'iPhone18,2',
      kernelAddr1: '0x0000000253aae999',
    }),
  );
  assert.equal(buildFingerprint(rb1), buildFingerprint(rb2));
  assert.equal(buildFingerprint(rb1), 'ios-crash:MeatboxiOS:termination:RUNNINGBOARD 0xdead10cc');

  const swift1 = parseAppleCrashLog(
    makeSwiftCrash({
      incidentId: 'aaaaaaaa-0000-0000-0000-000000000001',
      pid: 200,
      versionLine: '0.2.1 (27)',
      deviceModel: 'iPhone19,4',
      symbolOffset: 12,
      lineNumber: 40,
    }),
  );
  const swift2 = parseAppleCrashLog(
    makeSwiftCrash({
      incidentId: 'bbbbbbbb-0000-0000-0000-000000000002',
      pid: 888,
      versionLine: '0.3.0 (40)',
      deviceModel: 'iPhone17,1',
      symbolOffset: 240,
      lineNumber: 95,
    }),
  );
  const swiftOther = parseAppleCrashLog(
    makeSwiftCrash({
      topSymbol: 'DetailViewModel.submitAnswer(_:)',
      secondSymbol: 'RequestClient.post(_:)',
    }),
  );
  const swiftNoInApp = parseAppleCrashLog(makeSwiftCrash({ includeInApp: false, terminationReason: null }));

  assert.equal(buildFingerprint(swift1), buildFingerprint(swift2));
  assert.notEqual(buildFingerprint(swift1), buildFingerprint(swiftOther));
  assert.ok(buildFingerprint(swift1).includes('InboxStore.applyDelta(_:)'));
  assert.equal(buildFingerprint(swiftNoInApp), 'ios-crash:MeatboxiOS:EXC_BREAKPOINT (SIGTRAP):image:UIKitCore');

  const parseTextException = (thrower) =>
    parseAppleCrashLog(
      makeSwiftCrash({ terminationReason: 'SIGNAL 6 Abort trap: 6' }).replace(
        'Thread 2 Crashed:',
        [
          'Last Exception Backtrace:',
          '0   CoreFoundation                \t0x0000000195ee12fc __exceptionPreprocess + 164',
          `1   MeatboxiOS                    \t0x0000000104a03000 ${thrower} + 48 (Thrower.swift:21)`,
          '',
          'Thread 2 Crashed:',
        ].join('\n'),
      ),
    );
  const parseIpsException = (thrower) =>
    parseAppleCrashLog(
      makeIpsCrash()
        .replace('RUNNINGBOARD', 'SIGNAL')
        .replace(
          '"faultingThread"',
          `"lastExceptionBacktrace":${JSON.stringify([
            { imageIndex: 0, imageOffset: 164, symbol: '__exceptionPreprocess' },
            { imageIndex: 1, imageOffset: 241664, symbol: thrower, symbolLocation: 48 },
          ])},"faultingThread"`,
        ),
    );
  for (const [parseException, exceptionType] of [
    [parseTextException, 'EXC_BREAKPOINT (SIGTRAP)'],
    [parseIpsException, 'EXC_CRASH (SIGKILL)'],
  ]) {
    for (const thrower of ['InboxView.save()', 'Camera.start()']) {
      assert.equal(
        buildFingerprint(parseException(thrower)),
        `ios-crash:MeatboxiOS:${exceptionType}:${thrower}`,
      );
    }
  }

  const longCrash = parseAppleCrashLog(
    makeSwiftCrash({ topSymbol: `VeryLongSymbolName_${'x'.repeat(300)}` }),
  );
  const meta = buildIssueMetadata(longCrash);
  assert.ok(meta.issueName.length <= 255);
  assert.ok(meta.issueDescription.length <= 255);
});

test('buildFingerprint distinguishes stacks differing after five in-app symbols and collapses consecutive duplicates', () => {
  const makeDeepParsed = (tailSymbol) => ({
    process: 'MeatboxiOS',
    exceptionType: 'EXC_BREAKPOINT (SIGTRAP)',
    terminationReason: 'SIGNAL 5 Trace/BPT trap: 5',
    frames: [
      { in_app: true, symbol: 'FrameA.step() + 12' },
      { in_app: true, symbol: 'FrameA.step() + 24' },
      { in_app: true, symbol: 'FrameB.step() + 8' },
      { in_app: true, symbol: 'FrameC.step() + 16' },
      { in_app: true, symbol: 'FrameD.step() + 20' },
      { in_app: true, symbol: 'FrameE.step() + 28' },
      { in_app: true, symbol: `${tailSymbol} + 32` },
    ],
  });

  const fpF = buildFingerprint(makeDeepParsed('FrameF.step()'));
  const fpG = buildFingerprint(makeDeepParsed('FrameG.step()'));
  const expectedPrefix =
    'ios-crash:MeatboxiOS:EXC_BREAKPOINT (SIGTRAP):' +
    'FrameA.step() > FrameB.step() > FrameC.step() > FrameD.step() > FrameE.step()';

  assert.equal(fpF, `${expectedPrefix} > FrameF.step()`);
  assert.equal(fpG, `${expectedPrefix} > FrameG.step()`);
  assert.notEqual(fpF, fpG);
});

test('PostHog payload ignores POSTHOG_PROJECT_TOKEN, omits email, and satisfies manual frame contract', () => {
  const parsed = parseAppleCrashLog(makeRunningboardTextCrash());
  const payload = buildPostHogExceptionPayload({
    submissionId: 'sub_synth_001',
    submittedAt: '2026-12-30T11:35:56.887Z',
    testerComment: 'App closed overnight',
    parsed,
    env: {
      POSTHOG_PROJECT_TOKEN: 'phc_wrong_shared_token_must_be_ignored',
    },
  });

  assert.equal(payload.api_key, DEFAULT_POSTHOG_PROJECT_TOKEN);
  assert.equal(payload.event, '$exception');
  assert.equal(payload.distinct_id, 'testflight-crash:sub_synth_001');
  assert.match(payload.uuid, /^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  assert.equal(payload.timestamp, '2026-12-30T04:18:31.480Z');

  const payload2 = buildPostHogExceptionPayload({
    submissionId: 'sub_synth_001',
    submittedAt: '2026-12-30T11:35:56.887Z',
    testerComment: 'App closed overnight',
    parsed,
    env: { MEATBOX_POSTHOG_PROJECT_TOKEN: 'phc_custom_meatbox_token' },
  });
  assert.equal(payload2.api_key, 'phc_custom_meatbox_token');
  assert.equal(payload2.uuid, payload.uuid);
  assert.equal(payload2.distinct_id, payload.distinct_id);

  const fallbackTsPayload = buildPostHogExceptionPayload({
    submissionId: 'sub_synth_002',
    submittedAt: '2026-12-30T11:35:56.887Z',
    testerComment: null,
    parsed: { ...parsed, crashedAt: null },
    env: {},
  });
  assert.equal(fallbackTsPayload.timestamp, '2026-12-30T11:35:56.887Z');

  const props = payload.properties;
  assert.equal(props.$process_person_profile, false);
  assert.equal(props.$exception_level, 'fatal');
  assert.equal(props.$exception_fingerprint, 'ios-crash:MeatboxiOS:termination:RUNNINGBOARD 0xdead10cc');
  assert.ok(props.$issue_name.length <= 255);
  assert.ok(props.$issue_description.length <= 255);
  assert.equal(props.asc_submission_id, 'sub_synth_001');
  assert.equal(props.incident_id, '11111111-2222-3333-4444-555555555555');
  assert.equal(props.app_version, '0.2.1');
  assert.equal(props.app_build, '27');
  assert.equal(props.os_version, 'iPhone OS 27.3.1 (24C101)');
  assert.equal(props.device_model, 'iPhone19,4');
  assert.equal(props.process, 'MeatboxiOS');
  assert.equal(props.termination_reason, 'RUNNINGBOARD 0xdead10cc');
  assert.equal(props.exception_type, 'EXC_CRASH (SIGKILL)');
  assert.equal(props.tester_comment, 'App closed overnight');
  assert.equal(props.crashed_at, '2026-12-30T04:18:31.480Z');
  assert.equal(props.submitted_at, '2026-12-30T11:35:56.887Z');
  assert.equal(props.source, 'testflight');
  assert.equal('email' in props, false);

  const frames = props.$exception_list[0].stacktrace.frames;
  assert.ok(frames.length > 0);
  for (const frame of frames) {
    assert.equal(frame.platform, 'custom');
    assert.ok(typeof frame.lang === 'string' && frame.lang.length > 0);
    assert.ok(typeof frame.function === 'string' && frame.function.length > 0);
    assert.equal(typeof frame.in_app, 'boolean');
    if (!frame.in_app) {
      assert.equal(frame.filename, undefined);
      assert.equal(frame.lineno, undefined);
      assert.equal(frame.function.includes('Synthetic'), false);
    }
  }
});

test('fetch performs read-only ASC fetch, falls back to included build version, and omits email', async () => {
  const requests = [];
  const server = await startMockServer((req) => {
    requests.push(`${req.method} ${req.path}`);
    if (req.path === '/asc/v1/betaFeedbackCrashSubmissions/sub_fetch_1') {
      verifyAscBearerJwt(req.headers.authorization);
      return {
        body: {
          data: {
            id: 'sub_fetch_1',
            type: 'betaFeedbackCrashSubmissions',
            attributes: {
              createdDate: '2026-12-30T11:35:56.887Z',
              comment: 'Synthetic comment',
              email: 'private-tester@example.test',
              osVersion: '27.3.1',
              deviceModel: 'iPhone19_4',
              buildBundleId: 'app.meatbox.ios',
            },
            relationships: {
              build: { data: { type: 'builds', id: 'build_27' } },
            },
          },
          included: [
            {
              id: 'build_27',
              type: 'builds',
              attributes: { version: '27' },
            },
          ],
        },
      };
    }
    if (req.path === '/asc/v1/betaFeedbackCrashSubmissions/sub_fetch_1/crashLog') {
      verifyAscBearerJwt(req.headers.authorization);
      return {
        body: {
          data: {
            type: 'betaCrashLogs',
            attributes: {
              logText: makeRunningboardTextCrash({ versionLine: '0.2.1' }),
            },
          },
        },
      };
    }
    return { status: 404, body: { error: 'unexpected request' } };
  });

  try {
    const out = await cmdFetch('sub_fetch_1', { env: makeTestEnv(server.baseUrl) });
    assert.equal(out.command, 'fetch');
    assert.equal(out.parsed.appVersion, '0.2.1');
    assert.equal(out.parsed.appBuild, '27');
    assert.equal(JSON.stringify(out).includes('private-tester@example.test'), false);
    assert.equal(requests.some((r) => r.includes('/posthog')), false);
    assert.equal(requests.some((r) => r.includes('/linear')), false);
  } finally {
    await server.close();
  }
});

test('ingest handles PostHog capture failure, missing lookup key, Linear failure, exact-fingerprint dedupe, replay, and record-ticket', async () => {
  let posthogStatus = 500;
  let posthogCalls = 0;
  let posthogLookupCalls = 0;
  const posthogFingerprints = new Map();
  let linearMode = 'error';
  let linearAuthSeen = null;
  let linearNodes = [];

  const submissions = {
    sub_ing_1: {
      createdDate: '2026-12-30T11:35:00.000Z',
      logText: makeRunningboardTextCrash({ versionLine: '0.2.1 (27)' }),
    },
    sub_ing_2: {
      createdDate: '2026-12-30T12:00:00.000Z',
      logText: makeRunningboardTextCrash({ versionLine: '0.2.1 (27)', incidentId: '22222222-2222-3333-4444-555555555555' }),
    },
    sub_ing_3: {
      createdDate: '2026-12-31T08:00:00.000Z',
      logText: makeRunningboardTextCrash({ versionLine: '0.2.2 (28)', incidentId: '33333333-2222-3333-4444-555555555555' }),
    },
  };

  const server = await startMockServer((req) => {
    const subMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)$/);
    if (subMatch && submissions[subMatch[1]]) {
      verifyAscBearerJwt(req.headers.authorization);
      const id = subMatch[1];
      return {
        body: {
          data: {
            id,
            type: 'betaFeedbackCrashSubmissions',
            attributes: {
              createdDate: submissions[id].createdDate,
              email: 'never-store@example.test',
            },
          },
        },
      };
    }
    const logMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)\/crashLog$/);
    if (logMatch && submissions[logMatch[1]]) {
      verifyAscBearerJwt(req.headers.authorization);
      return {
        body: {
          data: { attributes: { logText: submissions[logMatch[1]].logText } },
        },
      };
    }
    if (req.path === '/posthog/i/v0/e/' && req.method === 'POST') {
      posthogCalls += 1;
      assert.equal(JSON.stringify(req.body).includes('never-store@example.test'), false);
      return { status: posthogStatus, body: { status: posthogStatus === 200 ? 1 : 0 } };
    }
    if (
      req.path === '/posthog/api/projects/836202/error_tracking/fingerprints/resolve/' &&
      req.method === 'GET'
    ) {
      posthogLookupCalls += 1;
      const fpParam = req.searchParams.get('fingerprint');
      const record = posthogFingerprints.get(fpParam);
      if (!record) {
        return {
          status: 404,
          body: { type: 'invalid_request', code: 'not_found', detail: 'Fingerprint not found' },
        };
      }
      return { status: 200, body: record };
    }
    if (req.path === '/linear/graphql' && req.method === 'POST') {
      linearAuthSeen = req.headers.authorization;
      if (linearMode === 'error') {
        return { status: 503, body: { error: 'service unavailable' } };
      }
      return { status: 200, body: { data: { issues: { nodes: linearNodes } } } };
    }
    return { status: 404, body: { error: `Unhandled ${req.method} ${req.path}` } };
  });

  const stateDir = makeTempStateDir();
  try {
    const env = makeTestEnv(server.baseUrl);

    await assert.rejects(() => cmdIngest('sub_ing_1', { stateDir, env }), /PostHog capture/);
    assert.equal(fs.existsSync(stateDir), false, 'Must not write state before PostHog accepts');

    posthogStatus = 200;
    const failedLinearPacket = await cmdIngest('sub_ing_1', { stateDir, env });
    assert.equal(linearAuthSeen, 'lin_api_synthetic_test_key');
    assert.equal(failedLinearPacket.alreadyIngested, false);
    assert.equal(failedLinearPacket.posthog.issueId, null);
    assert.equal(failedLinearPacket.posthog.lookupStatus, 'skipped_no_api_key');
    assert.equal(posthogLookupCalls, 0);
    assert.equal(failedLinearPacket.linear.status, 'unknown');
    assert.equal(failedLinearPacket.triage.action, 'linear_check_failed');
    assert.equal(failedLinearPacket.triage.needsNewTicket, false);
    assert.equal(fs.statSync(stateDir).mode & 0o777, 0o700);
    assert.equal(fs.statSync(path.join(stateDir, 'state.json')).mode & 0o777, 0o600);
    assert.equal(fs.statSync(failedLinearPacket.rawLogPath).mode & 0o777, 0o600);

    linearMode = 'ok';
    linearNodes = [
      {
        id: 'issue_meat_264',
        identifier: 'MEAT-264',
        title: 'Automate TestFlight crash ingestion',
        url: 'https://linear.app/example/issue/MEAT-264',
        description: 'Mentions 0xdead10cc without the exact fingerprint string',
        state: { name: 'In Progress', type: 'started' },
      },
    ];
    const posthogCallsBeforeReplay = posthogCalls;
    const replayClaimed = await cmdIngest('sub_ing_1', { stateDir, env });
    assert.equal(posthogCalls, posthogCallsBeforeReplay, 'Replay must not re-post to PostHog');
    assert.equal(replayClaimed.alreadyIngested, true);
    assert.equal(replayClaimed.linear.status, 'ok');
    assert.deepEqual(replayClaimed.linear.activeTickets, []);
    assert.equal(replayClaimed.triage.action, 'create_ticket');
    assert.equal(replayClaimed.triage.needsNewTicket, true);

    linearNodes = [
      {
        id: 'issue_meat_301',
        identifier: 'MEAT-301',
        title: 'Fix RUNNINGBOARD 0xdead10cc',
        url: 'https://linear.app/example/issue/MEAT-301',
        description: `Fingerprint: ${replayClaimed.fingerprint}`,
        state: { name: 'Todo', type: 'unstarted' },
      },
    ];
    const replayActiveDup = await cmdIngest('sub_ing_1', { stateDir, env });
    assert.equal(posthogCalls, posthogCallsBeforeReplay);
    assert.equal(replayActiveDup.linear.activeTickets.length, 1);
    assert.equal(replayActiveDup.linear.activeTickets[0].identifier, 'MEAT-301');
    assert.equal(replayActiveDup.triage.action, 'comment_existing');
    assert.equal(replayActiveDup.triage.needsNewTicket, false);

    await assert.rejects(() => cmdRecordTicket('sub_unknown', 'MEAT-301', { stateDir, env }), /Unknown submission/);
    const rec1 = await cmdRecordTicket('sub_ing_1', 'MEAT-301', {
      posthogIssueId: 'ph_issue_42',
      runId: 'run_abc',
      stateDir,
      env,
    });
    const rec2 = await cmdRecordTicket('sub_ing_1', 'MEAT-301', {
      posthogIssueId: 'ph_issue_42',
      runId: 'run_abc',
      stateDir,
      env,
    });
    assert.deepEqual(rec1, rec2);
    assert.equal(rec1.coveredBuild, '27');

    linearNodes = [];
    const replayAfterRecord = await cmdIngest('sub_ing_1', { stateDir, env });
    assert.equal(posthogCalls, posthogCallsBeforeReplay);
    assert.equal(replayAfterRecord.alreadyIngested, true);
    assert.equal(replayAfterRecord.recorded.linearTicketId, 'MEAT-301');
    assert.equal(replayAfterRecord.recorded.posthogIssueId, 'ph_issue_42');
    assert.equal(replayAfterRecord.recorded.runId, 'run_abc');
    assert.equal(replayAfterRecord.recorded.coveredBuild, '27');
    assert.equal(replayAfterRecord.triage.needsNewTicket, false);

    const envWithPhKey = makeTestEnv(server.baseUrl, { POSTHOG_CLI_API_KEY: 'phx_synth_key' });
    const sameBuildPacket = await cmdIngest('sub_ing_2', { stateDir, env: envWithPhKey });
    assert.equal(posthogLookupCalls, 1, 'Unresolved lookup must not retry or poll');
    assert.equal(sameBuildPacket.posthog.lookupStatus, 'not_found_yet');
    assert.equal(sameBuildPacket.triage.action, 'resolved_build');
    assert.equal(sameBuildPacket.triage.needsNewTicket, false);

    posthogFingerprints.set(toPostHogStoredFingerprint(replayClaimed.fingerprint), {
      id: 'fp_row_99',
      fingerprint: toPostHogStoredFingerprint(replayClaimed.fingerprint),
      issue_id: 'ph_issue_99',
      created_at: '2026-12-31T08:00:00.000Z',
    });
    const newerBuildPacket = await cmdIngest('sub_ing_3', { stateDir, env: envWithPhKey });
    assert.equal(newerBuildPacket.posthog.lookupStatus, 'resolved');
    assert.equal(newerBuildPacket.posthog.issueId, 'ph_issue_42');
    assert.equal(newerBuildPacket.triage.action, 'create_ticket');
    assert.equal(newerBuildPacket.triage.needsNewTicket, true);
    assert.equal(newerBuildPacket.triage.isRegression, true);
  } finally {
    await server.close();
    fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
  }
});

test('PostHog fingerprint resolve maps both short and >64-byte SHA-512 fingerprints to issue links', async () => {
  const seenParams = [];
  const fingerprints = new Map();
  const shortLog = makeRunningboardTextCrash();
  const longLog = makeSwiftCrash({
    topSymbol: 'InboxStore.applyDelta(_:)',
    secondSymbol: 'SyncCoordinator.handlePush(_:)',
  });
  const shortFp = buildFingerprint(parseAppleCrashLog(shortLog));
  const longFp = buildFingerprint(parseAppleCrashLog(longLog));
  assert.ok(Buffer.byteLength(shortFp, 'utf8') <= 64);
  assert.ok(Buffer.byteLength(longFp, 'utf8') > 64);

  const shortStored = toPostHogStoredFingerprint(shortFp);
  const longStored = toPostHogStoredFingerprint(longFp);
  assert.equal(shortStored, shortFp);
  assert.equal(longStored, crypto.createHash('sha512').update(longFp, 'utf8').digest('hex'));

  fingerprints.set(shortStored, {
    id: 'fp_short_1',
    fingerprint: shortStored,
    issue_id: 'issue-uuid-short',
    created_at: '2026-12-30T12:00:00Z',
  });
  fingerprints.set(longStored, {
    id: 'fp_long_1',
    fingerprint: longStored,
    issue_id: 'issue-uuid-long',
    created_at: '2026-12-30T12:01:00Z',
  });

  const logs = { sub_ph_short: shortLog, sub_ph_long: longLog };
  const server = await startMockServer((req) => {
    const subMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)$/);
    if (subMatch && logs[subMatch[1]]) {
      return {
        body: {
          data: {
            id: subMatch[1],
            type: 'betaFeedbackCrashSubmissions',
            attributes: { createdDate: '2026-12-30T12:00:00Z' },
          },
        },
      };
    }
    const logMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)\/crashLog$/);
    if (logMatch && logs[logMatch[1]]) {
      return { body: { data: { attributes: { logText: logs[logMatch[1]] } } } };
    }
    if (req.path === '/posthog/i/v0/e/' && req.method === 'POST') {
      return { status: 200, body: { status: 1 } };
    }
    if (
      req.path === '/posthog/api/projects/836202/error_tracking/fingerprints/resolve/' &&
      req.method === 'GET'
    ) {
      const fp = req.searchParams.get('fingerprint');
      seenParams.push(fp);
      const record = fingerprints.get(fp);
      return record ? { status: 200, body: record } : { status: 404, body: { detail: 'Not found' } };
    }
    if (req.path === '/linear/graphql' && req.method === 'POST') {
      return { status: 200, body: { data: { issues: { nodes: [] } } } };
    }
    return { status: 404, body: {} };
  });

  const stateDir = makeTempStateDir();
  try {
    const env = makeTestEnv(server.baseUrl, { POSTHOG_CLI_API_KEY: 'phx_synth_key' });
    const shortPacket = await cmdIngest('sub_ph_short', { stateDir, env });
    assert.equal(shortPacket.posthog.lookupStatus, 'resolved');
    assert.equal(shortPacket.posthog.issueId, 'issue-uuid-short');
    assert.equal(
      shortPacket.posthog.issueUrl,
      `${server.baseUrl}/posthog/project/836202/error_tracking/issue-uuid-short`,
    );

    const longPacket = await cmdIngest('sub_ph_long', { stateDir, env });
    assert.equal(longPacket.posthog.lookupStatus, 'resolved');
    assert.equal(longPacket.posthog.issueId, 'issue-uuid-long');
    assert.equal(
      longPacket.posthog.issueUrl,
      `${server.baseUrl}/posthog/project/836202/error_tracking/issue-uuid-long`,
    );
    assert.deepEqual(seenParams, [shortStored, longStored]);
  } finally {
    await server.close();
    fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
  }
});

test('Linear dedupe rejects prefix substrings and ignores Duplicate-state closed tickets', async () => {
  const shortFp = 'ios-crash:MeatboxiOS:EXC_BREAKPOINT (SIGTRAP):closure #1 in A.load()';
  const longFp = `${shortFp} > B.refresh()`;

  assert.equal(descriptionContainsExactFingerprint(`Fingerprint: ${longFp}`, shortFp), false);
  assert.equal(descriptionContainsExactFingerprint(`Fingerprint: \`${longFp}\``, shortFp), false);
  assert.equal(descriptionContainsExactFingerprint(`Fingerprint: ${shortFp}`, shortFp), true);
  assert.equal(descriptionContainsExactFingerprint(`Fingerprint: \`${shortFp}\``, shortFp), true);
  assert.equal(descriptionContainsExactFingerprint(`| Fingerprint | ${shortFp} |`, shortFp), true);
  assert.equal(descriptionContainsExactFingerprint(`Fingerprint: ${longFp}`, longFp), true);

  const shortCrashLog = [
    'Incident Identifier: 11111111-1111-1111-1111-111111111111',
    'Hardware Model:      iPhone19,4',
    'Process:             MeatboxiOS [100]',
    'Identifier:          app.meatbox.ios',
    'Version:             0.2.1 (27)',
    'Date/Time:           2026-12-30 01:10:05.0000 -0500',
    'OS Version:          iPhone OS 27.3.1 (24C101)',
    'Report Version:      104',
    '',
    'Exception Type:  EXC_BREAKPOINT (SIGTRAP)',
    'Termination Reason: SIGNAL 5 Trace/BPT trap: 5',
    'Triggered by Thread:  0',
    '',
    'Thread 0 Crashed:',
    '0   MeatboxiOS                    \t0x0000000104a01048 closure #1 in A.load() + 12 (A.swift:10)',
  ].join('\n');

  let linearQuerySeen = '';
  let linearNodes = [
    {
      id: 'issue_prefix',
      identifier: 'MEAT-901',
      title: 'Longer stack crash',
      url: 'https://linear.app/example/issue/MEAT-901',
      description: `Fingerprint: ${longFp}`,
      state: { name: 'In Progress', type: 'started' },
    },
    {
      id: 'issue_dup_state',
      identifier: 'MEAT-902',
      title: 'Closed duplicate ticket',
      url: 'https://linear.app/example/issue/MEAT-902',
      description: `Fingerprint: ${shortFp}`,
      state: { name: 'Duplicate', type: 'duplicate' },
    },
  ];

  const server = await startMockServer((req) => {
    if (req.path === '/asc/v1/betaFeedbackCrashSubmissions/sub_prefix') {
      return {
        body: {
          data: {
            id: 'sub_prefix',
            type: 'betaFeedbackCrashSubmissions',
            attributes: { createdDate: '2026-12-30T12:00:00Z' },
          },
        },
      };
    }
    if (req.path === '/asc/v1/betaFeedbackCrashSubmissions/sub_prefix/crashLog') {
      return { body: { data: { attributes: { logText: shortCrashLog } } } };
    }
    if (req.path === '/posthog/i/v0/e/' && req.method === 'POST') {
      return { status: 200, body: { status: 1 } };
    }
    if (req.path === '/linear/graphql' && req.method === 'POST') {
      linearQuerySeen = req.body.query;
      return { status: 200, body: { data: { issues: { nodes: linearNodes } } } };
    }
    return { status: 404, body: {} };
  });

  const stateDir = makeTempStateDir();
  try {
    const env = makeTestEnv(server.baseUrl);
    const pkt = await cmdIngest('sub_prefix', { stateDir, env });
    assert.equal(pkt.fingerprint, shortFp);
    assert.match(linearQuerySeen, /nin:\s*\["canceled",\s*"duplicate"\]/);
    assert.deepEqual(pkt.linear.activeTickets, []);
    assert.equal(pkt.triage.action, 'create_ticket');
    assert.equal(pkt.triage.needsNewTicket, true);

    linearNodes = [
      {
        id: 'issue_exact',
        identifier: 'MEAT-909',
        title: 'Exact stack match',
        url: 'https://linear.app/example/issue/MEAT-909',
        description: `Fingerprint: \`${shortFp}\``,
        state: { name: 'Todo', type: 'unstarted' },
      },
    ];
    const exactPkt = await cmdIngest('sub_prefix', { stateDir, env });
    assert.equal(exactPkt.linear.activeTickets.length, 1);
    assert.equal(exactPkt.linear.activeTickets[0].identifier, 'MEAT-909');
    assert.equal(exactPkt.triage.action, 'comment_existing');
  } finally {
    await server.close();
    fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
  }
});

test('pre-fix builds observed while active or uploaded before completedAt do not trigger false regressions', async () => {
  const submissions = {
    sub_b27: {
      createdDate: '2026-12-28T10:00:00Z',
      uploadedDate: '2026-12-27T12:00:00Z',
      logText: makeRunningboardTextCrash({
        versionLine: '0.2.1 (27)',
        dateTime: '2026-12-28 09:00:00.0000 -0500',
        incidentId: '10000000-0000-0000-0000-000000000027',
      }),
    },
    sub_b28_active: {
      createdDate: '2026-12-29T10:00:00Z',
      uploadedDate: '2026-12-28T12:00:00Z',
      logText: makeRunningboardTextCrash({
        versionLine: '0.2.1 (28)',
        dateTime: '2026-12-29 09:00:00.0000 -0500',
        incidentId: '10000000-0000-0000-0000-000000000028',
      }),
    },
    sub_b28_post: {
      createdDate: '2026-12-31T08:00:00Z',
      uploadedDate: '2026-12-28T12:00:00Z',
      logText: makeRunningboardTextCrash({
        versionLine: '0.2.1 (28)',
        dateTime: '2026-12-31 07:00:00.0000 -0500',
        incidentId: '10000000-0000-0000-0000-000000000128',
      }),
    },
    sub_b29_prefix: {
      createdDate: '2026-12-31T09:00:00Z',
      uploadedDate: '2026-12-30T10:00:00Z',
      logText: makeRunningboardTextCrash({
        versionLine: '0.2.1 (29)',
        dateTime: '2026-12-31 08:30:00.0000 -0500',
        incidentId: '10000000-0000-0000-0000-000000000029',
      }),
    },
    sub_b30_postfix: {
      createdDate: '2026-12-31T14:00:00Z',
      uploadedDate: '2026-12-31T10:00:00Z',
      logText: makeRunningboardTextCrash({
        versionLine: '0.2.2 (30)',
        dateTime: '2026-12-31 13:00:00.0000 -0500',
        incidentId: '10000000-0000-0000-0000-000000000030',
      }),
    },
  };
  let linearNodes = [];

  const server = await startMockServer((req) => {
    const subMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)$/);
    if (subMatch && submissions[subMatch[1]]) {
      const id = subMatch[1];
      const sub = submissions[id];
      return {
        body: {
          data: {
            id,
            type: 'betaFeedbackCrashSubmissions',
            attributes: { createdDate: sub.createdDate },
            relationships: { build: { data: { type: 'builds', id: `build_${id}` } } },
          },
          included: [
            {
              id: `build_${id}`,
              type: 'builds',
              attributes: { uploadedDate: sub.uploadedDate },
            },
          ],
        },
      };
    }
    const logMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)\/crashLog$/);
    if (logMatch && submissions[logMatch[1]]) {
      return { body: { data: { attributes: { logText: submissions[logMatch[1]].logText } } } };
    }
    if (req.path === '/posthog/i/v0/e/' && req.method === 'POST') {
      return { status: 200, body: { status: 1 } };
    }
    if (req.path === '/linear/graphql' && req.method === 'POST') {
      return { status: 200, body: { data: { issues: { nodes: linearNodes } } } };
    }
    return { status: 404, body: {} };
  });

  const stateDir = makeTempStateDir();
  try {
    const env = makeTestEnv(server.baseUrl);
    const p1 = await cmdIngest('sub_b27', { stateDir, env });
    assert.equal(p1.triage.action, 'create_ticket');
    await cmdRecordTicket('sub_b27', 'MEAT-903', { stateDir, env });

    linearNodes = [
      {
        id: 'issue_903',
        identifier: 'MEAT-903',
        title: 'Fix 0xdead10cc',
        url: 'https://linear.app/example/issue/MEAT-903',
        description: `Fingerprint: ${p1.fingerprint}`,
        state: { name: 'In Progress', type: 'started' },
      },
    ];
    const p2 = await cmdIngest('sub_b28_active', { stateDir, env });
    assert.equal(p2.triage.action, 'comment_existing');
    assert.equal(p2.recorded.coveredBuild, '28');

    linearNodes = [];
    const p3 = await cmdIngest('sub_b28_post', { stateDir, env });
    assert.equal(p3.triage.action, 'resolved_build');
    assert.equal(p3.triage.isRegression, false);
    assert.equal(p3.triage.needsNewTicket, false);

    linearNodes = [
      {
        id: 'issue_903',
        identifier: 'MEAT-903',
        title: 'Fix 0xdead10cc',
        url: 'https://linear.app/example/issue/MEAT-903',
        description: `Fingerprint: ${p1.fingerprint}`,
        completedAt: '2026-12-30T15:00:00Z',
        state: { name: 'Done', type: 'completed' },
      },
    ];
    const p4 = await cmdIngest('sub_b29_prefix', { stateDir, env });
    assert.equal(p4.triage.action, 'resolved_build');
    assert.equal(p4.triage.isRegression, false);
    assert.equal(p4.triage.needsNewTicket, false);
    assert.equal(p4.recorded.coveredBuild, '29');

    const p5 = await cmdIngest('sub_b30_postfix', { stateDir, env });
    assert.equal(p5.triage.action, 'create_ticket');
    assert.equal(p5.triage.isRegression, true);
    assert.equal(p5.triage.needsNewTicket, true);
  } finally {
    await server.close();
    fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
  }
});

test('interrupted session before record-ticket converges cleanly without repeating sweep comments or reopening resolved build', async () => {
  const log = makeRunningboardTextCrash({
    versionLine: '0.2.1 (27)',
    dateTime: '2026-12-29 22:00:00.0000 -0500',
  });
  let linearNodes = [];

  const server = await startMockServer((req) => {
    if (req.path === '/asc/v1/apps/999001/betaFeedbackCrashSubmissions') {
      return {
        body: {
          data: [{ id: 's1', attributes: { createdDate: '2026-12-30T01:00:00Z' } }],
          links: {},
        },
      };
    }
    if (req.path === '/asc/v1/betaFeedbackCrashSubmissions/s1') {
      return {
        body: {
          data: {
            id: 's1',
            type: 'betaFeedbackCrashSubmissions',
            attributes: { createdDate: '2026-12-30T01:00:00Z' },
          },
        },
      };
    }
    if (req.path === '/asc/v1/betaFeedbackCrashSubmissions/s1/crashLog') {
      return { body: { data: { attributes: { logText: log } } } };
    }
    if (req.path === '/posthog/i/v0/e/' && req.method === 'POST') {
      return { status: 200, body: { status: 1 } };
    }
    if (req.path === '/linear/graphql' && req.method === 'POST') {
      return { status: 200, body: { data: { issues: { nodes: linearNodes } } } };
    }
    return { status: 404, body: {} };
  });

  const stateDir = makeTempStateDir();
  try {
    const env = makeTestEnv(server.baseUrl);
    const first = await cmdIngest('s1', { stateDir, env });
    assert.equal(first.triage.action, 'create_ticket');

    linearNodes = [
      {
        id: 'issue_905',
        identifier: 'MEAT-905',
        title: 'Fix 0xdead10cc',
        url: 'https://linear.app/example/issue/MEAT-905',
        description: `Fingerprint: ${first.fingerprint}`,
        state: { name: 'In Progress', type: 'started' },
      },
    ];
    const day1Sweep = await cmdSweep({ appId: '999001', stateDir, env });
    assert.equal(day1Sweep.result.unrecordedFingerprints.length, 1);
    const day1Replay = await cmdIngest(day1Sweep.result.unrecordedFingerprints[0].firstSubmissionId, {
      stateDir,
      env,
    });
    assert.equal(day1Replay.triage.action, 'comment_existing');
    assert.equal(day1Replay.recorded.linearTicketId, 'MEAT-905');
    assert.equal(day1Replay.recorded.coveredBuild, '27');

    const day2Sweep = await cmdSweep({ appId: '999001', stateDir, env });
    assert.equal(day2Sweep.result.unrecordedFingerprints.length, 0);

    linearNodes = [
      {
        id: 'issue_905',
        identifier: 'MEAT-905',
        title: 'Fix 0xdead10cc',
        url: 'https://linear.app/example/issue/MEAT-905',
        description: `Fingerprint: ${first.fingerprint}`,
        completedAt: '2026-12-30T15:00:00Z',
        state: { name: 'Done', type: 'completed' },
      },
    ];
    const postResolveSweep = await cmdSweep({ appId: '999001', stateDir, env });
    assert.equal(postResolveSweep.result.unrecordedFingerprints.length, 0);
    const postResolveReplay = await cmdIngest('s1', { stateDir, env });
    assert.equal(postResolveReplay.triage.action, 'already_ticketed');
    assert.equal(postResolveReplay.triage.needsNewTicket, false);
  } finally {
    await server.close();
    fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
  }
});

test('sweep surfaces claimed-but-unrecorded regressions and Linear-failed regressions for resume', async () => {
  const submissions = {
    b27: {
      createdDate: '2026-12-28T10:00:00Z',
      uploadedDate: '2026-12-27T12:00:00Z',
      logText: makeRunningboardTextCrash({
        versionLine: '0.2.1 (27)',
        dateTime: '2026-12-28 09:00:00.0000 -0500',
        incidentId: '50000000-0000-0000-0000-000000000027',
      }),
    },
    b29: {
      createdDate: '2026-12-31T12:00:00Z',
      uploadedDate: '2026-12-31T10:00:00Z',
      logText: makeRunningboardTextCrash({
        versionLine: '0.2.2 (29)',
        dateTime: '2026-12-31 11:00:00.0000 -0500',
        incidentId: '50000000-0000-0000-0000-000000000029',
      }),
    },
    b30: {
      createdDate: '2026-12-31T14:00:00Z',
      uploadedDate: '2026-12-31T13:00:00Z',
      logText: makeRunningboardTextCrash({
        versionLine: '0.2.2 (30)',
        dateTime: '2026-12-31 13:30:00.0000 -0500',
        incidentId: '50000000-0000-0000-0000-000000000030',
      }),
    },
  };

  let listedIds = ['b27', 'b29'];
  let linearDown = false;
  let linearNodes = [];

  const server = await startMockServer((req) => {
    if (req.path === '/asc/v1/apps/999004/betaFeedbackCrashSubmissions') {
      return {
        body: {
          data: listedIds.map((id) => ({
            id,
            attributes: { createdDate: submissions[id].createdDate },
          })),
          links: {},
        },
      };
    }
    const subMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)$/);
    if (subMatch && submissions[subMatch[1]]) {
      const id = subMatch[1];
      return {
        body: {
          data: {
            id,
            type: 'betaFeedbackCrashSubmissions',
            attributes: { createdDate: submissions[id].createdDate },
            relationships: { build: { data: { type: 'builds', id: `build_${id}` } } },
          },
          included: [
            {
              id: `build_${id}`,
              type: 'builds',
              attributes: { uploadedDate: submissions[id].uploadedDate },
            },
          ],
        },
      };
    }
    const logMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)\/crashLog$/);
    if (logMatch && submissions[logMatch[1]]) {
      return { body: { data: { attributes: { logText: submissions[logMatch[1]].logText } } } };
    }
    if (req.path === '/posthog/i/v0/e/' && req.method === 'POST') {
      return { status: 200, body: { status: 1 } };
    }
    if (req.path === '/linear/graphql' && req.method === 'POST') {
      if (linearDown) {
        return { status: 503, body: { error: 'linear unavailable' } };
      }
      return { status: 200, body: { data: { issues: { nodes: linearNodes } } } };
    }
    return { status: 404, body: {} };
  });

  const env = makeTestEnv(server.baseUrl);
  const stateDirClaimed = makeTempStateDir();
  const stateDirLinearDown = makeTempStateDir();
  try {
    const first = await cmdIngest('b27', { stateDir: stateDirClaimed, env });
    assert.equal(first.triage.action, 'create_ticket');
    await cmdRecordTicket('b27', 'MEAT-903', { stateDir: stateDirClaimed, env });

    linearNodes = [
      {
        id: 'issue_903',
        identifier: 'MEAT-903',
        title: 'Fix 0xdead10cc',
        url: 'https://linear.app/example/issue/MEAT-903',
        description: `Fingerprint: ${first.fingerprint}`,
        completedAt: '2026-12-30T15:00:00Z',
        state: { name: 'Done', type: 'completed' },
      },
    ];

    const regClaim = await cmdIngest('b29', { stateDir: stateDirClaimed, env });
    assert.equal(regClaim.triage.action, 'create_ticket');
    assert.equal(regClaim.triage.isRegression, true);
    assert.equal(regClaim.triage.needsNewTicket, true);

    const sweepClaimed = await cmdSweep({ appId: '999004', stateDir: stateDirClaimed, env });
    assert.equal(sweepClaimed.result.ingested.length, 0);
    assert.equal(sweepClaimed.result.unrecordedFingerprints.length, 1);
    const entry = sweepClaimed.result.unrecordedFingerprints[0];
    assert.equal(entry.isRegression, true);
    assert.equal(entry.replaySubmissionId, 'b29');
    assert.equal(entry.regressionClaimedBy, 'b29');
    assert.ok(entry.regressionClaimedAt);
    assert.equal(entry.linearTicketId, 'MEAT-903');

    const replayClaimed = await cmdIngest(entry.replaySubmissionId, {
      stateDir: stateDirClaimed,
      env,
    });
    assert.equal(replayClaimed.alreadyIngested, true);
    assert.equal(replayClaimed.triage.action, 'triage_in_progress');
    assert.equal(replayClaimed.triage.needsNewTicket, false);
    assert.equal(replayClaimed.triage.isRegression, true);
    assert.equal(replayClaimed.triage.claimedBy, 'b29');
    assert.equal(replayClaimed.recorded.linearTicketId, 'MEAT-903');

    const laterBuild = await cmdIngest('b30', { stateDir: stateDirClaimed, env });
    assert.equal(laterBuild.triage.action, 'triage_in_progress');
    assert.equal(laterBuild.triage.isRegression, true);
    assert.equal(laterBuild.triage.claimedBy, 'b29');

    await cmdRecordTicket('b29', 'MEAT-920', { stateDir: stateDirClaimed, env });
    const sweepAfterRecord = await cmdSweep({ appId: '999004', stateDir: stateDirClaimed, env });
    assert.equal(sweepAfterRecord.result.unrecordedFingerprints.length, 0);

    linearNodes = [];
    const first2 = await cmdIngest('b27', { stateDir: stateDirLinearDown, env });
    await cmdRecordTicket('b27', 'MEAT-903', { stateDir: stateDirLinearDown, env });
    linearNodes = [
      {
        id: 'issue_903',
        identifier: 'MEAT-903',
        title: 'Fix 0xdead10cc',
        url: 'https://linear.app/example/issue/MEAT-903',
        description: `Fingerprint: ${first2.fingerprint}`,
        completedAt: '2026-12-30T15:00:00Z',
        state: { name: 'Done', type: 'completed' },
      },
    ];

    linearDown = true;
    const failedReg = await cmdIngest('b29', { stateDir: stateDirLinearDown, env });
    assert.equal(failedReg.triage.action, 'linear_check_failed');
    assert.equal(failedReg.triage.needsNewTicket, false);
    assert.equal(failedReg.recorded.linearTicketId, 'MEAT-903');

    linearDown = false;
    const sweepAfterRecovery = await cmdSweep({
      appId: '999004',
      stateDir: stateDirLinearDown,
      env,
    });
    assert.equal(sweepAfterRecovery.result.ingested.length, 0);
    assert.equal(sweepAfterRecovery.result.unrecordedFingerprints.length, 1);
    const pendingEntry = sweepAfterRecovery.result.unrecordedFingerprints[0];
    assert.equal(pendingEntry.isRegression, true);
    assert.equal(pendingEntry.replaySubmissionId, 'b29');
    assert.equal(pendingEntry.pendingRegressionSubmissionId, 'b29');
    assert.equal(pendingEntry.regressionClaimedBy, null);

    const retriedReg = await cmdIngest(pendingEntry.replaySubmissionId, {
      stateDir: stateDirLinearDown,
      env,
    });
    assert.equal(retriedReg.alreadyIngested, true);
    assert.equal(retriedReg.triage.action, 'create_ticket');
    assert.equal(retriedReg.triage.needsNewTicket, true);
    assert.equal(retriedReg.triage.isRegression, true);

    await cmdRecordTicket('b29', 'MEAT-921', { stateDir: stateDirLinearDown, env });
    const finalSweep = await cmdSweep({ appId: '999004', stateDir: stateDirLinearDown, env });
    assert.equal(finalSweep.result.unrecordedFingerprints.length, 0);
  } finally {
    await server.close();
    fs.rmSync(path.dirname(stateDirClaimed), { recursive: true, force: true });
    fs.rmSync(path.dirname(stateDirLinearDown), { recursive: true, force: true });
  }
});

test('connection failures exit non-zero and identify the failed ASC or PostHog call', async () => {
  const closedServer = http.createServer();
  await new Promise((resolve) => closedServer.listen(0, '127.0.0.1', resolve));
  const { port: closedPort } = closedServer.address();
  await new Promise((resolve) => closedServer.close(resolve));

  const runCliSubprocess = (args, envOverrides) =>
    new Promise((resolve) => {
      const child = spawn(process.execPath, [SCRIPT_PATH, ...args], {
        env: { ...process.env, ...envOverrides },
      });
      let stderr = '';
      child.stderr.on('data', (d) => {
        stderr += d.toString();
      });
      child.on('close', (code) => resolve({ code, stderr }));
    });

  const ascDownEnv = makeTestEnv(`http://127.0.0.1:${closedPort}`);
  const ascRes = await runCliSubprocess(['fetch', 'sub_conn_err'], ascDownEnv);
  assert.notEqual(ascRes.code, 0);
  assert.match(ascRes.stderr, /ASC GET \/asc\/v1\/betaFeedbackCrashSubmissions\/sub_conn_err/);

  const ascOnlyServer = await startMockServer((req) => {
    if (req.path === '/asc/v1/betaFeedbackCrashSubmissions/sub_ph_down') {
      return {
        body: {
          data: {
            id: 'sub_ph_down',
            type: 'betaFeedbackCrashSubmissions',
            attributes: { createdDate: '2026-12-30T12:00:00Z' },
          },
        },
      };
    }
    if (req.path === '/asc/v1/betaFeedbackCrashSubmissions/sub_ph_down/crashLog') {
      return { body: { data: { attributes: { logText: makeRunningboardTextCrash() } } } };
    }
    return { status: 404, body: {} };
  });

  const stateDir = makeTempStateDir();
  try {
    const phDownEnv = makeTestEnv(ascOnlyServer.baseUrl, {
      POSTHOG_CAPTURE_URL: `http://127.0.0.1:${closedPort}/posthog/i/v0/e/`,
    });
    const phRes = await runCliSubprocess(['ingest', 'sub_ph_down', '--state-dir', stateDir], phDownEnv);
    assert.notEqual(phRes.code, 0);
    assert.match(phRes.stderr, /PostHog capture POST \/posthog\/i\/v0\/e\//);
  } finally {
    await ascOnlyServer.close();
    fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
  }
});

test('parallel ingests of the same new fingerprint preserve both records and claim triage once', async () => {
  const submissions = {
    sub_par_1: makeRunningboardTextCrash({ incidentId: 'aaaa1111-2222-3333-4444-555555555555' }),
    sub_par_2: makeRunningboardTextCrash({ incidentId: 'bbbb1111-2222-3333-4444-555555555555' }),
  };

  const server = await startMockServer(async (req) => {
    const subMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)$/);
    if (subMatch && submissions[subMatch[1]]) {
      return {
        body: {
          data: {
            id: subMatch[1],
            type: 'betaFeedbackCrashSubmissions',
            attributes: { createdDate: '2026-12-30T11:35:56.887Z' },
          },
        },
      };
    }
    const logMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)\/crashLog$/);
    if (logMatch && submissions[logMatch[1]]) {
      return {
        body: { data: { attributes: { logText: submissions[logMatch[1]] } } },
      };
    }
    if (req.path === '/posthog/i/v0/e/' && req.method === 'POST') {
      return { status: 200, body: { status: 1 } };
    }
    if (req.path === '/linear/graphql' && req.method === 'POST') {
      return { status: 200, body: { data: { issues: { nodes: [] } } } };
    }
    return { status: 404, body: {} };
  });

  const stateDir = makeTempStateDir();
  const childEnv = { ...process.env, ...makeTestEnv(server.baseUrl) };

  try {
    const [res1, res2] = await Promise.all([
      execFileAsync(process.execPath, [SCRIPT_PATH, 'ingest', 'sub_par_1', '--state-dir', stateDir], {
        env: childEnv,
      }),
      execFileAsync(process.execPath, [SCRIPT_PATH, 'ingest', 'sub_par_2', '--state-dir', stateDir], {
        env: childEnv,
      }),
    ]);

    const p1 = JSON.parse(res1.stdout);
    const p2 = JSON.parse(res2.stdout);
    const claimedCount = [p1, p2].filter((p) => p.triage.needsNewTicket).length;
    assert.equal(claimedCount, 1, 'Exactly one parallel ingest may signal new-ticket triage');
    const deferred = [p1, p2].find((p) => !p.triage.needsNewTicket);
    assert.equal(deferred.triage.action, 'triage_in_progress');

    const saved = JSON.parse(fs.readFileSync(path.join(stateDir, 'state.json'), 'utf8'));
    assert.ok(saved.submissions.sub_par_1);
    assert.ok(saved.submissions.sub_par_2);
    assert.equal(saved.fingerprints[p1.fingerprint].submissionIds.length, 2);
    assert.ok(fs.existsSync(saved.submissions.sub_par_1.rawLogPath));
    assert.ok(fs.existsSync(saved.submissions.sub_par_2.rawLogPath));
  } finally {
    await server.close();
    fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
  }
});

test('parallel webhook ingests and sweep claim each new fingerprint at most once', async () => {
  const logs = {
    r28a: makeRunningboardTextCrash({ incidentId: '1111aaaa-2222-3333-4444-555555555555' }),
    r28b: makeRunningboardTextCrash({ incidentId: '2222aaaa-2222-3333-4444-555555555555' }),
    p1: makeSwiftCrash({
      incidentId: '3333aaaa-2222-3333-4444-555555555555',
      topSymbol: 'AlphaViewModel.load()',
    }),
    p2: makeSwiftCrash({
      incidentId: '4444aaaa-2222-3333-4444-555555555555',
      topSymbol: 'BetaViewModel.load()',
    }),
  };

  const server = await startMockServer(async (req) => {
    if (req.path === '/asc/v1/apps/999002/betaFeedbackCrashSubmissions') {
      return {
        body: {
          data: [
            { id: 'r28a', attributes: { createdDate: '2026-12-30T10:00:00Z' } },
            { id: 'r28b', attributes: { createdDate: '2026-12-30T10:01:00Z' } },
            { id: 'p1', attributes: { createdDate: '2026-12-30T10:02:00Z' } },
            { id: 'p2', attributes: { createdDate: '2026-12-30T10:03:00Z' } },
          ],
          links: {},
        },
      };
    }
    const subMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)$/);
    if (subMatch && logs[subMatch[1]]) {
      return {
        body: {
          data: {
            id: subMatch[1],
            type: 'betaFeedbackCrashSubmissions',
            attributes: { createdDate: '2026-12-30T10:00:00Z' },
          },
        },
      };
    }
    const logMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)\/crashLog$/);
    if (logMatch && logs[logMatch[1]]) {
      return { body: { data: { attributes: { logText: logs[logMatch[1]] } } } };
    }
    if (req.path === '/posthog/i/v0/e/' && req.method === 'POST') {
      return { status: 200, body: { status: 1 } };
    }
    if (req.path === '/linear/graphql' && req.method === 'POST') {
      return { status: 200, body: { data: { issues: { nodes: [] } } } };
    }
    return { status: 404, body: {} };
  });

  const childEnv = { ...process.env, ...makeTestEnv(server.baseUrl) };
  try {
    for (let round = 0; round < 3; round += 1) {
      const stateDir = makeTempStateDir();
      try {
        const [ingA, ingB, sweepRes] = await Promise.all([
          execFileAsync(process.execPath, [SCRIPT_PATH, 'ingest', 'r28a', '--state-dir', stateDir], {
            env: childEnv,
          }),
          execFileAsync(process.execPath, [SCRIPT_PATH, 'ingest', 'r28b', '--state-dir', stateDir], {
            env: childEnv,
          }),
          execFileAsync(
            process.execPath,
            [SCRIPT_PATH, 'sweep', '--app-id', '999002', '--state-dir', stateDir],
            { env: childEnv },
          ),
        ]);

        const pktA = JSON.parse(ingA.stdout);
        const pktB = JSON.parse(ingB.stdout);
        const sweepOut = JSON.parse(sweepRes.stdout);

        for (const pkt of sweepOut.ingested) {
          assert.equal(pkt.alreadyIngested, false, 'sweep.ingested must not include replays');
        }

        const allPackets = [pktA, pktB, ...sweepOut.ingested];
        const claimsByFp = new Map();
        for (const pkt of allPackets) {
          if (pkt.triage.needsNewTicket) {
            claimsByFp.set(pkt.fingerprint, (claimsByFp.get(pkt.fingerprint) || 0) + 1);
          }
        }
        assert.equal(
          claimsByFp.get('ios-crash:MeatboxiOS:termination:RUNNINGBOARD 0xdead10cc'),
          1,
          'RUNNINGBOARD 0xdead10cc must be claimed exactly once across parallel ingests and sweep',
        );
        for (const [fp, count] of claimsByFp.entries()) {
          assert.equal(count, 1, `Fingerprint ${fp} must be claimed at most once`);
        }

        const saved = JSON.parse(fs.readFileSync(path.join(stateDir, 'state.json'), 'utf8'));
        assert.deepEqual(Object.keys(saved.submissions).sort(), ['p1', 'p2', 'r28a', 'r28b']);
      } finally {
        fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
      }
    }
  } finally {
    await server.close();
  }
});

test('overlapping and subsequent replays of an already-claimed fingerprint return triage_in_progress with full packet', async () => {
  const logs = {
    r1: makeRunningboardTextCrash({
      versionLine: '0.2.1 (27)',
      incidentId: '1111bbbb-2222-3333-4444-555555555555',
    }),
    p1: makeSwiftCrash({
      incidentId: '2222bbbb-2222-3333-4444-555555555555',
      topSymbol: 'GammaViewModel.load()',
    }),
    r2: makeRunningboardTextCrash({
      versionLine: '0.2.2 (28)',
      incidentId: '3333bbbb-2222-3333-4444-555555555555',
    }),
  };

  let sweepSubmissions = ['r1', 'p1'];
  let releaseSweepP1 = null;
  let notifySweepAtP1 = null;
  let delayReplayLinear = false;
  let releaseReplayLinear = null;
  let notifyReplayAtLinear = null;

  const server = await startMockServer(async (req) => {
    if (req.path === '/asc/v1/apps/999003/betaFeedbackCrashSubmissions') {
      return {
        body: {
          data: sweepSubmissions.map((id, i) => ({
            id,
            attributes: { createdDate: `2026-12-30T10:0${i}:00Z` },
          })),
          links: {},
        },
      };
    }
    const subMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)$/);
    if (subMatch && logs[subMatch[1]]) {
      if (subMatch[1] === 'p1' && releaseSweepP1) {
        if (notifySweepAtP1) {
          notifySweepAtP1();
          notifySweepAtP1 = null;
        }
        await releaseSweepP1;
      }
      return {
        body: {
          data: {
            id: subMatch[1],
            type: 'betaFeedbackCrashSubmissions',
            attributes: { createdDate: '2026-12-30T10:00:00Z' },
          },
        },
      };
    }
    const logMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)\/crashLog$/);
    if (logMatch && logs[logMatch[1]]) {
      return { body: { data: { attributes: { logText: logs[logMatch[1]] } } } };
    }
    if (req.path === '/posthog/i/v0/e/' && req.method === 'POST') {
      return { status: 200, body: { status: 1 } };
    }
    if (req.path === '/linear/graphql' && req.method === 'POST') {
      if (delayReplayLinear && releaseReplayLinear) {
        delayReplayLinear = false;
        if (notifyReplayAtLinear) {
          notifyReplayAtLinear();
          notifyReplayAtLinear = null;
        }
        await releaseReplayLinear;
      }
      return { status: 200, body: { data: { issues: { nodes: [] } } } };
    }
    return { status: 404, body: {} };
  });

  const stateDir = makeTempStateDir();
  const childEnv = { ...process.env, ...makeTestEnv(server.baseUrl) };

  const runOverlapCase = async (targetSubmissionId) => {
    let resolveP1;
    let resolveLinear;
    releaseSweepP1 = new Promise((resolve) => {
      resolveP1 = resolve;
    });
    const sweepAtP1 = new Promise((resolve) => {
      notifySweepAtP1 = resolve;
    });
    releaseReplayLinear = new Promise((resolve) => {
      resolveLinear = resolve;
    });
    const replayAtLinear = new Promise((resolve) => {
      notifyReplayAtLinear = resolve;
    });

    const sweepPromise = execFileAsync(
      process.execPath,
      [SCRIPT_PATH, 'sweep', '--app-id', '999003', '--state-dir', stateDir],
      { env: childEnv },
    );
    await sweepAtP1;

    delayReplayLinear = true;
    const replayPromise = execFileAsync(
      process.execPath,
      [SCRIPT_PATH, 'ingest', targetSubmissionId, '--state-dir', stateDir],
      { env: childEnv },
    );
    await replayAtLinear;

    resolveP1();
    const sweepRes = await sweepPromise;
    resolveLinear();
    const replayRes = await replayPromise;

    return {
      sweepOut: JSON.parse(sweepRes.stdout),
      replayOut: JSON.parse(replayRes.stdout),
    };
  };

  try {
    const newFpCase = await runOverlapCase('r1');
    const sweepR1 = newFpCase.sweepOut.ingested.find((p) => p.submissionId === 'r1');
    assert.equal(sweepR1.triage.action, 'create_ticket');
    assert.equal(sweepR1.triage.needsNewTicket, true);
    assert.equal(newFpCase.replayOut.alreadyIngested, true);
    assert.equal(newFpCase.replayOut.triage.action, 'triage_in_progress');
    assert.equal(newFpCase.replayOut.triage.needsNewTicket, false);
    assert.equal(newFpCase.replayOut.triage.claimedBy, 'r1');
    assert.ok(newFpCase.replayOut.rawLogPath);
    assert.equal(newFpCase.replayOut.recorded.linearTicketId, null);

    await cmdRecordTicket('r1', 'MEAT-910', { stateDir, env: makeTestEnv(server.baseUrl) });
    sweepSubmissions = ['r2', 'p1'];
    const stateBeforeReg = JSON.parse(fs.readFileSync(path.join(stateDir, 'state.json'), 'utf8'));
    delete stateBeforeReg.submissions.p1;
    fs.writeFileSync(path.join(stateDir, 'state.json'), JSON.stringify(stateBeforeReg, null, 2));

    const regCase = await runOverlapCase('r2');
    const sweepR2 = regCase.sweepOut.ingested.find((p) => p.submissionId === 'r2');
    assert.equal(sweepR2.triage.action, 'create_ticket');
    assert.equal(sweepR2.triage.isRegression, true);
    assert.equal(regCase.replayOut.alreadyIngested, true);
    assert.equal(regCase.replayOut.triage.action, 'triage_in_progress');
    assert.equal(regCase.replayOut.triage.needsNewTicket, false);
    assert.equal(regCase.replayOut.triage.isRegression, true);
    assert.equal(regCase.replayOut.triage.claimedBy, 'r2');
  } finally {
    await server.close();
    fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
  }
});

test('sweep paginates oldest-first with --limit, isolates per-submission errors, and reports unrecorded fingerprints', async () => {
  const ingestedOrder = [];
  let failSub2 = true;

  const logs = {
    sub_old: makeRunningboardTextCrash({ incidentId: '10000000-0000-0000-0000-000000000001' }),
    sub_mid: makeSwiftCrash({ incidentId: '20000000-0000-0000-0000-000000000002' }),
    sub_new: makeSwiftCrash({
      incidentId: '30000000-0000-0000-0000-000000000003',
      topSymbol: 'AnotherViewModel.refresh()',
    }),
  };

  const server = await startMockServer((req) => {
    if (req.path === '/asc/v1/apps/999000/betaFeedbackCrashSubmissions') {
      const page = req.searchParams.get('page');
      if (!page) {
        return {
          body: {
            data: [
              { id: 'sub_new', attributes: { createdDate: '2026-12-30T12:00:00Z' } },
              { id: 'sub_mid', attributes: { createdDate: '2026-12-30T11:00:00Z' } },
            ],
            links: {
              next: 'http://other.example.test/asc/v1/apps/999000/betaFeedbackCrashSubmissions?page=2',
            },
          },
        };
      }
      return {
        body: {
          data: [{ id: 'sub_old', attributes: { createdDate: '2026-12-30T10:00:00Z' } }],
          links: {},
        },
      };
    }
    const subMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)$/);
    if (subMatch && logs[subMatch[1]]) {
      return {
        body: {
          data: {
            id: subMatch[1],
            type: 'betaFeedbackCrashSubmissions',
            attributes: { createdDate: '2026-12-30T10:00:00Z' },
          },
        },
      };
    }
    const logMatch = req.path.match(/^\/asc\/v1\/betaFeedbackCrashSubmissions\/([^/]+)\/crashLog$/);
    if (logMatch && logs[logMatch[1]]) {
      return { body: { data: { attributes: { logText: logs[logMatch[1]] } } } };
    }
    if (req.path === '/posthog/i/v0/e/' && req.method === 'POST') {
      const id = req.body.properties.asc_submission_id;
      ingestedOrder.push(id);
      if (id === 'sub_mid' && failSub2) {
        return { status: 500, body: { error: 'transient posthog error' } };
      }
      return { status: 200, body: { status: 1 } };
    }
    if (req.path === '/linear/graphql' && req.method === 'POST') {
      return { status: 200, body: { data: { issues: { nodes: [] } } } };
    }
    return { status: 404, body: {} };
  });

  const stateDir = makeTempStateDir();
  const env = makeTestEnv(server.baseUrl);
  try {
    const first = await cmdSweep({ appId: '999000', limit: 2, stateDir, env });
    assert.deepEqual(ingestedOrder, ['sub_old', 'sub_mid']);
    assert.equal(first.hasErrors, true);
    assert.equal(first.result.ingested.length, 1);
    assert.equal(first.result.ingested[0].submissionId, 'sub_old');
    assert.equal(first.result.errors.length, 1);
    assert.equal(first.result.errors[0].submissionId, 'sub_mid');
    assert.equal(first.result.unrecordedFingerprints.length, 1);

    const cliFailChild = spawn(
      process.execPath,
      [SCRIPT_PATH, 'sweep', '--app-id', '999000', '--limit', '1', '--state-dir', stateDir],
      { env: { ...process.env, ...env } },
    );
    let cliStdout = '';
    cliFailChild.stdout.on('data', (d) => {
      cliStdout += d.toString();
    });
    const cliCode = await new Promise((resolve) => cliFailChild.on('close', resolve));
    assert.equal(cliCode, 1, 'sweep CLI must exit non-zero when any submission fails');
    const cliSweepJson = JSON.parse(cliStdout);
    assert.equal(cliSweepJson.errors.length, 1);
    assert.equal(cliSweepJson.errors[0].submissionId, 'sub_mid');

    const saved = JSON.parse(fs.readFileSync(path.join(stateDir, 'state.json'), 'utf8'));
    assert.ok(saved.submissions.sub_old);
    assert.equal(saved.submissions.sub_mid, undefined, 'Failed submission must remain unseen');

    failSub2 = false;
    const second = await cmdSweep({ appId: '999000', stateDir, env });
    assert.equal(second.hasErrors, false);
    assert.deepEqual(
      second.result.ingested.map((p) => p.submissionId),
      ['sub_mid', 'sub_new'],
    );
    assert.equal(second.result.unrecordedFingerprints.length, 3);

    await cmdRecordTicket('sub_old', 'MEAT-400', { stateDir, env });
    const third = await cmdSweep({ appId: '999000', stateDir, env });
    assert.equal(third.result.ingested.length, 0);
    assert.equal(third.result.unrecordedFingerprints.length, 2);
  } finally {
    await server.close();
    fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
  }
});

test('enroll creates or updates matching webhook, leaves unrelated webhooks untouched, and redacts secrets', async () => {
  const webhooks = [
    {
      id: 'hook_unrelated',
      type: 'webhooks',
      attributes: {
        enabled: true,
        eventTypes: ['BUILD_UPLOAD_STATE_UPDATED'],
        name: 'Other Webhook',
        url: 'https://other.example.test/hooks/other',
      },
    },
  ];
  let lastPostBody = null;
  let lastPatchBody = null;
  let rejectionBody = null;

  const targetUrl = 'https://hooks.example.test/t3/secret-token-xyz987';
  const targetSecret = 'whsec_super_secret_hmac_value_123456';

  const server = await startMockServer((req) => {
    verifyAscBearerJwt(req.headers.authorization);
    if (req.path === '/asc/v1/apps/6849857469/webhooks' && req.method === 'GET') {
      return { body: { data: webhooks, links: {} } };
    }
    if (req.path === '/asc/v1/webhooks' && req.method === 'POST') {
      if (rejectionBody) {
        return { status: 422, rawBody: rejectionBody };
      }
      lastPostBody = req.body;
      const created = {
        id: 'hook_created_1',
        type: 'webhooks',
        attributes: { ...req.body.data.attributes },
      };
      webhooks.push(created);
      return { status: 201, body: { data: created } };
    }
    if (req.path === '/asc/v1/webhooks/hook_created_1' && req.method === 'PATCH') {
      lastPatchBody = req.body;
      const target = webhooks.find((w) => w.id === 'hook_created_1');
      target.attributes = { ...target.attributes, ...req.body.data.attributes };
      return { status: 200, body: { data: target } };
    }
    return { status: 404, body: {} };
  });

  try {
    const env = makeTestEnv(server.baseUrl, {
      IOS_CRASH_WEBHOOK_URL: targetUrl,
      IOS_CRASH_WEBHOOK_SECRET: targetSecret,
    });

    const created = await cmdEnroll({ env });
    assert.equal(created.action, 'created');
    assert.equal(created.webhookId, 'hook_created_1');
    assert.equal(lastPostBody.data.relationships.app.data.id, '6849857469');
    assert.deepEqual(lastPostBody.data.attributes.eventTypes, [
      'BETA_FEEDBACK_CRASH_SUBMISSION_CREATED',
    ]);
    assert.equal(lastPostBody.data.attributes.enabled, true);
    assert.equal(lastPostBody.data.attributes.url, targetUrl);
    assert.equal(lastPostBody.data.attributes.secret, targetSecret);
    assert.equal(JSON.stringify(created).includes(targetSecret), false);
    assert.equal(JSON.stringify(created).includes('secret-token-xyz987'), false);

    const updatedEnv = { ...env, IOS_CRASH_WEBHOOK_SECRET: 'whsec_rotated_secret_987654' };
    const updated = await cmdEnroll({ env: updatedEnv });
    assert.equal(updated.action, 'updated');
    assert.equal(updated.webhookId, 'hook_created_1');
    assert.equal(lastPatchBody.data.id, 'hook_created_1');
    assert.equal(lastPatchBody.data.attributes.secret, 'whsec_rotated_secret_987654');
    assert.equal(JSON.stringify(updated).includes('whsec_rotated_secret_987654'), false);
    assert.equal(JSON.stringify(updated).includes('secret-token-xyz987'), false);

    assert.equal(webhooks.length, 2);
    assert.equal(webhooks[0].id, 'hook_unrelated');
    assert.equal(webhooks[0].attributes.url, 'https://other.example.test/hooks/other');

    webhooks.pop();
    const marker = 'PROVIDER_TEXT_MARKER';
    rejectionBody = JSON.stringify({
      detail: `${marker} rejected ${targetUrl} with ${targetSecret}`,
    }).replaceAll('/', '\\/');
    await assert.rejects(cmdEnroll({ env }), (err) => {
      assert.equal(err.message.includes(marker), false, err.message);
      assert.equal(err.message.includes('secret-token-xyz987'), false, err.message);
      assert.equal(err.message, 'ASC POST /asc/v1/webhooks failed with HTTP 422');
      return true;
    });

    const child = spawn(process.execPath, [SCRIPT_PATH, 'enroll'], {
      env: { ...process.env, ...env },
    });
    let stderr = '';
    child.stderr.on('data', (d) => {
      stderr += d.toString();
    });
    const code = await new Promise((resolve) => child.on('close', resolve));
    assert.notEqual(code, 0);
    assert.equal(stderr, 'ASC POST /asc/v1/webhooks failed with HTTP 422\n');
    assert.equal(redactSecrets(`leak ${targetSecret} ${targetUrl}`, env).includes(targetSecret), false);
  } finally {
    await server.close();
  }
});

test('malformed provider responses and crash logs report fixed errors without their text', async () => {
  const marker = 'PROVIDER_TEXT_MARKER';
  let submissionRawBody = marker;
  let linearResponse = { rawBody: marker };
  const server = await startMockServer((req) => {
    if (req.path === '/asc/v1/betaFeedbackCrashSubmissions/sub_malformed') {
      return { rawBody: submissionRawBody };
    }
    if (req.path === '/asc/v1/betaFeedbackCrashSubmissions/sub_malformed/crashLog') {
      return { body: { data: { attributes: { logText: makeRunningboardTextCrash() } } } };
    }
    if (req.path === '/posthog/i/v0/e/') {
      return { body: { status: 1 } };
    }
    if (req.path === '/posthog/api/projects/836202/error_tracking/fingerprints/resolve/') {
      return { rawBody: marker };
    }
    if (req.path === '/linear/graphql') {
      return linearResponse;
    }
    return { status: 404 };
  });

  const stateDir = makeTempStateDir();
  try {
    const env = makeTestEnv(server.baseUrl, { POSTHOG_CLI_API_KEY: 'phx_synthetic_test_key' });

    await assert.rejects(cmdFetch('sub_malformed', { env }), (err) => {
      assert.equal(
        err.message,
        'ASC GET /asc/v1/betaFeedbackCrashSubmissions/sub_malformed returned invalid JSON',
      );
      assert.equal(err.cause, undefined);
      return true;
    });

    submissionRawBody = JSON.stringify({ data: { id: 'sub_malformed', attributes: {} } });
    const invalidJson = await cmdIngest('sub_malformed', { stateDir, env });
    assert.equal(
      invalidJson.posthog.lookupError,
      'PostHog fingerprint lookup GET /posthog/api/projects/836202/error_tracking/fingerprints/resolve/ returned invalid JSON',
    );
    assert.equal(
      invalidJson.linear.error,
      'Linear GraphQL POST /linear/graphql returned invalid JSON',
    );
    assert.equal(JSON.stringify(invalidJson).includes(marker), false);

    linearResponse = { body: { errors: [{ message: marker }] } };
    const graphqlErrors = await cmdIngest('sub_malformed', { stateDir, env });
    assert.equal(graphqlErrors.linear.error, 'Linear GraphQL returned errors');
    assert.equal(JSON.stringify(graphqlErrors).includes(marker), false);
  } finally {
    await server.close();
    fs.rmSync(path.dirname(stateDir), { recursive: true, force: true });
  }

  for (const log of [`{"a":${marker}}`, `{"a":${marker}}\n{}`, `{}\n{"a":${marker}}`]) {
    assert.throws(
      () => parseAppleCrashLog(log),
      (err) => {
        assert.equal(err.message, 'Malformed .ips JSON crash log');
        assert.equal(err.cause, undefined);
        return true;
      },
    );
  }
});

test('enroll refuses redirects without forwarding the webhook secret', async () => {
  const redirectedRequests = [];
  const redirectTarget = await startMockServer((req) => {
    redirectedRequests.push(`${req.method} ${req.path}`);
    return { body: { data: { id: 'hook_redirected' } } };
  });
  const webhookUrl = 'https://hooks.example.test/t3/synthetic-path-token';
  let webhooks = [];
  const server = await startMockServer((req) => {
    if (req.method === 'GET') {
      return { body: { data: webhooks, links: {} } };
    }
    return {
      status: req.method === 'POST' ? 307 : 302,
      headers: { Location: `${redirectTarget.baseUrl}${req.path}` },
    };
  });

  try {
    const env = makeTestEnv(server.baseUrl, {
      IOS_CRASH_WEBHOOK_URL: webhookUrl,
      IOS_CRASH_WEBHOOK_SECRET: 'whsec_synthetic_redirect_secret',
    });

    await assert.rejects(
      cmdEnroll({ env }),
      /^Error: ASC POST \/asc\/v1\/webhooks failed: fetch failed \(unexpected redirect\)$/,
    );
    webhooks = [{ id: 'hook_1', type: 'webhooks', attributes: { url: webhookUrl } }];
    await assert.rejects(
      cmdEnroll({ env }),
      /^Error: ASC PATCH \/asc\/v1\/webhooks\/hook_1 failed: fetch failed \(unexpected redirect\)$/,
    );
    assert.deepEqual(redirectedRequests, []);
  } finally {
    await server.close();
    await redirectTarget.close();
  }
});
