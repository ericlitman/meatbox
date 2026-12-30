import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import {
  computeCrashFingerprint,
  decideCrashTriage,
  enrollWebhook,
  fetchSubmission,
  hasExactFingerprintLine,
  ingestSubmission,
  parseAppleCrashLog,
  recordTicket,
  sweepSubmissions,
} from "./ios-crashes.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const CLI_PATH = path.join(__dirname, "ios-crashes.mjs");

const SYNTHETIC_APP_ID = "9990001111";
const SYNTHETIC_POSTHOG_PROJECT_ID = "111222";
const SYNTHETIC_POSTHOG_TOKEN = "phc_synthetic_meatbox_token_0001";
const SYNTHETIC_OTHER_POSTHOG_TOKEN = "phc_synthetic_other_token_9999";
const SYNTHETIC_POSTHOG_CLI_KEY = "phx_synthetic_cli_key_0001";
const SYNTHETIC_LINEAR_KEY = "lin_api_synthetic_test_0001";
const SYNTHETIC_WEBHOOK_SECRET = "whsec_synthetic_secret_value_0001";

const { privateKey: TEST_EC_PRIVATE_KEY } = crypto.generateKeyPairSync("ec", {
  namedCurve: "prime256v1",
  privateKeyEncoding: { type: "pkcs8", format: "pem" },
  publicKeyEncoding: { type: "spki", format: "pem" },
});

function makeTempDir(prefix = "meatbox-crashes-test-") {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function makeBaseEnv(tempHome, overrides = {}) {
  return {
    PATH: process.env.PATH,
    HOME: tempHome,
    ASC_KEY_ID: "SYNTHKEY01",
    ASC_ISSUER_ID: "00000000-0000-0000-0000-000000000001",
    ASC_PRIVATE_KEY: TEST_EC_PRIVATE_KEY,
    ASC_APP_ID: SYNTHETIC_APP_ID,
    POSTHOG_PROJECT_ID: SYNTHETIC_POSTHOG_PROJECT_ID,
    MEATBOX_POSTHOG_PROJECT_TOKEN: SYNTHETIC_POSTHOG_TOKEN,
    POSTHOG_PROJECT_TOKEN: SYNTHETIC_OTHER_POSTHOG_TOKEN,
    ...overrides,
  };
}

function startHttpServer(handler) {
  return new Promise((resolve, reject) => {
    const server = http.createServer(async (req, res) => {
      const chunks = [];
      for await (const chunk of req) {
        chunks.push(chunk);
      }
      const rawBody = Buffer.concat(chunks).toString("utf8");
      try {
        await handler(req, res, rawBody);
      } catch (err) {
        res.statusCode = 500;
        res.end(String(err));
      }
    });
    server.listen(0, "127.0.0.1", () => {
      const addr = server.address();
      resolve({
        server,
        url: `http://127.0.0.1:${addr.port}`,
        close: () => new Promise((done) => server.close(() => done())),
      });
    });
    server.on("error", reject);
  });
}

function runCliSubprocess(args, env) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [CLI_PATH, ...args], {
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString("utf8");
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString("utf8");
    });
    child.on("error", reject);
    child.on("close", (code, signal) => {
      resolve({ code, signal, stdout, stderr, pid: child.pid });
    });
  });
}

function getDeadPid() {
  const res = spawnSync(process.execPath, ["-e", "process.exit(0)"]);
  assert.equal(res.status, 0);
  assert.ok(Number.isInteger(res.pid) && res.pid > 0);
  return res.pid;
}

const SAMPLE_TEXT_DEAD10CC = [
  "Incident Identifier: 11111111-2222-3333-4444-555555555555",
  "Hardware Model:      iPhone19,4",
  "Process:             MeatboxiOS [42001]",
  "Identifier:          app.meatbox.ios",
  "Version:             0.2.1 (27)",
  "Date/Time:           2026-12-29 23:18:31.4809 -0500",
  "OS Version:          iPhone OS 27.3.1 (24C101)",
  "Report Version:      104",
  "",
  "Exception Type:  EXC_CRASH (SIGKILL)",
  "Exception Codes: 0x0000000000000000, 0x0000000000000000",
  "Termination Reason: RUNNINGBOARD 0xdead10cc",
  "",
  "Triggered by Thread:  0",
  "",
  "Thread 0 Crashed:",
  "0   libsystem_kernel.dylib        \t0x0000000253aaacb0 0x253aaa000 + 3248",
  "1   libsystem_kernel.dylib        \t0x0000000253aae288 FakeAppSymbol.bogus() + 136 (FakeApp.swift:14)",
  "2   CoreFoundation                \t0x0000000195ee12fc FakeAppSymbol.core() + 44 (FakeApp.swift:22)",
  "3   Foundation                    \t0x00000001965830d0 FakeAppSymbol.found() + 60 (FakeApp.swift:30)",
  "4   UIKitCore                     \t0x000000019a05e6ec FakeAppSymbol.uikit() + 12 (FakeApp.swift:41)",
  "5   CFNetwork                     \t0x00000001a26a9ab0 FakeAppSymbol.net() + 8 (FakeApp.swift:55)",
  "6   MeatboxiOS                    \t0x0000000104c04a90 static MeatboxiOSApp.$main() + 28 (MeatboxiOSApp.swift:10)",
  "7   MeatboxNotificationService    \t0x0000000105100120 NotificationService.didReceive() + 16 (NotificationService.swift:32)",
  "8   MeatboxWidgets                \t0x0000000105200240 WidgetEntry.render() + 20 (WidgetEntry.swift:18)",
  "9   dyld                          \t0x0000000195d3a4d0 FakeAppSymbol.dyld() + 92 (FakeApp.swift:99)",
  "",
  "Binary Images:",
  "        0x1049c8000 -         0x105073fff MeatboxiOS arm64  <aaa1> /App/MeatboxiOS",
  "        0x105100000 -         0x1051fffff MeatboxNotificationService arm64  <aaa2> /App/MeatboxNotificationService",
  "        0x105200000 -         0x1052fffff MeatboxWidgets arm64  <aaa3> /App/MeatboxWidgets",
  "        0x195d35000 -         0x195de8547 dyld arm64e  <bbb1> /usr/lib/dyld",
  "        0x195ea7000 -         0x196385cdf CoreFoundation arm64e  <bbb2> /System/CoreFoundation",
  "        0x196400000 -         0x1969fffff Foundation arm64e  <bbb3> /System/Foundation",
  "        0x19a000000 -         0x19a9fffff UIKitCore arm64e  <bbb4> /System/UIKitCore",
  "        0x1a2600000 -         0x1a29fffff CFNetwork arm64e  <bbb5> /System/CFNetwork",
  "        0x253aaa000 -         0x253ae9fff libsystem_kernel.dylib arm64e  <bbb6> /usr/lib/system/libsystem_kernel.dylib",
].join("\n");

const SAMPLE_IPS_DEAD10CC =
  JSON.stringify({
    app_name: "MeatboxiOS",
    timestamp: "2026-12-29 23:18:31.4809 -0500",
    app_version: "0.2.1",
    build_version: "27",
    incident_id: "11111111-2222-3333-4444-555555555555",
  }) +
  "\n" +
  JSON.stringify({
    incident: "11111111-2222-3333-4444-555555555555",
    procName: "MeatboxiOS",
    captureTime: "2026-12-29 23:18:31.4809 -0500",
    modelCode: "iPhone19,4",
    osVersion: { train: "iPhone OS 27.3.1", build: "24C101" },
    bundleInfo: {
      CFBundleIdentifier: "app.meatbox.ios",
      CFBundleShortVersionString: "0.2.1",
      CFBundleVersion: "27",
    },
    exception: {
      type: "EXC_CRASH",
      signal: "SIGKILL",
      codes: "0x0000000000000000, 0x0000000000000000",
    },
    termination: {
      namespace: "RUNNINGBOARD",
      code: 3735883980,
      indicator: "process held a file lock while suspended in background",
    },
    faultingThread: 0,
    threads: [
      {
        triggered: true,
        frames: [
          { imageIndex: 1, imageOffset: 17032, symbol: "FakeAppSymbol.bogus()", sourceFile: "FakeApp.swift", sourceLine: 14 },
          { imageIndex: 0, imageOffset: 2345616, symbol: "static MeatboxiOSApp.$main()", sourceFile: "MeatboxiOSApp.swift", sourceLine: 10 },
        ],
      },
    ],
    usedImages: [
      { base: 0x1049c8000, size: 0x6ac000, name: "MeatboxiOS", path: "/App/MeatboxiOS" },
      { base: 0x253aaa000, size: 0x40000, name: "libsystem_kernel.dylib", path: "/usr/lib/system/libsystem_kernel.dylib" },
    ],
  });

