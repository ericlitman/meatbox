#!/usr/bin/env node

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';

export const DEFAULT_APP_ID = '6849857469';
export const DEFAULT_ASC_API_BASE_URL = 'https://api.appstoreconnect.apple.com';
export const DEFAULT_POSTHOG_CAPTURE_URL = 'https://us.i.posthog.com/i/v0/e/';
export const DEFAULT_POSTHOG_API_BASE_URL = 'https://us.posthog.com';
export const DEFAULT_POSTHOG_PROJECT_ID = '836202';
export const DEFAULT_POSTHOG_PROJECT_TOKEN = 'phc_uEUz8WQBXmMnTVowkRJguFvgDo3XoYZqJmFaby8XJD38';
export const DEFAULT_LINEAR_API_URL = 'https://api.linear.app/graphql';
export const WEBHOOK_EVENT_TYPE = 'BETA_FEEDBACK_CRASH_SUBMISSION_CREATED';
export const WEBHOOK_NAME = 'Meatbox iOS TestFlight Crashes';
export const IN_APP_IMAGES = new Set([
  'MeatboxiOS',
  'MeatboxNotificationService',
  'MeatboxWidgets',
]);

const MAX_POSTHOG_ISSUE_TEXT_LENGTH = 255;
const LOCK_STALE_MS = 60_000;
const LOCK_TIMEOUT_MS = 30_000;

export function defaultStateDir() {
  return path.join(os.homedir(), '.local', 'share', 'meatbox-crashes');
}

export function parseAppleTimestamp(raw) {
  if (typeof raw !== 'string') {
    return null;
  }
  const trimmed = raw.trim();
  if (!trimmed) {
    return null;
  }
  const match = trimmed.match(
    /^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})(?:\.(\d+))?\s*([+-]\d{2}:?\d{2}|Z)?$/,
  );
  if (match) {
    const [, datePart, timePart, fracPart, rawTz] = match;
    const msPart = fracPart ? `.${fracPart.slice(0, 3).padEnd(3, '0')}` : '';
    let tzPart = 'Z';
    if (rawTz && rawTz !== 'Z') {
      tzPart = rawTz.includes(':') ? rawTz : `${rawTz.slice(0, 3)}:${rawTz.slice(3)}`;
    }
    const parsed = new Date(`${datePart}T${timePart}${msPart}${tzPart}`);
    if (!Number.isNaN(parsed.getTime())) {
      return parsed.toISOString();
    }
  }
  const fallback = new Date(trimmed);
  return Number.isNaN(fallback.getTime()) ? null : fallback.toISOString();
}

function parseVersionHeader(raw, fallbackBuild) {
  if (typeof raw !== 'string' || !raw.trim()) {
    return { appVersion: null, appBuild: fallbackBuild ?? null };
  }
  const trimmed = raw.trim();
  const match = trimmed.match(/^(\S+)\s+\(([^)]+)\)$/);
  if (match) {
    return { appVersion: match[1], appBuild: match[2].trim() || fallbackBuild || null };
  }
  return { appVersion: trimmed, appBuild: fallbackBuild ?? null };
}

function parseProcessHeader(raw) {
  if (typeof raw !== 'string' || !raw.trim()) {
    return { process: null, pid: null };
  }
  const trimmed = raw.trim();
  const match = trimmed.match(/^(.*?)\s*\[(\d+)\]\s*$/);
  if (match) {
    return { process: match[1].trim() || null, pid: Number.parseInt(match[2], 10) };
  }
  return { process: trimmed, pid: null };
}

function parseBinaryImages(lines) {
  const images = new Map();
  const startIdx = lines.findIndex((line) => /^Binary Images:\s*$/.test(line));
  if (startIdx < 0) {
    return images;
  }
  for (let i = startIdx + 1; i < lines.length; i += 1) {
    const line = lines[i];
    if (!line.trim() || line.trim() === 'EOF') {
      if (images.size > 0) {
        break;
      }
      continue;
    }
    const match =
      line.match(
        /^\s*(0x[0-9a-fA-F]+)\s*-\s*(0x[0-9a-fA-F]+)\s+\+?(.+?)\s+(?:arm64\S*|armv7\S*|x86_64\S*|i386|\?\?\?)\s+<[^>]+>/,
      ) || line.match(/^\s*(0x[0-9a-fA-F]+)\s*-\s*(0x[0-9a-fA-F]+)\s+\+?(\S+)\s+/);
    if (!match) {
      continue;
    }
    const loadAddress = BigInt(match[1]);
    const endAddress = BigInt(match[2]);
    const name = match[3].trim();
    if (!images.has(name)) {
      images.set(name, { loadAddress, endAddress });
    }
  }
  return images;
}

function parseInAppFrameDetail(detail) {
  let working = detail.trim();
  if (!working) {
    return {};
  }
  let filename;
  let lineno;
  const sourceMatch = working.match(/^(.*?)\s+\(([^()]+):(\d+)\)$/);
  if (sourceMatch) {
    working = sourceMatch[1].trim();
    filename = sourceMatch[2].trim();
    lineno = Number.parseInt(sourceMatch[3], 10);
  }
  let symbolOffset;
  const offsetMatch = working.match(/^(.*?)\s+\+\s+(\d+)$/);
  if (offsetMatch) {
    working = offsetMatch[1].trim();
    symbolOffset = Number.parseInt(offsetMatch[2], 10);
  }
  if (/^0x[0-9a-fA-F]+$/.test(working)) {
    return {
      ...(symbolOffset !== undefined ? { rawImageOffset: symbolOffset } : {}),
    };
  }
  return {
    ...(working ? { symbol: working } : {}),
    ...(symbolOffset !== undefined ? { symbolOffset } : {}),
    ...(filename ? { filename } : {}),
    ...(lineno !== undefined ? { lineno } : {}),
  };
}

function parseTextFrame(line, binaryImages) {
  const match = line.match(/^\s*(\d+)\s+(.+?)\s+(0x[0-9a-fA-F]+)(?:\s+(.*))?$/);
  if (!match) {
    return null;
  }
  const index = Number.parseInt(match[1], 10);
  const image = match[2].trim();
  const address = match[3];
  const detail = (match[4] || '').trim();
  const inApp = IN_APP_IMAGES.has(image);

  let imageOffset;
  const binaryImage = binaryImages.get(image);
  if (binaryImage) {
    const diff = BigInt(address) - binaryImage.loadAddress;
    if (diff >= 0n) {
      imageOffset = Number(diff);
    }
  } else {
    const rawOffsetMatch = detail.match(/^0x[0-9a-fA-F]+\s*\+\s*(\d+)$/);
    if (rawOffsetMatch) {
      imageOffset = Number.parseInt(rawOffsetMatch[1], 10);
    }
  }

  // Apple's iOS 27.3.1 TestFlight symbolicator attaches MeatboxiOS symbols to system dylibs.
  if (!inApp) {
    return {
      index,
      image,
      address,
      in_app: false,
      ...(imageOffset !== undefined ? { imageOffset } : {}),
    };
  }

  const parsedDetail = parseInAppFrameDetail(detail);
  const resolvedOffset =
    imageOffset !== undefined ? imageOffset : parsedDetail.rawImageOffset;
  const frame = {
    index,
    image,
    address,
    in_app: true,
    ...(resolvedOffset !== undefined ? { imageOffset: resolvedOffset } : {}),
    ...(parsedDetail.symbol ? { symbol: parsedDetail.symbol } : {}),
    ...(parsedDetail.symbolOffset !== undefined
      ? { symbolOffset: parsedDetail.symbolOffset }
      : {}),
    ...(parsedDetail.filename ? { filename: parsedDetail.filename } : {}),
    ...(parsedDetail.lineno !== undefined ? { lineno: parsedDetail.lineno } : {}),
  };
  return frame;
}

