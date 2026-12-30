#!/usr/bin/env node

import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

const DEFAULT_ASC_API_BASE_URL = "https://api.appstoreconnect.apple.com";
const DEFAULT_ASC_APP_ID = "6849857469";
const DEFAULT_POSTHOG_CAPTURE_URL = "https://us.i.posthog.com/i/v0/e/";
const DEFAULT_POSTHOG_API_BASE_URL = "https://us.posthog.com";
const DEFAULT_POSTHOG_PROJECT_ID = "836202";
const DEFAULT_POSTHOG_PROJECT_TOKEN = "phc_uEUz8WQBXmMnTVowkRJguFvgDo3XoYZqJmFaby8XJD38";
const DEFAULT_LINEAR_API_URL = "https://api.linear.app/graphql";
const LINEAR_TEAM_KEY = "MEAT";
const STATE_APP_ID = "meatbox-crashes";
const STATE_VERSION = 1;
const LOCK_POLL_MS = 25;
const IN_APP_IMAGES = new Set(["MeatboxiOS", "MeatboxNotificationService", "MeatboxWidgets"]);
const ACTIVE_LINEAR_STATE_TYPES = new Set(["triage", "backlog", "unstarted", "started"]);
const VALID_RESOURCE_ID_RE = /^[A-Za-z0-9_-]+$/;
const VALID_LINEAR_ID_RE = /^[A-Za-z][A-Za-z0-9]*-\d+$/;
const EMAIL_RE = /\S*@\S*/g;
const LOOPBACK_HOSTS = new Set(["127.0.0.1", "[::1]", "localhost"]);
const STATE_TOP_KEYS = ["app", "fingerprints", "submissions", "version"];
const LOCK_TOP_KEYS = ["app", "createdAt", "pid"];
const RECLAIM_LOCK_TOP_KEYS = ["app", "createdAt", "pid", "role"];

const LINEAR_ACTIVE_ISSUES_QUERY = `query MeatActiveIssues($teamKey: String!, $after: String) {
  issues(
    first: 100
    after: $after
    filter: {
      team: { key: { eq: $teamKey } }
      state: { type: { in: ["triage", "backlog", "unstarted", "started"] } }
    }
  ) {
    nodes {
      id
      identifier
      title
      description
      url
      state {
        name
        type
      }
    }
    pageInfo {
      hasNextPage
      endCursor
    }
  }
}`;

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function toNullProtoMap(obj) {
  const out = Object.create(null);
  for (const [key, value] of Object.entries(obj)) {
    Object.defineProperty(out, key, {
      value,
      enumerable: true,
      writable: true,
      configurable: true,
    });
  }
  return out;
}

function hasExactKeys(obj, sortedExpectedKeys) {
  const keys = Object.keys(obj).sort();
  if (keys.length !== sortedExpectedKeys.length) {
    return false;
  }
  for (let i = 0; i < keys.length; i += 1) {
    if (keys[i] !== sortedExpectedKeys[i]) {
      return false;
    }
  }
  return true;
}

function validateSubmissionId(id) {
  if (typeof id !== "string" || !VALID_RESOURCE_ID_RE.test(id)) {
    throw new Error("Invalid submission ID");
  }
  return id;
}

function validateResourceId(id, label) {
  if (typeof id !== "string" || !VALID_RESOURCE_ID_RE.test(id)) {
    throw new Error(`Invalid ${label}`);
  }
  return id;
}

function validateLinearId(id) {
  if (typeof id !== "string" || !VALID_LINEAR_ID_RE.test(id)) {
    throw new Error("Invalid Linear issue ID");
  }
  return id;
}

function sha256Hex(text) {
  return crypto.createHash("sha256").update(text).digest("hex");
}

function deterministicUuid(seed) {
  const bytes = crypto.createHash("sha256").update(seed).digest().subarray(0, 16);
  bytes[6] = (bytes[6] & 0x0f) | 0x50;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString("hex");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

function deterministicDistinctId(submissionId) {
  return `tf_crash_${sha256Hex(`meatbox-ios-crash:distinct:${submissionId}`).slice(0, 24)}`;
}

function scrubEmails(text, explicitEmail) {
  if (typeof text !== "string") {
    return null;
  }
  let cleaned = text;
  if (typeof explicitEmail === "string" && explicitEmail.trim().length > 0) {
    const escaped = explicitEmail.trim().replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    cleaned = cleaned.replace(new RegExp(`\\S*${escaped}\\S*`, "gi"), "[redacted-email]");
  }
  return cleaned.replace(EMAIL_RE, "[redacted-email]");
}

function clipText(text, maxChars) {
  if (typeof text !== "string") {
    return "";
  }
  const normalized = text.replace(/\s+/g, " ").trim();
  if (normalized.length <= maxChars) {
    return normalized;
  }
  return `${normalized.slice(0, maxChars - 1)}…`;
}

function slugToken(value, maxLen) {
  const cleaned = String(value || "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
  return cleaned.slice(0, maxLen) || "crash";
}

function normalizeHexAddress(value) {
  if (value === null || value === undefined) {
    return null;
  }
  if (typeof value === "bigint") {
    return `0x${value.toString(16)}`;
  }
  if (typeof value === "number" && Number.isFinite(value) && value >= 0) {
    return `0x${BigInt(Math.trunc(value)).toString(16)}`;
  }
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (/^0x[0-9a-fA-F]+$/.test(trimmed)) {
      return `0x${BigInt(trimmed).toString(16)}`;
    }
    if (/^\d+$/.test(trimmed)) {
      return `0x${BigInt(trimmed).toString(16)}`;
    }
  }
  return null;
}

function normalizeTerminationCode(value) {
  if (value === null || value === undefined) {
    return null;
  }
  if (typeof value === "number" && Number.isInteger(value) && value >= 0) {
    return `0x${BigInt(value).toString(16)}`;
  }
  if (typeof value === "bigint" && value >= 0n) {
    return `0x${value.toString(16)}`;
  }
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (/^0x[0-9a-fA-F]+$/.test(trimmed)) {
      return `0x${BigInt(trimmed).toString(16)}`;
    }
    if (/^\d+$/.test(trimmed)) {
      return `0x${BigInt(trimmed).toString(16)}`;
    }
  }
  return null;
}

function normalizeTermination(namespace, code, rawReason) {
  let ns = typeof namespace === "string" && namespace.trim() ? namespace.trim().toUpperCase() : null;
  let normalizedCode = normalizeTerminationCode(code);

  if ((!ns || !normalizedCode) && typeof rawReason === "string" && rawReason.trim()) {
    const text = rawReason.trim();
    const nsCodeMatch = text.match(/Namespace\s+([A-Za-z0-9_.-]+)\s*,\s*Code\s+(0x[0-9a-fA-F]+|\d+)/i);
    if (nsCodeMatch) {
      ns = ns || nsCodeMatch[1].toUpperCase();
      normalizedCode = normalizedCode || normalizeTerminationCode(nsCodeMatch[2]);
    } else {
      const shortMatch = text.match(/^([A-Za-z0-9_.-]+)\s+(0x[0-9a-fA-F]+|\d+)(?:\b|$)/);
      if (shortMatch) {
        ns = ns || shortMatch[1].toUpperCase();
        normalizedCode = normalizedCode || normalizeTerminationCode(shortMatch[2]);
      }
    }
  }

  const normalizedReason =
    ns && normalizedCode
      ? `${ns} ${normalizedCode}`
      : typeof rawReason === "string" && rawReason.trim()
        ? rawReason.trim()
        : null;

  return {
    namespace: ns,
    code: normalizedCode,
    reason: normalizedReason,
  };
}

function normalizeAppleTimestamp(raw) {
  if (typeof raw !== "string" || !raw.trim()) {
    return null;
  }
  const trimmed = raw.trim();
  const appleMatch = trimmed.match(
    /^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})(?:\.(\d+))?\s*([+-]\d{2}):?(\d{2})$/
  );
  if (appleMatch) {
    const frac = appleMatch[3] ? `.${appleMatch[3].slice(0, 3).padEnd(3, "0")}` : "";
    const offset = `${appleMatch[4]}:${appleMatch[5]}`;
    const parsed = new Date(`${appleMatch[1]}T${appleMatch[2]}${frac}${offset}`);
    if (!Number.isNaN(parsed.getTime())) {
      return parsed.toISOString();
    }
  }
  const direct = new Date(trimmed);
  if (!Number.isNaN(direct.getTime())) {
    return direct.toISOString();
  }
  return null;
}

function findBinaryImageForAddress(binaryImages, addressHex, imageName) {
  if (addressHex) {
    try {
      const addr = BigInt(addressHex);
      for (const img of binaryImages) {
        if (img.start !== null && img.end !== null && addr >= img.start && addr <= img.end) {
          return img;
        }
      }
    } catch {
      return null;
    }
  }
  if (imageName) {
    return binaryImages.find((img) => img.name === imageName) || null;
  }
  return null;
}

function sanitizeFrame(rawFrame) {
  const image = rawFrame.image || "<unknown>";
  const inApp = IN_APP_IMAGES.has(image);
  const address = normalizeHexAddress(rawFrame.address);
  const offset =
    typeof rawFrame.offset === "number" && Number.isFinite(rawFrame.offset) && rawFrame.offset >= 0
      ? Math.trunc(rawFrame.offset)
      : null;

  if (!inApp) {
    return {
      image,
      address,
      offset,
      in_app: false,
      symbol: null,
      file: null,
      line: null,
    };
  }

  return {
    image,
    address,
    offset,
    in_app: true,
    symbol: typeof rawFrame.symbol === "string" && rawFrame.symbol.trim() ? rawFrame.symbol.trim() : null,
    file: typeof rawFrame.file === "string" && rawFrame.file.trim() ? rawFrame.file.trim() : null,
    line: typeof rawFrame.line === "number" && Number.isInteger(rawFrame.line) ? rawFrame.line : null,
  };
}

function parseTextBinaryImages(lines) {
  const images = [];
  let inSection = false;
  for (const line of lines) {
    if (!inSection) {
      if (/^Binary Images:\s*$/i.test(line.trim())) {
        inSection = true;
      }
      continue;
    }
    const trimmed = line.trim();
    if (!trimmed) {
      if (images.length > 0) {
        break;
      }
      continue;
    }
    const match = trimmed.match(
      /^(0x[0-9a-fA-F]+)\s*-\s*(0x[0-9a-fA-F]+)\s+\+?(\S+)\s+(\S+)\s+<([^>]+)>\s*(.*)$/
    );
    if (!match) {
      if (images.length > 0 && !trimmed.startsWith("0x")) {
        break;
      }
      continue;
    }
    images.push({
      start: BigInt(match[1]),
      end: BigInt(match[2]),
      name: match[3].replace(/^"|"$/g, ""),
      arch: match[4],
      uuid: match[5],
      path: match[6].trim(),
    });
  }
  return images;
}