const SAMPLE_SWIFT_CRASH_TEXT = [
  "Incident Identifier: 22222222-2222-3333-4444-555555555555",
  "Hardware Model:      iPhone19,4",
  "Process:             MeatboxiOS [42002]",
  "Identifier:          app.meatbox.ios",
  "Version:             0.2.1 (27)",
  "Date/Time:           2026-12-30 01:00:00.0000 -0500",
  "OS Version:          iPhone OS 27.3.1 (24C101)",
  "Report Version:      104",
  "",
  "Exception Type:  EXC_BREAKPOINT (SIGTRAP)",
  "Exception Codes: 0x0000000000000001, 0x0000000104a00100",
  "Termination Reason: Namespace SIGNAL, Code 5 Trace/BPT trap: 5",
  "",
  "Triggered by Thread:  0",
  "",
  "Thread 0 Crashed:",
  "0   MeatboxiOS                    \t0x0000000104a00100 InboxStore.decodeRow(_:) + 48 (InboxStore.swift:88)",
  "1   MeatboxiOS                    \t0x0000000104a00220 InboxStore.reload() + 120 (InboxStore.swift:41)",
  "2   UIKitCore                     \t0x000000019a05e6ec BogusSymbol.ui() + 12 (Bogus.swift:1)",
  "",
  "Binary Images:",
  "        0x1049c8000 -         0x105073fff MeatboxiOS arm64  <aaa1> /App/MeatboxiOS",
  "        0x19a000000 -         0x19a9fffff UIKitCore arm64e  <bbb4> /System/UIKitCore",
].join("\n");

test("CLI rejects --state-dir without writing any files", async () => {
  const tempHome = makeTempDir();
  const explicitDir = makeTempDir("meatbox-explicit-state-");
  try {
    const env = makeBaseEnv(tempHome);
    const commands = [
      ["fetch", "SYNTH_SUB_001", "--state-dir", explicitDir],
      ["ingest", "SYNTH_SUB_001", "--state-dir", explicitDir],
      ["sweep", "--state-dir", explicitDir],
      ["record-ticket", "SYNTH_SUB_001", "MEAT-901", "--state-dir", explicitDir],
      ["enroll", "--state-dir", explicitDir],
    ];
    for (const args of commands) {
      const res = await runCliSubprocess(args, env);
      assert.notEqual(res.code, 0, `expected non-zero exit for ${args.join(" ")}`);
      assert.deepEqual(fs.readdirSync(explicitDir), []);
      assert.equal(fs.existsSync(path.join(tempHome, ".local", "share", "meatbox-crashes")), false);
    }
  } finally {
    fs.rmSync(tempHome, { recursive: true, force: true });
    fs.rmSync(explicitDir, { recursive: true, force: true });
  }
});

test("parseAppleCrashLog parses text, .ips, iOS 27.3.1 symbolicator guard, and Last Exception Backtrace", () => {
  const textParsed = parseAppleCrashLog(SAMPLE_TEXT_DEAD10CC);
  assert.equal(textParsed.format, "text");
  assert.equal(textParsed.incidentId, "11111111-2222-3333-4444-555555555555");
  assert.equal(textParsed.process, "MeatboxiOS");
  assert.equal(textParsed.bundleId, "app.meatbox.ios");
  assert.equal(textParsed.appVersion, "0.2.1");
  assert.equal(textParsed.appBuild, "27");
  assert.equal(textParsed.crashedAt, "2026-12-30T04:18:31.480Z");
  assert.equal(textParsed.osVersion, "iPhone OS 27.3.1 (24C101)");
  assert.equal(textParsed.hardwareModel, "iPhone19,4");
  assert.equal(textParsed.exceptionType, "EXC_CRASH (SIGKILL)");
  assert.equal(textParsed.terminationNamespace, "RUNNINGBOARD");
  assert.equal(textParsed.terminationCode, "0xdead10cc");
  assert.equal(textParsed.terminationReason, "RUNNINGBOARD 0xdead10cc");
  assert.equal(textParsed.triggeredByThread, 0);

  const systemImages = new Set([
    "libsystem_kernel.dylib",
    "CoreFoundation",
    "Foundation",
    "UIKitCore",
    "CFNetwork",
    "dyld",
  ]);
  for (const frame of textParsed.frames) {
    if (systemImages.has(frame.image)) {
      assert.equal(frame.in_app, false);
      assert.equal(frame.symbol, null);
      assert.equal(frame.file, null);
      assert.equal(frame.line, null);
      assert.ok(frame.address);
      assert.equal(typeof frame.offset, "number");
    } else {
      assert.equal(frame.in_app, true);
      assert.ok(frame.symbol);
      assert.ok(frame.file);
      assert.equal(typeof frame.line, "number");
    }
  }
  assert.equal(textParsed.frames[1].offset, 17032);

  const ipsParsed = parseAppleCrashLog(SAMPLE_IPS_DEAD10CC);
  assert.equal(ipsParsed.format, "ips");
  assert.equal(ipsParsed.terminationNamespace, "RUNNINGBOARD");
  assert.equal(ipsParsed.terminationCode, "0xdead10cc");
  assert.equal(ipsParsed.crashedAt, "2026-12-30T04:18:31.480Z");
  assert.equal(ipsParsed.frames[0].in_app, false);
  assert.equal(ipsParsed.frames[0].symbol, null);
  assert.equal(ipsParsed.frames[0].file, null);
  assert.equal(ipsParsed.frames[0].line, null);
  assert.equal(ipsParsed.frames[0].offset, 17032);
  assert.equal(ipsParsed.frames[1].in_app, true);
  assert.equal(ipsParsed.frames[1].symbol, "static MeatboxiOSApp.$main()");

  const swiftParsed = parseAppleCrashLog(SAMPLE_SWIFT_CRASH_TEXT);
  assert.equal(swiftParsed.exceptionType, "EXC_BREAKPOINT (SIGTRAP)");
  assert.equal(swiftParsed.frames[0].in_app, true);
  assert.equal(swiftParsed.frames[0].symbol, "InboxStore.decodeRow(_:)");
  assert.equal(swiftParsed.frames[2].in_app, false);
  assert.equal(swiftParsed.frames[2].symbol, null);

  const fullLastExcText = [
    "Incident Identifier: 33333333-2222-3333-4444-555555555555",
    "Process:             MeatboxiOS [42003]",
    "Identifier:          app.meatbox.ios",
    "Version:             0.2.1 (27)",
    "Date/Time:           2026-12-30 01:05:00.0000 -0500",
    "Exception Type:  EXC_CRASH (SIGABRT)",
    "Triggered by Thread:  0",
    "",
    "Last Exception Backtrace:",
    "0   CoreFoundation  0x0000000195ee12fc Bogus.core() + 12 (Bogus.swift:1)",
    "1   MeatboxiOS      0x0000000104a00500 Composer.throwInvalid() + 36 (Composer.swift:91)",
    "",
    "Thread 0 Crashed:",
    "0   libsystem_kernel.dylib 0x0000000253aaacb0 0x253aaa000 + 3248",
    "",
    "Binary Images:",
    "        0x1049c8000 -         0x105073fff MeatboxiOS arm64 <aaa1> /App/MeatboxiOS",
    "        0x195ea7000 -         0x196385cdf CoreFoundation arm64e <bbb2> /System/CoreFoundation",
    "        0x253aaa000 -         0x253ae9fff libsystem_kernel.dylib arm64e <bbb6> /usr/lib/system/libsystem_kernel.dylib",
  ].join("\n");
  const fullLastExc = parseAppleCrashLog(fullLastExcText);
  assert.equal(fullLastExc.frameSource, "last_exception_backtrace");
  assert.equal(fullLastExc.frames.length, 2);
  assert.equal(fullLastExc.frames[0].in_app, false);
  assert.equal(fullLastExc.frames[0].symbol, null);
  assert.equal(fullLastExc.frames[1].in_app, true);
  assert.equal(fullLastExc.frames[1].symbol, "Composer.throwInvalid()");

  const compactLastExcText = [
    "Incident Identifier: 44444444-2222-3333-4444-555555555555",
    "Process:             MeatboxiOS [42004]",
    "Version:             0.2.1 (27)",
    "Exception Type:  EXC_CRASH (SIGABRT)",
    "Triggered by Thread:  0",
    "",
    "Last Exception Backtrace:",
    "(0x195ee12fc 0x104a00500)",
    "",
    "Thread 0 Crashed:",
    "0   libsystem_kernel.dylib 0x0000000253aaacb0 0x253aaa000 + 3248",
    "",
    "Binary Images:",
    "        0x1049c8000 -         0x105073fff MeatboxiOS arm64 <aaa1> /App/MeatboxiOS",
    "        0x195ea7000 -         0x196385cdf CoreFoundation arm64e <bbb2> /System/CoreFoundation",
  ].join("\n");
  const compactLastExc = parseAppleCrashLog(compactLastExcText);
  assert.equal(compactLastExc.frameSource, "last_exception_backtrace");
  assert.equal(compactLastExc.frames.length, 2);
  assert.equal(compactLastExc.frames[0].image, "CoreFoundation");
  assert.equal(compactLastExc.frames[0].in_app, false);
  assert.equal(compactLastExc.frames[1].image, "MeatboxiOS");
  assert.equal(compactLastExc.frames[1].in_app, true);
  assert.equal(compactLastExc.frames[1].offset, 0x104a00500 - 0x1049c8000);

  const ipsLastExc = parseAppleCrashLog(
    JSON.stringify({
      incident: "55555555-2222-3333-4444-555555555555",
      procName: "MeatboxiOS",
      captureTime: "2026-12-30 01:06:00.0000 -0500",
      bundleInfo: { CFBundleShortVersionString: "0.2.1", CFBundleVersion: "27" },
      exception: { type: "EXC_CRASH", signal: "SIGABRT" },
      faultingThread: 0,
      lastExceptionBacktrace: [
        { imageIndex: 1, imageOffset: 100, symbol: "Bogus.core()", sourceFile: "Bogus.swift", sourceLine: 1 },
        { imageIndex: 0, imageOffset: 0x38500, symbol: "Composer.throwInvalid()", sourceFile: "Composer.swift", sourceLine: 91 },
      ],
      threads: [{ triggered: true, frames: [{ imageIndex: 1, imageOffset: 4 }] }],
      usedImages: [
        { base: 0x1049c8000, size: 0x6ac000, name: "MeatboxiOS", path: "/App/MeatboxiOS" },
        { base: 0x195ea7000, size: 0x4df000, name: "CoreFoundation", path: "/System/CoreFoundation" },
      ],
    })
  );
  assert.equal(ipsLastExc.frameSource, "last_exception_backtrace");
  assert.equal(ipsLastExc.frames[0].in_app, false);
  assert.equal(ipsLastExc.frames[0].symbol, null);
  assert.equal(ipsLastExc.frames[1].in_app, true);
  assert.equal(ipsLastExc.frames[1].symbol, "Composer.throwInvalid()");
  assert.equal(
    computeCrashFingerprint(fullLastExc).fingerprint,
    computeCrashFingerprint(ipsLastExc).fingerprint
  );

  const marker = "UNIQUE_IPS_SECRET_MARKER_98765";
  assert.throws(
    () => parseAppleCrashLog(`{ "broken": "${marker}`),
    (err) => {
      assert.equal(err.message, "Malformed .ips JSON crash log");
      assert.equal("cause" in err, false);
      assert.equal(err.message.includes(marker), false);
      return true;
    }
  );
});