function parseIpsTerminationReason(termination) {
  if (!termination) {
    return null;
  }
  if (typeof termination === 'string') {
    return termination.trim() || null;
  }
  const parts = [];
  if (termination.namespace) {
    parts.push(String(termination.namespace).trim());
  }
  if (typeof termination.indicator === 'string' && termination.indicator.trim()) {
    parts.push(termination.indicator.trim());
  } else if (typeof termination.code === 'number') {
    const hex = termination.code >= 0x1000 ? `0x${termination.code.toString(16)}` : String(termination.code);
    parts.push(hex);
  } else if (typeof termination.code === 'string' && termination.code.trim()) {
    parts.push(termination.code.trim());
  }
  if (parts.length > 0) {
    return parts.join(' ');
  }
  if (Array.isArray(termination.reasons) && termination.reasons.length > 0) {
    return String(termination.reasons[0]).trim() || null;
  }
  return null;
}

function parseIpsCrashLog(rawText, fallback = {}) {
  const trimmed = rawText.trim();
  let header = {};
  let payload;
  try {
    payload = JSON.parse(trimmed);
  } catch {
    const newlineIdx = trimmed.indexOf('\n');
    if (newlineIdx < 0) {
      throw new Error('Malformed .ips JSON crash log');
    }
    header = JSON.parse(trimmed.slice(0, newlineIdx));
    payload = JSON.parse(trimmed.slice(newlineIdx + 1));
  }

  const bundleInfo = payload.bundleInfo || {};
  const osObj = payload.osVersion || null;
  const osVersion = osObj
    ? `${osObj.train || ''}${osObj.build ? ` (${osObj.build})` : ''}`.trim() || null
    : header.os_version || fallback.osVersion || null;
  const exception = payload.exception || {};
  const exceptionType = exception.type
    ? exception.signal
      ? `${exception.type} (${exception.signal})`
      : String(exception.type)
    : null;
  const threads = Array.isArray(payload.threads) ? payload.threads : [];
  let triggeredByThread =
    typeof payload.faultingThread === 'number' ? payload.faultingThread : null;
  if (triggeredByThread === null) {
    const triggeredIdx = threads.findIndex((t) => t && t.triggered === true);
    if (triggeredIdx >= 0) {
      triggeredByThread = triggeredIdx;
    }
  }
  const usedImages = Array.isArray(payload.usedImages) ? payload.usedImages : [];
  const crashedThread = triggeredByThread !== null ? threads[triggeredByThread] : null;
  const rawFrames = Array.isArray(crashedThread?.frames) ? crashedThread.frames : [];

  const frames = rawFrames.map((rawFrame, index) => {
    const img =
      typeof rawFrame.imageIndex === 'number' ? usedImages[rawFrame.imageIndex] : undefined;
    const image =
      img?.name || (img?.path ? path.posix.basename(img.path) : 'unknown');
    const inApp = IN_APP_IMAGES.has(image);
    const hasOffset = typeof rawFrame.imageOffset === 'number';
    const imageOffset = img && hasOffset ? rawFrame.imageOffset : undefined;
    const address =
      img && typeof img.base === 'number' && hasOffset
        ? `0x${(BigInt(img.base) + BigInt(rawFrame.imageOffset)).toString(16).padStart(16, '0')}`
        : null;

    if (!inApp) {
      return {
        index,
        image,
        address,
        in_app: false,
        ...(imageOffset !== undefined ? { imageOffset } : {}),
      };
    }

    return {
      index,
      image,
      address,
      in_app: true,
      ...(imageOffset !== undefined ? { imageOffset } : {}),
      ...(rawFrame.symbol ? { symbol: String(rawFrame.symbol) } : {}),
      ...(typeof rawFrame.symbolLocation === 'number'
        ? { symbolOffset: rawFrame.symbolLocation }
        : {}),
      ...(rawFrame.sourceFile ? { filename: String(rawFrame.sourceFile) } : {}),
      ...(typeof rawFrame.sourceLine === 'number' ? { lineno: rawFrame.sourceLine } : {}),
    };
  });

  return {
    format: 'ips',
    incidentId: payload.incident || header.incident_id || null,
    process: payload.procName || header.app_name || null,
    pid: typeof payload.pid === 'number' ? payload.pid : null,
    bundleId: bundleInfo.CFBundleIdentifier || header.bundleID || fallback.bundleId || null,
    appVersion: bundleInfo.CFBundleShortVersionString || header.app_version || null,
    appBuild:
      bundleInfo.CFBundleVersion || header.build_version || fallback.buildVersion || null,
    crashedAt: parseAppleTimestamp(payload.captureTime || header.timestamp),
    osVersion,
    deviceModel: payload.modelCode || fallback.deviceModel || null,
    exceptionType,
    exceptionCodes: exception.codes ? String(exception.codes).trim() : null,
    terminationReason: parseIpsTerminationReason(payload.termination),
    triggeredByThread,
    frames,
  };
}

export function parseAppleCrashLog(rawText, fallback = {}) {
  if (typeof rawText !== 'string' || !rawText.trim()) {
    throw new Error('Crash log text is empty');
  }
  const trimmedStart = rawText.trimStart();
  if (trimmedStart.startsWith('{')) {
    return parseIpsCrashLog(rawText, fallback);
  }

  const lines = rawText.replace(/\r\n/g, '\n').split('\n');
  const headers = new Map();
  for (const line of lines) {
    if (/^Thread\s+\d+/.test(line) || /^Binary Images:\s*$/.test(line)) {
      break;
    }
    const colonIdx = line.indexOf(':');
    if (colonIdx <= 0) {
      continue;
    }
    const key = line.slice(0, colonIdx).trim();
    const value = line.slice(colonIdx + 1).trim();
    if (!headers.has(key)) {
      headers.set(key, value);
    }
  }

  const { process: processName, pid } = parseProcessHeader(headers.get('Process'));
  const { appVersion, appBuild } = parseVersionHeader(
    headers.get('Version'),
    fallback.buildVersion,
  );
  const rawTriggered = headers.get('Triggered by Thread');
  let triggeredByThread =
    rawTriggered !== undefined && /^\d+$/.test(rawTriggered)
      ? Number.parseInt(rawTriggered, 10)
      : null;

  const binaryImages = parseBinaryImages(lines);

  let crashedHeaderIdx = -1;
  if (triggeredByThread !== null) {
    const exactCrashedRe = new RegExp(`^Thread\\s+${triggeredByThread}\\s+Crashed:`);
    crashedHeaderIdx = lines.findIndex((line) => exactCrashedRe.test(line));
  }
  if (crashedHeaderIdx < 0) {
    crashedHeaderIdx = lines.findIndex((line) => /^Thread\s+(\d+)\s+Crashed:/.test(line));
    if (crashedHeaderIdx >= 0 && triggeredByThread === null) {
      const m = lines[crashedHeaderIdx].match(/^Thread\s+(\d+)\s+Crashed:/);
      triggeredByThread = Number.parseInt(m[1], 10);
    }
  }
  if (crashedHeaderIdx < 0 && triggeredByThread !== null) {
    const plainThreadRe = new RegExp(`^Thread\\s+${triggeredByThread}:`);
    crashedHeaderIdx = lines.findIndex((line) => plainThreadRe.test(line));
  }

  const frames = [];
  if (crashedHeaderIdx >= 0) {
    for (let i = crashedHeaderIdx + 1; i < lines.length; i += 1) {
      const line = lines[i];
      if (!line.trim() || /^Thread\s+\d+/.test(line) || /^Binary Images:\s*$/.test(line)) {
        break;
      }
      const parsedFrame = parseTextFrame(line, binaryImages);
      if (parsedFrame) {
        frames.push(parsedFrame);
      }
    }
  }

  const terminationReasonRaw = headers.get('Termination Reason');
  const terminationReason = terminationReasonRaw ? terminationReasonRaw.trim() : null;

  return {
    format: 'text',
    incidentId: headers.get('Incident Identifier') || null,
    process: processName,
    pid,
    bundleId: headers.get('Identifier') || fallback.bundleId || null,
    appVersion,
    appBuild,
    crashedAt: parseAppleTimestamp(headers.get('Date/Time')),
    osVersion: headers.get('OS Version') || fallback.osVersion || null,
    deviceModel: headers.get('Hardware Model') || fallback.deviceModel || null,
    exceptionType: headers.get('Exception Type') || null,
    exceptionCodes: headers.get('Exception Codes') || null,
    terminationReason,
    triggeredByThread,
    frames,
  };
}