function parseTextFrameLine(line, binaryImages) {
  const match = line.match(/^\s*(\d+)\s+(.+?)\s+(0x[0-9a-fA-F]+)\s+(.*)$/);
  if (!match) {
    return null;
  }
  const image = match[2].trim();
  const address = normalizeHexAddress(match[3]);
  const detail = match[4].trim();

  let offset = null;
  let symbol = null;
  let file = null;
  let lineNum = null;

  const unsymMatch = detail.match(/^(0x[0-9a-fA-F]+)\s+\+\s+(\d+)\s*$/);
  if (unsymMatch) {
    offset = Number(unsymMatch[2]);
  } else {
    const fileLineMatch = detail.match(/^(.+)\s+\+\s+(\d+)\s+\(([^()]+):(\d+)\)\s*$/);
    if (fileLineMatch) {
      symbol = fileLineMatch[1].trim();
      file = fileLineMatch[3].trim();
      lineNum = Number(fileLineMatch[4]);
    } else {
      const fileOnlyMatch = detail.match(/^(.+)\s+\+\s+(\d+)\s+\(([^()]+)\)\s*$/);
      if (fileOnlyMatch) {
        symbol = fileOnlyMatch[1].trim();
        file = fileOnlyMatch[3].trim();
      } else {
        const symOnlyMatch = detail.match(/^(.+)\s+\+\s+(\d+)\s*$/);
        if (symOnlyMatch) {
          symbol = symOnlyMatch[1].trim();
        } else if (detail) {
          symbol = detail;
        }
      }
    }
  }

  const img = findBinaryImageForAddress(binaryImages, address, image);
  if (img && address) {
    const computed = BigInt(address) - img.start;
    if (computed >= 0n) {
      offset = Number(computed);
    }
  }

  return sanitizeFrame({
    image,
    address,
    offset,
    symbol,
    file,
    line: lineNum,
  });
}

function parseCompactAddressesLine(line, binaryImages) {
  const trimmed = line.trim();
  if (!trimmed) {
    return [];
  }
  const stripped = trimmed.replace(/^\(/, "").replace(/\)$/, "").trim();
  if (!stripped) {
    return [];
  }
  const tokens = stripped.split(/\s+/);
  if (!tokens.every((token) => /^0x[0-9a-fA-F]+$/.test(token))) {
    return [];
  }
  return tokens.map((token) => {
    const address = normalizeHexAddress(token);
    const img = findBinaryImageForAddress(binaryImages, address, null);
    let offset = null;
    if (img && address) {
      const computed = BigInt(address) - img.start;
      if (computed >= 0n) {
        offset = Number(computed);
      }
    }
    return sanitizeFrame({
      image: img ? img.name : "<unknown>",
      address,
      offset,
      symbol: null,
      file: null,
      line: null,
    });
  });
}

function parseTextLastExceptionBacktrace(lines, binaryImages) {
  const frames = [];
  let inSection = false;
  for (const line of lines) {
    if (!inSection) {
      if (/^Last Exception Backtrace:\s*$/i.test(line.trim())) {
        inSection = true;
      }
      continue;
    }
    const trimmed = line.trim();
    if (!trimmed) {
      if (frames.length > 0) {
        break;
      }
      continue;
    }
    if (/^(Thread\s+\d+|Binary Images:|Kernel Triage:|EOF)/i.test(trimmed)) {
      break;
    }
    const parsedFrame = parseTextFrameLine(line, binaryImages);
    if (parsedFrame) {
      frames.push(parsedFrame);
      continue;
    }
    const compactFrames = parseCompactAddressesLine(line, binaryImages);
    if (compactFrames.length > 0) {
      frames.push(...compactFrames);
      continue;
    }
    if (frames.length > 0) {
      break;
    }
  }
  return frames;
}

function parseTextCrashedThread(lines, triggeredByThread, binaryImages) {
  const targetHeaders = [];
  if (Number.isInteger(triggeredByThread)) {
    targetHeaders.push(new RegExp(`^Thread\\s+${triggeredByThread}\\s+Crashed:(?:.*)?$`, "i"));
  }
  targetHeaders.push(/^Thread\s+\d+\s+Crashed:(?:.*)?$/i);
  if (Number.isInteger(triggeredByThread)) {
    targetHeaders.push(new RegExp(`^Thread\\s+${triggeredByThread}:(?:.*)?$`, "i"));
  }

  for (const headerRe of targetHeaders) {
    let startIdx = -1;
    for (let i = 0; i < lines.length; i += 1) {
      if (headerRe.test(lines[i].trim())) {
        startIdx = i + 1;
        break;
      }
    }
    if (startIdx < 0) {
      continue;
    }
    const frames = [];
    for (let i = startIdx; i < lines.length; i += 1) {
      const trimmed = lines[i].trim();
      if (!trimmed) {
        if (frames.length > 0) {
          break;
        }
        continue;
      }
      if (/^(Thread\s+\d+|Binary Images:|EOF)/i.test(trimmed)) {
        break;
      }
      const parsedFrame = parseTextFrameLine(lines[i], binaryImages);
      if (parsedFrame) {
        frames.push(parsedFrame);
      } else if (frames.length > 0) {
        break;
      }
    }
    if (frames.length > 0) {
      return frames;
    }
  }
  return [];
}

function parseVersionHeader(raw) {
  if (typeof raw !== "string" || !raw.trim()) {
    return { appVersion: null, appBuild: null };
  }
  const trimmed = raw.trim();
  const match = trimmed.match(/^([^\s(]+)\s*\(([^)]+)\)\s*$/);
  if (match) {
    return { appVersion: match[1].trim(), appBuild: match[2].trim() };
  }
  return { appVersion: trimmed, appBuild: null };
}

function parseTextCrashLog(rawText) {
  const lines = rawText.replace(/\r\n/g, "\n").split("\n");
  const headers = Object.create(null);

  for (const line of lines) {
    if (/^(Last Exception Backtrace:|Thread\s+\d+|Binary Images:)/i.test(line.trim())) {
      break;
    }
    const match = line.match(/^([A-Za-z0-9 /._-]+?):\s*(.*)$/);
    if (match) {
      const key = match[1].trim().toLowerCase();
      if (!Object.hasOwn(headers, key)) {
        headers[key] = match[2].trim();
      }
    }
  }

  const processHeader = headers["process"] || null;
  const processName = processHeader ? processHeader.replace(/\s*\[\d+\]\s*$/, "").trim() : null;
  const { appVersion, appBuild } = parseVersionHeader(headers["version"]);
  const triggeredRaw = headers["triggered by thread"];
  const triggeredByThread =
    typeof triggeredRaw === "string" && /^\d+$/.test(triggeredRaw) ? Number(triggeredRaw) : null;
  const termination = normalizeTermination(null, null, headers["termination reason"] || null);
  const binaryImages = parseTextBinaryImages(lines);
  const lastExceptionFrames = parseTextLastExceptionBacktrace(lines, binaryImages);
  const crashedThreadFrames = parseTextCrashedThread(lines, triggeredByThread, binaryImages);
  const frames = lastExceptionFrames.length > 0 ? lastExceptionFrames : crashedThreadFrames;
  const frameSource = lastExceptionFrames.length > 0 ? "last_exception_backtrace" : "crashed_thread";

  return {
    format: "text",
    incidentId: headers["incident identifier"] || null,
    process: processName,
    bundleId: headers["identifier"] || null,
    appVersion,
    appBuild,
    crashedAt: normalizeAppleTimestamp(headers["date/time"] || null),
    osVersion: headers["os version"] || null,
    hardwareModel: headers["hardware model"] || null,
    exceptionType: headers["exception type"] || null,
    exceptionCodes: headers["exception codes"] || null,
    terminationNamespace: termination.namespace,
    terminationCode: termination.code,
    terminationReason: termination.reason,
    triggeredByThread,
    frameSource,
    frames,
  };
}

function parseIpsJsonParts(rawText) {
  const trimmed = rawText.trim();
  try {
    const single = JSON.parse(trimmed);
    if (isPlainObject(single)) {
      return { header: null, body: single };
    }
  } catch {
    const newlineIdx = trimmed.indexOf("\n");
    if (newlineIdx > 0) {
      try {
        const first = JSON.parse(trimmed.slice(0, newlineIdx));
        const second = JSON.parse(trimmed.slice(newlineIdx + 1));
        if (isPlainObject(first) && isPlainObject(second)) {
          return { header: first, body: second };
        }
      } catch {
        throw new Error("Malformed .ips JSON crash log");
      }
    }
  }
  throw new Error("Malformed .ips JSON crash log");
}

function parseIpsFrameList(rawFrames, usedImages) {
  if (!Array.isArray(rawFrames)) {
    return [];
  }
  const binaryImages = usedImages.map((img) => {
    const base = typeof img?.base === "number" ? BigInt(img.base) : null;
    const size = typeof img?.size === "number" && img.size > 0 ? BigInt(img.size) : 1n;
    const name =
      img?.name ||
      (typeof img?.path === "string" && img.path ? path.posix.basename(img.path) : "<unknown>");
    return {
      start: base,
      end: base !== null ? base + size - 1n : null,
      name,
    };
  });

  const frames = [];
  for (const entry of rawFrames) {
    if (typeof entry === "string") {
      const address = normalizeHexAddress(entry);
      const img = findBinaryImageForAddress(binaryImages, address, null);
      let offset = null;
      if (img && address) {
        const computed = BigInt(address) - img.start;
        if (computed >= 0n) {
          offset = Number(computed);
        }
      }
      frames.push(
        sanitizeFrame({
          image: img ? img.name : "<unknown>",
          address,
          offset,
          symbol: null,
          file: null,
          line: null,
        })
      );
      continue;
    }
    if (!isPlainObject(entry)) {
      continue;
    }
    const imgIndex = typeof entry.imageIndex === "number" ? entry.imageIndex : -1;
    const img = imgIndex >= 0 && imgIndex < binaryImages.length ? binaryImages[imgIndex] : null;
    const offset =
      typeof entry.imageOffset === "number" && Number.isFinite(entry.imageOffset)
        ? Math.trunc(entry.imageOffset)
        : null;
    const address =
      img && img.start !== null && offset !== null
        ? normalizeHexAddress(img.start + BigInt(offset))
        : normalizeHexAddress(entry.address);
    frames.push(
      sanitizeFrame({
        image: img ? img.name : "<unknown>",
        address,
        offset,
        symbol: typeof entry.symbol === "string" ? entry.symbol : null,
        file: typeof entry.sourceFile === "string" ? entry.sourceFile : null,
        line: typeof entry.sourceLine === "number" ? entry.sourceLine : null,
      })
    );
  }
  return frames;
}