test("computeCrashFingerprint pure table tests", () => {
  const textFp = computeCrashFingerprint(parseAppleCrashLog(SAMPLE_TEXT_DEAD10CC));
  const ipsFp = computeCrashFingerprint(parseAppleCrashLog(SAMPLE_IPS_DEAD10CC));

  assert.equal(textFp.fingerprint, ipsFp.fingerprint);
  assert.ok(Buffer.byteLength(textFp.fingerprint, "utf8") <= 64);
  assert.match(textFp.fingerprint, /^[A-Za-z0-9._:-]+$/);
  assert.ok(textFp.issueName.length > 0 && textFp.issueName.length <= 255);
  assert.ok(textFp.issueDescription.length > 0 && textFp.issueDescription.length <= 255);

  const cases = [
    {
      name: "text and .ips decimal/hex termination match",
      left: {
        process: "MeatboxiOS",
        terminationNamespace: "RUNNINGBOARD",
        terminationCode: "0xdead10cc",
        terminationReason: "RUNNINGBOARD 0xdead10cc",
        frames: [],
      },
      right: {
        process: "MeatboxiOS",
        terminationNamespace: "RUNNINGBOARD",
        terminationCode: null,
        terminationReason: "Namespace RUNNINGBOARD, Code 3735883980 file lock prose",
        frames: [],
      },
      same: true,
    },
    {
      name: "different processes under same termination code do not merge",
      left: {
        process: "MeatboxiOS",
        terminationNamespace: "RUNNINGBOARD",
        terminationCode: "0xdead10cc",
        frames: [],
      },
      right: {
        process: "MeatboxWidgets",
        terminationNamespace: "RUNNINGBOARD",
        terminationCode: "0xdead10cc",
        frames: [],
      },
      same: false,
    },
    {
      name: "symbolicated Swift crashes at different sites do not merge",
      left: {
        process: "MeatboxiOS",
        exceptionType: "EXC_BREAKPOINT (SIGTRAP)",
        appBuild: "27",
        frames: [{ image: "MeatboxiOS", in_app: true, symbol: "InboxStore.decodeRow(_:)", offset: 100 }],
      },
      right: {
        process: "MeatboxiOS",
        exceptionType: "EXC_BREAKPOINT (SIGTRAP)",
        appBuild: "27",
        frames: [{ image: "MeatboxiOS", in_app: true, symbol: "PairingSheet.connect()", offset: 200 }],
      },
      same: false,
    },
    {
      name: "unsymbolicated app frames differentiate by offset",
      left: {
        process: "MeatboxiOS",
        exceptionType: "EXC_BAD_ACCESS (SIGSEGV)",
        appBuild: "27",
        frames: [{ image: "MeatboxiOS", in_app: true, symbol: null, offset: 0x1200 }],
      },
      right: {
        process: "MeatboxiOS",
        exceptionType: "EXC_BAD_ACCESS (SIGSEGV)",
        appBuild: "27",
        frames: [{ image: "MeatboxiOS", in_app: true, symbol: null, offset: 0x1800 }],
      },
      same: false,
    },
    {
      name: "unsymbolicated app frames differentiate by build",
      left: {
        process: "MeatboxiOS",
        exceptionType: "EXC_BAD_ACCESS (SIGSEGV)",
        appBuild: "27",
        frames: [{ image: "MeatboxiOS", in_app: true, symbol: null, offset: 0x1200 }],
      },
      right: {
        process: "MeatboxiOS",
        exceptionType: "EXC_BAD_ACCESS (SIGSEGV)",
        appBuild: "28",
        frames: [{ image: "MeatboxiOS", in_app: true, symbol: null, offset: 0x1200 }],
      },
      same: false,
    },
    {
      name: "no arbitrary frame-count cap on deep in-app stacks",
      left: {
        process: "MeatboxiOS",
        exceptionType: "EXC_CRASH (SIGABRT)",
        appBuild: "27",
        frames: Array.from({ length: 25 }, (_, i) => ({
          image: "MeatboxiOS",
          in_app: true,
          symbol: i === 24 ? "LeafA.run()" : `Frame${i}.step()`,
          offset: i * 16,
        })),
      },
      right: {
        process: "MeatboxiOS",
        exceptionType: "EXC_CRASH (SIGABRT)",
        appBuild: "27",
        frames: Array.from({ length: 25 }, (_, i) => ({
          image: "MeatboxiOS",
          in_app: true,
          symbol: i === 24 ? "LeafB.run()" : `Frame${i}.step()`,
          offset: i * 16,
        })),
      },
      same: false,
    },
  ];

  for (const row of cases) {
    const a = computeCrashFingerprint(row.left);
    const b = computeCrashFingerprint(row.right);
    assert.ok(Buffer.byteLength(a.fingerprint, "utf8") <= 64, row.name);
    assert.ok(a.issueName.length <= 255 && a.issueDescription.length <= 255, row.name);
    if (row.same) {
      assert.equal(a.fingerprint, b.fingerprint, row.name);
    } else {
      assert.notEqual(a.fingerprint, b.fingerprint, row.name);
    }
  }
});

test("decideCrashTriage pure table tests", () => {
  const fp = "ios-runningboard-0xdead10cc-0123456789abcdef";
  const rows = [
    {
      name: "linear unknown fails closed",
      input: {
        state: { submissions: {}, fingerprints: {} },
        fingerprint: fp,
        submissionId: "SUB_1",
        submissionBuild: "27",
        linear: { status: "unknown", activeTickets: [] },
      },
      expectedOutcome: "linear_unknown",
      expectedOwner: null,
    },
    {
      name: "active Linear ticket wins",
      input: {
        state: { submissions: {}, fingerprints: {} },
        fingerprint: fp,
        submissionId: "SUB_1",
        submissionBuild: "27",
        linear: {
          status: "ok",
          activeTickets: [{ identifier: "MEAT-500", stateType: "started" }],
        },
      },
      expectedOutcome: "active_ticket",
      expectedOwner: null,
    },
    {
      name: "equal build is covered",
      input: {
        state: {
          submissions: { SUB_1: { appBuild: "27" } },
          fingerprints: { [fp]: { submissionIds: ["SUB_1"], coveredBuild: "27", linearId: "MEAT-500" } },
        },
        fingerprint: fp,
        submissionId: "SUB_2",
        submissionBuild: "27",
        linear: { status: "ok", activeTickets: [] },
      },
      expectedOutcome: "build_covered",
      expectedOwner: null,
    },
    {
      name: "older build is covered",
      input: {
        state: {
          submissions: { SUB_1: { appBuild: "27" } },
          fingerprints: { [fp]: { submissionIds: ["SUB_1"], coveredBuild: "27", linearId: "MEAT-500" } },
        },
        fingerprint: fp,
        submissionId: "SUB_OLD",
        submissionBuild: "26",
        linear: { status: "ok", activeTickets: [] },
      },
      expectedOutcome: "build_covered",
      expectedOwner: null,
    },
    {
      name: "first uncovered submission owns filing",
      input: {
        state: {
          submissions: { SUB_1: { appBuild: "27" } },
          fingerprints: { [fp]: { submissionIds: ["SUB_1"], coveredBuild: null } },
        },
        fingerprint: fp,
        submissionId: "SUB_1",
        submissionBuild: "27",
        linear: { status: "ok", activeTickets: [] },
      },
      expectedOutcome: "new_ticket_needed",
      expectedOwner: "SUB_1",
    },
    {
      name: "second uncovered submission sees triage_in_progress",
      input: {
        state: {
          submissions: { SUB_1: { appBuild: "27" }, SUB_2: { appBuild: "27" } },
          fingerprints: { [fp]: { submissionIds: ["SUB_1", "SUB_2"], coveredBuild: null } },
        },
        fingerprint: fp,
        submissionId: "SUB_2",
        submissionBuild: "27",
        linear: { status: "ok", activeTickets: [] },
      },
      expectedOutcome: "triage_in_progress",
      expectedOwner: "SUB_1",
    },
    {
      name: "newer build after coveredBuild assigns ownership to first post-fix submission",
      input: {
        state: {
          submissions: {
            SUB_1: { appBuild: "27" },
            SUB_3: { appBuild: "28" },
            SUB_4: { appBuild: "28" },
          },
          fingerprints: {
            [fp]: { submissionIds: ["SUB_1", "SUB_3", "SUB_4"], coveredBuild: "27", linearId: "MEAT-500" },
          },
        },
        fingerprint: fp,
        submissionId: "SUB_4",
        submissionBuild: "28",
        linear: { status: "ok", activeTickets: [] },
      },
      expectedOutcome: "triage_in_progress",
      expectedOwner: "SUB_3",
    },
    {
      name: "inherited Object.prototype key names are handled safely",
      input: {
        state: { submissions: {}, fingerprints: {} },
        fingerprint: "constructor",
        submissionId: "toString",
        submissionBuild: "27",
        linear: { status: "ok", activeTickets: [] },
      },
      expectedOutcome: "new_ticket_needed",
      expectedOwner: "toString",
    },
  ];

  for (const row of rows) {
    const decision = decideCrashTriage(row.input);
    assert.equal(decision.outcome, row.expectedOutcome, row.name);
    assert.equal(decision.ownerSubmissionId, row.expectedOwner, row.name);
  }
});