export function normalizeTerminationReason(reason) {
  if (typeof reason !== 'string') {
    return null;
  }
  const trimmed = reason.trim();
  if (!trimmed) {
    return null;
  }
  const namespaceMatch = trimmed.match(
    /^Namespace\s+([A-Z0-9_]+),\s*Code\s+(0x[0-9a-fA-F]+|\d+)/i,
  );
  if (namespaceMatch) {
    const ns = namespaceMatch[1].toUpperCase();
    const rawCode = namespaceMatch[2];
    const code = rawCode.startsWith('0x') || rawCode.startsWith('0X')
      ? rawCode.toLowerCase()
      : rawCode;
    return `${ns} ${code}`;
  }
  const simpleMatch = trimmed.match(/^([A-Z0-9_]+)\s+(0x[0-9a-fA-F]+|\d+)/i);
  if (simpleMatch) {
    const ns = simpleMatch[1].toUpperCase();
    const rawCode = simpleMatch[2];
    const code = rawCode.startsWith('0x') || rawCode.startsWith('0X')
      ? rawCode.toLowerCase()
      : rawCode;
    return `${ns} ${code}`;
  }
  return trimmed.replace(/\[\d+\]/g, '').replace(/\s+/g, ' ').trim();
}

function isSystemTerminationReason(normalizedReason) {
  if (!normalizedReason) {
    return false;
  }
  const firstToken = normalizedReason.split(/\s+/)[0]?.toUpperCase();
  return Boolean(firstToken && firstToken !== 'SIGNAL');
}

function normalizeSymbol(symbol) {
  return symbol
    .replace(/\s+\+\s+\d+$/, '')
    .replace(/\s+\([^()]+:\d+\)$/, '')
    .replace(/\s+/g, ' ')
    .trim();
}

function truncateText(text, maxLength = MAX_POSTHOG_ISSUE_TEXT_LENGTH) {
  if (text.length <= maxLength) {
    return text;
  }
  return `${text.slice(0, maxLength - 3)}...`;
}

export function buildFingerprint(parsed) {
  const proc = (parsed.process || parsed.bundleId || 'unknown-process').trim();
  const normalizedTermination = normalizeTerminationReason(parsed.terminationReason);

  if (isSystemTerminationReason(normalizedTermination)) {
    return `ios-crash:${proc}:termination:${normalizedTermination}`;
  }

  const exceptionType = (parsed.exceptionType || 'UNKNOWN_EXCEPTION')
    .replace(/\s+/g, ' ')
    .trim();
  const inAppSymbols = [];
  for (const frame of parsed.frames || []) {
    if (!frame.in_app || !frame.symbol) {
      continue;
    }
    const clean = normalizeSymbol(frame.symbol);
    if (clean && inAppSymbols[inAppSymbols.length - 1] !== clean) {
      inAppSymbols.push(clean);
    }
    if (inAppSymbols.length >= 5) {
      break;
    }
  }

  if (inAppSymbols.length > 0) {
    return `ios-crash:${proc}:${exceptionType}:${inAppSymbols.join(' > ')}`;
  }

  const topImage = parsed.frames?.[0]?.image;
  const fallbackDetail =
    normalizedTermination ||
    (topImage ? `image:${topImage}` : 'no-frames');
  return `ios-crash:${proc}:${exceptionType}:${fallbackDetail}`;
}

export function buildIssueMetadata(parsed) {
  const proc = (parsed.process || parsed.bundleId || 'MeatboxiOS').trim();
  const normalizedTermination = normalizeTerminationReason(parsed.terminationReason);
  const exceptionType = (parsed.exceptionType || 'Crash').trim();

  if (isSystemTerminationReason(normalizedTermination)) {
    return {
      issueName: truncateText(`${proc}: ${normalizedTermination}`),
      issueDescription: truncateText(`${exceptionType} - ${normalizedTermination}`),
    };
  }

  const inAppSymbols = (parsed.frames || [])
    .filter((f) => f.in_app && f.symbol)
    .map((f) => normalizeSymbol(f.symbol));
  const topSymbol = inAppSymbols[0];
  const topImage = parsed.frames?.[0]?.image;

  const issueName = topSymbol
    ? `${proc}: ${exceptionType} in ${topSymbol}`
    : topImage
      ? `${proc}: ${exceptionType} in ${topImage}`
      : `${proc}: ${exceptionType}`;
  const issueDescription =
    inAppSymbols.length > 0
      ? `${exceptionType}: ${inAppSymbols.slice(0, 3).join(' <- ')}`
      : parsed.exceptionCodes
        ? `${exceptionType} (${parsed.exceptionCodes})`
        : exceptionType;

  return {
    issueName: truncateText(issueName),
    issueDescription: truncateText(issueDescription),
  };
}