function parseIpsCrashLog(rawText) {
  const { header, body } = parseIpsJsonParts(rawText);
  const bundleInfo = isPlainObject(body.bundleInfo) ? body.bundleInfo : {};
  const osInfo = isPlainObject(body.osVersion) ? body.osVersion : null;
  const exception = isPlainObject(body.exception) ? body.exception : {};
  const term = isPlainObject(body.termination) ? body.termination : {};
  const usedImages = Array.isArray(body.usedImages) ? body.usedImages : [];

  let osVersion = null;
  if (osInfo) {
    const train = typeof osInfo.train === "string" ? osInfo.train.trim() : "";
    const build = typeof osInfo.build === "string" ? osInfo.build.trim() : "";
    if (train && build) {
      osVersion = `${train} (${build})`;
    } else if (train || build) {
      osVersion = train || build;
    }
  } else if (typeof body.osVersion === "string") {
    osVersion = body.osVersion.trim();
  } else if (typeof header?.os_version === "string") {
    osVersion = header.os_version.trim();
  }

  let exceptionType = null;
  if (typeof exception.type === "string" && exception.type.trim()) {
    const baseType = exception.type.trim();
    const signal = typeof exception.signal === "string" && exception.signal.trim()
      ? exception.signal.trim()
      : null;
    exceptionType = signal && !baseType.includes(signal) ? `${baseType} (${signal})` : baseType;
  }

  const termination = normalizeTermination(
    term.namespace ?? null,
    term.code ?? null,
    term.indicator ?? (Array.isArray(term.reasons) ? term.reasons.join("; ") : null)
  );

  const triggeredByThread =
    typeof body.faultingThread === "number" && Number.isInteger(body.faultingThread)
      ? body.faultingThread
      : Array.isArray(body.threads)
        ? body.threads.findIndex((t) => isPlainObject(t) && t.triggered === true)
        : null;
  const normalizedTriggered =
    typeof triggeredByThread === "number" && triggeredByThread >= 0 ? triggeredByThread : null;

  const lastExceptionFrames = parseIpsFrameList(body.lastExceptionBacktrace, usedImages);
  const crashedThread =
    normalizedTriggered !== null && Array.isArray(body.threads)
      ? body.threads[normalizedTriggered]
      : null;
  const crashedThreadFrames = parseIpsFrameList(crashedThread?.frames, usedImages);
  const frames = lastExceptionFrames.length > 0 ? lastExceptionFrames : crashedThreadFrames;
  const frameSource = lastExceptionFrames.length > 0 ? "last_exception_backtrace" : "crashed_thread";

  return {
    format: "ips",
    incidentId: body.incident || header?.incident_id || null,
    process: body.procName || header?.app_name || null,
    bundleId: bundleInfo.CFBundleIdentifier || header?.bundleID || null,
    appVersion: bundleInfo.CFBundleShortVersionString || header?.app_version || null,
    appBuild:
      bundleInfo.CFBundleVersion !== undefined && bundleInfo.CFBundleVersion !== null
        ? String(bundleInfo.CFBundleVersion)
        : header?.build_version !== undefined && header?.build_version !== null
          ? String(header.build_version)
          : null,
    crashedAt: normalizeAppleTimestamp(body.captureTime || header?.timestamp || null),
    osVersion,
    hardwareModel: body.modelCode || null,
    exceptionType,
    exceptionCodes: typeof exception.codes === "string" ? exception.codes : null,
    terminationNamespace: termination.namespace,
    terminationCode: termination.code,
    terminationReason: termination.reason,
    triggeredByThread: normalizedTriggered,
    frameSource,
    frames,
  };
}

export function parseAppleCrashLog(rawText) {
  if (typeof rawText !== "string" || !rawText.trim()) {
    throw new Error("Empty crash log");
  }
  if (rawText.trimStart().startsWith("{")) {
    return parseIpsCrashLog(rawText);
  }
  return parseTextCrashLog(rawText);
}

function isSystemTermination(parsed) {
  return Boolean(
    parsed.terminationNamespace &&
      parsed.terminationCode &&
      parsed.terminationNamespace.toUpperCase() !== "SIGNAL"
  );
}

function canonicalFrameKey(frame, appBuild) {
  if (frame.in_app) {
    if (frame.symbol) {
      return `${frame.image}:sym:${frame.symbol}`;
    }
    const loc =
      frame.offset !== null && frame.offset !== undefined
        ? `0x${frame.offset.toString(16)}`
        : frame.address || "unknown";
    return `${frame.image}:off:${loc}:b:${appBuild || "unknown"}`;
  }
  const loc =
    frame.offset !== null && frame.offset !== undefined
      ? `0x${frame.offset.toString(16)}`
      : frame.address || "unknown";
  return `${frame.image}:sys:${loc}`;
}

export function computeCrashFingerprint(parsedCrash) {
  const processName = parsedCrash.process || parsedCrash.bundleId || "unknown-process";
  const normalizedTerm = normalizeTermination(
    parsedCrash.terminationNamespace,
    parsedCrash.terminationCode,
    parsedCrash.terminationReason
  );
  const frames = Array.isArray(parsedCrash.frames) ? parsedCrash.frames : [];
  const inAppFrames = frames.filter((frame) => frame.in_app);

  let basis;
  let slugPart;
  let issueName;
  let detailPart;

  if (isSystemTermination({
    terminationNamespace: normalizedTerm.namespace,
    terminationCode: normalizedTerm.code,
  })) {
    basis = {
      kind: "system_termination",
      process: processName,
      namespace: normalizedTerm.namespace,
      code: normalizedTerm.code,
    };
    slugPart = slugToken(`${normalizedTerm.namespace}-${normalizedTerm.code}`, 32);
    issueName = `${processName}: ${normalizedTerm.namespace} ${normalizedTerm.code}`;
    detailPart = `${normalizedTerm.namespace} ${normalizedTerm.code}`;
  } else {
    const normalizedException = (parsedCrash.exceptionType || "UNKNOWN_EXCEPTION")
      .replace(/\s+/g, " ")
      .trim()
      .toUpperCase();
    const frameKeys =
      inAppFrames.length > 0
        ? inAppFrames.map((frame) => canonicalFrameKey(frame, parsedCrash.appBuild))
        : frames.map((frame) => canonicalFrameKey(frame, parsedCrash.appBuild));
    basis = {
      kind: "exception",
      process: processName,
      exceptionType: normalizedException,
      frameSource: parsedCrash.frameSource || "crashed_thread",
      frames: frameKeys,
    };
    slugPart = slugToken(normalizedException, 32);
    const topInApp = inAppFrames[0] || null;
    const topLabel = topInApp
      ? topInApp.symbol ||
        (topInApp.offset !== null
          ? `${topInApp.image}+0x${topInApp.offset.toString(16)}`
          : topInApp.image)
      : null;
    issueName = topLabel
      ? `${processName}: ${parsedCrash.exceptionType || "Crash"} in ${topLabel}`
      : `${processName}: ${parsedCrash.exceptionType || "Crash"}`;
    const fileLoc =
      topInApp && topInApp.file
        ? topInApp.line !== null
          ? ` (${topInApp.file}:${topInApp.line})`
          : ` (${topInApp.file})`
        : "";
    detailPart = topLabel ? `${topLabel}${fileLoc}` : parsedCrash.exceptionCodes || "No in-app frames";
  }

  const hash = sha256Hex(JSON.stringify(basis)).slice(0, 16);
  const fingerprint = `ios-${slugPart}-${hash}`;

  const versionPart = parsedCrash.appVersion
    ? parsedCrash.appBuild
      ? `${parsedCrash.appVersion} (${parsedCrash.appBuild})`
      : parsedCrash.appVersion
    : parsedCrash.appBuild
      ? `build ${parsedCrash.appBuild}`
      : "unknown version";
  const envPart = [parsedCrash.hardwareModel, parsedCrash.osVersion].filter(Boolean).join(" / ");
  const rawDescription = [
    `${processName} ${versionPart}`,
    envPart || null,
    parsedCrash.exceptionType || null,
    detailPart || null,
  ]
    .filter(Boolean)
    .join(" — ");

  return {
    fingerprint,
    issueName: clipText(issueName, 255),
    issueDescription: clipText(rawDescription, 255),
  };
}

export function compareBuilds(left, right) {
  if (typeof left !== "string" || typeof right !== "string") {
    return null;
  }
  const a = left.trim();
  const b = right.trim();
  if (!a || !b) {
    return null;
  }
  const aParts = a.split(".");
  const bParts = b.split(".");
  if (aParts.every((p) => /^\d+$/.test(p)) && bParts.every((p) => /^\d+$/.test(p))) {
    const len = Math.max(aParts.length, bParts.length);
    for (let i = 0; i < len; i += 1) {
      const av = BigInt(aParts[i] || "0");
      const bv = BigInt(bParts[i] || "0");
      if (av < bv) {
        return -1;
      }
      if (av > bv) {
        return 1;
      }
    }
    return 0;
  }
  return a === b ? 0 : null;
}

export function isBuildCovered(submissionBuild, coveredBuild) {
  if (!coveredBuild || !submissionBuild) {
    return false;
  }
  const cmp = compareBuilds(submissionBuild, coveredBuild);
  return cmp !== null && cmp <= 0;
}