test("hasExactFingerprintLine matches dedicated line only and ignores passing mentions", () => {
  const fp = "ios-runningboard-0xdead10cc-aabbccdd11223344";
  assert.equal(hasExactFingerprintLine(`Summary\n\nCrash-Fingerprint: ${fp}\n`, fp), true);
  assert.equal(hasExactFingerprintLine(`Crash-Fingerprint: \`${fp}\``, fp), true);
  assert.equal(hasExactFingerprintLine(`Seen ${fp} while testing`, fp), false);
  assert.equal(hasExactFingerprintLine(`Note: Crash-Fingerprint: ${fp}`, fp), false);
  assert.equal(hasExactFingerprintLine(`Crash-Fingerprint: ${fp}-extra`, fp), false);
});

test("fetch subprocess is read-only, omits project token and email, and writes nothing to disk", async () => {
  const tempHome = makeTempDir();
  const requests = [];
  const asc = await startHttpServer((req, res) => {
    requests.push({ method: req.method, url: req.url });
    res.setHeader("Content-Type", "application/json");
    if (req.url === "/v1/betaFeedbackCrashSubmissions/SYNTH_FETCH_1?include=build") {
      res.end(
        JSON.stringify({
          data: {
            id: "SYNTH_FETCH_1",
            type: "betaFeedbackCrashSubmissions",
            attributes: {
              createdDate: "2026-12-30T11:35:56.887Z",
              osVersion: "27.3.1",
              deviceModel: "iPhone19_4",
              email: "tester@synthetic.example",
              comment: "SYNTHETIC_FETCH_COMMENT_SENTINEL",
            },
            relationships: { build: { data: { type: "builds", id: "build-27" } } },
          },
          included: [{ id: "build-27", type: "builds", attributes: { version: "27" } }],
        })
      );
      return;
    }
    if (req.url === "/v1/betaFeedbackCrashSubmissions/SYNTH_FETCH_1/crashLog") {
      res.end(
        JSON.stringify({
          data: { id: "log-1", type: "betaCrashLogs", attributes: { logText: SAMPLE_TEXT_DEAD10CC } },
        })
      );
      return;
    }
    res.statusCode = 404;
    res.end("{}");
  });

  try {
    const env = makeBaseEnv(tempHome, { ASC_API_BASE_URL: asc.url });
    const res = await runCliSubprocess(["fetch", "SYNTH_FETCH_1"], env);
    assert.equal(res.code, 0, res.stderr);
    assert.equal(res.stdout.includes(SYNTHETIC_POSTHOG_TOKEN), false);
    assert.equal(res.stdout.includes(SYNTHETIC_OTHER_POSTHOG_TOKEN), false);
    assert.equal(res.stdout.includes("tester@synthetic.example"), false);
    assert.equal(res.stdout.includes("SYNTHETIC_FETCH_COMMENT_SENTINEL"), false);

    const parsed = JSON.parse(res.stdout);
    assert.equal(parsed.submissionId, "SYNTH_FETCH_1");
    assert.equal(parsed.posthogProjectId, SYNTHETIC_POSTHOG_PROJECT_ID);
    assert.equal("api_key" in parsed.posthogEvent, false);
    assert.equal(parsed.posthogEvent.event, "$exception");
    assert.equal(parsed.posthogEvent.properties.$process_person_profile, false);
    assert.equal(parsed.posthogEvent.properties.$exception_level, "fatal");
    assert.equal(parsed.posthogEvent.properties.source, "testflight");
    assert.equal(fs.existsSync(path.join(tempHome, ".local", "share", "meatbox-crashes")), false);
    assert.equal(requests.every((r) => r.method === "GET"), true);
  } finally {
    await asc.close();
    fs.rmSync(tempHome, { recursive: true, force: true });
  }
});