export function deterministicUuidFromSubmissionId(submissionId) {
  const hash = crypto.createHash('sha256').update(`meatbox-ios-crash:${submissionId}`).digest();
  const bytes = Buffer.from(hash.subarray(0, 16));
  bytes[6] = (bytes[6] & 0x0f) | 0x50;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString('hex');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

function toPostHogFrame(frame) {
  if (frame.in_app) {
    const fnName =
      frame.symbol ||
      (frame.imageOffset !== undefined
        ? `${frame.image} + ${frame.imageOffset}`
        : frame.address
          ? `${frame.image} (${frame.address})`
          : frame.image);
    return {
      platform: 'custom',
      lang: 'swift',
      function: fnName,
      module: frame.image,
      ...(frame.address ? { instruction_addr: frame.address } : {}),
      ...(frame.filename ? { filename: frame.filename } : {}),
      ...(frame.lineno !== undefined ? { lineno: frame.lineno } : {}),
      in_app: true,
    };
  }

  const fnName =
    frame.imageOffset !== undefined
      ? `${frame.image} + ${frame.imageOffset}`
      : frame.address
        ? `${frame.image} (${frame.address})`
        : frame.image;
  return {
    platform: 'custom',
    lang: 'native',
    function: fnName,
    module: frame.image,
    ...(frame.address ? { instruction_addr: frame.address } : {}),
    in_app: false,
  };
}

export function buildPostHogExceptionPayload({
  submissionId,
  submittedAt,
  testerComment,
  parsed,
  env = process.env,
}) {
  const token = env.MEATBOX_POSTHOG_PROJECT_TOKEN || DEFAULT_POSTHOG_PROJECT_TOKEN;
  const fingerprint = buildFingerprint(parsed);
  const { issueName, issueDescription } = buildIssueMetadata(parsed);
  const uuid = deterministicUuidFromSubmissionId(submissionId);
  const distinctId = `testflight-crash:${submissionId}`;
  const timestamp = parsed.crashedAt || parseAppleTimestamp(submittedAt) || new Date().toISOString();
  const normalizedTermination = normalizeTerminationReason(parsed.terminationReason);

  // PostHog Error Tracking expects stack frames outermost-first (crash site last).
  const posthogFrames = [...(parsed.frames || [])].reverse().map(toPostHogFrame);

  return {
    api_key: token,
    event: '$exception',
    distinct_id: distinctId,
    uuid,
    timestamp,
    properties: {
      $process_person_profile: false,
      $exception_list: [
        {
          type: parsed.exceptionType || normalizedTermination || 'iOSCrash',
          value: normalizedTermination || parsed.exceptionCodes || parsed.exceptionType || 'TestFlight crash',
          mechanism: {
            handled: false,
            synthetic: false,
          },
          stacktrace: {
            type: 'raw',
            frames: posthogFrames,
          },
        },
      ],
      $exception_fingerprint: fingerprint,
      $issue_name: issueName,
      $issue_description: issueDescription,
      $exception_level: 'fatal',
      asc_submission_id: submissionId,
      incident_id: parsed.incidentId ?? null,
      app_version: parsed.appVersion ?? null,
      app_build: parsed.appBuild ?? null,
      os_version: parsed.osVersion ?? null,
      device_model: parsed.deviceModel ?? null,
      process: parsed.process ?? null,
      termination_reason: parsed.terminationReason ?? null,
      exception_type: parsed.exceptionType ?? null,
      tester_comment: testerComment ?? null,
      crashed_at: parsed.crashedAt ?? null,
      submitted_at: submittedAt ?? null,
      source: 'testflight',
    },
  };
}

export function compareBuildVersions(a, b) {
  if (!a && !b) {
    return 0;
  }
  if (!a) {
    return -1;
  }
  if (!b) {
    return 1;
  }
  const partsA = String(a).trim().split('.');
  const partsB = String(b).trim().split('.');
  const len = Math.max(partsA.length, partsB.length);
  for (let i = 0; i < len; i += 1) {
    const segA = partsA[i] ?? '0';
    const segB = partsB[i] ?? '0';
    const numA = /^\d+$/.test(segA) ? Number.parseInt(segA, 10) : null;
    const numB = /^\d+$/.test(segB) ? Number.parseInt(segB, 10) : null;
    if (numA !== null && numB !== null) {
      if (numA !== numB) {
        return numA - numB;
      }
    } else if (segA !== segB) {
      return segA < segB ? -1 : 1;
    }
  }
  return 0;
}

export function redactSecrets(message, env = process.env) {
  let out = String(message ?? '');
  const secretKeys = [
    'ASC_PRIVATE_KEY',
    'ASC_KEY_ID',
    'ASC_ISSUER_ID',
    'LINEAR_API_KEY',
    'POSTHOG_CLI_API_KEY',
    'IOS_CRASH_WEBHOOK_SECRET',
    'IOS_CRASH_WEBHOOK_URL',
  ];
  for (const key of secretKeys) {
    const val = env[key];
    if (typeof val === 'string' && val.length > 0) {
      out = out.split(val).join(`[redacted:${key}]`);
      for (const line of val.split('\n')) {
        const trimmedLine = line.trim();
        if (trimmedLine.length >= 8) {
          out = out.split(trimmedLine).join(`[redacted:${key}]`);
        }
      }
    }
  }
  out = out.replace(/Bearer\s+[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+/g, 'Bearer [redacted:jwt]');
  out = out.replace(/eyJ[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+/g, '[redacted:jwt]');
  return out;
}

function createAscJwt(env = process.env) {
  const missing = ['ASC_KEY_ID', 'ASC_ISSUER_ID', 'ASC_PRIVATE_KEY'].filter((k) => !env[k]);
  if (missing.length > 0) {
    throw new Error(`Missing required App Store Connect credentials: ${missing.join(', ')}`);
  }
  const keyId = env.ASC_KEY_ID.trim();
  const issuerId = env.ASC_ISSUER_ID.trim();
  const privateKey = env.ASC_PRIVATE_KEY.includes('\\n')
    ? env.ASC_PRIVATE_KEY.replace(/\\n/g, '\n')
    : env.ASC_PRIVATE_KEY;

  const now = Math.floor(Date.now() / 1000);
  const header = Buffer.from(JSON.stringify({ alg: 'ES256', kid: keyId, typ: 'JWT' })).toString(
    'base64url',
  );
  const payload = Buffer.from(
    JSON.stringify({ iss: issuerId, iat: now, exp: now + 300, aud: 'appstoreconnect-v1' }),
  ).toString('base64url');
  const signingInput = `${header}.${payload}`;
  const signature = crypto
    .sign('sha256', Buffer.from(signingInput), {
      key: privateKey,
      dsaEncoding: 'ieee-p1363',
    })
    .toString('base64url');
  return `${signingInput}.${signature}`;
}

async function ascRequest(urlOrPath, { method = 'GET', body, env = process.env, fetchImpl = fetch } = {}) {
  const baseUrl = (env.ASC_API_BASE_URL || DEFAULT_ASC_API_BASE_URL).replace(/\/$/, '');
  const url = /^https?:\/\//.test(urlOrPath) ? urlOrPath : `${baseUrl}${urlOrPath}`;
  const jwt = createAscJwt(env);
  const headers = {
    Authorization: `Bearer ${jwt}`,
    Accept: 'application/json',
  };
  const init = { method, headers };
  if (body !== undefined) {
    headers['Content-Type'] = 'application/json';
    init.body = JSON.stringify(body);
  }
  const response = await fetchImpl(url, init);
  const text = await response.text();
  if (!response.ok) {
    const safeBody = redactSecrets(text.slice(0, 300), env);
    throw new Error(`ASC ${method} ${new URL(url).pathname} failed with HTTP ${response.status}: ${safeBody}`);
  }
  return text ? JSON.parse(text) : {};
}

async function fetchSubmissionAndLog(submissionId, { env = process.env, fetchImpl = fetch } = {}) {
  const encodedId = encodeURIComponent(submissionId);
  const [submissionDoc, crashLogDoc] = await Promise.all([
    ascRequest(`/v1/betaFeedbackCrashSubmissions/${encodedId}?include=build`, { env, fetchImpl }),
    ascRequest(`/v1/betaFeedbackCrashSubmissions/${encodedId}/crashLog`, { env, fetchImpl }),
  ]);

  const attributes = submissionDoc.data?.attributes || {};
  const buildId = submissionDoc.data?.relationships?.build?.data?.id;
  const includedBuild = Array.isArray(submissionDoc.included)
    ? submissionDoc.included.find((item) => item.type === 'builds' && (!buildId || item.id === buildId))
    : undefined;
  const buildVersion = includedBuild?.attributes?.version ?? null;
  const rawLog = crashLogDoc.data?.attributes?.logText ?? '';
  if (!rawLog) {
    throw new Error(`ASC crashLog for submission ${submissionId} returned empty logText`);
  }

  const parsed = parseAppleCrashLog(rawLog, {
    buildVersion,
    bundleId: attributes.buildBundleId ?? null,
    osVersion: attributes.osVersion ?? null,
    deviceModel: attributes.deviceModel ?? null,
  });

  return {
    submissionId: submissionDoc.data?.id || submissionId,
    submittedAt: attributes.createdDate ?? null,
    testerComment: attributes.comment ?? null,
    rawLog,
    parsed,
  };
}

async function postExceptionToPostHog(payload, { env = process.env, fetchImpl = fetch } = {}) {
  const captureUrl = env.POSTHOG_CAPTURE_URL || DEFAULT_POSTHOG_CAPTURE_URL;
  const response = await fetchImpl(captureUrl, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(payload),
  });
  const text = await response.text();
  if (!response.ok) {
    throw new Error(
      `PostHog capture POST ${new URL(captureUrl).pathname} failed with HTTP ${response.status}: ${redactSecrets(text.slice(0, 300), env)}`,
    );
  }
}

function issueMatchesFingerprint(issue, fingerprint) {
  if (!issue || typeof issue !== 'object') {
    return false;
  }
  if (issue.fingerprint === fingerprint) {
    return true;
  }
  if (Array.isArray(issue.fingerprints)) {
    return issue.fingerprints.some(
      (entry) =>
        entry === fingerprint ||
        (entry && typeof entry === 'object' && entry.fingerprint === fingerprint),
    );
  }
  return false;
}

async function lookupPostHogIssue(fingerprint, { env = process.env, fetchImpl = fetch } = {}) {
  const apiBase = (env.POSTHOG_API_BASE_URL || DEFAULT_POSTHOG_API_BASE_URL).replace(/\/$/, '');
  const projectId = env.POSTHOG_PROJECT_ID || DEFAULT_POSTHOG_PROJECT_ID;
  const errorTrackingUrl = `${apiBase}/project/${projectId}/error_tracking`;
  const apiKey = env.POSTHOG_CLI_API_KEY;
  if (!apiKey) {
    return {
      projectId,
      issueId: null,
      issueUrl: null,
      errorTrackingUrl,
      lookupStatus: 'skipped_no_api_key',
    };
  }
  const url = `${apiBase}/api/projects/${encodeURIComponent(projectId)}/error_tracking/issues/?search=${encodeURIComponent(fingerprint)}`;
  try {
    const response = await fetchImpl(url, {
      method: 'GET',
      headers: {
        Authorization: `Bearer ${apiKey}`,
        Accept: 'application/json',
      },
    });
    if (!response.ok) {
      return {
        projectId,
        issueId: null,
        issueUrl: null,
        errorTrackingUrl,
        lookupStatus: 'error',
        lookupError: `PostHog issue lookup returned HTTP ${response.status}`,
      };
    }
    const data = await response.json();
    const results = Array.isArray(data.results) ? data.results : [];
    const matched = results.find((issue) => issueMatchesFingerprint(issue, fingerprint));
    if (!matched || !matched.id) {
      return {
        projectId,
        issueId: null,
        issueUrl: null,
        errorTrackingUrl,
        lookupStatus: 'not_found_yet',
      };
    }
    return {
      projectId,
      issueId: String(matched.id),
      issueUrl: `${errorTrackingUrl}/${matched.id}`,
      errorTrackingUrl,
      lookupStatus: 'resolved',
    };
  } catch (err) {
    return {
      projectId,
      issueId: null,
      issueUrl: null,
      errorTrackingUrl,
      lookupStatus: 'error',
      lookupError: redactSecrets(err.message, env),
    };
  }
}

async function lookupActiveLinearTickets(fingerprint, { env = process.env, fetchImpl = fetch } = {}) {
  const apiKey = env.LINEAR_API_KEY;
  if (!apiKey) {
    return {
      status: 'unknown',
      activeTickets: [],
      error: 'LINEAR_API_KEY is not set',
    };
  }
  const linearUrl = env.LINEAR_API_URL || DEFAULT_LINEAR_API_URL;
  const query = `query FindCrashTickets($fingerprint: String!) {
    issues(
      filter: {
        team: { key: { eq: "MEAT" } }
        state: { type: { nin: ["completed", "canceled"] } }
        description: { contains: $fingerprint }
      }
      first: 50
    ) {
      nodes {
        id
        identifier
        title
        url
        description
        state {
          name
          type
        }
      }
    }
  }`;
  try {
    const response = await fetchImpl(linearUrl, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        // Linear personal API keys are sent verbatim without a Bearer prefix.
        Authorization: apiKey,
      },
      body: JSON.stringify({ query, variables: { fingerprint } }),
    });
    const text = await response.text();
    if (!response.ok) {
      return {
        status: 'unknown',
        activeTickets: [],
        error: `Linear GraphQL failed with HTTP ${response.status}: ${redactSecrets(text.slice(0, 200), env)}`,
      };
    }
    const payload = JSON.parse(text);
    if (Array.isArray(payload.errors) && payload.errors.length > 0) {
      return {
        status: 'unknown',
        activeTickets: [],
        error: redactSecrets(payload.errors.map((e) => e.message).join('; '), env),
      };
    }
    const nodes = payload.data?.issues?.nodes;
    if (!Array.isArray(nodes)) {
      return {
        status: 'unknown',
        activeTickets: [],
        error: 'Linear GraphQL returned unexpected payload shape',
      };
    }
    const activeTickets = nodes
      .filter((node) => {
        const stateType = node.state?.type;
        const isActive = stateType !== 'completed' && stateType !== 'canceled';
        const exactMatch =
          typeof node.description === 'string' && node.description.includes(fingerprint);
        return isActive && exactMatch;
      })
      .map((node) => ({
        id: node.id,
        identifier: node.identifier,
        title: node.title,
        url: node.url ?? null,
        state: node.state?.name ?? null,
      }));
    return { status: 'ok', activeTickets, error: null };
  } catch (err) {
    return {
      status: 'unknown',
      activeTickets: [],
      error: redactSecrets(err.message, env),
    };
  }
}