export function decideCrashTriage({ state, fingerprint, submissionId, submissionBuild, linear }) {
  const fingerprints = state && isPlainObject(state.fingerprints) ? state.fingerprints : {};
  const submissions = state && isPlainObject(state.submissions) ? state.submissions : {};
  const fpRecord = Object.hasOwn(fingerprints, fingerprint) ? fingerprints[fingerprint] : null;
  const coveredBuild = fpRecord?.coveredBuild ?? null;

  if (!linear || linear.status !== "ok") {
    return {
      outcome: "linear_unknown",
      ownerSubmissionId: null,
      activeTicket: null,
      coveredBuild,
      linearId: fpRecord?.linearId ?? null,
    };
  }

  const activeTickets = Array.isArray(linear.activeTickets) ? linear.activeTickets : [];
  if (activeTickets.length > 0) {
    return {
      outcome: "active_ticket",
      ownerSubmissionId: null,
      activeTicket: activeTickets[0],
      activeTickets,
      coveredBuild,
      linearId: activeTickets[0].identifier || fpRecord?.linearId || null,
    };
  }

  if (isBuildCovered(submissionBuild, coveredBuild)) {
    return {
      outcome: "build_covered",
      ownerSubmissionId: null,
      activeTicket: null,
      coveredBuild,
      linearId: fpRecord?.linearId ?? null,
    };
  }

  const recordedIds = Array.isArray(fpRecord?.submissionIds) ? fpRecord.submissionIds : [];
  let firstUncoveredId = null;
  for (const sid of recordedIds) {
    const rec = Object.hasOwn(submissions, sid) ? submissions[sid] : null;
    const recBuild = rec?.appBuild ?? null;
    if (!isBuildCovered(recBuild, coveredBuild)) {
      firstUncoveredId = sid;
      break;
    }
  }

  if (firstUncoveredId === null || firstUncoveredId === submissionId) {
    return {
      outcome: "new_ticket_needed",
      ownerSubmissionId: submissionId,
      activeTicket: null,
      coveredBuild,
      linearId: fpRecord?.linearId ?? null,
    };
  }

  return {
    outcome: "triage_in_progress",
    ownerSubmissionId: firstUncoveredId,
    activeTicket: null,
    coveredBuild,
    linearId: fpRecord?.linearId ?? null,
  };
}

function defaultStateDir(env = process.env) {
  const home = env.HOME || os.homedir();
  return path.join(home, ".local", "share", "meatbox-crashes");
}

function emptyState() {
  return {
    app: STATE_APP_ID,
    version: STATE_VERSION,
    submissions: Object.create(null),
    fingerprints: Object.create(null),
  };
}

function assertStateDirSafe(dirPath) {
  try {
    const stat = fs.lstatSync(dirPath);
    if (stat.isSymbolicLink() || !stat.isDirectory()) {
      throw new Error("Refusing non-directory state path");
    }
  } catch (err) {
    if (!err || err.code !== "ENOENT") {
      throw err;
    }
  }
}

function readValidatedState(statePath) {
  assertStateDirSafe(path.dirname(statePath));
  let stat;
  try {
    stat = fs.lstatSync(statePath);
  } catch (err) {
    if (err && err.code === "ENOENT") {
      return { exists: false, state: emptyState() };
    }
    throw new Error("Unable to inspect local state.json");
  }

  if (stat.isSymbolicLink() || !stat.isFile()) {
    throw new Error("Refusing non-regular or symlink state.json");
  }

  const rawText = fs.readFileSync(statePath, "utf8");
  let parsed;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    throw new Error("Refusing unparseable state.json");
  }

  if (
    !isPlainObject(parsed) ||
    !hasExactKeys(parsed, STATE_TOP_KEYS) ||
    parsed.app !== STATE_APP_ID ||
    parsed.version !== STATE_VERSION ||
    !isPlainObject(parsed.submissions) ||
    !isPlainObject(parsed.fingerprints)
  ) {
    throw new Error("Refusing foreign or invalid state.json");
  }

  return {
    exists: true,
    state: {
      app: STATE_APP_ID,
      version: STATE_VERSION,
      submissions: toNullProtoMap(parsed.submissions),
      fingerprints: toNullProtoMap(parsed.fingerprints),
    },
  };
}

function writePrivateFileAtomic(filePath, content) {
  const dir = path.dirname(filePath);
  const tmpName = `${path.basename(filePath)}.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`;
  const tmpPath = path.join(dir, tmpName);
  const flags =
    fs.constants.O_CREAT |
    fs.constants.O_EXCL |
    fs.constants.O_WRONLY |
    (fs.constants.O_NOFOLLOW || 0);
  const fd = fs.openSync(tmpPath, flags, 0o600);
  try {
    fs.fchmodSync(fd, 0o600);
    fs.writeFileSync(fd, content, "utf8");
    fs.fsyncSync(fd);
  } catch (err) {
    fs.closeSync(fd);
    try {
      fs.unlinkSync(tmpPath);
    } catch {
    }
    throw err;
  }
  fs.closeSync(fd);
  try {
    fs.renameSync(tmpPath, filePath);
  } catch (err) {
    try {
      fs.unlinkSync(tmpPath);
    } catch {
    }
    throw err;
  }
}

function writeExclusivePrivateFile(filePath, content) {
  const dir = path.dirname(filePath);
  const tmpName = `.${path.basename(filePath)}.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`;
  const tmpPath = path.join(dir, tmpName);
  const flags =
    fs.constants.O_CREAT |
    fs.constants.O_EXCL |
    fs.constants.O_WRONLY |
    (fs.constants.O_NOFOLLOW || 0);
  let fd;
  try {
    fd = fs.openSync(tmpPath, flags, 0o600);
  } catch {
    throw new Error("Unable to create local crash log file");
  }
  try {
    fs.fchmodSync(fd, 0o600);
    fs.writeFileSync(fd, content, "utf8");
    fs.fsyncSync(fd);
  } catch (err) {
    fs.closeSync(fd);
    try {
      fs.unlinkSync(tmpPath);
    } catch {
    }
    throw err;
  }
  fs.closeSync(fd);
  try {
    fs.linkSync(tmpPath, filePath);
  } catch (err) {
    if (err && err.code === "EEXIST") {
      throw new Error("Refusing to overwrite pre-existing unrecorded crash log");
    }
    throw new Error("Unable to create local crash log file");
  } finally {
    try {
      fs.unlinkSync(tmpPath);
    } catch {
    }
  }
}

function ensurePrivateDir(dirPath) {
  let existed = false;
  try {
    const stat = fs.lstatSync(dirPath);
    if (stat.isSymbolicLink() || !stat.isDirectory()) {
      throw new Error("Refusing non-directory state path");
    }
    existed = true;
  } catch (err) {
    if (!err || err.code !== "ENOENT") {
      throw err;
    }
  }
  if (!existed) {
    fs.mkdirSync(dirPath, { recursive: true, mode: 0o700 });
  }
  fs.chmodSync(dirPath, 0o700);
}

function isPidAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return Boolean(err && err.code === "EPERM");
  }
}

function inspectOwnedLock(lockPath, expectReclaimRole) {
  let stat;
  try {
    stat = fs.lstatSync(lockPath);
  } catch (err) {
    if (err && err.code === "ENOENT") {
      return { status: "missing" };
    }
    throw new Error("Unable to inspect state.lock");
  }

  if (stat.isSymbolicLink() || !stat.isFile()) {
    throw new Error("Refusing symlink or non-regular state.lock");
  }

  let text;
  try {
    text = fs.readFileSync(lockPath, "utf8");
  } catch (err) {
    if (err && err.code === "ENOENT") {
      return { status: "missing" };
    }
    throw new Error("Unable to read state.lock");
  }

  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw new Error("Refusing unparseable state.lock");
  }

  const expectedKeys = expectReclaimRole ? RECLAIM_LOCK_TOP_KEYS : LOCK_TOP_KEYS;
  const roleOk = !expectReclaimRole || parsed.role === "reclaim";
  if (
    !isPlainObject(parsed) ||
    !hasExactKeys(parsed, expectedKeys) ||
    parsed.app !== STATE_APP_ID ||
    !roleOk ||
    !Number.isInteger(parsed.pid) ||
    parsed.pid <= 0 ||
    typeof parsed.createdAt !== "string"
  ) {
    throw new Error("Refusing foreign state.lock");
  }

  return {
    status: "owned",
    ino: stat.ino,
    pid: parsed.pid,
    createdAt: parsed.createdAt,
  };
}

function createTempLockPayloadFile(stateDir, payload) {
  const tmpName = `state.lock.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`;
  const tmpPath = path.join(stateDir, tmpName);
  const flags =
    fs.constants.O_CREAT |
    fs.constants.O_EXCL |
    fs.constants.O_WRONLY |
    (fs.constants.O_NOFOLLOW || 0);
  const fd = fs.openSync(tmpPath, flags, 0o600);
  try {
    fs.fchmodSync(fd, 0o600);
    fs.writeFileSync(fd, `${JSON.stringify(payload)}\n`, "utf8");
    fs.fsyncSync(fd);
    const stat = fs.fstatSync(fd);
    return { tmpPath, ino: stat.ino };
  } catch (err) {
    try {
      fs.unlinkSync(tmpPath);
    } catch {
    }
    throw err;
  } finally {
    fs.closeSync(fd);
  }
}

function tryAtomicHardLink(tmpPath, targetPath) {
  try {
    fs.linkSync(tmpPath, targetPath);
    return true;
  } catch (err) {
    if (err && err.code === "EEXIST") {
      return false;
    }
    throw err;
  }
}

function unlinkIfSameInode(filePath, expectedIno) {
  try {
    const stat = fs.lstatSync(filePath);
    if (!stat.isSymbolicLink() && stat.isFile() && stat.ino === expectedIno) {
      fs.unlinkSync(filePath);
    }
  } catch (err) {
    if (!err || err.code !== "ENOENT") {
      throw err;
    }
  }
}

