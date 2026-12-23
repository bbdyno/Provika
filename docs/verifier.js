/**
 * Provika Client-Side Offline Evidence Verifier (V2 Photo, V2 Video, Legacy V1)
 *
 * 100% local in-browser & Node WebCrypto implementation.
 * Zero external dependencies. Zero network calls.
 */
(function (root, factory) {
  if (typeof module === "object" && module.exports) {
    module.exports = factory();
  } else {
    root.ProvikaVerifier = factory();
  }
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  "use strict";

  const UUID_REGEX = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;
  const LOWER_HEX64_REGEX = /^[0-9a-f]{64}$/;
  const ANY_HEX64_REGEX = /^[0-9a-fA-F]{64}$/;
  const BASE64_REGEX = /^[A-Za-z0-9+/]+={0,2}$/;

  const VIDEO_MEDIA_CONTRACT = {
    "original.mov": "video/quicktime",
    "original.mp4": "video/mp4"
  };

  const SUPPORTED_LOCATION_SOURCES = new Set([
    "core-location-device",
    "fused-location-device"
  ]);

  const SUPPORTED_ATTESTATION_LEVELS = new Set([
    "strongbox",
    "trusted-environment",
    "software"
  ]);

  function getWebCrypto() {
    if (typeof globalThis !== "undefined" && globalThis.crypto && globalThis.crypto.subtle) {
      return globalThis.crypto;
    }
    if (typeof require === "function") {
      try {
        const nodeCrypto = require("node:crypto");
        if (nodeCrypto && nodeCrypto.webcrypto && nodeCrypto.webcrypto.subtle) {
          return nodeCrypto.webcrypto;
        }
      } catch (_) {
        // Ignore fallback failure in restricted environments.
      }
    }
    throw new Error("WebCrypto (crypto.subtle) is unavailable in this environment.");
  }

  function toUint8Array(input) {
    if (input instanceof Uint8Array) {
      return input;
    }
    if (input instanceof ArrayBuffer) {
      return new Uint8Array(input);
    }
    if (ArrayBuffer.isView(input)) {
      return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    }
    throw new TypeError("Expected Uint8Array or ArrayBuffer.");
  }

  function toArrayBufferSlice(u8) {
    const bytes = toUint8Array(u8);
    return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
  }

  function bytesToHex(bytes) {
    const u8 = toUint8Array(bytes);
    let out = "";
    for (let i = 0; i < u8.length; i += 1) {
      out += u8[i].toString(16).padStart(2, "0");
    }
    return out;
  }

  async function sha256Hex(bytes) {
    const subtle = getWebCrypto().subtle;
    const digest = await subtle.digest("SHA-256", toArrayBufferSlice(bytes));
    return bytesToHex(new Uint8Array(digest));
  }

  const BASE64_LOOKUP = (function () {
    const chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const table = new Int16Array(256);
    table.fill(-1);
    for (let i = 0; i < chars.length; i += 1) {
      table[chars.charCodeAt(i)] = i;
    }
    return table;
  })();

  function decodeBase64Strict(input, allowWhitespace) {
    if (typeof input !== "string") {
      return null;
    }
    const clean = allowWhitespace ? input.replace(/[\r\n\t ]+/g, "") : input;
    if (clean.length === 0 || clean.length % 4 !== 0 || !BASE64_REGEX.test(clean)) {
      return null;
    }
    const pad = clean.endsWith("==") ? 2 : clean.endsWith("=") ? 1 : 0;
    const outLen = (clean.length / 4) * 3 - pad;
    const out = new Uint8Array(outLen);
    let outIdx = 0;

    for (let i = 0; i < clean.length; i += 4) {
      const c0 = BASE64_LOOKUP[clean.charCodeAt(i)];
      const c1 = BASE64_LOOKUP[clean.charCodeAt(i + 1)];
      const c2 = clean[i + 2] === "=" ? 0 : BASE64_LOOKUP[clean.charCodeAt(i + 2)];
      const c3 = clean[i + 3] === "=" ? 0 : BASE64_LOOKUP[clean.charCodeAt(i + 3)];
      if (c0 < 0 || c1 < 0 || c2 < 0 || c3 < 0) {
        return null;
      }
      const triple = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
      out[outIdx++] = (triple >> 16) & 0xff;
      if (outIdx < outLen) {
        out[outIdx++] = (triple >> 8) & 0xff;
      }
      if (outIdx < outLen) {
        out[outIdx++] = triple & 0xff;
      }
    }

    // Reject non-zero unused padding bits in strict base64.
    if (pad === 2) {
      const c1 = BASE64_LOOKUP[clean.charCodeAt(clean.length - 3)];
      if ((c1 & 0x0f) !== 0) {
        return null;
      }
    } else if (pad === 1) {
      const c2 = BASE64_LOOKUP[clean.charCodeAt(clean.length - 2)];
      if ((c2 & 0x03) !== 0) {
        return null;
      }
    }

    return out;
  }

  /**
   * Strictly converts ASN.1 DER X9.62 ECDSA P-256 signature bytes into
   * 64-byte IEEE P1363 format: r (32 bytes BE) || s (32 bytes BE).
   *
   * Rejects malformed DER, non-minimal lengths, trailing bytes, negative
   * integers, zero integers, and redundant leading-zero padding violations.
   */
  function derToP1363(derInput) {
    const der = toUint8Array(derInput);
    if (der.length < 8 || der.length > 72) {
      throw new Error("DER signature length out of range for P-256.");
    }
    if (der[0] !== 0x30) {
      throw new Error("DER signature must start with SEQUENCE tag (0x30).");
    }
    const seqLen = der[1];
    // For P-256, max sequence body is 2 + 33 + 2 + 33 = 70 (< 128), so short-form length is mandatory in DER.
    if ((seqLen & 0x80) !== 0) {
      throw new Error("Non-minimal DER SEQUENCE length encoding.");
    }
    if (2 + seqLen !== der.length) {
      throw new Error("DER SEQUENCE length does not match signature byte length.");
    }

    function readPositiveDerInteger(offset) {
      if (offset + 2 > der.length) {
        throw new Error("Truncated DER INTEGER header.");
      }
      if (der[offset] !== 0x02) {
        throw new Error("Expected DER INTEGER tag (0x02).");
      }
      const intLen = der[offset + 1];
      if ((intLen & 0x80) !== 0 || intLen < 1 || intLen > 33) {
        throw new Error("Invalid DER INTEGER length for P-256 scalar.");
      }
      const start = offset + 2;
      const end = start + intLen;
      if (end > der.length) {
        throw new Error("DER INTEGER exceeds SEQUENCE bounds.");
      }
      const intBytes = der.subarray(start, end);

      // High bit set => negative two's-complement integer in ASN.1.
      if ((intBytes[0] & 0x80) !== 0) {
        throw new Error("Negative DER INTEGER is forbidden in ECDSA signature.");
      }
      // Zero scalar is invalid in ECDSA.
      if (intLen === 1 && intBytes[0] === 0x00) {
        throw new Error("Zero DER INTEGER is invalid in ECDSA signature.");
      }
      // Leading 0x00 is permitted ONLY when needed to keep MSB of next byte positive.
      if (intLen > 1 && intBytes[0] === 0x00 && (intBytes[1] & 0x80) === 0) {
        throw new Error("Redundant leading zero padding in DER INTEGER.");
      }

      const stripped = intBytes[0] === 0x00 ? intBytes.subarray(1) : intBytes;
      if (stripped.length === 0 || stripped.length > 32) {
        throw new Error("ECDSA P-256 scalar exceeds 32 bytes.");
      }
      return { scalar: stripped, nextOffset: end };
    }

    const rParsed = readPositiveDerInteger(2);
    const sParsed = readPositiveDerInteger(rParsed.nextOffset);
    if (sParsed.nextOffset !== der.length) {
      throw new Error("Unexpected trailing bytes inside DER SEQUENCE.");
    }

    const p1363 = new Uint8Array(64);
    p1363.set(rParsed.scalar, 32 - rParsed.scalar.length);
    p1363.set(sParsed.scalar, 64 - sParsed.scalar.length);
    return p1363;
  }

  /**
   * Reconstructs exact EvidenceSigningPayloadV2 UTF-8 string and bytes.
   */
  function buildSigningPayloadV2(packageID, mediaSHA256, claimSHA256) {
    if (typeof packageID !== "string" || !UUID_REGEX.test(packageID)) {
      throw new Error("Invalid packageID UUID.");
    }
    if (typeof mediaSHA256 !== "string" || !LOWER_HEX64_REGEX.test(mediaSHA256)) {
      throw new Error("mediaSHA256 must be 64 lowercase hex characters.");
    }
    if (typeof claimSHA256 !== "string" || !LOWER_HEX64_REGEX.test(claimSHA256)) {
      throw new Error("claimSHA256 must be 64 lowercase hex characters.");
    }
    const text =
      "Provika-Evidence-Package-Signature-V2\n" +
      "package-id:" + packageID.toLowerCase() + "\n" +
      "media-sha256:" + mediaSHA256 + "\n" +
      "claim-sha256:" + claimSHA256 + "\n";
    const utf8Bytes = new TextEncoder().encode(text);
    return { text, utf8Bytes };
  }

  // -------------------- CRC-32 & Custom ZIP Parser --------------------

  const CRC32_TABLE = (function () {
    const table = new Uint32Array(256);
    for (let i = 0; i < 256; i += 1) {
      let c = i;
      for (let k = 0; k < 8; k += 1) {
        c = (c & 1) !== 0 ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
      }
      table[i] = c >>> 0;
    }
    return table;
  })();

  function computeCrc32(bytes) {
    const u8 = toUint8Array(bytes);
    let crc = 0xffffffff;
    for (let i = 0; i < u8.length; i += 1) {
      crc = CRC32_TABLE[(crc ^ u8[i]) & 0xff] ^ (crc >>> 8);
    }
    return (crc ^ 0xffffffff) >>> 0;
  }

  async function inflateDeflateRaw(compressedBytes) {
    if (typeof DecompressionStream === "undefined") {
      throw new Error("DecompressionStream('deflate-raw') is not supported in this browser.");
    }
    const ds = new DecompressionStream("deflate-raw");
    const writer = ds.writable.getWriter();
    const writePromise = writer
      .write(toUint8Array(compressedBytes))
      .then(() => writer.close());

    const reader = ds.readable.getReader();
    const chunks = [];
    let total = 0;
    while (true) {
      const step = await reader.read();
      if (step.done) {
        break;
      }
      chunks.push(step.value);
      total += step.value.byteLength;
    }
    await writePromise;

    const out = new Uint8Array(total);
    let offset = 0;
    for (let i = 0; i < chunks.length; i += 1) {
      out.set(chunks[i], offset);
      offset += chunks[i].byteLength;
    }
    return out;
  }

  function readUint64AsSafeNumber(view, offset) {
    const low = view.getUint32(offset, true);
    const high = view.getUint32(offset + 4, true);
    const combined = high * 4294967296 + low;
    if (!Number.isSafeInteger(combined)) {
      throw new Error("ZIP64 offset exceeds JavaScript safe integer limit.");
    }
    return combined;
  }

  /**
   * Parses a ZIP archive supporting Stored (method 0) and Deflate (method 8),
   * including Central Directory metadata, data descriptors, and ZIP64 records.
   */
  async function parseZip(zipInput) {
    const bytes = toUint8Array(zipInput);
    if (bytes.byteLength < 22) {
      throw new Error("File is too small to be a valid ZIP archive.");
    }
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);

    const minEocdOffset = Math.max(0, bytes.byteLength - 65557);
    let eocdOffset = -1;
    for (let pos = bytes.byteLength - 22; pos >= minEocdOffset; pos -= 1) {
      if (view.getUint32(pos, true) === 0x06054b50) {
        const commentLen = view.getUint16(pos + 20, true);
        if (pos + 22 + commentLen === bytes.byteLength) {
          eocdOffset = pos;
          break;
        }
        if (eocdOffset === -1) {
          eocdOffset = pos;
        }
      }
    }
    if (eocdOffset < 0) {
      throw new Error("End of Central Directory (EOCD) signature not found.");
    }

    let totalEntries = view.getUint16(eocdOffset + 10, true);
    let cdSize = view.getUint32(eocdOffset + 12, true);
    let cdOffset = view.getUint32(eocdOffset + 16, true);

    // Check ZIP64 EOCD Locator (20 bytes immediately preceding EOCD).
    if (
      (totalEntries === 0xffff || cdSize === 0xffffffff || cdOffset === 0xffffffff) &&
      eocdOffset >= 20 &&
      view.getUint32(eocdOffset - 20, true) === 0x07064b50
    ) {
      const zip64EocdOffset = readUint64AsSafeNumber(view, eocdOffset - 12);
      if (
        zip64EocdOffset < 0 ||
        zip64EocdOffset + 56 > bytes.byteLength ||
        view.getUint32(zip64EocdOffset, true) !== 0x06064b50
      ) {
        throw new Error("Malformed ZIP64 End of Central Directory record.");
      }
      totalEntries = readUint64AsSafeNumber(view, zip64EocdOffset + 32);
      cdSize = readUint64AsSafeNumber(view, zip64EocdOffset + 40);
      cdOffset = readUint64AsSafeNumber(view, zip64EocdOffset + 48);
    }

    if (cdOffset < 0 || cdOffset + cdSize > bytes.byteLength) {
      throw new Error("Central Directory bounds exceed ZIP size.");
    }

    const decoder = new TextDecoder("utf-8", { fatal: false });
    const entries = [];
    let cursor = cdOffset;
    const cdEnd = cdOffset + cdSize;

    for (let idx = 0; idx < totalEntries && cursor < cdEnd; idx += 1) {
      if (cursor + 46 > bytes.byteLength || view.getUint32(cursor, true) !== 0x02014b50) {
        throw new Error("Invalid Central Directory file header signature.");
      }

      const compressionMethod = view.getUint16(cursor + 10, true);
      const expectedCrc32 = view.getUint32(cursor + 16, true);
      let compressedSize = view.getUint32(cursor + 20, true);
      let uncompressedSize = view.getUint32(cursor + 24, true);
      const fileNameLen = view.getUint16(cursor + 28, true);
      const extraLen = view.getUint16(cursor + 30, true);
      const commentLen = view.getUint16(cursor + 32, true);
      let localHeaderOffset = view.getUint32(cursor + 42, true);

      const nameStart = cursor + 46;
      const extraStart = nameStart + fileNameLen;
      const nextCursor = extraStart + extraLen + commentLen;
      if (nextCursor > bytes.byteLength) {
        throw new Error("Truncated Central Directory entry.");
      }

      const rawName = decoder.decode(bytes.subarray(nameStart, nameStart + fileNameLen));

      // Parse ZIP64 extra field (0x0001) if needed.
      if (
        uncompressedSize === 0xffffffff ||
        compressedSize === 0xffffffff ||
        localHeaderOffset === 0xffffffff
      ) {
        let extPos = extraStart;
        const extEnd = extraStart + extraLen;
        while (extPos + 4 <= extEnd) {
          const headerId = view.getUint16(extPos, true);
          const dataSize = view.getUint16(extPos + 2, true);
          let fieldPos = extPos + 4;
          const fieldEnd = fieldPos + dataSize;
          if (fieldEnd > extEnd) {
            break;
          }
          if (headerId === 0x0001) {
            if (uncompressedSize === 0xffffffff && fieldPos + 8 <= fieldEnd) {
              uncompressedSize = readUint64AsSafeNumber(view, fieldPos);
              fieldPos += 8;
            }
            if (compressedSize === 0xffffffff && fieldPos + 8 <= fieldEnd) {
              compressedSize = readUint64AsSafeNumber(view, fieldPos);
              fieldPos += 8;
            }
            if (localHeaderOffset === 0xffffffff && fieldPos + 8 <= fieldEnd) {
              localHeaderOffset = readUint64AsSafeNumber(view, fieldPos);
              fieldPos += 8;
            }
            break;
          }
          extPos = fieldEnd;
        }
      }

      cursor = nextCursor;

      // Skip directory entries.
      if (rawName.endsWith("/")) {
        continue;
      }

      if (
        localHeaderOffset < 0 ||
        localHeaderOffset + 30 > bytes.byteLength ||
        view.getUint32(localHeaderOffset, true) !== 0x04034b50
      ) {
        throw new Error("Invalid Local File Header for entry: " + rawName);
      }

      const localNameLen = view.getUint16(localHeaderOffset + 26, true);
      const localExtraLen = view.getUint16(localHeaderOffset + 28, true);
      const dataStart = localHeaderOffset + 30 + localNameLen + localExtraLen;
      const dataEnd = dataStart + compressedSize;
      if (dataStart < 0 || dataEnd > bytes.byteLength) {
        throw new Error("Compressed payload out of bounds for entry: " + rawName);
      }

      const compressedSlice = bytes.subarray(dataStart, dataEnd);
      let fileBytes;
      if (compressionMethod === 0) {
        fileBytes = compressedSlice.slice();
      } else if (compressionMethod === 8) {
        fileBytes = await inflateDeflateRaw(compressedSlice);
      } else {
        throw new Error(
          "Unsupported ZIP compression method (" + compressionMethod + ") for entry: " + rawName
        );
      }

      if (fileBytes.byteLength !== uncompressedSize) {
        throw new Error("Uncompressed byte length mismatch for entry: " + rawName);
      }
      const actualCrc32 = computeCrc32(fileBytes);
      if (actualCrc32 !== expectedCrc32) {
        throw new Error("CRC-32 checksum mismatch for entry: " + rawName);
      }

      entries.push({
        path: rawName,
        bytes: fileBytes,
        compressionMethod,
        compressedSize,
        uncompressedSize,
        crc32: actualCrc32
      });
    }

    return { entries };
  }

  // -------------------- Schema Helpers --------------------

  function isPlainObject(value) {
    return typeof value === "object" && value !== null && !Array.isArray(value);
  }

  function parseUtf8JsonObject(bytes) {
    let text;
    try {
      text = new TextDecoder("utf-8", { fatal: true }).decode(toUint8Array(bytes));
    } catch (_) {
      return null;
    }
    try {
      const parsed = JSON.parse(text);
      return isPlainObject(parsed) ? { object: parsed, text } : null;
    } catch (_) {
      return null;
    }
  }

  function isSafeFileName(name) {
    return (
      typeof name === "string" &&
      name.length > 0 &&
      name !== "." &&
      name !== ".." &&
      !name.includes("/") &&
      !name.includes("\\")
    );
  }

  function hasOnlyKeys(obj, allowedSet) {
    const keys = Object.keys(obj);
    for (let i = 0; i < keys.length; i += 1) {
      if (!allowedSet.has(keys[i])) {
        return false;
      }
    }
    return true;
  }

  function isOptionalFiniteNumber(val) {
    return val === undefined || val === null || (typeof val === "number" && Number.isFinite(val));
  }

  function isOptionalString(val) {
    return val === undefined || val === null || typeof val === "string";
  }

  function validateLocationV2(loc) {
    if (loc === undefined || loc === null) {
      return true;
    }
    if (!isPlainObject(loc)) {
      return false;
    }
    const allowed = new Set([
      "lat",
      "lng",
      "horizontalAccuracyMeters",
      "altitudeMeters",
      "verticalAccuracyMeters",
      "headingDegrees",
      "speedMetersPerSecond",
      "source"
    ]);
    if (!hasOnlyKeys(loc, allowed)) {
      return false;
    }
    if (
      typeof loc.lat !== "number" ||
      !Number.isFinite(loc.lat) ||
      typeof loc.lng !== "number" ||
      !Number.isFinite(loc.lng) ||
      typeof loc.horizontalAccuracyMeters !== "number" ||
      !Number.isFinite(loc.horizontalAccuracyMeters)
    ) {
      return false;
    }
    if (
      !isOptionalFiniteNumber(loc.altitudeMeters) ||
      !isOptionalFiniteNumber(loc.verticalAccuracyMeters) ||
      !isOptionalFiniteNumber(loc.headingDegrees) ||
      !isOptionalFiniteNumber(loc.speedMetersPerSecond)
    ) {
      return false;
    }
    return typeof loc.source === "string" && SUPPORTED_LOCATION_SOURCES.has(loc.source);
  }

  function validateContextV2(ctx) {
    if (ctx === undefined || ctx === null) {
      return true;
    }
    if (!isPlainObject(ctx)) {
      return false;
    }
    const allowed = new Set(["projectID", "projectName", "note", "organizationName"]);
    if (!hasOnlyKeys(ctx, allowed)) {
      return false;
    }
    return (
      isOptionalString(ctx.projectID) &&
      isOptionalString(ctx.projectName) &&
      isOptionalString(ctx.note) &&
      isOptionalString(ctx.organizationName)
    );
  }

  function validateAttestationV2(att) {
    if (att === undefined || att === null) {
      return true;
    }
    if (!isPlainObject(att)) {
      return false;
    }
    const allowed = new Set(["certificates", "format", "securityLevel"]);
    if (!hasOnlyKeys(att, allowed)) {
      return false;
    }
    if (att.format !== "android-key-attestation-x509-chain") {
      return false;
    }
    if (typeof att.securityLevel !== "string" || !SUPPORTED_ATTESTATION_LEVELS.has(att.securityLevel)) {
      return false;
    }
    if (!Array.isArray(att.certificates)) {
      return false;
    }
    for (let i = 0; i < att.certificates.length; i += 1) {
      if (typeof att.certificates[i] !== "string") {
        return false;
      }
    }
    return true;
  }

  function validateAppAndDeviceV2(app, device) {
    if (!isPlainObject(app) || !isPlainObject(device)) {
      return false;
    }
    if (!hasOnlyKeys(app, new Set(["name", "version", "build"]))) {
      return false;
    }
    if (!hasOnlyKeys(device, new Set(["model", "systemVersion"]))) {
      return false;
    }
    return (
      typeof app.name === "string" &&
      typeof app.version === "string" &&
      typeof app.build === "string" &&
      typeof device.model === "string" &&
      typeof device.systemVersion === "string"
    );
  }

  function validatePhotoClaimSchemaV2(claim) {
    const allowed = new Set([
      "schemaVersion",
      "packageID",
      "media",
      "capture",
      "app",
      "device",
      "location",
      "context",
      "attestation"
    ]);
    if (!hasOnlyKeys(claim, allowed)) {
      return false;
    }
    if (typeof claim.packageID !== "string" || !UUID_REGEX.test(claim.packageID)) {
      return false;
    }
    if (!isPlainObject(claim.media)) {
      return false;
    }
    if (
      !hasOnlyKeys(
        claim.media,
        new Set(["fileName", "mediaType", "pixelWidth", "pixelHeight", "sha256"])
      )
    ) {
      return false;
    }
    if (
      typeof claim.media.fileName !== "string" ||
      typeof claim.media.mediaType !== "string" ||
      !Number.isInteger(claim.media.pixelWidth) ||
      !Number.isInteger(claim.media.pixelHeight) ||
      typeof claim.media.sha256 !== "string"
    ) {
      return false;
    }
    if (!isPlainObject(claim.capture)) {
      return false;
    }
    if (!hasOnlyKeys(claim.capture, new Set(["deviceTime", "timeSource"]))) {
      return false;
    }
    if (typeof claim.capture.deviceTime !== "string" || claim.capture.timeSource !== "device-clock") {
      return false;
    }
    if (!validateAppAndDeviceV2(claim.app, claim.device)) {
      return false;
    }
    return (
      validateLocationV2(claim.location) &&
      validateContextV2(claim.context) &&
      validateAttestationV2(claim.attestation)
    );
  }

  function validateTrackV2(track, expectedKind) {
    if (!isPlainObject(track)) {
      return false;
    }
    const allowed = new Set([
      "kind",
      "codec",
      "durationMilliseconds",
      "width",
      "height",
      "channelCount"
    ]);
    if (!hasOnlyKeys(track, allowed)) {
      return false;
    }
    if (
      track.kind !== expectedKind ||
      typeof track.codec !== "string" ||
      !Number.isInteger(track.durationMilliseconds)
    ) {
      return false;
    }
    const isOptInt = (v) => v === undefined || v === null || Number.isInteger(v);
    return isOptInt(track.width) && isOptInt(track.height) && isOptInt(track.channelCount);
  }

  function validateVideoClaimSchemaV2(claim) {
    const allowed = new Set([
      "schemaVersion",
      "packageID",
      "media",
      "capture",
      "app",
      "device",
      "finalization",
      "videoTrack",
      "audioTrack",
      "audioIncluded",
      "microphoneAuthorization",
      "silentRecordingDecision",
      "location",
      "attestation",
      "context"
    ]);
    if (!hasOnlyKeys(claim, allowed)) {
      return false;
    }
    if (typeof claim.packageID !== "string" || !UUID_REGEX.test(claim.packageID)) {
      return false;
    }
    if (!isPlainObject(claim.media)) {
      return false;
    }
    if (!hasOnlyKeys(claim.media, new Set(["fileName", "mediaType", "byteLength", "sha256"]))) {
      return false;
    }
    if (
      typeof claim.media.fileName !== "string" ||
      typeof claim.media.mediaType !== "string" ||
      !Number.isInteger(claim.media.byteLength) ||
      typeof claim.media.sha256 !== "string"
    ) {
      return false;
    }
    if (VIDEO_MEDIA_CONTRACT[claim.media.fileName] !== claim.media.mediaType) {
      return false;
    }
    if (!isPlainObject(claim.capture)) {
      return false;
    }
    if (!hasOnlyKeys(claim.capture, new Set(["deviceTimeUTC", "timeSource"]))) {
      return false;
    }
    if (
      typeof claim.capture.deviceTimeUTC !== "string" ||
      claim.capture.timeSource !== "device-clock"
    ) {
      return false;
    }
    if (!validateAppAndDeviceV2(claim.app, claim.device)) {
      return false;
    }
    if (!isPlainObject(claim.finalization)) {
      return false;
    }
    if (!hasOnlyKeys(claim.finalization, new Set(["status", "completedAtUTC"]))) {
      return false;
    }
    if (
      claim.finalization.status !== "completed" ||
      typeof claim.finalization.completedAtUTC !== "string"
    ) {
      return false;
    }
    if (!validateTrackV2(claim.videoTrack, "video")) {
      return false;
    }
    if (typeof claim.audioIncluded !== "boolean") {
      return false;
    }
    const hasAudio = claim.audioTrack !== undefined && claim.audioTrack !== null;
    if (claim.audioIncluded !== hasAudio) {
      return false;
    }
    if (hasAudio && !validateTrackV2(claim.audioTrack, "audio")) {
      return false;
    }
    if (
      typeof claim.microphoneAuthorization !== "string" ||
      typeof claim.silentRecordingDecision !== "string"
    ) {
      return false;
    }
    return (
      validateLocationV2(claim.location) &&
      validateContextV2(claim.context) &&
      validateAttestationV2(claim.attestation)
    );
  }

  function validateEnvelopeAlgorithmsAndShape(env) {
    if (!isPlainObject(env.mediaHash) || !isPlainObject(env.claimHash)) {
      return { ok: false, code: "malformedSignature", reason: "Missing mediaHash or claimHash object." };
    }
    if (
      typeof env.mediaHash.algorithm !== "string" ||
      typeof env.claimHash.algorithm !== "string" ||
      typeof env.mediaHash.value !== "string" ||
      typeof env.claimHash.value !== "string"
    ) {
      return { ok: false, code: "malformedSignature", reason: "Malformed hash fields in signature.json." };
    }
    if (env.mediaHash.algorithm !== "sha256" || env.claimHash.algorithm !== "sha256") {
      return { ok: false, code: "unsupportedAlgorithm", reason: "Unsupported digest algorithm in signature.json." };
    }
    if (!isPlainObject(env.signature) || typeof env.signature.algorithm !== "string") {
      return { ok: false, code: "malformedSignature", reason: "Missing signature descriptor in signature.json." };
    }
    if (env.signature.algorithm !== "ecdsa-p256-sha256-x962") {
      return {
        ok: false,
        code: "unsupportedAlgorithm",
        reason: "Unsupported signature algorithm: " + env.signature.algorithm
      };
    }
    if (typeof env.signature.payloadFormat !== "string") {
      return { ok: false, code: "malformedSignature", reason: "Missing signature payloadFormat." };
    }
    if (env.signature.payloadFormat !== "provika-evidence-signature-v2") {
      return {
        ok: false,
        code: "unsupportedAlgorithm",
        reason: "Unsupported signature payloadFormat: " + env.signature.payloadFormat
      };
    }
    if (typeof env.signature.value !== "string") {
      return { ok: false, code: "malformedSignature", reason: "Missing base64 signature value." };
    }
    if (!isPlainObject(env.publicKey) || typeof env.publicKey.format !== "string") {
      return { ok: false, code: "malformedSignature", reason: "Missing publicKey descriptor." };
    }
    if (env.publicKey.format !== "p256-x963") {
      return {
        ok: false,
        code: "unsupportedAlgorithm",
        reason: "Unsupported publicKey format: " + env.publicKey.format
      };
    }
    if (typeof env.publicKey.value !== "string") {
      return { ok: false, code: "malformedSignature", reason: "Missing base64 publicKey value." };
    }
    const allowed = new Set([
      "schemaVersion",
      "packageID",
      "mediaHash",
      "claimHash",
      "signature",
      "publicKey"
    ]);
    if (
      !hasOnlyKeys(env, allowed) ||
      !hasOnlyKeys(env.mediaHash, new Set(["algorithm", "value"])) ||
      !hasOnlyKeys(env.claimHash, new Set(["algorithm", "value"])) ||
      !hasOnlyKeys(env.signature, new Set(["algorithm", "payloadFormat", "value"])) ||
      !hasOnlyKeys(env.publicKey, new Set(["format", "value"])) ||
      typeof env.packageID !== "string" ||
      !UUID_REGEX.test(env.packageID)
    ) {
      return { ok: false, code: "malformedSignature", reason: "Malformed signature envelope structure." };
    }
    return { ok: true };
  }

  function validateManifestSchemaV2(manifest) {
    const allowed = new Set(["schemaVersion", "packageID", "requiredTracks", "artifacts"]);
    if (!hasOnlyKeys(manifest, allowed)) {
      return false;
    }
    if (typeof manifest.packageID !== "string" || !UUID_REGEX.test(manifest.packageID)) {
      return false;
    }
    if (!Array.isArray(manifest.requiredTracks) || !Array.isArray(manifest.artifacts)) {
      return false;
    }
    for (let i = 0; i < manifest.requiredTracks.length; i += 1) {
      if (typeof manifest.requiredTracks[i] !== "string") {
        return false;
      }
    }
    for (let i = 0; i < manifest.artifacts.length; i += 1) {
      const item = manifest.artifacts[i];
      if (
        !isPlainObject(item) ||
        !hasOnlyKeys(item, new Set(["name", "sha256"])) ||
        typeof item.name !== "string" ||
        typeof item.sha256 !== "string"
      ) {
        return false;
      }
    }
    return true;
  }

  async function importRawP256PublicKey(base64Value) {
    const pubBytes = decodeBase64Strict(base64Value, false);
    if (!pubBytes || pubBytes.length !== 65 || pubBytes[0] !== 0x04) {
      return null;
    }
    try {
      const subtle = getWebCrypto().subtle;
      const key = await subtle.importKey(
        "raw",
        toArrayBufferSlice(pubBytes),
        { name: "ECDSA", namedCurve: "P-256" },
        false,
        ["verify"]
      );
      const fingerprintHex = await sha256Hex(pubBytes);
      return { key, pubBytes, fingerprintHex };
    } catch (_) {
      return null;
    }
  }

  async function importPemOrRawP256PublicKeyV1(pemOrBase64) {
    if (typeof pemOrBase64 !== "string" || pemOrBase64.trim().length === 0) {
      return null;
    }
    const stripped = pemOrBase64
      .replace(/-----BEGIN [A-Z0-9 ]+-----/g, "")
      .replace(/-----END [A-Z0-9 ]+-----/g, "")
      .replace(/[\r\n\t ]+/g, "");
    const decoded = decodeBase64Strict(stripped, true);
    if (!decoded) {
      return null;
    }
    const subtle = getWebCrypto().subtle;
    try {
      const format = decoded.length === 65 && decoded[0] === 0x04 ? "raw" : "spki";
      const key = await subtle.importKey(
        format,
        toArrayBufferSlice(decoded),
        { name: "ECDSA", namedCurve: "P-256" },
        false,
        ["verify"]
      );
      const fingerprintHex = await sha256Hex(decoded);
      return { key, pubBytes: decoded, fingerprintHex, format };
    } catch (_) {
      return null;
    }
  }

  // -------------------- Package File Layout Resolution --------------------

  function normalizeInputEntries(rawEntries) {
    if (!Array.isArray(rawEntries) || rawEntries.length === 0) {
      return {
        errorCode: "missingFile",
        errorMessage: "No files were provided for verification.",
        packageFiles: new Map(),
        unsignedDerivatives: [],
        unexpectedOuterFiles: []
      };
    }

    let cleaned = [];
    for (let i = 0; i < rawEntries.length; i += 1) {
      const item = rawEntries[i];
      if (!item || typeof item.path !== "string") {
        continue;
      }
      const normPath = item.path
        .replace(/\\/g, "/")
        .replace(/^\.\/+/, "")
        .replace(/^\/+/, "");
      if (!normPath || normPath.endsWith("/")) {
        continue;
      }
      // Ignore macOS outer resource fork directory created by Finder Compress.
      if (normPath.startsWith("__MACOSX/")) {
        continue;
      }
      cleaned.push({
        path: normPath,
        bytes: toUint8Array(item.bytes)
      });
    }

    if (cleaned.length === 0) {
      return {
        errorCode: "missingFile",
        errorMessage: "Archive contained no readable files.",
        packageFiles: new Map(),
        unsignedDerivatives: [],
        unexpectedOuterFiles: []
      };
    }

    // If all files are wrapped inside a single outer folder (other than EvidencePackage or assist),
    // unwrap that single container directory once (e.g. dropping an unzipped export folder or golden fixture folder).
    const firstSegments = new Set();
    let allNested = true;
    for (let i = 0; i < cleaned.length; i += 1) {
      const slashIdx = cleaned[i].path.indexOf("/");
      if (slashIdx <= 0) {
        allNested = false;
        break;
      }
      firstSegments.add(cleaned[i].path.slice(0, slashIdx));
    }
    if (allNested && firstSegments.size === 1) {
      const onlyRoot = Array.from(firstSegments)[0];
      if (onlyRoot !== "EvidencePackage" && onlyRoot !== "assist") {
        const prefix = onlyRoot + "/";
        cleaned = cleaned.map((entry) => ({
          path: entry.path.slice(prefix.length),
          bytes: entry.bytes
        }));
      }
    }

    const hasEvidencePackagePrefix = cleaned.some((e) => e.path.startsWith("EvidencePackage/"));
    const packageFiles = new Map();
    const unsignedDerivatives = [];
    const unexpectedOuterFiles = [];
    const nestedPackageFiles = [];
    const duplicatePackageFiles = [];

    if (hasEvidencePackagePrefix) {
      for (let i = 0; i < cleaned.length; i += 1) {
        const entry = cleaned[i];
        if (entry.path.startsWith("EvidencePackage/")) {
          const inner = entry.path.slice("EvidencePackage/".length);
          if (!inner) {
            continue;
          }
          if (inner.includes("/")) {
            nestedPackageFiles.push(entry.path);
          } else if (packageFiles.has(inner)) {
            duplicatePackageFiles.push(inner);
          } else {
            packageFiles.set(inner, entry.bytes);
          }
        } else if (
          entry.path === "Evidence Report.pdf" ||
          (entry.path.startsWith("assist/") && entry.path.length > "assist/".length)
        ) {
          unsignedDerivatives.push({
            path: entry.path,
            byteLength: entry.bytes.byteLength,
            kind: entry.path === "Evidence Report.pdf" ? "pdf-report" : "assist-derivative"
          });
        } else {
          unexpectedOuterFiles.push(entry.path);
        }
      }
    } else {
      for (let i = 0; i < cleaned.length; i += 1) {
        const entry = cleaned[i];
        if (
          entry.path === "Evidence Report.pdf" ||
          (entry.path.startsWith("assist/") && entry.path.length > "assist/".length)
        ) {
          unsignedDerivatives.push({
            path: entry.path,
            byteLength: entry.bytes.byteLength,
            kind: entry.path === "Evidence Report.pdf" ? "pdf-report" : "assist-derivative"
          });
        } else if (entry.path.includes("/")) {
          nestedPackageFiles.push(entry.path);
        } else if (packageFiles.has(entry.path)) {
          duplicatePackageFiles.push(entry.path);
        } else {
          packageFiles.set(entry.path, entry.bytes);
        }
      }
    }

    return {
      hasEvidencePackagePrefix,
      packageFiles,
      unsignedDerivatives,
      unexpectedOuterFiles,
      nestedPackageFiles,
      duplicatePackageFiles
    };
  }

  // -------------------- Photo V2 Verification --------------------

  async function verifyPhotoV2(layout) {
    const files = layout.packageFiles;
    const names = Array.from(files.keys()).sort();
    const checks = {
      artifactSet: { status: "pending", detail: "" },
      mediaHash: { status: "pending", expected: null, computed: null, detail: "" },
      claimHash: { status: "pending", expected: null, computed: null, detail: "" },
      signature: { status: "pending", publicKeyFingerprint: null, detail: "" },
      manifest: { status: "na", detail: "3-artifact Photo V2 package (no manifest.json)" },
      attestation: { status: "absent", securityLevel: null, certificateCount: 0, format: null }
    };

    let primaryErrorCode = null;
    let primaryErrorMessage = null;
    function fail(code, message) {
      if (!primaryErrorCode) {
        primaryErrorCode = code;
        primaryErrorMessage = message;
      }
    }

    if (
      layout.unexpectedOuterFiles.length > 0 ||
      layout.nestedPackageFiles.length > 0 ||
      layout.duplicatePackageFiles.length > 0
    ) {
      checks.artifactSet = {
        status: "fail",
        detail: "Unexpected or nested files detected in package boundary."
      };
      fail("unexpectedArtifact", checks.artifactSet.detail);
    }

    if (!files.has("claim.json") || !files.has("signature.json")) {
      const missing = !files.has("claim.json") ? "claim.json" : "signature.json";
      checks.artifactSet = {
        status: "fail",
        detail: "Missing required artifact: " + missing
      };
      fail("missingFile", checks.artifactSet.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, null, null, null, layout, names);
    }

    const claimBytes = files.get("claim.json");
    const signatureBytes = files.get("signature.json");

    const claimParsed = parseUtf8JsonObject(claimBytes);
    if (!claimParsed) {
      checks.artifactSet = { status: "fail", detail: "claim.json is not a valid UTF-8 JSON object." };
      fail("malformedClaim", checks.artifactSet.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, null, null, null, layout, names);
    }
    const claim = claimParsed.object;
    if (typeof claim.schemaVersion !== "string") {
      checks.artifactSet = { status: "fail", detail: "claim.json is missing schemaVersion string." };
      fail("malformedClaim", checks.artifactSet.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, null, null, layout, names);
    }
    if (claim.schemaVersion !== "2.0") {
      checks.artifactSet = {
        status: "fail",
        detail: "Unsupported claim.json schemaVersion: " + claim.schemaVersion
      };
      fail("unsupportedSchemaVersion", checks.artifactSet.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, null, null, layout, names);
    }
    if (!validatePhotoClaimSchemaV2(claim)) {
      checks.artifactSet = { status: "fail", detail: "claim.json failed PhotoEvidenceClaimV2 schema check." };
      fail("malformedClaim", checks.artifactSet.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, null, null, layout, names);
    }

    if (claim.attestation) {
      checks.attestation = {
        status: "present",
        securityLevel: claim.attestation.securityLevel,
        certificateCount: claim.attestation.certificates.length,
        format: claim.attestation.format
      };
    }

    const mediaFileName = claim.media.fileName;
    if (
      !isSafeFileName(mediaFileName) ||
      mediaFileName === "claim.json" ||
      mediaFileName === "signature.json"
    ) {
      checks.artifactSet = { status: "fail", detail: "Invalid claim.media.fileName: " + mediaFileName };
      fail("unexpectedArtifact", checks.artifactSet.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, null, null, layout, names);
    }
    if (!files.has(mediaFileName)) {
      checks.artifactSet = { status: "fail", detail: "Missing media artifact: " + mediaFileName };
      fail("missingFile", checks.artifactSet.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, null, null, layout, names);
    }

    const expectedSet = ["claim.json", mediaFileName, "signature.json"].sort();
    if (names.length !== expectedSet.length || names.some((n, idx) => n !== expectedSet[idx])) {
      checks.artifactSet = {
        status: "fail",
        detail: "Unexpected artifact set inside package: [" + names.join(", ") + "]"
      };
      fail("unexpectedArtifact", checks.artifactSet.detail);
    }

    const sigParsed = parseUtf8JsonObject(signatureBytes);
    if (!sigParsed) {
      checks.artifactSet = { status: "fail", detail: "signature.json is not a valid UTF-8 JSON object." };
      fail("malformedSignature", checks.artifactSet.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, null, null, layout, names);
    }
    const envelope = sigParsed.object;
    if (typeof envelope.schemaVersion !== "string") {
      checks.artifactSet = { status: "fail", detail: "signature.json is missing schemaVersion string." };
      fail("malformedSignature", checks.artifactSet.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, null, layout, names);
    }
    if (envelope.schemaVersion !== "2.0") {
      checks.artifactSet = {
        status: "fail",
        detail: "Unsupported signature.json schemaVersion: " + envelope.schemaVersion
      };
      fail("unsupportedSchemaVersion", checks.artifactSet.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, null, layout, names);
    }

    const envCheck = validateEnvelopeAlgorithmsAndShape(envelope);
    if (!envCheck.ok) {
      checks.artifactSet = { status: "fail", detail: envCheck.reason };
      fail(envCheck.code, envCheck.reason);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, null, layout, names);
    }

    if (checks.artifactSet.status === "pending") {
      checks.artifactSet = {
        status: "pass",
        detail: "Strict 3-file Photo V2 set verified (" + expectedSet.join(", ") + ")"
      };
    }

    const mediaBytes = files.get(mediaFileName);
    const computedMediaHash = await sha256Hex(mediaBytes);
    const computedClaimHash = await sha256Hex(claimBytes);

    const mediaMatches =
      claim.media.sha256 === computedMediaHash &&
      envelope.mediaHash.value === computedMediaHash;
    checks.mediaHash = {
      status: mediaMatches ? "pass" : "fail",
      expected: envelope.mediaHash.value,
      claimExpected: claim.media.sha256,
      computed: computedMediaHash,
      byteLength: mediaBytes.byteLength,
      fileName: mediaFileName,
      detail: mediaMatches
        ? "Media SHA-256 matches claim.json and signature.json."
        : "Media SHA-256 does not match recorded digest."
    };
    if (!mediaMatches) {
      fail("mediaHashMismatch", checks.mediaHash.detail);
    }

    const claimMatches = envelope.claimHash.value === computedClaimHash;
    checks.claimHash = {
      status: claimMatches ? "pass" : "fail",
      expected: envelope.claimHash.value,
      computed: computedClaimHash,
      byteLength: claimBytes.byteLength,
      detail: claimMatches
        ? "Raw claim.json SHA-256 matches signature.json."
        : "Raw claim.json SHA-256 does not match signature.json."
    };
    if (!claimMatches) {
      fail("claimHashMismatch", checks.claimHash.detail);
    }

    if (envelope.packageID.toLowerCase() !== claim.packageID.toLowerCase()) {
      checks.signature = {
        status: "fail",
        publicKeyFingerprint: null,
        detail: "packageID mismatch between claim.json and signature.json."
      };
      fail("invalidSignature", checks.signature.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, null, layout, names);
    }

    const sigDer = decodeBase64Strict(envelope.signature.value, false);
    if (!sigDer) {
      checks.signature = {
        status: "fail",
        publicKeyFingerprint: null,
        detail: "signature.value is not valid base64."
      };
      fail("malformedSignature", checks.signature.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, null, layout, names);
    }

    const pubImported = await importRawP256PublicKey(envelope.publicKey.value);
    if (!pubImported) {
      checks.signature = {
        status: "fail",
        publicKeyFingerprint: null,
        detail: "publicKey.value is not a valid 65-byte uncompressed P-256 X9.63 key."
      };
      fail("malformedPublicKey", checks.signature.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, null, layout, names);
    }

    let payload;
    try {
      payload = buildSigningPayloadV2(claim.packageID, computedMediaHash, computedClaimHash);
    } catch (err) {
      checks.signature = {
        status: "fail",
        publicKeyFingerprint: pubImported.fingerprintHex,
        detail: err.message
      };
      fail("malformedSignature", err.message);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, null, layout, names);
    }

    let p1363Sig;
    try {
      p1363Sig = derToP1363(sigDer);
    } catch (derErr) {
      checks.signature = {
        status: "fail",
        publicKeyFingerprint: pubImported.fingerprintHex,
        payloadText: payload.text,
        detail: "Invalid ASN.1 DER X9.62 signature: " + derErr.message
      };
      fail("invalidSignature", checks.signature.detail);
      return buildResult("photo-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, null, layout, names);
    }

    const subtle = getWebCrypto().subtle;
    const sigValid = await subtle.verify(
      { name: "ECDSA", hash: "SHA-256" },
      pubImported.key,
      toArrayBufferSlice(p1363Sig),
      toArrayBufferSlice(payload.utf8Bytes)
    );

    checks.signature = {
      status: sigValid ? "pass" : "fail",
      publicKeyFingerprint: pubImported.fingerprintHex,
      publicKeyBase64: envelope.publicKey.value,
      payloadText: payload.text,
      detail: sigValid
        ? "ECDSA P-256 signature verified against EvidenceSigningPayloadV2."
        : "ECDSA P-256 cryptographic signature check failed."
    };
    if (!sigValid) {
      fail("invalidSignature", checks.signature.detail);
    }

    const isValid = primaryErrorCode === null;
    return buildResult(
      "photo-v2",
      isValid,
      primaryErrorCode,
      primaryErrorMessage,
      checks,
      claim,
      envelope,
      null,
      layout,
      names,
      { fileName: mediaFileName, mediaType: claim.media.mediaType, bytes: mediaBytes }
    );
  }

  // -------------------- Video V2 Verification --------------------

  async function verifyVideoV2(layout) {
    const files = layout.packageFiles;
    const names = Array.from(files.keys()).sort();
    const checks = {
      artifactSet: { status: "pending", detail: "" },
      mediaHash: { status: "pending", expected: null, computed: null, detail: "" },
      claimHash: { status: "pending", expected: null, computed: null, detail: "" },
      signature: { status: "pending", publicKeyFingerprint: null, detail: "" },
      manifest: { status: "pending", detail: "" },
      attestation: { status: "absent", securityLevel: null, certificateCount: 0, format: null }
    };

    let primaryErrorCode = null;
    let primaryErrorMessage = null;
    function fail(code, message) {
      if (!primaryErrorCode) {
        primaryErrorCode = code;
        primaryErrorMessage = message;
      }
    }

    if (
      layout.unexpectedOuterFiles.length > 0 ||
      layout.nestedPackageFiles.length > 0 ||
      layout.duplicatePackageFiles.length > 0
    ) {
      checks.artifactSet = {
        status: "fail",
        detail: "Unexpected or nested files detected in package boundary."
      };
      fail("unexpectedArtifact", checks.artifactSet.detail);
    }

    const candidateMedia = ["original.mov", "original.mp4"].filter((n) => files.has(n));
    if (candidateMedia.length === 0) {
      checks.artifactSet = {
        status: "fail",
        detail: "Missing video media container (original.mov or original.mp4)."
      };
      fail("missingFile", checks.artifactSet.detail);
      return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, null, null, null, layout, names);
    }

    const mediaName = candidateMedia[0];
    const requiredNames = ["claim.json", "manifest.json", mediaName, "signature.json"].sort();
    for (let i = 0; i < requiredNames.length; i += 1) {
      if (!files.has(requiredNames[i])) {
        checks.artifactSet = {
          status: "fail",
          detail: "Missing required video package file: " + requiredNames[i]
        };
        fail("missingFile", checks.artifactSet.detail);
        return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, null, null, null, layout, names);
      }
    }

    if (names.length !== requiredNames.length || names.some((n, idx) => n !== requiredNames[idx])) {
      checks.artifactSet = {
        status: "fail",
        detail: "Unexpected artifact set inside video package: [" + names.join(", ") + "]"
      };
      fail("unexpectedArtifact", checks.artifactSet.detail);
    }

    const claimBytes = files.get("claim.json");
    const signatureBytes = files.get("signature.json");
    const manifestBytes = files.get("manifest.json");
    const mediaBytes = files.get(mediaName);

    const claimParsed = parseUtf8JsonObject(claimBytes);
    if (!claimParsed) {
      checks.artifactSet = { status: "fail", detail: "claim.json is not a valid UTF-8 JSON object." };
      fail("malformedClaim", checks.artifactSet.detail);
      return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, null, null, null, layout, names);
    }
    const sigParsed = parseUtf8JsonObject(signatureBytes);
    if (!sigParsed) {
      checks.artifactSet = { status: "fail", detail: "signature.json is not a valid UTF-8 JSON object." };
      fail("malformedSignature", checks.artifactSet.detail);
      return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, claimParsed.object, null, null, layout, names);
    }
    const manifestParsed = parseUtf8JsonObject(manifestBytes);
    if (!manifestParsed) {
      checks.artifactSet = { status: "fail", detail: "manifest.json is not a valid UTF-8 JSON object." };
      fail("malformedManifest", checks.artifactSet.detail);
      return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, claimParsed.object, sigParsed.object, null, layout, names);
    }

    const claim = claimParsed.object;
    const envelope = sigParsed.object;
    const manifest = manifestParsed.object;

    for (const obj of [claim, envelope, manifest]) {
      if (typeof obj.schemaVersion !== "string") {
        checks.artifactSet = { status: "fail", detail: "JSON artifact is missing schemaVersion string." };
        fail("malformedClaim", checks.artifactSet.detail);
        return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, manifest, layout, names);
      }
      if (obj.schemaVersion !== "2.0") {
        checks.artifactSet = {
          status: "fail",
          detail: "Unsupported schemaVersion: " + obj.schemaVersion
        };
        fail("unsupportedSchemaVersion", checks.artifactSet.detail);
        return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, manifest, layout, names);
      }
    }

    if (typeof claim.audioIncluded === "boolean") {
      const hasAudioTrack = claim.audioTrack !== undefined && claim.audioTrack !== null;
      if (claim.audioIncluded !== hasAudioTrack) {
        checks.manifest = {
          status: "fail",
          detail: "audioIncluded flag conflicts with audioTrack presence."
        };
        fail("trackPolicyFailure", checks.manifest.detail);
        return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, manifest, layout, names);
      }
    }

    const envCheck = validateEnvelopeAlgorithmsAndShape(envelope);
    if (!envCheck.ok) {
      checks.artifactSet = { status: "fail", detail: envCheck.reason };
      fail(envCheck.code, envCheck.reason);
      return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, manifest, layout, names);
    }

    if (!validateVideoClaimSchemaV2(claim)) {
      checks.artifactSet = { status: "fail", detail: "claim.json failed VideoEvidenceClaimV2 schema check." };
      fail("malformedClaim", checks.artifactSet.detail);
      return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, manifest, layout, names);
    }

    if (claim.attestation) {
      checks.attestation = {
        status: "present",
        securityLevel: claim.attestation.securityLevel,
        certificateCount: claim.attestation.certificates.length,
        format: claim.attestation.format
      };
    }

    if (claim.media.fileName !== mediaName) {
      checks.artifactSet = {
        status: "fail",
        detail: "claim.media.fileName (" + claim.media.fileName + ") does not match package media (" + mediaName + ")."
      };
      fail("unexpectedArtifact", checks.artifactSet.detail);
    }

    if (!validateManifestSchemaV2(manifest)) {
      checks.manifest = { status: "fail", detail: "manifest.json failed VideoEvidencePackageManifestV2 schema check." };
      fail("malformedManifest", checks.manifest.detail);
      return buildResult("video-v2", false, primaryErrorCode, primaryErrorMessage, checks, claim, envelope, manifest, layout, names);
    }

    if (checks.artifactSet.status === "pending") {
      checks.artifactSet = {
        status: "pass",
        detail: "Strict 4-file Video V2 set verified (" + requiredNames.join(", ") + ")"
      };
    }

    const computedMediaHash = await sha256Hex(mediaBytes);
    const computedClaimHash = await sha256Hex(claimBytes);
    const computedSignatureHash = await sha256Hex(signatureBytes);

    const mediaMatches =
      claim.media.sha256 === computedMediaHash &&
      envelope.mediaHash.value === computedMediaHash;
    checks.mediaHash = {
      status: mediaMatches ? "pass" : "fail",
      expected: envelope.mediaHash.value,
      claimExpected: claim.media.sha256,
      computed: computedMediaHash,
      byteLength: mediaBytes.byteLength,
      claimedByteLength: claim.media.byteLength,
      fileName: mediaName,
      detail: mediaMatches
        ? "Video SHA-256 matches claim.json and signature.json."
        : "Video SHA-256 does not match recorded digest."
    };
    if (!mediaMatches) {
      fail("mediaHashMismatch", checks.mediaHash.detail);
    }

    const claimMatches = envelope.claimHash.value === computedClaimHash;
    checks.claimHash = {
      status: claimMatches ? "pass" : "fail",
      expected: envelope.claimHash.value,
      computed: computedClaimHash,
      byteLength: claimBytes.byteLength,
      detail: claimMatches
        ? "Raw claim.json SHA-256 matches signature.json."
        : "Raw claim.json SHA-256 does not match signature.json."
    };
    if (!claimMatches) {
      fail("claimHashMismatch", checks.claimHash.detail);
    }

    const lowerPkgId = claim.packageID.toLowerCase();
    const pkgIdsMatch =
      envelope.packageID.toLowerCase() === lowerPkgId &&
      manifest.packageID.toLowerCase() === lowerPkgId;
    if (!pkgIdsMatch) {
      checks.manifest = {
        status: "fail",
        detail: "packageID mismatch across claim.json, signature.json, and manifest.json."
      };
      fail("manifestMismatch", checks.manifest.detail);
    }

    const observedTracks = claim.audioIncluded ? ["audio", "video"] : ["video"];
    const manifestTrackSet = new Set(manifest.requiredTracks);
    const tracksMatch =
      manifestTrackSet.size === observedTracks.length &&
      observedTracks.every((t) => manifestTrackSet.has(t));
    if (!tracksMatch) {
      checks.manifest = {
        status: "fail",
        detail: "manifest.requiredTracks does not match observed tracks in claim.json."
      };
      fail("trackPolicyFailure", checks.manifest.detail);
    }

    const sigDer = decodeBase64Strict(envelope.signature.value, false);
    const pubImported = await importRawP256PublicKey(envelope.publicKey.value);

    if (!sigDer) {
      checks.signature = {
        status: "fail",
        publicKeyFingerprint: null,
        detail: "signature.value is not valid base64."
      };
      fail("malformedSignature", checks.signature.detail);
    } else if (!pubImported) {
      checks.signature = {
        status: "fail",
        publicKeyFingerprint: null,
        detail: "publicKey.value is not a valid 65-byte uncompressed P-256 X9.63 key."
      };
      fail("malformedPublicKey", checks.signature.detail);
    } else {
      let payload = null;
      let p1363Sig = null;
      try {
        payload = buildSigningPayloadV2(claim.packageID, computedMediaHash, computedClaimHash);
      } catch (payloadErr) {
        checks.signature = {
          status: "fail",
          publicKeyFingerprint: pubImported.fingerprintHex,
          detail: payloadErr.message
        };
        fail("malformedSignature", payloadErr.message);
      }

      if (payload) {
        try {
          p1363Sig = derToP1363(sigDer);
        } catch (derErr) {
          checks.signature = {
            status: "fail",
            publicKeyFingerprint: pubImported.fingerprintHex,
            payloadText: payload.text,
            detail: "Invalid ASN.1 DER X9.62 signature: " + derErr.message
          };
          fail("invalidSignature", checks.signature.detail);
        }
      }

      if (payload && p1363Sig) {
        const subtle = getWebCrypto().subtle;
        const sigValid = await subtle.verify(
          { name: "ECDSA", hash: "SHA-256" },
          pubImported.key,
          toArrayBufferSlice(p1363Sig),
          toArrayBufferSlice(payload.utf8Bytes)
        );
        checks.signature = {
          status: sigValid ? "pass" : "fail",
          publicKeyFingerprint: pubImported.fingerprintHex,
          publicKeyBase64: envelope.publicKey.value,
          payloadText: payload.text,
          detail: sigValid
            ? "ECDSA P-256 signature verified against EvidenceSigningPayloadV2."
            : "ECDSA P-256 cryptographic signature check failed."
        };
        if (!sigValid) {
          fail("invalidSignature", checks.signature.detail);
        }
      }
    }

    // Verify manifest.artifacts SHA-256 map (mediaName, claim.json, signature.json).
    const expectedManifestMap = {
      [mediaName]: computedMediaHash,
      "claim.json": computedClaimHash,
      "signature.json": computedSignatureHash
    };
    const artifactNamesSet = new Set(manifest.artifacts.map((a) => a.name));
    let manifestArtifactsMatch =
      artifactNamesSet.size === manifest.artifacts.length &&
      manifest.artifacts.length === 3;
    if (manifestArtifactsMatch) {
      for (let i = 0; i < manifest.artifacts.length; i += 1) {
        const art = manifest.artifacts[i];
        if (expectedManifestMap[art.name] !== art.sha256) {
          manifestArtifactsMatch = false;
          break;
        }
      }
    }

    if (checks.manifest.status === "pending") {
      checks.manifest = {
        status: manifestArtifactsMatch ? "pass" : "fail",
        requiredTracks: manifest.requiredTracks,
        expectedArtifacts: expectedManifestMap,
        detail: manifestArtifactsMatch
          ? "manifest.json packageID, requiredTracks, and 3-artifact SHA-256 map verified."
          : "manifest.json artifact SHA-256 map mismatch."
      };
    }
    if (!manifestArtifactsMatch) {
      checks.manifest.status = "fail";
      fail("manifestMismatch", "manifest.json artifact SHA-256 map mismatch.");
    }

    const isValid = primaryErrorCode === null;
    return buildResult(
      "video-v2",
      isValid,
      primaryErrorCode,
      primaryErrorMessage,
      checks,
      claim,
      envelope,
      manifest,
      layout,
      names,
      { fileName: mediaName, mediaType: claim.media.mediaType, bytes: mediaBytes }
    );
  }

  // -------------------- Legacy V1 Verification --------------------

  async function verifyLegacyV1(layout, movName, jsonName) {
    const files = layout.packageFiles;
    const names = Array.from(files.keys()).sort();
    const checks = {
      artifactSet: { status: "pending", detail: "" },
      mediaHash: { status: "pending", expected: null, computed: null, detail: "" },
      claimHash: {
        status: "na",
        detail: "Legacy V1 signs integrity.hash UTF-8 string directly (no separate V2 claim.json)."
      },
      signature: { status: "pending", publicKeyFingerprint: null, detail: "" },
      manifest: { status: "na", detail: "Legacy V1 sidecar format (no manifest.json)." },
      attestation: { status: "absent", securityLevel: null, certificateCount: 0, format: null }
    };

    let primaryErrorCode = null;
    let primaryErrorMessage = null;
    function fail(code, message) {
      if (!primaryErrorCode) {
        primaryErrorCode = code;
        primaryErrorMessage = message;
      }
    }

    if (
      names.length !== 2 ||
      layout.unexpectedOuterFiles.length > 0 ||
      layout.nestedPackageFiles.length > 0 ||
      layout.duplicatePackageFiles.length > 0
    ) {
      checks.artifactSet = {
        status: "fail",
        detail: "Legacy V1 requires exactly one .mov file and one .json sidecar."
      };
      fail("unexpectedArtifact", checks.artifactSet.detail);
    }

    const sidecarBytes = files.get(jsonName);
    const mediaBytes = files.get(movName);
    const sidecarParsed = parseUtf8JsonObject(sidecarBytes);
    if (!sidecarParsed || !isPlainObject(sidecarParsed.object.integrity)) {
      checks.artifactSet = {
        status: "fail",
        detail: "Sidecar JSON is missing the Legacy V1 integrity block."
      };
      fail("malformedClaim", checks.artifactSet.detail);
      return buildResult("legacy-v1", false, primaryErrorCode, primaryErrorMessage, checks, sidecarParsed ? sidecarParsed.object : null, null, null, layout, names);
    }

    const sidecar = sidecarParsed.object;
    const integrity = sidecar.integrity;
    if (
      typeof integrity.hash !== "string" ||
      !ANY_HEX64_REGEX.test(integrity.hash) ||
      typeof integrity.signature !== "string" ||
      typeof integrity.publicKey !== "string"
    ) {
      checks.artifactSet = {
        status: "fail",
        detail: "Legacy V1 integrity block must contain hash, signature, and publicKey strings."
      };
      fail("malformedSignature", checks.artifactSet.detail);
      return buildResult("legacy-v1", false, primaryErrorCode, primaryErrorMessage, checks, sidecar, null, null, layout, names);
    }

    if (checks.artifactSet.status === "pending") {
      checks.artifactSet = {
        status: "pass",
        detail: "Legacy V1 media + sidecar pair detected (" + movName + ", " + jsonName + ")."
      };
    }

    const computedMediaHash = await sha256Hex(mediaBytes);
    const hashMatches = computedMediaHash === integrity.hash.toLowerCase();
    checks.mediaHash = {
      status: hashMatches ? "pass" : "fail",
      expected: integrity.hash,
      computed: computedMediaHash,
      byteLength: mediaBytes.byteLength,
      fileName: movName,
      detail: hashMatches
        ? "Video SHA-256 matches sidecar integrity.hash."
        : "Video SHA-256 does not match sidecar integrity.hash."
    };
    if (!hashMatches) {
      fail("mediaHashMismatch", checks.mediaHash.detail);
    }

    const pubImported = await importPemOrRawP256PublicKeyV1(integrity.publicKey);
    if (!pubImported) {
      checks.signature = {
        status: "fail",
        publicKeyFingerprint: null,
        detail: "integrity.publicKey is not a valid P-256 PEM / SPKI or X9.63 public key."
      };
      fail("malformedPublicKey", checks.signature.detail);
      return buildResult("legacy-v1", false, primaryErrorCode, primaryErrorMessage, checks, sidecar, null, null, layout, names);
    }

    const sigBytes = decodeBase64Strict(integrity.signature, true);
    if (!sigBytes) {
      checks.signature = {
        status: "fail",
        publicKeyFingerprint: pubImported.fingerprintHex,
        detail: "integrity.signature is not valid base64."
      };
      fail("malformedSignature", checks.signature.detail);
      return buildResult("legacy-v1", false, primaryErrorCode, primaryErrorMessage, checks, sidecar, null, null, layout, names);
    }

    let p1363Sig;
    try {
      p1363Sig = derToP1363(sigBytes);
    } catch (derErr) {
      checks.signature = {
        status: "fail",
        publicKeyFingerprint: pubImported.fingerprintHex,
        detail: "Invalid ASN.1 DER X9.62 signature: " + derErr.message
      };
      fail("invalidSignature", checks.signature.detail);
      return buildResult("legacy-v1", false, primaryErrorCode, primaryErrorMessage, checks, sidecar, null, null, layout, names);
    }

    // Legacy V1 signs the UTF-8 string of integrity.hash (using computedMediaHash matching case if tampered,
    // so a mutated media file ALSO fails signature check against actual hash).
    const signedHashString = hashMatches ? integrity.hash : computedMediaHash;
    const payloadBytes = new TextEncoder().encode(signedHashString);

    const subtle = getWebCrypto().subtle;
    const sigValid = await subtle.verify(
      { name: "ECDSA", hash: "SHA-256" },
      pubImported.key,
      toArrayBufferSlice(p1363Sig),
      toArrayBufferSlice(payloadBytes)
    );

    checks.signature = {
      status: sigValid ? "pass" : "fail",
      publicKeyFingerprint: pubImported.fingerprintHex,
      publicKeyBase64: integrity.publicKey.trim(),
      payloadText: signedHashString,
      detail: sigValid
        ? "ECDSA P-256 signature verified over Legacy V1 integrity.hash UTF-8 string."
        : "ECDSA P-256 signature verification failed."
    };
    if (!sigValid) {
      fail("invalidSignature", checks.signature.detail);
    }

    const isValid = primaryErrorCode === null;
    return buildResult(
      "legacy-v1",
      isValid,
      primaryErrorCode,
      primaryErrorMessage,
      checks,
      sidecar,
      null,
      null,
      layout,
      names,
      { fileName: movName, mediaType: "video/quicktime", bytes: mediaBytes }
    );
  }

  function buildResult(
    format,
    valid,
    errorCode,
    errorMessage,
    checks,
    claim,
    envelope,
    manifest,
    layout,
    artifactNames,
    mediaPreview
  ) {
    return {
      valid,
      format,
      errorCode: valid ? null : errorCode,
      errorMessage: valid ? null : errorMessage,
      packageID: claim && typeof claim.packageID === "string" ? claim.packageID : null,
      artifactNames,
      hasEvidencePackagePrefix: Boolean(layout && layout.hasEvidencePackagePrefix),
      unsignedDerivatives: layout ? layout.unsignedDerivatives : [],
      checks,
      claim,
      envelope,
      manifest,
      mediaPreview: mediaPreview || null
    };
  }

  // -------------------- Top-Level Entry Points --------------------

  async function verifyFiles(rawEntries) {
    const layout = normalizeInputEntries(rawEntries);
    if (layout.errorCode) {
      return buildResult("unknown", false, layout.errorCode, layout.errorMessage, {}, null, null, null, layout, []);
    }

    const files = layout.packageFiles;
    const names = Array.from(files.keys());

    const hasV2Markers =
      files.has("claim.json") || files.has("signature.json") || files.has("manifest.json");

    if (!hasV2Markers) {
      const movFiles = names.filter((n) => n.toLowerCase().endsWith(".mov"));
      const jsonFiles = names.filter((n) => n.toLowerCase().endsWith(".json"));
      if (movFiles.length === 1 && jsonFiles.length === 1) {
        return verifyLegacyV1(layout, movFiles[0], jsonFiles[0]);
      }
    }

    // Decide Video V2 vs Photo V2:
    // Video V2 if manifest.json is present, or original.mov/original.mp4 is present,
    // or claim.json looks like a video claim (contains videoTrack or finalization).
    let isVideoV2 =
      files.has("manifest.json") ||
      files.has("original.mov") ||
      files.has("original.mp4");

    if (!isVideoV2 && files.has("claim.json")) {
      const peek = parseUtf8JsonObject(files.get("claim.json"));
      if (
        peek &&
        (peek.object.videoTrack !== undefined ||
          peek.object.finalization !== undefined ||
          (isPlainObject(peek.object.capture) && peek.object.capture.deviceTimeUTC !== undefined))
      ) {
        isVideoV2 = true;
      }
    }

    return isVideoV2 ? verifyVideoV2(layout) : verifyPhotoV2(layout);
  }

  async function verifyZipBytes(zipBytes) {
    let parsed;
    try {
      parsed = await parseZip(zipBytes);
    } catch (err) {
      return {
        valid: false,
        format: "unknown",
        errorCode: "corruptZip",
        errorMessage: err.message,
        packageID: null,
        artifactNames: [],
        hasEvidencePackagePrefix: false,
        unsignedDerivatives: [],
        checks: {},
        claim: null,
        envelope: null,
        manifest: null,
        mediaPreview: null
      };
    }
    return verifyFiles(parsed.entries);
  }

  // -------------------- Browser UI Controller (docs/verify.html) --------------------

  const UI_STRINGS = {
    ko: {
      verdictPass: "검증 통과 · 무결성 및 전자서명 일치",
      verdictFail: "검증 실패 · 패키지 무결성 불일치",
      formatPhotoV2: "Evidence V2 · 사진 패키지",
      formatVideoV2: "Evidence V2 · 영상 패키지",
      formatLegacyV1: "Legacy V1 · 사이드카 영상",
      formatUnknown: "알 수 없는 패키지 형식",
      statusPass: "PASS",
      statusFail: "FAIL",
      statusNa: "N/A",
      statusPresent: "포함됨",
      statusAbsent: "미포함",
      step1Title: "1. 패키지 파일 구성 및 스키마",
      step2Title: "2. 원본 미디어 SHA-256 해시",
      step3Title: "3. 클레임(claim.json) SHA-256 해시",
      step4Title: "4. ECDSA P-256 전자서명 (X9.62 → P1363)",
      step5Title: "5. 매니페스트 및 트랙 일치성",
      step6Title: "6. 하드웨어 키 증명 (Key Attestation)",
      attestationPresent: (level, count) =>
        `보안 등급: ${level} · X.509 인증서 체인 ${count}개 (서명 키의 하드웨어 보관 사실만 나타내며 촬영 내용의 진위와는 무관합니다)`,
      attestationAbsent:
        "포함되지 않음 (iOS Secure Enclave 패키지는 X.509 키 증명 체인을 내보내지 않습니다)",
      expectedLabel: "기록된 해시",
      computedLabel: "계산된 해시",
      pubKeyFpLabel: "공개키 SHA-256 지문",
      derivativesTitle: "서명 대상 외 읽기·보조 파생물 포함됨 (Unsigned Assist / Reading Derivatives Included)",
      derivativesDesc:
        "아래 파일은 열람 편의를 위해 ZIP에 함께 담긴 읽기용 보고서 또는 2계층 디테일 보조 클립이며, EvidencePackage/ 암호학적 서명 경계 밖의 비서명 파생물입니다.",
      derivativeTag: "비서명 파생물",
      claimSectionTitle: "관측된 클레임 메타데이터",
      metaPackageId: "패키지 ID",
      metaCaptureTime: "기기 관측 시각",
      metaFinalizedTime: "패키지 확정 시각",
      metaTimeSource: "시각 출처",
      metaDeviceClockNote: "기기가 보고한 시계 관측값",
      metaPlatformDevice: "기기 및 OS",
      metaAppVersion: "앱 버전",
      metaMediaSpec: "미디어 사양",
      metaAudioTrack: "오디오 트랙",
      metaLocation: "위치 관측값 (GPS)",
      metaNoLocation: "기록된 위치 관측값 없음",
      metaContext: "프로젝트 · 메모",
      metaNoContext: "입력된 분류/메모 없음",
      rawInspectorSummary: "서명 페이로드(EvidenceSigningPayloadV2) 및 원본 JSON 보기",
      readingStatus: "브라우저 메모리에서 로컬 해시 및 서명을 검증하는 중…",
      errorPrefix: "실패 사유 코드: ",
      audioIncludedYes: "포함",
      audioIncludedNo: "미포함 (무음 녹화)"
    },
    en: {
      verdictPass: "VERIFIED · CRYPTOGRAPHIC DIGESTS & SIGNATURE MATCH",
      verdictFail: "VERIFICATION FAILED · INTEGRITY MISMATCH",
      formatPhotoV2: "Evidence V2 · Photo Package",
      formatVideoV2: "Evidence V2 · Video Package",
      formatLegacyV1: "Legacy V1 · Video Sidecar",
      formatUnknown: "Unrecognized Package Format",
      statusPass: "PASS",
      statusFail: "FAIL",
      statusNa: "N/A",
      statusPresent: "INCLUDED",
      statusAbsent: "NOT PRESENT",
      step1Title: "1. Artifact Set & Schema Contract",
      step2Title: "2. Original Media SHA-256 Digest",
      step3Title: "3. Raw Claim (claim.json) SHA-256 Digest",
      step4Title: "4. ECDSA P-256 Signature (X9.62 DER → P1363)",
      step5Title: "5. Manifest & Track Consistency",
      step6Title: "6. Hardware Key Attestation",
      attestationPresent: (level, count) =>
        `Security level: ${level} · ${count} X.509 certificate(s) in chain (attests only signing-key hardware residency, not scene truth or legal validity)`,
      attestationAbsent:
        "Not present (iOS Secure Enclave packages do not export an X.509 key attestation chain)",
      expectedLabel: "Recorded SHA-256",
      computedLabel: "Computed SHA-256",
      pubKeyFpLabel: "Public Key SHA-256 Fingerprint",
      derivativesTitle: "Unsigned Assist / Reading Derivatives Included",
      derivativesDesc:
        "These convenience files (such as Evidence Report.pdf or 2-layer detail assist clips under assist/*) accompany the export for human review and sit outside the signed EvidencePackage/ boundary.",
      derivativeTag: "UNSIGNED DERIVATIVE",
      claimSectionTitle: "Parsed Claim Observations",
      metaPackageId: "Package ID",
      metaCaptureTime: "Observed Device Time",
      metaFinalizedTime: "Finalized At (UTC)",
      metaTimeSource: "Time Source",
      metaDeviceClockNote: "Device-reported clock observation",
      metaPlatformDevice: "Device & OS",
      metaAppVersion: "App Build",
      metaMediaSpec: "Media Specifications",
      metaAudioTrack: "Audio Track",
      metaLocation: "Observed Location (GPS)",
      metaNoLocation: "No location observation recorded",
      metaContext: "Project & Context Note",
      metaNoContext: "No user context or note attached",
      rawInspectorSummary: "Inspect Reconstructed EvidenceSigningPayloadV2 & Raw JSON",
      readingStatus: "Verifying hashes and ECDSA P-256 signature locally in browser memory…",
      errorPrefix: "Failure code: ",
      audioIncludedYes: "Included",
      audioIncludedNo: "Excluded (silent recording)"
    }
  };

  function formatBytes(byteLength) {
    if (!Number.isFinite(byteLength)) {
      return "—";
    }
    if (byteLength < 1024) {
      return byteLength + " B";
    }
    if (byteLength < 1024 * 1024) {
      return (byteLength / 1024).toFixed(1) + " KB";
    }
    return (byteLength / (1024 * 1024)).toFixed(2) + " MB";
  }

  function getCurrentLang() {
    if (typeof document !== "undefined" && document.documentElement.lang === "en") {
      return "en";
    }
    return "ko";
  }

  function makeEl(tag, className, text) {
    const el = document.createElement(tag);
    if (className) {
      el.className = className;
    }
    if (text !== undefined && text !== null) {
      el.textContent = String(text);
    }
    return el;
  }

  async function readFileSystemEntryRecursive(entry, prefix) {
    if (entry.isFile) {
      const file = await new Promise((resolve, reject) => entry.file(resolve, reject));
      const buf = await file.arrayBuffer();
      return [{ path: prefix + file.name, bytes: new Uint8Array(buf) }];
    }
    if (entry.isDirectory) {
      const reader = entry.createReader();
      const children = [];
      while (true) {
        const batch = await new Promise((resolve, reject) => reader.readEntries(resolve, reject));
        if (!batch || batch.length === 0) {
          break;
        }
        children.push(...batch);
      }
      const out = [];
      for (let i = 0; i < children.length; i += 1) {
        const sub = await readFileSystemEntryRecursive(children[i], prefix + entry.name + "/");
        out.push(...sub);
      }
      return out;
    }
    return [];
  }

  function initBrowserVerifierUI() {
    if (typeof document === "undefined") {
      return;
    }
    if (!document.body || document.body.dataset.page !== "verify") {
      return;
    }

    const dropzone = document.getElementById("verifier-dropzone");
    const fileInput = document.getElementById("verifier-file-input");
    const folderInput = document.getElementById("verifier-folder-input");
    const pickFilesBtn = document.getElementById("verifier-pick-files");
    const pickFolderBtn = document.getElementById("verifier-pick-folder");
    const statusBox = document.getElementById("verifier-status");
    const resultContainer = document.getElementById("verifier-result");
    const resetBtn = document.getElementById("verifier-reset");

    if (!dropzone || !resultContainer) {
      return;
    }

    let lastReport = null;
    let activePreviewUrl = null;

    function revokePreviewUrl() {
      if (activePreviewUrl) {
        URL.revokeObjectURL(activePreviewUrl);
        activePreviewUrl = null;
      }
    }

    function setStatus(message, isVisible) {
      if (!statusBox) {
        return;
      }
      statusBox.textContent = message || "";
      statusBox.hidden = !isVisible;
    }

    function renderCheckCard(title, checkObj, strings, extraLines) {
      const st = checkObj ? checkObj.status : "na";
      const card = makeEl("article", "check-card check-status-" + st);
      const head = makeEl("div", "check-card-head");
      head.appendChild(makeEl("h3", "check-card-title", title));

      let badgeText = strings.statusNa;
      if (st === "pass") badgeText = strings.statusPass;
      else if (st === "fail") badgeText = strings.statusFail;
      else if (st === "present") badgeText = strings.statusPresent;
      else if (st === "absent") badgeText = strings.statusAbsent;

      head.appendChild(makeEl("span", "status-pill status-pill-" + st, badgeText));
      card.appendChild(head);

      if (checkObj && checkObj.detail) {
        card.appendChild(makeEl("p", "check-card-detail", checkObj.detail));
      }

      if (Array.isArray(extraLines) && extraLines.length > 0) {
        const dl = makeEl("dl", "mono-kv-list");
        for (let i = 0; i < extraLines.length; i += 1) {
          const item = extraLines[i];
          if (!item || !item.value) continue;
          const row = makeEl("div", "mono-kv-row");
          row.appendChild(makeEl("dt", null, item.label));
          row.appendChild(makeEl("dd", null, item.value));
          dl.appendChild(row);
        }
        card.appendChild(dl);
      }

      return card;
    }

    function renderMetaItem(label, value, subnote) {
      const box = makeEl("div", "claim-meta-item");
      box.appendChild(makeEl("dt", "claim-meta-label", label));
      box.appendChild(makeEl("dd", "claim-meta-value", value || "—"));
      if (subnote) {
        box.appendChild(makeEl("span", "claim-meta-note", subnote));
      }
      return box;
    }

    function renderReport(report) {
      revokePreviewUrl();
      resultContainer.replaceChildren();
      if (!report) {
        resultContainer.hidden = true;
        if (resetBtn) resetBtn.hidden = true;
        return;
      }

      const lang = getCurrentLang();
      const s = UI_STRINGS[lang] || UI_STRINGS.ko;

      // 1. Verdict Banner
      const banner = makeEl(
        "section",
        "verdict-banner " + (report.valid ? "is-pass" : "is-fail")
      );
      const bannerTop = makeEl("div", "verdict-banner-top");
      const badgeLabel = report.valid ? "PASS" : "FAIL";
      bannerTop.appendChild(
        makeEl("span", "verdict-badge " + (report.valid ? "is-pass" : "is-fail"), badgeLabel)
      );

      let formatLabel = s.formatUnknown;
      if (report.format === "photo-v2") formatLabel = s.formatPhotoV2;
      else if (report.format === "video-v2") formatLabel = s.formatVideoV2;
      else if (report.format === "legacy-v1") formatLabel = s.formatLegacyV1;
      bannerTop.appendChild(makeEl("span", "format-chip", formatLabel));

      if (report.packageID) {
        bannerTop.appendChild(makeEl("span", "pkg-id-chip", report.packageID));
      }
      banner.appendChild(bannerTop);

      banner.appendChild(
        makeEl("h2", "verdict-heading", report.valid ? s.verdictPass : s.verdictFail)
      );

      if (!report.valid && (report.errorCode || report.errorMessage)) {
        const errLine =
          s.errorPrefix +
          (report.errorCode || "error") +
          (report.errorMessage ? " — " + report.errorMessage : "");
        banner.appendChild(makeEl("p", "verdict-error-detail", errLine));
      }
      resultContainer.appendChild(banner);

      // 2. Step-by-Step Cryptographic Checklist
      if (report.checks && Object.keys(report.checks).length > 0) {
        const grid = makeEl("section", "check-grid");
        const c = report.checks;

        grid.appendChild(
          renderCheckCard(
            s.step1Title,
            c.artifactSet,
            s,
            report.artifactNames && report.artifactNames.length > 0
              ? [{ label: "EvidencePackage", value: report.artifactNames.join(", ") }]
              : []
          )
        );

        grid.appendChild(
          renderCheckCard(s.step2Title, c.mediaHash, s, [
            c.mediaHash && c.mediaHash.fileName
              ? {
                  label: c.mediaHash.fileName,
                  value: formatBytes(c.mediaHash.byteLength)
                }
              : null,
            c.mediaHash && c.mediaHash.expected
              ? { label: s.expectedLabel, value: c.mediaHash.expected }
              : null,
            c.mediaHash && c.mediaHash.computed
              ? { label: s.computedLabel, value: c.mediaHash.computed }
              : null
          ])
        );

        grid.appendChild(
          renderCheckCard(s.step3Title, c.claimHash, s, [
            c.claimHash && c.claimHash.expected
              ? { label: s.expectedLabel, value: c.claimHash.expected }
              : null,
            c.claimHash && c.claimHash.computed
              ? { label: s.computedLabel, value: c.claimHash.computed }
              : null
          ])
        );

        grid.appendChild(
          renderCheckCard(s.step4Title, c.signature, s, [
            c.signature && c.signature.publicKeyFingerprint
              ? { label: s.pubKeyFpLabel, value: c.signature.publicKeyFingerprint }
              : null
          ])
        );

        grid.appendChild(renderCheckCard(s.step5Title, c.manifest, s, []));

        const att = c.attestation || { status: "absent" };
        const attCopy = {
          status: att.status,
          detail:
            att.status === "present"
              ? s.attestationPresent(att.securityLevel, att.certificateCount)
              : s.attestationAbsent
        };
        grid.appendChild(
          renderCheckCard(
            s.step6Title,
            attCopy,
            s,
            att.status === "present" && att.format
              ? [{ label: "Format", value: att.format }]
              : []
          )
        );

        resultContainer.appendChild(grid);
      }

      // 3. Unsigned Assist / Reading Derivatives Included
      if (report.unsignedDerivatives && report.unsignedDerivatives.length > 0) {
        const derivSection = makeEl("section", "derivatives-card");
        derivSection.appendChild(makeEl("h3", null, s.derivativesTitle));
        derivSection.appendChild(makeEl("p", "derivatives-desc", s.derivativesDesc));

        const list = makeEl("ul", "derivatives-list");
        for (let i = 0; i < report.unsignedDerivatives.length; i += 1) {
          const d = report.unsignedDerivatives[i];
          const li = makeEl("li", "derivatives-item");
          const left = makeEl("span", "derivatives-path", d.path);
          const right = makeEl("span", "derivatives-meta");
          right.appendChild(makeEl("span", "derivatives-size", formatBytes(d.byteLength)));
          right.appendChild(makeEl("span", "derivatives-pill", s.derivativeTag));
          li.appendChild(left);
          li.appendChild(right);
          list.appendChild(li);
        }
        derivSection.appendChild(list);
        resultContainer.appendChild(derivSection);
      }

      // 4. Parsed Claim Metadata & Local Media Preview
      if (report.claim) {
        const claimSection = makeEl("section", "claim-section");
        claimSection.appendChild(makeEl("h3", "claim-section-title", s.claimSectionTitle));

        if (report.mediaPreview && report.mediaPreview.bytes) {
          const blob = new Blob([toArrayBufferSlice(report.mediaPreview.bytes)], {
            type: report.mediaPreview.mediaType || "application/octet-stream"
          });
          activePreviewUrl = URL.createObjectURL(blob);
          const previewWrap = makeEl("div", "media-preview-box");
          if (
            report.mediaPreview.mediaType &&
            report.mediaPreview.mediaType.startsWith("image/")
          ) {
            const img = makeEl("img", "verified-media-preview");
            img.src = activePreviewUrl;
            img.alt = report.mediaPreview.fileName;
            previewWrap.appendChild(img);
          } else if (
            report.mediaPreview.mediaType &&
            report.mediaPreview.mediaType.startsWith("video/")
          ) {
            const video = makeEl("video", "verified-media-preview");
            video.src = activePreviewUrl;
            video.controls = true;
            video.playsInline = true;
            previewWrap.appendChild(video);
          }
          if (previewWrap.childNodes.length > 0) {
            claimSection.appendChild(previewWrap);
          }
        }

        const dl = makeEl("dl", "claim-meta-grid");
        const cl = report.claim;

        if (report.format === "photo-v2" || report.format === "video-v2") {
          dl.appendChild(renderMetaItem(s.metaPackageId, cl.packageID));

          const capTime =
            cl.capture && (cl.capture.deviceTime || cl.capture.deviceTimeUTC)
              ? cl.capture.deviceTime || cl.capture.deviceTimeUTC
              : "—";
          const capSource =
            cl.capture && cl.capture.timeSource
              ? cl.capture.timeSource + " (" + s.metaDeviceClockNote + ")"
              : s.metaDeviceClockNote;
          dl.appendChild(renderMetaItem(s.metaCaptureTime, capTime, capSource));

          if (cl.finalization && cl.finalization.completedAtUTC) {
            dl.appendChild(
              renderMetaItem(
                s.metaFinalizedTime,
                cl.finalization.completedAtUTC,
                "status: " + cl.finalization.status
              )
            );
          }

          if (cl.device) {
            dl.appendChild(
              renderMetaItem(
                s.metaPlatformDevice,
                cl.device.model + " · " + cl.device.systemVersion
              )
            );
          }

          if (cl.app) {
            dl.appendChild(
              renderMetaItem(
                s.metaAppVersion,
                cl.app.name + " " + cl.app.version + " (" + cl.app.build + ")"
              )
            );
          }

          if (report.format === "photo-v2" && cl.media) {
            dl.appendChild(
              renderMetaItem(
                s.metaMediaSpec,
                cl.media.pixelWidth + " × " + cl.media.pixelHeight + " · " + cl.media.mediaType,
                cl.media.fileName
              )
            );
          } else if (report.format === "video-v2" && cl.media && cl.videoTrack) {
            const vt = cl.videoTrack;
            const res =
              vt.width && vt.height ? vt.width + " × " + vt.height + " · " : "";
            const durSec = (vt.durationMilliseconds / 1000).toFixed(2) + " s";
            dl.appendChild(
              renderMetaItem(
                s.metaMediaSpec,
                res + vt.codec + " · " + durSec,
                cl.media.fileName + " (" + cl.media.mediaType + ", " + formatBytes(cl.media.byteLength) + ")"
              )
            );

            const audioText =
              cl.audioIncluded && cl.audioTrack
                ? s.audioIncludedYes +
                  " · " +
                  cl.audioTrack.codec +
                  (cl.audioTrack.channelCount ? " (" + cl.audioTrack.channelCount + "ch)" : "")
                : s.audioIncludedNo;
            dl.appendChild(
              renderMetaItem(
                s.metaAudioTrack,
                audioText,
                "mic: " + cl.microphoneAuthorization + " · silentPolicy: " + cl.silentRecordingDecision
              )
            );
          }

          if (cl.location) {
            const loc = cl.location;
            const coords =
              loc.lat.toFixed(6) +
              ", " +
              loc.lng.toFixed(6) +
              " (±" +
              loc.horizontalAccuracyMeters +
              " m)";
            const extras = [loc.source];
            if (typeof loc.altitudeMeters === "number") {
              extras.push("alt " + loc.altitudeMeters + " m");
            }
            if (typeof loc.headingDegrees === "number") {
              extras.push("heading " + loc.headingDegrees + "°");
            }
            if (typeof loc.speedMetersPerSecond === "number") {
              extras.push("speed " + loc.speedMetersPerSecond + " m/s");
            }
            dl.appendChild(renderMetaItem(s.metaLocation, coords, extras.join(" · ")));
          } else {
            dl.appendChild(renderMetaItem(s.metaLocation, s.metaNoLocation));
          }

          if (
            cl.context &&
            (cl.context.organizationName ||
              cl.context.projectName ||
              cl.context.projectID ||
              cl.context.note)
          ) {
            const parts = [];
            if (cl.context.organizationName) parts.push(cl.context.organizationName);
            if (cl.context.projectName) parts.push(cl.context.projectName);
            if (cl.context.projectID) parts.push("#" + cl.context.projectID);
            const titleLine = parts.length > 0 ? parts.join(" · ") : cl.context.note;
            const noteLine = parts.length > 0 ? cl.context.note : null;
            dl.appendChild(renderMetaItem(s.metaContext, titleLine, noteLine));
          } else {
            dl.appendChild(renderMetaItem(s.metaContext, s.metaNoContext));
          }
        } else {
          // Legacy V1 metadata preview
          dl.appendChild(
            renderMetaItem(
              s.metaMediaSpec,
              report.mediaPreview ? report.mediaPreview.fileName : "Legacy V1 .mov",
              report.mediaPreview ? formatBytes(report.mediaPreview.bytes.byteLength) : ""
            )
          );
          if (cl.recordedAt || cl.capturedAt || cl.createdAt || cl.timestamp) {
            dl.appendChild(
              renderMetaItem(
                s.metaCaptureTime,
                String(cl.recordedAt || cl.capturedAt || cl.createdAt || cl.timestamp),
                s.metaDeviceClockNote
              )
            );
          }
          if (cl.deviceModel || cl.device) {
            dl.appendChild(
              renderMetaItem(
                s.metaPlatformDevice,
                typeof cl.device === "string"
                  ? cl.device
                  : JSON.stringify(cl.deviceModel || cl.device)
              )
            );
          }
        }

        claimSection.appendChild(dl);

        // Collapsible raw signing payload & JSON inspector
        const details = makeEl("details", "raw-inspector");
        details.appendChild(makeEl("summary", null, s.rawInspectorSummary));
        const rawBody = makeEl("div", "raw-inspector-body");

        if (report.checks && report.checks.signature && report.checks.signature.payloadText) {
          rawBody.appendChild(makeEl("h4", null, "Signing Payload (UTF-8)"));
          rawBody.appendChild(makeEl("pre", null, report.checks.signature.payloadText));
        }
        rawBody.appendChild(makeEl("h4", null, "Claim / Sidecar JSON"));
        rawBody.appendChild(makeEl("pre", null, JSON.stringify(report.claim, null, 2)));

        if (report.envelope) {
          rawBody.appendChild(makeEl("h4", null, "signature.json"));
          rawBody.appendChild(makeEl("pre", null, JSON.stringify(report.envelope, null, 2)));
        }
        if (report.manifest) {
          rawBody.appendChild(makeEl("h4", null, "manifest.json"));
          rawBody.appendChild(makeEl("pre", null, JSON.stringify(report.manifest, null, 2)));
        }

        details.appendChild(rawBody);
        claimSection.appendChild(details);
        resultContainer.appendChild(claimSection);
      }

      resultContainer.hidden = false;
      if (resetBtn) {
        resetBtn.hidden = false;
      }
    }

    async function handleFileList(fileList) {
      const files = Array.from(fileList || []);
      if (files.length === 0) {
        return;
      }
      const lang = getCurrentLang();
      const s = UI_STRINGS[lang] || UI_STRINGS.ko;
      setStatus(s.readingStatus, true);

      try {
        let report;
        if (files.length === 1 && files[0].name.toLowerCase().endsWith(".zip")) {
          const buf = await files[0].arrayBuffer();
          report = await verifyZipBytes(new Uint8Array(buf));
        } else {
          const entries = [];
          for (let i = 0; i < files.length; i += 1) {
            const f = files[i];
            const relPath =
              f.webkitRelativePath && f.webkitRelativePath.length > 0
                ? f.webkitRelativePath
                : f.name;
            const buf = await f.arrayBuffer();
            entries.push({ path: relPath, bytes: new Uint8Array(buf) });
          }
          report = await verifyFiles(entries);
        }
        lastReport = report;
        renderReport(report);
      } catch (err) {
        lastReport = {
          valid: false,
          format: "unknown",
          errorCode: "unexpectedError",
          errorMessage: err && err.message ? err.message : String(err),
          checks: {}
        };
        renderReport(lastReport);
      } finally {
        setStatus("", false);
      }
    }

    if (pickFilesBtn && fileInput) {
      pickFilesBtn.addEventListener("click", () => {
        fileInput.value = "";
        fileInput.click();
      });
      fileInput.addEventListener("change", () => handleFileList(fileInput.files));
    }

    if (pickFolderBtn && folderInput) {
      pickFolderBtn.addEventListener("click", () => {
        folderInput.value = "";
        folderInput.click();
      });
      folderInput.addEventListener("change", () => handleFileList(folderInput.files));
    }

    if (resetBtn) {
      resetBtn.addEventListener("click", () => {
        lastReport = null;
        renderReport(null);
      });
    }

    dropzone.addEventListener("dragover", (event) => {
      event.preventDefault();
      dropzone.classList.add("is-dragover");
    });

    dropzone.addEventListener("dragleave", () => {
      dropzone.classList.remove("is-dragover");
    });

    dropzone.addEventListener("drop", async (event) => {
      event.preventDefault();
      dropzone.classList.remove("is-dragover");

      const dt = event.dataTransfer;
      if (!dt) {
        return;
      }

      const items = dt.items ? Array.from(dt.items) : [];
      const fsEntries = items
        .map((item) => (typeof item.webkitGetAsEntry === "function" ? item.webkitGetAsEntry() : null))
        .filter(Boolean);

      const hasDirectory = fsEntries.some((entry) => entry.isDirectory);
      if (hasDirectory) {
        const lang = getCurrentLang();
        const s = UI_STRINGS[lang] || UI_STRINGS.ko;
        setStatus(s.readingStatus, true);
        try {
          const allEntries = [];
          for (let i = 0; i < fsEntries.length; i += 1) {
            const sub = await readFileSystemEntryRecursive(fsEntries[i], "");
            allEntries.push(...sub);
          }
          lastReport = await verifyFiles(allEntries);
          renderReport(lastReport);
        } catch (err) {
          lastReport = {
            valid: false,
            format: "unknown",
            errorCode: "unexpectedError",
            errorMessage: err && err.message ? err.message : String(err),
            checks: {}
          };
          renderReport(lastReport);
        } finally {
          setStatus("", false);
        }
        return;
      }

      await handleFileList(dt.files);
    });

    window.addEventListener("provika:langchange", () => {
      if (lastReport) {
        renderReport(lastReport);
      }
    });
  }

  if (typeof document !== "undefined") {
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", initBrowserVerifierUI);
    } else {
      initBrowserVerifierUI();
    }
  }

  return {
    sha256Hex,
    decodeBase64Strict,
    derToP1363,
    buildSigningPayloadV2,
    parseZip,
    verifyFiles,
    verifyZipBytes
  };
});