function ensurePrivateDir(dirPath) {
  fs.mkdirSync(dirPath, { recursive: true, mode: 0o700 });
  fs.chmodSync(dirPath, 0o700);
}

function atomicWritePrivateFile(filePath, content) {
  const dir = path.dirname(filePath);
  ensurePrivateDir(dir);
  const tmpPath = path.join(
    dir,
    `.${path.basename(filePath)}.${process.pid}.${crypto.randomBytes(6).toString('hex')}.tmp`,
  );
  fs.writeFileSync(tmpPath, content, { mode: 0o600 });
  fs.chmodSync(tmpPath, 0o600);
  fs.renameSync(tmpPath, filePath);
}

function isPidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) {
    return false;
  }
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err.code === 'EPERM';
  }
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function withStateLock(stateDir, fn) {
  ensurePrivateDir(stateDir);
  const lockPath = path.join(stateDir, 'state.lock');
  const deadline = Date.now() + LOCK_TIMEOUT_MS;
  let fd = null;

  while (fd === null) {
    try {
      fd = fs.openSync(lockPath, 'wx', 0o600);
      try {
        fs.writeFileSync(fd, JSON.stringify({ pid: process.pid, createdAt: Date.now() }));
      } finally {
        fs.closeSync(fd);
      }
    } catch (err) {
      if (err.code !== 'EEXIST') {
        throw err;
      }
      try {
        const raw = fs.readFileSync(lockPath, 'utf8');
        const info = JSON.parse(raw);
        const stat = fs.statSync(lockPath);
        const expired = Date.now() - stat.mtimeMs > LOCK_STALE_MS;
        if ((info?.pid && !isPidAlive(info.pid)) || expired) {
          fs.unlinkSync(lockPath);
          continue;
        }
      } catch {
        try {
          const stat = fs.statSync(lockPath);
          if (Date.now() - stat.mtimeMs > LOCK_STALE_MS) {
            fs.unlinkSync(lockPath);
            continue;
          }
        } catch {
          continue;
        }
      }
      if (Date.now() >= deadline) {
        throw new Error(`Timed out waiting for crash state lock at ${lockPath}`);
      }
      await sleep(15 + Math.floor(Math.random() * 25));
    }
  }

  try {
    return await fn();
  } finally {
    try {
      fs.unlinkSync(lockPath);
    } catch (err) {
      if (err.code !== 'ENOENT') {
        throw err;
      }
    }
  }
}

function emptyState() {
  return { version: 1, submissions: {}, fingerprints: {} };
}

function readState(stateDir) {
  const statePath = path.join(stateDir, 'state.json');
  if (!fs.existsSync(statePath)) {
    return emptyState();
  }
  const raw = fs.readFileSync(statePath, 'utf8');
  const parsed = JSON.parse(raw);
  return {
    version: 1,
    submissions: parsed.submissions && typeof parsed.submissions === 'object' ? parsed.submissions : {},
    fingerprints:
      parsed.fingerprints && typeof parsed.fingerprints === 'object' ? parsed.fingerprints : {},
  };
}