function delay(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function acquireStateLock(stateDir) {
  const lockPath = path.join(stateDir, "state.lock");
  const reclaimPath = path.join(stateDir, "state.lock.reclaim");

  const lockPayload = {
    app: STATE_APP_ID,
    pid: process.pid,
    createdAt: new Date().toISOString(),
  };
  const { tmpPath, ino: myLockIno } = createTempLockPayloadFile(stateDir, lockPayload);

  try {
    while (true) {
      if (tryAtomicHardLink(tmpPath, lockPath)) {
        return { lockPath, ino: myLockIno };
      }

      const inspected = inspectOwnedLock(lockPath, false);
      if (inspected.status === "missing") {
        continue;
      }

      if (isPidAlive(inspected.pid)) {
        await delay(LOCK_POLL_MS);
        continue;
      }

      const reclaimPayload = {
        app: STATE_APP_ID,
        role: "reclaim",
        pid: process.pid,
        createdAt: new Date().toISOString(),
      };
      const { tmpPath: reclaimTmp, ino: myReclaimIno } = createTempLockPayloadFile(
        stateDir,
        reclaimPayload
      );

      let acquiredReclaim = false;
      try {
        acquiredReclaim = tryAtomicHardLink(reclaimTmp, reclaimPath);
      } finally {
        try {
          fs.unlinkSync(reclaimTmp);
        } catch {
        }
      }

      if (!acquiredReclaim) {
        const reclaimInspected = inspectOwnedLock(reclaimPath, true);
        if (reclaimInspected.status === "owned" && !isPidAlive(reclaimInspected.pid)) {
          unlinkIfSameInode(reclaimPath, reclaimInspected.ino);
        } else {
          await delay(LOCK_POLL_MS);
        }
        continue;
      }

      try {
        const rechecked = inspectOwnedLock(lockPath, false);
        if (
          rechecked.status === "owned" &&
          rechecked.ino === inspected.ino &&
          !isPidAlive(rechecked.pid)
        ) {
          unlinkIfSameInode(lockPath, rechecked.ino);
        }
        if (tryAtomicHardLink(tmpPath, lockPath)) {
          return { lockPath, ino: myLockIno };
        }
      } finally {
        unlinkIfSameInode(reclaimPath, myReclaimIno);
      }
    }
  } finally {
    try {
      fs.unlinkSync(tmpPath);
    } catch {
    }
  }
}

async function withStateLock(stateDir, fn) {
  const statePath = path.join(stateDir, "state.json");
  const lockPath = path.join(stateDir, "state.lock");

  readValidatedState(statePath);
  const existingLock = inspectOwnedLock(lockPath, false);
  if (existingLock.status !== "missing" && existingLock.status !== "owned") {
    throw new Error("Refusing foreign state.lock");
  }

  ensurePrivateDir(stateDir);
  const lockHandle = await acquireStateLock(stateDir);
  try {
    return await fn();
  } finally {
    unlinkIfSameInode(lockHandle.lockPath, lockHandle.ino);
  }
}

function createAscJwt(env) {
  const keyId = env.ASC_KEY_ID;
  const issuerId = env.ASC_ISSUER_ID;
  const rawPrivateKey = env.ASC_PRIVATE_KEY;
  if (!keyId || !issuerId || !rawPrivateKey) {
    throw new Error("Missing ASC_KEY_ID, ASC_ISSUER_ID, or ASC_PRIVATE_KEY");
  }
  const privateKey = rawPrivateKey.includes("\\n")
    ? rawPrivateKey.replace(/\\n/g, "\n")
    : rawPrivateKey;
  const now = Math.floor(Date.now() / 1000);
  const header = Buffer.from(
    JSON.stringify({ alg: "ES256", kid: keyId, typ: "JWT" })
  ).toString("base64url");
  const payload = Buffer.from(
    JSON.stringify({
      iss: issuerId,
      iat: now,
      exp: now + 300,
      aud: "appstoreconnect-v1",
    })
  ).toString("base64url");
  const signingInput = `${header}.${payload}`;
  const signature = crypto
    .sign("sha256", Buffer.from(signingInput), {
      key: privateKey,
      dsaEncoding: "ieee-p1363",
    })
    .toString("base64url");
  return `${signingInput}.${signature}`;
}

function parseOriginUrl(rawBase, label) {
  let parsed;
  try {
    parsed = new URL(rawBase);
  } catch {
    throw new Error(`Invalid ${label}`);
  }
  const isLoopbackHttp = parsed.protocol === "http:" && LOOPBACK_HOSTS.has(parsed.hostname);
  if (parsed.protocol !== "https:" && !isLoopbackHttp) {
    throw new Error(`Invalid ${label} protocol`);
  }
  return parsed;
}

function pinAscUrl(target, currentUrl, baseOrigin) {
  let resolved;
  try {
    resolved = new URL(target, currentUrl);
  } catch {
    throw new Error("App Store Connect pagination URL is invalid");
  }
  if (resolved.origin !== baseOrigin) {
    throw new Error("App Store Connect URL origin mismatch");
  }
  return resolved;
}

function isRedirectFetchError(err) {
  const candidates = [err?.message, err?.cause?.message, err?.cause?.code];
  return candidates.some(
    (item) => typeof item === "string" && /redirect/i.test(item)
  );
}

async function fetchJsonStrict({ provider, url, method = "GET", headers = {}, body, fetchImpl }) {
  const targetUrl = url instanceof URL ? url : new URL(url);
  let res;
  try {
    res = await fetchImpl(targetUrl.toString(), {
      method,
      headers,
      body,
      redirect: "error",
    });
  } catch (err) {
    const suffix = isRedirectFetchError(err) ? " (redirect refused)" : "";
    throw new Error(`${provider} ${method} ${targetUrl.pathname} request failed${suffix}`);
  }

  if (!res.ok) {
    throw new Error(`${provider} ${method} ${targetUrl.pathname} failed with HTTP ${res.status}`);
  }

  let text;
  try {
    text = await res.text();
  } catch {
    throw new Error(`${provider} ${method} ${targetUrl.pathname} request failed`);
  }
  if (!text) {
    return null;
  }
  try {
    return JSON.parse(text);
  } catch {
    throw new Error(`${provider} ${method} ${targetUrl.pathname} returned invalid JSON`);
  }
}

async function ascRequest({ env, fetchImpl, method = "GET", pathOrUrl, currentUrl, body }) {
  const baseUrl = parseOriginUrl(env.ASC_API_BASE_URL || DEFAULT_ASC_API_BASE_URL, "ASC_API_BASE_URL");
  const resolved = pinAscUrl(pathOrUrl, currentUrl || baseUrl, baseUrl.origin);
  const jwt = createAscJwt(env);
  const headers = {
    Authorization: `Bearer ${jwt}`,
    Accept: "application/json",
  };
  let encodedBody;
  if (body !== undefined) {
    headers["Content-Type"] = "application/json";
    encodedBody = JSON.stringify(body);
  }
  const data = await fetchJsonStrict({
    provider: "App Store Connect",
    url: resolved,
    method,
    headers,
    body: encodedBody,
    fetchImpl,
  });
  return { data, url: resolved };
}

async function ascListAllPages({ env, fetchImpl, initialPath }) {
  const items = [];
  let nextTarget = initialPath;
  let currentUrl = parseOriginUrl(
    env.ASC_API_BASE_URL || DEFAULT_ASC_API_BASE_URL,
    "ASC_API_BASE_URL"
  );
  const seenUrls = new Set();

  while (nextTarget) {
    const resolved = pinAscUrl(nextTarget, currentUrl, currentUrl.origin);
    const key = resolved.toString();
    if (seenUrls.has(key)) {
      throw new Error("App Store Connect pagination loop detected");
    }
    seenUrls.add(key);

    const { data, url } = await ascRequest({
      env,
      fetchImpl,
      method: "GET",
      pathOrUrl: resolved.toString(),
      currentUrl,
    });
    if (Array.isArray(data?.data)) {
      items.push(...data.data);
    }
    currentUrl = url;
    nextTarget = typeof data?.links?.next === "string" && data.links.next ? data.links.next : null;
  }

  return items;
}

function buildPostHogExceptionEvent({
  submissionId,
  submission,
  parsedCrash,
  fingerprintInfo,
  token,
  includeApiKey,
}) {
  const attrs = isPlainObject(submission?.attributes) ? submission.attributes : {};
  const timestamp = parsedCrash.crashedAt || normalizeAppleTimestamp(attrs.createdDate) || null;
  const distinctId = deterministicDistinctId(submissionId);
  const uuid = deterministicUuid(`meatbox-ios-crash:event:${submissionId}`);
  const testerComment = scrubEmails(attrs.comment ?? null, attrs.email ?? null);
  const appBuild = parsedCrash.appBuild || submission.buildVersion || null;
  const deviceModel = parsedCrash.hardwareModel || attrs.deviceModel || null;
  const osVersion = parsedCrash.osVersion || attrs.osVersion || null;

  const reversedFrames = [...parsedCrash.frames].reverse().map((frame) => {
    const posthogFrame = {
      platform: "custom",
      lang: "swift",
      module: frame.image,
      instruction_addr: frame.address,
      offset: frame.offset,
      in_app: frame.in_app,
    };
    if (frame.in_app) {
      posthogFrame.function =
        frame.symbol ||
        (frame.offset !== null ? `${frame.image}+0x${frame.offset.toString(16)}` : frame.image);
      if (frame.file) {
        posthogFrame.filename = frame.file;
      }
      if (frame.line !== null) {
        posthogFrame.lineno = frame.line;
      }
    } else {
      posthogFrame.function =
        frame.offset !== null ? `${frame.image}+0x${frame.offset.toString(16)}` : frame.image;
    }
    return posthogFrame;
  });

  const exceptionObj = {
    type: parsedCrash.exceptionType || parsedCrash.terminationReason || "Crash",
    value: parsedCrash.terminationReason || parsedCrash.exceptionCodes || fingerprintInfo.issueName,
    module: parsedCrash.process || parsedCrash.bundleId || "MeatboxiOS",
    mechanism: {
      handled: false,
      synthetic: false,
      type: "apple_crash_report",
    },
    stacktrace: {
      type: "raw",
      frames: reversedFrames,
    },
  };

  const payload = {};
  if (includeApiKey) {
    payload.api_key = token;
  }
  payload.event = "$exception";
  payload.distinct_id = distinctId;
  if (timestamp) {
    payload.timestamp = timestamp;
  }
  payload.uuid = uuid;
  payload.properties = {
    distinct_id: distinctId,
    $process_person_profile: false,
    $exception_level: "fatal",
    $exception_fingerprint: fingerprintInfo.fingerprint,
    $issue_name: fingerprintInfo.issueName,
    $issue_description: fingerprintInfo.issueDescription,
    $exception_list: [exceptionObj],
    asc_submission_id: submissionId,
    incident_id: parsedCrash.incidentId,
    app_version: parsedCrash.appVersion,
    app_build: appBuild,
    os_version: osVersion,
    device_model: deviceModel,
    process: parsedCrash.process,
    termination_reason: parsedCrash.terminationReason,
    exception_type: parsedCrash.exceptionType,
    tester_comment: testerComment,
    crashed_at: parsedCrash.crashedAt,
    submitted_at: normalizeAppleTimestamp(attrs.createdDate) || null,
    source: "testflight",
  };

  return payload;
}

async function fetchRawCrashLog({ submissionId, env, fetchImpl }) {
  validateSubmissionId(submissionId);
  const { data: logDoc } = await ascRequest({
    env,
    fetchImpl,
    method: "GET",
    pathOrUrl: `/v1/betaFeedbackCrashSubmissions/${submissionId}/crashLog`,
  });
  const rawLog = logDoc?.data?.attributes?.logText;
  if (typeof rawLog !== "string" || !rawLog.trim()) {
    throw new Error("App Store Connect crash log is missing");
  }
  return rawLog;
}

async function fetchSubmissionAndLog({ submissionId, env, fetchImpl }) {
  validateSubmissionId(submissionId);
  const { data: subDoc } = await ascRequest({
    env,
    fetchImpl,
    method: "GET",
    pathOrUrl: `/v1/betaFeedbackCrashSubmissions/${submissionId}?include=build`,
  });
  const rawLog = await fetchRawCrashLog({ submissionId, env, fetchImpl });

  const subData = isPlainObject(subDoc?.data) ? subDoc.data : {};
  const included = Array.isArray(subDoc?.included) ? subDoc.included : [];
  const buildRelId = subData.relationships?.build?.data?.id || null;
  const buildResource = included.find(
    (item) => item?.type === "builds" && (!buildRelId || item.id === buildRelId)
  );
  const buildVersion =
    buildResource?.attributes?.version !== undefined && buildResource?.attributes?.version !== null
      ? String(buildResource.attributes.version)
      : null;

  const parsedCrash = parseAppleCrashLog(rawLog);
  if (!parsedCrash.appBuild && buildVersion) {
    parsedCrash.appBuild = buildVersion;
  }

  const fingerprintInfo = computeCrashFingerprint(parsedCrash);
  const attrs = isPlainObject(subData.attributes) ? subData.attributes : {};
  const testerComment = scrubEmails(attrs.comment ?? null, attrs.email ?? null);
  const submittedAt = normalizeAppleTimestamp(attrs.createdDate) || null;

  return {
    submissionId,
    submission: {
      attributes: attrs,
      buildVersion,
    },
    submittedAt,
    testerComment,
    rawLog,
    parsedCrash,
    fingerprintInfo,
  };
}

async function postExceptionToPostHog({ payload, env, fetchImpl }) {
  const captureUrl = parseOriginUrl(
    env.POSTHOG_CAPTURE_URL || DEFAULT_POSTHOG_CAPTURE_URL,
    "POSTHOG_CAPTURE_URL"
  );
  await fetchJsonStrict({
    provider: "PostHog",
    url: captureUrl,
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
    fetchImpl,
  });
}

async function lookupPostHogIssue({ fingerprint, env, fetchImpl }) {
  const apiKey = env.POSTHOG_CLI_API_KEY;
  const projectId = env.POSTHOG_PROJECT_ID || DEFAULT_POSTHOG_PROJECT_ID;
  const apiBase = parseOriginUrl(
    env.POSTHOG_API_BASE_URL || DEFAULT_POSTHOG_API_BASE_URL,
    "POSTHOG_API_BASE_URL"
  );
  if (!apiKey) {
    return { issueId: null, issueUrl: null, error: null };
  }

  const targetUrl = new URL(
    `/api/projects/${encodeURIComponent(projectId)}/error_tracking/fingerprints/resolve/`,
    apiBase
  );
  targetUrl.searchParams.set("fingerprint", fingerprint);

  let res;
  try {
    res = await fetchImpl(targetUrl.toString(), {
      method: "GET",
      headers: {
        Authorization: `Bearer ${apiKey}`,
        Accept: "application/json",
      },
      redirect: "error",
    });
  } catch (err) {
    const suffix = isRedirectFetchError(err) ? " (redirect refused)" : "";
    return {
      issueId: null,
      issueUrl: null,
      error: `PostHog GET ${targetUrl.pathname} request failed${suffix}`,
    };
  }

  if (res.status === 404) {
    return { issueId: null, issueUrl: null, error: null };
  }

  if (!res.ok) {
    return {
      issueId: null,
      issueUrl: null,
      error: `PostHog GET ${targetUrl.pathname} failed with HTTP ${res.status}`,
    };
  }

  let rawBody;
  try {
    rawBody = await res.text();
  } catch {
    return {
      issueId: null,
      issueUrl: null,
      error: `PostHog GET ${targetUrl.pathname} request failed`,
    };
  }

  let body;
  try {
    body = JSON.parse(rawBody);
  } catch {
    return {
      issueId: null,
      issueUrl: null,
      error: `PostHog GET ${targetUrl.pathname} returned invalid JSON`,
    };
  }

  if (
    isPlainObject(body) &&
    body.fingerprint === fingerprint &&
    typeof body.issue_id === "string" &&
    body.issue_id
  ) {
    const issueUrl = new URL(
      `/project/${encodeURIComponent(projectId)}/error_tracking/${encodeURIComponent(body.issue_id)}`,
      apiBase
    ).toString();
    return { issueId: body.issue_id, issueUrl, error: null };
  }

  return { issueId: null, issueUrl: null, error: null };
}

export function hasExactFingerprintLine(description, fingerprint) {
  if (typeof description !== "string" || typeof fingerprint !== "string" || !fingerprint) {
    return false;
  }
  const lines = description.split(/\r?\n/);
  for (const line of lines) {
    const match = line.trim().match(/^Crash-Fingerprint:\s+`?([^\s`]+)`?$/);
    if (match && match[1] === fingerprint) {
      return true;
    }
  }
  return false;
}

async function fetchAllActiveLinearIssues({ env, fetchImpl }) {
  const apiKey = env.LINEAR_API_KEY;
  if (!apiKey) {
    return { status: "unknown", issues: [], error: "LINEAR_API_KEY not set" };
  }

  const endpoint = parseOriginUrl(env.LINEAR_API_URL || DEFAULT_LINEAR_API_URL, "LINEAR_API_URL");
  const issues = [];
  let after = null;
  const seenCursors = new Set();

  while (true) {
    let payload;
    try {
      payload = await fetchJsonStrict({
        provider: "Linear",
        url: endpoint,
        method: "POST",
        headers: {
          Authorization: apiKey,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          query: LINEAR_ACTIVE_ISSUES_QUERY,
          variables: { teamKey: LINEAR_TEAM_KEY, after },
        }),
        fetchImpl,
      });
    } catch (err) {
      return {
        status: "unknown",
        issues: [],
        error: err instanceof Error ? err.message : "Linear request failed",
      };
    }

    if (Array.isArray(payload?.errors) && payload.errors.length > 0) {
      return {
        status: "unknown",
        issues: [],
        error: "Linear GraphQL returned errors",
      };
    }

    const conn = payload?.data?.issues;
    if (!isPlainObject(conn) || !Array.isArray(conn.nodes)) {
      return {
        status: "unknown",
        issues: [],
        error: "Linear response missing issues list",
      };
    }

    for (const node of conn.nodes) {
      if (!isPlainObject(node)) {
        continue;
      }
      const stateType = node.state?.type || null;
      if (stateType && !ACTIVE_LINEAR_STATE_TYPES.has(stateType)) {
        continue;
      }
      issues.push({
        id: node.id || null,
        identifier: node.identifier || null,
        title: node.title || null,
        description: typeof node.description === "string" ? node.description : "",
        url: node.url || null,
        stateName: node.state?.name || null,
        stateType,
      });
    }

    const pageInfo = conn.pageInfo;
    if (pageInfo?.hasNextPage && typeof pageInfo.endCursor === "string" && pageInfo.endCursor) {
      if (seenCursors.has(pageInfo.endCursor)) {
        return {
          status: "unknown",
          issues: [],
          error: "Linear pagination loop detected",
        };
      }
      seenCursors.add(pageInfo.endCursor);
      after = pageInfo.endCursor;
    } else {
      break;
    }
  }

  return { status: "ok", issues, error: null };
}

function filterActiveLinearTicketsForFingerprint(linearResult, fingerprint) {
  if (!linearResult || linearResult.status !== "ok") {
    return {
      status: "unknown",
      activeTickets: [],
      error: linearResult?.error || "Linear lookup unavailable",
    };
  }
  const matches = linearResult.issues
    .filter((issue) => hasExactFingerprintLine(issue.description, fingerprint))
    .map(({ id, identifier, title, url, stateName, stateType }) => ({
      id,
      identifier,
      title,
      url,
      stateName,
      stateType,
    }));
  return {
    status: "ok",
    activeTickets: matches,
    error: null,
  };
}

export async function fetchSubmission(submissionId, options = {}) {
  const env = options.env || process.env;
  const fetchImpl = options.fetchImpl || fetch;
  const projectId = env.POSTHOG_PROJECT_ID || DEFAULT_POSTHOG_PROJECT_ID;
  const fetched = await fetchSubmissionAndLog({ submissionId, env, fetchImpl });
  const posthogEvent = buildPostHogExceptionEvent({
    submissionId: fetched.submissionId,
    submission: fetched.submission,
    parsedCrash: fetched.parsedCrash,
    fingerprintInfo: fetched.fingerprintInfo,
    token: null,
    includeApiKey: false,
  });

  return {
    submissionId: fetched.submissionId,
    submittedAt: fetched.submittedAt,
    appBuild: fetched.parsedCrash.appBuild,
    deviceModel: fetched.parsedCrash.hardwareModel || fetched.submission.attributes.deviceModel || null,
    osVersion: fetched.parsedCrash.osVersion || fetched.submission.attributes.osVersion || null,
    testerComment: fetched.testerComment,
    crash: fetched.parsedCrash,
    fingerprint: fetched.fingerprintInfo.fingerprint,
    issueName: fetched.fingerprintInfo.issueName,
    issueDescription: fetched.fingerprintInfo.issueDescription,
    posthogProjectId: projectId,
    posthogEvent,
  };
}

function assertLogNotPreexistingUnrecorded(stateDir, submissionId, state) {
  if (Object.hasOwn(state.submissions, submissionId)) {
    return;
  }
  const logsDir = path.join(stateDir, "logs");
  assertStateDirSafe(logsDir);
  const logPath = path.join(logsDir, `${submissionId}.crash`);
  try {
    fs.lstatSync(logPath);
  } catch (err) {
    if (err && err.code === "ENOENT") {
      return;
    }
    throw new Error("Unable to inspect local crash log path");
  }
  throw new Error("Refusing to overwrite pre-existing unrecorded crash log");
}

async function ensureRecordedLogPresent({
  logsDir,
  logPath,
  submissionId,
  recorded,
  env,
  fetchImpl,
}) {
  assertStateDirSafe(logsDir);
  let stat;
  try {
    stat = fs.lstatSync(logPath);
  } catch (err) {
    if (!err || err.code !== "ENOENT") {
      throw new Error("Unable to inspect local crash log path");
    }
    const rawLog = await fetchRawCrashLog({ submissionId, env, fetchImpl });
    ensurePrivateDir(logsDir);
    writeExclusivePrivateFile(logPath, rawLog);
    const fetchedSha = sha256Hex(rawLog);
    if (recorded.logSha256 !== fetchedSha) {
      recorded.logSha256 = fetchedSha;
      return true;
    }
    return false;
  }

  if (stat.isSymbolicLink() || !stat.isFile()) {
    throw new Error("Refusing non-regular or symlink crash log");
  }
  if (
    typeof recorded.logSha256 === "string" &&
    sha256Hex(fs.readFileSync(logPath)) !== recorded.logSha256
  ) {
    throw new Error("Refusing to overwrite pre-existing unrecorded crash log");
  }
  return false;
}

export async function ingestSubmission(submissionId, options = {}) {
  validateSubmissionId(submissionId);
  const env = options.env || process.env;
  const fetchImpl = options.fetchImpl || fetch;
  const stateDir = options.stateDir || defaultStateDir(env);
  const statePath = path.join(stateDir, "state.json");
  const logsDir = path.join(stateDir, "logs");
  const logPath = path.join(logsDir, `${submissionId}.crash`);
  const projectId = env.POSTHOG_PROJECT_ID || DEFAULT_POSTHOG_PROJECT_ID;
  const projectToken = env.MEATBOX_POSTHOG_PROJECT_TOKEN || DEFAULT_POSTHOG_PROJECT_TOKEN;

  const preflight = readValidatedState(statePath);
  assertLogNotPreexistingUnrecorded(stateDir, submissionId, preflight.state);

  return withStateLock(stateDir, async () => {
    const { state } = readValidatedState(statePath);
    const isReplay = Object.hasOwn(state.submissions, submissionId);

    if (isReplay) {
      const recorded = state.submissions[submissionId];
      const fingerprint = recorded.fingerprint;
      let stateDirty = await ensureRecordedLogPresent({
        logsDir,
        logPath,
        submissionId,
        recorded,
        env,
        fetchImpl,
      });
      const posthog = await lookupPostHogIssue({ fingerprint, env, fetchImpl });
      const linearRaw =
        options.linearResult || (await fetchAllActiveLinearIssues({ env, fetchImpl }));
      const linear = filterActiveLinearTicketsForFingerprint(linearRaw, fingerprint);

      if (posthog.issueId && recorded.posthogIssueId !== posthog.issueId) {
        recorded.posthogIssueId = posthog.issueId;
        if (Object.hasOwn(state.fingerprints, fingerprint)) {
          state.fingerprints[fingerprint].posthogIssueId =
            state.fingerprints[fingerprint].posthogIssueId || posthog.issueId;
        }
        stateDirty = true;
      }

      if (stateDirty) {
        writePrivateFileAtomic(statePath, `${JSON.stringify(state, null, 2)}\n`);
      }

      const triage = decideCrashTriage({
        state,
        fingerprint,
        submissionId,
        submissionBuild: recorded.appBuild ?? null,
        linear,
      });

      const fpRecord = Object.hasOwn(state.fingerprints, fingerprint)
        ? state.fingerprints[fingerprint]
        : null;

      return {
        submissionId,
        replayed: true,
        posthogCaptured: false,
        fingerprint,
        issueName: recorded.issueName ?? null,
        issueDescription: recorded.issueDescription ?? null,
        appVersion: recorded.appVersion ?? null,
        appBuild: recorded.appBuild ?? null,
        crashedAt: recorded.crashedAt ?? null,
        submittedAt: recorded.submittedAt ?? null,
        incidentId: recorded.incidentId ?? null,
        logPath,
        posthogProjectId: projectId,
        posthogEventUuid: recorded.posthogEventUuid ?? null,
        posthogIssueId: posthog.issueId || fpRecord?.posthogIssueId || recorded.posthogIssueId || null,
        posthogIssueUrl: posthog.issueUrl,
        posthogLookupError: posthog.error,
        linear,
        triage,
      };
    }

    assertLogNotPreexistingUnrecorded(stateDir, submissionId, state);

    const fetched = await fetchSubmissionAndLog({ submissionId, env, fetchImpl });
    const posthogEvent = buildPostHogExceptionEvent({
      submissionId,
      submission: fetched.submission,
      parsedCrash: fetched.parsedCrash,
      fingerprintInfo: fetched.fingerprintInfo,
      token: projectToken,
      includeApiKey: true,
    });

    await postExceptionToPostHog({ payload: posthogEvent, env, fetchImpl });

    const fingerprint = fetched.fingerprintInfo.fingerprint;
    const posthog = await lookupPostHogIssue({ fingerprint, env, fetchImpl });
    const linearRaw =
      options.linearResult || (await fetchAllActiveLinearIssues({ env, fetchImpl }));
    const linear = filterActiveLinearTicketsForFingerprint(linearRaw, fingerprint);

    assertLogNotPreexistingUnrecorded(stateDir, submissionId, state);

    const nowIso = new Date().toISOString();
    state.submissions[submissionId] = {
      submissionId,
      fingerprint,
      incidentId: fetched.parsedCrash.incidentId,
      appVersion: fetched.parsedCrash.appVersion,
      appBuild: fetched.parsedCrash.appBuild,
      crashedAt: fetched.parsedCrash.crashedAt,
      submittedAt: fetched.submittedAt,
      ingestedAt: nowIso,
      issueName: fetched.fingerprintInfo.issueName,
      issueDescription: fetched.fingerprintInfo.issueDescription,
      posthogEventUuid: posthogEvent.uuid,
      posthogIssueId: posthog.issueId,
      logFile: `logs/${submissionId}.crash`,
      logSha256: sha256Hex(fetched.rawLog),
    };

    const existingFp = Object.hasOwn(state.fingerprints, fingerprint)
      ? state.fingerprints[fingerprint]
      : null;
    if (existingFp) {
      existingFp.lastSeenAt = nowIso;
      existingFp.latestSubmissionId = submissionId;
      if (!Array.isArray(existingFp.submissionIds)) {
        existingFp.submissionIds = [];
      }
      if (!existingFp.submissionIds.includes(submissionId)) {
        existingFp.submissionIds.push(submissionId);
      }
      if (!existingFp.posthogIssueId && posthog.issueId) {
        existingFp.posthogIssueId = posthog.issueId;
      }
    } else {
      state.fingerprints[fingerprint] = {
        fingerprint,
        firstSeenAt: nowIso,
        lastSeenAt: nowIso,
        firstSubmissionId: submissionId,
        latestSubmissionId: submissionId,
        submissionIds: [submissionId],
        linearId: null,
        posthogIssueId: posthog.issueId,
        runId: null,
        coveredBuild: null,
        ticketRecordedAt: null,
      };
    }

    writePrivateFileAtomic(statePath, `${JSON.stringify(state, null, 2)}\n`);
    ensurePrivateDir(logsDir);
    writeExclusivePrivateFile(logPath, fetched.rawLog);

    const triage = decideCrashTriage({
      state,
      fingerprint,
      submissionId,
      submissionBuild: fetched.parsedCrash.appBuild,
      linear,
    });

    return {
      submissionId,
      replayed: false,
      posthogCaptured: true,
      fingerprint,
      issueName: fetched.fingerprintInfo.issueName,
      issueDescription: fetched.fingerprintInfo.issueDescription,
      appVersion: fetched.parsedCrash.appVersion,
      appBuild: fetched.parsedCrash.appBuild,
      osVersion: fetched.parsedCrash.osVersion || fetched.submission.attributes.osVersion || null,
      deviceModel: fetched.parsedCrash.hardwareModel || fetched.submission.attributes.deviceModel || null,
      process: fetched.parsedCrash.process,
      exceptionType: fetched.parsedCrash.exceptionType,
      terminationReason: fetched.parsedCrash.terminationReason,
      testerComment: fetched.testerComment,
      crashedAt: fetched.parsedCrash.crashedAt,
      submittedAt: fetched.submittedAt,
      incidentId: fetched.parsedCrash.incidentId,
      logPath,
      posthogProjectId: projectId,
      posthogEventUuid: posthogEvent.uuid,
      posthogIssueId: posthog.issueId || state.fingerprints[fingerprint].posthogIssueId || null,
      posthogIssueUrl: posthog.issueUrl,
      posthogLookupError: posthog.error,
      linear,
      triage,
    };
  });
}

export async function recordTicket(submissionId, linearId, options = {}) {
  validateSubmissionId(submissionId);
  validateLinearId(linearId);
  const env = options.env || process.env;
  const stateDir = options.stateDir || defaultStateDir(env);
  const statePath = path.join(stateDir, "state.json");

  const preflight = readValidatedState(statePath);
  if (!preflight.exists || !Object.hasOwn(preflight.state.submissions, submissionId)) {
    throw new Error(`Unknown submission ID: ${submissionId}`);
  }

  return withStateLock(stateDir, async () => {
    const { state } = readValidatedState(statePath);
    if (!Object.hasOwn(state.submissions, submissionId)) {
      throw new Error(`Unknown submission ID: ${submissionId}`);
    }
    const sub = state.submissions[submissionId];
    const fingerprint = sub.fingerprint;
    if (!Object.hasOwn(state.fingerprints, fingerprint)) {
      throw new Error(`Missing fingerprint record for submission: ${submissionId}`);
    }

    const fpRecord = state.fingerprints[fingerprint];
    const sameTicket = fpRecord.linearId === linearId;
    const nowIso = new Date().toISOString();

    fpRecord.linearId = linearId;
    if (options.posthogIssueId !== undefined) {
      fpRecord.posthogIssueId = options.posthogIssueId;
      sub.posthogIssueId = options.posthogIssueId;
    } else if (fpRecord.posthogIssueId === undefined) {
      fpRecord.posthogIssueId = null;
    }

    if (options.runId !== undefined) {
      fpRecord.runId = options.runId;
    } else if (!sameTicket) {
      fpRecord.runId = null;
    } else if (fpRecord.runId === undefined) {
      fpRecord.runId = null;
    }

    if (sub.appBuild) {
      const olderOnSameTicket =
        sameTicket &&
        fpRecord.coveredBuild &&
        compareBuilds(sub.appBuild, fpRecord.coveredBuild) === -1;
      if (!olderOnSameTicket) {
        fpRecord.coveredBuild = sub.appBuild;
      }
    } else if (!sameTicket) {
      fpRecord.coveredBuild = null;
    }

    fpRecord.ticketRecordedAt = nowIso;
    writePrivateFileAtomic(statePath, `${JSON.stringify(state, null, 2)}\n`);

    return {
      submissionId,
      fingerprint,
      linearId: fpRecord.linearId,
      posthogIssueId: fpRecord.posthogIssueId,
      runId: fpRecord.runId,
      coveredBuild: fpRecord.coveredBuild,
      ticketRecordedAt: fpRecord.ticketRecordedAt,
    };
  });
}

export async function sweepSubmissions(options = {}) {
  const env = options.env || process.env;
  const fetchImpl = options.fetchImpl || fetch;
  const stateDir = options.stateDir || defaultStateDir(env);
  const statePath = path.join(stateDir, "state.json");
  const appId = validateResourceId(
    options.appId || env.ASC_APP_ID || DEFAULT_ASC_APP_ID,
    "app ID"
  );

  let limit = null;
  if (options.limit !== undefined && options.limit !== null) {
    const parsedLimit = Number(options.limit);
    if (!Number.isInteger(parsedLimit) || parsedLimit <= 0) {
      throw new Error("--limit must be a positive integer");
    }
    limit = parsedLimit;
  }

  const initialState = readValidatedState(statePath).state;
  const listed = await ascListAllPages({
    env,
    fetchImpl,
    initialPath: `/v1/apps/${appId}/betaFeedbackCrashSubmissions`,
  });

  const sorted = [...listed].sort((a, b) => {
    const aTime = normalizeAppleTimestamp(a?.attributes?.createdDate) || a?.attributes?.createdDate || "";
    const bTime = normalizeAppleTimestamp(b?.attributes?.createdDate) || b?.attributes?.createdDate || "";
    if (aTime !== bTime) {
      return aTime < bTime ? -1 : 1;
    }
    const aId = a?.id || "";
    const bId = b?.id || "";
    return aId < bId ? -1 : aId > bId ? 1 : 0;
  });

  const unseen = sorted.filter((item) => {
    const id = item?.id;
    return typeof id === "string" && !Object.hasOwn(initialState.submissions, id);
  });
  const selected = limit !== null ? unseen.slice(0, limit) : unseen;

  const linearRaw = await fetchAllActiveLinearIssues({ env, fetchImpl });

  const ingested = [];
  const errors = [];

  for (const item of selected) {
    const sid = item.id;
    try {
      const packet = await ingestSubmission(sid, {
        env,
        fetchImpl,
        stateDir,
        linearResult: linearRaw,
      });
      ingested.push(packet);
    } catch (err) {
      errors.push({
        submissionId: sid,
        error: redactKnownSecrets(err instanceof Error ? err.message : "Ingest failed", env),
      });
    }
  }

  const finalState = readValidatedState(statePath).state;
  const uncoveredFingerprints = [];

  for (const [fp, fpRecord] of Object.entries(finalState.fingerprints)) {
    const linear = filterActiveLinearTicketsForFingerprint(linearRaw, fp);
    const subIds = Array.isArray(fpRecord.submissionIds) ? fpRecord.submissionIds : [];
    const uncoveredSubIds = subIds.filter((sid) => {
      const rec = Object.hasOwn(finalState.submissions, sid) ? finalState.submissions[sid] : null;
      return !isBuildCovered(rec?.appBuild ?? null, fpRecord.coveredBuild ?? null);
    });
    if (uncoveredSubIds.length === 0) {
      continue;
    }
    if (linear.status === "ok" && linear.activeTickets.length > 0) {
      continue;
    }
    const ownerSubmissionId = uncoveredSubIds[0];
    const latestRec = Object.hasOwn(finalState.submissions, uncoveredSubIds[uncoveredSubIds.length - 1])
      ? finalState.submissions[uncoveredSubIds[uncoveredSubIds.length - 1]]
      : null;
    const triage = decideCrashTriage({
      state: finalState,
      fingerprint: fp,
      submissionId: ownerSubmissionId,
      submissionBuild: latestRec?.appBuild ?? null,
      linear,
    });
    uncoveredFingerprints.push({
      fingerprint: fp,
      ownerSubmissionId,
      uncoveredSubmissionIds: uncoveredSubIds,
      latestBuild: latestRec?.appBuild ?? null,
      coveredBuild: fpRecord.coveredBuild ?? null,
      linearId: fpRecord.linearId ?? null,
      posthogIssueId: fpRecord.posthogIssueId ?? null,
      triage,
    });
  }

  return {
    appId,
    totalListed: listed.length,
    unseenCount: unseen.length,
    attemptedCount: selected.length,
    ingested,
    errors,
    linearStatus: linearRaw.status,
    linearError: linearRaw.error,
    uncoveredFingerprints,
  };
}

export async function enrollWebhook(options = {}) {
  const env = options.env || process.env;
  const fetchImpl = options.fetchImpl || fetch;
  const appId = validateResourceId(
    options.appId || env.ASC_APP_ID || DEFAULT_ASC_APP_ID,
    "app ID"
  );
  const webhookUrl = env.IOS_CRASH_WEBHOOK_URL;
  const webhookSecret = env.IOS_CRASH_WEBHOOK_SECRET;
  if (!webhookUrl) {
    throw new Error("Missing IOS_CRASH_WEBHOOK_URL");
  }
  if (!webhookSecret) {
    throw new Error("Missing IOS_CRASH_WEBHOOK_SECRET");
  }
  const parsedWebhookUrl = parseOriginUrl(webhookUrl, "IOS_CRASH_WEBHOOK_URL");

  const existingWebhooks = await ascListAllPages({
    env,
    fetchImpl,
    initialPath: `/v1/apps/${appId}/webhooks`,
  });

  const matched = existingWebhooks.find(
    (item) => item?.attributes?.url === webhookUrl
  );

  const eventTypes = ["BETA_FEEDBACK_CRASH_SUBMISSION_CREATED"];
  let action;
  let result;

  if (matched) {
    const webhookId = validateResourceId(matched.id, "webhook ID");
    const response = await ascRequest({
      env,
      fetchImpl,
      method: "PATCH",
      pathOrUrl: `/v1/webhooks/${webhookId}`,
      body: {
        data: {
          type: "webhooks",
          id: webhookId,
          attributes: {
            enabled: true,
            eventTypes,
            name: "Meatbox TestFlight Crashes",
            secret: webhookSecret,
            url: webhookUrl,
          },
        },
      },
    });
    action = "updated";
    result = response.data?.data || { id: webhookId };
  } else {
    const response = await ascRequest({
      env,
      fetchImpl,
      method: "POST",
      pathOrUrl: "/v1/webhooks",
      body: {
        data: {
          type: "webhooks",
          attributes: {
            enabled: true,
            eventTypes,
            name: "Meatbox TestFlight Crashes",
            secret: webhookSecret,
            url: webhookUrl,
          },
          relationships: {
            app: {
              data: {
                type: "apps",
                id: appId,
              },
            },
          },
        },
      },
    });
    action = "created";
    result = response.data?.data || {};
  }

  return {
    action,
    appId,
    webhookId: result.id || null,
    webhookOrigin: parsedWebhookUrl.origin,
    enabled: true,
    eventTypes,
  };
}

function redactKnownSecrets(message, env) {
  let out = String(message || "Command failed");
  const secretKeys = [
    "ASC_PRIVATE_KEY",
    "MEATBOX_POSTHOG_PROJECT_TOKEN",
    "POSTHOG_PROJECT_TOKEN",
    "POSTHOG_CLI_API_KEY",
    "LINEAR_API_KEY",
    "IOS_CRASH_WEBHOOK_SECRET",
    "IOS_CRASH_WEBHOOK_URL",
  ];
  for (const key of secretKeys) {
    const val = env[key];
    if (typeof val === "string" && val.length > 0) {
      out = out.split(val).join(`[redacted:${key}]`);
    }
  }
  return out;
}

export async function runCli(argv = process.argv.slice(2), env = process.env) {
  const [command, ...rest] = argv;
  if (!command || command === "-h" || command === "--help") {
    throw new Error(
      "Usage: ios-crashes.mjs <fetch|ingest|sweep|record-ticket|enroll> [args]"
    );
  }

  if (command === "fetch") {
    const parsed = parseArgs({ args: rest, options: {}, allowPositionals: true, strict: true });
    if (parsed.positionals.length !== 1) {
      throw new Error("Usage: ios-crashes.mjs fetch <submissionId>");
    }
    const result = await fetchSubmission(parsed.positionals[0], { env });
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    return 0;
  }

  if (command === "ingest") {
    const parsed = parseArgs({ args: rest, options: {}, allowPositionals: true, strict: true });
    if (parsed.positionals.length !== 1) {
      throw new Error("Usage: ios-crashes.mjs ingest <submissionId>");
    }
    const result = await ingestSubmission(parsed.positionals[0], { env });
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    return 0;
  }

  if (command === "sweep") {
    const parsed = parseArgs({
      args: rest,
      options: {
        limit: { type: "string" },
        "app-id": { type: "string" },
      },
      allowPositionals: true,
      strict: true,
    });
    if (parsed.positionals.length !== 0) {
      throw new Error("Usage: ios-crashes.mjs sweep [--limit N] [--app-id <id>]");
    }
    const result = await sweepSubmissions({
      env,
      limit: parsed.values.limit,
      appId: parsed.values["app-id"],
    });
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    return result.errors.length > 0 ? 1 : 0;
  }

  if (command === "record-ticket") {
    const parsed = parseArgs({
      args: rest,
      options: {
        "posthog-issue-id": { type: "string" },
        "run-id": { type: "string" },
      },
      allowPositionals: true,
      strict: true,
    });
    if (parsed.positionals.length !== 2) {
      throw new Error(
        "Usage: ios-crashes.mjs record-ticket <submissionId> <linearId> [--posthog-issue-id <id>] [--run-id <id>]"
      );
    }
    const result = await recordTicket(parsed.positionals[0], parsed.positionals[1], {
      env,
      posthogIssueId: parsed.values["posthog-issue-id"],
      runId: parsed.values["run-id"],
    });
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    return 0;
  }

  if (command === "enroll") {
    const parsed = parseArgs({
      args: rest,
      options: {
        "app-id": { type: "string" },
      },
      allowPositionals: true,
      strict: true,
    });
    if (parsed.positionals.length !== 0) {
      throw new Error("Usage: ios-crashes.mjs enroll [--app-id <id>]");
    }
    const result = await enrollWebhook({
      env,
      appId: parsed.values["app-id"],
    });
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    return 0;
  }

  throw new Error(`Unknown command: ${command}`);
}

const isEntrypoint =
  typeof process.argv[1] === "string" &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url;

if (isEntrypoint) {
  runCli()
    .then((code) => {
      process.exitCode = code;
    })
    .catch((err) => {
      const safe = redactKnownSecrets(err instanceof Error ? err.message : String(err), process.env);
      process.stderr.write(`${safe}\n`);
      process.exitCode = 1;
    });
}