test("ingest captures to PostHog with exact token selection, omits tester email and comment, sets private permissions, replays idempotently, and handles PostHog resolve", async () => {
  const tempHome = makeTempDir();
  const capturedEvents = [];
  let resolveMode = "found";
  let ascLog = SAMPLE_TEXT_DEAD10CC;

  const mockServer = await startHttpServer((req, res, rawBody) => {
    res.setHeader("Content-Type", "application/json");
    if (req.url === "/v1/betaFeedbackCrashSubmissions/SYNTH_INGEST_1?include=build") {
      res.end(
        JSON.stringify({
          data: {
            id: "SYNTH_INGEST_1",
            type: "betaFeedbackCrashSubmissions",
            attributes: {
              createdDate: "2026-12-30T11:35:56.887Z",
              osVersion: "27.3.1",
              deviceModel: "iPhone19_4",
              email: "private-tester@synthetic.example",
              comment: "SYNTHETIC_INGEST_COMMENT_SENTINEL",
            },
            relationships: { build: { data: { type: "builds", id: "build-27" } } },
          },
          included: [{ id: "build-27", type: "builds", attributes: { version: "27" } }],
        })
      );
      return;
    }
    if (req.url === "/v1/betaFeedbackCrashSubmissions/SYNTH_INGEST_1/crashLog") {
      res.end(JSON.stringify({ data: { id: "log-1", attributes: { logText: ascLog } } }));
      return;
    }
    if (req.url === "/i/v0/e/" && req.method === "POST") {
      capturedEvents.push(JSON.parse(rawBody));
      res.end(JSON.stringify({ status: 1 }));
      return;
    }
    if (req.url.startsWith(`/api/projects/${SYNTHETIC_POSTHOG_PROJECT_ID}/error_tracking/fingerprints/resolve/`)) {
      const parsedUrl = new URL(req.url, "http://127.0.0.1");
      const fp = parsedUrl.searchParams.get("fingerprint");
      if (resolveMode === "found") {
        res.end(JSON.stringify({ id: "fp-row-1", fingerprint: fp, issue_id: "ph-issue-uuid-1" }));
      } else if (resolveMode === "not_found") {
        res.statusCode = 404;
        res.end(JSON.stringify({ detail: "not found" }));
      } else if (resolveMode === "bad_json") {
        res.end("NOT_JSON_PH_SECRET_MARKER_888");
      }
      return;
    }
    if (req.url === "/graphql" && req.method === "POST") {
      res.end(
        JSON.stringify({
          data: { issues: { nodes: [], pageInfo: { hasNextPage: false, endCursor: null } } },
        })
      );
      return;
    }
    res.statusCode = 404;
    res.end("{}");
  });

  try {
    const env = makeBaseEnv(tempHome, {
      ASC_API_BASE_URL: mockServer.url,
      POSTHOG_CAPTURE_URL: `${mockServer.url}/i/v0/e/`,
      POSTHOG_API_BASE_URL: mockServer.url,
      POSTHOG_CLI_API_KEY: SYNTHETIC_POSTHOG_CLI_KEY,
      LINEAR_API_URL: `${mockServer.url}/graphql`,
      LINEAR_API_KEY: SYNTHETIC_LINEAR_KEY,
    });

    const first = await runCliSubprocess(["ingest", "SYNTH_INGEST_1"], env);
    assert.equal(first.code, 0, first.stderr);
    assert.equal(first.stdout.includes("private-tester@synthetic.example"), false);
    assert.equal(first.stdout.includes("SYNTHETIC_INGEST_COMMENT_SENTINEL"), false);
    assert.equal(capturedEvents.length, 1);

    const ev = capturedEvents[0];
    assert.equal(ev.api_key, SYNTHETIC_POSTHOG_TOKEN);
    assert.notEqual(ev.api_key, SYNTHETIC_OTHER_POSTHOG_TOKEN);
    assert.equal(ev.event, "$exception");
    assert.equal(ev.timestamp, "2026-12-30T04:18:31.480Z");
    assert.equal(ev.properties.$process_person_profile, false);
    assert.equal(ev.properties.$exception_level, "fatal");
    assert.equal(ev.properties.asc_submission_id, "SYNTH_INGEST_1");
    assert.equal(ev.properties.incident_id, "11111111-2222-3333-4444-555555555555");
    assert.equal(ev.properties.app_version, "0.2.1");
    assert.equal(ev.properties.app_build, "27");
    assert.equal(ev.properties.os_version, "iPhone OS 27.3.1 (24C101)");
    assert.equal(ev.properties.device_model, "iPhone19,4");
    assert.equal(ev.properties.process, "MeatboxiOS");
    assert.equal(ev.properties.termination_reason, "RUNNINGBOARD 0xdead10cc");
    assert.equal(ev.properties.exception_type, "EXC_CRASH (SIGKILL)");
    assert.equal(ev.properties.source, "testflight");
    assert.equal("tester_comment" in ev.properties, false);
    assert.equal(JSON.stringify(ev).includes("private-tester@synthetic.example"), false);
    assert.equal(JSON.stringify(ev).includes("SYNTHETIC_INGEST_COMMENT_SENTINEL"), false);

    const packet1 = JSON.parse(first.stdout);
    assert.equal(packet1.replayed, false);
    assert.equal(packet1.posthogCaptured, true);
    assert.equal(packet1.posthogIssueId, "ph-issue-uuid-1");
    assert.ok(packet1.posthogIssueUrl.endsWith("/error_tracking/ph-issue-uuid-1"));
    assert.equal(packet1.triage.outcome, "new_ticket_needed");

    const stateDir = path.join(tempHome, ".local", "share", "meatbox-crashes");
    const statePath = path.join(stateDir, "state.json");
    const logsDir = path.join(stateDir, "logs");
    const logPath = path.join(logsDir, "SYNTH_INGEST_1.crash");

    assert.equal(fs.statSync(stateDir).mode & 0o777, 0o700);
    assert.equal(fs.statSync(logsDir).mode & 0o777, 0o700);
    assert.equal(fs.statSync(statePath).mode & 0o777, 0o600);
    assert.equal(fs.statSync(logPath).mode & 0o777, 0o600);
    assert.equal(fs.readFileSync(statePath, "utf8").includes("private-tester@synthetic.example"), false);
    assert.equal(fs.readFileSync(statePath, "utf8").includes("SYNTHETIC_INGEST_COMMENT_SENTINEL"), false);

    ascLog = SAMPLE_SWIFT_CRASH_TEXT;
    resolveMode = "not_found";
    const replayNotFound = await runCliSubprocess(["ingest", "SYNTH_INGEST_1"], env);
    assert.equal(replayNotFound.code, 0, replayNotFound.stderr);
    assert.equal(capturedEvents.length, 1);
    const packet2 = JSON.parse(replayNotFound.stdout);
    assert.equal(packet2.replayed, true);
    assert.equal(packet2.posthogCaptured, false);
    assert.equal(packet2.fingerprint, packet1.fingerprint);
    assert.equal(packet2.posthogIssueUrl, null);

    resolveMode = "bad_json";
    const replayBadJson = await runCliSubprocess(["ingest", "SYNTH_INGEST_1"], env);
    assert.equal(replayBadJson.code, 0, replayBadJson.stderr);
    const packet3 = JSON.parse(replayBadJson.stdout);
    assert.equal(packet3.posthogIssueUrl, null);
    assert.match(packet3.posthogLookupError, /returned invalid JSON/);
    assert.equal(packet3.posthogLookupError.includes("NOT_JSON_PH_SECRET_MARKER_888"), false);

    const envNoCliKey = { ...env };
    delete envNoCliKey.POSTHOG_CLI_API_KEY;
    const replayNoKey = await runCliSubprocess(["ingest", "SYNTH_INGEST_1"], envNoCliKey);
    assert.equal(replayNoKey.code, 0, replayNoKey.stderr);
    const packet4 = JSON.parse(replayNoKey.stdout);
    assert.equal(packet4.posthogIssueUrl, null);
    assert.equal(packet4.posthogLookupError, null);

    const envUnsetMeatboxToken = { ...env };
    delete envUnsetMeatboxToken.MEATBOX_POSTHOG_PROJECT_TOKEN;
    const tempHome2 = makeTempDir();
    try {
      const sub2 = await ingestSubmission("SYNTH_INGEST_1", {
        env: { ...envUnsetMeatboxToken, HOME: tempHome2 },
      });
      assert.equal(sub2.posthogCaptured, true);
      const lastCaptured = capturedEvents[capturedEvents.length - 1];
      assert.notEqual(lastCaptured.api_key, SYNTHETIC_OTHER_POSTHOG_TOKEN);
    } finally {
      fs.rmSync(tempHome2, { recursive: true, force: true });
    }
  } finally {
    await mockServer.close();
    fs.rmSync(tempHome, { recursive: true, force: true });
  }
});

test("foreign state.json, foreign state.lock, and pre-existing logs/<id>.crash are refused without PostHog capture or modification", async () => {
  let posthogPosts = 0;
  const mockServer = await startHttpServer((req, res) => {
    res.setHeader("Content-Type", "application/json");
    if (req.url === "/i/v0/e/") {
      posthogPosts += 1;
      res.end(JSON.stringify({ status: 1 }));
      return;
    }
    if (req.url.includes("/crashLog")) {
      res.end(JSON.stringify({ data: { id: "log", attributes: { logText: SAMPLE_TEXT_DEAD10CC } } }));
      return;
    }
    if (req.url.includes("/betaFeedbackCrashSubmissions/")) {
      res.end(
        JSON.stringify({
          data: { id: "SYNTH_FOREIGN_1", attributes: { createdDate: "2026-12-30T11:00:00Z" } },
          included: [],
        })
      );
      return;
    }
    res.end(JSON.stringify({ data: { issues: { nodes: [], pageInfo: { hasNextPage: false } } } }));
  });

  try {
    const foreignStates = [
      '{"submissions":{},"fingerprints":{},"bigId":9007199254740993}\n',
      '{"app":"meatbox-crashes","version":1,"submissions":{},"fingerprints":{},"extra":9007199254740993}\n',
      '{"app":"other-app","version":1,"submissions":{},"fingerprints":{}}\n',
      '{"app":"meatbox-crashes","version":2,"submissions":{},"fingerprints":{}}\n',
      '{"app":"meatbox-crashes","version":1,"submissions":[],"fingerprints":{}}\n',
      "not-valid-json\n",
    ];
    for (const content of foreignStates) {
      const tempHome = makeTempDir();
      try {
        const stateDir = path.join(tempHome, ".local", "share", "meatbox-crashes");
        fs.mkdirSync(stateDir, { recursive: true });
        const statePath = path.join(stateDir, "state.json");
        fs.writeFileSync(statePath, content, "utf8");
        const env = makeBaseEnv(tempHome, {
          ASC_API_BASE_URL: mockServer.url,
          POSTHOG_CAPTURE_URL: `${mockServer.url}/i/v0/e/`,
          LINEAR_API_URL: `${mockServer.url}/graphql`,
        });
        const res = await runCliSubprocess(["ingest", "SYNTH_FOREIGN_1"], env);
        assert.notEqual(res.code, 0);
        assert.equal(fs.readFileSync(statePath, "utf8"), content);
        assert.equal(posthogPosts, 0);
      } finally {
        fs.rmSync(tempHome, { recursive: true, force: true });
      }
    }

    const foreignLocks = [
      { kind: "file", content: "unparseable foreign lock content\n" },
      { kind: "file", content: JSON.stringify({ app: "other-app", pid: getDeadPid(), createdAt: "2026-01-01T00:00:00Z" }) },
      { kind: "symlink" },
    ];
    for (const spec of foreignLocks) {
      const tempHome = makeTempDir();
      try {
        const stateDir = path.join(tempHome, ".local", "share", "meatbox-crashes");
        fs.mkdirSync(stateDir, { recursive: true });
        const lockPath = path.join(stateDir, "state.lock");
        if (spec.kind === "symlink") {
          const target = path.join(tempHome, "target.txt");
          fs.writeFileSync(target, "keep-me", "utf8");
          fs.symlinkSync(target, lockPath);
        } else {
          fs.writeFileSync(lockPath, spec.content, "utf8");
        }
        const env = makeBaseEnv(tempHome, {
          ASC_API_BASE_URL: mockServer.url,
          POSTHOG_CAPTURE_URL: `${mockServer.url}/i/v0/e/`,
          LINEAR_API_URL: `${mockServer.url}/graphql`,
        });
        const res = await runCliSubprocess(["ingest", "SYNTH_FOREIGN_1"], env);
        assert.notEqual(res.code, 0);
        assert.equal(posthogPosts, 0);
        if (spec.kind === "symlink") {
          assert.equal(fs.lstatSync(lockPath).isSymbolicLink(), true);
        } else {
          assert.equal(fs.readFileSync(lockPath, "utf8"), spec.content);
        }
      } finally {
        fs.rmSync(tempHome, { recursive: true, force: true });
      }
    }

    const tempHomeLog = makeTempDir();
    try {
      const logsDir = path.join(tempHomeLog, ".local", "share", "meatbox-crashes", "logs");
      fs.mkdirSync(logsDir, { recursive: true });
      const foreignLogPath = path.join(logsDir, "SYNTH_FOREIGN_1.crash");
      const foreignLogContent = "FOREIGN CRASH FILE DO NOT TOUCH\n";
      fs.writeFileSync(foreignLogPath, foreignLogContent, "utf8");
      const env = makeBaseEnv(tempHomeLog, {
        ASC_API_BASE_URL: mockServer.url,
        POSTHOG_CAPTURE_URL: `${mockServer.url}/i/v0/e/`,
        LINEAR_API_URL: `${mockServer.url}/graphql`,
      });
      const run1 = await runCliSubprocess(["ingest", "SYNTH_FOREIGN_1"], env);
      const run2 = await runCliSubprocess(["ingest", "SYNTH_FOREIGN_1"], env);
      assert.notEqual(run1.code, 0);
      assert.notEqual(run2.code, 0);
      assert.equal(posthogPosts, 0);
      assert.equal(fs.readFileSync(foreignLogPath, "utf8"), foreignLogContent);
    } finally {
      fs.rmSync(tempHomeLog, { recursive: true, force: true });
    }
  } finally {
    await mockServer.close();
  }
});