function writeState(stateDir, state) {
  const statePath = path.join(stateDir, 'state.json');
  atomicWritePrivateFile(statePath, `${JSON.stringify(state, null, 2)}\n`);
}

function safeLogFilename(submissionId) {
  const sanitized = String(submissionId).replace(/[^A-Za-z0-9._-]/g, '_');
  if (!sanitized || sanitized === '.' || sanitized === '..') {
    throw new Error(`Invalid submission ID: ${submissionId}`);
  }
  return `${sanitized}.crash`;
}

function buildCrashSummary(parsed, submittedAt, testerComment) {
  return {
    incidentId: parsed.incidentId ?? null,
    process: parsed.process ?? null,
    bundleId: parsed.bundleId ?? null,
    appVersion: parsed.appVersion ?? null,
    appBuild: parsed.appBuild ?? null,
    osVersion: parsed.osVersion ?? null,
    deviceModel: parsed.deviceModel ?? null,
    exceptionType: parsed.exceptionType ?? null,
    exceptionCodes: parsed.exceptionCodes ?? null,
    terminationReason: parsed.terminationReason ?? null,
    triggeredByThread: parsed.triggeredByThread ?? null,
    crashedAt: parsed.crashedAt ?? null,
    submittedAt: submittedAt ?? null,
    testerComment: testerComment ?? null,
    frames: parsed.frames || [],
  };
}

function buildTriagePacket({
  submissionId,
  alreadyIngested,
  fingerprint,
  issueName,
  issueDescription,
  crash,
  rawLogPath,
  posthog,
  linear,
  fpRecord,
  triage,
}) {
  return {
    command: 'ingest',
    submissionId,
    alreadyIngested,
    fingerprint,
    issueName,
    issueDescription,
    crash,
    rawLogPath,
    posthog,
    linear,
    recorded: {
      linearTicketId: fpRecord?.linearTicketId ?? null,
      posthogIssueId: fpRecord?.posthogIssueId ?? null,
      runId: fpRecord?.runId ?? null,
      coveredBuild: fpRecord?.coveredBuild ?? null,
    },
    triage,
  };
}

function resolveTriageDecision({
  submissionId,
  crashBuild,
  linear,
  fpRecord,
  isReplay,
  wasRaceDuplicate,
}) {
  if (linear.status !== 'ok') {
    return {
      action: 'linear_check_failed',
      needsNewTicket: false,
      claimed: false,
      claimedBy: fpRecord.triageClaimedBy ?? null,
      isRegression: false,
    };
  }

  if (linear.activeTickets.length > 0) {
    return {
      action: 'comment_existing',
      needsNewTicket: false,
      claimed: false,
      claimedBy: fpRecord.triageClaimedBy ?? null,
      isRegression: false,
    };
  }

  if (fpRecord.linearTicketId) {
    const isRegression =
      Boolean(crashBuild) &&
      Boolean(fpRecord.coveredBuild) &&
      compareBuildVersions(crashBuild, fpRecord.coveredBuild) > 0;
    if (!isRegression) {
      return {
        action: isReplay ? 'already_ticketed' : 'resolved_build',
        needsNewTicket: false,
        claimed: false,
        claimedBy: fpRecord.triageClaimedBy ?? null,
        isRegression: false,
      };
    }
    if (fpRecord.regressionClaimedBy && fpRecord.regressionClaimedBy !== submissionId) {
      return {
        action: 'triage_in_progress',
        needsNewTicket: false,
        claimed: false,
        claimedBy: fpRecord.regressionClaimedBy,
        isRegression: true,
      };
    }
    if (wasRaceDuplicate) {
      return {
        action: 'triage_in_progress',
        needsNewTicket: false,
        claimed: false,
        claimedBy: fpRecord.regressionClaimedBy ?? submissionId,
        isRegression: true,
      };
    }
    fpRecord.regressionClaimedBy = submissionId;
    fpRecord.regressionClaimedAt = fpRecord.regressionClaimedAt || new Date().toISOString();
    return {
      action: 'create_ticket',
      needsNewTicket: true,
      claimed: true,
      claimedBy: submissionId,
      isRegression: true,
    };
  }

  if (wasRaceDuplicate) {
    return {
      action: 'triage_in_progress',
      needsNewTicket: false,
      claimed: false,
      claimedBy: fpRecord.triageClaimedBy ?? submissionId,
      isRegression: false,
    };
  }

  if (!fpRecord.triageClaimedBy) {
    fpRecord.triageClaimedBy = submissionId;
    fpRecord.triageClaimedAt = new Date().toISOString();
    return {
      action: 'create_ticket',
      needsNewTicket: true,
      claimed: true,
      claimedBy: submissionId,
      isRegression: false,
    };
  }

  if (isReplay && fpRecord.triageClaimedBy === submissionId) {
    return {
      action: 'create_ticket',
      needsNewTicket: true,
      claimed: true,
      claimedBy: submissionId,
      isRegression: false,
    };
  }

  return {
    action: 'triage_in_progress',
    needsNewTicket: false,
    claimed: false,
    claimedBy: fpRecord.triageClaimedBy,
    isRegression: false,
  };
}

export async function cmdFetch(submissionId, { env = process.env, fetchImpl = fetch } = {}) {
  const fetched = await fetchSubmissionAndLog(submissionId, { env, fetchImpl });
  const fingerprint = buildFingerprint(fetched.parsed);
  const { issueName, issueDescription } = buildIssueMetadata(fetched.parsed);
  const posthogPayload = buildPostHogExceptionPayload({
    submissionId: fetched.submissionId,
    submittedAt: fetched.submittedAt,
    testerComment: fetched.testerComment,
    parsed: fetched.parsed,
    env,
  });

  return {
    command: 'fetch',
    submissionId: fetched.submissionId,
    submittedAt: fetched.submittedAt,
    testerComment: fetched.testerComment,
    fingerprint,
    issueName,
    issueDescription,
    parsed: fetched.parsed,
    posthogPayload,
  };
}