test("subprocess kill-before-post, kill-after-post-before-save, concurrent ingests, and concurrent dead-lock reclaim", async () => {
  const tempHomeKill = makeTempDir();
  const captured = [];
  let killChildPid = null;
  let killStage = null;

  const mockServer = await startHttpServer(async (req, res, rawBody) => {
    res.setHeader("Content-Type", "application/json");
    if (req.url.includes("?include=build")) {
      const id = req.url.split("/")[3].split("?")[0];
      res.end(
        JSON.stringify({
          data: { id, attributes: { createdDate: "2026-12-30T11:00:00Z" } },
          included: [{ id: "b27", type: "builds", attributes: { version: "27" } }],
        })
      );
      return;
    }
    if (req.url.endsWith("/crashLog")) {
      if (killStage === "before_post" && killChildPid) {
        const pid = killChildPid;
        killChildPid = null;
        killStage = null;
        process.kill(pid, "SIGKILL");
        await new Promise((r) => setTimeout(r, 100));
        return;
      }
      res.end(JSON.stringify({ data: { id: "log", attributes: { logText: SAMPLE_TEXT_DEAD10CC } } }));
      return;
    }
    if (req.url === "/i/v0/e/" && req.method === "POST") {
      captured.push(JSON.parse(rawBody));
      res.end(JSON.stringify({ status: 1 }));
      return;
    }
    if (req.url === "/graphql" && req.method === "POST") {
      if (killStage === "after_post_before_save" && killChildPid) {
        const pid = killChildPid;
        killChildPid = null;
        killStage = null;
        process.kill(pid, "SIGKILL");
        await new Promise((r) => setTimeout(r, 100));
        return;
      }
      await new Promise((r) => setTimeout(r, 30));
      res.end(
        JSON.stringify({
          data: { issues: { nodes: [], pageInfo: { hasNextPage: false, endCursor: null } } },
        })
      );
      return;
    }
    res.statusCode = 404;
    res.end("{}");
  });

  try {
    const envKill = makeBaseEnv(tempHomeKill, {
      ASC_API_BASE_URL: mockServer.url,
      POSTHOG_CAPTURE_URL: `${mockServer.url}/i/v0/e/`,
      LINEAR_API_URL: `${mockServer.url}/graphql`,
      LINEAR_API_KEY: SYNTHETIC_LINEAR_KEY,
    });

    killStage = "before_post";
    const killedBefore = await new Promise((resolve, reject) => {
      const child = spawn(process.execPath, [CLI_PATH, "ingest", "SYNTH_KILL_1"], {
        env: envKill,
        stdio: ["ignore", "pipe", "pipe"],
      });
      killChildPid = child.pid;
      child.on("error", reject);
      child.on("close", (code, signal) => resolve({ code, signal }));
    });
    assert.equal(killedBefore.signal, "SIGKILL");
    assert.equal(captured.length, 0);

    killStage = "after_post_before_save";
    const killedAfter = await new Promise((resolve, reject) => {
      const child = spawn(process.execPath, [CLI_PATH, "ingest", "SYNTH_KILL_1"], {
        env: envKill,
        stdio: ["ignore", "pipe", "pipe"],
      });
      killChildPid = child.pid;
      child.on("error", reject);
      child.on("close", (code, signal) => resolve({ code, signal }));
    });
    assert.equal(killedAfter.signal, "SIGKILL");
    assert.equal(captured.length, 1);

    const recovered = await runCliSubprocess(["ingest", "SYNTH_KILL_1"], envKill);
    assert.equal(recovered.code, 0, recovered.stderr);
    assert.equal(captured.length, 2);
    assert.equal(captured[0].uuid, captured[1].uuid);
    assert.equal(captured[0].distinct_id, captured[1].distinct_id);
    assert.equal(captured[0].timestamp, captured[1].timestamp);

    const tempHomeConc = makeTempDir();
    try {
      const stateDir = path.join(tempHomeConc, ".local", "share", "meatbox-crashes");
      fs.mkdirSync(stateDir, { recursive: true, mode: 0o700 });
      const deadLockPath = path.join(stateDir, "state.lock");
      fs.writeFileSync(
        deadLockPath,
        `${JSON.stringify({ app: "meatbox-crashes", pid: getDeadPid(), createdAt: "2026-12-30T00:00:00.000Z" })}\n`,
        { mode: 0o600 }
      );

      const envConc = makeBaseEnv(tempHomeConc, {
        ASC_API_BASE_URL: mockServer.url,
        POSTHOG_CAPTURE_URL: `${mockServer.url}/i/v0/e/`,
        LINEAR_API_URL: `${mockServer.url}/graphql`,
        LINEAR_API_KEY: SYNTHETIC_LINEAR_KEY,
      });

      const subIds = ["SYNTH_CONC_1", "SYNTH_CONC_2", "SYNTH_CONC_3", "SYNTH_CONC_1"];
      const results = await Promise.all(
        subIds.map((id) => runCliSubprocess(["ingest", id], envConc))
      );
      for (const r of results) {
        assert.equal(r.code, 0, r.stderr);
      }
      const packets = results.map((r) => JSON.parse(r.stdout));
      const uniqueFingerprints = new Set(packets.map((p) => p.fingerprint));
      assert.equal(uniqueFingerprints.size, 1);

      const distinctOwners = new Set(
        packets.filter((p) => p.triage.outcome === "new_ticket_needed").map((p) => p.submissionId)
      );
      assert.equal(distinctOwners.size, 1);

      const savedState = JSON.parse(fs.readFileSync(path.join(stateDir, "state.json"), "utf8"));
      assert.equal(Object.keys(savedState.submissions).sort().join(","), "SYNTH_CONC_1,SYNTH_CONC_2,SYNTH_CONC_3");
      assert.equal(fs.existsSync(deadLockPath), false);
    } finally {
      fs.rmSync(tempHomeConc, { recursive: true, force: true });
    }
  } finally {
    await mockServer.close();
    fs.rmSync(tempHomeKill, { recursive: true, force: true });
  }
});