export async function cmdIngest(
  submissionId,
  { stateDir = defaultStateDir(), env = process.env, fetchImpl = fetch } = {},
) {
  const statePath = path.join(stateDir, 'state.json');
  const existingSnapshot = fs.existsSync(statePath)
    ? await withStateLock(stateDir, () => {
        const state = readState(stateDir);
        const sub = state.submissions[submissionId];
        if (!sub) {
          return null;
        }
        return {
          submission: sub,
          fingerprintRecord: state.fingerprints[sub.fingerprint] || null,
        };
      })
    : null;

  if (existingSnapshot) {
    const { submission } = existingSnapshot;
    const linear = await lookupActiveLinearTickets(submission.fingerprint, { env, fetchImpl });
    const apiBase = (env.POSTHOG_API_BASE_URL || DEFAULT_POSTHOG_API_BASE_URL).replace(/\/$/, '');
    const projectId = env.POSTHOG_PROJECT_ID || DEFAULT_POSTHOG_PROJECT_ID;

    return withStateLock(stateDir, () => {
      const state = readState(stateDir);
      const sub = state.submissions[submissionId];
      const fpRecord = state.fingerprints[sub.fingerprint] || {
        fingerprint: sub.fingerprint,
        firstSubmissionId: submissionId,
        submissionIds: [submissionId],
      };
      const triage = resolveTriageDecision({
        submissionId,
        crashBuild: sub.crash?.appBuild ?? null,
        linear,
        fpRecord,
        isReplay: true,
        wasRaceDuplicate: false,
      });
      state.fingerprints[sub.fingerprint] = fpRecord;
      writeState(stateDir, state);

      const posthogIssueId = fpRecord.posthogIssueId ?? sub.posthog?.issueId ?? null;
      const posthogIssueUrl =
        fpRecord.posthogIssueUrl ??
        (posthogIssueId ? `${apiBase}/project/${projectId}/error_tracking/${posthogIssueId}` : null);

      return buildTriagePacket({
        submissionId,
        alreadyIngested: true,
        fingerprint: sub.fingerprint,
        issueName: sub.issueName,
        issueDescription: sub.issueDescription,
        crash: sub.crash,
        rawLogPath: sub.rawLogPath,
        posthog: {
          projectId,
          eventUuid: sub.posthog?.eventUuid ?? deterministicUuidFromSubmissionId(submissionId),
          distinctId: sub.posthog?.distinctId ?? `testflight-crash:${submissionId}`,
          issueId: posthogIssueId,
          issueUrl: posthogIssueUrl,
          errorTrackingUrl: `${apiBase}/project/${projectId}/error_tracking`,
          lookupStatus: posthogIssueId ? 'resolved' : sub.posthog?.lookupStatus ?? 'not_found_yet',
        },
        linear,
        fpRecord,
        triage,
      });
    });
  }

  const fetched = await fetchSubmissionAndLog(submissionId, { env, fetchImpl });
  const fingerprint = buildFingerprint(fetched.parsed);
  const { issueName, issueDescription } = buildIssueMetadata(fetched.parsed);
  const posthogPayload = buildPostHogExceptionPayload({
    submissionId: fetched.submissionId,
    submittedAt: fetched.submittedAt,
    testerComment: fetched.testerComment,
    parsed: fetched.parsed,
    env,
  });

  await postExceptionToPostHog(posthogPayload, { env, fetchImpl });

  const [posthogLookup, linear] = await Promise.all([
    lookupPostHogIssue(fingerprint, { env, fetchImpl }),
    lookupActiveLinearTickets(fingerprint, { env, fetchImpl }),
  ]);

  const crash = buildCrashSummary(fetched.parsed, fetched.submittedAt, fetched.testerComment);
  const logsDir = path.join(stateDir, 'logs');
  const rawLogPath = path.join(logsDir, safeLogFilename(fetched.submissionId));
  const nowIso = new Date().toISOString();

  return withStateLock(stateDir, () => {
    const state = readState(stateDir);
    const wasRaceDuplicate = Boolean(state.submissions[fetched.submissionId]);

    if (!wasRaceDuplicate) {
      atomicWritePrivateFile(rawLogPath, fetched.rawLog);
      state.submissions[fetched.submissionId] = {
        submissionId: fetched.submissionId,
        fingerprint,
        issueName,
        issueDescription,
        ingestedAt: nowIso,
        rawLogPath,
        crash,
        posthog: {
          projectId: posthogLookup.projectId,
          eventUuid: posthogPayload.uuid,
          distinctId: posthogPayload.distinct_id,
          issueId: posthogLookup.issueId,
          issueUrl: posthogLookup.issueUrl,
          lookupStatus: posthogLookup.lookupStatus,
        },
      };
    }

    const existingFp = state.fingerprints[fingerprint];
    const fpRecord = existingFp || {
      fingerprint,
      firstSubmissionId: fetched.submissionId,
      firstSeenAt: nowIso,
      lastSeenAt: nowIso,
      submissionIds: [],
      linearTicketId: null,
      posthogIssueId: null,
      posthogIssueUrl: null,
      runId: null,
      coveredBuild: null,
      triageClaimedBy: null,
      triageClaimedAt: null,
    };
    fpRecord.lastSeenAt = nowIso;
    if (!fpRecord.submissionIds.includes(fetched.submissionId)) {
      fpRecord.submissionIds.push(fetched.submissionId);
    }
    if (posthogLookup.issueId && !fpRecord.posthogIssueId) {
      fpRecord.posthogIssueId = posthogLookup.issueId;
      fpRecord.posthogIssueUrl = posthogLookup.issueUrl;
    }

    const triage = resolveTriageDecision({
      submissionId: fetched.submissionId,
      crashBuild: crash.appBuild,
      linear,
      fpRecord,
      isReplay: false,
      wasRaceDuplicate,
    });
    state.fingerprints[fingerprint] = fpRecord;
    writeState(stateDir, state);

    const posthogInfo = {
      projectId: posthogLookup.projectId,
      eventUuid: posthogPayload.uuid,
      distinctId: posthogPayload.distinct_id,
      issueId: fpRecord.posthogIssueId ?? posthogLookup.issueId,
      issueUrl: fpRecord.posthogIssueUrl ?? posthogLookup.issueUrl,
      errorTrackingUrl: posthogLookup.errorTrackingUrl,
      lookupStatus: posthogLookup.lookupStatus,
      ...(posthogLookup.lookupError ? { lookupError: posthogLookup.lookupError } : {}),
    };

    return buildTriagePacket({
      submissionId: fetched.submissionId,
      alreadyIngested: wasRaceDuplicate,
      fingerprint,
      issueName,
      issueDescription,
      crash,
      rawLogPath: state.submissions[fetched.submissionId].rawLogPath,
      posthog: posthogInfo,
      linear,
      fpRecord,
      triage,
    });
  });
}

export async function cmdSweep({
  appId,
  limit,
  stateDir = defaultStateDir(),
  env = process.env,
  fetchImpl = fetch,
} = {}) {
  const resolvedAppId = appId || env.ASC_APP_ID || DEFAULT_APP_ID;
  if (limit !== undefined && (!Number.isInteger(limit) || limit <= 0)) {
    throw new Error(`--limit must be a positive integer, got: ${limit}`);
  }

  const allItems = [];
  let nextUrl = `/v1/apps/${encodeURIComponent(resolvedAppId)}/betaFeedbackCrashSubmissions`;
  while (nextUrl) {
    const page = await ascRequest(nextUrl, { env, fetchImpl });
    if (Array.isArray(page.data)) {
      allItems.push(...page.data);
    }
    nextUrl = page.links?.next || null;
  }

  const statePath = path.join(stateDir, 'state.json');
  const seenIds = fs.existsSync(statePath)
    ? await withStateLock(stateDir, () => new Set(Object.keys(readState(stateDir).submissions)))
    : new Set();
  const unseen = allItems
    .filter((item) => item?.id && !seenIds.has(item.id))
    .sort((a, b) => {
      const timeA = Date.parse(a.attributes?.createdDate || '') || 0;
      const timeB = Date.parse(b.attributes?.createdDate || '') || 0;
      if (timeA !== timeB) {
        return timeA - timeB;
      }
      return String(a.id).localeCompare(String(b.id));
    });

  const batch = limit !== undefined ? unseen.slice(0, limit) : unseen;
  const ingested = [];
  const errors = [];

  for (const item of batch) {
    try {
      const packet = await cmdIngest(item.id, { stateDir, env, fetchImpl });
      ingested.push(packet);
    } catch (err) {
      errors.push({
        submissionId: item.id,
        error: redactSecrets(err.message, env),
      });
    }
  }

  const unrecordedFingerprints = fs.existsSync(statePath)
    ? await withStateLock(stateDir, () => {
        const state = readState(stateDir);
        return Object.values(state.fingerprints)
          .filter((fp) => !fp.linearTicketId)
          .map((fp) => ({
            fingerprint: fp.fingerprint,
            firstSubmissionId: fp.firstSubmissionId,
            submissionIds: fp.submissionIds,
            firstSeenAt: fp.firstSeenAt,
            lastSeenAt: fp.lastSeenAt,
            posthogIssueId: fp.posthogIssueId ?? null,
            posthogIssueUrl: fp.posthogIssueUrl ?? null,
            triageClaimedBy: fp.triageClaimedBy ?? null,
          }));
      })
    : [];

  return {
    result: {
      command: 'sweep',
      appId: resolvedAppId,
      totalListed: allItems.length,
      unseenCount: unseen.length,
      attemptedCount: batch.length,
      ingested,
      errors,
      unrecordedFingerprints,
    },
    hasErrors: errors.length > 0,
  };
}