test("Linear pagination + exact fingerprint dedupe, record-ticket semantics, and sweep isolation", async () => {
  const tempHome = makeTempDir();
  const fpDead = computeCrashFingerprint(parseAppleCrashLog(SAMPLE_TEXT_DEAD10CC)).fingerprint;
  const fpSwift = computeCrashFingerprint(parseAppleCrashLog(SAMPLE_SWIFT_CRASH_TEXT)).fingerprint;
  const ingestOrder = [];
  let linearMode = "paginated";

  const mockServer = await startHttpServer((req, res, rawBody) => {
    res.setHeader("Content-Type", "application/json");
    if (req.url === `/v1/apps/${SYNTHETIC_APP_ID}/betaFeedbackCrashSubmissions`) {
      res.end(
        JSON.stringify({
          data: [
            { id: "SYNTH_SWEEP_3", attributes: { createdDate: "2026-12-30T03:00:00Z" } },
            { id: "SYNTH_SWEEP_1", attributes: { createdDate: "2026-12-30T01:00:00Z" } },
          ],
          links: { next: `/v1/apps/${SYNTHETIC_APP_ID}/betaFeedbackCrashSubmissions?page=2` },
        })
      );
      return;
    }
    if (req.url === `/v1/apps/${SYNTHETIC_APP_ID}/betaFeedbackCrashSubmissions?page=2`) {
      res.end(
        JSON.stringify({
          data: [
            { id: "SYNTH_SWEEP_FAIL", attributes: { createdDate: "2026-12-30T02:00:00Z" } },
            { id: "SYNTH_SWEEP_2", attributes: { createdDate: "2026-12-30T02:30:00Z" } },
          ],
          links: {},
        })
      );
      return;
    }
    if (req.url === "/v1/betaFeedbackCrashSubmissions/SYNTH_SWEEP_FAIL?include=build") {
      res.statusCode = 500;
      res.end("PROVIDER_SECRET_BODY_DO_NOT_LEAK");
      return;
    }
    if (req.url.includes("/betaFeedbackCrashSubmissions/") && req.url.includes("?include=build")) {
      const id = req.url.split("/")[3].split("?")[0];
      ingestOrder.push(id);
      const build = id === "SYNTH_SWEEP_3" ? "28" : "27";
      res.end(
        JSON.stringify({
          data: { id, attributes: { createdDate: "2026-12-30T01:00:00Z" } },
          included: [{ id: `b${build}`, type: "builds", attributes: { version: build } }],
        })
      );
      return;
    }
    if (req.url.endsWith("/crashLog")) {
      const id = req.url.split("/")[3];
      const log = id === "SYNTH_SWEEP_2" ? SAMPLE_SWIFT_CRASH_TEXT : SAMPLE_TEXT_DEAD10CC;
      res.end(JSON.stringify({ data: { id: "log", attributes: { logText: log } } }));
      return;
    }
    if (req.url === "/i/v0/e/" && req.method === "POST") {
      res.end(JSON.stringify({ status: 1 }));
      return;
    }
    if (req.url === "/graphql" && req.method === "POST") {
      const parsed = JSON.parse(rawBody);
      if (linearMode === "gql_error") {
        res.end(JSON.stringify({ errors: [{ message: "LINEAR_SECRET_GQL_MARKER" }] }));
        return;
      }
      if (linearMode === "bad_json") {
        res.end("LINEAR_BAD_JSON_MARKER");
        return;
      }
      const after = parsed.variables?.after || null;
      if (!after) {
        res.end(
          JSON.stringify({
            data: {
              issues: {
                nodes: [
                  {
                    id: "iss-1",
                    identifier: "MEAT-701",
                    title: "Passing mention only",
                    description: `Not dedicated: ${fpDead}`,
                    url: "https://linear.invalid/MEAT-701",
                    state: { name: "In Progress", type: "started" },
                  },
                ],
                pageInfo: { hasNextPage: true, endCursor: "cursor-2" },
              },
            },
          })
        );
      } else {
        res.end(
          JSON.stringify({
            data: {
              issues: {
                nodes: [
                  {
                    id: "iss-2",
                    identifier: "MEAT-702",
                    title: "Swift crash ticket on page 2",
                    description: `Details\n\nCrash-Fingerprint: ${fpSwift}\n`,
                    url: "https://linear.invalid/MEAT-702",
                    state: { name: "Todo", type: "unstarted" },
                  },
                ],
                pageInfo: { hasNextPage: false, endCursor: null },
              },
            },
          })
        );
      }
      return;
    }
    res.statusCode = 404;
    res.end("{}");
  });

  try {
    const env = makeBaseEnv(tempHome, {
      ASC_API_BASE_URL: mockServer.url,
      POSTHOG_CAPTURE_URL: `${mockServer.url}/i/v0/e/`,
      LINEAR_API_URL: `${mockServer.url}/graphql`,
      LINEAR_API_KEY: SYNTHETIC_LINEAR_KEY,
    });

    const firstSweep = await runCliSubprocess(["sweep", "--limit", "3"], env);
    assert.equal(firstSweep.code, 1);
    assert.equal(firstSweep.stdout.includes("PROVIDER_SECRET_BODY_DO_NOT_LEAK"), false);
    const sweepDoc1 = JSON.parse(firstSweep.stdout);
    assert.equal(sweepDoc1.totalListed, 4);
    assert.equal(sweepDoc1.unseenCount, 4);
    assert.equal(sweepDoc1.attemptedCount, 3);
    assert.deepEqual(
      sweepDoc1.ingested.map((p) => p.submissionId),
      ["SYNTH_SWEEP_1", "SYNTH_SWEEP_2"]
    );
    assert.equal(sweepDoc1.errors.length, 1);
    assert.equal(sweepDoc1.errors[0].submissionId, "SYNTH_SWEEP_FAIL");
    assert.equal(sweepDoc1.ingested[0].triage.outcome, "new_ticket_needed");
    assert.equal(sweepDoc1.ingested[1].triage.outcome, "active_ticket");
    assert.equal(sweepDoc1.ingested[1].triage.activeTicket.identifier, "MEAT-702");
    assert.deepEqual(
      sweepDoc1.uncoveredFingerprints.map((u) => u.fingerprint),
      [fpDead]
    );

    const secondSweep = await runCliSubprocess(["sweep", "--limit", "2"], env);
    assert.equal(secondSweep.code, 1);
    const sweepDoc2 = JSON.parse(secondSweep.stdout);
    assert.equal(sweepDoc2.totalListed, 4);
    assert.equal(sweepDoc2.unseenCount, 2);
    assert.equal(sweepDoc2.attemptedCount, 2);
    assert.deepEqual(
      sweepDoc2.ingested.map((p) => p.submissionId),
      ["SYNTH_SWEEP_3"]
    );
    assert.deepEqual(
      sweepDoc2.errors.map((e) => e.submissionId),
      ["SYNTH_SWEEP_FAIL"]
    );

    const unknownRecord = await runCliSubprocess(["record-ticket", "SYNTH_UNKNOWN", "MEAT-800"], env);
    assert.notEqual(unknownRecord.code, 0);

    const rec1 = await runCliSubprocess(
      ["record-ticket", "SYNTH_SWEEP_1", "MEAT-800", "--posthog-issue-id", "ph-1", "--run-id", "run-1"],
      env
    );
    assert.equal(rec1.code, 0, rec1.stderr);
    const recDoc1 = JSON.parse(rec1.stdout);
    assert.equal(recDoc1.coveredBuild, "27");
    assert.equal(recDoc1.posthogIssueId, "ph-1");
    assert.equal(recDoc1.runId, "run-1");

    const rec2 = await runCliSubprocess(["record-ticket", "SYNTH_SWEEP_1", "MEAT-800"], env);
    assert.equal(rec2.code, 0, rec2.stderr);
    const recDoc2 = JSON.parse(rec2.stdout);
    assert.equal(recDoc2.posthogIssueId, "ph-1");
    assert.equal(recDoc2.runId, "run-1");

    const rec3 = await runCliSubprocess(["record-ticket", "SYNTH_SWEEP_1", "MEAT-801"], env);
    assert.equal(rec3.code, 0, rec3.stderr);
    const recDoc3 = JSON.parse(rec3.stdout);
    assert.equal(recDoc3.linearId, "MEAT-801");
    assert.equal(recDoc3.posthogIssueId, "ph-1");
    assert.equal(recDoc3.runId, null);

    linearMode = "gql_error";
    const gqlErrRes = await runCliSubprocess(["ingest", "SYNTH_SWEEP_1"], env);
    assert.equal(gqlErrRes.code, 0, gqlErrRes.stderr);
    const gqlPacket = JSON.parse(gqlErrRes.stdout);
    assert.equal(gqlPacket.triage.outcome, "linear_unknown");
    assert.equal(gqlPacket.linear.error, "Linear GraphQL returned errors");
    assert.equal(gqlErrRes.stdout.includes("LINEAR_SECRET_GQL_MARKER"), false);

    linearMode = "bad_json";
    const badJsonRes = await runCliSubprocess(["ingest", "SYNTH_SWEEP_1"], env);
    assert.equal(badJsonRes.code, 0, badJsonRes.stderr);
    const badJsonPacket = JSON.parse(badJsonRes.stdout);
    assert.equal(badJsonPacket.triage.outcome, "linear_unknown");
    assert.match(badJsonPacket.linear.error, /returned invalid JSON/);
    assert.equal(badJsonRes.stdout.includes("LINEAR_BAD_JSON_MARKER"), false);

    const envNoLinear = { ...env };
    delete envNoLinear.LINEAR_API_KEY;
    const noLinearRes = await runCliSubprocess(["ingest", "SYNTH_SWEEP_1"], envNoLinear);
    assert.equal(noLinearRes.code, 0, noLinearRes.stderr);
    assert.equal(JSON.parse(noLinearRes.stdout).triage.outcome, "linear_unknown");
  } finally {
    await mockServer.close();
    fs.rmSync(tempHome, { recursive: true, force: true });
  }
});

test("enroll creates and updates webhook across pages, preserves unrelated webhooks, and never prints secrets or URL tokens", async () => {
  const tempHome = makeTempDir();
  const webhookTokenPath = "/hooks/secret-token-xyz-999?sig=secretquery";
  const webhookUrl = `https://hooks.synthetic.invalid${webhookTokenPath}`;
  const webhooks = [
    {
      id: "wh-unrelated",
      type: "webhooks",
      attributes: {
        url: "https://other.synthetic.invalid/unrelated",
        enabled: true,
        eventTypes: ["APP_STORE_VERSION_APP_VERSION_STATE_UPDATED"],
      },
    },
  ];
  const writes = [];

  const mockServer = await startHttpServer((req, res, rawBody) => {
    res.setHeader("Content-Type", "application/json");
    if (req.url === `/v1/apps/${SYNTHETIC_APP_ID}/webhooks` && req.method === "GET") {
      res.end(
        JSON.stringify({
          data: [webhooks[0]],
          links: { next: `/v1/apps/${SYNTHETIC_APP_ID}/webhooks?page=2` },
        })
      );
      return;
    }
    if (req.url === `/v1/apps/${SYNTHETIC_APP_ID}/webhooks?page=2` && req.method === "GET") {
      res.end(JSON.stringify({ data: webhooks.slice(1), links: {} }));
      return;
    }
    if (req.url === "/v1/webhooks" && req.method === "POST") {
      const body = JSON.parse(rawBody);
      writes.push({ method: "POST", body });
      const created = { id: "wh-created-1", type: "webhooks", attributes: body.data.attributes };
      webhooks.push(created);
      res.statusCode = 201;
      res.end(JSON.stringify({ data: created }));
      return;
    }
    if (req.url === "/v1/webhooks/wh-created-1" && req.method === "PATCH") {
      const body = JSON.parse(rawBody);
      writes.push({ method: "PATCH", body });
      webhooks[1] = { id: "wh-created-1", type: "webhooks", attributes: body.data.attributes };
      res.end(JSON.stringify({ data: webhooks[1] }));
      return;
    }
    res.statusCode = 404;
    res.end("{}");
  });

  try {
    const env = makeBaseEnv(tempHome, {
      ASC_API_BASE_URL: mockServer.url,
      IOS_CRASH_WEBHOOK_URL: webhookUrl,
      IOS_CRASH_WEBHOOK_SECRET: SYNTHETIC_WEBHOOK_SECRET,
    });

    const created = await runCliSubprocess(["enroll"], env);
    assert.equal(created.code, 0, created.stderr);
    assert.equal(created.stdout.includes(SYNTHETIC_WEBHOOK_SECRET), false);
    assert.equal(created.stdout.includes("secret-token-xyz-999"), false);
    assert.equal(created.stdout.includes("secretquery"), false);
    const createdDoc = JSON.parse(created.stdout);
    assert.equal(createdDoc.action, "created");
    assert.equal(createdDoc.webhookId, "wh-created-1");
    assert.equal(createdDoc.webhookOrigin, "https://hooks.synthetic.invalid");
    assert.deepEqual(createdDoc.eventTypes, ["BETA_FEEDBACK_CRASH_SUBMISSION_CREATED"]);

    const updated = await runCliSubprocess(["enroll"], env);
    assert.equal(updated.code, 0, updated.stderr);
    assert.equal(updated.stdout.includes(SYNTHETIC_WEBHOOK_SECRET), false);
    assert.equal(updated.stdout.includes("secret-token-xyz-999"), false);
    const updatedDoc = JSON.parse(updated.stdout);
    assert.equal(updatedDoc.action, "updated");
    assert.equal(updatedDoc.webhookId, "wh-created-1");

    assert.equal(writes.length, 2);
    assert.equal(writes[0].method, "POST");
    assert.equal(writes[1].method, "PATCH");
    assert.equal(webhooks[0].id, "wh-unrelated");
    assert.equal(webhooks[0].attributes.url, "https://other.synthetic.invalid/unrelated");
  } finally {
    await mockServer.close();
    fs.rmSync(tempHome, { recursive: true, force: true });
  }
});

test("security: redirect refusal, origin pinning, invalid IDs, and error body/parser omission", async () => {
  const tempHome = makeTempDir();
  let sinkHits = 0;
  const sinkServer = await startHttpServer((req, res) => {
    sinkHits += 1;
    res.end("{}");
  });

  let mode = "post_307";
  const secretBodyMarker = "TOP_SECRET_MARKER_422_XYZ";
  const webhookUrl = "https://hooks.synthetic.invalid/tok/SECRET_URL_TOKEN_422";

  const mockAsc = await startHttpServer((req, res) => {
    if (req.url === `/v1/apps/${SYNTHETIC_APP_ID}/webhooks` && req.method === "GET") {
      if (mode === "patch_302") {
        res.setHeader("Content-Type", "application/json");
        res.end(
          JSON.stringify({
            data: [{ id: "wh-1", type: "webhooks", attributes: { url: webhookUrl } }],
          })
        );
        return;
      }
      if (mode === "off_origin_next") {
        res.setHeader("Content-Type", "application/json");
        res.end(
          JSON.stringify({
            data: [],
            links: { next: `${sinkServer.url}/v1/apps/${SYNTHETIC_APP_ID}/webhooks?page=2` },
          })
        );
        return;
      }
      if (mode === "bad_json_200") {
        res.setHeader("Content-Type", "application/json");
        res.end(`BROKEN_JSON_${secretBodyMarker}`);
        return;
      }
      res.setHeader("Content-Type", "application/json");
      res.end(JSON.stringify({ data: [] }));
      return;
    }

    if (req.url === "/v1/webhooks" && req.method === "POST") {
      if (mode === "post_307") {
        res.statusCode = 307;
        res.setHeader("Location", `${sinkServer.url}/stolen`);
        res.end();
        return;
      }
      if (mode === "http_422") {
        res.statusCode = 422;
        res.setHeader("Content-Type", "application/json");
        res.end(
          JSON.stringify({
            errors: [
              {
                detail: `${secretBodyMarker} https:\\/\\/hooks.synthetic.invalid\\/tok\\/SECRET_URL_TOKEN_422 ${SYNTHETIC_WEBHOOK_SECRET}`,
              },
            ],
          })
        );
        return;
      }
    }

    if (req.url === "/v1/webhooks/wh-1" && req.method === "PATCH" && mode === "patch_302") {
      res.statusCode = 302;
      res.setHeader("Location", `${sinkServer.url}/stolen-patch`);
      res.end();
      return;
    }

    res.statusCode = 404;
    res.end("{}");
  });

  try {
    const env = makeBaseEnv(tempHome, {
      ASC_API_BASE_URL: mockAsc.url,
      IOS_CRASH_WEBHOOK_URL: webhookUrl,
      IOS_CRASH_WEBHOOK_SECRET: SYNTHETIC_WEBHOOK_SECRET,
    });

    mode = "post_307";
    await assert.rejects(() => enrollWebhook({ env }), /request failed/);
    assert.equal(sinkHits, 0);

    mode = "patch_302";
    await assert.rejects(() => enrollWebhook({ env }), /request failed/);
    assert.equal(sinkHits, 0);

    mode = "off_origin_next";
    await assert.rejects(() => enrollWebhook({ env }), /origin mismatch/);
    assert.equal(sinkHits, 0);

    mode = "http_422";
    const res422 = await runCliSubprocess(["enroll"], env);
    assert.notEqual(res422.code, 0);
    assert.match(res422.stderr, /App Store Connect POST \/v1\/webhooks failed with HTTP 422/);
    assert.equal(res422.stderr.includes(secretBodyMarker), false);
    assert.equal(res422.stderr.includes("SECRET_URL_TOKEN_422"), false);
    assert.equal(res422.stderr.includes(SYNTHETIC_WEBHOOK_SECRET), false);

    mode = "bad_json_200";
    const resBadJson = await runCliSubprocess(["enroll"], env);
    assert.notEqual(resBadJson.code, 0);
    assert.match(resBadJson.stderr, /returned invalid JSON/);
    assert.equal(resBadJson.stderr.includes(secretBodyMarker), false);

    const invalidIds = ["../escape", "a/b", "a\\b", "sub?x=1", "sub#frag", "sub%2f1", "sub 1", "sub\n1"];
    for (const badId of invalidIds) {
      await assert.rejects(() => fetchSubmission(badId, { env }), /Invalid submission ID/);
      await assert.rejects(() => ingestSubmission(badId, { env }), /Invalid submission ID/);
      await assert.rejects(() => recordTicket(badId, "MEAT-1", { env }), /Invalid submission ID/);
    }
    assert.equal(sinkHits, 0);

    const redirectAll = await startHttpServer((req, res) => {
      if (req.url === "/v1/betaFeedbackCrashSubmissions/SYNTH_REDIR?include=build") {
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify({ data: { id: "SYNTH_REDIR", attributes: {} }, included: [] }));
        return;
      }
      if (req.url === "/v1/betaFeedbackCrashSubmissions/SYNTH_REDIR/crashLog") {
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify({ data: { id: "log", attributes: { logText: SAMPLE_TEXT_DEAD10CC } } }));
        return;
      }
      res.statusCode = 307;
      res.setHeader("Location", `${sinkServer.url}/redirected`);
      res.end();
    });
    try {
      const envPhRedir = makeBaseEnv(tempHome, {
        ASC_API_BASE_URL: redirectAll.url,
        POSTHOG_CAPTURE_URL: `${redirectAll.url}/i/v0/e/`,
        LINEAR_API_URL: `${redirectAll.url}/graphql`,
        LINEAR_API_KEY: SYNTHETIC_LINEAR_KEY,
      });
      await assert.rejects(() => ingestSubmission("SYNTH_REDIR", { env: envPhRedir }), /request failed/);
      assert.equal(sinkHits, 0);
    } finally {
      await redirectAll.close();
    }
  } finally {
    await mockAsc.close();
    await sinkServer.close();
    fs.rmSync(tempHome, { recursive: true, force: true });
  }
});