export async function cmdRecordTicket(
  submissionId,
  linearId,
  { posthogIssueId, runId, stateDir = defaultStateDir(), env = process.env } = {},
) {
  if (!submissionId || !linearId) {
    throw new Error('Usage: record-ticket <submissionId> <linearId> [--posthog-issue-id <id>] [--run-id <id>]');
  }
  const apiBase = (env.POSTHOG_API_BASE_URL || DEFAULT_POSTHOG_API_BASE_URL).replace(/\/$/, '');
  const projectId = env.POSTHOG_PROJECT_ID || DEFAULT_POSTHOG_PROJECT_ID;

  return withStateLock(stateDir, () => {
    const state = readState(stateDir);
    const sub = state.submissions[submissionId];
    if (!sub) {
      throw new Error(`Unknown submission ID: ${submissionId}`);
    }
    const fpRecord = state.fingerprints[sub.fingerprint];
    if (!fpRecord) {
      throw new Error(`No fingerprint record found for submission: ${submissionId}`);
    }

    const subBuild = sub.crash?.appBuild ?? null;
    if (fpRecord.linearTicketId && fpRecord.linearTicketId !== linearId) {
      fpRecord.coveredBuild = subBuild ?? fpRecord.coveredBuild ?? null;
      fpRecord.regressionClaimedBy = null;
      fpRecord.regressionClaimedAt = null;
    } else if (subBuild) {
      fpRecord.coveredBuild =
        !fpRecord.coveredBuild || compareBuildVersions(subBuild, fpRecord.coveredBuild) > 0
          ? subBuild
          : fpRecord.coveredBuild;
    }

    fpRecord.linearTicketId = linearId;
    if (posthogIssueId) {
      fpRecord.posthogIssueId = posthogIssueId;
      fpRecord.posthogIssueUrl = `${apiBase}/project/${projectId}/error_tracking/${posthogIssueId}`;
    }
    if (runId) {
      fpRecord.runId = runId;
    }
    fpRecord.recordedAt = new Date().toISOString();

    state.fingerprints[sub.fingerprint] = fpRecord;
    writeState(stateDir, state);

    return {
      command: 'record-ticket',
      submissionId,
      fingerprint: sub.fingerprint,
      linearTicketId: fpRecord.linearTicketId,
      posthogIssueId: fpRecord.posthogIssueId ?? null,
      posthogIssueUrl: fpRecord.posthogIssueUrl ?? null,
      runId: fpRecord.runId ?? null,
      coveredBuild: fpRecord.coveredBuild ?? null,
    };
  });
}

export async function cmdEnroll({ appId, env = process.env, fetchImpl = fetch } = {}) {
  const resolvedAppId = appId || env.ASC_APP_ID || DEFAULT_APP_ID;
  const webhookUrl = env.IOS_CRASH_WEBHOOK_URL;
  const webhookSecret = env.IOS_CRASH_WEBHOOK_SECRET;
  const missing = [];
  if (!webhookUrl) {
    missing.push('IOS_CRASH_WEBHOOK_URL');
  }
  if (!webhookSecret) {
    missing.push('IOS_CRASH_WEBHOOK_SECRET');
  }
  if (missing.length > 0) {
    throw new Error(`Missing required webhook configuration: ${missing.join(', ')}`);
  }

  const webhooks = [];
  let nextUrl = `/v1/apps/${encodeURIComponent(resolvedAppId)}/webhooks`;
  while (nextUrl) {
    const page = await ascRequest(nextUrl, { env, fetchImpl });
    if (Array.isArray(page.data)) {
      webhooks.push(...page.data);
    }
    nextUrl = page.links?.next || null;
  }

  const existing = webhooks.find((hook) => hook.attributes?.url === webhookUrl);
  const attributes = {
    enabled: true,
    eventTypes: [WEBHOOK_EVENT_TYPE],
    name: WEBHOOK_NAME,
    secret: webhookSecret,
    url: webhookUrl,
  };

  if (existing) {
    const updated = await ascRequest(`/v1/webhooks/${encodeURIComponent(existing.id)}`, {
      method: 'PATCH',
      body: {
        data: {
          type: 'webhooks',
          id: existing.id,
          attributes,
        },
      },
      env,
      fetchImpl,
    });
    return {
      command: 'enroll',
      action: 'updated',
      appId: resolvedAppId,
      webhookId: updated.data?.id || existing.id,
      enabled: true,
      eventTypes: [WEBHOOK_EVENT_TYPE],
    };
  }

  const created = await ascRequest('/v1/webhooks', {
    method: 'POST',
    body: {
      data: {
        type: 'webhooks',
        attributes,
        relationships: {
          app: {
            data: {
              type: 'apps',
              id: resolvedAppId,
            },
          },
        },
      },
    },
    env,
    fetchImpl,
  });

  return {
    command: 'enroll',
    action: 'created',
    appId: resolvedAppId,
    webhookId: created.data?.id ?? null,
    enabled: true,
    eventTypes: [WEBHOOK_EVENT_TYPE],
  };
}

export async function runCli(argv, { env = process.env, fetchImpl = fetch } = {}) {
  const { values, positionals } = parseArgs({
    args: argv,
    allowPositionals: true,
    options: {
      'state-dir': { type: 'string' },
      'app-id': { type: 'string' },
      limit: { type: 'string' },
      'posthog-issue-id': { type: 'string' },
      'run-id': { type: 'string' },
    },
  });

  const [command, ...rest] = positionals;
  const stateDir = values['state-dir'] || defaultStateDir();

  switch (command) {
    case 'fetch': {
      if (!rest[0]) {
        throw new Error('Usage: ios-crashes.mjs fetch <submissionId>');
      }
      const output = await cmdFetch(rest[0], { env, fetchImpl });
      return { exitCode: 0, output };
    }
    case 'ingest': {
      if (!rest[0]) {
        throw new Error('Usage: ios-crashes.mjs ingest <submissionId> [--state-dir <dir>]');
      }
      const output = await cmdIngest(rest[0], { stateDir, env, fetchImpl });
      return { exitCode: 0, output };
    }
    case 'sweep': {
      const limit = values.limit !== undefined ? Number(values.limit) : undefined;
      const { result, hasErrors } = await cmdSweep({
        appId: values['app-id'],
        limit,
        stateDir,
        env,
        fetchImpl,
      });
      return { exitCode: hasErrors ? 1 : 0, output: result };
    }
    case 'record-ticket': {
      const output = await cmdRecordTicket(rest[0], rest[1], {
        posthogIssueId: values['posthog-issue-id'],
        runId: values['run-id'],
        stateDir,
        env,
      });
      return { exitCode: 0, output };
    }
    case 'enroll': {
      const output = await cmdEnroll({ appId: values['app-id'], env, fetchImpl });
      return { exitCode: 0, output };
    }
    default:
      throw new Error(
        `Unknown command "${command || ''}". Expected one of: fetch, ingest, sweep, record-ticket, enroll`,
      );
  }
}

const isDirectExecution =
  process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (isDirectExecution) {
  runCli(process.argv.slice(2))
    .then(({ exitCode, output }) => {
      process.stdout.write(`${JSON.stringify(output, null, 2)}\n`);
      if (exitCode !== 0) {
        process.exitCode = exitCode;
      }
    })
    .catch((err) => {
      process.stderr.write(`${redactSecrets(err.message)}\n`);
      process.exitCode = 1;
    });
}
