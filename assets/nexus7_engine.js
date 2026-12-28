(function () {
'use strict';
var __root = globalThis;
  var __mod0 = (function () {
  (function () {
    var _g = typeof globalThis !== 'undefined'
      ? globalThis
      : (typeof window !== 'undefined' ? window : self);
    if (typeof Math.trunc !== 'function') {
      Math.trunc = function (x) { return x < 0 ? Math.ceil(x) : Math.floor(x); };
    }
    if (typeof Math.hypot !== 'function') {
      Math.hypot = function (a, b) { return Math.sqrt(a * a + b * b); };
    }
    if (typeof Math.imul !== 'function') {
      Math.imul = function (a, b) {
        var ah = (a >>> 16) & 0xFFFF;
        var al = a & 0xFFFF;
        var bh = (b >>> 16) & 0xFFFF;
        var bl = b & 0xFFFF;
        return ((al * bl) + (((ah * bl + al * bh) << 16) >>> 0)) | 0;
      };
    }
    var ctors = [
      typeof Uint8Array !== 'undefined' ? Uint8Array : null,
      typeof Uint16Array !== 'undefined' ? Uint16Array : null,
      typeof Uint32Array !== 'undefined' ? Uint32Array : null,
      typeof Int8Array !== 'undefined' ? Int8Array : null,
      typeof Int16Array !== 'undefined' ? Int16Array : null,
      typeof Int32Array !== 'undefined' ? Int32Array : null,
      typeof Float32Array !== 'undefined' ? Float32Array : null,
    ];
    function polyFill(val, start, end) {
      var len = this.length;
      var s = start === undefined ? 0 : (start < 0 ? Math.max(len + start, 0) : Math.min(start, len));
      var e = end === undefined ? len : (end < 0 ? Math.max(len + end, 0) : Math.min(end, len));
      for (var i = s; i < e; i++) this[i] = val;
      return this;
    }
    for (var i = 0; i < ctors.length; i++) {
      if (ctors[i] && typeof ctors[i].prototype.fill !== 'function') {
        ctors[i].prototype.fill = polyFill;
      }
    }
    if (typeof _g.Promise !== 'function') {
      var MiniPromise = function (executor) {
        var self = this;
        self._state = 0; // 0=pending, 1=fulfilled, 2=rejected
        self._val = undefined;
        self._cbs = [];
        function settle(st, v) {
          if (self._state !== 0) return;
          if (st === 1 && v && (typeof v === 'object' || typeof v === 'function') && typeof v.then === 'function') {
            v.then(function (r) { settle(1, r); }, function (e) { settle(2, e); });
            return;
          }
          self._state = st;
          self._val = v;
          var list = self._cbs;
          self._cbs = [];
          for (var j = 0; j < list.length; j++) handle(list[j]);
        }
        function handle(cb) {
          if (self._state === 0) {
            self._cbs.push(cb);
            return;
          }
          var fn = self._state === 1 ? cb.ok : cb.err;
          if (typeof fn !== 'function') {
            if (self._state === 1) cb.res(self._val);
            else cb.rej(self._val);
            return;
          }
          try { cb.res(fn(self._val)); } catch (ex) { cb.rej(ex); }
        }
        self._handle = handle;
        try {
          executor(function (v) { settle(1, v); }, function (e) { settle(2, e); });
        } catch (ex) {
          settle(2, ex);
        }
      };
      MiniPromise.prototype.then = function (onOk, onErr) {
        var self = this;
        return new MiniPromise(function (res, rej) {
          self._handle({ ok: onOk, err: onErr, res: res, rej: rej });
        });
      };
      MiniPromise.prototype['catch'] = function (onErr) {
        return this.then(null, onErr);
      };
      MiniPromise.resolve = function (v) {
        return v instanceof MiniPromise ? v : new MiniPromise(function (res) { res(v); });
      };
      MiniPromise.reject = function (e) {
        return new MiniPromise(function (_, rej) { rej(e); });
      };
      MiniPromise.all = function (arr) {
        return new MiniPromise(function (res, rej) {
          var out = new Array(arr.length);
          var rem = arr.length;
          if (rem === 0) { res(out); return; }
          for (var k = 0; k < arr.length; k++) {
            (function (idx) {
              MiniPromise.resolve(arr[idx]).then(function (v) {
                out[idx] = v;
                if (--rem === 0) res(out);
              }, rej);
            })(k);
          }
        });
      };
      _g.Promise = MiniPromise;
    }
  })();
  var SIN_PERIOD = 2048;
  var SIN_MASK = SIN_PERIOD - 1;
  var SIN_TABLE_LEN = 2560; // 2048 + 512 so cos(x) = sin[x + 512]
  var SIN_LUT = new Int16Array(SIN_TABLE_LEN);
  function initFixedLut(bytes) {
    if (bytes.byteLength !== SIN_TABLE_LEN * 2) {
      throw new Error('sin_lut.bin must be ' + (SIN_TABLE_LEN * 2) + ' bytes, got ' + bytes.byteLength);
    }
    var view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    var lut = new Int16Array(SIN_TABLE_LEN);
    for (var i = 0; i < SIN_TABLE_LEN; i++) {
      lut[i] = view.getInt16(i * 2, true);
    }
    SIN_LUT = lut;
  }
  function sinQ8(angle) {
    return SIN_LUT[angle & SIN_MASK];
  }
  function cosQ8(angle) {
    return SIN_LUT[(angle & SIN_MASK) + 512];
  }
  var IS_BIG_ENDIAN =
    (new Uint8Array(new Uint32Array([0x01020304]).buffer))[0] === 0x01;
  function packAbgr(r, g, b) {
    if (IS_BIG_ENDIAN) {
      return (((r & 0xFF) << 24) | ((g & 0xFF) << 16) | ((b & 0xFF) << 8) | 0xFF) >>> 0;
    }
    return (0xFF000000 | ((b & 0xFF) << 16) | ((g & 0xFF) << 8) | (r & 0xFF)) >>> 0;
  }
  function xrgbToAbgr(xrgb) {
    if (IS_BIG_ENDIAN) {
      return (((xrgb & 0x00FFFFFF) << 8) | 0xFF) >>> 0;
    }
    return (
      0xFF000000 |
      ((xrgb & 0xFF) << 16) |
      (xrgb & 0x0000FF00) |
      ((xrgb >>> 16) & 0xFF)
    ) >>> 0;
  }
  function abgrR(c) { return IS_BIG_ENDIAN ? ((c >>> 24) & 0xFF) : (c & 0xFF); }
  function abgrG(c) { return IS_BIG_ENDIAN ? ((c >>> 16) & 0xFF) : ((c >>> 8) & 0xFF); }
  function abgrB(c) { return IS_BIG_ENDIAN ? ((c >>> 8) & 0xFF) : ((c >>> 16) & 0xFF); }
  function divTrunc(a, b) {
    return (a / b) | 0;
  }
  function clamp(v, lo, hi) {
    return v < lo ? lo : (v > hi ? hi : v);
  }
  function isqrt(v) {
    if (v <= 0) return 0;
    return Math.floor(Math.sqrt(v)) | 0;
  }
  function readU16LE(bytes, off) {
    return bytes[off] | (bytes[off + 1] << 8);
  }
  function readI16LE(bytes, off) {
    var v = bytes[off] | (bytes[off + 1] << 8);
    return v & 0x8000 ? v - 0x10000 : v;
  }
  function readU32LE(bytes, off) {
    return (
      bytes[off] |
      (bytes[off + 1] << 8) |
      (bytes[off + 2] << 16) |
      (bytes[off + 3] << 24)
    ) >>> 0;
  }
  function readI32LE(bytes, off) {
    return (
      bytes[off] |
      (bytes[off + 1] << 8) |
      (bytes[off + 2] << 16) |
      (bytes[off + 3] << 24)
    ) | 0;
  }
  function readU16BE(bytes, off) {
    return (bytes[off] << 8) | bytes[off + 1];
  }
  function readI16BE(bytes, off) {
    var v = (bytes[off] << 8) | bytes[off + 1];
    return v & 0x8000 ? v - 0x10000 : v;
  }
  function readU32BE(bytes, off) {
    return (
      (bytes[off] << 24) |
      (bytes[off + 1] << 16) |
      (bytes[off + 2] << 8) |
      bytes[off + 3]
    ) >>> 0;
  }
  function readAbgrPalette(bytes, count, byteOffset) {
    if (byteOffset === undefined) byteOffset = 0;
    var pal = new Uint32Array(count);
    for (var i = 0; i < count; i++) {
      pal[i] = xrgbToAbgr(readU32LE(bytes, byteOffset + i * 4));
    }
    return pal;
  }
    return { SIN_PERIOD: SIN_PERIOD, SIN_MASK: SIN_MASK, SIN_TABLE_LEN: SIN_TABLE_LEN, SIN_LUT: SIN_LUT, initFixedLut: initFixedLut, sinQ8: sinQ8, cosQ8: cosQ8, IS_BIG_ENDIAN: IS_BIG_ENDIAN, packAbgr: packAbgr, xrgbToAbgr: xrgbToAbgr, abgrR: abgrR, abgrG: abgrG, abgrB: abgrB, divTrunc: divTrunc, clamp: clamp, isqrt: isqrt, readU16LE: readU16LE, readI16LE: readI16LE, readU32LE: readU32LE, readI32LE: readI32LE, readU16BE: readU16BE, readI16BE: readI16BE, readU32BE: readU32BE, readAbgrPalette: readAbgrPalette };
  })();
  var SIN_PERIOD = __mod0.SIN_PERIOD, SIN_MASK = __mod0.SIN_MASK, SIN_TABLE_LEN = __mod0.SIN_TABLE_LEN, SIN_LUT = __mod0.SIN_LUT, initFixedLut = __mod0.initFixedLut, sinQ8 = __mod0.sinQ8, cosQ8 = __mod0.cosQ8, IS_BIG_ENDIAN = __mod0.IS_BIG_ENDIAN, packAbgr = __mod0.packAbgr, xrgbToAbgr = __mod0.xrgbToAbgr, abgrR = __mod0.abgrR, abgrG = __mod0.abgrG, abgrB = __mod0.abgrB, divTrunc = __mod0.divTrunc, clamp = __mod0.clamp, isqrt = __mod0.isqrt, readU16LE = __mod0.readU16LE, readI16LE = __mod0.readI16LE, readU32LE = __mod0.readU32LE, readI32LE = __mod0.readI32LE, readU16BE = __mod0.readU16BE, readI16BE = __mod0.readI16BE, readU32BE = __mod0.readU32BE, readAbgrPalette = __mod0.readAbgrPalette;
  var __mod1 = (function () {
  var SRC_W = 320;
  var SRC_H = 256;
  var B64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var B64_LUT = new Uint8Array(128);
  for (var i = 0; i < B64_CHARS.length; i++) {
    B64_LUT[B64_CHARS.charCodeAt(i)] = i;
  }
  function decodeBase64(str) {
    var len = str.length;
    var pad = 0;
    if (len > 0 && str.charCodeAt(len - 1) === 61) pad++;
    if (len > 1 && str.charCodeAt(len - 2) === 61) pad++;
    var out = new Uint8Array(((len * 3) >>> 2) - pad);
    var oi = 0;
    for (var i = 0; i < len; i += 4) {
      var c0 = B64_LUT[str.charCodeAt(i) & 127];
      var c1 = B64_LUT[str.charCodeAt(i + 1) & 127];
      var c2 = B64_LUT[str.charCodeAt(i + 2) & 127];
      var c3 = B64_LUT[str.charCodeAt(i + 3) & 127];
      var v = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
      out[oi++] = (v >>> 16) & 0xFF;
      if (oi < out.length) out[oi++] = (v >>> 8) & 0xFF;
      if (oi < out.length) out[oi++] = v & 0xFF;
    }
    return out;
  }
  var PART04_WINGS_B64 = (
    'qqqqqqqqqqqqqqqqqqqqqqrq////qur///+qqqqqqqqqqqqqqqqqqqqqqur///+r+v///6qqqqqqqqqqqqqqqqqqqqqq6v//' +
    '//r/////qqqqqqqqqqqqqqqqqqqqqqqq/v//6v////+qqqqqqqqqqqqqqqqqqqqqqqr+/7+q/////6qqqqqqqqqqqqqqqqqq' +
    'qqqqqv7/r6r+////qqqqqqqqqqqqqqqqqqqqqqqq/v+/qv////+qqqqqqqqqqqqqqqqqqqqqqqr6//+q/////6qqqqqqqqqq' +
    'qqqqqqqqqqqqqv7/////////qqqqqqqqqqqqqqqqqqqqqqqq/v////////+qqqqqqqqqqqqqqqqqqqqqqqr//////////6qq' +
    'qqqqqqqqqqqqqqqqqqqqqv//////////qqqqqqqqqqqqqqqqqqqqqqqq//////////+qqqqqqqqqqqqqqqqqqqqqqqr/////' +
    '///q/6qqqqqqqqqqqqqqqqqqqqqqqv7//////+r/qqqqqqqqqqqqqqqqqqqqqr7q//////+/qv+qqqqqqqqqqqqqqqqqqqqq' +
    'qvr//+///6+q/qqqqqqqqqqqqqqqqqqqqqqq/v//////q6r6qqqqqqqqqqqqqqqqqqqqqqr//////6+quqqqqqqqqqqqqqqq' +
    'qqqqqqqqqv//////qqr+qqqqqqqqqqqqqqqqqqqqqqqq//////+qqrqqqqqqqqqqqqqqqqqqqqqqqqr//////6qqqqqqqqqq' +
    'qqqqqqqqqqqqqqqvqv7/////v6qqqqqqqqqqqqqqqqqqqqqq6r+q/v////+/qqqqqqqqqqqqqqqqqqqqqqr6/6r+/////7+q' +
    'qqqqqqqqqqqqqqqqqqqqqvr/q///////r6qqqqqqqqqqqqqqqqqqqqqq/v+r//////+qqqqqqqqqqqqqqqqqqqqqqqr6/+r/' +
    '/////6qqqqqqqqqqqqqqqqqqqqqqqur/6v//////qqqqqqqqqqqqqqqqqqqqqqqqqr+q//////+vqqqqqqqqqqqqqqqq6qqq' +
    'qqqq6v//////+v+qqqqqqqqqqqqqqqqqqqqqvqr/67/6/7/+/6qq6qqqqqqqqqqqqqqqqqr/6v+qv/r/v/7/qqqqqqqqqqqq' +
    'qqqqqqqqqv/q/6r/+v+//v+qqqqqqqqqqqqqqqqqqrqq/+r/6v/////6/6qqqqqqqqqqqrqqqqqqqqq/6v/q//////q/qqqq' +
    'qqqqqqqqqqqqqqqqqv/6//////+qqq+qqqqqqqqqqqqqqqqqqqqq/////////6qqqqqqqqqqqqqqqqqqqqqqqqr/////////' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqv////////+rqqqqqqqqqqqqqqqqqqqqqqqq/////////6uqqqqqqqqqqqqqqqqqqqrqr6r/' +
    '////////q6qqqqqqqqqqqqqqqqqqqlq16v////////+qqqqqqqqqqqqqqqqqqqqqVtV6/////7+q/6qqqqqqqqqqqqqqqqqq' +
    'qqpW1Vr/////q6r+qqqqqqqqqqqqqqqqqqqqql6VWv/////rv/6qqqqqqqqqqqqqqqqqqqq+WrVX//////7//6uqqqqqqqqq' +
    'qqqqqqqqqtXq71X///+//v//r6qqqqqqqqqqqqqqqqpqVanqV7/q/7/+//+vqqqqqqqqqqqqqqqqqnpVqapXv+r/r/7//6+q' +
    'qqqqqqqqqqqqqqqqalWpele/6v+r/v//q6qqqqqqqqqqqqqqqqrqVa1eq//q/6v///+rqqqqqqqqqqqqqqqqqqpXtVep////' +
    'qv///6qqqqqqqqqqqqqqqqqqqnpVVa3/6r+q/v+/qqqqqqqqqqqqqqqqqqqqqlVVtb+vqqr+/6+qqqqqqqqqqqqqqqqqqqqq' +
    'VVVVr7+qqvr/q6qqqqqqqqqqqqqqqqqqqmpVVVWqv6qq6r+qqqqqqqqqr6qqqqqqqqqqWlVVVaqvqqqqqqqqqqqqqqq1qqqq' +
    'qqqqqqpXVVVVqqqqqqqq6qqqqqqqqtWqqqqqqqqqqlZVVVWqqqqqqqr+qqqqqqqq1aqqqqqqqqqqVlVVVaqqqqqqqv6rqqqq' +
    'qqrVqqqqqqqqqqpWVVVVqqqqqqqq6qqqqqqqqrWqqqqqqqqqqlp9VVWqqqqqqqqqqqqqqqqqquqqqqqqqqqqWulVVaqqqqqq' +
    'qqqqqqqqqqqqWquqqqqqqqpaqVVVqqqqqqqqqqqqqqqqqqpeqaqqqqqqql+r9VeqqqqqqqqqqqqqqqqqrV6rqqqqqqrqVfqr' +
    'VqqqqqqqqqqqqqqqqqrVeqqqqqqqqmpVWv1XqqqqqqqqqqqqqqqqqlWrqqqqqqqqalVaVVWqqqqqqqqqqqqqqqqqVamqqqqq' +
    'qqqqlV5VVaqqqqqqqqqqqqqqqqpVq6qqqqqqqqquV1VVqqqqqqqqqqqqqqqqqlWtqqqqqqqqqqpVVVWqqqqqqqqqqqqqqqqq' +
    'VaWqqqqq6qvq91VVVaqqqqqqqqqqqqqqqqpVtaqvqqpaqV5VVVVVqqqqqqqqqqqqqqqqqlVV65Wqq1qtVlVVVVWqqqqqqqqq' +
    'qqqqqqquVVVtlaqqWpVWVVVVraqqqqqqqqqqqqqqqqpVVVWVqqpaVVVVVVWtqqqqqqqqqqqqqqqqqlVVVb2qqnpVVVVVVe2q' +
    'qqqqqqqqqqqqqqqqVVVVq6q//lVVVdVXVaqqqqqqqqqqqqqqqqpeVVVVVVVVVVVVrV5VqqqqqqqqqqqqqqqqqmpVVVVVVVVV' +
    '1deqeq2qqqqqqqqqqqqqqqqqqn9VVVVVVVXVt3rlq6qqqqqqqqqqqqqqqqqqelVVVVVVVVW1VpWqqqqqqqqqqqqqqqqqqqrq' +
    'VVVVVVVVVbVWlaqqqqqqqqqqqqqqqqqqqqpXVVVVVVVVtVaVqqqqqqqqqqqqqqqq/qqqql5VVVVVVVWVXrWqqqqqqqqqqqqq' +
    'qqrXqqqqXlVVVVVVVdVapaqqqqqqqqqqqqqq6lWrqqpeVVVVVXtVVav+qqqqqqqqqqqqqqpqVa2q/ldVVVVV6tfVquqqqrqq' +
    'qqqqqqqqqmpVrapXVbVVVVWqqq+qqqq66q+qqqqqqqqqalXt6lVVrVZVVaqqqqqqqv7qtaqqqqqqqqqqV3vqVVWrV/VVq6qq' +
    'qqqq/qq+qqqqqqqqqqq6eqpXVatVrVatqqqqqqr6qqqqqqqqqqqqqqp6qlet6lWperWqqqqqqnqrqqqqqqqqqqqqqmqqXqt6' +
    '1arqlaqqqqqqXqmnqq6qqqqqqqqqaqqqql7Vqqq3uqqqqqpX/bWqvqqqqqqqqqrqqqqqXlWqqqq6qqqqqlVV1areqqqqqqqq' +
    'qqqqqqpeVaqqqr6qqqqqVVVVr96qqqqqqqrqq6qqqnrVqqqqqqqqr6pVVVX1laqqqqqqqnqlqqqqarWqqqqqqqqqqlVXVVXV' +
    'qqqqqqqqXrWqqqqqqqqqqqqqqqqqtV5VVdW/qqqq+qpWVaqqqqqqqqqqqqqqqqql/lVVVdWqqqp6q1dVqqqqqqqqqqqqqqqq' +
    'qqWqX1VVtaqqqlqpV1Wqqqqqqqqqqqqqqqqqtap6VVWlqqqqeqtXVaqqqqqqqqqqqqqqqqq1+u9VfaWqqqqqqlZVqqqqqqqq' +
    'qqqqqqqqqq1W9VV9paqq6quqV1Wqqqq6qqqqqqqqqqqqq1e1X1W1qqp6rapVVaqqqrqqqqqqqqqqqqqrVbVeVfXqqnq16lVV' +
    'qqqquqqqqqqqqqqqqqpVtV5VVV+rXtV6VVWqqqqqqqqqqqqqqqqqqle1XlVVVf1XlV5VVaqqqqqqqqqqqqqqqqqqVq1eVVVV' +
    'VVXVXtVXqqqqqqqqqqqqqqqqqqr+q15VVVVVVdVXvV6qqqqqqqqqqqqqqqqqqqqqXlVVVVXVV1Wreqqqqqqqqqqqqqqqqqqq' +
    'qqpXVVVVVa1e1arqqqqqqqquqqqqqqqqqqqqalXVelVVrerXqqqqqqqqqqeqqqqqqqqqqqpqVbXqVVWtql+qqqqqqqqqrqqq' +
    'qqqqqqqqqqpXtapXVfWq/qqqqqqqqqqqqqqqqqqqqqqqqle1qldVVauqqqqqqqqqqqqqqqqqqqqqqqqqXtXqVfVfq6qq6qqq' +
    'qqqqqqqqqqqqqqqqqqp6VX9VrfqqqqpqqqqqqqqqqqqqqqqqqqqqqupVVVWt+qqqquqqqqqqqqqqqqqqqqqqqqqqqldVVa1e' +
    'vfqqqqqqqqqqqqqqqqqqqqqqqqqq/lVVrVdVX7WqqqqqqqqqqqqqqqqqqqqqqqrqVVX9V1VV1aqqqqqqqqqqqqqqqqqqqqqq' +
    '6qpWVVVV9VeVqqqqqqqqqqqqqr6qqqqqqqp6q17Vf3+1X7Wqqqqqqqqqqqrq/6uqqqqqquqpXrXqfrV6taqqqqqqqqqqqvr/' +
    'q6qqqqqqqqtepape1V61qqqqqqqqqqqq+v+rqqqqqqqqql6tqldVX7Wqqqqqqqqqqur7/6uqqqqqqqqqV6WqV1Vftaqqqqqq' +
    'qqqq+v//q6qqqqqqqvpVlepXVXtVq6qqqqqqqqr67//rq6qqqqqqelXV+1dV61Wtqqqqqqqqqvrvr/6v/qqqqqp6VVWtXtWq' +
    'VaWqqqqqqqqq6v+v/r//qqqqqnrVf616tapVpaqqqqqqqqqq/7/+v/+qqqqqarXqr6q/qletqqqqqqqqqur///6//qqqqqrq' +
    'paqvqr/6X62qqqqqqqqq6v//66+6qqqqquqtqv7q1V71qqqqqqqqqv/r//+rr6qqqqqqqquqXutVX7Wqqqqqqqrq/////6u/' +
    'qqqqqqqqqqpe7dVX1aqqqqqqqvr/////6///qqqqqqqqqlf9/VfVqqqqqqqq+v/////q//+qqqqqqqqqVlX9V5Wqqqqqqqr6' +
    '/7//v+r//6qqqqqqqqpedVVVtaqqqqqqqur/r/6//v//qqqqqqqqqvqvX/2rqqqqqqqq6v+vqvr///+qqqqqqqqqqqp6taqq' +
    'qqqqqqqq/qqq/v///6qqqqqqqqqqrl61qqqqqqqqqqqqqqr/////qqqqqqqqqqq1XrWqqqqqqqqqqqqq6v////+qqqqqqqqq' +
    '6rV6taqqqqqqqqqq6qr6/////6qqqqqqqqqqr/qvqqqqqqqqqqqqqvr/////qqqqqqqqqqqqqqqqqqqqqqqqqqqq+v////+q' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqq+v///6qqqqqqqqqqqqqqqqqqqqqqqqqqqqr6////qqqqqqqqqqqqqqqqqqqqqqqqqqqu' +
    '6v////+qqqqqqqqqqqqqqqqqqqqqqqqqqrr6/////6qqqqqqqqqqqqqqqqqqqqqqqqqqqv//////qqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqq//////+qqqqqqqqqqqqqqqqqqqqqqqqqqqr//////6qqqqqqqqqqqqqqqqqqqqqqqqqqqv7/////qqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqq//////+qqqqqqqqqqqqqqqqqqqqqqqqqqqr//////qqqqqqqqqqqqqqqqqqqqqqqqqqq6v////+qqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqr6////v6qqqqqqqqqqqqqqqqqqqqqqqqqqqv7///+vqqqqqqqqqqqqqqqqqqqqqqqqqqqq/v+v' +
    '/6+qqqqqqqqqqqqqqqqqqqqqqqqqqq7//+//r6qqqqqqqqqqqqqqqqqqqqqqqqqq////6v+vqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qur////q/6+qqqqqqqqqqqqqqqqqqqqqqqqq6v///+r/r6qqqqqqqqqqqqqqqqqqqqqqqqr6////7/+qqqqqqqqqqqqqqqqq' +
    'qqqrqqqqqv7///+vr6qqqqqqqqqqqqqqqqqqqquvqqqq+u////+rqqqqqqqqqqqqqqqqqqqqq6+qqqr6////v6qqqqqqqqqq' +
    'qqqqqqqqqqqvq6qqqvr///+vqqqqqqqqqqqqqqqqqqqqqv+qqqqq+v///6+qqqqqqqqqqqqqqqqqqqqq/6/qv6r6////r6qq' +
    'qqqqqqqqqqqqqqqqqqr/v/r/qv7///+/qqqqqvqqqqqqqqqqqqqqqv///v+r/////7+qqqqq/6uqqqqqqqqqqqqq///+////' +
    '////r6qqqq7/q6qqqqqqqqqqqqr///+v/v///7+qqqqq//+rqqqqqqqqqqqqqv///6v/////r6qqqqr//6uqqqqqqqqqqqqq' +
    '////7/////+vqqqqqv//q6qqqqqqqqqqqqr//////////7+qqqqq/6uqqqqqqqqqqqqqqv//////////v6qqqqr//6qqqqqq' +
    'qqqqqqqq////////////qqqqqv//qqqqqqqqqqqqqqr//////////6uqqqqq//+rqqqqqqqqqqqqqv/////6////r6qqqqr/' +
    '/6+qqqqqqqqqqqqq////v+r///+rqqqqqv//r6qqqqqqqqqqqqr///+v6v/v/6qqqqqq//+vqqqqqqqqqqqqqv///6uq/r6+' +
    'qqqqqqr//6uqqqqqqqqqqqqq////q6r+/6qqqqqqqv/7qqqqqr6qqqqqqqqv/v+6/r//qqqqqqqq//qqqqrq/6qqqqqqqqr6' +
    '///////+q6qqqqqq+qqqqur/qqqqqqqqqqr/6/////6vqqqqqqv+q6qq6v+rqqqqqqqqqv/v//+v/q+qqqqqq/6rqqrq/6uq' +
    'qqqqqqrq/+///6v6q6qqqqr//6+qqqr/qqqqqqqqqur/7///q6qqqqqqqv//r6qqr/6rqqqqqqqqqv/v//+rqqqqqqqq////' +
    'v+7//7+qqqqqqqqq/uv///6qqqqqqqr//////////6qqqqqqquqqqv+//quqqqqqqv//////////q6qqqqqq6quq+q/++6+q' +
    'qqqq//////////+rqqqqqqqqqqqqqvr+v6qqqqr//////////6+qqqqqqqqqqqqqqv6/qqqqqv//////////r6qqqqqqqqqq' +
    'qqqq/r+qqqqq//////////+vqqqqqqqqqqqqqqr6r6qqqqr//////////6+qqqqqqqqqqqqrqqqqqqqqqv///////////6uq' +
    'qqqqqqqqqqqqqqqqqqqq+v////////+/qqqqqqqqqqqqqqqqqqqqqqrq/+r//////6+qqqqqqqqqqqqqqqqqqqqqquq/qv7/' +
    '////r6qqqqqqqqqqqqqqqqqqqqqq6q+q/v////+rqqqqqqqqqqqqqqqqqqqqqqr6q6r+/////6qqqqqqqqqq6quqqqqqqqqq' +
    'quqrqv7/////q6qqqqqqqqrqq6qqqqqqqqqq6q+qqv7///+vqqqqqqqqqqqqqqqqqqqqqqrqv6qq6v///6+qqqqqqqqqqqqq' +
    'qqqqqqqqquqvqqrq////r6qqqv6qqqqqqqqqqqqqqqqqqqqqqqr///+/+q+q/qqqqqqqqqqqqqqqqqqrqqqqqv7////+v6r+' +
    'qqqqqqqqqqqqqqqqqqqqqqqq/v////+/qv6qqqqqqqqqqqqqqqqqqqqqqqr+/////7+q76qqqqqqqqqqqqqqqqqqqqqq6v//' +
    '////v6r+qqqqqqqqqqqqqqqqqqqqqqr6+///////qv6qqqqqqqqqqqqqqqqqqqqqqvr//////////6qqqqqqqqqqqqqqqqqq' +
    'qqqq+v//////////qqqqqqqqqqqqqqqqqqqqqqr++v////////+qqqqqqqqqqqqqqqqqqqqqqv76/////////6qqqqqqqqqq' +
    'qqqqqqqqqqqq+v//////////qqqqqqqqqqqqqqqqqqqqqqqq//////////+qqqqqqqqqqqqqqqqqqqqqqqr+/////////6qq' +
    'qqqqqqqqqqqqqqqqqqqqqv7+////////qqqqqqqqqqqqqqqqqqqqqqqq/v7///////+qqqqqqqqqqqqqqqqqqqqqqqr+////' +
    '///7/6qqqqqqqqqqqqqqqqqqqqqqqqqq+v////r/qqqqqqqqqqqqqqqqqqqqqqqqqqr+////+v+qqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqv7////q/6qqqqqqqqqqqqqqqqqqqqqqqqqq/v///6q/qqqqqqqqqqqqqqqqqqqqqqqqqr7/////qv6qqqqqqqqqqqqq' +
    'qqqqqqqqqqqq/v///7+q/6qqqqqqqqqqqqqqqqqqqqqqqqr6////v6r/qqqqqqqqqqqqqqqqqqqqqqqqqur/////qv+qqqqq' +
    'qqqqqqqqqqqqqqqqqqqq6v//r/6r/qqqqqqqqqqqqqqqqqqqqqqqqqrq//+r/q+6qqqqqqqqqqqqqqqqqqqqqqqqqqr//6v+' +
    'v6qqqqqqqqqqqqqqqqqqqqqqqqqqqv//q/7/qqqqqqqqqqqqqqqqqqqqqqqqqqqq//////+qqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqr/////v6qqqqqqqqqqqqqqqqqqqqqqqqqqqv////+vqqqqqqqqqqqqqqqqqqqqqqqqqqrq///v//+rqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqur//6/+/6+qqqqqqqqqqqqqqqqqqqqqqqqq6v//r/7/v6qqqqqqqqqqqqqqqqqqqqqqqqqq//+v/v+/qqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqr+/6/+/7+qqqqqqqqqqqqqqqqqqqqqqqqqqv7/6v/+/6qqqqqqqqqqqqqqqqqqqqqqqqqq/q/qr///' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqr+q6rr//+qqqqqqqqqqqqqqqqqqqqqqqqqqqqqquv//6qqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqq6///qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqrv//8='
  );
  var PART11B_WINGS_568_B64 = (
    'apWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlpdVVVVVVVVVVVVVa1WuaqqqqqqqqqqVlVVVVVVVVVVVVVVVVVZpqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqVl1VVVVVVVVVVVVVqVapqqqqqqqqqqpWVVVVVVVVVVVVVVVVVamqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqpWpVVVVVVVVVVVVVWlVqWqqqqqqqqqqlZVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlW1WlVV' +
    'VVVVVVVVVZVWv6qqqqqqqqqqalVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpqVa1aVVVVVVVVVVVVVVWq' +
    'qqmqqqaqqqqqWVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmpVqVpVVVVVVVVVVX1VVapqraqqlqqqqqqq' +
    'VVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqaqlWlVlVVVVVVVVVVrVVVqqqtqqq+qqqqqqpVVVVVVVVVVVVV' +
    'VVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVVVVVVVVVVVVVVWVVVWpqq+qqqqqqqqqqlZVVVVVVVVVVVVVVaqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqpVVVVVVVVVVVVVVVVVVVWpqqqqqqqqqqrrVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqpqrlZVVVVVVVVVVVVVVVVVVaWqqqqqqqqqqu1VVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmqtWlVV' +
    'VVVVVVVVVVVVVVX9uqqqqqqqqqpqdVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqWqlWVVVVVVVVVVVVVVVV' +
    'VbmqqqqqqqqqquqpVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpaqlpVVVVVVVVVVVVVVVVVqapqqqqqqqqq' +
    'qqpVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlaqalVVVVVVVVVVVVVVVVWrqlWpqqqqqqqqqlVVVVVVVVVV' +
    'VVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVqpqVVVVVVVVVVVVVVVVVauqVauqqqqqqqqqV1VVVVVVVVVVVVVVqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqrqqqpeqWpVVVVVVVVVVVVVVVVVpar5qqqqqqqqqqpWVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqmqpVlVVVVVVVVVVVVVVVVVVaqmqqqqqqqqqqlZVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqnZV' +
    'VVVVVVVVVVVVVVVVVVVVlaqqqqqqqqqqVlVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqWlVVVVVVVVVVVVVV' +
    'VVVVVVWVqqqqqqqqqqpWVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpqVVVVVVVVVVVVVVVVVVVVVVWqqqqq' +
    'qqqqqlpVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlpVVVVVVVVVVVVVVVVVVVVVVauqqqqqqqqqWlVVVVVV' +
    'VVVVVVVVqaqqqqqqqqqqqqqqqqqqqqqqqqqqqqpVVVVVVVVVVVVVVVVVVVVVVVVVr6qqqqqqqqr6VVVVVVVVVVVVVVWVqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqtarVWpVVVVVVV1VVVVVVVVVXVWtqqqqqqqqqqpVVVVVVVVVVVVVVdWqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqpVa1VVVVVVlVVVVVVVVVVtVamqqqqqqqqqtlZVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'WlVqVVVVVVVpVVVVVVVVVWVVqaqqqqqqqqqVVVVVVVVVVVVVVVWVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpVVVVVVVVVVaVV' +
    'VVVVVVVVVdWrqqqqqqqqapVVVVVVVVVVVVVVVZWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVpVVVVVVVVVVV1aqq' +
    'qqqqqqrqpVdVVVVVVVVVVVVVqaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVVVVVVVVVVatVVVVVVVVVVXVqqqqqqqqqqrnVlVV' +
    'VVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpWVVVVVVVVVm1VVVVVVVVVVVVaqaqqqqqqql5XVVVVVVVVVVVVVaqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqqqlZVVVVVVVVVVVVVVVVVVVVVVVWtqqqqqqqqVlVVVVVVVVVVVVVVqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqVlVVVVVVVVVVVVVVVVVVVVVVX6mqqqqqqqpXVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qlpVVVlVVVVVVV9VVVVVVVVVVdVaqaqqqqqqql5VVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVlVVVVVVVVXV' +
    'VlVVVVVVVVVV1VqpqqqqqqqqalpVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqtqpWVVVVVVVVVb9qVVdVVVVV9VXV' +
    'qqmqqqqqqqrqVlVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqmqlZVVVVVVVVVq2pVWlVVVVW1VtWqmqqqqqqqqqpa' +
    'VVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqmqVVVVVVVVVVWqWlVVVVVVVZVWValVqaqqqqqqqldVVVVVVVVVVVVV' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqpaqWpVVVVVVVVVVWpVVVVVVVVVVVZVa1WtqqqqqqrqWVVVVVVVVVVVVVWqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqpqqalVVVVVVVVVVVlVVVVVVVVVVVVVbVa2qqqqqqmpWVlVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqpqVVVVVVVVVVVWVbVVVVVVVVVVVVVVrqqqqqqqqp1aVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmpVVVVVVVVV' +
    'VVVVpVVVVVVVVVVVVVWqqqqqqqqqpmpVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVV1W9VVVVVVVVV' +
    'VVVV1aqqqqqqqqqaWlVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqpqVVVVVVVVVVW6qvVXVVVVVVVVVVW1qqqqqqqq' +
    'qqpWVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmpVVVVVVVVVVWqqpVpVVVVVVVVVVbWqqqqqqqqqqldVVVVVVVVV' +
    'VVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqWlVVVVVVVVVV6mqlWlVVVVVVVVVVraqqqqqqqqqqVlVVVVVVVVVVVaqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqpaVVVVVVVVVVWqapVWVVVVVVVV1f+rqqqqqqqqqqpeVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqlpVVVVVVVVVVapqVVVVVVVVVVW1qqqqqqqqqqqqqldVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqWlVVVVVV' +
    'VVVVqqpVVVVVVVVVVZWqaqmqqqqqqqqqVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqpVlVVVVVVVVVWqqlpVVVVV' +
    'VVVVVapqpaqqqqqqqqpWVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlW9VlVVVVVVVaqqWlVVVVVVVVVVqlqVqqqq' +
    'qqqqqlpVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqValVVVVVVVVVqqpaVVVVVVVVVVWqVpWqqqqqqqqqXlVVVVVV' +
    'VVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqpVZVVVVVVVVVWqqmpVVVVVVVVVVaVWlaqqqqqqqqpeVVVVVVVVVVVVqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVVaqqalVVVVVVVVVVlVaVqqqqqqqqempVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqVlVVVVVVVVVVqqqqVVVVVVVVVVVVVZWqqqqqqqpaWVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqapVVVVV' +
    'VVVVVVWqqqpWVVVVVVVVVVVVtaqqqqqqqldVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVVaqqqlpV' +
    'VVVVVVVVVVW1qqqqqqqqXlVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVVVVVVVVVVVVqmqrWlVVVVVVVVX1Vamq' +
    'qqqqqqpeVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqpVVVVVVVVVVVWqaqtaVVVVVVVVVbVWqaqqqqqqqlZlVVVV' +
    'VVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlZVVVVVVVVVVapqqlpVVVVVVVVVrVqpqqqqqqqqXulVVVVVVVVVVVWqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqpaqVlVVVVVVVVVVqmmqVpVVVVVVVVWtaqmqqqqqqqpaq1ZVVVVVVVVVVaqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqVapVVVVVVVVVVVWqqWpVVVZVVVVVVa1qqaqqqqqqquqqVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqmpVqVVV' +
    'VVVVVVVVVaq/VlVVVVVVVVVVqaqVqqqqqqqqqnpVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqWlVVVVVVVVVVVVVVqqpW' +
    'VVVVVVVVVVWVquqqqqqqqqqqWlVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqpqlVVVVVVVVVVVVVWqquppVVVVVVVVVVWp' +
    'qqqqqqqqquppVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqq9VlVVVVVVVVVVVaqqqmpVVVVVVVVVVbWqqqqqqqqqeqlV' +
    'VVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqq5VVVVZVVVVVVVVqqqqalVVVVVVVVVVtaqqqqqqqqqqqlZVVVVVVVVVVaqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqalWlVVZVVVVVVVWqqqpqVVVVVVVVVVW1qqqqqqqqqqqqVlVVVVVVVVVVqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqpqVZVVVVVVVVVVVaqqalVVVVVVVVVV1auqqqqqqqqqqqlVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqmpV' +
    'VVVVVVVVVVVVqqpaVVVVVVVVVVXVVqqpqqqqqqpeVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVVVWq' +
    'qlpV1VtVVVVVVVVWaamqqqqqqlpVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqVlVVVVVVVVVVVaqqWlXVWlVVVVVV' +
    'VZVWrqqqqqqqVlVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqapaVVVVVVVVVVVVqqpWVZVqVVVVVVVVpaqqqqqqqqpe' +
    'VVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqmpVVVVVVVVVVVWqqlalVmVVVVVVVVWpqqqqqqqqql6VVVVVVVVVVVVV' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqqalVVVVVVVVVVVaqqVq1aVVVVVVVVVZWqqqqqqqqq6qlVVVVVVVVVVVWqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqpVaVVVVVVVVVVVVqqparVpVVVVVVVVVVamqqqqqqqqq61VVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqpW' +
    'VVVVVVVVVVVVVVWqqlpVWlVVVVVVVVVVpaqqqqqqqqrqVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqalVVtVpVVVVVVVVV' +
    'VaqqalVZVVVVVVVVWlWVqqqqqqqqqq5VVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqpqVVW1WlVVVVVVVVVVqqpqVVVVVVVV' +
    'VdWa/7aqqqqqqqqqdlVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqrVVbVVVVVVVVVVVVWqqqpVVVVVVVVV1Zaqqqqqqqqq' +
    'qqpVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqr5VVVVVVVVVVVVVVaqqqlVVVVVVVVWVVqqqqqqqqqqqqndVVVVVVVVV' +
    'VVWqqqqqqqqqqqqqqqqqqqqqqqqqqlZVVVVVVVVVVVVVqqqqVVVVVVVVVZVVqqqqqqqqqqqqalVVVVVVVVVVVaqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqVlVVVVVVVVVVVVWqqqpVdVVVVVVVVVWpqqqqqqqqqqpmVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqpaVVVVVVVVVVVVVaqqqqqVVlVVVVVVVamqqqqqqqqqqlVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqn5VVVVVVVVV' +
    'VVVVqqqqqlZVVVVVVVVVqZaqqqqqqqpqVlVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqflVVVVVVVVVVVVWqqqqqVlVV' +
    'VVVVVVWl2qqqqqqqqqpaVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqmpdVVVVVVVVVVVVVaqqqqpWVVVVVVVVVa2qqqqq' +
    'qqqqqlpVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqalVVVVVVVVVVVVVVqqqaqlZWVVVVVVVVpaqqqqqqqqqqWlVVVVVV' +
    'VVVVVaqqqqqqqqqqqqqqqqqqqqqqqqpaVVVVVVVVVVVVVVWqqlpV1lpVVVVVVVWlqqqqqqqqqqpXVVVVVVVVVVVVqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqlZVVVVVVVVVVVVVVaqqVlWVWlVVVVVVVZWqqqqqqqqqql5VVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqVlVtVVVVVVVVVVVVqqpVVVVaVVVVVVVVpaqqqqqqqqqqWlVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqpV1WpVVVVV' +
    'VVVVVVWqqlVVVVVVVVVVVVWtqqqqqqqqqqpaVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqmlXValVVVVVVVVVVVaqqtVZV' +
    'VVVVVVVVX5WqqqqqqqqqqlZVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqVbVqVVVVVVVVVVVVqqqqWlVVVVVVVVVqVaqq' +
    'qqqqqqqqVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqpWpWpVVVVVVVVVVVWqqqpqVVVVVVVVVWVVqaqqqqqqqqpXVVVV' +
    'VVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqla1WlVVVVVVVVVVVaqqqqpVVVVVVVVVVVWtqqqqqqqqqlpVVVVVVVVVVVWqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqVrVaVVVVVVVVVVVVqqqqWlVVVVVVVVVVVa+qqqqqqqqqVlVVVVVVVVVVVaqqqqqqqqqqqqqqqqqq' +
    'qqqqqqpWVVpVVVVVVVVVVVWqqqpZVVVVVVVVVVVVq6qqqqqqqmpVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqlVVWlVV' +
    'VVVVVVVVVaqqqmpVVVVVVVVVVVWpqqqqqqqqelVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqpaVVVZVVVVVVVVVVVVqqqq' +
    'WlVVVVVVVVVVVa+qqqqqqqpaVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqlpVVVlVVVVVVVVVVVWqqqpWVVVVVVVVVVVV' +
    'paqqqqqqqnpVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqlZVZVVVVVVVVVVVVaqqqlZVVVVVVVVVVVWlqqqqqqqqqlVV' +
    'VVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqVlWlVVVVVVVVVVVVqqqqVdVXVVVVVVVV1aqVqqqqqqq6VlVVVVVVVVVVVaqq' +
    'qqqqqqqqqqqqqqqqqqqquqpaValVVVVVVVVVVVWqqqpWVVpVVVVVVX29qv+vqqqqqppWVVVVVVVVVVVVqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqmpVpVVVVVVVVVVVVaqqql5VWVVVVVVVaauqaqmqqqqqVlVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqalVV' +
    'VVVVVVVVVVVVqqqqWlVVVVVVVVWrqqqqqqqqqqpVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqpqVVVVVVVVVVVVVVVq' +
    'qapqVVVVVVVV1ZaqqqqqqqqqqldVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqpVVVVVVVVVVVVVVaqqqmpVVVVVVfVV' +
    'laqqqqqqqqqqVlVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVVVVVqqqqVlVVVVVV9VZVqqqqqqqqqqpZ' +
    'VVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqVlVVVVVVVVVVVVWqqqpWVVVVVVWVVVWqqqqqqqqqalpVVVVVVVVVVVVV' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqmpVVVVVVVVVVVVVVaqqqlZ1VVVVVVVVVauqqqqqqqpWVVVVVVVVVVVVVVWqqqqqqqqqqqqq' +
    'qqqqqqqqqp6qqlVVVVVVVVVVVVVVqqqqVqVVVVVVVVVVqqqqqqqqqlaVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'VVVVVVVVVVVVVVWqqqpalVVVVVVVVa2pqqqqqqqqZblaVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqmpVVVVVVVVVVVVV' +
    'VaqqlVZVVVVVVVXVr6qqqqqqqqqrqVpVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqWlVVVVVVVVVVVVVVqqqqVlVVVVVV' +
    'VZWqqqqqqqqqqqqqWlVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqpaVVVVVVVVVVVVVVWqqmpVVVVVVVVVbZWmqqqqqqqq' +
    'aqpXVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqlpVVVVVVVVVVVVVVaqqVlVVVVVVVVVZlaqqqqqqqqqqrlVVVVVVVVVV' +
    'VVWqqqqqqqqqqqqqqqqqqqqqqqqqqlZVVVVVVVVVVVVVqqpVVVVVVVVVVVVVqqqqqqqqqqrWVVVVVVVVVVVVVaqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqVlVVVVVVVVVVVVWqqlVVVVVVVVVVVVWqqqqqqqqqqlZVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qlpVVVZVVVVVVVVVVaWqWlVVVVVVVVVVVaqqqqqqqqqqZlVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqVlVVVlVVVVVV' +
    'VVVVlapqVVVVVVVVVVVVqaqqqqqqquq1VVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqpWVVVVVVVVVVVVVVWVqqpVVVVV' +
    'VVVVX1WrqqqqqqqqalVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVVVVVVVWpqlVVVVVVVVVr1aqqqqqq' +
    'qqpqVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqVVVVVVVVVVVVVVVV1aWqVVVVVVVV1WpWqqqqqqqqql5VVVVVVVVV' +
    'VVVVVaqqqqqqqqqqqqqqqqqqqqqqqlVWVVVVVVVVVVVVVVVVpqpVVVVVVVWVqlapqqqqqqqqWlVVVVVVVVVVVVVVqqqqqqqq' +
    'qqqqqqqqqqqqqqpqVVdVVVVVVVVVVVVVVVWvqlZVVVVVVZWqVqmqqqqqqmp7WVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqq' +
    'qmpVV11VVVVVVVVVVVVV1Z9aVVVVVVVVVar6qqqqqqqqWllqVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqalWeW1VVVVVV' +
    'VVVVVVX1WlZVVVVVVVVVqaqqqqqqqqqqlmpVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqpqlZqqVlVVVVVVVVVVVbZWVVVV' +
    'VVVVVVWlqqqqqqqqqqpXalVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqmqVmqpWVVVVVVVVVVVVqlVVVVVVVVVVVbWqqqqq' +
    'qqqqqlpZVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqmqqlVVVVVVVVVVVVVWVVVVVVVVVVVVtaqqqqqqqqqeVlVVVVVV' +
    'VVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqmpVVVVVVVVVVVVVVVZVVVVVVVVVVVW1qqqqqqqqqldVVVVVVVVVVVVVVVWqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqWlVVVVVVVVVVVVVVVVVVVVVVVVVVVa2qqqqqqqqqmlVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqq' +
    'qqqqqqpaVVVVVVVVVVVVVVVVVVVVVVVVVVVVq6qqqqqqqqqqVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqlZVVVVV' +
    'VVVVVVVVVVVVVVVVVVVV/dWrqqqqqqqqqqpbVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqq+ltVVVVVVVVVVVVVVVVV' +
    'VVVVVVWtVuqqqqqqqqqqqlpVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqquWlVVVVVVVVVVVVVWVVVVVVVVVaWq6qqq' +
    'qqqqqqqqalVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqVVVVVVVVVVVVVVZVVVVVVVVfpaq1qqqqqqqqqqpeVVVV' +
    'VVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqpVVVVVVVVVVVVVWlVVVVVV1Vql6r6qqqqqqqqqql9VVVVVVVVVVVVVVaqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVVVVqVVVVVVVVVqXqqqqqqqqqqqpZVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqVVVVVVVVVVVVVWlVVVVVVVVV1aqqqqqqqqqqqlVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqmpV' +
    'VVVVVVVVVVVVVVVVVVVVVVXVr6qqqqqqqqqqWlVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqalVVVVVVVVVVVVVV' +
    'VVVVVVVVVZWrqqqqqqqqqqpaVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqpqVVVVVVVVVVVVVVVVVVVVVVVVv6qq' +
    'qqqqqqqqqndVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVVVVVVVVVVVVVVb+qqqqqqqqqqqrqVVVV' +
    'VVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqV1VVVVVVVVVVVVVVVVVVVVXVq6qqqqqqqqqqqqpWVVVVVVVVVVVVVVVV' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqpeVVVVVVVVVVVVVVVVVVVVVZWqqqqqqqqqqqqqulVVVVVVVVVVVVVVVVWqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqpVVVVVVVVVVVVVVVVVVVVVlaqqqqqqqqqqqqpaVVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qlVVVVVVVVVVVVVVVVVVVVW9qqqqqqqqqqqqqlVVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqVlVVVVVVVVVV' +
    'VVVVVVVV9WqqqqqqqqqqqqqqVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqapWVVVVVVVVVVVVVVVVVVW1aqmq' +
    'qqqqqqqqqmpVVVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqmqlrVV1VVVVVVVVVVVVVVVa2qqqqqqqqqqqqqalVV' +
    'VVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqlaqqpVWVVVVVVVVVVVVVVVVqaqWqqqqqqqqqqpqVVVVVVVVVVVVVVVV' +
    'VVWqqqqqqqqqqqqqqqqqqqqqqqqqVqmqpVZVVVVVVVVVVVVVVVVVqlWqqqqqqqqqqmpVVVVVVVVVVVVVVVVVVaqqqqqqqqqq' +
    'qqqqqqqqqqqqmqpeqWqVVVVVVVVVVVVVVVVVVVWp1aqqqqqqqqqqXlVVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qlalWlVVVVVVVVVVVVVVVVVVVaW/qqqqqqqqqqqqVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqVVVVVVVVVVVV' +
    'VVVVVVVVVVVVpaqqqqqqqqqqqqpVVVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqpVVVVVVVVVVVVVVVVVVVVVVVWl' +
    'qqqqqqqqqqqqqlZVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVVVVVVVVVVVVVVaWqqqqqqqqqqqqn' +
    'VVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqVqVWVVVVVVVVVVVVVVVVdVVVraqqqqqqqqpqqlZVVVVVVVVVVVVV' +
    'VVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqlZVVVVVVVVVVVVVVVWpVVWrqqqqqqqqqqqrVlVVVVVVVVVVVVVVVVVVqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqWlVVVVVVVVVVVVVVVala1aqqqqqqqqqq6lpVVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqpeVVVVVVVVVVVVVVVXqVr7qqqqqqqqqqqqWlVVVVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqlZVVVVV' +
    'VVVVVVVVVVWlVamqqqqqqqqqqqpWVVVVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqVVVVVVVVVVVVVVZVVZVV' +
    'qqqqqqqqqqqqqlVVVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqmpVVlVVVVVVVVVVVVVVVZWqqqqqqqqqqqqq' +
    'WVVVVVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqalVVVVVVVVVVVVVVVW1VlaqqqqqqqqqqqqpqVVVVVVVVVVVV' +
    'VVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqm5VVVVVVVVVVVVVVVVVlVX1qqqqqqqqqqqqqlpVVVVVVVVVVVVVVVVVVVWqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqVlVVVVVVVVVVVVVVVVWVVrWqqqqqqqqqqqqqVlVVVVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqq' +
    'qqqqqqp6XVVVVVVVVVVVVVVVVVVVr6qqqqqqqqqaqqpaVVVVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqpfVVVV' +
    'VVVVVVVVVVZVW1WqqqqqqqqqquqqalpVVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqpVVVVVVVVVVVVVVtVr' +
    'laqqqqqqqqqqqqpqVlVVVVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqlZVVVVVVVVVVVVa9VqVqqqqqqqqqqqq' +
    'qlpVVVVVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqWlVVVVVVVVVVVVqlWpWqqqqqqqqqqqqqalVVVVVVVVVV' +
    'VVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqpqVVVVVVVVVVVVaq1alaqqqqqqqqqqqqqqVVVVVVVVVVVVVVVVVVVVVaqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqmqqpeVVVVVVVVVVWqqmrVqqqqqqqqqqqqqqpWVVVVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqpaqqmpVVVVVVVVVVaqqar6qqqqqqqqqqqqqql5VVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qlVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqWlVVVVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqpqVVVVVVVVVVWq' +
    'qqqqqqqqqqqqqqqqqqpaVVVVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlZVVVVVVVVVVauqqqqqqqqqqqqq' +
    'qqqqqlpVVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVVVVVVVVVVVVqmqpqqqqqqqqqqqqqqpqWlVVVVVV' +
    'VVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqVmlVVVVVVVVVVVWqaqqqqqqqqqqqqqqqqlZpVVVVVVVVVVVVVVVVVVVV' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqpVVVVVVVVVVVVVVapqqqqqqqqqqqqqqqqqVmlVVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqlVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqpWVVVVVVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqpq' +
    'lWpVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqn5VVVVVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqmqp6lVVVVVVVVVV' +
    'VaqqqqqqqqqqqqqqqqpafVVVVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqaquqWlVVVVVVVVVVqqqqqqqqqqqq' +
    'qqqqqmpVVVVVVVVVVVVVVVVVVVVVVaqqqqqqqqqqqqqqqqqqqqqqqqqqqqpqf1VVVVVVVVWqqqqqqqqqqqqqqqqqalVVVVVV' +
    'VVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVVVVVVVVVa2qqqqqqqqqqqqqqqtq1VZVVVVVVVVVVVVVVVVV' +
    'VVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpapVVVVVVVVVraqqqqqqqqqqqqpVqmqlWlVVVVVVVVVVVVVVVVVVVaqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqlalVVVVVVVVWtqqqqqqqqqqqqqlWtalVVVVVVVVVVVVVVVVVVVVVVqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqlVaVVVVVVVVVa6qqqqqqqqqqqqmVqlaVVVVVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqmVVVVVVVV' +
    'VVVVqqqqqqqqqqqqaqVWVVVVVVVVVVVVVVVVVVVVVVVVlaqqqqqqqqqqqqqqqqqqqqqqqqqqqq5VVVVVVVVVVVWqqqqqqqqq' +
    'qqpatbpVVVVVVVVVVVVVVVVVVVVVVVWlqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVVaqqqqqqqqqqqlaVqlpVVVVV' +
    'VVVVVVVVVVVVVVVVVZWqqqqqqqqqqqqqqqqqqqqqqqqqaqqqVVVVVVVVVVVVqqqqqqqqqqqqVpWqWlVVVVVVVVVVVVVVVVVV' +
    'VVVVlaqqqqqqqqqqqqqqqqqqqqqqqqpqqqpVVVVVVVVVVVWqqqqqqqqqqqpVlapaVVVVVVVVVVVVVVVVVVVVVVVVqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqlVVVVVVVVVVVaqqqqqqqqqqqlVVqVV9VVVVVVVVVVVVVVVVVVVVVZWqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqV1VVVVVVVVVVqqqqqqqqqqqqVlVVVapVVVVVVVVVVVVVVVVVVVVVlaqqqqqqqqqqqqqqqqqqqqqqqqqqqpZVVVVV' +
    'VVVVVVWqqqqqqqqqqqpWVVVVqVVVVVVVVVVVVVVVVVVVVVW1qqqqqqqqqqqqqqqqqqqqqqqqqqqqmlVVVVVVVVVVVaqqqqqq' +
    'qqqqqlpVVVWlVVVVVVVVVVVVVVVVVVVVla2qqqqqqqqqqqqqqqqqqqqqqqqqqqqqZVVWVVVVVVVVqqqqqqqaq6qqalVVVaVV' +
    'VVVVVVVVVVVVVVVVVVXlqaqqqqqqqqqqqqqqqqqqqqqqqqqqqqpqVVVVVVVVVVWqqqqqqlaqqmplVVtVVVVVVVVVVVVVVVVV' +
    'VVVVVVWVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpVVVVVVVVVVaqqqqqqlqqqWlVVWVVVVVVVVVVVVVVVVVVVVVVVXZWqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqlVV1VVVVVVVqqqqqqqaqqpWVVVVVVVVVVVVVVVVVVVVVVVVVVXVVaqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqVlW1VlVVVVWqqqqqqqqqqlVVVdVWVVVVVVVVVVVVVVVVVVVVVamaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpa' +
    'VaVWVVVVVaqqqqqqqqpVVVVVVVZVVVVVVVVVVVVVVVVVVVVVqZqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmpVqVZVVVVVqqqq' +
    'qqqqqlVVVVVVVVVVVVVVVVVVVVVVVVVVVVWrqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqatWqVVVVVVWqqqqqqqpqVVVVVVVV' +
    'VVVVVVVVVVVVVVVVVVVVVamqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpq5apVVVVVVaqqqqqqqmpVVVVVVVVVVVVVVVVVVVVV' +
    'VVVVVVV3qaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmqlqlVVVVVVqqqqqqqqalVVVVVVVVVVVVVVVVVVVVVVVVVV1aqpqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqWqVVVVVVWqqqqqqqpaVWtVVVVVVVVVVVVVVVVVVVVVVVXVqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqpqVWVVVVVVVbqqqqqqqlrValVVVVVVVVVVVVVVVVVVVVVVVaWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qlZVVVVVVVVVqqqqqqqqVtWqVVVVVVVVVVVVVVVVVVVVVVVVqaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVlVVVVVVVVWq' +
    'qmqrqqpWlWpVVVVVVVVVVVVVVVVVVVVVVdWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpWVVVVVVVVVaqq6qqqqlaVVlVV' +
    'VVVVVVVVVVVVVVVVVVVVlaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlZbVVVVVVVVqqqqqqqqVVVVVVVVVVVVVVVVVVVV' +
    'VVVVVVWlqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlmpVVVVVVVWqqqqqlqpVVVVVVVVVVVVVVVVVVVVVVVVVlZWqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmWlVVVVVVVaqqqlqValVVVVVVVVVVVVVVVVVVVVVVVVWl2aqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqpaVVVVVVVVqqaqVlVaVVVVVVVVVVVVVVVVVVVVVVVVVX21qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqlpVlVVVVVVq1apWVVVVvVVVVVVVVVVVVVVVVVVVVVVVpamqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqWlVVVVVV' +
    'VVqVqlZVVVVpVVVVVVVVVVVVVVVVVVVVVVW1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpeVVVVVVVVWvWq/lVVVVVV' +
    'VVVVVVVVVVVVVVVVVVVVVaWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlpVVVVVVVVar6qqVlVVVVVVVVVVVVVVVVVV' +
    'VVVVVVVltaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqalVVVVVVVVqXaqVaVVVVVVVVVVVVVVVVVVVVVVVVVampqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVlVVVVVVVlVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVtquqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqpaVVVVVVVWVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVq6qqqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqlpVV1VVVVpVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqWtVW' +
    'VVVValXVW1VVVVVVVVVVVVVVVVVVVVVVVVVVWa2qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqrapVpVVVWqVdVaVVVV' +
    'VVVVVVVVVVVVVVVVVVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqValVVVapWtVZVVVVVVVVVVVVlVVVV' +
    'VVVVVVVVpVWpqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq5qlZaVVVVqlq1VlVVVVVVVVVVVVVVVVVVVVVVVVWpXqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmqWlZVVVWqWpVVVVVVVVVVVVVVVVVVVVVVVVVVVaq6qqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqp6VVVVVapWVVVVVVVVVVVVVVVVVVVVVVVVVVVVraqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqpVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVZWlqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'alVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVZeqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpa1VtVVVVVVVVV' +
    'VVVVVVVVVVVVVVVVVVVVVVVVmqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqlnValVVVlVVVVVVVVVVVVVVVVVV' +
    'VlVVVVVVZVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVdVqVVVaVVVVVVVVVVVVVVVVVdVWVVVVVVXpVZWq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpVpVpVdVpVVVVVVVVVVVVVVVVVvVZVVVVVVWpWtaqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqqqlWlVlVVWlVVVVVVVVVVVVVVVVWlVlVVVVVVmVWnqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqq1apWVVVWVVVVVVVVVVVVVVVVVbVaVVVVVVWpqq6qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqr2qlVVVVVVVVVVVVVVVVVVVVVV5VpVVVVVVamqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVVVVVVVV' +
    'VVVVVVVVVVVVVVXlWlVVVVVVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmpVVVVVVVVVVVVVVVVVVVVV' +
    'VZVWVVVVVVWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqalVVVVVVVVVVVVVVVVVVVf1XaZVVVVVVuaqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVlVVVVVVVVVVVVVVW1VfqfpWlVZVVVWrqqqqqqqqqqqqqqmq' +
    'qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqWlVVVVVVVVVVVdVa1WqlqmqVVlVZlaqqqqqqqqqqqqqqlaqqqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqpqVVVVVVVVVVVVVVmVWqWqqmpVlaqlqqqqqqqqqqqqqqqpqqqqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqlqpVVVVVVVVVVVVVVZVWpaqqalWVqtWqqqqqqqqqqqqqqqmqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqVqlVV' +
    'VVVVVVVVVVVVVVWlqqpqVaV616qqqqqqqqqqqqqqpaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqtqlVVVVVVVVVVVVVVVVVV' +
    'VamqqmpVlV65qqqqqqqqqqqqqqqVqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqWqVVW/VVVVVVWVVVVVVVVVq6qqqlXVVqWq' +
    'qqqqqqqqqqqqqqWqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmpVVapVVVVVVVVVVVVVVVWrqqqqZpWmpaqqqqqqqqqqqqqq' +
    'qaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqalWVqlVVVVVVVVXVb1VV1Wqqqqqq5qmbqqqqqqqqqqqqqqqpqqqqqqqqqqqq' +
    'qqqqqqqqqqqqqqqqqqqqqqqmVqWqVVVVVVVVVb2q1Vu1qqqqqqqqqqqqqqqqqqqqqqqqqqWqqqqqqqqqqqqqqqqqqqqqqqqq' +
    'qqqqqqqqqqpqpapVVVVVVVVVqaq1aquqqqqWqqqqqqqqqqqqqqqqqqqqpaqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmql' +
    'alVVVVVVVVWqqrmqq6qqqqWqqqqqqqqqqqqqqqqqqqo='
  );
  var _baseCache = {};
  var _wideCache = {};
  function resolveWideTarget(width, height, hintLoW) {
    if (height !== SRC_H || width === 320 || width === 640) return null;
    if (hintLoW && hintLoW > SRC_W) {
      if (width === (hintLoW << 1)) {
        return { loW: hintLoW, hires: true, padLo: (hintLoW - SRC_W) >>> 1 };
      }
      if (width === hintLoW) {
        return { loW: hintLoW, hires: false, padLo: (hintLoW - SRC_W) >>> 1 };
      }
    }
    if (width > 640 && (width & 15) === 0) {
      var loW = width >>> 1;
      return { loW: loW, hires: true, padLo: (loW - SRC_W) >>> 1 };
    }
    if (width > SRC_W && width < 640 && (width & 7) === 0) {
      return { loW: width, hires: false, padLo: (width - SRC_W) >>> 1 };
    }
    return null;
  }
  function getBaseWideBg(center320, key) {
    if (_baseCache[key]) return _baseCache[key];
    var is11b = key === 'part11b';
    var wingW = is11b ? 124 : 52;
    var baseW = SRC_W + wingW * 2;
    var packed = decodeBase64(is11b ? PART11B_WINGS_568_B64 : PART04_WINGS_B64);
    var out = new Uint8Array(baseW * SRC_H);
    var pi = 0;
    for (var y = 0; y < SRC_H; y++) {
      var dstRow = y * baseW;
      for (var x = 0; x < wingW; x += 4) {
        var b = packed[pi++];
        out[dstRow + x] = b & 3;
        out[dstRow + x + 1] = (b >>> 2) & 3;
        out[dstRow + x + 2] = (b >>> 4) & 3;
        out[dstRow + x + 3] = (b >>> 6) & 3;
      }
      var srcRow = y * SRC_W;
      for (var x = 0; x < SRC_W; x++) {
        out[dstRow + wingW + x] = center320[srcRow + x];
      }
      var rBase = dstRow + wingW + SRC_W;
      for (var x = 0; x < wingW; x += 4) {
        var b = packed[pi++];
        out[rBase + x] = b & 3;
        out[rBase + x + 1] = (b >>> 2) & 3;
        out[rBase + x + 2] = (b >>> 4) & 3;
        out[rBase + x + 3] = (b >>> 6) & 3;
      }
    }
    var rec = { data: out, wingW: wingW, baseW: baseW };
    _baseCache[key] = rec;
    return rec;
  }
  function getWideBg424(center320, key) {
    return getWideBg(center320, key, 424);
  }
  function getWideBg(center320, key, loW) {
    var base = getBaseWideBg(center320, key);
    if (loW === base.baseW) return base.data;
    var ck = key + '_' + loW;
    if (_wideCache[ck]) return _wideCache[ck];
    var baseData = base.data;
    var baseW = base.baseW;
    var wingW = base.wingW;
    var span = (wingW - 1) * 2;
    var out = new Uint8Array(loW * SRC_H);
    var pad = (loW - SRC_W) >>> 1;
    for (var y = 0; y < SRC_H; y++) {
      var dstRow = y * loW;
      var baseRow = y * baseW;
      var srcRow = y * SRC_W;
      for (var x = 0; x < pad; x++) {
        var bx = wingW - (pad - x);
        if (bx >= 0) {
          out[dstRow + x] = baseData[baseRow + bx];
        } else {
          var d = -bx;
          var p = d % span;
          var mx = p < (wingW - 1) ? p : (span - p);
          out[dstRow + x] = baseData[baseRow + mx];
        }
      }
      for (var x = 0; x < SRC_W; x++) {
        out[dstRow + pad + x] = center320[srcRow + x];
      }
      var rStart = pad + SRC_W;
      for (var x = rStart; x < loW; x++) {
        var bx = wingW + SRC_W + (x - rStart);
        if (bx < baseW) {
          out[dstRow + x] = baseData[baseRow + bx];
        } else {
          var d = bx - (baseW - 1);
          var p = d % span;
          var mx = (baseW - 1) - (p < (wingW - 1) ? p : (span - p));
          out[dstRow + x] = baseData[baseRow + mx];
        }
      }
    }
    _wideCache[ck] = out;
    return out;
  }
    return { resolveWideTarget: resolveWideTarget, getWideBg424: getWideBg424, getWideBg: getWideBg };
  })();
  var resolveWideTarget = __mod1.resolveWideTarget, getWideBg424 = __mod1.getWideBg424, getWideBg = __mod1.getWideBg;
  var __mod2 = (function () {
  var PAL_VBL_HZ = 50;
  var PAULA_PAL_CLOCK = 3546894.6;
  var VIBRATO_SINE = new Uint8Array([
    0,   24,  49,  74,  97,  120, 141, 161,
    180, 197, 212, 224, 235, 244, 250, 253,
    255, 253, 250, 244, 235, 224, 212, 197,
    180, 161, 141, 120, 97,  74,  49,  24,
  ]);
  function makeChannel() {
    return {
      sampleIdx: 0,       // 1..31, 0 = none
      pos: 0.0,           // floating-point sample position (exact >32.32 precision)
      step: 0.0,          // sample advance per output frame
      period: 0,
      targetPeriod: 0,
      portaSpeed: 0,
      vibParam: 0,
      vibPos: 0,
      sampleOffsetMem: 0,
      volume: 0,
      effect: 0,
      param: 0,
      active: false,
      lastOut: 0,
      rampDelta: 0,
      rampRem: 0,
    };
  }
  function ModPlayer(modBytes, sampleRate) {
      if (sampleRate === undefined) sampleRate = 44100;
      if (modBytes.byteLength <= 1084) {
        throw new Error('MOD file too short');
      }
      var sig = String.fromCharCode(
        modBytes[1080], modBytes[1081], modBytes[1082], modBytes[1083]
      );
      if (sig !== 'M.K.') {
        throw new Error('Expected ProTracker M.K. signature, got "' + sig + '"');
      }
      this.sampleRate = sampleRate;
      this.samplesPerTick = Math.round(sampleRate / PAL_VBL_HZ);
      this.declick = false;
      this.songLen = modBytes[950];
      this.orderList = modBytes.subarray(952, 1080);
      var maxPat = 0;
      for (var i = 0; i < this.songLen; i++) {
        if (this.orderList[i] > maxPat) maxPat = this.orderList[i];
      }
      this.numPats = maxPat + 1;
      var patBytes = this.numPats * 1024;
      this.patData = modBytes.subarray(1084, 1084 + patBytes);
      this.samples = new Array(31);
      var smpOff = 1084 + patBytes;
      for (var i = 0; i < 31; i++) {
        var h = 20 + i * 30;
        var lenWords = (modBytes[h + 22] << 8) | modBytes[h + 23];
        var finetune = modBytes[h + 24] & 0x0F;
        var volume = Math.min(64, modBytes[h + 25]);
        var repOffW = (modBytes[h + 26] << 8) | modBytes[h + 27];
        var repLenW = (modBytes[h + 28] << 8) | modBytes[h + 29];
        var byteLen = lenWords * 2;
        var pcm = new Int8Array(modBytes.buffer, modBytes.byteOffset + smpOff, byteLen);
        smpOff += byteLen;
        var loopStart = repOffW * 2;
        var loopLen = repLenW * 2;
        var hasLoop = repLenW > 1 && (loopStart + loopLen) <= byteLen;
        this.samples[i] = {
          data: pcm,
          volume: volume,
          finetune: finetune,
          loopStart: loopStart,
          loopLen: loopLen,
          hasLoop: hasLoop,
        };
      }
      this.channels = [makeChannel(), makeChannel(), makeChannel(), makeChannel()];
      this.songPos = 0;
      this.row = 0;
      this.tick = 0;
      this.speed = 6;
      this.halted = false;
      this.nextSongPos = -1;
      this.tickSampleRem = 0;
      this.processRow();
      this.tick = 1;
      this.tickSampleRem = this.samplesPerTick;
    }
  ModPlayer.prototype.syncWord = function () {
      return ((this.songPos & 0xFF) << 8) | (this.row & 0xFF);
    };
  ModPlayer.prototype.periodToStep = function (period) {
      if (period === 0) return 0.0;
      return (PAULA_PAL_CLOCK / period) / this.sampleRate;
    };
  ModPlayer.prototype.seek = function (pos, row) {
      var targetPos = pos < this.songLen ? pos : 0;
      var targetRow = row & 63;
      var activeSpeed = 6;
      var scanPos = 0;
      for (var steps = 0; scanPos < this.songLen && steps < 512; steps++) {
        var pat = this.orderList[scanPos];
        var patBase = pat * 1024;
        var endRow = scanPos === targetPos ? targetRow : 64;
        var jumpTarget = -1;
        for (var r = 0; r < endRow; r++) {
          var rowOff = patBase + r * 16;
          for (var c = 0; c < 4; c++) {
            var o = rowOff + c * 4;
            var eff = this.patData[o + 2] & 0x0F;
            var par = this.patData[o + 3];
            if (eff === 0xF && par >= 1 && par <= 31) {
              activeSpeed = par;
            } else if (eff === 0xB) {
              jumpTarget = par;
            }
          }
          if (jumpTarget >= 0) break;
        }
        if (jumpTarget >= 0 && jumpTarget > scanPos && jumpTarget <= targetPos) {
          scanPos = jumpTarget;
          continue;
        }
        if (scanPos === targetPos) break;
        scanPos += 1;
      }
      this.songPos = targetPos;
      this.row = targetRow;
      this.speed = activeSpeed;
      this.halted = false;
      this.tick = 0;
      this.nextSongPos = -1;
      for (var i = 0; i < 4; i++) {
        this.channels[i] = makeChannel();
      }
      if (targetPos === 0x27 && targetRow === 0x3F) {
        this.row = 0x3E;
        this.processRow();
        this.row = 0x3F;
      }
      this.processRow();
      this.tick = 1;
      this.tickSampleRem = this.samplesPerTick;
    };
  ModPlayer.prototype.renderStereoF32 = function (outLeft, outRight, onVbl) {
      var frames = outLeft.length;
      var i = 0;
      while (i < frames) {
        if (this.tickSampleRem <= 0) {
          this.advanceTick();
          this.tickSampleRem = this.samplesPerTick;
          if (onVbl) onVbl(this.syncWord());
        }
        var chunk = Math.min(frames - i, this.tickSampleRem);
        this._mixChunk(outLeft, outRight, null, i, chunk);
        i += chunk;
        this.tickSampleRem -= chunk;
      }
    };
  ModPlayer.prototype.renderStereoI16 = function (outStereo) {
      var frames = outStereo.length >> 1;
      var i = 0;
      while (i < frames) {
        if (this.tickSampleRem <= 0) {
          this.advanceTick();
          this.tickSampleRem = this.samplesPerTick;
        }
        var chunk = Math.min(frames - i, this.tickSampleRem);
        this._mixChunk(null, null, outStereo, i, chunk);
        i += chunk;
        this.tickSampleRem -= chunk;
      }
    };
  ModPlayer.prototype.advanceTick = function () {
      if (this.halted) return;
      if (this.tick >= this.speed) {
        this.tick = 0;
        if (this.nextSongPos >= 0) {
          this.songPos = this.nextSongPos < this.songLen ? this.nextSongPos : 0;
          this.row = 0;
          this.nextSongPos = -1;
        } else {
          this.row += 1;
          if (this.row >= 64) {
            this.row = 0;
            this.songPos += 1;
            if (this.songPos >= this.songLen) {
              this.songPos = 0;
            }
          }
        }
        this.processRow();
      } else {
        this.processTickEffects();
      }
      this.tick += 1;
    };
  ModPlayer.prototype.processRow = function () {
      var pat = this.orderList[this.songPos];
      var rowOff = pat * 1024 + this.row * 16;
      for (var chIdx = 0; chIdx < 4; chIdx++) {
        var o = rowOff + chIdx * 4;
        var b0 = this.patData[o];
        var b1 = this.patData[o + 1];
        var b2 = this.patData[o + 2];
        var b3 = this.patData[o + 3];
        var smpNum = (b0 & 0xF0) | (b2 >>> 4);
        var period = ((b0 & 0x0F) << 8) | b1;
        var eff = b2 & 0x0F;
        var par = b3;
        var ch = this.channels[chIdx];
        ch.effect = eff;
        ch.param = par;
        if (smpNum >= 1 && smpNum <= 31) {
          ch.sampleIdx = smpNum;
          ch.volume = this.samples[smpNum - 1].volume;
        }
        var isTonePorta = eff === 0x3 || eff === 0x5;
        if (eff === 0x9 && par !== 0) {
          ch.sampleOffsetMem = par;
        }
        if (period !== 0) {
          if (isTonePorta) {
            ch.targetPeriod = period;
          } else {
            if (this.declick && ch.lastOut !== 0) {
              ch.rampDelta = ch.lastOut;
              ch.rampRem = 32;
            }
            ch.period = period;
            ch.vibPos = 0;
            var startByte = eff === 0x9 ? (ch.sampleOffsetMem << 8) : 0;
            ch.pos = startByte;
            ch.active =
              ch.sampleIdx >= 1 &&
              ch.sampleIdx <= 31 &&
              startByte < this.samples[ch.sampleIdx - 1].data.length;
            ch.step = this.periodToStep(ch.period);
          }
        } else if (ch.period !== 0) {
          ch.step = this.periodToStep(ch.period);
        }
        switch (eff) {
          case 0x3:
            if (par !== 0) ch.portaSpeed = par;
            break;
          case 0x4:
            if ((par & 0xF0) !== 0) ch.vibParam = (ch.vibParam & 0x0F) | (par & 0xF0);
            if ((par & 0x0F) !== 0) ch.vibParam = (ch.vibParam & 0xF0) | (par & 0x0F);
            break;
          case 0xB:
            this.nextSongPos = par;
            break;
          case 0xC: {
            var newVol = Math.min(64, par);
            if (this.declick && newVol === 0 && ch.lastOut !== 0) {
              ch.rampDelta = ch.lastOut;
              ch.rampRem = 32;
            }
            ch.volume = newVol;
            break;
          }
          case 0xE: {
            var sub = par >>> 4;
            var val = par & 0x0F;
            if (sub === 0xA) ch.volume = Math.min(64, ch.volume + val);
            else if (sub === 0xB) ch.volume = Math.max(0, ch.volume - val);
            break;
          }
          case 0xF:
            if (par === 0) {
              this.halted = true;
            } else if (par <= 31) {
              this.speed = par;
            }
            break;
        }
      }
    };
  ModPlayer.prototype.processTickEffects = function () {
      for (var chIdx = 0; chIdx < 4; chIdx++) {
        var ch = this.channels[chIdx];
        switch (ch.effect) {
          case 0x1:
            ch.period = Math.max(113, ch.period - ch.param);
            ch.step = this.periodToStep(ch.period);
            break;
          case 0x2:
            ch.period = Math.min(856, ch.period + ch.param);
            ch.step = this.periodToStep(ch.period);
            break;
          case 0x3:
            if (ch.targetPeriod !== 0 && ch.period !== 0) {
              if (ch.period < ch.targetPeriod) {
                ch.period = Math.min(ch.targetPeriod, ch.period + ch.portaSpeed);
              } else if (ch.period > ch.targetPeriod) {
                ch.period = Math.max(ch.targetPeriod, ch.period - ch.portaSpeed);
              }
              ch.step = this.periodToStep(ch.period);
            }
            break;
          case 0x4:
            if (ch.period !== 0) {
              var speed = ch.vibParam >>> 4;
              var depth = ch.vibParam & 0x0F;
              var pos = ch.vibPos & 63;
              var sine = VIBRATO_SINE[pos & 31];
              var delta = (sine * depth) >> 7;
              var effP = pos < 32 ? ch.period + delta : ch.period - delta;
              var clamped = effP < 113 ? 113 : (effP > 856 ? 856 : effP);
              ch.step = this.periodToStep(clamped);
              ch.vibPos = (ch.vibPos + speed) & 0xFF;
            }
            break;
          case 0xA: {
            var up = ch.param >>> 4;
            var down = ch.param & 0x0F;
            if (up > 0) ch.volume = Math.min(64, ch.volume + up);
            else ch.volume = Math.max(0, ch.volume - down);
            break;
          }
          case 0xE: {
            var sub = ch.param >>> 4;
            var val = ch.param & 0x0F;
            if (sub === 0x9 && val > 0 && (this.tick % val) === 0) {
              if (this.declick && ch.lastOut !== 0) {
                ch.rampDelta = ch.lastOut;
                ch.rampRem = 32;
              }
              ch.pos = 0.0;
              ch.active =
                ch.sampleIdx >= 1 &&
                ch.sampleIdx <= 31 &&
                this.samples[ch.sampleIdx - 1].data.length > 0;
            }
            break;
          }
        }
      }
    };
  ModPlayer.prototype._mixChunk = function (outL, outR, outI16, startFrame, count) {
      var inv32768 = 1.0 / 32768.0;
      for (var f = 0; f < count; f++) {
        var left = 0;
        var right = 0;
        for (var chIdx = 0; chIdx < 4; chIdx++) {
          var ch = this.channels[chIdx];
          var sampleVal = 0;
          var hasAudio = false;
          if (ch.active && ch.sampleIdx !== 0 && ch.step !== 0.0) {
            var smp = this.samples[ch.sampleIdx - 1];
            var data = smp.data;
            var endLimit = smp.hasLoop ? smp.loopStart + smp.loopLen : data.length;
            var idx = ch.pos | 0;
            if (idx >= data.length) {
              ch.active = false;
              if (this.declick && ch.lastOut !== 0) {
                ch.rampDelta = ch.lastOut;
                ch.rampRem = 32;
              }
            } else {
              var iM1;
              if (idx > 0) {
                iM1 = (smp.hasLoop && idx === smp.loopStart) ? endLimit - 1 : idx - 1;
              } else if (smp.hasLoop && smp.loopStart === 0) {
                iM1 = endLimit - 1;
              } else {
                iM1 = 0;
              }
              var iP1 = (idx + 1 < endLimit) ? idx + 1 : (smp.hasLoop ? smp.loopStart : endLimit - 1);
              var iP2 = (iP1 + 1 < endLimit) ? iP1 + 1 : (smp.hasLoop ? smp.loopStart : endLimit - 1);
              var ym1 = data[iM1];
              var y0 = data[idx];
              var y1 = data[iP1];
              var y2 = data[iP2];
              var t = ch.pos - idx;
              var c0 = y0;
              var c1 = 0.5 * (y1 - ym1);
              var c2 = ym1 - 2.5 * y0 + 2.0 * y1 - 0.5 * y2;
              var c3 = 0.5 * (y2 - ym1) + 1.5 * (y0 - y1);
              var interp = ((c3 * t + c2) * t + c1) * t + c0;
              sampleVal = (interp * ch.volume) | 0;
              hasAudio = true;
              ch.pos += ch.step;
              if (smp.hasLoop) {
                if (ch.pos >= endLimit) {
                  var overshoot = ch.pos - endLimit;
                  ch.pos = smp.loopStart + (overshoot % smp.loopLen);
                }
              } else if (ch.pos >= data.length) {
                ch.active = false;
                if (this.declick && sampleVal !== 0) {
                  ch.rampDelta = sampleVal;
                  ch.rampRem = 32;
                }
              }
            }
          }
          if (this.declick) {
            if (ch.rampRem > 0) {
              sampleVal += (ch.rampDelta * ch.rampRem) >> 5;
              ch.rampRem--;
              hasAudio = true;
            }
            ch.lastOut = hasAudio ? sampleVal : 0;
          }
          if (!hasAudio) continue;
          if (chIdx === 0 || chIdx === 3) {
            left += (sampleVal * 3) >> 2;
            right += sampleVal >> 2;
          } else {
            right += (sampleVal * 3) >> 2;
            left += sampleVal >> 2;
          }
        }
        var l = left * 2;
        var r = right * 2;
        if (l < -32767) l = -32767;
        else if (l > 32767) l = 32767;
        if (r < -32767) r = -32767;
        else if (r > 32767) r = 32767;
        var idxOut = startFrame + f;
        if (outI16 !== null) {
          outI16[idxOut * 2] = l;
          outI16[idxOut * 2 + 1] = r;
        } else {
          outL[idxOut] = l * inv32768;
          outR[idxOut] = r * inv32768;
        }
      }
    };
  function buildModPlayerPreamble() {
    var vibArr = [];
    for (var i = 0; i < VIBRATO_SINE.length; i++) vibArr.push(VIBRATO_SINE[i]);
    var modSrc = ModPlayer.toString();
    var protoLines = [];
    if (modSrc.indexOf('class ') !== 0) {
      var keys = Object.keys(ModPlayer.prototype);
      for (var k = 0; k < keys.length; k++) {
        var name = keys[k];
        if (typeof ModPlayer.prototype[name] === 'function') {
          protoLines.push('ModPlayer.prototype.' + name + ' = ' + ModPlayer.prototype[name].toString() + ';');
        }
      }
    }
    return [
      "'use strict';",
      'var PAL_VBL_HZ = ' + PAL_VBL_HZ + ';',
      'var PAULA_PAL_CLOCK = ' + PAULA_PAL_CLOCK + ';',
      'var VIBRATO_SINE = new Uint8Array([' + vibArr.join(',') + ']);',
      makeChannel.toString(),
      modSrc,
      protoLines.join('\n'),
    ];
  }
  function buildModWorkerCode() {
    return buildModPlayerPreamble().concat([
      'var player = null;',
      'var curGen = 0;',
      'function produceChunk(chunkVbls) {',
      '  if (!player) return;',
      '  var frames = player.samplesPerTick * chunkVbls;',
      '  var outL = new Float32Array(frames);',
      '  var outR = new Float32Array(frames);',
      '  var swList = new Int32Array(chunkVbls);',
      '  var idx = 0;',
      '  player.renderStereoF32(outL, outR, function (sw) {',
      '    if (idx < chunkVbls) swList[idx++] = sw;',
      '  });',
      '  self.postMessage({',
      "    type: 'chunk', gen: curGen, vbls: idx, frames: frames,",
      '    lBuf: outL.buffer, rBuf: outR.buffer, swBuf: swList.buffer',
      '  }, [outL.buffer, outR.buffer, swList.buffer]);',
      '}',
      'self.onmessage = function (ev) {',
      '  var msg = ev.data;',
      '  if (!msg) return;',
      "  if (msg.type === 'init') {",
      '    player = new ModPlayer(new Uint8Array(msg.modBuffer), msg.sampleRate);',
      '    player.declick = true;',
      '    curGen = msg.gen | 0;',
      "    if (typeof msg.pos === 'number') player.seek(msg.pos, msg.row || 0);",
      '    if (msg.skipVbls > 0) {',
      '      var dL = new Float32Array(player.samplesPerTick * msg.skipVbls);',
      '      var dR = new Float32Array(dL.length);',
      '      player.renderStereoF32(dL, dR);',
      '    }',
      '    var n = msg.count || 0;',
      '    for (var i = 0; i < n; i++) produceChunk(msg.chunkVbls || 10);',
      "  } else if (msg.type === 'seek' && player) {",
      '    curGen = msg.gen | 0;',
      '    player.seek(msg.pos, msg.row || 0);',
      '    if (msg.skipVbls > 0) {',
      '      var dL2 = new Float32Array(player.samplesPerTick * msg.skipVbls);',
      '      var dR2 = new Float32Array(dL2.length);',
      '      player.renderStereoF32(dL2, dR2);',
      '    }',
      '    var n2 = msg.count || 0;',
      '    for (var j = 0; j < n2; j++) produceChunk(msg.chunkVbls || 10);',
      "  } else if (msg.type === 'more' && player && (msg.gen | 0) === curGen) {",
      '    var n3 = msg.count || 1;',
      '    for (var k = 0; k < n3; k++) produceChunk(msg.chunkVbls || 10);',
      '  }',
      '};',
    ]).join('\n');
  }
  function buildModPlayerWorkletCode() {
    return buildModPlayerPreamble().concat([
      'class Nexus7ModWorklet extends AudioWorkletProcessor {',
      '  constructor() {',
      '    super();',
      '    this.player = null;',
      '    this.paused = false;',
      '    this.vblBatch = [];',
      '    var self = this;',
      '    this._onVbl = function (sw) { self.vblBatch.push(sw); };',
      '    this.port.onmessage = function (ev) {',
      '      var msg = ev.data;',
      '      if (!msg) return;',
      "      if (msg.type === 'init') {",
      '        self.player = new ModPlayer(new Uint8Array(msg.modBuffer), sampleRate);',
      '        self.player.declick = true;',
      "        if (typeof msg.pos === 'number') self.player.seek(msg.pos, msg.row || 0);",
      '        self.paused = !!msg.paused;',
      "        self.port.postMessage({ type: 'ready', syncWord: self.player.syncWord() });",
      "      } else if (msg.type === 'seek' && self.player) {",
      '        self.player.seek(msg.pos, msg.row || 0);',
      "      } else if (msg.type === 'pause') {",
      '        self.paused = !!msg.paused;',
      '      }',
      '    };',
      '  }',
      '  process(_inputs, outputs) {',
      '    var out = outputs[0];',
      '    if (!out || out.length < 2) return true;',
      '    var L = out[0];',
      '    var R = out[1];',
      '    if (!this.player || this.paused) {',
      '      L.fill(0);',
      '      R.fill(0);',
      '      return true;',
      '    }',
      '    var batch = this.vblBatch;',
      '    batch.length = 0;',
      '    this.player.renderStereoF32(L, R, this._onVbl);',
      '    if (batch.length > 0) {',
      "      this.port.postMessage({ type: 'vbls', syncWords: batch.slice() });",
      '    }',
      '    return true;',
      '  }',
      '}',
      "registerProcessor('nexus7-mod-worklet', Nexus7ModWorklet);",
    ]).join('\n');
  }
    return { PAL_VBL_HZ: PAL_VBL_HZ, ModPlayer: ModPlayer, buildModWorkerCode: buildModWorkerCode, buildModPlayerWorkletCode: buildModPlayerWorkletCode };
  })();
  var PAL_VBL_HZ = __mod2.PAL_VBL_HZ, ModPlayer = __mod2.ModPlayer, buildModWorkerCode = __mod2.buildModWorkerCode, buildModPlayerWorkletCode = __mod2.buildModPlayerWorkletCode;
  var __mod3 = (function () {
  var SRC_W = 704;
  var SRC_H = 136;
  var PART01_SRC_W = SRC_W;
  var PART01_SRC_H = SRC_H;
  var ROW_BYTES = 88;
  var INTERLEAVED_STRIDE = ROW_BYTES * 2; // 0xB0 = 176 bytes
  var HALF_BUF_BYTES = INTERLEAVED_STRIDE * SRC_H; // 0x5D80 = 23,936 bytes
  var FRAME_BUF_BYTES = HALF_BUF_BYTES * 2; // 0xBB00 = 47,872 bytes
  var DLTA_STREAM1_OFFSET = 0x22CDC;
  var FONT_STRIDE = 156; // 39 glyphs * 4 bytes (32px wide)
  var FONT_H = 38;
  var CHARSET = 'abcdefghijklmnopqrstuvwxyz1234567890.,-';
  var GLYPH_WIDTHS = new Uint8Array([
    0x14, 0x14, 0x14, 0x14, 0x14, 0x14, 0x14, 0x14, 0x04, // a..i
    0x14, 0x14, 0x14, 0x15, 0x15, 0x14, 0x14, 0x14, 0x14, // j..r
    0x15, 0x14, 0x14, 0x14, 0x14, 0x15, 0x14, 0x15, 0x08, // s..z, 1
    0x15, 0x14, 0x14, 0x15, 0x14, 0x14, 0x15, 0x14, 0x14, // 2..0
    0x04, 0x06, 0x0C,                                     // . , -
  ]);
  var CREDITS = [
    { y: 0x28, spacing: 0x37, text: 'andromeda' },
    { y: 0x28, spacing: 0x28, text: 'dr.jekyll' },
    { y: 0x28, spacing: 0x28, text: 'mr.hyde' },
    { y: 0x28, spacing: 0x28, text: 'interphace' },
    { y: 0x28, spacing: 0x28, text: 'archmage' },
    { y: 0x28, spacing: 0x28, text: 'view' },
  ];
  var BLACK_ABGR = packAbgr(0, 0, 0);
  function glyphIndex(ch) {
    var idx = CHARSET.indexOf(ch);
    return idx >= 0 ? idx : 0;
  }
  function matchTag4(buf, pos, a, b, c, d) {
    return pos + 4 <= buf.length &&
      buf[pos] === a && buf[pos + 1] === b && buf[pos + 2] === c && buf[pos + 3] === d;
  }
  function blendRgbToAbgr(fromRgb, toRgb, alpha128) {
    var a = alpha128 > 128 ? 128 : alpha128;
    var inv = 128 - a;
    var r0 = (fromRgb >>> 16) & 0xFF;
    var g0 = (fromRgb >>> 8) & 0xFF;
    var b0 = fromRgb & 0xFF;
    var r1 = (toRgb >>> 16) & 0xFF;
    var g1 = (toRgb >>> 8) & 0xFF;
    var b1 = toRgb & 0xFF;
    var r = (r0 * inv + r1 * a) >>> 7;
    var g = (g0 * inv + g1 * a) >>> 7;
    var b = (b0 * inv + b1 * a) >>> 7;
    return packAbgr(r, g, b);
  }
  function blendAbgrToRgb(fromAbgr, toRgb, alpha128) {
    var a = alpha128 > 128 ? 128 : alpha128;
    var inv = 128 - a;
    var r0 = abgrR(fromAbgr);
    var g0 = abgrG(fromAbgr);
    var b0 = abgrB(fromAbgr);
    var r1 = (toRgb >>> 16) & 0xFF;
    var g1 = (toRgb >>> 8) & 0xFF;
    var b1 = toRgb & 0xFF;
    var r = (r0 * inv + r1 * a) >>> 7;
    var g = (g0 * inv + g1 * a) >>> 7;
    var b = (b0 * inv + b1 * a) >>> 7;
    return packAbgr(r, g, b);
  }
  function Part01Intro(assets) {
      this.initFrames = assets['part01_init.bin'];
      this.dltaStreams = assets['part01_dlta.bin'];
      this.fontData = assets['part01_font.bin'];
      var fadeBytes = assets['part01_fade_curve.bin'];
      this.fadeCurve = new Uint16Array(129);
      for (var i = 0; i < 129; i++) {
        this.fadeCurve[i] = readU16LE(fadeBytes, i * 2);
      }
      var palBytes = assets['part01_palettes.bin'];
      this.fgTarget = new Uint32Array(3);
      for (var i = 0; i < 3; i++) {
        this.fgTarget[i] = readU32LE(palBytes, i * 4);
      }
      this.bgTarget = new Uint32Array(16);
      for (var i = 0; i < 16; i++) {
        this.bgTarget[i] = readU32LE(palBytes, (3 + i) * 4);
      }
      this.bgBufs = [new Uint8Array(FRAME_BUF_BYTES), new Uint8Array(FRAME_BUF_BYTES)];
      this.textOverlay = new Uint8Array(SRC_W * SRC_H);
      this.textDirtyMinY = SRC_H;
      this.textDirtyMaxY = -1;
      this.textDirtyMinX = SRC_W;
      this.textDirtyMaxX = -1;
      this.palette64 = new Uint32Array(64);
      this.lineRgb = new Uint32Array(SRC_W);
      this._hasCopyWithin = typeof Uint32Array !== 'undefined' &&
        typeof Uint32Array.prototype.copyWithin === 'function';
      this.chunkySlots = new Array(16);
      this.resampSlots = new Array(16);
      this.glyphP0 = new Uint32Array(39 * FONT_H);
      this.glyphP1 = new Uint32Array(39 * FONT_H);
      for (var gi = 0; gi < 39; gi++) {
        var gOff = gi * 4;
        for (var gy = 0; gy < FONT_H; gy++) {
          this.glyphP0[gi * FONT_H + gy] = readU32BE(this.fontData, (gy * 2) * FONT_STRIDE + gOff);
          this.glyphP1[gi * FONT_H + gy] = readU32BE(this.fontData, (gy * 2 + 1) * FONT_STRIDE + gOff);
        }
      }
      this.wordLetters = [];
      this.suppressText = false;
      this._glyphSpritePix = null;
      this._sprPosX = new Float64Array(12);
      this._sprPosY = new Float64Array(12);
      this._sprObj = {
        wordIdx: 0,
        count: 0,
        opacity: 0,
        moving: false,
        letters: null,
        posX: this._sprPosX,
        posY: this._sprPosY,
        glyphs: null,
      };
      this._sampleW = 0;
      this._sampleSx = null;
      this._initCreditsScatter();
      this.reset();
    }
  Part01Intro.prototype.reset = function () {
      this.frontIdx = 0;
      this.bgBufs[0].set(this.initFrames.subarray(0, FRAME_BUF_BYTES));
      this.bgBufs[1].set(this.initFrames.subarray(FRAME_BUF_BYTES, FRAME_BUF_BYTES * 2));
      this.textOverlay.fill(0);
      this.textDirtyMinY = SRC_H;
      this.textDirtyMaxY = -1;
      this.textDirtyMinX = SRC_W;
      this.textDirtyMaxX = -1;
      this.stream0Pos = 0;
      this.stream1Pos = DLTA_STREAM1_OFFSET;
      this.vblTick = 0;
      this.halfStepToggle = false;
      this.wordIdx = 0;
      this.wordTick = 0;
      this.creditsDone = false;
      this._updatePalettes();
    };
  Part01Intro.prototype._initCreditsScatter = function () {
      var d0 = 0xAEC2, d1 = 0x3F2B, d2 = 0xE9AD, d3 = 0xA39E;
      function nextRand() {
        var s = d1 + d0; d1 = s & 0xFFFF; var x = s >>> 16;
        s = d2 + d1 + x; d2 = s & 0xFFFF; x = s >>> 16;
        s = d3 + d2 + x; d3 = s & 0xFFFF; x = s >>> 16;
        s = d0 + d3 + x; d0 = s & 0xFFFF;
        return d0;
      };
      var randDx = new Int32Array(47);
      var randDy = new Int32Array(47);
      for (var i = 0; i < 47; i++) {
        randDx[i] = (nextRand() % 0xC8) - 0x64;
        randDy[i] = (nextRand() % 0x50) - 0x28;
      }
      var rIdx = 0;
      this.wordLetters = CREDITS.map(function (cred) {
        var totalW = 0;
        for (var i = 0; i < cred.text.length; i++) {
          totalW += GLYPH_WIDTHS[glyphIndex(cred.text[i])] + cred.spacing;
        }
        totalW -= cred.spacing;
        var curX = divTrunc(704 - totalW, 2);
        var letters = [];
        for (var i = 0; i < cred.text.length; i++) {
          var g = glyphIndex(cred.text[i]);
          var sx = clamp(curX + randDx[rIdx], 0, 0x28F);
          var sy = clamp(cred.y + randDy[rIdx], 0, 0x61);
          rIdx++;
          letters.push({ glyphIdx: g, startX: sx, startY: sy, targetX: curX, targetY: cred.y });
          curX += GLYPH_WIDTHS[g] + cred.spacing;
        }
        return letters;
      });
    };
  Part01Intro.prototype.stepVbl = function () {
      this.vblTick = (this.vblTick + 1) >>> 0;
      this.halfStepToggle = !this.halfStepToggle;
      var backIdx = 1 - this.frontIdx;
      if (this.halfStepToggle) {
        this.stream0Pos = this._applyDltaHalf(
          this.bgBufs[backIdx].subarray(0, HALF_BUF_BYTES),
          this.stream0Pos,
          0
        );
      } else {
        this.stream1Pos = this._applyDltaHalf(
          this.bgBufs[backIdx].subarray(HALF_BUF_BYTES, FRAME_BUF_BYTES),
          this.stream1Pos,
          DLTA_STREAM1_OFFSET
        );
        this.frontIdx = backIdx;
      }
      if (this.vblTick >= 0x190 && !this.creditsDone) {
        this._stepCredits();
      }
      this._updatePalettes();
    };
  Part01Intro.prototype._applyDltaHalf = function (dstHalf, pos, streamStart) {
      var dlta = this.dltaStreams;
      if (matchTag4(dlta, pos, 0x45, 0x4E, 0x44, 0x50)) {
        pos = streamStart;
      }
      while (pos + 4 <= dlta.length && !matchTag4(dlta, pos, 0x44, 0x4C, 0x54, 0x41)) {
        pos += 2;
      }
      if (pos + 4 > dlta.length) return streamStart;
      pos += 4; // skip "DLTA"
      while (pos + 4 <= dlta.length && !matchTag4(dlta, pos, 0x44, 0x4C, 0x54, 0x41)) {
        var offRaw = readI16BE(dlta, pos);
        var cntRaw = readI16BE(dlta, pos + 2);
        pos += 4;
        var dstOff = offRaw > 0 ? offRaw : 0;
        if (cntRaw < 0) {
          var runLen = -cntRaw;
          var b0 = dlta[pos];
          var b1 = dlta[pos + 1];
          pos += 2;
          for (var k = 0; k < runLen; k++) {
            if (dstOff + ROW_BYTES < dstHalf.length) {
              dstHalf[dstOff] = b0;
              dstHalf[dstOff + ROW_BYTES] = b1;
            }
            dstOff += INTERLEAVED_STRIDE;
          }
        } else {
          for (var k = 0; k < cntRaw; k++) {
            var b0 = dlta[pos];
            var b1 = dlta[pos + 1];
            pos += 2;
            if (dstOff + ROW_BYTES < dstHalf.length) {
              dstHalf[dstOff] = b0;
              dstHalf[dstOff + ROW_BYTES] = b1;
            }
            dstOff += INTERLEAVED_STRIDE;
          }
        }
      }
      if (
        matchTag4(dlta, pos, 0x44, 0x4C, 0x54, 0x41) &&
        matchTag4(dlta, pos + 4, 0x45, 0x4E, 0x44, 0x50)
      ) {
        return streamStart;
      }
      return pos;
    };
  Part01Intro.prototype._clearDirtyOverlay = function () {
      if (this.textDirtyMinY <= this.textDirtyMaxY) {
        this.textOverlay.fill(0, this.textDirtyMinY * SRC_W, (this.textDirtyMaxY + 1) * SRC_W);
        this.textDirtyMinY = SRC_H;
        this.textDirtyMaxY = -1;
        this.textDirtyMinX = SRC_W;
        this.textDirtyMaxX = -1;
      }
    };
  Part01Intro.prototype._stepCredits = function () {
      this.wordTick++;
      if (this.wordTick > 0x132) {
        this.wordTick = 1;
        this.wordIdx++;
        if (this.wordIdx >= CREDITS.length) {
          this.creditsDone = true;
          this._clearDirtyOverlay();
          return;
        }
      }
      if (this.wordTick <= 0x80 && !this.suppressText) {
        this._clearDirtyOverlay();
        var t = this.wordTick;
        var letters = this.wordLetters[this.wordIdx];
        for (var i = 0; i < letters.length; i++) {
          var la = letters[i];
          var x = la.startX + divTrunc((la.targetX - la.startX) * t, 128);
          var y = la.startY + divTrunc((la.targetY - la.startY) * t, 128);
          this._blitGlyph(la.glyphIdx, x, y);
        }
      }
    };
  Part01Intro.prototype._blitGlyph = function (glyphIdx, dstX, dstY) {
      if (dstX >= SRC_W || dstX + 32 <= 0 || dstY >= SRC_H || dstY + FONT_H <= 0) return;
      var gxStart = dstX < 0 ? -dstX : 0;
      var gxEnd = dstX + 32 > SRC_W ? SRC_W - dstX : 32;
      var gyStart = dstY < 0 ? -dstY : 0;
      var gyEnd = dstY + FONT_H > SRC_H ? SRC_H - dstY : FONT_H;
      var p0Arr = this.glyphP0;
      var p1Arr = this.glyphP1;
      var gBase = glyphIdx * FONT_H;
      var overlay = this.textOverlay;
      var x0 = dstX + gxStart;
      var x1 = dstX + gxEnd - 1;
      var y0 = dstY + gyStart;
      var y1 = dstY + gyEnd - 1;
      if (x0 < this.textDirtyMinX) this.textDirtyMinX = x0;
      if (x1 > this.textDirtyMaxX) this.textDirtyMaxX = x1;
      if (y0 < this.textDirtyMinY) this.textDirtyMinY = y0;
      if (y1 > this.textDirtyMaxY) this.textDirtyMaxY = y1;
      for (var gy = gyStart; gy < gyEnd; gy++) {
        var p0 = p0Arr[gBase + gy];
        var p1 = p1Arr[gBase + gy];
        if ((p0 | p1) === 0) continue;
        var rowBase = (dstY + gy) * SRC_W + dstX;
        for (var gx = gxStart; gx < gxEnd; gx++) {
          var shift = 31 - gx;
          var val = ((p0 >>> shift) & 1) | (((p1 >>> shift) & 1) << 1);
          if (val !== 0) overlay[rowBase + gx] |= val;
        }
      }
    };
  Part01Intro.prototype._textAlphaAt = function (wt) {
      if (wt <= 0) return 0;
      if (wt <= 0x80) return this.fadeCurve[wt];
      if (wt < 0xF2) return 128;
      var drop = (wt - 0xF2) * 2;
      var rem = drop < 128 ? 128 - drop : 0;
      return this.fadeCurve[rem < 128 ? rem : 128];
    };
  Part01Intro.prototype._updatePalettes = function () {
      var bgAlpha = this.fadeCurve[this.vblTick < 128 ? this.vblTick : 128];
      var pal = this.palette64;
      for (var bg = 0; bg < 16; bg++) {
        pal[bg] = blendRgbToAbgr(0x000000, this.bgTarget[bg], bgAlpha);
      }
      if (this.suppressText) return;
      var textAlpha = 0;
      if (this.vblTick >= 0x190 && !this.creditsDone) {
        textAlpha = this._textAlphaAt(this.wordTick);
      }
      for (var fgI = 0; fgI < 3; fgI++) {
        var fgCol = this.fgTarget[fgI];
        var base = (fgI + 1) * 16;
        for (var bg = 0; bg < 16; bg++) {
          pal[base + bg] = blendAbgrToRgb(pal[bg], fgCol, textAlpha);
        }
      }
    };
  Part01Intro.prototype.getGlyphSpritePixels = function () {
      if (this._glyphSpritePix) return this._glyphSpritePix;
      var c1 = this.fgTarget[0];
      var c2 = this.fgTarget[1];
      var c3 = this.fgTarget[2];
      var colPal = new Uint32Array([
        0,
        packAbgr((c1 >>> 16) & 0xFF, (c1 >>> 8) & 0xFF, c1 & 0xFF),
        packAbgr((c2 >>> 16) & 0xFF, (c2 >>> 8) & 0xFF, c2 & 0xFF),
        packAbgr((c3 >>> 16) & 0xFF, (c3 >>> 8) & 0xFF, c3 & 0xFF),
      ]);
      var p0Arr = this.glyphP0;
      var p1Arr = this.glyphP1;
      var out = new Array(39);
      for (var gi = 0; gi < 39; gi++) {
        var pix = new Uint32Array(32 * FONT_H);
        var gBase = gi * FONT_H;
        for (var gy = 0; gy < FONT_H; gy++) {
          var p0 = p0Arr[gBase + gy];
          var p1 = p1Arr[gBase + gy];
          if ((p0 | p1) === 0) continue;
          var rowOff = gy * 32;
          for (var gx = 0; gx < 32; gx++) {
            var sh = 31 - gx;
            var v = ((p0 >>> sh) & 1) | (((p1 >>> sh) & 1) << 1);
            if (v !== 0) pix[rowOff + gx] = colPal[v];
          }
        }
        out[gi] = pix;
      }
      this._glyphSpritePix = out;
      return out;
    };
  Part01Intro.prototype.getBgStateKey = function () {
      var slot = (this.vblTick >>> 1) & 15;
      var bgAlpha = this.fadeCurve[this.vblTick < 128 ? this.vblTick : 128];
      return (bgAlpha << 4) | slot;
    };
  Part01Intro.prototype.getTextSprites = function (alpha) { if (alpha === undefined) alpha = 0;
      if (this.vblTick < 0x190 || this.creditsDone || this.wordTick === 0) return null;
      var wt = this.wordTick;
      var prevWt = wt <= 1 ? 0 : wt - 1;
      var a0 = this._textAlphaAt(prevWt);
      var a1 = this._textAlphaAt(wt);
      var opacity = (a0 + (a1 - a0) * alpha) / 128;
      if (opacity <= 0.001) return null;
      var letters = this.wordLetters[this.wordIdx];
      var count = letters.length;
      var pxArr = this._sprPosX;
      var pyArr = this._sprPosY;
      var moving = wt <= 0x80;
      if (moving) {
        var tSmooth = prevWt + alpha;
        for (var i = 0; i < count; i++) {
          var la = letters[i];
          pxArr[i] = la.startX + ((la.targetX - la.startX) * tSmooth) / 128;
          pyArr[i] = la.startY + ((la.targetY - la.startY) * tSmooth) / 128;
        }
      } else {
        for (var i = 0; i < count; i++) {
          var la = letters[i];
          pxArr[i] = la.targetX;
          pyArr[i] = la.targetY;
        }
      }
      var obj = this._sprObj;
      obj.wordIdx = this.wordIdx;
      obj.count = count;
      obj.opacity = opacity > 1 ? 1 : opacity;
      obj.moving = moving;
      obj.letters = letters;
      obj.glyphs = this.getGlyphSpritePixels();
      return obj;
    };
  Part01Intro.prototype._unpackSlot = function (slot) {
      var chunky = new Uint8Array(SRC_W * SRC_H);
      var front = this.bgBufs[this.frontIdx];
      for (var sy = 0; sy < SRC_H; sy++) {
        var half0Row = sy * INTERLEAVED_STRIDE;
        var half0P1 = half0Row + ROW_BYTES;
        var half1Row = HALF_BUF_BYTES + half0Row;
        var half1P3 = half1Row + ROW_BYTES;
        var outRow = sy * SRC_W;
        for (var bx = 0; bx < ROW_BYTES; bx++) {
          var b0 = front[half0Row + bx];
          var b1 = front[half0P1 + bx];
          var b2 = front[half1Row + bx];
          var b3 = front[half1P3 + bx];
          if ((b0 | b1 | b2 | b3) === 0) continue;
          var xBase = outRow + (bx << 3);
          chunky[xBase] = ((b0 >>> 7) & 1) | (((b1 >>> 7) & 1) << 1) | (((b2 >>> 7) & 1) << 2) | (((b3 >>> 7) & 1) << 3);
          chunky[xBase + 1] = ((b0 >>> 6) & 1) | (((b1 >>> 6) & 1) << 1) | (((b2 >>> 6) & 1) << 2) | (((b3 >>> 6) & 1) << 3);
          chunky[xBase + 2] = ((b0 >>> 5) & 1) | (((b1 >>> 5) & 1) << 1) | (((b2 >>> 5) & 1) << 2) | (((b3 >>> 5) & 1) << 3);
          chunky[xBase + 3] = ((b0 >>> 4) & 1) | (((b1 >>> 4) & 1) << 1) | (((b2 >>> 4) & 1) << 2) | (((b3 >>> 4) & 1) << 3);
          chunky[xBase + 4] = ((b0 >>> 3) & 1) | (((b1 >>> 3) & 1) << 1) | (((b2 >>> 3) & 1) << 2) | (((b3 >>> 3) & 1) << 3);
          chunky[xBase + 5] = ((b0 >>> 2) & 1) | (((b1 >>> 2) & 1) << 1) | (((b2 >>> 2) & 1) << 2) | (((b3 >>> 2) & 1) << 3);
          chunky[xBase + 6] = ((b0 >>> 1) & 1) | (((b1 >>> 1) & 1) << 1) | (((b2 >>> 1) & 1) << 2) | (((b3 >>> 1) & 1) << 3);
          chunky[xBase + 7] = (b0 & 1) | ((b1 & 1) << 1) | ((b2 & 1) << 2) | ((b3 & 1) << 3);
        }
      }
      this.chunkySlots[slot] = chunky;
      return chunky;
    };
  Part01Intro.prototype._getResampledSlot = function (slot, dstW) {
      if (this._sampleW !== dstW) {
        this._sampleW = dstW;
        this.resampSlots = new Array(16);
        var xArr = new Int16Array(dstW);
        var stepFp = ((SRC_W << 16) / (dstW || 1)) >>> 0;
        var sxFp = 0;
        for (var dx = 0; dx < dstW; dx++) {
          xArr[dx] = sxFp >>> 16;
          sxFp = (sxFp + stepFp) >>> 0;
        }
        this._sampleSx = xArr;
      }
      var resamp = this.resampSlots[slot];
      if (!resamp) {
        var chunky = this.chunkySlots[slot];
        if (!chunky) chunky = this._unpackSlot(slot);
        resamp = new Uint8Array(dstW * SRC_H);
        var sxArr = this._sampleSx;
        for (var sy = 0; sy < SRC_H; sy++) {
          var sBase = sy * SRC_W;
          var dBase = sy * dstW;
          for (var dx = 0; dx < dstW; dx++) {
            resamp[dBase + dx] = chunky[sBase + sxArr[dx]];
          }
        }
        this.resampSlots[slot] = resamp;
      }
      return resamp;
    };
  Part01Intro.prototype.warmupSlice = function (sliceIdx, width, height, scratchFb) {
      if (sliceIdx === 0) {
        this.reset();
      }
      if (sliceIdx >= 0 && sliceIdx < 16) {
        var slot = (this.vblTick >>> 1) & 15;
        this._getResampledSlot(slot, width);
        this.stepVbl();
        this.stepVbl();
        return false;
      }
      if (scratchFb) {
        var prevSuppress = this.suppressText;
        this.suppressText = false;
        this.vblTick = 0x190;
        for (var i = 0; i < 6; i++) {
          this._stepCredits();
          this._updatePalettes();
          this.render(scratchFb, width, height);
        }
        this.suppressText = prevSuppress;
      }
      this.getGlyphSpritePixels();
      this.reset();
      return true;
    };
  Part01Intro.prototype.warmup = function (width, height) {
      var scratchFb = new Uint32Array(width * height);
      for (var s = 0; s <= 16; s++) {
        this.warmupSlice(s, width, height, scratchFb);
      }
    };
  Part01Intro.prototype.render = function (outFb, width, height) {
      var dstW = width;
      var dstH = Math.min(height, ((height * SRC_H) / 256) | 0);
      var yOffset = ((height - dstH) / 2) | 0;
      if (yOffset > 0) {
        outFb.fill(BLACK_ABGR, 0, yOffset * width);
      }
      var botStart = (yOffset + dstH) * width;
      if (botStart < width * height) {
        outFb.fill(BLACK_ABGR, botStart, width * height);
      }
      var slot = (this.vblTick >>> 1) & 15;
      var resampBuf = this._getResampledSlot(slot, dstW);
      var pal = this.palette64;
      var overlay = this.textOverlay;
      var hasText = !this.suppressText &&
        this.textDirtyMinY <= this.textDirtyMaxY &&
        this.textDirtyMinX <= this.textDirtyMaxX;
      var txtMinY = this.textDirtyMinY;
      var txtMaxY = this.textDirtyMaxY;
      var sampleSx = this._sampleSx;
      var dx0 = hasText ? Math.max(0, (((this.textDirtyMinX * dstW) / SRC_W) | 0) - 1) : 0;
      var dx1 = hasText ? Math.min(dstW - 1, ((((this.textDirtyMaxX + 1) * dstW) / SRC_W) | 0) + 1) : -1;
      var cachedSy = -1;
      for (var dy = 0; dy < dstH; dy++) {
        var sy = ((dy * SRC_H) / dstH) | 0;
        var dstBase = (yOffset + dy) * width;
        if (sy === cachedSy) {
          if (this._hasCopyWithin) {
            outFb.copyWithin(dstBase, dstBase - width, dstBase);
          } else {
            outFb.set(outFb.subarray(dstBase - width, dstBase), dstBase);
          }
          continue;
        }
        cachedSy = sy;
        var rBase = sy * dstW;
        var rowHasText = hasText && sy >= txtMinY && sy <= txtMaxY;
        if (rowHasText) {
          for (var dx = 0; dx < dx0; dx++) {
            outFb[dstBase + dx] = pal[resampBuf[rBase + dx]];
          }
          var txtBase = sy * SRC_W;
          for (var dx = dx0; dx <= dx1; dx++) {
            outFb[dstBase + dx] = pal[(overlay[txtBase + sampleSx[dx]] << 4) | resampBuf[rBase + dx]];
          }
          for (var dx = dx1 + 1; dx < dstW; dx++) {
            outFb[dstBase + dx] = pal[resampBuf[rBase + dx]];
          }
        } else {
          for (var dx = 0; dx < dstW; dx++) {
            outFb[dstBase + dx] = pal[resampBuf[rBase + dx]];
          }
        }
      }
    };
    return { PART01_SRC_W: PART01_SRC_W, PART01_SRC_H: PART01_SRC_H, Part01Intro: Part01Intro };
  })();
  var PART01_SRC_W = __mod3.PART01_SRC_W, PART01_SRC_H = __mod3.PART01_SRC_H, Part01Intro = __mod3.Part01Intro;
  var __mod4 = (function () {
  var SRC_W = 704;
  var ACTIVE_X0 = 64;
  var ACTIVE_W = 640;
  var SRC_H = 256;
  var COLS = 88;
  var DEPTH_STEPS = 40;
  var ELEV_LEVELS = 32;
  var HEIGHT_LEVELS = 64;
  var LOGO_W_BYTES = 22;
  var LOGO_W = LOGO_W_BYTES * 8; // 176 HIRES px
  var LOGO_H = 74;
  var LOGO_X_BYTE = 66; // Exact verbatim `adda.w #$42` (`66*8 - 64 = 464`, flush top-right in 4:3)
  var BLACK_ABGR = packAbgr(0, 0, 0);
  var WHITE_ABGR = packAbgr(255, 255, 255);
  var GLITCH_WINDOWS = [
    [0x20, 0x120], [0x20, 0x120], [0x20, 0x120], [0x20, 0x120],
    [0x20, 0x120], [0x20, 0x120], [0x20, 0x120], [0x20, 0x120],
    [0x20, 0x120], [0x28, 0x118], [0x30, 0x110], [0x38, 0x108],
    [0x40, 0x100], [0x60, 0x0F0], [0x80, 0x0E0], [0x90, 0x0D0],
    [0xA0, 0x0C0],
  ];
  function popcount8(b) {
    var c = 0, v = b & 0xFF;
    while (v) { v &= v - 1; c++; }
    return c;
  }
  function Part02Voxel(assets) {
      var mapBytes = assets['part02_voxel_map.bin'];
      this.voxelMap = new Uint16Array(262144);
      for (var i = 0; i < 262144; i++) {
        this.voxelMap[i] = readU16LE(mapBytes, i * 2);
      }
      var sinBytes = assets['part02_sin4k.bin'];
      this.sin4k = new Int32Array(5120);
      for (var i = 0; i < 5120; i++) {
        this.sin4k[i] = readI32LE(sinBytes, i * 4);
      }
      var palBytes = assets['part02_palette.bin'];
      this.targetPalRgb = new Uint32Array(32);
      for (var i = 0; i < 32; i++) {
        var raw = readU32LE(palBytes, i * 4);
        var r4 = (raw >>> 20) & 0xF;
        var g4 = (raw >>> 12) & 0xF;
        var b4 = (raw >>> 4) & 0xF;
        this.targetPalRgb[i] = ((r4 * 0x11) << 16) | ((g4 * 0x11) << 8) | (b4 * 0x11);
      }
      this.ditherTable = new Uint8Array(4608);
      this.projTable = new Uint16Array(ELEV_LEVELS * DEPTH_STEPS * HEIGHT_LEVELS);
      this.logoPixels = new Uint8Array(LOGO_W * LOGO_H);
      this.voxelPlane = new Uint8Array(COLS * SRC_H);
      this.wideLoW = 0;
      this.wideCols = 0;
      this.widePlane = null;
      this.logoTopY = 0; // Optional vertical logo shift (`9` in browser presentation clears iPad status bar)
      this.lineRgb = new Uint32Array(SRC_W);
      this.livePal = new Uint32Array(32);
      this.rayDx = new Int32Array(COLS);
      this.rayDy = new Int32Array(COLS);
      this.wideRayDx = null;
      this.wideRayDy = null;
      this.prng = new Uint16Array([0xFDF6, 0x7EFF, 0xE803, 0xFE20]);
      this._initDitherTable();
      this._initProjTable();
      this._initLogoPixels(assets['part02_logo.bin']);
      this.reset();
    }
  Part02Voxel.prototype.reset = function () {
      this.yawAcc = 0;
      this.yawAcc3 = 0;
      this.ang0 = 0;
      this.ang1 = 0;
      this.ang2 = 0;
      this.ang3 = 0;
      this.camX = 0x01000000;
      this.camY = 0x01000000;
      this.dirX = 0;
      this.dirY = 0;
      this.prevCamX = this.camX;
      this.prevCamY = this.camY;
      this.prevYawAcc = 0;
      this.hasPrevVoxel = false;
      this.voxelVbl = 0;
      this.glitchVbl = 0;
      this.flashWhite = false;
      this.voxelDirty = false;
      this.wideDirty = false;
      this.voxelPlane.fill(0);
      if (this.widePlane) this.widePlane.fill(0);
      this._updatePalette();
    };
  Part02Voxel.prototype._nextRand = function () {
      var p = this.prng;
      var r0 = p[0], r1 = p[1], r2 = p[2], r3 = p[3];
      var s = r1 + r0; r1 = s & 0xFFFF; var x = s >>> 16;
      s = r2 + r1 + x; r2 = s & 0xFFFF; x = s >>> 16;
      s = r3 + r2 + x; r3 = s & 0xFFFF; x = s >>> 16;
      s = r0 + r3 + x; r0 = s & 0xFFFF;
      p[0] = r0; p[1] = r1; p[2] = r2; p[3] = r3;
      return r0;
    };
  Part02Voxel.prototype._initDitherTable = function () {
      this.ditherTable.fill(0xFF);
      var idx = 0;
      for (var targetBits = 1; targetBits <= 8; targetBits++) {
        for (var count = 0; count < 513; count++) {
          var mask = 0;
          while (popcount8(mask) < targetBits) {
            var rot = this._nextRand() & 7;
            var bit = ((1 >>> rot) | (1 << ((8 - rot) & 7))) & 0xFF;
            mask |= bit;
          }
          this.ditherTable[idx++] = mask;
        }
      }
    };
  Part02Voxel.prototype._initProjTable = function () {
      var pt = this.projTable;
      for (var elev = 0; elev < ELEV_LEVELS; elev++) {
        var d3 = 0x5DC + elev * 0x28;
        for (var step = 0; step < DEPTH_STEPS; step++) {
          var d7 = 39 - step;
          var d5 = 5 + step;
          var d0 = (((d7 * 0x82) / 0x27) | 0) + 0x64;
          var d6 = ((d3 / d5) | 0) + 0x6A;
          var base = (elev * DEPTH_STEPS + step) * HEIGHT_LEVELS;
          for (var h = 0; h < HEIGHT_LEVELS; h++) {
            var y = d6 - ((h * d0) >> 6);
            if (y < 0) y = 0;
            if (y > 256) y = 257;
            pt[base + h] = y;
          }
        }
      }
    };
  Part02Voxel.prototype._initLogoPixels = function (logoBytes) {
      var planeBytes = LOGO_W_BYTES * LOGO_H;
      for (var y = 0; y < LOGO_H; y++) {
        for (var x = 0; x < LOGO_W; x++) {
          var bx = x >> 3;
          var shift = 7 - (x & 7);
          var col = 0;
          for (var p = 0; p < 5; p++) {
            var bit = (logoBytes[p * planeBytes + y * LOGO_W_BYTES + bx] >>> shift) & 1;
            col |= bit << p;
          }
          this.logoPixels[y * LOGO_W + x] = col;
        }
      }
    };
  Part02Voxel.prototype.stepGlitchVbl = function () {
      if (this.glitchVbl < GLITCH_WINDOWS.length) {
        this.glitchVbl++;
      }
    };
  Part02Voxel.prototype.stepVoxelVbl = function (syncWord) {
      this.voxelVbl = (this.voxelVbl + 1) >>> 0;
      this.ang0 = (this.ang0 - 26) & 0xFFFF;
      this.ang1 = (this.ang1 + 41) & 0xFFFF;
      this.ang2 = (this.ang2 - 98) & 0xFFFF;
      this.ang3 = (this.ang3 - 32) & 0xFFFF;
      this.flashWhite = syncWord >= 0x0709;
      this._updatePalette();
      var s0 = this.sin4k[(this.ang0 >>> 2) & 0x0FFF];
      var s1 = this.sin4k[(this.ang1 >>> 2) & 0x0FFF];
      var s2 = this.sin4k[(this.ang2 >>> 2) & 0x0FFF];
      var s3 = this.sin4k[(this.ang3 >>> 2) & 0x0FFF];
      var oldCamX = this.camX;
      var oldCamY = this.camY;
      var oldYawAcc = this.yawAcc;
      this.camX = ((s0 << 7) + 0x01000000) | 0;
      this.camY = ((s1 << 7) + 0x01000000) | 0;
      this.yawAcc3 = (this.yawAcc3 + (((s2 + s3) | 0) >> 8)) | 0;
      this.yawAcc = divTrunc(this.yawAcc3, 3);
      if (!this.hasPrevVoxel) {
        this.prevCamX = this.camX;
        this.prevCamY = this.camY;
        this.prevYawAcc = this.yawAcc;
        this.hasPrevVoxel = true;
      } else {
        this.prevCamX = oldCamX;
        this.prevCamY = oldCamY;
        this.prevYawAcc = oldYawAcc;
      }
      var yawIdx = (this.yawAcc >>> 2) & 0x0FFF;
      this.dirX = this.sin4k[yawIdx];
      this.dirY = this.sin4k[yawIdx + 1024];
      this.voxelDirty = true;
      this.wideDirty = true;
    };
  Part02Voxel.prototype._updatePalette = function () {
      if (this.flashWhite) {
        this.livePal.fill(WHITE_ABGR);
        return;
      }
      var t = this.voxelVbl < 32 ? this.voxelVbl : 32;
      for (var i = 0; i < 32; i++) {
        var target = this.targetPalRgb[i];
        var tr = (target >>> 16) & 0xFF;
        var tg = (target >>> 8) & 0xFF;
        var tb = target & 0xFF;
        var r = clamp((((tr - 255) * t) >> 5) + 255, 0, 255);
        var g = clamp((((tg - 255) * t) >> 5) + 255, 0, 255);
        var b = clamp((((tb - 255) * t) >> 5) + 255, 0, 255);
        this.livePal[i] = packAbgr(r, g, b);
      }
    };
  Part02Voxel.prototype._buildRayFan = function () {
      var sx = this.dirX >> 6;
      var sy = this.dirY >> 6;
      var rdx = this.rayDx;
      var rdy = this.rayDy;
      var d0 = 0, d1 = 0, d2 = this.dirY, d3 = (-this.dirX) | 0;
      for (var k = 0; k < 44; k++) {
        d0 = (d0 + sx) | 0;
        d1 = (d1 + sy) | 0;
        d2 = (d2 + sx + sx) | 0;
        d3 = (d3 + sy + sy) | 0;
        rdx[44 + k] = ((d2 - d0) << 1) | 0;
        rdy[44 + k] = ((d3 - d1) << 1) | 0;
      }
      d0 = 0; d1 = 0; d2 = this.dirY; d3 = (-this.dirX) | 0;
      for (var k = 0; k < 44; k++) {
        d0 = (d0 - sx) | 0;
        d1 = (d1 - sy) | 0;
        d2 = (d2 - sx - sx) | 0;
        d3 = (d3 - sy - sy) | 0;
        rdx[43 - k] = ((d2 - d0) << 1) | 0;
        rdy[43 - k] = ((d3 - d1) << 1) | 0;
      }
    };
  Part02Voxel.prototype._raycastVoxelPlane = function () {
      var plane = this.voxelPlane;
      plane.fill(0);
      var stepX = divTrunc(this.dirX, 3);
      var stepY = divTrunc(this.dirY, 3);
      var originX = (this.camX - Math.imul(this.dirX, 14)) | 0;
      var originY = (this.camY - Math.imul(this.dirY, 14)) | 0;
      var camMx = (originX >>> 16) & 511;
      var camMy = (originY >>> 16) & 511;
      var camH = this.voxelMap[(camMy << 9) | camMx] & 0xFF;
      var elevRaw = camH >> 1;
      var elev = elevRaw > ELEV_LEVELS - 1 ? ELEV_LEVELS - 1 : elevRaw;
      var projBase = elev * DEPTH_STEPS * HEIGHT_LEVELS;
      var vmap = this.voxelMap;
      var pt = this.projTable;
      var dith = this.ditherTable;
      var dithMax = dith.length - 1;
      var rdxArr = this.rayDx;
      var rdyArr = this.rayDy;
      for (var col = 0; col < COLS; col++) {
        var horizonY = SRC_H;
        var rx = originX;
        var ry = originY;
        var rdx = rdxArr[col];
        var rdy = rdyArr[col];
        for (var step = 0; step < DEPTH_STEPS; step++) {
          rx = (rx + rdx) | 0;
          ry = (ry + rdy) | 0;
          var mx = (rx >>> 16) & 511;
          var my = (ry >>> 16) & 511;
          var sample = vmap[(my << 9) | mx];
          var h = sample & 0x3F;
          var sy = pt[projBase + step * HEIGHT_LEVELS + h];
          if (sy === 0) break;
          if (sy < horizonY) {
            var dithIdx = sample < dithMax ? sample : dithMax;
            for (var y = sy; y < horizonY; y++) {
              plane[y * COLS + col] = dith[dithIdx];
              if (dithIdx < dithMax) dithIdx++;
            }
            horizonY = sy;
          }
        }
        originX = (originX + stepX) | 0;
        originY = (originY + stepY) | 0;
      }
    };
  Part02Voxel.prototype._ensureWideCols = function (wCols) {
      if (this.wideCols === wCols && this.widePlane) return;
      this.wideCols = wCols;
      this.widePlane = new Uint8Array(wCols * SRC_H);
      this.wideRayDx = new Int32Array(wCols);
      this.wideRayDy = new Int32Array(wCols);
      this.wideDirty = true;
    };
  Part02Voxel.prototype._buildWideRayFan = function (wCols) {
      var sx = this.dirX >> 6;
      var sy = this.dirY >> 6;
      var rdx = this.wideRayDx;
      var rdy = this.wideRayDy;
      var colOffset = ((wCols - 80) >>> 1) - 8;
      var mid = 44 + colOffset; // `col = 44`
      var d0 = 0, d1 = 0, d2 = this.dirY, d3 = (-this.dirX) | 0;
      var rightN = wCols - mid;
      for (var k = 0; k < rightN; k++) {
        d0 = (d0 + sx) | 0;
        d1 = (d1 + sy) | 0;
        d2 = (d2 + sx + sx) | 0;
        d3 = (d3 + sy + sy) | 0;
        rdx[mid + k] = ((d2 - d0) << 1) | 0;
        rdy[mid + k] = ((d3 - d1) << 1) | 0;
      }
      d0 = 0; d1 = 0; d2 = this.dirY; d3 = (-this.dirX) | 0;
      for (var k = 0; k < mid; k++) {
        d0 = (d0 - sx) | 0;
        d1 = (d1 - sy) | 0;
        d2 = (d2 - sx - sx) | 0;
        d3 = (d3 - sy - sy) | 0;
        rdx[mid - 1 - k] = ((d2 - d0) << 1) | 0;
        rdy[mid - 1 - k] = ((d3 - d1) << 1) | 0;
      }
    };
  Part02Voxel.prototype._raycastWidePlane = function (wCols) {
      var plane = this.widePlane;
      plane.fill(0);
      var stepX = divTrunc(this.dirX, 3);
      var stepY = divTrunc(this.dirY, 3);
      var baseOriginX = (this.camX - Math.imul(this.dirX, 14)) | 0;
      var baseOriginY = (this.camY - Math.imul(this.dirY, 14)) | 0;
      var camMx = (baseOriginX >>> 16) & 511;
      var camMy = (baseOriginY >>> 16) & 511;
      var camH = this.voxelMap[(camMy << 9) | camMx] & 0xFF;
      var elevRaw = camH >> 1;
      var elev = elevRaw > ELEV_LEVELS - 1 ? ELEV_LEVELS - 1 : elevRaw;
      var projBase = elev * DEPTH_STEPS * HEIGHT_LEVELS;
      var colOffset = ((wCols - 80) >>> 1) - 8;
      var originX = (baseOriginX - Math.imul(stepX, colOffset)) | 0;
      var originY = (baseOriginY - Math.imul(stepY, colOffset)) | 0;
      var vmap = this.voxelMap;
      var pt = this.projTable;
      var dith = this.ditherTable;
      var dithMax = dith.length - 1;
      var rdxArr = this.wideRayDx;
      var rdyArr = this.wideRayDy;
      for (var col = 0; col < wCols; col++) {
        var horizonY = SRC_H;
        var rx = originX;
        var ry = originY;
        var rdx = rdxArr[col];
        var rdy = rdyArr[col];
        for (var step = 0; step < DEPTH_STEPS; step++) {
          rx = (rx + rdx) | 0;
          ry = (ry + rdy) | 0;
          var mx = (rx >>> 16) & 511;
          var my = (ry >>> 16) & 511;
          var sample = vmap[(my << 9) | mx];
          var h = sample & 0x3F;
          var sy = pt[projBase + step * HEIGHT_LEVELS + h];
          if (sy === 0) break;
          if (sy < horizonY) {
            var dithIdx = sample < dithMax ? sample : dithMax;
            for (var y = sy; y < horizonY; y++) {
              plane[y * wCols + col] = dith[dithIdx];
              if (dithIdx < dithMax) dithIdx++;
            }
            horizonY = sy;
          }
        }
        originX = (originX + stepX) | 0;
        originY = (originY + stepY) | 0;
      }
    };
  Part02Voxel.prototype.renderGlitch = function (p1, outFb, width, height) {
      outFb.fill(BLACK_ABGR, 0, width * height);
      var winIdx = Math.min(this.glitchVbl, GLITCH_WINDOWS.length - 1);
      var win = GLITCH_WINDOWS[winIdx];
      var winY0 = win[0];
      var winY1 = win[1];
      var front = p1.bgBufs[p1.frontIdx];
      var pal = p1.palette64;
      var lineRgb = this.lineRgb;
      var stepFp = ((SRC_W << 16) / (width || 1)) >>> 0;
      var yPal = winY0;
      while (yPal < winY1) {
        var sliceH = (this._nextRand() & 0x0F) + 1;
        var srcRowBase = this._nextRand() % 0x68;
        var byteJitter = this._nextRand() & 2;
        for (var dyS = 0; dyS < sliceH && yPal + dyS < winY1; dyS++) {
          var palLine = yPal + dyS;
          if (palLine < 0x2C) continue;
          var amY = palLine - 0x2C;
          if (amY >= SRC_H) continue;
          var sy = (srcRowBase + dyS) % PART01_SRC_H;
          var half0Row = sy * 176 + byteJitter;
          var half1Row = 0x5D80 + half0Row;
          var x = 0;
          for (var bx = 0; bx < 88; bx++) {
            var o0 = Math.min(half0Row + bx, 0x5D80 - 89);
            var o1 = Math.min(half1Row + bx, front.length - 89);
            var p0 = front[o0];
            var p1b = front[o0 + 88];
            var p2 = front[o1];
            var p3 = front[o1 + 88];
            for (var shift = 7; shift >= 0; shift--) {
              var idx =
                ((p0 >>> shift) & 1) |
                (((p1b >>> shift) & 1) << 1) |
                (((p2 >>> shift) & 1) << 2) |
                (((p3 >>> shift) & 1) << 3);
              lineRgb[x++] = pal[idx];
            }
          }
          var dstY0 = ((amY * height) / SRC_H) | 0;
          var dstY1 = Math.min(height, Math.max(dstY0 + 1, (((amY + 1) * height) / SRC_H) | 0));
          for (var dy = dstY0; dy < dstY1; dy++) {
            var base = dy * width;
            var sxFp = 0;
            for (var dx = 0; dx < width; dx++) {
              outFb[base + dx] = lineRgb[sxFp >>> 16];
              sxFp = (sxFp + stepFp) >>> 0;
            }
          }
        }
        var gapH = (this._nextRand() & 0x0F) + 1;
        yPal += sliceH + gapH;
      }
    };
  Part02Voxel.prototype.renderVoxel = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      var a = (alpha > 0 && alpha < 1 && this.hasPrevVoxel && !this.flashWhite) ? alpha : 0;
      var origCamX = this.camX;
      var origCamY = this.camY;
      var origDirX = this.dirX;
      var origDirY = this.dirY;
      if (a > 0) {
        var interpYaw = (this.prevYawAcc + Math.round((this.yawAcc - this.prevYawAcc) * a)) | 0;
        var yawIdx = (interpYaw >>> 2) & 0x0FFF;
        this.camX = (this.prevCamX + Math.round((this.camX - this.prevCamX) * a)) | 0;
        this.camY = (this.prevCamY + Math.round((this.camY - this.prevCamY) * a)) | 0;
        this.dirX = this.sin4k[yawIdx];
        this.dirY = this.sin4k[yawIdx + 1024];
        this.voxelDirty = true;
        this.wideDirty = true;
      }
      var skyCol = this.livePal[31];
      var voxelCol = this.livePal[0];
      var pal = this.livePal;
      var logo = this.logoPixels;
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var wCols = wt.loW >>> 2;
        this._ensureWideCols(wCols);
        if (this.wideDirty) {
          this.wideDirty = false;
          this._buildWideRayFan(wCols);
          this._raycastWidePlane(wCols);
        }
        if (a > 0) {
          this.camX = origCamX; this.camY = origCamY;
          this.dirX = origDirX; this.dirY = origDirY;
          this.voxelDirty = true; this.wideDirty = true;
        }
        var plane = this.widePlane;
        var logoXByte = wCols - LOGO_W_BYTES;
        var logoY = this.logoTopY | 0;
        if (wt.hires) {
          for (var sy = 0; sy < SRC_H; sy++) {
            var planeOff = sy * wCols;
            var dstBase = sy * width;
            var ly = sy - logoY;
            var inLogoY = ly >= 0 && ly < LOGO_H;
            var logoRow = inLogoY ? ly * LOGO_W : 0;
            for (var wx = 0; wx < wCols; wx++) {
              var vbyte = plane[planeOff + wx];
              var dxBase = dstBase + (wx << 3);
              if (inLogoY && wx >= logoXByte && wx < logoXByte + LOGO_W_BYTES) {
                var lOff = logoRow + ((wx - logoXByte) << 3);
                for (var bitI = 0; bitI < 8; bitI++) {
                  var lcol = logo[lOff + bitI];
                  outFb[dxBase + bitI] = lcol !== 0
                    ? pal[lcol]
                    : (((vbyte >>> (7 - bitI)) & 1) !== 0 ? voxelCol : skyCol);
                }
              } else if (vbyte === 0) {
                outFb[dxBase] = skyCol; outFb[dxBase + 1] = skyCol;
                outFb[dxBase + 2] = skyCol; outFb[dxBase + 3] = skyCol;
                outFb[dxBase + 4] = skyCol; outFb[dxBase + 5] = skyCol;
                outFb[dxBase + 6] = skyCol; outFb[dxBase + 7] = skyCol;
              } else if (vbyte === 0xFF) {
                outFb[dxBase] = voxelCol; outFb[dxBase + 1] = voxelCol;
                outFb[dxBase + 2] = voxelCol; outFb[dxBase + 3] = voxelCol;
                outFb[dxBase + 4] = voxelCol; outFb[dxBase + 5] = voxelCol;
                outFb[dxBase + 6] = voxelCol; outFb[dxBase + 7] = voxelCol;
              } else {
                outFb[dxBase]     = (vbyte & 0x80) !== 0 ? voxelCol : skyCol;
                outFb[dxBase + 1] = (vbyte & 0x40) !== 0 ? voxelCol : skyCol;
                outFb[dxBase + 2] = (vbyte & 0x20) !== 0 ? voxelCol : skyCol;
                outFb[dxBase + 3] = (vbyte & 0x10) !== 0 ? voxelCol : skyCol;
                outFb[dxBase + 4] = (vbyte & 0x08) !== 0 ? voxelCol : skyCol;
                outFb[dxBase + 5] = (vbyte & 0x04) !== 0 ? voxelCol : skyCol;
                outFb[dxBase + 6] = (vbyte & 0x02) !== 0 ? voxelCol : skyCol;
                outFb[dxBase + 7] = (vbyte & 0x01) !== 0 ? voxelCol : skyCol;
              }
            }
          }
          return;
        }
        for (var sy = 0; sy < SRC_H; sy++) {
          var planeOff = sy * wCols;
          var dstBase = sy * width;
          var ly = sy - logoY;
          var inLogoY = ly >= 0 && ly < LOGO_H;
          var logoRow = inLogoY ? ly * LOGO_W : 0;
          for (var wx = 0; wx < wCols; wx++) {
            var vbyte = plane[planeOff + wx];
            var dxBase = dstBase + (wx << 2);
            if (inLogoY && wx >= logoXByte && wx < logoXByte + LOGO_W_BYTES) {
              var lOff = logoRow + ((wx - logoXByte) << 3);
              var l0 = logo[lOff], l1 = logo[lOff + 2], l2 = logo[lOff + 4], l3 = logo[lOff + 6];
              outFb[dxBase]     = l0 !== 0 ? pal[l0] : ((vbyte & 0x80) !== 0 ? voxelCol : skyCol);
              outFb[dxBase + 1] = l1 !== 0 ? pal[l1] : ((vbyte & 0x20) !== 0 ? voxelCol : skyCol);
              outFb[dxBase + 2] = l2 !== 0 ? pal[l2] : ((vbyte & 0x08) !== 0 ? voxelCol : skyCol);
              outFb[dxBase + 3] = l3 !== 0 ? pal[l3] : ((vbyte & 0x02) !== 0 ? voxelCol : skyCol);
            } else if (vbyte === 0) {
              outFb[dxBase] = skyCol; outFb[dxBase + 1] = skyCol;
              outFb[dxBase + 2] = skyCol; outFb[dxBase + 3] = skyCol;
            } else if (vbyte === 0xFF) {
              outFb[dxBase] = voxelCol; outFb[dxBase + 1] = voxelCol;
              outFb[dxBase + 2] = voxelCol; outFb[dxBase + 3] = voxelCol;
            } else {
              outFb[dxBase]     = (vbyte & 0x80) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 1] = (vbyte & 0x20) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 2] = (vbyte & 0x08) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 3] = (vbyte & 0x02) !== 0 ? voxelCol : skyCol;
            }
          }
        }
        return;
      }
      if (this.voxelDirty) {
        this.voxelDirty = false;
        this._buildRayFan();
        this._raycastVoxelPlane();
      }
      if (a > 0) {
        this.camX = origCamX; this.camY = origCamY;
        this.dirX = origDirX; this.dirY = origDirY;
        this.voxelDirty = true; this.wideDirty = true;
      }
      var plane = this.voxelPlane;
      var logoY = this.logoTopY | 0;
      if (width === ACTIVE_W && height === SRC_H) {
        for (var sy = 0; sy < SRC_H; sy++) {
          var planeOff = sy * COLS;
          var dstBase = sy * ACTIVE_W;
          var ly = sy - logoY;
          var inLogoY = ly >= 0 && ly < LOGO_H;
          var logoRow = inLogoY ? ly * LOGO_W : 0;
          for (var bx = 8; bx < COLS; bx++) {
            var vbyte = plane[planeOff + bx];
            var dxBase = dstBase + ((bx - 8) << 3);
            if (inLogoY && bx >= LOGO_X_BYTE && bx < LOGO_X_BYTE + LOGO_W_BYTES) {
              var lOff = logoRow + ((bx - LOGO_X_BYTE) << 3);
              for (var bitI = 0; bitI < 8; bitI++) {
                var lcol = logo[lOff + bitI];
                outFb[dxBase + bitI] = lcol !== 0
                  ? pal[lcol]
                  : (((vbyte >>> (7 - bitI)) & 1) !== 0 ? voxelCol : skyCol);
              }
            } else if (vbyte === 0) {
              outFb[dxBase] = skyCol; outFb[dxBase + 1] = skyCol;
              outFb[dxBase + 2] = skyCol; outFb[dxBase + 3] = skyCol;
              outFb[dxBase + 4] = skyCol; outFb[dxBase + 5] = skyCol;
              outFb[dxBase + 6] = skyCol; outFb[dxBase + 7] = skyCol;
            } else if (vbyte === 0xFF) {
              outFb[dxBase] = voxelCol; outFb[dxBase + 1] = voxelCol;
              outFb[dxBase + 2] = voxelCol; outFb[dxBase + 3] = voxelCol;
              outFb[dxBase + 4] = voxelCol; outFb[dxBase + 5] = voxelCol;
              outFb[dxBase + 6] = voxelCol; outFb[dxBase + 7] = voxelCol;
            } else {
              outFb[dxBase]     = (vbyte & 0x80) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 1] = (vbyte & 0x40) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 2] = (vbyte & 0x20) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 3] = (vbyte & 0x10) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 4] = (vbyte & 0x08) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 5] = (vbyte & 0x04) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 6] = (vbyte & 0x02) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 7] = (vbyte & 0x01) !== 0 ? voxelCol : skyCol;
            }
          }
        }
        return;
      }
      if (width === 320 && height === SRC_H) {
        for (var sy = 0; sy < SRC_H; sy++) {
          var planeOff = sy * COLS;
          var dstBase = sy * 320;
          var ly = sy - logoY;
          var inLogoY = ly >= 0 && ly < LOGO_H;
          var logoRow = inLogoY ? ly * LOGO_W : 0;
          for (var bx = 8; bx < COLS; bx++) {
            var vbyte = plane[planeOff + bx];
            var dxBase = dstBase + ((bx - 8) << 2);
            if (inLogoY && bx >= LOGO_X_BYTE && bx < LOGO_X_BYTE + LOGO_W_BYTES) {
              var lOff = logoRow + ((bx - LOGO_X_BYTE) << 3);
              var l0 = logo[lOff], l1 = logo[lOff + 2], l2 = logo[lOff + 4], l3 = logo[lOff + 6];
              outFb[dxBase]     = l0 !== 0 ? pal[l0] : ((vbyte & 0x80) !== 0 ? voxelCol : skyCol);
              outFb[dxBase + 1] = l1 !== 0 ? pal[l1] : ((vbyte & 0x20) !== 0 ? voxelCol : skyCol);
              outFb[dxBase + 2] = l2 !== 0 ? pal[l2] : ((vbyte & 0x08) !== 0 ? voxelCol : skyCol);
              outFb[dxBase + 3] = l3 !== 0 ? pal[l3] : ((vbyte & 0x02) !== 0 ? voxelCol : skyCol);
            } else if (vbyte === 0) {
              outFb[dxBase] = skyCol; outFb[dxBase + 1] = skyCol;
              outFb[dxBase + 2] = skyCol; outFb[dxBase + 3] = skyCol;
            } else if (vbyte === 0xFF) {
              outFb[dxBase] = voxelCol; outFb[dxBase + 1] = voxelCol;
              outFb[dxBase + 2] = voxelCol; outFb[dxBase + 3] = voxelCol;
            } else {
              outFb[dxBase]     = (vbyte & 0x80) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 1] = (vbyte & 0x20) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 2] = (vbyte & 0x08) !== 0 ? voxelCol : skyCol;
              outFb[dxBase + 3] = (vbyte & 0x02) !== 0 ? voxelCol : skyCol;
            }
          }
        }
        return;
      }
      var lineRgb = this.lineRgb;
      var stepFp = ((ACTIVE_W << 16) / (width || 1)) >>> 0;
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * SRC_H) / height) | 0;
        var planeOff = sy * COLS;
        var ly = sy - logoY;
        var inLogoY = ly >= 0 && ly < LOGO_H;
        var x = 0;
        for (var bx = 0; bx < COLS; bx++) {
          var vbyte = plane[planeOff + bx];
          if (inLogoY && bx >= LOGO_X_BYTE && bx < LOGO_X_BYTE + LOGO_W_BYTES) {
            var lOff = ly * LOGO_W + (bx - LOGO_X_BYTE) * 8;
            for (var bitI = 0; bitI < 8; bitI++) {
              var lcol = logo[lOff + bitI];
              if (lcol !== 0) {
                lineRgb[x++] = pal[lcol];
              } else {
                lineRgb[x++] = ((vbyte >>> (7 - bitI)) & 1) !== 0 ? voxelCol : skyCol;
              }
            }
          } else {
            for (var shift = 7; shift >= 0; shift--) {
              lineRgb[x++] = ((vbyte >>> shift) & 1) !== 0 ? voxelCol : skyCol;
            }
          }
        }
        var dstBase = dy * width;
        var sxFp = (ACTIVE_X0 << 16) >>> 0;
        for (var dx = 0; dx < width; dx++) {
          outFb[dstBase + dx] = lineRgb[sxFp >>> 16];
          sxFp = (sxFp + stepFp) >>> 0;
        }
      }
    };
    return { SRC_W: SRC_W, ACTIVE_X0: ACTIVE_X0, ACTIVE_W: ACTIVE_W, SRC_H: SRC_H, Part02Voxel: Part02Voxel };
  })();
  var SRC_W = __mod4.SRC_W, ACTIVE_X0 = __mod4.ACTIVE_X0, ACTIVE_W = __mod4.ACTIVE_W, SRC_H = __mod4.SRC_H, Part02Voxel = __mod4.Part02Voxel;
  var __mod5 = (function () {
  var SRC_W = 320;
  var SRC_H = 256;
  function Part03Title(assets) {
      this.pixels = assets['part03_title_pixels.bin'];
      var palBytes = assets['part03_palette.bin'];
      this.targetPalRgb = new Uint32Array(256);
      for (var i = 0; i < 256; i++) {
        this.targetPalRgb[i] = readU32LE(palBytes, i * 4);
      }
      this.lineShift = new Int16Array(SRC_H);
      this.livePal = new Uint32Array(256);
      this.lineRgb = new Uint32Array(SRC_W);
      this.prng = new Uint16Array(3);
      this.reset();
    }
  Part03Title.prototype.reset = function () {
      this.fadeIn = 0;
      this.fadeOut = 64;
      this.lineShift.fill(0);
      this.prng[0] = 0xFDEA;
      this.prng[1] = 0x0921;
      this.prng[2] = 0xD1A9;
      this._applyFade(0xFF, 0);
    };
  Part03Title.prototype.stepVbl = function (syncWord) {
      if (this.fadeIn <= 64) {
        this._applyFade(0xFF, this.fadeIn);
        this.fadeIn++;
      }
      if (syncWord >= 0x0733 && this.fadeOut >= 0) {
        this._updateShatterLines();
        this._applyFade(0x00, this.fadeOut);
        this.fadeOut--;
      }
    };
  Part03Title.prototype._updateShatterLines = function () {
      var amp = 64 - this.fadeOut;
      var d0 = this.prng[0];
      var d1 = this.prng[1];
      var d2 = this.prng[2];
      for (var y = 0; y < SRC_H; y++) {
        var raw = (d0 & 0x3F) - 32;
        this.lineShift[y] = (raw * amp) >> 6;
        var s = d1 + d0; d1 = s & 0xFFFF; var x = s >>> 16;
        s = d2 + d1 + x; d2 = s & 0xFFFF; x = s >>> 16;
        s = d0 + d2 + x; d0 = s & 0xFFFF;
      }
      this.prng[0] = d0;
      this.prng[1] = d1;
      this.prng[2] = d2;
    };
  Part03Title.prototype._applyFade = function (baseChannel, tIn) {
      var t = tIn > 64 ? 64 : tIn;
      var target = this.targetPalRgb;
      var live = this.livePal;
      for (var i = 0; i < 256; i++) {
        var c = target[i];
        var tr = (c >>> 16) & 0xFF;
        var tg = (c >>> 8) & 0xFF;
        var tb = c & 0xFF;
        var r = clamp((((tr - baseChannel) * t) >> 6) + baseChannel, 0, 255);
        var g = clamp((((tg - baseChannel) * t) >> 6) + baseChannel, 0, 255);
        var b = clamp((((tb - baseChannel) * t) >> 6) + baseChannel, 0, 255);
        live[i] = packAbgr(r, g, b);
      }
    };
  Part03Title.prototype.render = function (outFb, width, height) {
      var pixels = this.pixels;
      var pal = this.livePal;
      var bgCol = pal[0];
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var hires = wt.hires;
        var loW = wt.loW;
        var padLo = wt.padLo;
        for (var sy = 0; sy < SRC_H; sy++) {
          var rowOff = sy * SRC_W;
          var dstBase = sy * width;
          var shift = this.lineShift[sy];
          var xStart = padLo + shift;
          var xEnd = xStart + SRC_W;
          outFb.fill(bgCol, dstBase, dstBase + width);
          var lo0 = xStart < 0 ? 0 : xStart;
          var lo1 = xEnd > loW ? loW : xEnd;
          if (hires) {
            for (var lx = lo0; lx < lo1; lx++) {
              var c = pal[pixels[rowOff + (lx - xStart)]];
              var dx = dstBase + (lx << 1);
              outFb[dx] = c;
              outFb[dx + 1] = c;
            }
          } else {
            for (var lx = lo0; lx < lo1; lx++) {
              outFb[dstBase + lx] = pal[pixels[rowOff + (lx - xStart)]];
            }
          }
        }
        return;
      }
      var lineRgb = this.lineRgb;
      var stepX = ((SRC_W << 16) / (width || 1)) >>> 0;
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * SRC_H) / height) | 0;
        var rowOff = sy * SRC_W;
        var shift = this.lineShift[sy];
        for (var sx = 0; sx < SRC_W; sx++) {
          var srcX = sx - shift;
          lineRgb[sx] = (srcX >= 0 && srcX < SRC_W) ? pal[pixels[rowOff + srcX]] : bgCol;
        }
        var dstBase = dy * width;
        var sxFp = 0;
        for (var dx = 0; dx < width; dx++) {
          outFb[dstBase + dx] = lineRgb[sxFp >>> 16];
          sxFp = (sxFp + stepX) >>> 0;
        }
      }
    };
    return { Part03Title: Part03Title };
  })();
  var Part03Title = __mod5.Part03Title;
  var __mod6 = (function () {
  var SRC_W = 320;
  var SRC_H = 256;
  var SPH_W = 208;
  var SPH_H = 200;
  var SPH_CX = 100;
  var SPH_CY = 100;
  var SPH_R2 = 10000;
  function Part04Sphere(assets) {
      this.bgPixels = assets['part04_bg.bin'];
      this.sphereShade = assets['part04_sphere_shade.bin'];
      var palBytes = assets['part04_palette.bin'];
      this.frontPal = new Uint32Array(16);
      for (var i = 0; i < 16; i++) {
        this.frontPal[i] = xrgbToAbgr(readU32LE(palBytes, i * 4));
      }
      this.backRingCol = xrgbToAbgr(readU32LE(palBytes, 16 * 4));
      this.frontPal[0] = this.backRingCol;
      this.ringBandLut = new Uint8Array(512);
      for (var h = -256; h < 256; h++) {
        var a = h < 0 ? -h : h;
        if (a >= 85 || (a >= 48 && a <= 63) || (a >= 11 && a <= 26)) {
          this.ringBandLut[h + 256] = 1;
        }
      }
      this.bgTargetRgb = new Uint32Array(4);
      for (var i = 0; i < 4; i++) {
        this.bgTargetRgb[i] = readU32LE(palBytes, (17 + i) * 4);
      }
      this.dzLut = new Int8Array(SPH_W * SPH_H);
      this.sphMinX = new Int16Array(SPH_H);
      this.sphMaxX = new Int16Array(SPH_H);
      for (var sy = 0; sy < SPH_H; sy++) {
        var dy = sy - SPH_CY;
        var mn = SPH_W;
        var mx = -1;
        for (var sx = 0; sx < SPH_W; sx++) {
          var dx = sx - SPH_CX;
          var r2 = dx * dx + dy * dy;
          if (r2 <= SPH_R2) {
            this.dzLut[sy * SPH_W + sx] = isqrt(SPH_R2 - r2);
            if (sx < mn) mn = sx;
            mx = sx;
          } else {
            this.dzLut[sy * SPH_W + sx] = -1;
          }
        }
        this.sphMinX[sy] = mn;
        this.sphMaxX[sy] = mx;
      }
      this.canvas = new Uint32Array(SRC_W * SRC_H);
      this.bg43Cache = new Uint32Array(SRC_W * SRC_H);
      this.cachedBg43Fade = -1;
      this.wideLoW = 0;
      this.wideBufW = 0;
      this.wideBgPixels = null;
      this.wideBgCache = null;
      this.cachedWideBgFade = -1;
      this.wideCanvas = null;
      this.bgPal = new Uint32Array(4);
      this.axisRing = [[0, 0, 256], [0, 0, 256], [0, 0, 256], [0, 0, 256]];
      this.reset();
    }
  Part04Sphere.prototype.reset = function () {
      this.fadeVbl = 0;
      this.vblTick = 0;
      this.bounceT = 0;
      this.bounceAmp = 256;
      this.vx = 3;
      this.bouncePeriod = 30;
      this.xRaw = 0x02E4;
      this.xD1 = 0x02E4;
      this.xD2 = 0x02E4;
      this.yRaw = 0x0164;
      this.dispX = 0x02E4;
      this.dispY = 0x0164;
      var ww = this.wideLoW > SRC_W ? this.wideLoW : 424;
      this.wideVx = Math.max(4, Math.round((3 * ww) / SRC_W));
      this.wideX = 1 + ((ww - SRC_W) >>> 1);
      this.wideXD1 = this.wideX;
      this.wideXD2 = this.wideX;
      this.wideDispX = this.wideX;
      this.angX = 0x0200;
      this.angY = 0x00F1;
      this.angZ = 0x0190;
      this.canvas.fill(packAbgr(0, 0, 0));
      this.cachedBg43Fade = -1;
      this.cachedWideBgFade = -1;
      this._updateBgFade();
      var initAx = this._computeRotationAxis();
      for (var i = 0; i < 4; i++) {
        this.axisRing[i][0] = initAx[0];
        this.axisRing[i][1] = initAx[1];
        this.axisRing[i][2] = initAx[2];
      }
      this.axisWr = 0;
      this.axisX = initAx[0];
      this.axisY = initAx[1];
      this.axisZ = initAx[2];
      this.prevDispX = this.dispX;
      this.prevWideDispX = this.wideDispX;
      this.prevDispY = this.dispY;
      this.prevAxisX = this.axisX;
      this.prevAxisY = this.axisY;
      this.prevAxisZ = this.axisZ;
      this.hasPrevSphere = false;
    };
  Part04Sphere.prototype.stepVbl = function () {
      var oldDispX = this.dispX;
      var oldWideDispX = this.wideDispX;
      var oldDispY = this.dispY;
      var oldAxisX = this.axisX;
      var oldAxisY = this.axisY;
      var oldAxisZ = this.axisZ;
      if (this.fadeVbl <= 50) {
        this._updateBgFade();
        this.fadeVbl++;
      }
      this.dispX = this.xD2;
      this.wideDispX = this.wideXD2;
      this.dispY = this.yRaw;
      var rdIdx = (this.axisWr + 1) & 3;
      this.axisX = this.axisRing[rdIdx][0];
      this.axisY = this.axisRing[rdIdx][1];
      this.axisZ = this.axisRing[rdIdx][2];
      if (!this.hasPrevSphere || Math.abs(this.dispY - oldDispY) > 64) {
        this.prevDispX = this.dispX;
        this.prevWideDispX = this.wideDispX;
        this.prevDispY = this.dispY;
        this.prevAxisX = this.axisX;
        this.prevAxisY = this.axisY;
        this.prevAxisZ = this.axisZ;
        this.hasPrevSphere = true;
      } else {
        this.prevDispX = oldDispX;
        this.prevWideDispX = oldWideDispX;
        this.prevDispY = oldDispY;
        this.prevAxisX = oldAxisX;
        this.prevAxisY = oldAxisY;
        this.prevAxisZ = oldAxisZ;
      }
      this.xD2 = this.xD1;
      this.xD1 = this.xRaw;
      this.wideXD2 = this.wideXD1;
      this.wideXD1 = this.wideX;
      var nextAx = this._computeRotationAxis();
      this.axisRing[this.axisWr][0] = nextAx[0];
      this.axisRing[this.axisWr][1] = nextAx[1];
      this.axisRing[this.axisWr][2] = nextAx[2];
      this.axisWr = (this.axisWr + 1) & 3;
      this.angX = (this.angX + 0x1E) & 0xFFFF;
      this.angY = (this.angY + 0x0A) & 0xFFFF;
      this.angZ = (this.angZ + 0x06) & 0xFFFF;
      var t = this.bounceT;
      var T = this.bouncePeriod;
      this.yRaw = (((t * t - T * T) * this.bounceAmp) >> 9) + 0x0104;
      this.bounceAmp--;
      if (this.bounceAmp < 0x64) this.bounceAmp = 0x64;
      if (this.vblTick < 0x352) {
        this.bounceT++;
        if (this.bounceT === this.bouncePeriod) {
          this.bouncePeriod = 0x1C;
          this.bounceT = -0x1C;
        }
      } else if (this.bounceT < 0x28) {
        this.bounceT++;
      }
      this.xRaw += this.vx;
      if (this.xRaw <= 0x02E4 || this.xRaw >= 0x0357) {
        this.vx = -this.vx;
      }
      var ww = this.wideLoW > SRC_W ? this.wideLoW : 424;
      var wMaxX = ww - 204;
      var wSpd = Math.max(4, Math.round((3 * ww) / SRC_W));
      this.wideX += this.wideVx;
      if (this.wideX <= 1) {
        this.wideX = 1;
        this.wideVx = wSpd;
      } else if (this.wideX >= wMaxX) {
        this.wideX = wMaxX;
        this.wideVx = -wSpd;
      }
      this.vblTick = (this.vblTick + 1) & 0x7FFF;
    };
  Part04Sphere.prototype._updateBgFade = function () {
      var t = this.fadeVbl < 50 ? this.fadeVbl : 50;
      for (var i = 0; i < 4; i++) {
        var c = this.bgTargetRgb[i];
        var r = divTrunc(((c >>> 16) & 0xFF) * t, 50);
        var g = divTrunc(((c >>> 8) & 0xFF) * t, 50);
        var b = divTrunc((c & 0xFF) * t, 50);
        this.bgPal[i] = packAbgr(r, g, b);
      }
    };
  Part04Sphere.prototype._computeRotationAxis = function () {
      var a = (this.angX & 0xFFE) >>> 1;
      var b = (this.angY & 0xFFE) >>> 1;
      var c = (this.angZ & 0xFFE) >>> 1;
      var a3 = a - b, a4 = a + c, a5 = a - c;
      var d0 = a + b;
      var d3 = a - b + c, d4 = a + b + c, d5 = a + b - c, d6 = a - b - c;
      var ax = (((sinQ8(d4) + sinQ8(d5) - sinQ8(d3) - sinQ8(d6)) >> 1) + cosQ8(a5) - cosQ8(a4)) >> 1;
      var ay = (((cosQ8(d4) - cosQ8(d5) - cosQ8(d3) + cosQ8(d6)) >> 1) + sinQ8(a4) + sinQ8(a5)) >> 1;
      var az = (cosQ8(d0) + cosQ8(a3)) >> 1;
      return [ax, ay, az];
    };
  Part04Sphere.prototype._ensureWideBg = function (loW, fillCache) { if (fillCache === undefined) fillCache = true;
      if (this.wideBufW !== loW || !this.wideCanvas) {
        this.wideBufW = loW;
        this.wideBgPixels = getWideBg(this.bgPixels, 'part04', loW);
        this.wideBgCache = new Uint32Array(loW * SRC_H);
        this.wideCanvas = new Uint32Array(loW * SRC_H);
        this.cachedWideBgFade = -1;
      }
      if (!fillCache) return;
      var fadeKey = this.fadeVbl < 50 ? this.fadeVbl : 50;
      if (this.cachedWideBgFade !== fadeKey) {
        var wBg = this.wideBgPixels;
        var wCache = this.wideBgCache;
        var bgPal = this.bgPal;
        var n = loW * SRC_H;
        var i = 0;
        for (; i + 3 < n; i += 4) {
          wCache[i] = bgPal[wBg[i]];
          wCache[i + 1] = bgPal[wBg[i + 1]];
          wCache[i + 2] = bgPal[wBg[i + 2]];
          wCache[i + 3] = bgPal[wBg[i + 3]];
        }
        for (; i < n; i++) wCache[i] = bgPal[wBg[i]];
        this.cachedWideBgFade = fadeKey;
      }
    };
  Part04Sphere.prototype._stampSphereRows = function (dst, dstW, leftX, topY, ax, ay, az) {
      var syStart = topY < 0 ? Math.min(SPH_H, -topY) : 0;
      var syEnd = topY + SPH_H > SRC_H ? Math.max(0, SRC_H - topY) : SPH_H;
      var dzLut = this.dzLut;
      var sphMinX = this.sphMinX;
      var sphMaxX = this.sphMaxX;
      var shadeArr = this.sphereShade;
      var frontPal = this.frontPal;
      var backCol = this.backRingCol;
      var ringLut = this.ringBandLut;
      for (var sy = syStart; sy < syEnd; sy++) {
        var x0 = sphMinX[sy];
        var x1 = sphMaxX[sy];
        if (x0 > x1) continue;
        if (x0 + leftX < 0) x0 = -leftX;
        if (x1 + leftX >= dstW) x1 = dstW - 1 - leftX;
        if (x0 > x1) continue;
        var dstBase = (topY + sy) * dstW + leftX;
        var yTerm = (sy - SPH_CY) * ay;
        var lutRow = sy * SPH_W;
        var xyDot = (x0 - SPH_CX) * ax + yTerm;
        var idx = lutRow + x0;
        var di = dstBase + x0;
        var endDi = dstBase + x1;
        for (; di <= endDi; idx++, di++, xyDot += ax) {
          var zTerm = dzLut[idx] * az;
          if (ringLut[((xyDot - zTerm) >> 8) + 256]) {
            dst[di] = frontPal[shadeArr[idx]];
          } else if (ringLut[((xyDot + zTerm) >> 8) + 256]) {
            dst[di] = backCol;
          }
        }
      }
    };
  Part04Sphere.prototype.warmup = function (scratchFb) {
      var ww = this.wideLoW > SRC_W ? this.wideLoW : 0;
      var dstW = ww > SRC_W ? ww : SRC_W;
      if (ww > SRC_W) {
        this._ensureWideBg(ww);
      } else {
        this.wideBgPixels = this.bgPixels;
      }
      var scratch = ww > SRC_W ? this.wideCanvas : this.canvas;
      for (var i = 0; i < 4; i++) {
        this._stampSphereRows(scratch, dstW, (dstW - SPH_W) >> 1, 28, this.axisX, this.axisY, this.axisZ);
      }
      if (scratchFb) {
        this.render(scratchFb, dstW, SRC_H, 0.5);
      }
      this.reset();
    };
  Part04Sphere.prototype.render = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      var a = (alpha > 0 && alpha < 1 && this.hasPrevSphere && Math.abs(this.dispY - this.prevDispY) <= 64) ? alpha : 0;
      var curDispY = a > 0 ? Math.round(this.prevDispY + (this.dispY - this.prevDispY) * a) : this.dispY;
      var curAxisX = a > 0 ? Math.round(this.prevAxisX + (this.axisX - this.prevAxisX) * a) : this.axisX;
      var curAxisY = a > 0 ? Math.round(this.prevAxisY + (this.axisY - this.prevAxisY) * a) : this.axisY;
      var curAxisZ = a > 0 ? Math.round(this.prevAxisZ + (this.axisZ - this.prevAxisZ) * a) : this.axisZ;
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var loW = wt.loW;
        var leftX = a > 0
          ? Math.round(this.prevWideDispX + (this.wideDispX - this.prevWideDispX) * a)
          : this.wideDispX;
        var topY = curDispY - 100;
        if (!wt.hires) {
          if (this.fadeVbl < 50) {
            this._ensureWideBg(loW, false);
            var wBg = this.wideBgPixels;
            var bgPal = this.bgPal;
            var n = loW * SRC_H;
            var i = 0;
            for (; i + 3 < n; i += 4) {
              outFb[i] = bgPal[wBg[i]];
              outFb[i + 1] = bgPal[wBg[i + 1]];
              outFb[i + 2] = bgPal[wBg[i + 2]];
              outFb[i + 3] = bgPal[wBg[i + 3]];
            }
            for (; i < n; i++) outFb[i] = bgPal[wBg[i]];
          } else {
            this._ensureWideBg(loW, true);
            outFb.set(this.wideBgCache);
          }
          this._stampSphereRows(outFb, loW, leftX, topY, curAxisX, curAxisY, curAxisZ);
        } else {
          this._ensureWideBg(loW, true);
          var wCanvas = this.wideCanvas;
          wCanvas.set(this.wideBgCache);
          this._stampSphereRows(wCanvas, loW, leftX, topY, curAxisX, curAxisY, curAxisZ);
          for (var i = 0, d = 0; i < loW * SRC_H; i++, d += 2) {
            var px = wCanvas[i];
            outFb[d] = px;
            outFb[d + 1] = px;
          }
        }
        return;
      }
      var leftX = (a > 0 ? Math.round(this.prevDispX + (this.dispX - this.prevDispX) * a) : this.dispX) - 0x02E3;
      var topY = curDispY - 100;
      if (width === SRC_W && height === SRC_H) {
        if (this.fadeVbl < 50) {
          var bgPx = this.bgPixels;
          var bgPal = this.bgPal;
          for (var i = 0; i < SRC_W * SRC_H; i += 4) {
            outFb[i] = bgPal[bgPx[i]];
            outFb[i + 1] = bgPal[bgPx[i + 1]];
            outFb[i + 2] = bgPal[bgPx[i + 2]];
            outFb[i + 3] = bgPal[bgPx[i + 3]];
          }
        } else {
          if (this.cachedBg43Fade !== 50) {
            var bgPx = this.bgPixels;
            var bgCache = this.bg43Cache;
            var bgPal = this.bgPal;
            for (var i = 0; i < SRC_W * SRC_H; i++) bgCache[i] = bgPal[bgPx[i]];
            this.cachedBg43Fade = 50;
          }
          outFb.set(this.bg43Cache);
        }
        this._stampSphereRows(outFb, SRC_W, leftX, topY, curAxisX, curAxisY, curAxisZ);
        return;
      }
      var fadeKey = this.fadeVbl < 50 ? this.fadeVbl : 50;
      if (this.cachedBg43Fade !== fadeKey) {
        var bgPx = this.bgPixels;
        var bgCache = this.bg43Cache;
        var bgPal = this.bgPal;
        for (var i = 0; i < SRC_W * SRC_H; i++) {
          bgCache[i] = bgPal[bgPx[i]];
        }
        this.cachedBg43Fade = fadeKey;
      }
      var canvas = this.canvas;
      canvas.set(this.bg43Cache);
      this._stampSphereRows(canvas, SRC_W, leftX, topY, curAxisX, curAxisY, curAxisZ);
      var stepX = ((SRC_W << 16) / (width || 1)) >>> 0;
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * SRC_H) / height) | 0;
        var srcBase = sy * SRC_W;
        var dstBase = dy * width;
        var sxFp = 0;
        for (var dx = 0; dx < width; dx++) {
          outFb[dstBase + dx] = canvas[srcBase + (sxFp >>> 16)];
          sxFp = (sxFp + stepX) >>> 0;
        }
      }
    };
    return { Part04Sphere: Part04Sphere };
  })();
  var Part04Sphere = __mod6.Part04Sphere;
  var __mod7 = (function () {
  var SRC_W = 320;
  var HIRES_W = 640;
  var SRC_H = 256;
  var SPR_W = 192;
  var SPR_H = 32;
  var PULSE_CURVE = new Uint8Array([
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
  ]);
  var LIGHT_SPLINE = [
    [[188, 128], [188, 108], [68, 108], [68, 128]],
    [[68, 128], [68, 148], [188, 148], [188, 128]],
  ];
  var POS_SPLINE = [
    [[0, 0], [0, 0], [110, 356], [130, 256]],
    [[130, 256], [150, 156], [130, 256], [130, 256]],
    [[130, 256], [130, 256], [130, 256], [130, 256]],
    [[130, 256], [130, 256], [190, 300], [240, 600]],
    [[0, 600], [40, 156], [200, 300], [130, 256]],
    [[130, 256], [60, 212], [130, 256], [130, 256]],
    [[130, 256], [130, 256], [130, 256], [130, 256]],
    [[130, 256], [130, 256], [130, 40], [130, 0]],
    [[130, 0], [130, 400], [130, 900], [130, 1000]],
  ];
  function loadVerts(bytes, count) {
    var out = new Int16Array(count * 3);
    for (var i = 0; i < count * 3; i++) {
      out[i] = readI16LE(bytes, i * 2);
    }
    return out;
  }
  function loadFaces(bytes, count) {
    var out = new Uint16Array(count * 3);
    for (var i = 0; i < count * 3; i++) {
      out[i] = readU16LE(bytes, i * 2);
    }
    return out;
  }
  function evalHermite1D(p0, p1, p2, p3, step) {
    var u = step / 128.0;
    var m0 = (p1 - p0) * 4.0;
    var m1 = (p3 - p2) * 4.0;
    var c3 = 2.0 * (p0 - p3) + m0 + m1;
    var c2 = 3.0 * (p3 - p0) - 2.0 * m0 - m1;
    return Math.round(((c3 * u + c2) * u + m0) * u + p0) | 0;
  }
  function Part05Gouraud(assets) {
      this.bgPixels = assets['part04_bg.bin'];
      this.spritePixels = assets['part05_sprites.bin'];
      this.m1Verts = loadVerts(assets['part05_mesh1_verts.bin'], 120);
      this.m1Faces = loadFaces(assets['part05_mesh1_faces.bin'], 240);
      this.m2Verts = loadVerts(assets['part05_mesh2_verts.bin'], 233);
      this.m2Faces = loadFaces(assets['part05_mesh2_faces.bin'], 463);
      var palBytes = assets['part05_palette.bin'];
      this.targetPalRgb = new Uint32Array(38);
      this.pulseFlashRgb = new Uint32Array(38);
      for (var i = 0; i < 38; i++) {
        var c = readU32LE(palBytes, i * 4);
        this.targetPalRgb[i] = c;
        var r = (c >>> 16) & 0xFF;
        var g = (c >>> 8) & 0xFF;
        var b = c & 0xFF;
        var luma = divTrunc(r * 60, 100) + divTrunc(g * 30, 100) + divTrunc(b * 10, 100);
        var inv = clamp(256 - luma, 0, 255);
        this.pulseFlashRgb[i] = (inv << 16) | (inv << 8) | inv;
      }
      this.canvas = new Uint32Array(SRC_W * SRC_H);
      this.bgCache = new Uint32Array(SRC_W * SRC_H);
      this.cachedBgT = -1;
      this.wideLoW = 0;
      this.wideBufW = 0;
      this.wideBgPixels = null;
      this.wideBgCache = null;
      this.wideCanvas = null;
      this.cachedWideBgT = -1;
      this.livePal = new Uint32Array(38);
      this.projSx = new Int32Array(233);
      this.projSy = new Int32Array(233);
      this.projZ = new Int32Array(233);
      this.projShade = new Int32Array(233);
      this.visIdx = new Uint16Array(463);
      this.visZ = new Int32Array(463);
      this.sortOrder = new Int32Array(463);
      this.prng = new Uint16Array(5);
      this.reset();
    }
  Part05Gouraud.prototype.reset = function () {
      this.vblTick = 0;
      this.cachedBgT = -1;
      this.cachedWideBgT = -1;
      this.ang0 = 0;
      this.ang1 = 0;
      this.lightX = 0;
      this.lightY = 0;
      this.objCx = 30;
      this.objCy = -128;
      this.useMesh2 = false;
      this.hasPrevGouraud = false;
      this.prevAng0 = 0;
      this.prevAng1 = 0;
      this.prevLightX = 0;
      this.prevLightY = 0;
      this.prevObjCx = 30;
      this.prevObjCy = -128;
      this.prevUseMesh2 = false;
      this.pulseTimer = 150;
      this.pulseIdx = PULSE_CURVE.length - 1;
      this.prng[0] = 0x1029;
      this.prng[1] = 0xFEFF;
      this.prng[2] = 0xE8E3;
      this.prng[3] = 0xF286;
      this.prng[4] = 0xFFFF;
      this.canvas.fill(packAbgr(0, 0, 0));
      this._updatePalette();
    };
  Part05Gouraud.prototype._nextRand = function () {
      var p = this.prng;
      var r0 = p[0], r1 = p[1], r2 = p[2], r3 = p[3], r4 = p[4];
      var s = r1 + r0; r1 = s & 0xFFFF; var x = s >>> 16;
      s = r2 + r1 + x; r2 = s & 0xFFFF; x = s >>> 16;
      s = r3 + r2 + x; r3 = s & 0xFFFF; x = s >>> 16;
      s = r4 + r3 + x; r4 = s & 0xFFFF; x = s >>> 16;
      s = r0 + r4 + x; r0 = s & 0xFFFF;
      p[0] = r0; p[1] = r1; p[2] = r2; p[3] = r3; p[4] = r4;
      return r0;
    };
  Part05Gouraud.prototype.stepVbl = function () {
      var oldAng0 = this.ang0;
      var oldAng1 = this.ang1;
      var oldLightX = this.lightX;
      var oldLightY = this.lightY;
      var oldObjCx = this.objCx;
      var oldObjCy = this.objCy;
      var oldUseMesh2 = this.useMesh2;
      this.ang0 = (this.ang0 + 12) & 0xFFFF;
      this.ang1 = (this.ang1 + 6) & 0xFFFF;
      var mainCadence = this.useMesh2 ? 8 : 5;
      if ((this.vblTick % mainCadence) === 0) {
        this.ang0 = (this.ang0 + 9) & 0xFFFF;
        this.ang1 = (this.ang1 + 15) & 0xFFFF;
      }
      var lSeg = LIGHT_SPLINE[((this.vblTick >>> 7) % LIGHT_SPLINE.length)];
      var lStep = this.vblTick & 127;
      this.lightX = evalHermite1D(lSeg[0][0], lSeg[1][0], lSeg[2][0], lSeg[3][0], lStep) - 128;
      this.lightY = evalHermite1D(lSeg[0][1], lSeg[1][1], lSeg[2][1], lSeg[3][1], lStep) - 128;
      var pTick = this.vblTick % (POS_SPLINE.length * 128);
      var pSegIdx = pTick >>> 7;
      var pStep = pTick & 127;
      this.useMesh2 = pSegIdx >= 4;
      var pSeg = POS_SPLINE[pSegIdx];
      this.objCx = (evalHermite1D(pSeg[0][0], pSeg[1][0], pSeg[2][0], pSeg[3][0], pStep) - 130) + 160;
      this.objCy = (evalHermite1D(pSeg[0][1], pSeg[1][1], pSeg[2][1], pSeg[3][1], pStep) - 256) + 128;
      if (!this.hasPrevGouraud || this.useMesh2 !== oldUseMesh2) {
        this.prevAng0 = this.ang0;
        this.prevAng1 = this.ang1;
        this.prevLightX = this.lightX;
        this.prevLightY = this.lightY;
        this.prevObjCx = this.objCx;
        this.prevObjCy = this.objCy;
        this.prevUseMesh2 = this.useMesh2;
        this.hasPrevGouraud = true;
      } else {
        this.prevAng0 = oldAng0;
        this.prevAng1 = oldAng1;
        this.prevLightX = oldLightX;
        this.prevLightY = oldLightY;
        this.prevObjCx = oldObjCx;
        this.prevObjCy = oldObjCy;
        this.prevUseMesh2 = oldUseMesh2;
      }
      if (this.pulseTimer > 0) {
        this.pulseTimer--;
        if (this.pulseTimer === 0) {
          this.pulseTimer = 250 + (this._nextRand() & 0xFF);
          this.pulseIdx = 0;
        }
      }
      this._updatePalette();
      if (this.pulseIdx + 1 < PULSE_CURVE.length) {
        this.pulseIdx++;
      }
      this.vblTick = (this.vblTick + 1) >>> 0;
    };
  Part05Gouraud.prototype._updatePalette = function () {
      var t = PULSE_CURVE[this.pulseIdx];
      var dst = this.targetPalRgb;
      var src = this.pulseFlashRgb;
      var live = this.livePal;
      for (var i = 0; i < 38; i++) {
        var d = dst[i], s = src[i];
        var dr = (d >>> 16) & 0xFF, dg = (d >>> 8) & 0xFF, db = d & 0xFF;
        var sr = (s >>> 16) & 0xFF, sg = (s >>> 8) & 0xFF, sb = s & 0xFF;
        var r = clamp((((dr - sr) * t) >> 4) + sr, 0, 255);
        var g = clamp((((dg - sg) * t) >> 4) + sg, 0, 255);
        var b = clamp((((db - sb) * t) >> 4) + sb, 0, 255);
        live[i] = packAbgr(r, g, b);
      }
    };
  Part05Gouraud.prototype.warmup = function (loW, scratchFb) {
      var dstW = loW > SRC_W ? loW : SRC_W;
      if (loW > SRC_W && (!this.wideCanvas || this.wideBufW !== loW)) {
        this.wideBufW = loW;
        this.wideBgPixels = getWideBg(this.bgPixels, 'part04', loW);
        this.wideBgCache = new Uint32Array(loW * SRC_H);
        this.wideCanvas = new Uint32Array(loW * SRC_H);
        this.cachedWideBgT = -1;
      }
      if (scratchFb) {
        this.useMesh2 = false;
        this.objCy = 128;
        this.render(scratchFb, dstW, SRC_H, 0.5);
        this.useMesh2 = true;
        this.render(scratchFb, dstW, SRC_H, 0.5);
      }
      this.reset();
    };
  Part05Gouraud.prototype.render = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      var a = (alpha > 0 && alpha < 1 && this.hasPrevGouraud) ? alpha : 0;
      var pal = this.livePal;
      var curT = PULSE_CURVE[this.pulseIdx];
      var wt = resolveWideTarget(width, height, this.wideLoW);
      var dstCanvas;
      var dstW;
      var cxOff;
      if (wt) {
        var loW = wt.loW;
        if (this.wideBufW !== loW || !this.wideCanvas) {
          this.wideBufW = loW;
          this.wideBgPixels = getWideBg(this.bgPixels, 'part04', loW);
          this.wideBgCache = new Uint32Array(loW * SRC_H);
          this.wideCanvas = new Uint32Array(loW * SRC_H);
          this.cachedWideBgT = -1;
        }
        if (curT !== this.cachedWideBgT) {
          var wBg = this.wideBgPixels;
          var wCache = this.wideBgCache;
          for (var i = 0; i < loW * SRC_H; i++) {
            wCache[i] = pal[wBg[i]];
          }
          this.cachedWideBgT = curT;
        }
        this.wideCanvas.set(this.wideBgCache);
        dstCanvas = this.wideCanvas;
        dstW = loW;
        cxOff = wt.padLo;
      } else {
        if (curT !== this.cachedBgT) {
          var bgPx = this.bgPixels;
          var bgCache = this.bgCache;
          for (var i = 0; i < SRC_W * SRC_H; i++) {
            bgCache[i] = pal[bgPx[i]];
          }
          this.cachedBgT = curT;
        }
        this.canvas.set(this.bgCache);
        dstCanvas = this.canvas;
        dstW = SRC_W;
        cxOff = 0;
      }
      var verts = this.useMesh2 ? this.m2Verts : this.m1Verts;
      var faces = this.useMesh2 ? this.m2Faces : this.m1Faces;
      var nVerts = this.useMesh2 ? 233 : 120;
      var nFaces = this.useMesh2 ? 463 : 240;
      var iAng0 = a > 0
        ? (this.prevAng0 + Math.round((((this.ang0 - this.prevAng0) << 16) >> 16) * a)) & 0xFFFF
        : this.ang0;
      var iAng1 = a > 0
        ? (this.prevAng1 + Math.round((((this.ang1 - this.prevAng1) << 16) >> 16) * a)) & 0xFFFF
        : this.ang1;
      var a0Idx = (iAng0 & 0xFFE) >>> 1;
      var a1Idx = (iAng1 & 0xFFE) >>> 1;
      var s0 = sinQ8(a0Idx), c0 = cosQ8(a0Idx);
      var s1 = sinQ8(a1Idx), c1 = cosQ8(a1Idx);
      var lx = a > 0 ? Math.round(this.prevLightX + (this.lightX - this.prevLightX) * a) : this.lightX;
      var ly = a > 0 ? Math.round(this.prevLightY + (this.lightY - this.prevLightY) * a) : this.lightY;
      var cx = (a > 0 ? Math.round(this.prevObjCx + (this.objCx - this.prevObjCx) * a) : this.objCx) + cxOff;
      var cy = a > 0 ? Math.round(this.prevObjCy + (this.objCy - this.prevObjCy) * a) : this.objCy;
      var pSx = this.projSx, pSy = this.projSy, pZ = this.projZ, pSh = this.projShade;
      for (var i = 0; i < nVerts; i++) {
        var vx = verts[i * 3];
        var vy = verts[i * 3 + 1];
        var vz = verts[i * 3 + 2];
        var rx = (c0 * vx - s0 * vy) >> 8;
        var ty = (s0 * vx + c0 * vy) >> 8;
        var rz = (c1 * vz - s1 * ty) >> 8;
        var ry = (c1 * ty + s1 * vz) >> 8;
        var d1x = rx - lx, d1y = ry - ly, d1z = rz;
        var l1 = Math.max(0, 31 - ((d1x * d1x + d1y * d1y + d1z * d1z) >> 8));
        var d2x = rx, d2y = ry - lx, d2z = rz - ly;
        var l2 = Math.max(0, 31 - ((d2x * d2x + d2y * d2y + d2z * d2z) >> 8));
        var zProj = rz + 400 > 32 ? rz + 400 : 32;
        pSx[i] = divTrunc(rx * 400, zProj) + cx;
        pSy[i] = divTrunc(ry * 400, zProj) + cy;
        pZ[i] = rz;
        pSh[i] = clamp(l1 + l2, 1, 31);
      }
      var visCount = 0;
      var visIdx = this.visIdx;
      var visZ = this.visZ;
      for (var f = 0; f < nFaces; f++) {
        var i0 = faces[f * 3], i1 = faces[f * 3 + 1], i2 = faces[f * 3 + 2];
        var cross = (pSx[i1] - pSx[i0]) * (pSy[i2] - pSy[i0]) - (pSy[i1] - pSy[i0]) * (pSx[i2] - pSx[i0]);
        if (cross <= 0) continue;
        visIdx[visCount] = f;
        visZ[visCount] = (pZ[i0] * 2 + pZ[i1] + pZ[i2]) >> 2;
        visCount++;
      }
      for (var i = 1; i < visCount; i++) {
        var ki = visIdx[i];
        var kz = visZ[i];
        var j = i - 1;
        while (j >= 0 && visZ[j] < kz) {
          visIdx[j + 1] = visIdx[j];
          visZ[j + 1] = visZ[j];
          j--;
        }
        visIdx[j + 1] = ki;
        visZ[j + 1] = kz;
      }
      for (var i = 0; i < visCount; i++) {
        var f = visIdx[i] * 3;
        var i0 = faces[f], i1 = faces[f + 1], i2 = faces[f + 2];
        this._rasterizeTri(
          dstCanvas, dstW,
          pSx[i0], pSy[i0], pSh[i0],
          pSx[i1], pSy[i1], pSh[i1],
          pSx[i2], pSy[i2], pSh[i2]
        );
      }
      if (wt) {
        if (!wt.hires) {
          outFb.set(dstCanvas);
        } else {
          var loW = wt.loW;
          for (var i = 0, d = 0; i < loW * SRC_H; i++, d += 2) {
            var px = dstCanvas[i];
            outFb[d] = px;
            outFb[d + 1] = px;
          }
        }
      } else if (width === SRC_W && height === SRC_H) {
        outFb.set(dstCanvas);
      } else if (width === HIRES_W && height === SRC_H) {
        for (var y = 0; y < SRC_H; y++) {
          var srcBase = y * SRC_W;
          var dstBase = y * HIRES_W;
          for (var sx = 0; sx < SRC_W; sx++) {
            var c = dstCanvas[srcBase + sx];
            outFb[dstBase + sx * 2] = c;
            outFb[dstBase + sx * 2 + 1] = c;
          }
        }
      } else {
        var stepX = ((SRC_W << 16) / (width || 1)) >>> 0;
        for (var dy = 0; dy < height; dy++) {
          var sy = ((dy * SRC_H) / height) | 0;
          var srcBase = sy * SRC_W;
          var dstBase = dy * width;
          var sxFp = 0;
          for (var dx = 0; dx < width; dx++) {
            outFb[dstBase + dx] = dstCanvas[srcBase + (sxFp >>> 16)];
            sxFp = (sxFp + stepX) >>> 0;
          }
        }
      }
      var v = this.vblTick % 1100;
      var dist = Math.abs(v - 0x226);
      if (dist < 0x1C2) {
        var slideDx = 0;
        if (dist >= 0x17C) {
          var d = dist - 0x17C;
          slideDx = (d * d) >> 4;
        }
        var hiresSpan = wt ? (wt.loW << 1) : HIRES_W;
        var sprHx = (wt ? (hiresSpan - 172) : 468) + slideDx;
        if (sprHx < hiresSpan) {
          var sprY = 214;
          var sprPx = this.spritePixels;
          var dyStart = ((sprY * height) / SRC_H) | 0;
          var dyEnd = Math.min(height, (((sprY + SPR_H) * height + SRC_H - 1) / SRC_H) | 0);
          var dxStart = Math.max(0, ((sprHx * width) / hiresSpan) | 0);
          var dxEnd = Math.min(width, (((sprHx + SPR_W) * width + hiresSpan - 1) / hiresSpan) | 0);
          for (var dy = dyStart; dy < dyEnd; dy++) {
            var py = ((dy * SRC_H) / height) | 0;
            if (py < sprY || py >= sprY + SPR_H) continue;
            var sprRow = (py - sprY) * SPR_W;
            var dstBase = dy * width;
            for (var dx = dxStart; dx < dxEnd; dx++) {
              var hx = ((dx * hiresSpan) / width) | 0;
              var rx = hx - sprHx;
              if (rx >= 0 && rx < SPR_W) {
                var c = sprPx[sprRow + rx];
                if (c !== 0) outFb[dstBase + dx] = pal[34 + c];
              }
            }
          }
        }
      }
    };
  Part05Gouraud.prototype._rasterizeTri = function (canvas, dstW, x0, y0, s0, x1, y1, s1, x2, y2, s2) {
      var t;
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; t = s0; s0 = s1; s1 = t; }
      if (y1 > y2) { t = x1; x1 = x2; x2 = t; t = y1; y1 = y2; y2 = t; t = s1; s1 = s2; s2 = t; }
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; t = s0; s0 = s1; s1 = t; }
      var totalH = y2 - y0;
      if (totalH <= 0 || y2 < 0 || y0 >= SRC_H) return;
      var dxLong = divTrunc((x2 - x0) << 16, totalH);
      var dsLong = divTrunc((s2 - s0) << 16, totalH);
      var topH = y1 - y0;
      if (topH > 0) {
        var dxShort = divTrunc((x1 - x0) << 16, topH);
        var dsShort = divTrunc((s1 - s0) << 16, topH);
        var yS = y0 > 0 ? y0 : 0;
        var yE = y1 < SRC_H ? y1 : SRC_H;
        for (var y = yS; y < yE; y++) {
          var dy = y - y0;
          this._drawSpan(
            canvas, dstW,
            y,
            ((x0 << 16) + Math.imul(dxLong, dy)) | 0,
            ((s0 << 16) + Math.imul(dsLong, dy)) | 0,
            ((x0 << 16) + Math.imul(dxShort, dy)) | 0,
            ((s0 << 16) + Math.imul(dsShort, dy)) | 0
          );
        }
      }
      var botH = y2 - y1;
      if (botH > 0) {
        var dxShort = divTrunc((x2 - x1) << 16, botH);
        var dsShort = divTrunc((s2 - s1) << 16, botH);
        var yS = y1 > 0 ? y1 : 0;
        var yE = y2 < SRC_H ? y2 : SRC_H;
        for (var y = yS; y < yE; y++) {
          var dyL = y - y0;
          var dyS = y - y1;
          this._drawSpan(
            canvas, dstW,
            y,
            ((x0 << 16) + Math.imul(dxLong, dyL)) | 0,
            ((s0 << 16) + Math.imul(dsLong, dyL)) | 0,
            ((x1 << 16) + Math.imul(dxShort, dyS)) | 0,
            ((s1 << 16) + Math.imul(dsShort, dyS)) | 0
          );
        }
      }
    };
  Part05Gouraud.prototype._drawSpan = function (canvas, dstW, y, xa, sa, xb, sb) {
      if (xa > xb) {
        var t = xa; xa = xb; xb = t;
        t = sa; sa = sb; sb = t;
      }
      var x0Raw = xa >> 16;
      var x1Raw = xb >> 16;
      var spanW = x1Raw - x0Raw;
      if (x1Raw <= 0 || x0Raw >= dstW || spanW <= 0) return;
      var dsDx = divTrunc(sb - sa, spanW);
      var x0 = x0Raw > 0 ? x0Raw : 0;
      var x1 = x1Raw < dstW ? x1Raw : dstW;
      var s = (sa + Math.imul(dsDx, x0 - x0Raw)) | 0;
      var rowBase = y * dstW;
      var pal = this.livePal;
      for (var x = x0; x < x1; x++) {
        var si = clamp(s >> 16, 1, 31);
        canvas[rowBase + x] = pal[3 + si];
        s = (s + dsDx) | 0;
      }
    };
    return { HIRES_W: HIRES_W, Part05Gouraud: Part05Gouraud };
  })();
  var HIRES_W = __mod7.HIRES_W, Part05Gouraud = __mod7.Part05Gouraud;
  var __mod8 = (function () {
  var SRC_W = 320;
  var SRC_H = 256;
  var BUF_W = 336;
  var BUF_X_OFF = 16;
  var MAX_ROW_EDGES = 64;
  var CRACK_PTS = [
    [160, 0], [190, 32], [158, 64], [147, 96], [166, 128],
    [180, 160], [146, 192], [139, 224], [158, 256],
  ];
  var BEAM_WIDTH_LUT = [
    [0, 0], [-2, 2], [-4, 4], [-6, 6], [-8, 8], [-10, 10], [-12, 12], [-14, 14],
    [-15, 15], [-16, 16], [-16, 17], [-17, 18], [-17, 18], [-17, 18], [-16, 17], [-15, 16],
    [-14, 15], [-12, 13], [-10, 12], [-8, 10], [0, 0], [0, 0], [0, 0], [-10, 10],
    [0, 0], [0, 0], [0, 0], [-12, 12], [0, 0], [0, 0], [0, 0], [-14, 14],
    [0, 0], [0, 0], [0, 0], [-16, 16], [-18, 18], [-23, 23], [-24, 24], [-25, 25],
    [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25],
    [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25],
    [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25], [-25, 25],
  ];
  var rayQx = 0;
  var rayQy = 0;
  var BG_SLOT_LUT = new Uint8Array(256);
  for (var i = 0; i < 256; i++) {
    BG_SLOT_LUT[i] = (i >= 1 && i <= 3) ? (i - 1) : 1;
  }
  function castRayToBorder(px, py) {
    var ox = 160, oy = 128;
    var dx = px - ox, dy = py - oy;
    var qx, qy;
    if (dy === 0) {
      rayQx = dx < 0 ? 0 : (dx > 0 ? 0x14F : ox);
      rayQy = oy;
      return;
    } else if (dy < 0) {
      qx = ox + divTrunc(dx * oy, -dy);
      qy = 0;
    } else {
      qx = ox + divTrunc(dx * (255 - oy), dy);
      qy = 255;
    }
    if (qx < 0) {
      qy = oy + divTrunc((qy - oy) * ox, -(qx - ox));
      qx = 0;
    } else if (qx > 0x14F) {
      qy = oy + divTrunc((qy - oy) * (0x14F - ox), qx - ox);
      qx = 0x14F;
    }
    rayQx = clamp(qx, 0, 0x14F);
    rayQy = clamp(qy, 0, 255);
  }
  function castRayToWideBorder(px, py, padLo, wideMaxX) {
    var ox = 160 + padLo, oy = 128;
    var dx = px - ox, dy = py - oy;
    var qx, qy;
    if (dy === 0) {
      rayQx = dx < 0 ? 0 : (dx > 0 ? wideMaxX : ox);
      rayQy = oy;
      return;
    } else if (dy < 0) {
      qx = ox + divTrunc(dx * oy, -dy);
      qy = 0;
    } else {
      qx = ox + divTrunc(dx * (255 - oy), dy);
      qy = 255;
    }
    if (qx < 0) {
      qy = oy + divTrunc((qy - oy) * ox, -(qx - ox));
      qx = 0;
    } else if (qx > wideMaxX) {
      qy = oy + divTrunc((qy - oy) * (wideMaxX - ox), qx - ox);
      qx = wideMaxX;
    }
    rayQx = clamp(qx, 0, wideMaxX);
    rayQy = clamp(qy, 0, 255);
  }
  function Part06Crack(assets) {
      this.bgPixels = assets['part04_bg.bin'];
      var palBytes = assets['part06_palette.bin'];
      this.targetPalRgb = new Uint32Array(32);
      for (var i = 0; i < 32; i++) {
        this.targetPalRgb[i] = readU32LE(palBytes, i * 4);
      }
      this.crackX = new Int32Array(SRC_H);
      this.crackXHi = new Int32Array(SRC_H);
      for (var seg = 0; seg < 8; seg++) {
        var p0 = CRACK_PTS[seg];
        var p1 = CRACK_PTS[seg + 1];
        var x0 = p0[0], y0 = p0[1];
        var x1 = p1[0], y1 = p1[1];
        var dy = y1 - y0;
        for (var k = 0; k < dy; k++) {
          var y = y0 + k;
          if (y < SRC_H) {
            this.crackX[y] = x0 + divTrunc((x1 - x0) * k, dy);
            this.crackXHi[y] = (x0 << 1) + divTrunc(((x1 - x0) << 1) * k, dy);
          }
        }
      }
      this.edgeBits = new Uint8Array(SRC_H * BUF_W);
      this.beamMask = new Uint8Array(SRC_W * SRC_H);
      this.canvas = new Uint32Array(SRC_W * SRC_H);
      this.livePal = new Uint32Array(32);
      this.interpPal = new Uint32Array(32);
      this.wingBgCol = packAbgr(0, 0, 0);
      this.wideEnabled = false;
      this.wideLoW = 0;
      this.wideBufLoW = 0;
      this.wideMaskW = 0;
      this.wideEdgeBits = null;
      this.wideBeamMask = null;
      this.wideBgPixels = null;
      this.wideBgSlots = null;
      this.rowEdgeCount = new Uint8Array(SRC_H);
      this.rowEdgeXor = new Uint8Array(SRC_H);
      this.rowEdgeX = new Int16Array(SRC_H * MAX_ROW_EDGES);
      this.rowEdgeBit = new Uint8Array(SRC_H * MAX_ROW_EDGES);
      this.miniCol0 = new Uint32Array(8);
      this.miniCol1 = new Uint32Array(8);
      this.miniCol2 = new Uint32Array(8);
      this.miniMid = new Uint32Array(8);
      this.lastMaskAlpha = -1;
      this.prng = new Uint16Array(4);
      this.beams = [];
      for (var bi = 0; bi < 18; bi++) {
        this.beams.push({
          life: 0, plane: 0, segIdx: 0, phase: 0, age: 0,
          prevActive: false, prevLoX: 0, prevLoY: 0, prevHiX: 0, prevHiY: 0,
          curActive: false, curPlane: 0, curLoX: 0, curLoY: 0, curHiX: 0, curHiY: 0,
        });
      }
      this.snapCount = 0;
      this.snapPlane = new Uint8Array(18);
      this.snapPLoX = new Int16Array(18);
      this.snapPLoY = new Int16Array(18);
      this.snapPHiX = new Int16Array(18);
      this.snapPHiY = new Int16Array(18);
      this.maskDirty43 = false;
      this.maskDirtyWide = false;
      this.prevProgress = 0;
      this.hasPrevCrack = false;
      this.reset();
    }
  Part06Crack.prototype.reset = function () {
      this.progress = 0;
      this.prevProgress = 0;
      this.hasPrevCrack = false;
      this.prng[0] = 0x20F6;
      this.prng[1] = 0xFEFF;
      this.prng[2] = 0x8903;
      this.prng[3] = 0xFE23;
      for (var i = 0; i < 18; i++) {
        var b = this.beams[i];
        b.life = 0; b.plane = 0; b.segIdx = 0; b.phase = 0; b.age = 0;
        b.prevActive = false; b.curActive = false;
      }
      this.snapCount = 0;
      this.maskDirty43 = false;
      this.maskDirtyWide = false;
      this.lastMaskAlpha = -1;
      this.edgeBits.fill(0);
      this.beamMask.fill(0);
      this.rowEdgeCount.fill(0);
      this.rowEdgeXor.fill(0);
      this.canvas.fill(packAbgr(0, 0, 0));
      this._updatePalette();
    };
  Part06Crack.prototype._ensureWideBufs = function (loW, hires) { if (hires === undefined) hires = false;
      var maskW = hires ? (loW << 1) : loW;
      if (this.wideBufLoW === loW && this.wideMaskW === maskW && this.wideBgSlots) return;
      this.wideBufLoW = loW;
      this.wideMaskW = maskW;
      var wideBg = getWideBg(this.bgPixels, 'part04', loW);
      this.wideBgPixels = wideBg;
      var slots = new Uint8Array(loW * SRC_H);
      var slotLut = BG_SLOT_LUT;
      for (var i = 0; i < loW * SRC_H; i++) {
        slots[i] = slotLut[wideBg[i]];
      }
      this.wideBgSlots = slots;
      this.maskDirtyWide = true;
    };
  Part06Crack.prototype._plotWideXorEdge = function (plane, xOff, wideBufW, x0In, y0In, x1In, y1In) {
      var wideMaxX = wideBufW - 1;
      var x0 = clamp(x0In, 0, wideMaxX);
      var y0 = clamp(y0In, 0, SRC_H - 1);
      var x1 = clamp(x1In, 0, wideMaxX);
      var y1 = clamp(y1In, 0, SRC_H - 1);
      if (y0 > y1) {
        var t = x0; x0 = x1; x1 = t;
        t = y0; y0 = y1; y1 = t;
      }
      var dy = y1 - y0;
      if (dy <= 0) return;
      var bit = 1 << plane;
      var cntArr = this.rowEdgeCount;
      var xorArr = this.rowEdgeXor;
      var exArr = this.rowEdgeX;
      var ebArr = this.rowEdgeBit;
      var stepFp = divTrunc((x1 - x0) << 16, dy);
      var xFp = x0 << 16;
      for (var y = y0; y < y1; y++) {
        xFp = (xFp + stepFp) | 0;
        var col = clamp(xFp >> 16, 0, wideMaxX) - xOff;
        if (col > 0) {
          var c = cntArr[y];
          if (c < MAX_ROW_EDGES) {
            var base = y * MAX_ROW_EDGES + c;
            exArr[base] = col;
            ebArr[base] = bit;
            cntArr[y] = c + 1;
            xorArr[y] ^= bit;
          }
        }
      }
    };
  Part06Crack.prototype._plotWideRightBorderEdge = function (plane, xOff, wideBufW, y0In, y1In) {
      var y0 = clamp(y0In, 0, SRC_H - 1);
      var y1 = clamp(y1In, 0, SRC_H - 1);
      if (y0 > y1) { var t = y0; y0 = y1; y1 = t; }
      var col = (wideBufW - 1) - xOff;
      if (col <= 0) return;
      var bit = 1 << plane;
      var cntArr = this.rowEdgeCount;
      var xorArr = this.rowEdgeXor;
      var exArr = this.rowEdgeX;
      var ebArr = this.rowEdgeBit;
      for (var y = y0; y < y1; y++) {
        var c = cntArr[y];
        if (c < MAX_ROW_EDGES) {
          var base = y * MAX_ROW_EDGES + c;
          exArr[base] = col;
          ebArr[base] = bit;
          cntArr[y] = c + 1;
          xorArr[y] ^= bit;
        }
      }
    };
  Part06Crack.prototype._nextRand = function () {
      var p = this.prng;
      var d0 = p[0], d1 = p[1], d2 = p[2], d3 = p[3];
      var s = d1 + d0; d1 = s & 0xFFFF; var x = s >>> 16;
      s = d2 + d1 + x; d2 = s & 0xFFFF; x = s >>> 16;
      s = d3 + d2 + x; d3 = s & 0xFFFF; x = s >>> 16;
      s = d0 + d3 + x; d0 = s & 0xFFFF;
      p[0] = d0; p[1] = d1; p[2] = d2; p[3] = d3;
      return d0;
    };
  Part06Crack.prototype._plotXorEdge = function (plane, x0In, y0In, x1In, y1In) {
      var x0 = clamp(x0In, 0, BUF_W - 1);
      var y0 = clamp(y0In, 0, SRC_H - 1);
      var x1 = clamp(x1In, 0, BUF_W - 1);
      var y1 = clamp(y1In, 0, SRC_H - 1);
      if (y0 > y1) {
        var t = x0; x0 = x1; x1 = t;
        t = y0; y0 = y1; y1 = t;
      }
      var dy = y1 - y0;
      if (dy <= 0) return;
      var bit = 1 << plane;
      var buf = this.edgeBits;
      var stepFp = divTrunc((x1 - x0) << 16, dy);
      var xFp = x0 << 16;
      for (var y = y0; y < y1; y++) {
        xFp = (xFp + stepFp) | 0;
        var xi = clamp(xFp >> 16, 0, BUF_W - 1);
        buf[y * BUF_W + xi] ^= bit;
      }
    };
  Part06Crack.prototype._plotRightBorderEdge = function (plane, y0In, y1In) {
      var y0 = clamp(y0In, 0, SRC_H - 1);
      var y1 = clamp(y1In, 0, SRC_H - 1);
      if (y0 > y1) { var t = y0; y0 = y1; y1 = t; }
      var bit = 1 << plane;
      var buf = this.edgeBits;
      for (var y = y0; y < y1; y++) {
        buf[y * BUF_W + (BUF_W - 1)] ^= bit;
      }
    };
  Part06Crack.prototype._stepBeams = function () {
      var leftOff = -(this.progress >> 3) + 15;
      var rightOff = (this.progress >> 3) + 17;
      var sc = 0;
      var snapPlane = this.snapPlane;
      var snapPLoX = this.snapPLoX;
      var snapPLoY = this.snapPLoY;
      var snapPHiX = this.snapPHiX;
      var snapPHiY = this.snapPHiY;
      for (var idx = 0; idx < 18; idx++) {
        var bm = this.beams[idx];
        var xOff = idx < 9 ? leftOff : rightOff;
        bm.prevActive = bm.curActive;
        bm.prevLoX = bm.curLoX;
        bm.prevLoY = bm.curLoY;
        bm.prevHiX = bm.curHiX;
        bm.prevHiY = bm.curHiY;
        bm.curActive = false;
        bm.life--;
        if (bm.life < 0) {
          bm.life = (this._nextRand() & 0xFF) + 1;
          var p = 0;
          while (p === 0) p = this._nextRand() & 3;
          bm.plane = p - 1;
          bm.segIdx = this._nextRand() & 7;
          bm.phase = this._nextRand() & 0x7F;
          bm.age = 0;
          bm.prevActive = false;
        }
        var p0 = CRACK_PTS[bm.segIdx];
        var p1 = CRACK_PTS[bm.segIdx + 1];
        var lut = BEAM_WIDTH_LUT[bm.age < 63 ? bm.age : 63];
        var tHi = bm.phase + lut[1];
        var tLo = bm.phase + lut[0];
        if (tHi < 0 || tHi >= 128 || tLo < 0 || tLo >= 128) {
          bm.life = 0;
          continue;
        }
        if (tHi !== tLo) {
          var segDx = p1[0] - p0[0];
          var segDy = p1[1] - p0[1];
          var hiX = p0[0] + ((segDx * tHi) >> 7) + xOff;
          var hiY = p0[1] + ((segDy * tHi) >> 7);
          var loX = p0[0] + ((segDx * tLo) >> 7) + xOff;
          var loY = p0[1] + ((segDy * tLo) >> 7);
          snapPlane[sc] = bm.plane;
          snapPHiX[sc] = hiX;
          snapPHiY[sc] = hiY;
          snapPLoX[sc] = loX;
          snapPLoY[sc] = loY;
          bm.curActive = true;
          bm.curPlane = bm.plane;
          bm.curLoX = loX; bm.curLoY = loY;
          bm.curHiX = hiX; bm.curHiY = hiY;
          sc++;
        }
        bm.phase += 2;
        bm.age++;
      }
      this.snapCount = sc;
      this.maskDirty43 = true;
      this.maskDirtyWide = true;
    };
  Part06Crack.prototype._ensureMask43 = function () {
      if (!this.maskDirty43) return;
      this.maskDirty43 = false;
      var sc = this.snapCount;
      var snapPlane = this.snapPlane;
      var snapPLoX = this.snapPLoX;
      var snapPLoY = this.snapPLoY;
      var snapPHiX = this.snapPHiX;
      var snapPHiY = this.snapPHiY;
      for (var i = 0; i < sc; i++) {
        var pl = snapPlane[i];
        var pLoX = snapPLoX[i], pLoY = snapPLoY[i];
        var pHiX = snapPHiX[i], pHiY = snapPHiY[i];
        castRayToBorder(pHiX, pHiY);
        var qHiX = rayQx, qHiY = rayQy;
        castRayToBorder(pLoX, pLoY);
        var qLoX = rayQx, qLoY = rayQy;
        this._plotXorEdge(pl, pLoX, pLoY, pHiX, pHiY);
        this._plotXorEdge(pl, pHiX, pHiY, qHiX, qHiY);
        this._plotXorEdge(pl, qLoX, qLoY, pLoX, pLoY);
        if (qLoX === 0x14F || qHiX === 0x14F) {
          this._plotRightBorderEdge(pl, qLoY, qHiY);
        }
      }
      var mask = this.beamMask;
      var eBuf = this.edgeBits;
      for (var y = 0; y < SRC_H; y++) {
        var eBase = y * BUF_W;
        var mBase = y * SRC_W;
        var fill = 0;
        for (var x = BUF_W - 1; x >= BUF_X_OFF; x--) {
          var e = eBuf[eBase + x];
          mask[mBase + (x - BUF_X_OFF)] = fill;
          if (e !== 0) {
            fill ^= e;
            eBuf[eBase + x] = 0;
          }
        }
        for (var x = BUF_X_OFF - 1; x >= 0; x--) {
          if (eBuf[eBase + x] !== 0) eBuf[eBase + x] = 0;
        }
      }
    };
  Part06Crack.prototype._buildMaskWide = function (loW, padLo, hires, alpha) {
      this._ensureWideBufs(loW, hires);
      var maskW = this.wideMaskW;
      var xOff = hires ? (BUF_X_OFF << 1) : BUF_X_OFF;
      var wideBufW = maskW + xOff;
      var wideMaxX = wideBufW - 1;
      var padX = hires ? (padLo << 1) : padLo;
      var ox = (hires ? 320 : 160) + padX;
      var oy = 128;
      var useInterp = alpha > 0 && alpha < 1 && this.hasPrevCrack;
      if (!useInterp && !this.maskDirtyWide && this.lastMaskAlpha === 0) {
        return;
      }
      this.rowEdgeCount.fill(0);
      this.rowEdgeXor.fill(0);
      if (useInterp) {
        var beams = this.beams;
        for (var i = 0; i < 18; i++) {
          var bm = beams[i];
          if (!bm.curActive) continue;
          var pl = bm.curPlane;
          var loX = bm.curLoX, loY = bm.curLoY, hiX = bm.curHiX, hiY = bm.curHiY;
          if (bm.prevActive) {
            loX = bm.prevLoX + (loX - bm.prevLoX) * alpha;
            loY = bm.prevLoY + (loY - bm.prevLoY) * alpha;
            hiX = bm.prevHiX + (hiX - bm.prevHiX) * alpha;
            hiY = bm.prevHiY + (hiY - bm.prevHiY) * alpha;
          }
          var wpLoX = Math.round((hires ? loX * 2 : loX) + padX);
          var pLoY = Math.round(loY);
          var wpHiX = Math.round((hires ? hiX * 2 : hiX) + padX);
          var pHiY = Math.round(hiY);
          this._castRayToWide(wpHiX, pHiY, ox, oy, wideMaxX);
          var wqHiX = rayQx, wqHiY = rayQy;
          this._castRayToWide(wpLoX, pLoY, ox, oy, wideMaxX);
          var wqLoX = rayQx, wqLoY = rayQy;
          this._plotWideXorEdge(pl, xOff, wideBufW, wpLoX, pLoY, wpHiX, pHiY);
          this._plotWideXorEdge(pl, xOff, wideBufW, wpHiX, pHiY, wqHiX, wqHiY);
          this._plotWideXorEdge(pl, xOff, wideBufW, wqLoX, wqLoY, wpLoX, pLoY);
          if (wqLoX === wideMaxX || wqHiX === wideMaxX) {
            this._plotWideRightBorderEdge(pl, xOff, wideBufW, wqLoY, wqHiY);
          }
        }
        this.maskDirtyWide = true;
        this.lastMaskAlpha = alpha;
      } else {
        this.maskDirtyWide = false;
        this.lastMaskAlpha = 0;
        var sc = this.snapCount;
        var snapPlane = this.snapPlane;
        var snapPLoX = this.snapPLoX;
        var snapPLoY = this.snapPLoY;
        var snapPHiX = this.snapPHiX;
        var snapPHiY = this.snapPHiY;
        for (var i = 0; i < sc; i++) {
          var pl = snapPlane[i];
          var wpLoX = (hires ? (snapPLoX[i] << 1) : snapPLoX[i]) + padX;
          var pLoY = snapPLoY[i];
          var wpHiX = (hires ? (snapPHiX[i] << 1) : snapPHiX[i]) + padX;
          var pHiY = snapPHiY[i];
          this._castRayToWide(wpHiX, pHiY, ox, oy, wideMaxX);
          var wqHiX = rayQx, wqHiY = rayQy;
          this._castRayToWide(wpLoX, pLoY, ox, oy, wideMaxX);
          var wqLoX = rayQx, wqLoY = rayQy;
          this._plotWideXorEdge(pl, xOff, wideBufW, wpLoX, pLoY, wpHiX, pHiY);
          this._plotWideXorEdge(pl, xOff, wideBufW, wpHiX, pHiY, wqHiX, wqHiY);
          this._plotWideXorEdge(pl, xOff, wideBufW, wqLoX, wqLoY, wpLoX, pLoY);
          if (wqLoX === wideMaxX || wqHiX === wideMaxX) {
            this._plotWideRightBorderEdge(pl, xOff, wideBufW, wqLoY, wqHiY);
          }
        }
      }
      var cntArr = this.rowEdgeCount;
      var exArr = this.rowEdgeX;
      var ebArr = this.rowEdgeBit;
      for (var y = 0; y < SRC_H; y++) {
        var n = cntArr[y];
        if (n <= 1) continue;
        var base = y * MAX_ROW_EDGES;
        for (var i = 1; i < n; i++) {
          var kx = exArr[base + i];
          var kb = ebArr[base + i];
          var j = i - 1;
          while (j >= 0 && exArr[base + j] > kx) {
            exArr[base + j + 1] = exArr[base + j];
            ebArr[base + j + 1] = ebArr[base + j];
            j--;
          }
          exArr[base + j + 1] = kx;
          ebArr[base + j + 1] = kb;
        }
      }
    };
  Part06Crack.prototype._castRayToWide = function (px, py, ox, oy, wideMaxX) {
      var dx = px - ox, dy = py - oy;
      var qx, qy;
      if (dy === 0) {
        rayQx = dx < 0 ? 0 : (dx > 0 ? wideMaxX : ox);
        rayQy = oy;
        return;
      } else if (dy < 0) {
        qx = ox + divTrunc(dx * oy, -dy);
        qy = 0;
      } else {
        qx = ox + divTrunc(dx * (255 - oy), dy);
        qy = 255;
      }
      if (qx < 0) {
        qy = oy + divTrunc((qy - oy) * ox, -(qx - ox));
        qx = 0;
      } else if (qx > wideMaxX) {
        qy = oy + divTrunc((qy - oy) * (wideMaxX - ox), qx - ox);
        qx = wideMaxX;
      }
      rayQx = clamp(qx, 0, wideMaxX);
      rayQy = clamp(qy, 0, 255);
    };
  Part06Crack.prototype._ensureMaskWide = function (loW, padLo, hires) { if (hires === undefined) hires = false;
      this._buildMaskWide(loW, padLo, hires, 0);
    };
  Part06Crack.prototype.stepVbl = function () {
      this.prevProgress = this.progress;
      this._stepBeams();
      this._updatePalette();
      if (this.progress < 0x1FE) {
        this.progress = Math.min(0x1FE, this.progress + 3);
      }
      this.hasPrevCrack = true;
    };
  Part06Crack.prototype._fillPalette = function (dst, prog) {
      var t = ((prog * 0x9E) / 0x1FE) - 0x1E;
      if (t < 0) t = 0;
      var d0 = 128 - (t < 128 ? t : 128);
      var target = this.targetPalRgb;
      for (var i = 0; i < 32; i++) {
        var c = target[i];
        var cr = (c >>> 16) & 0xFF;
        var cg = (c >>> 8) & 0xFF;
        var cb = c & 0xFF;
        var r = clamp(Math.round(((cr - 255) * d0) / 128) + 255, 0, 255);
        var g = clamp(Math.round(((cg - 255) * d0) / 128) + 255, 0, 255);
        var b = clamp(Math.round(((cb - 255) * d0) / 128) + 255, 0, 255);
        dst[i] = packAbgr(r, g, b);
      }
    };
  Part06Crack.prototype._updatePalette = function () {
      var t = divTrunc(this.progress * 0x9E, 0x1FE) - 0x1E;
      if (t < 0) t = 0;
      var d0 = 128 - (t < 128 ? t : 128);
      var target = this.targetPalRgb;
      var live = this.livePal;
      for (var i = 0; i < 32; i++) {
        var c = target[i];
        var cr = (c >>> 16) & 0xFF;
        var cg = (c >>> 8) & 0xFF;
        var cb = c & 0xFF;
        var r = clamp((((cr - 255) * d0) >> 7) + 255, 0, 255);
        var g = clamp((((cg - 255) * d0) >> 7) + 255, 0, 255);
        var b = clamp((((cb - 255) * d0) >> 7) + 255, 0, 255);
        live[i] = packAbgr(r, g, b);
      }
      var w0 = clamp(((-255 * d0) >> 7) + 255, 0, 255);
      this.wingBgCol = packAbgr(w0, w0, w0);
    };
  Part06Crack.prototype.warmup = function (loW, hires, scratchFb) {
      var isWide = loW > SRC_W;
      var dstW = isWide ? (hires ? (loW << 1) : loW) : (hires ? 640 : SRC_W);
      if (isWide) {
        this.wideEnabled = true;
        this.wideLoW = loW;
        this._ensureMaskWide(loW, (loW - SRC_W) >>> 1, hires);
      } else {
        this._ensureMask43();
      }
      if (scratchFb && scratchFb.length >= dstW * SRC_H) {
        this.progress = 180;
        this.stepVbl();
        this.render(scratchFb, dstW, SRC_H, 0.5);
      }
      this.reset();
    };
  Part06Crack.prototype.render = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      var a = (alpha > 0 && alpha < 1 && this.hasPrevCrack) ? alpha : 0;
      var curProg = a > 0
        ? (this.prevProgress + (this.progress - this.prevProgress) * a)
        : this.progress;
      var pal = this.livePal;
      if (a > 0) {
        this._fillPalette(this.interpPal, curProg);
        pal = this.interpPal;
      }
      var slotLut = BG_SLOT_LUT;
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var loW = wt.loW;
        var padLo = wt.padLo;
        this.wideEnabled = true;
        this.wideLoW = loW;
        this._buildMaskWide(loW, padLo, wt.hires, a);
        var wSlots = this.wideBgSlots;
        var cntArr = this.rowEdgeCount;
        var xorArr = this.rowEdgeXor;
        var exArr = this.rowEdgeX;
        var ebArr = this.rowEdgeBit;
        var mCol0 = this.miniCol0;
        var mCol1 = this.miniCol1;
        var mCol2 = this.miniCol2;
        var mMid = this.miniMid;
        for (var m = 0; m < 8; m++) {
          var baseOff = ((m & 6) << 2) + (m & 1) * 3;
          mCol0[m] = pal[baseOff];
          mCol1[m] = pal[baseOff + 1];
          mCol2[m] = pal[baseOff + 2];
          mMid[m] = pal[((m & 6) << 2) + 6 + (m & 1)];
        }
        if (!wt.hires) {
          var sep = Math.round(curProg * 0.125);
          var crackX = this.crackX;
          for (var y = 0; y < SRC_H; y++) {
            var wcx = crackX[y] + padLo;
            var leftEdge = wcx - sep;
            var rightEdge = wcx + sep;
            var wRowBase = y * loW;
            var leftEnd = leftEdge < 0 ? 0 : (leftEdge > loW ? loW : leftEdge);
            var midEnd = rightEdge + 1 < leftEnd ? leftEnd : (rightEdge + 1 > loW ? loW : rightEdge + 1);
            var leftSolidEnd = sep > 0 ? Math.min(leftEnd, loW - sep) : leftEnd;
            var rightBgStart = Math.max(midEnd, sep);
            var nEdge = cntArr[y];
            var eBase = y * MAX_ROW_EDGES;
            var bm = xorArr[y];
            var ei = 0;
            var wx = 0;
            while (wx < loW) {
              var nextEdge = ei < nEdge ? exArr[eBase + ei] : loW;
              var segEnd = nextEdge < loW ? nextEdge : loW;
              if (wx < segEnd) {
                var c0 = mCol0[bm], c1 = mCol1[bm], c2 = mCol2[bm], mc = mMid[bm];
                var x = wx;
                if (x < leftSolidEnd) {
                  var end0 = segEnd < leftSolidEnd ? segEnd : leftSolidEnd;
                  for (; x < end0; x++) {
                    var s = wSlots[wRowBase + x + sep];
                    outFb[wRowBase + x] = s === 0 ? c0 : (s === 1 ? c1 : c2);
                  }
                }
                if (x < leftEnd && x < segEnd) {
                  var end1 = segEnd < leftEnd ? segEnd : leftEnd;
                  outFb.fill(c1, wRowBase + x, wRowBase + end1);
                  x = end1;
                }
                if (x < midEnd && x < segEnd) {
                  var end2 = segEnd < midEnd ? segEnd : midEnd;
                  outFb.fill(mc, wRowBase + x, wRowBase + end2);
                  x = end2;
                }
                if (x < rightBgStart && x < segEnd) {
                  var end3 = segEnd < rightBgStart ? segEnd : rightBgStart;
                  outFb.fill(c1, wRowBase + x, wRowBase + end3);
                  x = end3;
                }
                if (x < segEnd) {
                  for (; x < segEnd; x++) {
                    var s = wSlots[wRowBase + x - sep];
                    outFb[wRowBase + x] = s === 0 ? c0 : (s === 1 ? c1 : c2);
                  }
                }
              }
              wx = segEnd;
              while (ei < nEdge && exArr[eBase + ei] === wx) {
                bm ^= ebArr[eBase + ei++];
              }
            }
          }
        } else {
          var hiW = loW << 1;
          var padHi = padLo << 1;
          var sepHi = Math.round(curProg * 0.25);
          var sepMax = hiW - 1;
          var crackXHi = this.crackXHi;
          for (var y = 0; y < SRC_H; y++) {
            var hcx = crackXHi[y] + padHi;
            var leftEdge = hcx - sepHi;
            var rightEdge = hcx + sepHi;
            var rowBase = y * hiW;
            var bgRowBase = y * loW;
            var leftEnd = leftEdge < 0 ? 0 : (leftEdge > hiW ? hiW : leftEdge);
            var midEnd = rightEdge + 2 < leftEnd ? leftEnd : (rightEdge + 2 > hiW ? hiW : rightEdge + 2);
            var leftSolidEnd = sepHi > 0 ? Math.min(leftEnd, hiW - sepHi) : leftEnd;
            var rightBgStart = Math.max(midEnd, sepHi > sepMax ? sepMax : sepHi);
            var nEdge = cntArr[y];
            var eBase = y * MAX_ROW_EDGES;
            var bm = xorArr[y];
            var ei = 0;
            var hx = 0;
            while (hx < hiW) {
              var nextEdge = ei < nEdge ? exArr[eBase + ei] : hiW;
              var segEnd = nextEdge < hiW ? nextEdge : hiW;
              if (hx < segEnd) {
                var c0 = mCol0[bm], c1 = mCol1[bm], c2 = mCol2[bm], mc = mMid[bm];
                var x = hx;
                if (x < leftSolidEnd) {
                  var end0 = segEnd < leftSolidEnd ? segEnd : leftSolidEnd;
                  if (((x + sepHi) & 1) !== 0 && x < end0) {
                    var s = wSlots[bgRowBase + ((x + sepHi) >>> 1)];
                    outFb[rowBase + x] = s === 0 ? c0 : (s === 1 ? c1 : c2);
                    x++;
                  }
                  var end0Pair = end0 - 1;
                  var bi = bgRowBase + ((x + sepHi) >>> 1);
                  for (; x < end0Pair; x += 2, bi++) {
                    var s = wSlots[bi];
                    var col = s === 0 ? c0 : (s === 1 ? c1 : c2);
                    outFb[rowBase + x] = col;
                    outFb[rowBase + x + 1] = col;
                  }
                  if (x < end0) {
                    var s = wSlots[bi];
                    outFb[rowBase + x] = s === 0 ? c0 : (s === 1 ? c1 : c2);
                    x++;
                  }
                }
                if (x < leftEnd && x < segEnd) {
                  var end1 = segEnd < leftEnd ? segEnd : leftEnd;
                  outFb.fill(c1, rowBase + x, rowBase + end1);
                  x = end1;
                }
                if (x < midEnd && x < segEnd) {
                  var end2 = segEnd < midEnd ? segEnd : midEnd;
                  outFb.fill(mc, rowBase + x, rowBase + end2);
                  x = end2;
                }
                if (x < rightBgStart && x < segEnd) {
                  var end3 = segEnd < rightBgStart ? segEnd : rightBgStart;
                  outFb.fill(c1, rowBase + x, rowBase + end3);
                  x = end3;
                }
                if (x < segEnd) {
                  if (((x - sepHi) & 1) !== 0 && x < segEnd) {
                    var s = wSlots[bgRowBase + ((x - sepHi) >>> 1)];
                    outFb[rowBase + x] = s === 0 ? c0 : (s === 1 ? c1 : c2);
                    x++;
                  }
                  var end4Pair = segEnd - 1;
                  var bi = bgRowBase + ((x - sepHi) >>> 1);
                  for (; x < end4Pair; x += 2, bi++) {
                    var s = wSlots[bi];
                    var col = s === 0 ? c0 : (s === 1 ? c1 : c2);
                    outFb[rowBase + x] = col;
                    outFb[rowBase + x + 1] = col;
                  }
                  if (x < segEnd) {
                    var s = wSlots[bi];
                    outFb[rowBase + x] = s === 0 ? c0 : (s === 1 ? c1 : c2);
                  }
                }
              }
              hx = segEnd;
              while (ei < nEdge && exArr[eBase + ei] === hx) {
                bm ^= ebArr[eBase + ei++];
              }
            }
          }
        }
        return;
      }
      var sep = a > 0 ? Math.round(curProg * 0.125) : (this.progress >> 3);
      var crackX = this.crackX;
      this._ensureMask43();
      var bgPx = this.bgPixels;
      var beamMask = this.beamMask;
      var direct320 = width === SRC_W && height === SRC_H;
      var dst = direct320 ? outFb : this.canvas;
      for (var y = 0; y < SRC_H; y++) {
        var cx = crackX[y];
        var leftEdge = cx - sep;
        var rightEdge = cx + sep;
        var rowBase = y * SRC_W;
        var leftEnd = leftEdge < 0 ? 0 : (leftEdge > SRC_W ? SRC_W : leftEdge);
        var midEnd = rightEdge + 1 < leftEnd ? leftEnd : (rightEdge + 1 > SRC_W ? SRC_W : rightEdge + 1);
        var leftSolidEnd = sep > 0 ? Math.min(leftEnd, SRC_W - sep) : leftEnd;
        var x = 0;
        for (; x < leftSolidEnd; x++) {
          var bm = beamMask[rowBase + x];
          dst[rowBase + x] = pal[((bm & 6) << 2) + (bm & 1) * 3 + slotLut[bgPx[rowBase + x + sep]]];
        }
        for (; x < leftEnd; x++) {
          var bm = beamMask[rowBase + x];
          dst[rowBase + x] = pal[((bm & 6) << 2) + (bm & 1) * 3 + 1];
        }
        for (; x < midEnd; x++) {
          var bm = beamMask[rowBase + x];
          dst[rowBase + x] = pal[((bm & 6) << 2) + 6 + (bm & 1)];
        }
        var rightBgStart = Math.max(midEnd, sep);
        for (; x < rightBgStart && x < SRC_W; x++) {
          var bm = beamMask[rowBase + x];
          dst[rowBase + x] = pal[((bm & 6) << 2) + (bm & 1) * 3 + 1];
        }
        for (; x < SRC_W; x++) {
          var bm = beamMask[rowBase + x];
          dst[rowBase + x] = pal[((bm & 6) << 2) + (bm & 1) * 3 + slotLut[bgPx[rowBase + x - sep]]];
        }
      }
      if (direct320) {
        return;
      } else if (width === 640 && height === SRC_H) {
        for (var y = 0; y < SRC_H; y++) {
          var srcBase = y * SRC_W;
          var dstBase = y * 640;
          for (var sx = 0; sx < SRC_W; sx++) {
            var c = dst[srcBase + sx];
            outFb[dstBase + sx * 2] = c;
            outFb[dstBase + sx * 2 + 1] = c;
          }
        }
      } else {
        var stepX = ((SRC_W << 16) / (width || 1)) >>> 0;
        for (var dy = 0; dy < height; dy++) {
          var sy = ((dy * SRC_H) / height) | 0;
          var srcBase = sy * SRC_W;
          var dstBase = dy * width;
          var sxFp = 0;
          for (var dx = 0; dx < width; dx++) {
            outFb[dstBase + dx] = dst[srcBase + (sxFp >>> 16)];
            sxFp = (sxFp + stepX) >>> 0;
          }
        }
      }
    };
    return { Part06Crack: Part06Crack };
  })();
  var Part06Crack = __mod8.Part06Crack;
  var __mod9 = (function () {
  var SRC_W = 320;
  var SRC_H = 256;
  var INIT_CX = 100;
  var INIT_CY = 128;
  var INIT_SCALE = 130;
  var EMITTERS = [
    [0, 0, -150], [0, 0, 150],
    [-150, 0, 0], [150, 0, 0],
    [0, -150, 0], [0, 150, 0],
  ];
  var ROT_VELS = [
    [14, 4, 84],
    [69, 16, 32],
    [23, 32, 71],
    [-15, -34, 23],
  ];
  var BG_REMAP = new Uint8Array([3, 1, 0, 2]);
  function Part07Beams(assets) {
      this.bgPixels = assets['part04_bg.bin'];
      this.bgShifted = new Uint8Array(SRC_W * SRC_H);
      for (var i = 0; i < SRC_W * SRC_H; i++) {
        this.bgShifted[i] = BG_REMAP[this.bgPixels[i] & 3] << 4;
      }
      var palBytes = assets['part07_palette.bin'];
      this.targetPalRgb = new Uint32Array(64);
      for (var i = 0; i < 64; i++) {
        this.targetPalRgb[i] = readU32LE(palBytes, i * 4);
      }
      this.beamDelta = new Int8Array(SRC_H * (SRC_W + 1));
      this.portalMask = new Uint8Array(SRC_W * SRC_H);
      this.canvas = new Uint32Array(SRC_W * SRC_H);
      this.livePal64 = new Uint32Array(64);
      this.wingPal4 = new Uint32Array(4); // Wing beam palette (kept for compatibility)
      this.wideLoW = 0;
      this.wideBufW = 0;
      this.wideBgShifted = null;
      this.wideBeamDelta = null;
      this.widePortalMask = null;
      this.wideCanvas = null;
      this.emittersRot = [];
      for (var ei = 0; ei < 6; ei++) {
        this.emittersRot.push({ x: 0, y: 0, z: 1 });
      }
      this.reset();
    }
  Part07Beams.prototype.reset = function () {
      this.vblTick = 0;
      this.phaseTick = 0;
      this.angX = 0;
      this.angY = 0;
      this.angZ = 0;
      this.beatCtr = 0;
      this.posXAng = 0;
      this.posYAng = 0;
      this.sphCx = INIT_CX;
      this.sphCy = INIT_CY;
      this.sphScale = INIT_SCALE;
      this.drawCx = INIT_CX;
      this.drawCy = INIT_CY;
      this.drawScale = INIT_SCALE;
      var wPad = this.wideLoW > SRC_W ? ((this.wideLoW - SRC_W) >>> 1) : 52;
      this.wideSphCx = INIT_CX + wPad;
      this.drawWideCx = INIT_CX + wPad;
      this.prevAngX = 0;
      this.prevAngY = 0;
      this.prevAngZ = 0;
      this.prevDrawCx = INIT_CX;
      this.prevDrawWideCx = this.drawWideCx;
      this.prevDrawCy = INIT_CY;
      this.prevDrawScale = INIT_SCALE;
      this.hasPrevBeams = false;
      this.rotInterpDirty = false;
      this.beamDelta.fill(0);
      this.portalMask.fill(0);
      this.canvas.fill(packAbgr(255, 255, 255));
      this._updateRotation();
      this._updatePalette();
    };
  Part07Beams.prototype.stepVbl = function () {
      var oldDrawCx = this.drawCx;
      var oldDrawWideCx = this.drawWideCx;
      var oldDrawCy = this.drawCy;
      var oldDrawScale = this.drawScale;
      var oldAngX = this.angX;
      var oldAngY = this.angY;
      var oldAngZ = this.angZ;
      this.drawCx = this.sphCx;
      this.drawWideCx = this.wideSphCx;
      this.drawCy = this.sphCy;
      this.drawScale = this.sphScale;
      var phase = ((this.phaseTick / 0xE1) | 0) % 4;
      var vel = ROT_VELS[phase];
      this.angX = (this.angX + vel[0]) & 0xFFFF;
      this.angY = (this.angY + vel[1]) & 0xFFFF;
      this.angZ = (this.angZ + vel[2]) & 0xFFFF;
      this.phaseTick = (this.phaseTick + 1) % (0xE1 * 4);
      if (!this.hasPrevBeams) {
        this.prevDrawCx = this.drawCx;
        this.prevDrawWideCx = this.drawWideCx;
        this.prevDrawCy = this.drawCy;
        this.prevDrawScale = this.drawScale;
        this.prevAngX = this.angX;
        this.prevAngY = this.angY;
        this.prevAngZ = this.angZ;
        this.hasPrevBeams = true;
      } else {
        this.prevDrawCx = oldDrawCx;
        this.prevDrawWideCx = oldDrawWideCx;
        this.prevDrawCy = oldDrawCy;
        this.prevDrawScale = oldDrawScale;
        this.prevAngX = oldAngX;
        this.prevAngY = oldAngY;
        this.prevAngZ = oldAngZ;
      }
      this.rotInterpDirty = false;
      this._updateRotation();
      this._updatePalette();
      var t = this.beatCtr - 14;
      if (t === 14) {
        this.beatCtr = 0;
        t = -14;
      }
      this.sphScale = divTrunc(t * t * 0x37, 0xC4) + 0x50;
      this.beatCtr++;
      var sinX = sinQ8((this.posXAng & 0xFFE) >>> 1);
      this.sphCx = 160 + ((sinX * 0x41) >> 8);
      var ww = this.wideLoW > SRC_W ? this.wideLoW : 424;
      var wHalf = ww >>> 1;
      var wAmp = Math.max(0x41, wHalf - 98);
      this.wideSphCx = wHalf + ((sinX * wAmp) >> 8);
      this.sphCy = 128 + ((sinQ8((this.posYAng & 0xFFE) >>> 1) * 0x23) >> 8);
      this.posXAng = (this.posXAng + 0x10) & 0xFFFF;
      this.posYAng = (this.posYAng + 0x22) & 0xFFFF;
      this.vblTick = (this.vblTick + 1) >>> 0;
    };
  Part07Beams.prototype._updateRotation = function (angX, angY, angZ) { if (angX === undefined) angX = this.angX; if (angY === undefined) angY = this.angY; if (angZ === undefined) angZ = this.angZ;
      var a = (angX & 0xFFE) >>> 1;
      var b = (angY & 0xFFE) >>> 1;
      var c = (angZ & 0xFFE) >>> 1;
      var a3 = a - b, a4 = a + c, a5 = a - c;
      var d0 = a + b, d1 = b - c, d2 = b + c;
      var d3 = a - b + c, d4 = a + b + c, d5 = a + b - c, d6 = a - b - c;
      var m0 = (cosQ8(d2) + cosQ8(d1)) >> 1;
      var m1 = (sinQ8(d1) - sinQ8(d2)) >> 1;
      var m2 = -sinQ8(b);
      var m3 = (((cosQ8(d4) + cosQ8(d5) - cosQ8(d3) - cosQ8(d6)) >> 1) + sinQ8(a4) - sinQ8(a5)) >> 1;
      var m4 = (((sinQ8(d5) + sinQ8(d3) - sinQ8(d4) - sinQ8(d6)) >> 1) + cosQ8(a4) + cosQ8(a5)) >> 1;
      var m5 = (-sinQ8(d0) - sinQ8(a3)) >> 1;
      var m6 = (((sinQ8(d4) + sinQ8(d5) - sinQ8(d3) - sinQ8(d6)) >> 1) + cosQ8(a5) - cosQ8(a4)) >> 1;
      var m7 = (((cosQ8(d4) - cosQ8(d5) - cosQ8(d3) + cosQ8(d6)) >> 1) + sinQ8(a4) + sinQ8(a5)) >> 1;
      var m8 = (cosQ8(d0) + cosQ8(a3)) >> 1;
      for (var i = 0; i < 6; i++) {
        var em = EMITTERS[i];
        var ex0 = em[0], ey0 = em[1], ez0 = em[2];
        var er = this.emittersRot[i];
        er.x = (m0 * ex0 + m1 * ey0 + m2 * ez0) >> 8;
        er.y = (m3 * ex0 + m4 * ey0 + m5 * ez0) >> 8;
        var ez = (m6 * ex0 + m7 * ey0 + m8 * ez0) >> 8;
        if (ez === 0) ez = 1;
        er.z = ez;
      }
    };
  Part07Beams.prototype._updatePalette = function () {
      var minZ = -140;
      for (var i = 0; i < 6; i++) {
        if (this.emittersRot[i].z <= -140) {
          minZ = this.emittersRot[i].z;
          break;
        }
      }
      var d0 = clamp(150 + minZ, 0, 10);
      var target = this.targetPalRgb;
      var live = this.livePal64;
      for (var i = 0; i < 64; i++) {
        var c = target[i];
        var cr = (c >>> 16) & 0xFF;
        var cg = (c >>> 8) & 0xFF;
        var cb = c & 0xFF;
        var r = clamp(255 + divTrunc((cr - 255) * d0, 10), 0, 255);
        var g = clamp(255 + divTrunc((cg - 255) * d0, 10), 0, 255);
        var b = clamp(255 + divTrunc((cb - 255) * d0, 10), 0, 255);
        live[i] = packAbgr(r, g, b);
      }
      var w0 = clamp(255 + divTrunc(-255 * d0, 10), 0, 255);
      this.wingPal4[0] = packAbgr(w0, w0, w0);
      this.wingPal4[1] = live[2];
      this.wingPal4[2] = live[4];
      this.wingPal4[3] = live[6];
    };
  Part07Beams.prototype.render = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      var a = (alpha > 0 && alpha < 1 && this.hasPrevBeams) ? alpha : 0;
      var origDrawCx = this.drawCx;
      var origDrawWideCx = this.drawWideCx;
      var origDrawCy = this.drawCy;
      var origDrawScale = this.drawScale;
      if (a > 0) {
        var dax = ((this.angX - this.prevAngX) << 16) >> 16;
        var day = ((this.angY - this.prevAngY) << 16) >> 16;
        var daz = ((this.angZ - this.prevAngZ) << 16) >> 16;
        this._updateRotation(
          (this.prevAngX + Math.round(dax * a)) & 0xFFFF,
          (this.prevAngY + Math.round(day * a)) & 0xFFFF,
          (this.prevAngZ + Math.round(daz * a)) & 0xFFFF
        );
        this.drawCx = Math.round(this.prevDrawCx + (this.drawCx - this.prevDrawCx) * a);
        this.drawWideCx = Math.round(this.prevDrawWideCx + (this.drawWideCx - this.prevDrawWideCx) * a);
        this.drawCy = Math.round(this.prevDrawCy + (this.drawCy - this.prevDrawCy) * a);
        this.drawScale = Math.round(this.prevDrawScale + (this.drawScale - this.prevDrawScale) * a);
        this.rotInterpDirty = true;
      } else if (this.rotInterpDirty) {
        this.rotInterpDirty = false;
        this._updateRotation();
      }
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        this._renderWide(outFb, width, wt.loW, wt.hires);
        if (a > 0) {
          this.drawCx = origDrawCx; this.drawWideCx = origDrawWideCx;
          this.drawCy = origDrawCy; this.drawScale = origDrawScale;
        }
        return;
      }
      var cxB = this.drawCx;
      var cyB = this.drawCy;
      var scB = this.drawScale;
      var sphR = (160 * scB) >> 8;
      var sphR2 = sphR * sphR;
      for (var i = 0; i < 6; i++) {
        var e = this.emittersRot[i];
        var dxF = (e.x * scB) >> 8;
        var dyF = (e.y * scB) >> 8;
        var lenXy = Math.sqrt(dxF * dxF + dyF * dyF);
        if (lenXy < 2.0) continue;
        var px = cxB + dxF;
        var py = cyB + dyF;
        var rPortal = (180.0 * scB) / (e.z + 800);
        var ux = dxF / lenXy;
        var uy = dyF / lenXy;
        var tx = -uy * rPortal;
        var ty = ux * rPortal;
        var bx0 = px + tx, by0 = py + ty;
        var bx1 = px - tx, by1 = py - ty;
        var q0x = bx0 + dxF, q0y = by0 + dyF;
        var q1x = bx1 + dxF, q1y = by1 + dyF;
        var flare = 138.0 / 128.0;
        var q0xW = q1x + (q0x - q1x) * flare;
        var q0yW = q1y + (q0y - q1y) * flare;
        var q1xW = q0x + (q1x - q0x) * flare;
        var q1yW = q0y + (q1y - q0y) * flare;
        var r0x = q0xW - bx0, r0y = q0yW - by0;
        var r0Len = Math.max(1.0, Math.sqrt(r0x * r0x + r0y * r0y));
        var r1x = q1xW - bx1, r1y = q1yW - by1;
        var r1Len = Math.max(1.0, Math.sqrt(r1x * r1x + r1y * r1y));
        var farDist = 520.0;
        var fx0 = bx0 + (r0x / r0Len) * farDist;
        var fy0 = by0 + (r0y / r0Len) * farDist;
        var fx1 = bx1 + (r1x / r1Len) * farDist;
        var fy1 = by1 + (r1y / r1Len) * farDist;
        this._fillBeamTri(bx0, by0, bx1, by1, fx1, fy1);
        this._fillBeamTri(bx0, by0, fx1, fy1, fx0, fy0);
      }
      var portalMask = this.portalMask;
      for (var i = 0; i < 6; i++) {
        var e = this.emittersRot[i];
        if (e.z >= 0) continue;
        var dxF = (e.x * scB) >> 8;
        var dyF = (e.y * scB) >> 8;
        var px = cxB + dxF;
        var py = cyB + dyF;
        var rMaj = (180.0 * scB) / (e.z + 800);
        var cosTilt = Math.max(0.12, -e.z / 150.0);
        var rMin = rMaj * cosTilt;
        var lenXy = Math.sqrt(dxF * dxF + dyF * dyF);
        var ux = lenXy > 0.001 ? dxF / lenXy : 1.0;
        var uy = lenXy > 0.001 ? dyF / lenXy : 0.0;
        var bound = Math.ceil(rMaj) + 1;
        var ix0 = Math.max(0, Math.floor(px) - bound);
        var ix1 = Math.min(SRC_W - 1, Math.ceil(px) + bound);
        var iy0 = Math.max(0, Math.floor(py) - bound);
        var iy1 = Math.min(SRC_H - 1, Math.ceil(py) + bound);
        var invMaj2 = 1.0 / (rMaj * rMaj);
        var invMin2 = 1.0 / (rMin * rMin);
        var qA = ux * ux * invMin2 + uy * uy * invMaj2;
        var qBk = 2.0 * ux * uy * (invMin2 - invMaj2);
        var qCk = uy * uy * invMin2 + ux * ux * invMaj2;
        var inv2A = 0.5 / qA;
        for (var y = iy0; y <= iy1; y++) {
          var ry = y - py;
          var qB = qBk * ry;
          var qC = qCk * ry * ry - 1.0;
          var disc = qB * qB - 4.0 * qA * qC;
          if (disc < 0) continue;
          var sd = Math.sqrt(disc);
          var x0 = Math.ceil(px + (-qB - sd) * inv2A);
          var x1 = Math.floor(px + (-qB + sd) * inv2A);
          if (x0 < ix0) x0 = ix0;
          if (x1 > ix1) x1 = ix1;
          while (x0 > ix0) {
            var rx = (x0 - 1) - px;
            var al = rx * ux + ry * uy;
            var pe = -rx * uy + ry * ux;
            if (al * al * invMin2 + pe * pe * invMaj2 <= 1.0) x0--; else break;
          }
          while (x0 <= x1) {
            var rx = x0 - px;
            var al = rx * ux + ry * uy;
            var pe = -rx * uy + ry * ux;
            if (al * al * invMin2 + pe * pe * invMaj2 <= 1.0) break; else x0++;
          }
          while (x1 < ix1) {
            var rx = (x1 + 1) - px;
            var al = rx * ux + ry * uy;
            var pe = -rx * uy + ry * ux;
            if (al * al * invMin2 + pe * pe * invMaj2 <= 1.0) x1++; else break;
          }
          while (x1 >= x0) {
            var rx = x1 - px;
            var al = rx * ux + ry * uy;
            var pe = -rx * uy + ry * ux;
            if (al * al * invMin2 + pe * pe * invMaj2 <= 1.0) break; else x1--;
          }
          if (x0 <= x1) {
            var rowBase = y * SRC_W;
            portalMask.fill(1, rowBase + x0, rowBase + x1 + 1);
          }
        }
      }
      var bgShifted = this.bgShifted;
      var beamDelta = this.beamDelta;
      var pal64 = this.livePal64;
      var direct320 = width === SRC_W && height === SRC_H;
      var dstBuf = direct320 ? outFb : this.canvas;
      var dStride = SRC_W + 1;
      for (var y = 0; y < SRC_H; y++) {
        var dy = y - cyB;
        var rem = sphR2 - dy * dy;
        var rowBase = y * SRC_W;
        var dRow = y * dStride;
        var bc = 0;
        if (rem < 0) {
          for (var x = 0; x < SRC_W; x++) {
            var d = beamDelta[dRow + x];
            if (d !== 0) { bc += d; beamDelta[dRow + x] = 0; }
            var idx = rowBase + x;
            var p = portalMask[idx];
            if (p !== 0) portalMask[idx] = 0;
            dstBuf[idx] = pal64[bgShifted[idx] | ((bc < 3 ? bc : 3) << 1) | p];
          }
        } else {
          var half = Math.floor(Math.sqrt(rem));
          var sx0 = cxB - half > 0 ? cxB - half : 0;
          var sx1 = cxB + half < SRC_W - 1 ? cxB + half : SRC_W - 1;
          for (var x = 0; x < sx0; x++) {
            var d = beamDelta[dRow + x];
            if (d !== 0) { bc += d; beamDelta[dRow + x] = 0; }
            var idx = rowBase + x;
            var p = portalMask[idx];
            if (p !== 0) portalMask[idx] = 0;
            dstBuf[idx] = pal64[bgShifted[idx] | ((bc < 3 ? bc : 3) << 1) | p];
          }
          for (var x = sx0; x <= sx1; x++) {
            var d = beamDelta[dRow + x];
            if (d !== 0) { bc += d; beamDelta[dRow + x] = 0; }
            var idx = rowBase + x;
            var p = portalMask[idx];
            if (p !== 0) portalMask[idx] = 0;
            dstBuf[idx] = pal64[bgShifted[idx] | 8 | ((bc < 3 ? bc : 3) << 1) | p];
          }
          for (var x = sx1 + 1; x < SRC_W; x++) {
            var d = beamDelta[dRow + x];
            if (d !== 0) { bc += d; beamDelta[dRow + x] = 0; }
            var idx = rowBase + x;
            var p = portalMask[idx];
            if (p !== 0) portalMask[idx] = 0;
            dstBuf[idx] = pal64[bgShifted[idx] | ((bc < 3 ? bc : 3) << 1) | p];
          }
        }
        beamDelta[dRow + SRC_W] = 0;
      }
      if (direct320) {
        if (a > 0) {
          this.drawCx = origDrawCx; this.drawWideCx = origDrawWideCx;
          this.drawCy = origDrawCy; this.drawScale = origDrawScale;
        }
        return;
      }
      var canvas = this.canvas;
      if (width === 640 && height === SRC_H) {
        for (var i = 0, d = 0; i < SRC_W * SRC_H; i++, d += 2) {
          var px = canvas[i];
          outFb[d] = px;
          outFb[d + 1] = px;
        }
        if (a > 0) {
          this.drawCx = origDrawCx; this.drawWideCx = origDrawWideCx;
          this.drawCy = origDrawCy; this.drawScale = origDrawScale;
        }
        return;
      }
      var stepX = ((SRC_W << 16) / (width || 1)) >>> 0;
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * SRC_H) / height) | 0;
        var srcBase = sy * SRC_W;
        var dstBase = dy * width;
        var sxFp = 0;
        for (var dx = 0; dx < width; dx++) {
          outFb[dstBase + dx] = canvas[srcBase + (sxFp >>> 16)];
          sxFp = (sxFp + stepX) >>> 0;
        }
      }
      if (a > 0) {
        this.drawCx = origDrawCx; this.drawWideCx = origDrawWideCx;
        this.drawCy = origDrawCy; this.drawScale = origDrawScale;
      }
    };
  Part07Beams.prototype._fillBeamTri = function (x0, y0, x1, y1, x2, y2) {
      var t;
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
      if (y1 > y2) { t = x1; x1 = x2; x2 = t; t = y1; y1 = y2; y2 = t; }
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
      var totalH = y2 - y0;
      if (totalH < 0.5) return;
      var iyStart = Math.max(0, Math.ceil(y0));
      var iyEnd = Math.min(SRC_H - 1, Math.floor(y2));
      if (iyStart > iyEnd) return;
      var beamDelta = this.beamDelta;
      var dStride = SRC_W + 1;
      for (var y = iyStart; y <= iyEnd; y++) {
        var xa = x0 + (x2 - x0) * ((y - y0) / totalH);
        var xb;
        if (y < y1 && (y1 - y0) >= 0.5) {
          xb = x0 + (x1 - x0) * ((y - y0) / (y1 - y0));
        } else if ((y2 - y1) >= 0.5) {
          xb = x1 + (x2 - x1) * ((y - y1) / (y2 - y1));
        } else {
          xb = x1;
        }
        var ix0 = Math.max(0, Math.ceil(xa < xb ? xa : xb));
        var ix1 = Math.min(SRC_W - 1, Math.floor(xa > xb ? xa : xb));
        if (ix0 > ix1) continue;
        var dRow = y * dStride;
        beamDelta[dRow + ix0]++;
        beamDelta[dRow + ix1 + 1]--;
      }
    };
  Part07Beams.prototype._fillBeamTriW = function (beamDelta, dStride, maxW, x0, y0, x1, y1, x2, y2) {
      var t;
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
      if (y1 > y2) { t = x1; x1 = x2; x2 = t; t = y1; y1 = y2; y2 = t; }
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
      var totalH = y2 - y0;
      if (totalH < 0.5) return;
      var iyStart = Math.max(0, Math.ceil(y0));
      var iyEnd = Math.min(SRC_H - 1, Math.floor(y2));
      if (iyStart > iyEnd) return;
      for (var y = iyStart; y <= iyEnd; y++) {
        var xa = x0 + (x2 - x0) * ((y - y0) / totalH);
        var xb;
        if (y < y1 && (y1 - y0) >= 0.5) {
          xb = x0 + (x1 - x0) * ((y - y0) / (y1 - y0));
        } else if ((y2 - y1) >= 0.5) {
          xb = x1 + (x2 - x1) * ((y - y1) / (y2 - y1));
        } else {
          xb = x1;
        }
        var ix0 = Math.max(0, Math.ceil(xa < xb ? xa : xb));
        var ix1 = Math.min(maxW - 1, Math.floor(xa > xb ? xa : xb));
        if (ix0 > ix1) continue;
        var dRow = y * dStride;
        beamDelta[dRow + ix0]++;
        beamDelta[dRow + ix1 + 1]--;
      }
    };
  Part07Beams.prototype.warmup = function (loW, scratchFb) {
      var isWide = loW > SRC_W;
      if (isWide) {
        var dStride = loW + 1;
        if (this.wideBufW !== loW || !this.wideBeamDelta) {
          this.wideBufW = loW;
          this.wideBeamDelta = new Int8Array(SRC_H * dStride);
          this.widePortalMask = new Uint8Array(loW * SRC_H);
          this.wideCanvas = new Uint32Array(loW * SRC_H);
          var wideBg = getWideBg(this.bgPixels, 'part04', loW);
          this.wideBgShifted = new Uint8Array(loW * SRC_H);
          for (var i = 0; i < loW * SRC_H; i++) {
            this.wideBgShifted[i] = BG_REMAP[wideBg[i] & 3] << 4;
          }
        }
      }
      var dstW = isWide ? loW : SRC_W;
      if (scratchFb && scratchFb.length >= dstW * SRC_H) {
        this.stepVbl(0x0D00);
        this.render(scratchFb, dstW, SRC_H, 0.5);
      }
      this.reset();
    };
  Part07Beams.prototype._renderWide = function (outFb, width, loW, hires) {
      var dStride = loW + 1;
      if (this.wideBufW !== loW || !this.wideBeamDelta) {
        this.wideBufW = loW;
        this.wideBeamDelta = new Int8Array(SRC_H * dStride);
        this.widePortalMask = new Uint8Array(loW * SRC_H);
        this.wideCanvas = new Uint32Array(loW * SRC_H);
        var wideBg = getWideBg(this.bgPixels, 'part04', loW);
        this.wideBgShifted = new Uint8Array(loW * SRC_H);
        for (var i = 0; i < loW * SRC_H; i++) {
          this.wideBgShifted[i] = BG_REMAP[wideBg[i] & 3] << 4;
        }
      }
      var wDelta = this.wideBeamDelta;
      var cxB = this.drawWideCx;
      var cyB = this.drawCy;
      var scB = this.drawScale;
      var sphR = (160 * scB) >> 8;
      var sphR2 = sphR * sphR;
      var farDist = loW + 220.0;
      for (var i = 0; i < 6; i++) {
        var e = this.emittersRot[i];
        var dxF = (e.x * scB) >> 8;
        var dyF = (e.y * scB) >> 8;
        var lenXy = Math.sqrt(dxF * dxF + dyF * dyF);
        if (lenXy < 2.0) continue;
        var px = cxB + dxF;
        var py = cyB + dyF;
        var rPortal = (180.0 * scB) / (e.z + 800);
        var ux = dxF / lenXy;
        var uy = dyF / lenXy;
        var tx = -uy * rPortal;
        var ty = ux * rPortal;
        var bx0 = px + tx, by0 = py + ty;
        var bx1 = px - tx, by1 = py - ty;
        var q0x = bx0 + dxF, q0y = by0 + dyF;
        var q1x = bx1 + dxF, q1y = by1 + dyF;
        var flare = 138.0 / 128.0;
        var q0xW = q1x + (q0x - q1x) * flare;
        var q0yW = q1y + (q0y - q1y) * flare;
        var q1xW = q0x + (q1x - q0x) * flare;
        var q1yW = q0y + (q1y - q0y) * flare;
        var r0x = q0xW - bx0, r0y = q0yW - by0;
        var r0Len = Math.max(1.0, Math.sqrt(r0x * r0x + r0y * r0y));
        var r1x = q1xW - bx1, r1y = q1yW - by1;
        var r1Len = Math.max(1.0, Math.sqrt(r1x * r1x + r1y * r1y));
        var fx0 = bx0 + (r0x / r0Len) * farDist;
        var fy0 = by0 + (r0y / r0Len) * farDist;
        var fx1 = bx1 + (r1x / r1Len) * farDist;
        var fy1 = by1 + (r1y / r1Len) * farDist;
        this._fillBeamTriW(wDelta, dStride, loW, bx0, by0, bx1, by1, fx1, fy1);
        this._fillBeamTriW(wDelta, dStride, loW, bx0, by0, fx1, fy1, fx0, fy0);
      }
      var portalMask = this.widePortalMask;
      for (var i = 0; i < 6; i++) {
        var e = this.emittersRot[i];
        if (e.z >= 0) continue;
        var dxF = (e.x * scB) >> 8;
        var dyF = (e.y * scB) >> 8;
        var px = cxB + dxF;
        var py = cyB + dyF;
        var rMaj = (180.0 * scB) / (e.z + 800);
        var cosTilt = Math.max(0.12, -e.z / 150.0);
        var rMin = rMaj * cosTilt;
        var lenXy = Math.sqrt(dxF * dxF + dyF * dyF);
        var ux = lenXy > 0.001 ? dxF / lenXy : 1.0;
        var uy = lenXy > 0.001 ? dyF / lenXy : 0.0;
        var bound = Math.ceil(rMaj) + 1;
        var ix0 = Math.max(0, Math.floor(px) - bound);
        var ix1 = Math.min(loW - 1, Math.ceil(px) + bound);
        var iy0 = Math.max(0, Math.floor(py) - bound);
        var iy1 = Math.min(SRC_H - 1, Math.ceil(py) + bound);
        var invMaj2 = 1.0 / (rMaj * rMaj);
        var invMin2 = 1.0 / (rMin * rMin);
        var qA = ux * ux * invMin2 + uy * uy * invMaj2;
        var qBk = 2.0 * ux * uy * (invMin2 - invMaj2);
        var qCk = uy * uy * invMin2 + ux * ux * invMaj2;
        var inv2A = 0.5 / qA;
        for (var y = iy0; y <= iy1; y++) {
          var ry = y - py;
          var qB = qBk * ry;
          var qC = qCk * ry * ry - 1.0;
          var disc = qB * qB - 4.0 * qA * qC;
          if (disc < 0) continue;
          var sd = Math.sqrt(disc);
          var x0 = Math.ceil(px + (-qB - sd) * inv2A);
          var x1 = Math.floor(px + (-qB + sd) * inv2A);
          if (x0 < ix0) x0 = ix0;
          if (x1 > ix1) x1 = ix1;
          while (x0 > ix0) {
            var rx = (x0 - 1) - px;
            var al = rx * ux + ry * uy;
            var pe = -rx * uy + ry * ux;
            if (al * al * invMin2 + pe * pe * invMaj2 <= 1.0) x0--; else break;
          }
          while (x0 <= x1) {
            var rx = x0 - px;
            var al = rx * ux + ry * uy;
            var pe = -rx * uy + ry * ux;
            if (al * al * invMin2 + pe * pe * invMaj2 <= 1.0) break; else x0++;
          }
          while (x1 < ix1) {
            var rx = (x1 + 1) - px;
            var al = rx * ux + ry * uy;
            var pe = -rx * uy + ry * ux;
            if (al * al * invMin2 + pe * pe * invMaj2 <= 1.0) x1++; else break;
          }
          while (x1 >= x0) {
            var rx = x1 - px;
            var al = rx * ux + ry * uy;
            var pe = -rx * uy + ry * ux;
            if (al * al * invMin2 + pe * pe * invMaj2 <= 1.0) break; else x1--;
          }
          if (x0 <= x1) {
            var rowBase = y * loW;
            portalMask.fill(1, rowBase + x0, rowBase + x1 + 1);
          }
        }
      }
      var wBgShifted = this.wideBgShifted;
      var pal64 = this.livePal64;
      if (!hires) {
        for (var y = 0; y < SRC_H; y++) {
          var dy = y - cyB;
          var rem = sphR2 - dy * dy;
          var rowBase = y * loW;
          var dRow = y * dStride;
          var bc = 0;
          if (rem < 0) {
            for (var wx = 0; wx < loW; wx++) {
              var d = wDelta[dRow + wx];
              if (d !== 0) { bc += d; wDelta[dRow + wx] = 0; }
              var idx = rowBase + wx;
              var p = portalMask[idx];
              if (p !== 0) portalMask[idx] = 0;
              outFb[idx] = pal64[wBgShifted[idx] | ((bc < 3 ? bc : 3) << 1) | p];
            }
          } else {
            var half = Math.floor(Math.sqrt(rem));
            var sx0 = cxB - half > 0 ? cxB - half : 0;
            var sx1 = cxB + half < loW - 1 ? cxB + half : loW - 1;
            for (var wx = 0; wx < sx0; wx++) {
              var d = wDelta[dRow + wx];
              if (d !== 0) { bc += d; wDelta[dRow + wx] = 0; }
              var idx = rowBase + wx;
              var p = portalMask[idx];
              if (p !== 0) portalMask[idx] = 0;
              outFb[idx] = pal64[wBgShifted[idx] | ((bc < 3 ? bc : 3) << 1) | p];
            }
            for (var wx = sx0; wx <= sx1; wx++) {
              var d = wDelta[dRow + wx];
              if (d !== 0) { bc += d; wDelta[dRow + wx] = 0; }
              var idx = rowBase + wx;
              var p = portalMask[idx];
              if (p !== 0) portalMask[idx] = 0;
              outFb[idx] = pal64[wBgShifted[idx] | 8 | ((bc < 3 ? bc : 3) << 1) | p];
            }
            for (var wx = sx1 + 1; wx < loW; wx++) {
              var d = wDelta[dRow + wx];
              if (d !== 0) { bc += d; wDelta[dRow + wx] = 0; }
              var idx = rowBase + wx;
              var p = portalMask[idx];
              if (p !== 0) portalMask[idx] = 0;
              outFb[idx] = pal64[wBgShifted[idx] | ((bc < 3 ? bc : 3) << 1) | p];
            }
          }
          wDelta[dRow + loW] = 0;
        }
      } else {
        for (var y = 0; y < SRC_H; y++) {
          var dy = y - cyB;
          var rem = sphR2 - dy * dy;
          var rowBase = y * loW;
          var dRow = y * dStride;
          var dstBase = y * width;
          var bc = 0;
          if (rem < 0) {
            for (var wx = 0; wx < loW; wx++) {
              var d = wDelta[dRow + wx];
              if (d !== 0) { bc += d; wDelta[dRow + wx] = 0; }
              var idx = rowBase + wx;
              var p = portalMask[idx];
              if (p !== 0) portalMask[idx] = 0;
              var c = pal64[wBgShifted[idx] | ((bc < 3 ? bc : 3) << 1) | p];
              var o = dstBase + (wx << 1);
              outFb[o] = c; outFb[o + 1] = c;
            }
          } else {
            var half = Math.floor(Math.sqrt(rem));
            var sx0 = cxB - half > 0 ? cxB - half : 0;
            var sx1 = cxB + half < loW - 1 ? cxB + half : loW - 1;
            for (var wx = 0; wx < sx0; wx++) {
              var d = wDelta[dRow + wx];
              if (d !== 0) { bc += d; wDelta[dRow + wx] = 0; }
              var idx = rowBase + wx;
              var p = portalMask[idx];
              if (p !== 0) portalMask[idx] = 0;
              var c = pal64[wBgShifted[idx] | ((bc < 3 ? bc : 3) << 1) | p];
              var o = dstBase + (wx << 1);
              outFb[o] = c; outFb[o + 1] = c;
            }
            for (var wx = sx0; wx <= sx1; wx++) {
              var d = wDelta[dRow + wx];
              if (d !== 0) { bc += d; wDelta[dRow + wx] = 0; }
              var idx = rowBase + wx;
              var p = portalMask[idx];
              if (p !== 0) portalMask[idx] = 0;
              var c = pal64[wBgShifted[idx] | 8 | ((bc < 3 ? bc : 3) << 1) | p];
              var o = dstBase + (wx << 1);
              outFb[o] = c; outFb[o + 1] = c;
            }
            for (var wx = sx1 + 1; wx < loW; wx++) {
              var d = wDelta[dRow + wx];
              if (d !== 0) { bc += d; wDelta[dRow + wx] = 0; }
              var idx = rowBase + wx;
              var p = portalMask[idx];
              if (p !== 0) portalMask[idx] = 0;
              var c = pal64[wBgShifted[idx] | ((bc < 3 ? bc : 3) << 1) | p];
              var o = dstBase + (wx << 1);
              outFb[o] = c; outFb[o + 1] = c;
            }
          }
          wDelta[dRow + loW] = 0;
        }
      }
    };
    return { Part07Beams: Part07Beams };
  })();
  var Part07Beams = __mod9.Part07Beams;
  var __mod10 = (function () {
  var SRC_W = 320;
  var HIRES_W = 640;
  var SRC_H = 256;
  var CLUSTER_N = 96;
  var WALK_WORDS = 5849;
  var MAX_ACTIVE_DOTS = 7500;
  var SIN4K_LEN = 4096;
  var NUM_BOLTS = 11;
  var PB_ALPHA = 'acdefhimnoprstuvy';
  var PB_LINES = [
    'use your',
    'perception',
    'to penetrate',
    'the void',
    'of your',
    'mind',
  ];
  var PB_BLUE_PAL = new Uint32Array([
    packAbgr(0x00, 0x00, 0x00), packAbgr(0x00, 0x00, 0x11),
    packAbgr(0x00, 0x00, 0x33), packAbgr(0x00, 0x00, 0x55),
    packAbgr(0x00, 0x00, 0x77), packAbgr(0x00, 0x11, 0xAA),
    packAbgr(0x22, 0x33, 0xCC), packAbgr(0x44, 0x55, 0xFF),
  ]);
  var PB_TEXT_PAL = new Uint32Array([
    packAbgr(0x00, 0x00, 0x00), packAbgr(0xEB, 0xEB, 0xEB),
    packAbgr(0x8F, 0x8F, 0x8F), packAbgr(0xFF, 0xFF, 0xFF),
  ]);
  var WHITE_ABGR = packAbgr(255, 255, 255);
  var BLACK_ABGR = packAbgr(0, 0, 0);
  var CAP_COL1 = packAbgr(0xEB, 0xEB, 0xEB);
  var CAP_COL2 = packAbgr(0x8F, 0x8F, 0x8F);
  var BOWTIE_PAT = [
    [16, -12,  7,  4],
    [18,  14, 10, -5],
    [14, -22,  9,  6],
    [20,   8,  8, -4],
    [16, -14, 11,  5],
    [18,  18,  7, -6],
    [15, -26, 10,  4],
    [22,   6,  8, -3],
    [16, -16,  9,  5],
    [18,  12,  8, -5],
    [15, -18, 10,  4],
    [20,  10,  7, -4],
    [17, -14,  9,  5],
    [19,  16,  8, -5],
  ];
  function fillMaskTri(mask, w, h, x0, y0, x1, y1, x2, y2) {
    var t;
    if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
    if (y1 > y2) { t = x1; x1 = x2; x2 = t; t = y1; y1 = y2; y2 = t; }
    if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
    if (y2 === y0) return;
    var ys = Math.max(0, Math.ceil(y0));
    var ye = Math.min(h - 1, Math.floor(y2));
    var totalH = y2 - y0;
    for (var y = ys; y <= ye; y++) {
      var xa = x0 + (x2 - x0) * ((y - y0) / totalH);
      var xb;
      if (y < y1 && y1 !== y0) xb = x0 + (x1 - x0) * ((y - y0) / (y1 - y0));
      else if (y2 !== y1) xb = x1 + (x2 - x1) * ((y - y1) / (y2 - y1));
      else xb = x1;
      var lx = Math.max(0, Math.ceil(xa < xb ? xa : xb));
      var rx = Math.min(w - 1, Math.floor(xa > xb ? xa : xb));
      var row = y * w;
      for (var x = lx; x <= rx; x++) mask[row + x] = 1;
    }
  }
  function drawBowtieRibbon(mask, w, h, ax, ay, bx, by, edges) {
    for (var i = 0; i < edges.length; i++) {
      var e = edges[i];
      var nx = e[0], ny = e[1], mx = e[2], my = e[3];
      var r1x = mx - ax, r1y = my - ay;
      var r2x = nx - bx, r2y = ny - by;
      var denom = r1x * r2y - r1y * r2x;
      if (Math.abs(denom) > 1e-6) {
        var t = ((bx - ax) * r2y - (by - ay) * r2x) / denom;
        if (t > 0.05 && t < 0.95) {
          var px = ax + t * r1x;
          var py = ay + t * r1y;
          fillMaskTri(mask, w, h, ax, ay, bx, by, px, py);
          fillMaskTri(mask, w, h, px, py, nx, ny, mx, my);
        } else {
          fillMaskTri(mask, w, h, ax, ay, bx, by, nx, ny);
          fillMaskTri(mask, w, h, bx, by, nx, ny, mx, my);
        }
      }
      ax = nx; ay = ny;
      bx = mx; by = my;
    }
  }
  function fadeFromWhiteAbgr(targetAbgr, step) {
    if (step >= 16) return targetAbgr;
    var inv = 16 - step;
    var r = (255 * inv + abgrR(targetAbgr) * step) >>> 4;
    var g = (255 * inv + abgrG(targetAbgr) * step) >>> 4;
    var b = (255 * inv + abgrB(targetAbgr) * step) >>> 4;
    return packAbgr(r, g, b);
  }
  function Part08Void(assets) {
      this.bgRaw = assets['part08_bg.bin'];
      this.capRaw = assets['part08_caption.bin'];
      this.pbFontRaw = assets['part08_phaseb_font.bin'];
      var palRaw = assets['part08_palettes.bin'];
      this.palettes = [];
      for (var p = 0; p < 4; p++) {
        var arr = new Uint32Array(32);
        for (var i = 0; i < 32; i++) {
          var rgb = readU32LE(palRaw, (p * 32 + i) * 4);
          arr[i] = packAbgr((rgb >>> 16) & 0xFF, (rgb >>> 8) & 0xFF, rgb & 0xFF);
        }
        this.palettes.push(arr);
      }
      this.bgPal = new Uint32Array(4);
      for (var i = 0; i < 4; i++) {
        var rgb = readU32LE(palRaw, (128 + i) * 4);
        this.bgPal[i] = packAbgr((rgb >>> 16) & 0xFF, (rgb >>> 8) & 0xFF, rgb & 0xFF);
      }
      var wRaw = assets['part08_phaseb_widths.bin'];
      this.pbDrawW = new Uint16Array(17);
      this.pbAdvW = new Uint16Array(17);
      for (var i = 0; i < 17; i++) {
        this.pbDrawW[i] = readU16LE(wRaw, i * 4);
        this.pbAdvW[i] = readU16LE(wRaw, i * 4 + 2);
      }
      this.sin4k = new Int32Array(SIN4K_LEN + 1024);
      for (var i = 0; i < SIN4K_LEN + 1024; i++) {
        var rad = (i + 0.5) * (2.0 * Math.PI / SIN4K_LEN);
        this.sin4k[i] = Math.round(Math.sin(rad) * 65536.0) | 0;
      }
      this.walkPacked = new Uint32Array(WALK_WORDS);
      this._generateExact3DWalk();
      this.density = new Uint8Array(CLUSTER_N * CLUSTER_N);
      this.pbTextLayer = new Uint8Array(HIRES_W * SRC_H);
      this.pbBoltsFb = new Uint8Array(SRC_W * SRC_H);
      this.wideLoW = 0;
      this.wideBgW = 0;
      this.wideBg = null;
      this.wideBoltsW = 0;
      this.wideBoltsFb = null;
      this.bgLive = new Uint32Array(4);
      this.pbPrng = new Uint16Array(3);
      this.bolts = [];
      for (var bi = 0; bi < NUM_BOLTS; bi++) {
        this.bolts.push({ head: 0, z: 0, px: new Int16Array(8), py: new Int16Array(8) });
      }
      for (var li = 0; li < PB_LINES.length; li++) {
        this._stampPhaseBLine(PB_LINES[li], 56 + li * 24);
      }
      this.reset();
    }
  Part08Void.prototype._generateExact3DWalk = function () {
      var r0 = 0x9881, r1 = 0xDBE2, r2 = 0xABE8, r3 = 0xE063, r4 = 0x2004;
      var x = 0, y = 0, z = 0;
      var wp = this.walkPacked;
      for (var wi = 0; wi < WALK_WORDS; wi++) {
        var packed = 0;
        var stepI = 0;
        while (stepI < 10) {
          var s = r1 + r0; r1 = s & 0xFFFF; var c = s >>> 16;
          s = r2 + r1 + c; r2 = s & 0xFFFF; c = s >>> 16;
          s = r3 + r2 + c; r3 = s & 0xFFFF; c = s >>> 16;
          s = r4 + r3 + c; r4 = s & 0xFFFF; c = s >>> 16;
          s = r0 + r4 + c; r0 = s & 0xFFFF;
          var dir = r4 & 7;
          if (dir > 5) continue;
          var nx = x, ny = y, nz = z;
          if (dir === 0) nx--;
          else if (dir === 1) nx++;
          else if (dir === 2) ny--;
          else if (dir === 3) ny++;
          else if (dir === 4) nz--;
          else nz++;
          if (nx * nx + ny * ny + nz * nz >= 2025) continue;
          x = nx; y = ny; z = nz;
          packed = ((packed << 3) | ((dir + 1) << 1)) >>> 0;
          stepI++;
        }
        wp[wi] = packed >>> 1;
      }
    };
  Part08Void.prototype._stampPhaseBLine = function (line, baseY) {
      var totalW = 0;
      for (var i = 0; i < line.length; i++) {
        var ch = line[i];
        if (ch === ' ') totalW += 18;
        else {
          var ci = PB_ALPHA.indexOf(ch);
          if (ci >= 0) totalW += this.pbAdvW[ci] + 4;
        }
      }
      if (totalW >= 4) totalW -= 4;
      var penX = HIRES_W > totalW ? ((HIRES_W - totalW) >> 1) : 0;
      var font = this.pbFontRaw;
      var layer = this.pbTextLayer;
      for (var i = 0; i < line.length; i++) {
        var ch = line[i];
        if (ch === ' ') { penX += 18; continue; }
        var ci = PB_ALPHA.indexOf(ch);
        if (ci < 0) continue;
        var dw = Math.min(32, this.pbDrawW[ci]);
        for (var gy = 0; gy < 15; gy++) {
          var dy = baseY + gy;
          if (dy >= SRC_H) break;
          var dstBase = dy * HIRES_W;
          var gBase = (ci * 15 + gy) * 32;
          for (var gx = 0; gx < dw; gx++) {
            var v = font[gBase + gx];
            if (v !== 0 && penX + gx < HIRES_W) {
              layer[dstBase + penX + gx] = v;
            }
          }
        }
        penX += this.pbAdvW[ci] + 4;
      }
    };
  Part08Void.prototype._nextPbRand = function () {
      var p = this.pbPrng;
      var d0 = p[0], d1 = p[1], d2 = p[2];
      d1 += d0; var c1 = d1 >>> 16; d1 &= 0xFFFF;
      d2 += d1 + c1; var c2 = d2 >>> 16; d2 &= 0xFFFF;
      d0 = (d0 + d2 + c2) & 0xFFFF;
      p[0] = d0; p[1] = d1; p[2] = d2;
      return p;
    };
  Part08Void.prototype._initBolts = function () {
      this.pbPrng[0] = 0x2D81;
      this.pbPrng[1] = 0xF302;
      this.pbPrng[2] = 0xDD82;
      var zInit = 0x40;
      for (var bi = 0; bi < NUM_BOLTS; bi++) {
        var b = this.bolts[bi];
        b.head = 0;
        b.z = zInit--;
        var r0 = this._nextPbRand();
        var x = (r0[0] & 0xFF) - 0x80;
        var y = (r0[1] & 0xFF) - 0x80;
        b.px[0] = x;
        b.py[0] = y;
        for (var k = 1; k < 8; k++) {
          var rk = this._nextPbRand();
          x += (rk[0] & 0x0F) - 8;
          y += (rk[1] & 0x0F) - 8;
          b.px[k] = x;
          b.py[k] = y;
        }
      }
    };
  Part08Void.prototype.reset = function () {
      this.vbl = 0;
      this.angX = 0;
      this.angY = 0;
      this.angZ = 0;
      this.activeDots = 0;
      this.walkWordIdx = 0;
      this.headX = 0;
      this.headY = 0;
      this.headZ = 0;
      this.palIdx = 0;
      this.dropSwapped = false;
      this.clusterY0 = 49;
      this.prevAngX = 0;
      this.prevAngY = 0;
      this.prevAngZ = 0;
      this.prevClusterY0 = 49;
      this.hasPrevVoid = false;
      this.walkInterpActive = false;
      this.inPhaseB = false;
      this.pbRevealedLines = 0;
      this.pbHidden = false;
      this.pbVbl = 0;
      this.density.fill(0);
      this.pbBoltsFb.fill(0);
      this._initBolts();
    };
  Part08Void.prototype._ensureWideBg = function (loW) {
      if (this.wideBg && this.wideBgW === loW) return;
      this.wideBgW = loW;
      var pad = (loW - SRC_W) >>> 1;
      var raw = this.bgRaw;
      var blue = new Uint8Array(loW * SRC_H);
      for (var y = 0; y < SRC_H; y++) {
        var sRow = y * SRC_W;
        var dRow = y * loW + pad;
        for (var x = 0; x < SRC_W; x++) {
          if (raw[sRow + x] === 1) blue[dRow + x] = 1;
        }
      }
      var rEdges = [];
      var lEdges = [];
      var cx = 0.0, cy = 72.0;
      var idx = 0;
      while (cx < pad + 48) {
        var p = BOWTIE_PAT[idx % BOWTIE_PAT.length];
        cx += p[0];
        cy += p[1] - 2.2;
        var tx = cx + p[3], ty = cy - p[2];
        var bx = cx - p[3], by = cy + p[2];
        rEdges.push([pad + 319 + tx, ty, pad + 319 + bx, by]);
        lEdges.push([pad + 1 - bx, 255 - by + 3, pad + 1 - tx, 255 - ty + 3]);
        idx++;
      }
      drawBowtieRibbon(blue, loW, SRC_H, pad + 319, 66, pad + 319, 78, rEdges);
      drawBowtieRibbon(blue, loW, SRC_H, pad + 1, 180, pad + 1, 192, lEdges);
      var out = new Uint8Array(loW * SRC_H);
      for (var y = 0; y < SRC_H; y++) {
        var row = y * loW;
        var orow = y * SRC_W;
        for (var x = 0; x < loW; x++) {
          var ox = x - pad;
          if (ox >= 1 && ox < SRC_W) {
            out[row + x] = raw[orow + ox];
          } else if (blue[row + x]) {
            out[row + x] = 1;
          } else if (x + 1 < loW && y + 1 < SRC_H && blue[(y + 1) * loW + (x + 1)]) {
            out[row + x] = 3;
          } else {
            out[row + x] = 2;
          }
        }
      }
      this.wideBg = out;
      if (!this.wideBoltsFb || this.wideBoltsW !== loW) {
        this.wideBoltsW = loW;
        this.wideBoltsFb = new Uint8Array(loW * SRC_H);
      }
    };
  Part08Void.prototype.warmup = function (loW, hires, scratchFb) {
      var isWide = loW > SRC_W;
      var dstW = isWide ? (hires ? (loW << 1) : loW) : (hires ? HIRES_W : SRC_W);
      if (isWide) {
        this.wideLoW = loW;
        this._ensureWideBg(loW);
      }
      if (scratchFb && scratchFb.length >= dstW * SRC_H) {
        this.activeDots = 7500;
        this._projectWalk(0x1234, 0x5678, 0x9ABC);
        this.render(scratchFb, dstW, SRC_H, 0.5);
        this.inPhaseB = true;
        this.pbHidden = false;
        this.pbRevealedLines = 6;
        this.bolts[0].z = 12;
        this._stepPhaseB(0x1301);
        this.render(scratchFb, dstW, SRC_H, 0.5);
        this.pbHidden = true;
        this.pbRevealedLines = 0;
        this.render(scratchFb, dstW, SRC_H, 0.0);
      }
      this.reset();
    };
  Part08Void.prototype._drawBoltLineW = function (fb, fbW, x0, y0, x1, y1, shade) {
      var dx = Math.abs(x1 - x0);
      var dy = -Math.abs(y1 - y0);
      var sx = x0 < x1 ? 1 : -1;
      var sy = y0 < y1 ? 1 : -1;
      var err = dx + dy;
      var maxSteps = fbW + SRC_H;
      for (var steps = 0; steps < maxSteps; steps++) {
        if (x0 >= 0 && x0 < fbW && y0 >= 0 && y0 < SRC_H) {
          fb[y0 * fbW + x0] |= shade;
        }
        if (x0 === x1 && y0 === y1) break;
        var e2 = err * 2;
        if (e2 >= dy) { err += dy; x0 += sx; }
        if (e2 <= dx) { err += dx; y0 += sy; }
      }
    };
  Part08Void.prototype._clipDrawBoltW = function (fb, fbW, x0, y0, x1, y1, shade) {
      var maxX = fbW - 1;
      var maxY = SRC_H - 1;
      var dx = x1 - x0;
      var dy = y1 - y0;
      var t0 = 0;
      var t1 = 1;
      var r;
      if (dx === 0) {
        if (x0 < 0 || maxX - x0 < 0) return;
      } else if (dx > 0) {
        r = -x0 / -dx; if (r > t1) return; if (r > t0) t0 = r;
        r = (maxX - x0) / dx; if (r < t0) return; if (r < t1) t1 = r;
      } else {
        r = -x0 / -dx; if (r < t0) return; if (r < t1) t1 = r;
        r = (maxX - x0) / dx; if (r > t1) return; if (r > t0) t0 = r;
      }
      if (dy === 0) {
        if (y0 < 0 || maxY - y0 < 0) return;
      } else if (dy > 0) {
        r = -y0 / -dy; if (r > t1) return; if (r > t0) t0 = r;
        r = (maxY - y0) / dy; if (r < t0) return; if (r < t1) t1 = r;
      } else {
        r = -y0 / -dy; if (r < t0) return; if (r < t1) t1 = r;
        r = (maxY - y0) / dy; if (r > t1) return; if (r > t0) t0 = r;
      }
      var cx0 = Math.round(x0 + t0 * dx);
      var cy0 = Math.round(y0 + t0 * dy);
      var cx1 = Math.round(x0 + t1 * dx);
      var cy1 = Math.round(y0 + t1 * dy);
      this._drawBoltLineW(fb, fbW, cx0, cy0, cx1, cy1, shade);
    };
  Part08Void.prototype._drawBoltLine = function (x0, y0, x1, y1, shade) {
      var dx = Math.abs(x1 - x0);
      var dy = -Math.abs(y1 - y0);
      var sx = x0 < x1 ? 1 : -1;
      var sy = y0 < y1 ? 1 : -1;
      var err = dx + dy;
      var fb = this.pbBoltsFb;
      for (var steps = 0; steps < 400; steps++) {
        if (x0 >= 0 && x0 < SRC_W && y0 >= 0 && y0 < SRC_H) {
          fb[y0 * SRC_W + x0] |= shade;
        }
        if (x0 === x1 && y0 === y1) break;
        var e2 = err * 2;
        if (e2 >= dy) { err += dy; x0 += sx; }
        if (e2 <= dx) { err += dx; y0 += sy; }
      }
    };
  Part08Void.prototype._advanceWalkHead = function () {
      var x = this.headX, y = this.headY, z = this.headZ;
      var wp = this.walkPacked;
      for (var k = 0; k < 3; k++) {
        var wi = this.walkWordIdx + k;
        if (wi >= WALK_WORDS) break;
        var w = wp[wi];
        while (true) {
          var step = w & 7;
          if (step === 0) break;
          w >>>= 3;
          if (step === 1) x--;
          else if (step === 2) x++;
          else if (step === 3) y--;
          else if (step === 4) y++;
          else if (step === 5) z--;
          else if (step === 6) z++;
        }
      }
      this.headX = x;
      this.headY = y;
      this.headZ = z;
      if (this.walkWordIdx + 3 < WALK_WORDS) {
        this.walkWordIdx += 3;
      }
    };
  Part08Void.prototype.stepVbl = function (syncWord) {
      if (syncWord >= 0x1232) {
        this.inPhaseB = true;
      }
      if (this.inPhaseB) {
        this._stepPhaseB(syncWord);
        return;
      }
      var oldAngX = this.angX;
      var oldAngY = this.angY;
      var oldAngZ = this.angZ;
      var oldClusterY0 = this.clusterY0;
      this.vbl++;
      this.angX = (this.angX + 0x13) & 0xFFFF;
      this.angY = (this.angY + 0x48) & 0xFFFF;
      this.angZ = (this.angZ + 0x0A) & 0xFFFF;
      this._advanceWalkHead();
      var localT = this.vbl % 456;
      var dt = localT > 410 ? localT - 410 : 0;
      var drop = ((dt * dt * 0x133) / 0x844) | 0;
      var yStartHw = Math.min(0x12C, 0x5D + drop);
      this.clusterY0 = yStartHw - 0x2C;
      if (!this.hasPrevVoid || this.vbl === 1 || this.clusterY0 < oldClusterY0) {
        this.prevAngX = this.angX;
        this.prevAngY = this.angY;
        this.prevAngZ = this.angZ;
        this.prevClusterY0 = this.clusterY0;
        this.hasPrevVoid = true;
      } else {
        this.prevAngX = oldAngX;
        this.prevAngY = oldAngY;
        this.prevAngZ = oldAngZ;
        this.prevClusterY0 = oldClusterY0;
      }
      if (yStartHw === 0x12C && !this.dropSwapped) {
        this.activeDots = 0;
        this.palIdx = (this.palIdx + 1) & 3;
        this.dropSwapped = true;
      } else if (yStartHw === 0x5D) {
        this.dropSwapped = false;
      }
      if (this.activeDots < MAX_ACTIVE_DOTS) {
        this.activeDots = Math.min(MAX_ACTIVE_DOTS, this.activeDots + 100);
      }
      this.walkInterpActive = false;
      this._projectWalk(this.angX, this.angY, this.angZ);
    };
  Part08Void.prototype._projectWalk = function (angX, angY, angZ) {
      var density = this.density;
      density.fill(0);
      var mask = SIN4K_LEN - 1;
      var ax = (angX >>> 2) & mask;
      var ay = (angY >>> 2) & mask;
      var az = (angZ >>> 2) & mask;
      var a3 = (ax - ay) & mask;
      var a4 = (ax + az) & mask;
      var a5 = (ax - az) & mask;
      var d1 = (ay - az) & mask;
      var d2 = (ay + az) & mask;
      var d3 = (a3 + az) & mask;
      var d4 = (a4 + ay) & mask;
      var d5 = (a5 + ay) & mask;
      var d6 = (a3 - az) & mask;
      var s4 = this.sin4k;
      var vxX = (s4[1024 + d2] + s4[1024 + d1]) >> 1;
      var vxY = (s4[d1] - s4[d2]) >> 1;
      var vyX = (((s4[1024 + d4] + s4[1024 + d5] - s4[1024 + d3] - s4[1024 + d6]) >> 1) + s4[a4] - s4[a5]) >> 1;
      var vyY = (((s4[d5] + s4[d3] - s4[d4] - s4[d6]) >> 1) + s4[1024 + a4] + s4[1024 + a5]) >> 1;
      var vzX = (((s4[d4] + s4[d5] - s4[d3] - s4[d6]) >> 1) + s4[1024 + a5] - s4[1024 + a4]) >> 1;
      var vzY = (((s4[1024 + d4] - s4[1024 + d5] - s4[1024 + d3] + s4[1024 + d6]) >> 1) + s4[a4] + s4[a5]) >> 1;
      var pxFp = (Math.imul(this.headX, vxX) + Math.imul(this.headY, vyX) + Math.imul(this.headZ, vzX) + 0x00300000) | 0;
      var pyFp = (Math.imul(this.headX, vxY) + Math.imul(this.headY, vyY) + Math.imul(this.headZ, vzY) + 0x00310000) | 0;
      var nWords = (this.activeDots / 10) | 0;
      var wp = this.walkPacked;
      for (var k = 0; k < nWords; k++) {
        var wi = this.walkWordIdx + k;
        if (wi >= WALK_WORDS) break;
        var w = wp[wi];
        while (true) {
          var step = w & 7;
          if (step === 0) break;
          w >>>= 3;
          if (step === 1) { pxFp = (pxFp - vxX) | 0; pyFp = (pyFp - vxY) | 0; }
          else if (step === 2) { pxFp = (pxFp + vxX) | 0; pyFp = (pyFp + vxY) | 0; }
          else if (step === 3) { pxFp = (pxFp - vyX) | 0; pyFp = (pyFp - vyY) | 0; }
          else if (step === 4) { pxFp = (pxFp + vyX) | 0; pyFp = (pyFp + vyY) | 0; }
          else if (step === 5) { pxFp = (pxFp - vzX) | 0; pyFp = (pyFp - vzY) | 0; }
          else if (step === 6) { pxFp = (pxFp + vzX) | 0; pyFp = (pyFp + vzY) | 0; }
          else continue;
          var gx = pxFp >> 16;
          var gy = pyFp >> 16;
          if (gx >= 0 && gx < CLUSTER_N && gy >= 0 && gy < CLUSTER_N) {
            var off = gy * CLUSTER_N + gx;
            if (density[off] < 255) density[off]++;
          }
        }
      }
    };
  Part08Void.prototype._stepPhaseB = function (syncWord) {
      this.pbVbl++;
      if (syncWord >= 0x1305) {
        this.pbHidden = true;
        this.pbRevealedLines = 0;
      } else {
        this.pbHidden = false;
        var lines = 0;
        if (syncWord >= 0x1239) lines = 1;
        if (syncWord >= 0x123A) lines = 2;
        if (syncWord >= 0x123C) lines = 3;
        if (syncWord >= 0x123E) lines = 4;
        if (syncWord >= 0x123F) lines = 5;
        if (syncWord >= 0x1301) lines = 6;
        this.pbRevealedLines = lines;
      }
      this.pbBoltsFb.fill(0);
      var isWide = this.wideLoW > SRC_W;
      var clipW = isWide ? this.wideLoW : SRC_W;
      var halfW = clipW >>> 1;
      var maxClipX = isWide ? clipW : 316;
      var maxClipY = isWide ? SRC_H : 255;
      for (var bi = 0; bi < NUM_BOLTS; bi++) {
        var b = this.bolts[bi];
        var idx = b.head;
        var stopIdx = (b.head + 7) & 7;
        var z = b.z;
        var segCol = 0;
        var hitClip = false;
        while (idx !== stopIdx) {
          var xA = b.px[idx], yA = b.py[idx];
          idx = (idx + 1) & 7;
          var xB = b.px[idx], yB = b.py[idx];
          if (z <= 11) { hitClip = true; break; }
          var sx0 = halfW + divTrunc(xA << 6, z);
          var sy0 = 128 + divTrunc(yA << 6, z);
          z -= 11;
          if (z <= 0) { hitClip = true; break; }
          var sx1 = halfW + divTrunc(xB << 6, z);
          var sy1 = 128 + divTrunc(yB << 6, z);
          if (sx0 < 0 || sx0 >= maxClipX || sx1 < 0 || sx1 >= maxClipX ||
              sy0 < 0 || sy0 >= maxClipY || sy1 < 0 || sy1 >= maxClipY) {
            hitClip = true;
            break;
          }
          if (!isWide) {
            segCol++;
            this._drawBoltLine(sx0, sy0, sx1, sy1, segCol < 7 ? segCol : 7);
          }
        }
        if (hitClip && !this.pbHidden) {
          var oldHead = b.head;
          var newHead = (oldHead + 7) & 7;
          b.head = newHead;
          b.z += 11;
          var r = this._nextPbRand();
          var jitter = r[2] & 1;
          var nx = b.px[oldHead] + ((r[0] & 0x3F) - 0x20) + jitter;
          var ny = b.py[oldHead] + ((r[1] & 0x3F) - 0x20) + jitter;
          if (nx < -150) nx += 32;
          if (nx > 150) nx -= 32;
          if (ny < -150) ny += 32;
          if (ny > 150) ny -= 32;
          b.px[newHead] = nx;
          b.py[newHead] = ny;
        }
        b.z -= 3;
      }
    };
  Part08Void.prototype.render = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      if (this.inPhaseB) {
        this._renderPhaseB(outFb, width, height, alpha);
        return;
      }
      var a = (alpha > 0 && alpha < 1 && this.hasPrevVoid) ? alpha : 0;
      if (a > 0) {
        var dax = ((this.angX - this.prevAngX) << 16) >> 16;
        var day = ((this.angY - this.prevAngY) << 16) >> 16;
        var daz = ((this.angZ - this.prevAngZ) << 16) >> 16;
        this._projectWalk(
          (this.prevAngX + Math.round(dax * a)) & 0xFFFF,
          (this.prevAngY + Math.round(day * a)) & 0xFFFF,
          (this.prevAngZ + Math.round(daz * a)) & 0xFFFF
        );
        this.walkInterpActive = true;
      } else if (this.walkInterpActive) {
        this.walkInterpActive = false;
        this._projectWalk(this.angX, this.angY, this.angZ);
      }
      var fadeStep = this.vbl < 16 ? this.vbl : 16;
      var pal = this.palettes[this.palIdx];
      var bgLive = this.bgLive;
      for (var i = 0; i < 4; i++) bgLive[i] = fadeFromWhiteAbgr(this.bgPal[i], fadeStep);
      var vblF = a > 0 && this.vbl > 0 ? (this.vbl - 1 + a) : this.vbl;
      var slideRem = vblF < 350 ? Math.max(0, 350 - vblF) : 0;
      var capXSlide = a > 0
        ? Math.min(344, Math.round((slideRem * slideRem) / 16))
        : Math.min(344, (slideRem * slideRem) >>> 4);
      var clY0 = a > 0
        ? Math.round(this.prevClusterY0 + (this.clusterY0 - this.prevClusterY0) * a)
        : this.clusterY0;
      var capRaw = this.capRaw;
      var density = this.density;
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var loW = wt.loW;
        var padLo = wt.padLo;
        this._ensureWideBg(loW);
        var wBg = this.wideBg;
        var clX0 = 66 + padLo;
        var hires = wt.hires;
        for (var sy = 0; sy < SRC_H; sy++) {
          var rowOff = sy * loW;
          var dstBase = sy * width;
          var inCap = sy >= 13 && sy < 43;
          var capY = inCap ? (sy - 13) * 352 : 0;
          var inClY = sy >= clY0 && sy < clY0 + CLUSTER_N * 2;
          var clRow = inClY ? (((sy - clY0) >> 1) * CLUSTER_N) : 0;
          if (hires) {
            for (var sx = 0, d = dstBase; sx < loW; sx++, d += 2) {
              var col = bgLive[wBg[rowOff + sx] & 3];
              if (inClY && sx >= clX0 && sx < clX0 + CLUSTER_N * 2) {
                var dv = density[clRow + ((sx - clX0) >> 1)];
                if (dv > 0) {
                  var rawC = dv >= 32 ? WHITE_ABGR : pal[dv];
                  col = fadeStep < 16 ? fadeFromWhiteAbgr(rawC, fadeStep) : rawC;
                }
              }
              outFb[d] = col;
              outFb[d + 1] = col;
            }
            if (inCap) {
              var xEnd = Math.min(width, 352 - capXSlide);
              for (var hx = 0; hx < xEnd; hx++) {
                var cv = capRaw[capY + hx + capXSlide];
                if (cv === 1) outFb[dstBase + hx] = CAP_COL1;
                else if (cv === 2) outFb[dstBase + hx] = CAP_COL2;
                else if (cv === 3) outFb[dstBase + hx] = BLACK_ABGR;
              }
            }
          } else {
            for (var sx = 0; sx < loW; sx++) {
              var col = bgLive[wBg[rowOff + sx] & 3];
              if (inClY && sx >= clX0 && sx < clX0 + CLUSTER_N * 2) {
                var dv = density[clRow + ((sx - clX0) >> 1)];
                if (dv > 0) {
                  var rawC = dv >= 32 ? WHITE_ABGR : pal[dv];
                  col = fadeStep < 16 ? fadeFromWhiteAbgr(rawC, fadeStep) : rawC;
                }
              }
              if (inCap) {
                var cx = (sx << 1) + capXSlide;
                if (cx < 352) {
                  var cv = capRaw[capY + cx];
                  if (cv === 1) col = CAP_COL1;
                  else if (cv === 2) col = CAP_COL2;
                  else if (cv === 3) col = BLACK_ABGR;
                }
              }
              outFb[dstBase + sx] = col;
            }
          }
        }
        return;
      }
      var clX0 = 66;
      var bgRaw = this.bgRaw;
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * SRC_H) / height) | 0;
        var rowOff = sy * SRC_W;
        var dstBase = dy * width;
        var inCap = sy >= 13 && sy < 43;
        var capY = inCap ? (sy - 13) * 352 : 0;
        var inClY = sy >= clY0 && sy < clY0 + CLUSTER_N * 2;
        var clRow = inClY ? (((sy - clY0) >> 1) * CLUSTER_N) : 0;
        for (var dx = 0; dx < width; dx++) {
          var sx = ((dx * SRC_W) / width) | 0;
          var col = bgLive[bgRaw[rowOff + sx] & 3];
          if (inClY && sx >= clX0 && sx < clX0 + CLUSTER_N * 2) {
            var d = density[clRow + ((sx - clX0) >> 1)];
            if (d > 0) {
              var rawC = d >= 32 ? WHITE_ABGR : pal[d];
              col = fadeStep < 16 ? fadeFromWhiteAbgr(rawC, fadeStep) : rawC;
            }
          }
          if (inCap) {
            var hx = ((dx * HIRES_W) / width) | 0;
            var cx = hx + capXSlide;
            if (cx < 352) {
              var cv = capRaw[capY + cx];
              if (cv === 1) col = CAP_COL1;
              else if (cv === 2) col = CAP_COL2;
              else if (cv === 3) col = BLACK_ABGR;
            }
          }
          outFb[dstBase + dx] = col;
        }
      }
    };
  Part08Void.prototype._renderPhaseB = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      var revealYMax = (this.pbHidden || this.pbRevealedLines === 0)
        ? 0
        : 56 + this.pbRevealedLines * 24;
      var textLayer = this.pbTextLayer;
      var a = (alpha > 0 && alpha < 1 && !this.pbHidden) ? alpha : 0;
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var loW = wt.loW;
        var padLo = wt.padLo;
        if (!this.wideBoltsFb || this.wideBoltsW !== loW) {
          this.wideBoltsW = loW;
          this.wideBoltsFb = new Uint8Array(loW * SRC_H);
        }
        var wBolts = this.wideBoltsFb;
        wBolts.fill(0);
        var halfW = loW >>> 1;
        for (var bi = 0; bi < NUM_BOLTS; bi++) {
          var b = this.bolts[bi];
          var idx = b.head;
          var stopIdx = (b.head + 7) & 7;
          var z = b.z + 3 - 3 * a;
          var segCol = 0;
          while (idx !== stopIdx) {
            var xA = b.px[idx], yA = b.py[idx];
            idx = (idx + 1) & 7;
            var xB = b.px[idx], yB = b.py[idx];
            if (z <= 11.5) break;
            var sx0 = halfW + (xA * 64) / z;
            var sy0 = 128 + (yA * 64) / z;
            z -= 11;
            if (z <= 1.0) break;
            var sx1 = halfW + (xB * 64) / z;
            var sy1 = 128 + (yB * 64) / z;
            segCol++;
            var shade = segCol < 7 ? segCol : 7;
            if (sx0 >= 0 && sx0 < loW && sx1 >= 0 && sx1 < loW &&
                sy0 >= 0 && sy0 < SRC_H && sy1 >= 0 && sy1 < SRC_H) {
              this._drawBoltLineW(wBolts, loW, Math.round(sx0), Math.round(sy0), Math.round(sx1), Math.round(sy1), shade);
            } else {
              this._clipDrawBoltW(wBolts, loW, sx0, sy0, sx1, sy1, shade);
              break;
            }
          }
        }
        var hires = wt.hires;
        for (var sy = 0; sy < SRC_H; sy++) {
          var rowOff = sy * loW;
          var hRowOff = sy * HIRES_W;
          var dstBase = sy * width;
          var showText = sy < revealYMax;
          if (hires) {
            for (var sx = 0, d = dstBase; sx < loW; sx++, d += 2) {
              var bc = PB_BLUE_PAL[wBolts[rowOff + sx] & 7];
              if (showText) {
                var hx = (sx - padLo) << 1;
                if (hx >= 0 && hx < HIRES_W) {
                  var tv0 = textLayer[hRowOff + hx];
                  var tv1 = textLayer[hRowOff + hx + 1];
                  outFb[d] = tv0 !== 0 ? PB_TEXT_PAL[tv0 & 3] : bc;
                  outFb[d + 1] = tv1 !== 0 ? PB_TEXT_PAL[tv1 & 3] : bc;
                  continue;
                }
              }
              outFb[d] = bc;
              outFb[d + 1] = bc;
            }
          } else {
            for (var sx = 0; sx < loW; sx++) {
              if (showText) {
                var hx = (sx - padLo) << 1;
                if (hx >= 0 && hx < HIRES_W) {
                  var tv = textLayer[hRowOff + hx];
                  if (tv !== 0) {
                    outFb[dstBase + sx] = PB_TEXT_PAL[tv & 3];
                    continue;
                  }
                }
              }
              outFb[dstBase + sx] = PB_BLUE_PAL[wBolts[rowOff + sx] & 7];
            }
          }
        }
        return;
      }
      var boltsFb = this.pbBoltsFb;
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * SRC_H) / height) | 0;
        var rowOff = sy * SRC_W;
        var hRowOff = sy * HIRES_W;
        var dstBase = dy * width;
        var showText = sy < revealYMax;
        for (var dx = 0; dx < width; dx++) {
          if (showText) {
            var hx = ((dx * HIRES_W) / width) | 0;
            var tv = textLayer[hRowOff + hx];
            if (tv !== 0) {
              outFb[dstBase + dx] = PB_TEXT_PAL[tv & 3];
              continue;
            }
          }
          var sx = ((dx * SRC_W) / width) | 0;
          outFb[dstBase + dx] = PB_BLUE_PAL[boltsFb[rowOff + sx] & 7];
        }
      }
    };
    return { Part08Void: Part08Void };
  })();
  var Part08Void = __mod10.Part08Void;
  var __mod11 = (function () {
  var GRID_W = 64;
  var GRID_H = 128;
  var GRID_N = GRID_W * GRID_H;
  var RING_LEN = 16;
  var SPR_W = 128;
  var SPR_H = 32;
  var SPR_Y0 = 214;
  var BLACK_ABGR = packAbgr(0, 0, 0);
  var SPR_PAL = new Uint32Array([
    0,
    packAbgr(0xEB, 0xEB, 0xEB),
    packAbgr(0x8F, 0x8F, 0x8F),
    packAbgr(0x00, 0x00, 0x00),
  ]);
  var PHASE_VELS = [
    [-5, -2, 4, -3, -2, 1, -3, 2],
    [8, 13, 8, 5, 5, 9, 4, 12],
    [8, 13, 8, 5, 5, 9, 4, 12],
    [6, 7, -2, 5, -10, 8, 4, -9],
    [10, 2, -4, 8, -2, 2, -5, -8],
    [4, -3, 2, 12, -9, 9, -12, 2],
    [4, -3, 2, 12, -9, 9, -12, 2],
    [0, 0, 0, 0, 0, 0, 0, 0],
  ];
  var INIT_CTRL = [
    [128, -128], [-128, -128], [-128, 128],
    [128, 127], [-128, 127], [-128, 383],
    [383, 127], [127, 127], [127, 383],
    [383, -128], [127, -128], [127, 128],
  ];
  var CORNER_IDX = [1, 4, 7, 10];
  var CORNER_BASE = [
    [-128 + 50, -128 + 50],
    [-128 + 50, 127 - 50],
    [127 - 50, 127 - 50],
    [127 - 50, -128 + 50],
  ];
  function initCubic64(d0, d1, d2, d4) {
    var sum = (d0 + d1 + d2) | 0;
    var a = (sum - Math.imul(3, d4)) | 0;
    var b = (-(d1 + sum - Math.imul(4, d4))) | 0;
    var c = (d1 - d0) | 0;
    var aS = a << 6;
    var bS = b << 12;
    var cS = c << 18;
    var d3f = Math.imul(aS, 6);
    return {
      f: d0 << 24,
      df: (cS + bS + aS) | 0,
      d2f: ((bS << 1) + d3f) | 0,
      d3f: d3f,
    };
  }
  function initCubic128(d0, d1, d2, d4) {
    var sum = (d0 + d1 + d2) | 0;
    var a = (sum - Math.imul(3, d4)) | 0;
    var b = (-(d1 + sum - Math.imul(4, d4))) | 0;
    var c = (d1 - d0) | 0;
    var aS = a << 3;
    var bS = b << 10;
    var cS = c << 17;
    var d3f = Math.imul(aS, 6);
    return {
      f: d0 << 24,
      df: (cS + bS + aS) | 0,
      d2f: ((bS << 1) + d3f) | 0,
      d3f: d3f,
    };
  }
  function stepCubic(c) {
    c.f = (c.f + c.df) | 0;
    c.df = (c.df + c.d2f) | 0;
    c.d2f = (c.d2f + c.d3f) | 0;
  }
  function evalCubicF(d0, d1, d2, d4, t) {
    var sum = d0 + d1 + d2;
    var a = sum - 3 * d4;
    var b = -(d1 + sum - 4 * d4);
    var c = d1 - d0;
    return (((a * t + b) * t + c) * t + d0);
  }
  function Part09Warper(assets) {
      this.texRaw = assets['part09_texture.bin'];
      this.spriteData = assets['part09_sprites.bin'];
      this.suppressSprite = false;
      this.texR = new Uint8Array(65536);
      this.texG = new Uint8Array(65536);
      this.texB = new Uint8Array(65536);
      this.ringR = [];
      this.ringG = [];
      this.ringB = [];
      for (var ri = 0; ri < RING_LEN; ri++) {
        this.ringR.push(new Uint8Array(GRID_N));
        this.ringG.push(new Uint8Array(GRID_N));
        this.ringB.push(new Uint8Array(GRID_N));
      }
      this.sumR = new Uint16Array(GRID_N);
      this.sumG = new Uint16Array(GRID_N);
      this.sumB = new Uint16Array(GRID_N);
      this.frameRgb = new Uint32Array(GRID_N);
      this.phases = new Int16Array(8);
      this.ctrlX = new Int32Array(12);
      this.ctrlY = new Int32Array(12);
      this.qX = new Int32Array(12);
      this.qY = new Int32Array(12);
      this.wideEnabled = false;
      this.fullWidth43 = false; // Optional full-width 320px/640px wing extension in browser 4:3 (iPad)
      this.wideLoW = 0;
      this.widePadG = 0;
      this.wingCols = 0;
      this.wingRingR = null;
      this.wingRingG = null;
      this.wingRingB = null;
      this.wingSumR = null;
      this.wingSumG = null;
      this.wingSumB = null;
      this.wingFrameRgb = null;
      this.wideBaseR = null;
      this.wideBaseG = null;
      this.wideBaseB = null;
      this.wideTexR = null;
      this.wideTexG = null;
      this.wideTexB = null;
      this._wideBuilder = null;
      this.reset();
    }
  Part09Warper.prototype.stepWideTexBuild = function () {
      if (this.wideBaseR) return true;
      if (!this._wideBuilder) {
        this._wideBuilder = createSingleSkullWideBuilder(this.texRaw);
      }
      if (this._wideBuilder.step()) {
        var built = this._wideBuilder.result();
        this.wideBaseR = built[0];
        this.wideBaseG = built[1];
        this.wideBaseB = built[2];
        this._wideBuilder = null;
        return true;
      }
      return false;
    };
  Part09Warper.prototype.setWideTexBuffers = function (rBuf, gBuf, bBuf) {
      if (this.wideBaseR) return;
      this.wideBaseR = new Uint8Array(rBuf);
      this.wideBaseG = new Uint8Array(gBuf);
      this.wideBaseB = new Uint8Array(bBuf);
      this._wideBuilder = null;
    };
  Part09Warper.prototype._ensureWideTex = function () {
      if (this.wideTexR) return;
      if (!this.wideBaseR) {
        while (!this.stepWideTexBuild()) {}
      }
      this.wideTexR = new Uint8Array(this.wideBaseR);
      this.wideTexG = new Uint8Array(this.wideBaseG);
      this.wideTexB = new Uint8Array(this.wideBaseB);
      if (this.dissolveRow < 256) {
        var startRow = this.dissolveRow * 3;
        var off = startRow * WIDE_TEX_W;
        this.wideTexR.fill(0, off);
        this.wideTexG.fill(0, off);
        this.wideTexB.fill(3, off);
      }
    };
  Part09Warper.prototype._ensureWideBuffers = function (loW) {
      this._ensureWideTex();
      var targetLoW = (loW && loW >= 320) ? loW : (this.wideLoW > 320 ? this.wideLoW : (this.fullWidth43 ? 320 : 424));
      var padG = ((targetLoW >>> 2) - GRID_W) >>> 1;
      var wCols = padG * 2;
      if (this.wingFrameRgb && this.wingCols === wCols) return;
      this.widePadG = padG;
      this.wingCols = wCols;
      var wN = wCols * GRID_H;
      this.wingRingR = [];
      this.wingRingG = [];
      this.wingRingB = [];
      for (var ri = 0; ri < RING_LEN; ri++) {
        this.wingRingR.push(new Uint8Array(wN));
        this.wingRingG.push(new Uint8Array(wN));
        this.wingRingB.push(new Uint8Array(wN));
      }
      this.wingSumR = new Uint16Array(wN);
      this.wingSumG = new Uint16Array(wN);
      this.wingSumB = new Uint16Array(wN);
      this.wingFrameRgb = new Uint32Array(wN);
      this.wingFrameRgb.fill(BLACK_ABGR);
    };
  Part09Warper.prototype.reset = function () {
      var raw = this.texRaw;
      for (var i = 0; i < 65536; i++) {
        var w = readU32LE(raw, i * 4);
        this.texR[i] = (w >>> 20) & 0x0F;
        this.texB[i] = (w >>> 12) & 0x0F;
        this.texG[i] = w & 0x0F;
      }
      for (var s = 0; s < RING_LEN; s++) {
        this.ringR[s].fill(0);
        this.ringG[s].fill(0);
        this.ringB[s].fill(0);
      }
      this.sumR.fill(0);
      this.sumG.fill(0);
      this.sumB.fill(0);
      this.frameRgb.fill(BLACK_ABGR);
      if (this.wingFrameRgb) {
        for (var s = 0; s < RING_LEN; s++) {
          this.wingRingR[s].fill(0);
          this.wingRingG[s].fill(0);
          this.wingRingB[s].fill(0);
        }
        this.wingSumR.fill(0);
        this.wingSumG.fill(0);
        this.wingSumB.fill(0);
        this.wingFrameRgb.fill(BLACK_ABGR);
      }
      if (this.wideBaseR && this.wideTexR) {
        this.wideTexR.set(this.wideBaseR);
        this.wideTexG.set(this.wideBaseG);
        this.wideTexB.set(this.wideBaseB);
      }
      this.ringSlot = 0;
      this.vbl = 0;
      this.vRem = 0x716;
      this.phases.set([-1024, -1024, -1024, 1024, 1024, 1024, 1024, -1024]);
      this.rotAngle = 0;
      this.scale = 256;
      this.dissolveRow = 256;
      this.displayOn = false;
      this.sprVisible = false;
      this.sprHx = -512;
      this.prevSprVisible = false;
      this.prevSprHx = -512;
    };
  Part09Warper.prototype._renderWarperFrame = function () {
      var cx = this.ctrlX, cy = this.ctrlY;
      for (var i = 0; i < 12; i++) {
        cx[i] = INIT_CTRL[i][0];
        cy[i] = INIT_CTRL[i][1];
      }
      var amp = 50;
      for (var ci = 0; ci < 4; ci++) {
        var p0 = ((this.phases[ci * 2] & 0xFFFF) >>> 1) & 0x7FF;
        var p1 = ((this.phases[ci * 2 + 1] & 0xFFFF) >>> 1) & 0x7FF;
        cx[CORNER_IDX[ci]] = CORNER_BASE[ci][0] + ((sinQ8(p0) * amp) >> 8);
        cy[CORNER_IDX[ci]] = CORNER_BASE[ci][1] + ((sinQ8(p1) * amp) >> 8);
      }
      var ra = (this.rotAngle >> 1) & 0x7FF;
      var sinR = sinQ8(ra);
      var cosR = cosQ8(ra);
      var sc = this.scale;
      var qX = this.qX, qY = this.qY;
      for (var i = 0; i < 12; i++) {
        var rx = (cx[i] * cosR - cy[i] * sinR) >> 8;
        var ry = (cx[i] * sinR + cy[i] * cosR) >> 8;
        qX[i] = ((rx * sc) >> 8) + 128;
        qY[i] = (ry * sc) >> 8;
      }
      var isWide = this.wideEnabled || this.wideLoW > 320 || this.fullWidth43;
      if (!isWide) {
        var vTop = initCubic64(qX[1], qX[0], qX[9], qX[10]);
        var vTopTanV = (qX[2] - qX[1]) << 16;
        var vTopTanS = ((qX[11] - qX[10] - (qX[2] - qX[1])) << 16) >> 6;
        var vBotTanV = (qX[5] - qX[4]) << 16;
        var vBotTanS = ((qX[8] - qX[7] - (qX[5] - qX[4])) << 16) >> 6;
        var vBot = initCubic64(qX[4], qX[3], qX[6], qX[7]);
        var uTop = initCubic64(qY[1], qY[0], qY[9], qY[10]);
        var uTopTanV = (qY[2] - qY[1]) << 16;
        var uTopTanS = ((qY[11] - qY[10] - (qY[2] - qY[1])) << 16) >> 6;
        var uBotTanV = (qY[5] - qY[4]) << 16;
        var uBotTanS = ((qY[8] - qY[7] - (qY[5] - qY[4])) << 16) >> 6;
        var uBot = initCubic64(qY[4], qY[3], qY[6], qY[7]);
        var slot = this.ringSlot;
        this.ringSlot = (this.ringSlot + 1) & 15;
        var rr = this.ringR[slot], rg = this.ringG[slot], rb = this.ringB[slot];
        var sr = this.sumR, sg = this.sumG, sb = this.sumB;
        var tr = this.texR, tg = this.texG, tb = this.texB;
        var frameRgb = this.frameRgb;
        for (var gx = 0; gx < GRID_W; gx++) {
          var vp0 = (vTop.f >>> 24) & 0xFF;
          stepCubic(vTop);
          var vt0 = ((vTopTanV >> 16) << 16) >> 16;
          vTopTanV = (vTopTanV + vTopTanS) | 0;
          var vt1 = ((vBotTanV >> 16) << 16) >> 16;
          vBotTanV = (vBotTanV + vBotTanS) | 0;
          var vp3 = (vBot.f >>> 24) & 0xFF;
          stepCubic(vBot);
          var vCol = initCubic128(vp0, vp0 + vt0, vt1 + vp3, vp3);
          var up0 = v8Signed((uTop.f >>> 24) & 0xFF);
          stepCubic(uTop);
          var ut0 = ((uTopTanV >> 16) << 16) >> 16;
          uTopTanV = (uTopTanV + uTopTanS) | 0;
          var ut1 = ((uBotTanV >> 16) << 16) >> 16;
          uBotTanV = (uBotTanV + uBotTanS) | 0;
          var up3 = v8Signed((uBot.f >>> 24) & 0xFF);
          stepCubic(uBot);
          var uCol = initCubic128(up0, up0 + ut0, ut1 + up3, up3);
          for (var gy = 0; gy < GRID_H; gy++) {
            var uRow = ((uCol.f >>> 24) & 0xFF) ^ 0x80;
            var vPx = (vCol.f >>> 24) & 0xFF;
            var tidx = (uRow << 8) | vPx;
            stepCubic(uCol);
            stepCubic(vCol);
            var nr = tr[tidx], ng = tg[tidx], nb = tb[tidx];
            var p = gy * GRID_W + gx;
            sr[p] = sr[p] - rr[p] + nr;
            sg[p] = sg[p] - rg[p] + ng;
            sb[p] = sb[p] - rb[p] + nb;
            rr[p] = nr; rg[p] = ng; rb[p] = nb;
            var r4 = (sr[p] >>> 4) & 0x0F;
            var g4 = (sg[p] >>> 4) & 0x0F;
            var b4 = (sb[p] >>> 4) & 0x0F;
            frameRgb[p] = packAbgr(r4 * 17, g4 * 17, b4 * 17);
          }
        }
        return;
      }
      this._ensureWideBuffers(this.wideLoW);
      var slot = this.ringSlot;
      this.ringSlot = (this.ringSlot + 1) & 15;
      var padG = this.widePadG;
      var wCols = this.wingCols;
      var totalCols = GRID_W + wCols;
      var rr = this.ringR[slot], rg = this.ringG[slot], rb = this.ringB[slot];
      var sr = this.sumR, sg = this.sumG, sb = this.sumB;
      var frameRgb = this.frameRgb;
      var wrr = this.wingRingR[slot], wrg = this.wingRingG[slot], wrb = this.wingRingB[slot];
      var wsr = this.wingSumR, wsg = this.wingSumG, wsb = this.wingSumB;
      var wFrame = this.wingFrameRgb;
      var wtr = this.wideTexR, wtg = this.wideTexG, wtb = this.wideTexB;
      var vTopTan0 = qX[2] - qX[1];
      var vTopTanD = (qX[11] - qX[10]) - vTopTan0;
      var vBotTan0 = qX[5] - qX[4];
      var vBotTanD = (qX[8] - qX[7]) - vBotTan0;
      var uTopTan0 = qY[2] - qY[1];
      var uTopTanD = (qY[11] - qY[10]) - uTopTan0;
      var uBotTan0 = qY[5] - qY[4];
      var uBotTanD = (qY[8] - qY[7]) - uBotTan0;
      for (var cxIdx = 0; cxIdx < totalCols; cxIdx++) {
        var gx = cxIdx - padG;
        var t = gx * 0.015625;
        var vp0 = evalCubicF(qX[1], qX[0], qX[9], qX[10], t);
        var vt0 = vTopTan0 + t * vTopTanD;
        var vt1 = vBotTan0 + t * vBotTanD;
        var vp3 = evalCubicF(qX[4], qX[3], qX[6], qX[7], t);
        var up0 = evalCubicF(qY[1], qY[0], qY[9], qY[10], t);
        var ut0 = uTopTan0 + t * uTopTanD;
        var ut1 = uBotTan0 + t * uBotTanD;
        var up3 = evalCubicF(qY[4], qY[3], qY[6], qY[7], t);
        var inCenter = gx >= 0 && gx < GRID_W;
        var cRr = inCenter ? rr : wrr, cRg = inCenter ? rg : wrg, cRb = inCenter ? rb : wrb;
        var cSr = inCenter ? sr : wsr, cSg = inCenter ? sg : wsg, cSb = inCenter ? sb : wsb;
        var cOut = inCenter ? frameRgb : wFrame;
        var cStride = inCenter ? GRID_W : wCols;
        var cCol = inCenter ? gx : (cxIdx < padG ? cxIdx : (cxIdx - GRID_W));
        var vcSum = vp0 + (vp0 + vt0) + (vt1 + vp3);
        var vA = (vcSum - 3 * vp3) / 2097152.0; // / 128^3
        var vB = (-(vp0 + vt0 + vcSum - 4 * vp3)) / 16384.0; // / 128^2
        var vC = vt0 / 128.0;
        var vf = vp0;
        var vdf = vA + vB + vC;
        var vd2f = 2 * vB + 6 * vA;
        var vd3f = 6 * vA;
        var ucSum = up0 + (up0 + ut0) + (ut1 + up3);
        var uA = (ucSum - 3 * up3) / 2097152.0;
        var uB = (-(up0 + ut0 + ucSum - 4 * up3)) / 16384.0;
        var uC = ut0 / 128.0;
        var uf = up0;
        var udf = uA + uB + uC;
        var ud2f = 2 * uB + 6 * uA;
        var ud3f = 6 * uA;
        for (var gy = 0; gy < GRID_H; gy++) {
          var wx = mapWideCoord(Math.floor(vf));
          var wy = mapWideCoord(Math.floor(uf) + 128);
          vf += vdf; vdf += vd2f; vd2f += vd3f;
          uf += udf; udf += ud2f; ud2f += ud3f;
          var tidx = wy * WIDE_TEX_W + wx;
          var nr = wtr[tidx], ng = wtg[tidx], nb = wtb[tidx];
          var p = gy * cStride + cCol;
          cSr[p] = cSr[p] - cRr[p] + nr;
          cSg[p] = cSg[p] - cRg[p] + ng;
          cSb[p] = cSb[p] - cRb[p] + nb;
          cRr[p] = nr; cRg[p] = ng; cRb[p] = nb;
          var r4 = (cSr[p] >>> 4) & 0x0F;
          var g4 = (cSg[p] >>> 4) & 0x0F;
          var b4 = (cSb[p] >>> 4) & 0x0F;
          cOut[p] = packAbgr(r4 * 17, g4 * 17, b4 * 17);
        }
      }
    };
  Part09Warper.prototype._updateSprite = function () {
      var d0 = this.vRem - 0x36B;
      if (d0 < 0) d0 = -d0;
      if (d0 >= 0x2A3) return;
      d0 -= 0x23F;
      if (d0 < 0) {
        this.sprVisible = true;
        this.sprHx = 84; // exact `d1 = $02a8 -> (680 >> 1) - 256 = 84`
        return;
      }
      var d1 = 0x2A8 - ((d0 * d0) >> 3);
      if (d1 < 0) {
        this.sprVisible = false;
        return;
      }
      this.sprVisible = true;
      this.sprHx = (d1 >> 1) - 256;
    };
  Part09Warper.prototype.stepVbl = function (syncWord) {
      this.vRem--;
      if (syncWord >= 0x1400) this.displayOn = true;
      this.prevSprVisible = this.sprVisible;
      this.prevSprHx = this.sprHx;
      this._updateSprite();
      this.vbl++;
      if (this.vbl >= 0x5B0) {
        if (this.scale > 0xB0) {
          this.scale--;
        } else {
          this.rotAngle += 8;
          if (this.dissolveRow > 0) {
            this.dissolveRow--;
            var base = this.dissolveRow * 256;
            this.texR.fill(0, base, base + 256);
            this.texG.fill(0, base, base + 256);
            this.texB.fill(3, base, base + 256);
            if (this.wideTexR) {
              var wBase = (this.dissolveRow * 3) * WIDE_TEX_W;
              this.wideTexR.fill(0, wBase, wBase + WIDE_TEX_W * 3);
              this.wideTexG.fill(0, wBase, wBase + WIDE_TEX_W * 3);
              this.wideTexB.fill(3, wBase, wBase + WIDE_TEX_W * 3);
            }
          }
        }
      }
      var seg = Math.min(7, this.vbl >>> 8);
      var vels = PHASE_VELS[seg];
      for (var i = 0; i < 8; i++) {
        this.phases[i] = (this.phases[i] + vels[i]) | 0;
      }
      if ((this.vbl & 3) === 1) {
        this._renderWarperFrame();
      }
    };
  Part09Warper.prototype._interpSprHx = function (alpha) {
      if (alpha > 0 && alpha < 1 && this.prevSprVisible && this.sprVisible) {
        return Math.round(this.prevSprHx + (this.sprHx - this.prevSprHx) * alpha);
      }
      return this.sprHx;
    };
  Part09Warper.prototype.render = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      if (!this.displayOn) {
        outFb.fill(BLACK_ABGR, 0, width * height);
        return;
      }
      var frameRgb = this.frameRgb;
      var wt = resolveWideTarget(width, height, this.wideLoW);
      var full43 = !wt && this.fullWidth43 && (width === 320 || width === 640) && height === 256;
      if (wt || full43) {
        var loW = wt ? wt.loW : 320;
        var isWideMode = !!wt;
        if (isWideMode) {
          this.wideEnabled = true;
          this.wideLoW = loW;
        }
        this._ensureWideBuffers(loW);
        var padG = this.widePadG;
        var wCols = this.wingCols;
        var wFrame = this.wingFrameRgb;
        var hires = wt ? wt.hires : (width === 640);
        var hiresW = loW << 1;
        for (var gy = 0; gy < GRID_H; gy++) {
          var gRow = gy * GRID_W;
          var wRow = gy * wCols;
          var row0 = (gy * 2) * width;
          if (hires) {
            for (var wi = 0; wi < padG; wi++) {
              var c = wFrame[wRow + wi];
              var p = row0 + (wi << 3);
              outFb[p] = c; outFb[p + 1] = c; outFb[p + 2] = c; outFb[p + 3] = c;
              outFb[p + 4] = c; outFb[p + 5] = c; outFb[p + 6] = c; outFb[p + 7] = c;
            }
            for (var gx = 0; gx < GRID_W; gx++) {
              var c = frameRgb[gRow + gx];
              var p = row0 + ((padG + gx) << 3);
              outFb[p] = c; outFb[p + 1] = c; outFb[p + 2] = c; outFb[p + 3] = c;
              outFb[p + 4] = c; outFb[p + 5] = c; outFb[p + 6] = c; outFb[p + 7] = c;
            }
            for (var wi = 0; wi < padG; wi++) {
              var c = wFrame[wRow + padG + wi];
              var p = row0 + ((padG + GRID_W + wi) << 3);
              outFb[p] = c; outFb[p + 1] = c; outFb[p + 2] = c; outFb[p + 3] = c;
              outFb[p + 4] = c; outFb[p + 5] = c; outFb[p + 6] = c; outFb[p + 7] = c;
            }
          } else {
            for (var wi = 0; wi < padG; wi++) {
              var c = wFrame[wRow + wi];
              var p = row0 + (wi << 2);
              outFb[p] = c; outFb[p + 1] = c; outFb[p + 2] = c; outFb[p + 3] = c;
            }
            for (var gx = 0; gx < GRID_W; gx++) {
              var c = frameRgb[gRow + gx];
              var p = row0 + ((padG + gx) << 2);
              outFb[p] = c; outFb[p + 1] = c; outFb[p + 2] = c; outFb[p + 3] = c;
            }
            for (var wi = 0; wi < padG; wi++) {
              var c = wFrame[wRow + padG + wi];
              var p = row0 + ((padG + GRID_W + wi) << 2);
              outFb[p] = c; outFb[p + 1] = c; outFb[p + 2] = c; outFb[p + 3] = c;
            }
          }
          outFb.set(outFb.subarray(row0, row0 + width), row0 + width);
        }
        if (this.sprVisible && !this.suppressSprite) {
          var spr = this.spriteData;
          var sprHx = this._interpSprHx(alpha) - 52;
          if (sprHx < hiresW && sprHx + SPR_W > 0) {
            for (var sy = SPR_Y0; sy < SPR_Y0 + SPR_H; sy++) {
              var sprRow = (sy - SPR_Y0) * SPR_W;
              var dstBase = sy * width;
              if (hires) {
                var x0 = sprHx > 0 ? sprHx : 0;
                var x1 = sprHx + SPR_W < hiresW ? sprHx + SPR_W : hiresW;
                for (var hx = x0; hx < x1; hx++) {
                  var c = spr[sprRow + (hx - sprHx)];
                  if (c !== 0) outFb[dstBase + hx] = SPR_PAL[c];
                }
              } else {
                var x0 = sprHx > 0 ? ((sprHx + 1) >> 1) : 0;
                var x1 = Math.min(loW - 1, (sprHx + SPR_W - 1) >> 1);
                for (var dx = x0; dx <= x1; dx++) {
                  var rx = (dx << 1) - sprHx;
                  if (rx >= 0 && rx < SPR_W) {
                    var c = spr[sprRow + rx];
                    if (c !== 0) outFb[dstBase + dx] = SPR_PAL[c];
                  }
                }
              }
            }
          }
        }
        return;
      }
      if (width === 320 && height === 256) {
        for (var gy = 0; gy < GRID_H; gy++) {
          var gRow = gy * GRID_W;
          var row0 = (gy * 2) * 320;
          outFb.fill(BLACK_ABGR, row0, row0 + 32);
          for (var gx = 0; gx < GRID_W; gx++) {
            var c = frameRgb[gRow + gx];
            var p = row0 + 32 + (gx << 2);
            outFb[p] = c; outFb[p + 1] = c; outFb[p + 2] = c; outFb[p + 3] = c;
          }
          outFb.fill(BLACK_ABGR, row0 + 288, row0 + 320);
          outFb.set(outFb.subarray(row0, row0 + 320), row0 + 320);
        }
      } else if (width === 640 && height === 256) {
        for (var gy = 0; gy < GRID_H; gy++) {
          var gRow = gy * GRID_W;
          var row0 = (gy * 2) * 640;
          outFb.fill(BLACK_ABGR, row0, row0 + 64);
          for (var gx = 0; gx < GRID_W; gx++) {
            var c = frameRgb[gRow + gx];
            var p = row0 + 64 + (gx << 3);
            outFb[p] = c; outFb[p + 1] = c; outFb[p + 2] = c; outFb[p + 3] = c;
            outFb[p + 4] = c; outFb[p + 5] = c; outFb[p + 6] = c; outFb[p + 7] = c;
          }
          outFb.fill(BLACK_ABGR, row0 + 576, row0 + 640);
          outFb.set(outFb.subarray(row0, row0 + 640), row0 + 640);
        }
      } else {
        for (var dy = 0; dy < height; dy++) {
          var sy = ((dy * 256) / height) | 0;
          var gRow = (sy >>> 1) * GRID_W;
          var dstBase = dy * width;
          for (var dx = 0; dx < width; dx++) {
            var sx = ((dx * 320) / width) | 0;
            outFb[dstBase + dx] = (sx < 32 || sx >= 288)
              ? BLACK_ABGR
              : frameRgb[gRow + ((sx - 32) >>> 2)];
          }
        }
      }
      if (this.sprVisible && !this.suppressSprite) {
        var spr = this.spriteData;
        var sprHx = this._interpSprHx(alpha);
        if (sprHx < 640 && sprHx + SPR_W > 0) {
          var dyStart = ((SPR_Y0 * height) / 256) | 0;
          var dyEnd = Math.min(height, (((SPR_Y0 + SPR_H) * height + 255) / 256) | 0);
          var dxStart = Math.max(0, ((sprHx * width) / 640) | 0);
          var dxEnd = Math.min(width, (((sprHx + SPR_W) * width + 639) / 640) | 0);
          for (var dy = dyStart; dy < dyEnd; dy++) {
            var sy = ((dy * 256) / height) | 0;
            if (sy < SPR_Y0 || sy >= SPR_Y0 + SPR_H) continue;
            var sprRow = (sy - SPR_Y0) * SPR_W;
            var dstBase = dy * width;
            for (var dx = dxStart; dx < dxEnd; dx++) {
              var hx = ((dx * 640) / width) | 0;
              var rx = hx - sprHx;
              if (rx >= 0 && rx < SPR_W) {
                var c = spr[sprRow + rx];
                if (c !== 0) outFb[dstBase + dx] = SPR_PAL[c];
              }
            }
          }
        }
      }
    };
  Part09Warper.prototype.getHardwareSprite = function (alpha) { if (alpha === undefined) alpha = 0;
      if (!this.displayOn || !this.sprVisible) return null;
      var baseHx = this._interpSprHx(alpha);
      var hx = (this.wideEnabled || this.fullWidth43) ? (baseHx - 52) : baseHx;
      var maxW = this.wideLoW > 320 ? (this.wideLoW << 1) : (this.wideEnabled ? 848 : 640);
      if (hx >= maxW || hx + SPR_W <= 0) return null;
      return {
        pixels: this.spriteData,
        pal: SPR_PAL,
        w: SPR_W,
        h: SPR_H,
        hx: hx,
        y: SPR_Y0,
      };
    };
  function v8Signed(u8) {
    return u8 & 0x80 ? u8 - 256 : u8;
  }
  var WIDE_TEX_W = 768;
  function mapWideCoord(c) {
    c = c | 0;
    if (c >= 0 && c < 256) return 256 + c;
    if (c < 0) {
      var d = (-1 - c) % 512;
      if (d >= 256) d = 511 - d;
      return 255 - d;
    }
    var d = (c - 256) % 512;
    if (d >= 256) d = 511 - d;
    return 512 + d;
  }
  function isEdgeBgSample(r, g, b) {
    var lum = r + g + b;
    if (lum <= 3) return false;
    if (r >= 11 && g >= 8 && b >= 8) return false;
    if (lum >= 26 && g >= 8 && b >= 8) return false;
    return true;
  }
  function buildCleanEdgeProfile(samples, tendrilMask) {
    var n = samples.length;
    var ok = new Uint8Array(n);
    var outR = new Float32Array(n), outG = new Float32Array(n), outB = new Float32Array(n);
    for (var i = 0; i < n; i++) {
      var rgb = samples[i];
      var m = tendrilMask ? tendrilMask(i) : 1;
      ok[i] = (m === 0) ? 0 : (m === 2 ? 1 : (isEdgeBgSample(rgb[0], rgb[1], rgb[2]) ? 1 : 0));
      outR[i] = rgb[0]; outG[i] = rgb[1]; outB[i] = rgb[2];
    }
    for (var i = 0; i < n; i++) {
      if (ok[i]) continue;
      var p = i - 1; while (p >= 0 && !ok[p]) p--;
      var q = i + 1; while (q < n && !ok[q]) q++;
      if (p < 0 && q >= n) continue;
      if (p < 0) { outR[i] = outR[q]; outG[i] = outG[q]; outB[i] = outB[q]; }
      else if (q >= n) { outR[i] = outR[p]; outG[i] = outG[p]; outB[i] = outB[p]; }
      else {
        var t = (i - p) / (q - p);
        outR[i] = outR[p] + (outR[q] - outR[p]) * t;
        outG[i] = outG[p] + (outG[q] - outG[p]) * t;
        outB[i] = outB[p] + (outB[q] - outB[p]) * t;
      }
    }
    return [outR, outG, outB];
  }
  function hash2Noise(ix, iy) {
    var n = (Math.imul(ix, 374761393) + Math.imul(iy, 668265263)) | 0;
    n = Math.imul(n ^ (n >>> 13), 1274126177);
    return ((n ^ (n >>> 16)) >>> 0) / 4294967296;
  }
  function fbmNoise(x, y) {
    var acc = 0, amp = 0.55, freq = 1.0, ox = 0.0, oy = 0.0;
    for (var o = 0; o < 3; o++) {
      var px = x * freq + ox, py = y * freq + oy;
      var ix = Math.floor(px), iy = Math.floor(py);
      var fx = px - ix, fy = py - iy;
      var u = fx * fx * (3 - 2 * fx), v = fy * fy * (3 - 2 * fy);
      var a = hash2Noise(ix, iy), b = hash2Noise(ix + 1, iy);
      var c = hash2Noise(ix, iy + 1), d = hash2Noise(ix + 1, iy + 1);
      acc += (a + (b - a) * u + (c - a) * v + (a - b - c + d) * u * v) * amp;
      freq *= 2.02; amp *= 0.54; ox += 17.3; oy += 9.1;
    }
    return acc;
  }
  function sampleHermitePts(p0, t0, p1, t1, n) {
    var pts = [];
    for (var i = 0; i <= n; i++) {
      var s = i / n, s2 = s * s, s3 = s2 * s;
      var h00 = 2 * s3 - 3 * s2 + 1, h10 = s3 - 2 * s2 + s;
      var h01 = -2 * s3 + 3 * s2, h11 = s3 - s2;
      pts.push([
        h00 * p0[0] + h10 * t0[0] + h01 * p1[0] + h11 * t1[0],
        h00 * p0[1] + h10 * t0[1] + h01 * p1[1] + h11 * t1[1],
      ]);
    }
    return pts;
  }
  function createSingleSkullWideBuilder(raw) {
    var CW = 96;
    var W = WIDE_TEX_W;
    var N = W * W;
    var phase = 0;
    var iter = 0;
    var nebBand = 0;
    var nebGrid = null;
    var tendrilIdx = 0;
    var srcR, srcG, srcB, eL, eR, eT, eB, cR, cG, cB, ctR, ctG, ctB, cFix, cPull;
    var bgRf, bgGf, bgBf, tmpR, tmpG, tmpB, tendrilJobs, extR, extG, extB;
    function initCoarse() {
      srcR = new Uint8Array(65536);
      srcG = new Uint8Array(65536);
      srcB = new Uint8Array(65536);
      for (var i = 0; i < 65536; i++) {
        var w = readU32LE(raw, i * 4);
        srcR[i] = (w >>> 20) & 0x0F;
        srcB[i] = (w >>> 12) & 0x0F;
        srcG[i] = w & 0x0F;
      }
      var col0 = [], col255 = [], row0 = [], row255 = [];
      for (var i = 0; i < 256; i++) {
        col0.push([srcR[i * 256], srcG[i * 256], srcB[i * 256]]);
        col255.push([srcR[i * 256 + 255], srcG[i * 256 + 255], srcB[i * 256 + 255]]);
        row0.push([srcR[i], srcG[i], srcB[i]]);
        row255.push([srcR[255 * 256 + i], srcG[255 * 256 + i], srcB[255 * 256 + i]]);
      }
      eL = buildCleanEdgeProfile(col0, function (y) {
        return (y >= 37 && y <= 57) || (y >= 95 && y <= 108) || (y >= 198 && y <= 217) || (y >= 192 && y <= 194) ? 0 : (y >= 184 && y <= 197 ? 2 : 1);
      });
      eR = buildCleanEdgeProfile(col255, function (y) {
        return (y >= 39 && y <= 60) || (y >= 127 && y <= 141) || (y >= 193 && y <= 223) ? 0 : (y >= 184 && y <= 192 ? 2 : 1);
      });
      eT = buildCleanEdgeProfile(row0, function (x) {
        return (x >= 134 && x <= 146) || (x >= 205 && x <= 220) ? 0 : 1;
      });
      eB = buildCleanEdgeProfile(row255, function () { return 2; });
      cR = new Float32Array(CW * CW);
      cG = new Float32Array(CW * CW);
      cB = new Float32Array(CW * CW);
      ctR = new Float32Array(CW * CW);
      ctG = new Float32Array(CW * CW);
      ctB = new Float32Array(CW * CW);
      cFix = new Uint8Array(CW * CW);
      cPull = new Float32Array(CW * CW);
      for (var cy = 0; cy < CW; cy++) {
        for (var cx = 0; cx < CW; cx++) {
          var i = cy * CW + cx;
          if (cx >= 32 && cx < 64 && cy >= 32 && cy < 64) {
            cFix[i] = 1;
            var vx = Math.min(255, (cx - 32) * 8 + 4), uy = Math.min(255, (cy - 32) * 8 + 4);
            if (cx === 32) { cR[i] = eL[0][uy]; cG[i] = eL[1][uy]; cB[i] = eL[2][uy]; }
            else if (cx === 63) { cR[i] = eR[0][uy]; cG[i] = eR[1][uy]; cB[i] = eR[2][uy]; }
            else if (cy === 32) { cR[i] = eT[0][vx]; cG[i] = eT[1][vx]; cB[i] = eT[2][vx]; }
            else if (cy === 63) { cR[i] = eB[0][vx]; cG[i] = eB[1][vx]; cB[i] = eB[2][vx]; }
            else { var si = uy * 256 + vx; cR[i] = srcR[si]; cG[i] = srcG[si]; cB[i] = srcB[si]; }
          } else {
            cR[i] = 1.8; cG[i] = 0.8; cB[i] = 4.5;
            var dx = (cx < 32 ? 32 - cx : (cx > 63 ? cx - 63 : 0));
            var dy = (cy < 32 ? 32 - cy : (cy > 63 ? cy - 63 : 0));
            var cdist = Math.sqrt(dx * dx + dy * dy);
            cPull[i] = cdist > 5 ? 0.006 * Math.min(1, (cdist - 5) / 22) : 0;
          }
        }
      }
      iter = 0;
      phase = 1;
    }
    function stepCoarse(count) {
      var end = Math.min(220, iter + count);
      for (; iter < end; iter++) {
        for (var cy = 0; cy < CW; cy++) {
          var ym = cy > 0 ? cy - 1 : 0, yp = cy < CW - 1 ? cy + 1 : CW - 1;
          var row = cy * CW, rM = ym * CW, rP = yp * CW;
          for (var cx = 0; cx < CW; cx++) {
            var i = row + cx;
            if (cFix[i]) { ctR[i] = cR[i]; ctG[i] = cG[i]; ctB[i] = cB[i]; continue; }
            var xm = cx > 0 ? cx - 1 : 0, xp = cx < CW - 1 ? cx + 1 : CW - 1;
            var pull = cPull[i];
            var oneMinus = 1 - pull;
            var sr = (cR[row + xm] + cR[row + xp] + cR[rM + cx] + cR[rP + cx]) * 0.25;
            var sg = (cG[row + xm] + cG[row + xp] + cG[rM + cx] + cG[rP + cx]) * 0.25;
            var sb = (cB[row + xm] + cB[row + xp] + cB[rM + cx] + cB[rP + cx]) * 0.25;
            ctR[i] = sr * oneMinus + 1.8 * pull;
            ctG[i] = sg * oneMinus + 0.8 * pull;
            ctB[i] = sb * oneMinus + 4.4 * pull;
          }
        }
        cR.set(ctR); cG.set(ctG); cB.set(ctB);
      }
      if (iter >= 220) phase = 2;
    }
    function upsampleFine() {
      bgRf = new Float32Array(N); bgGf = new Float32Array(N); bgBf = new Float32Array(N);
      tmpR = new Float32Array(N); tmpG = new Float32Array(N); tmpB = new Float32Array(N);
      for (var wy = 0; wy < W; wy++) {
        var uy = wy - 256, gy = (wy - 3.5) / 8.0;
        var iy0 = Math.max(0, Math.min(CW - 1, Math.floor(gy))), iy1 = Math.min(CW - 1, iy0 + 1);
        var fy = Math.max(0, Math.min(1, gy - iy0));
        for (var wx = 0; wx < W; wx++) {
          var vx = wx - 256, idx = wy * W + wx;
          if (vx >= 0 && vx < 256 && uy >= 0 && uy < 256) {
            if (vx === 0) { bgRf[idx] = eL[0][uy]; bgGf[idx] = eL[1][uy]; bgBf[idx] = eL[2][uy]; }
            else if (vx === 255) { bgRf[idx] = eR[0][uy]; bgGf[idx] = eR[1][uy]; bgBf[idx] = eR[2][uy]; }
            else if (uy === 0) { bgRf[idx] = eT[0][vx]; bgGf[idx] = eT[1][vx]; bgBf[idx] = eT[2][vx]; }
            else if (uy === 255) { bgRf[idx] = eB[0][vx]; bgGf[idx] = eB[1][vx]; bgBf[idx] = eB[2][vx]; }
            else { var si = uy * 256 + vx; bgRf[idx] = srcR[si]; bgGf[idx] = srcG[si]; bgBf[idx] = srcB[si]; }
            continue;
          }
          var gx = (wx - 3.5) / 8.0;
          var ix0 = Math.max(0, Math.min(CW - 1, Math.floor(gx))), ix1 = Math.min(CW - 1, ix0 + 1);
          var fx = Math.max(0, Math.min(1, gx - ix0));
          var i00 = iy0 * CW + ix0, i10 = iy0 * CW + ix1, i01 = iy1 * CW + ix0, i11 = iy1 * CW + ix1;
          var w00 = (1 - fx) * (1 - fy), w10 = fx * (1 - fy), w01 = (1 - fx) * fy, w11 = fx * fy;
          bgRf[idx] = cR[i00] * w00 + cR[i10] * w10 + cR[i01] * w01 + cR[i11] * w11;
          bgGf[idx] = cG[i00] * w00 + cG[i10] * w10 + cG[i01] * w01 + cG[i11] * w11;
          bgBf[idx] = cB[i00] * w00 + cB[i10] * w10 + cB[i01] * w01 + cB[i11] * w11;
        }
      }
      iter = 0;
      phase = 3;
    }
    function stepFine(count) {
      var end = Math.min(36, iter + count);
      for (; iter < end; iter++) {
        for (var wy = 192; wy < 576; wy++) {
          var uy = wy - 256, inY = (uy >= 0 && uy < 256);
          var row = wy * W;
          for (var wx = 192; wx < 576; wx++) {
            var vx = wx - 256;
            if (inY && vx >= 0 && vx < 256) continue;
            var idx = row + wx;
            tmpR[idx] = (bgRf[idx - 1] + bgRf[idx + 1] + bgRf[idx - W] + bgRf[idx + W]) * 0.25;
            tmpG[idx] = (bgGf[idx - 1] + bgGf[idx + 1] + bgGf[idx - W] + bgGf[idx + W]) * 0.25;
            tmpB[idx] = (bgBf[idx - 1] + bgBf[idx + 1] + bgBf[idx - W] + bgBf[idx + W]) * 0.25;
          }
        }
        for (var wy = 192; wy < 576; wy++) {
          var off = wy * W + 192;
          if (wy >= 256 && wy < 512) {
            bgRf.set(tmpR.subarray(off, off + 64), off);
            bgRf.set(tmpR.subarray(off + 320, off + 384), off + 320);
            bgGf.set(tmpG.subarray(off, off + 64), off);
            bgGf.set(tmpG.subarray(off + 320, off + 384), off + 320);
            bgBf.set(tmpB.subarray(off, off + 64), off);
            bgBf.set(tmpB.subarray(off + 320, off + 384), off + 320);
          } else {
            bgRf.set(tmpR.subarray(off, off + 384), off);
            bgGf.set(tmpG.subarray(off, off + 384), off);
            bgBf.set(tmpB.subarray(off, off + 384), off);
          }
        }
      }
      if (iter >= 36) {
        tmpR = null; tmpG = null; tmpB = null;
        for (var uy = 0; uy < 256; uy++) {
          for (var vx = 0; vx < 256; vx++) {
            var si = uy * 256 + vx, di = (uy + 256) * W + (vx + 256);
            bgRf[di] = srcR[si]; bgGf[di] = srcG[si]; bgBf[di] = srcB[si];
          }
        }
        phase = 4;
      }
    }
    function addLightning(x0, y0, angle0, steps, lenStep, dr, dg, db, seed) {
      var x = x0, y = y0, ang = angle0, rng = seed | 0;
      function nextR() { rng = (Math.imul(rng, 1664525) + 1013904223) >>> 0; return rng / 4294967296; }
      for (var s = 0; s < steps; s++) {
        var fade = 1 - s / steps;
        ang += (nextR() - 0.5) * 1.4;
        var nx = x + Math.cos(ang) * lenStep, ny = y + Math.sin(ang) * lenStep;
        var nSeg = Math.ceil(lenStep) + 1;
        for (var k = 0; k <= nSeg; k++) {
          var px = Math.round(x + (nx - x) * (k / nSeg)), py = Math.round(y + (ny - y) * (k / nSeg));
          if (px >= 0 && px < W && py >= 0 && py < W) {
            var vx = px - 256, uy = py - 256;
            if (vx < 0 || vx >= 256 || uy < 0 || uy >= 256) {
              var i = py * W + px;
              bgRf[i] = Math.min(15, bgRf[i] + dr * fade);
              bgGf[i] = Math.min(15, bgGf[i] + dg * fade);
              bgBf[i] = Math.min(15, bgBf[i] + db * fade);
            }
          }
        }
        if (s > 3 && nextR() < 0.25 && steps > 8) {
          addLightning(nx, ny, ang + (nextR() < 0.5 ? 0.65 : -0.65), (steps - s) >> 1, lenStep * 0.85, dr * 0.72, dg * 0.72, db * 0.72, rng ^ 0x9E37);
        }
        x = nx; y = ny;
      }
    }
    function paintTendril(pts, rStart, rEnd, taperTip) {
      var maxR = Math.max(rStart, rEnd);
      var pad = Math.ceil(maxR + 6);
      var minX = W, maxX = 0, minY = W, maxY = 0;
      var segAx = [], segAy = [], segAbx = [], segAby = [], segInvL2 = [], segNx = [], segNy = [], segProg = [];
      var segBound = maxR + 6;
      var nSeg = pts.length - 1;
      var invNSeg = nSeg > 0 ? (1 / nSeg) : 0;
      for (var i = 0; i < pts.length; i++) {
        var px = pts[i][0], py = pts[i][1];
        if (px < minX) minX = px; if (px > maxX) maxX = px;
        if (py < minY) minY = py; if (py > maxY) maxY = py;
        if (i < nSeg) {
          var ax = px, ay = py;
          var abx = pts[i + 1][0] - ax, aby = pts[i + 1][1] - ay;
          var len2 = abx * abx + aby * aby;
          if (len2 >= 1e-6) {
            var invL = 1 / Math.sqrt(len2);
            var nx = -aby * invL, ny = abx * invL;
            if (nx * (-0.5) + ny * (-0.866) < 0) { nx = -nx; ny = -ny; }
            segAx.push(ax); segAy.push(ay);
            segAbx.push(abx); segAby.push(aby);
            segInvL2.push(1 / len2);
            segNx.push(nx); segNy.push(ny);
            segProg.push(i);
          }
        }
      }
      var sc = segAx.length;
      var x0 = Math.max(0, Math.floor(minX - pad)), x1 = Math.min(W - 1, Math.ceil(maxX + pad));
      var y0 = Math.max(0, Math.floor(minY - pad)), y1 = Math.min(W - 1, Math.ceil(maxY + pad));
      var maxHitR2 = (maxR + 3.0) * (maxR + 3.0);
      for (var wy = y0; wy <= y1; wy++) {
        var uy = wy - 256;
        for (var wx = x0; wx <= x1; wx++) {
          var vx = wx - 256;
          if (vx >= 0 && vx < 256 && uy >= 0 && uy < 256) continue;
          var bestD2 = maxHitR2, bestIdx = -1, bestT = 0;
          for (var i = 0; i < sc; i++) {
            var dy0 = wy - segAy[i];
            var aby = segAby[i];
            if ((dy0 < -segBound && dy0 < aby - segBound) || (dy0 > segBound && dy0 > aby + segBound)) continue;
            var dx0 = wx - segAx[i];
            var abx = segAbx[i];
            var t = (dx0 * abx + dy0 * aby) * segInvL2[i];
            if (t < 0) t = 0; else if (t > 1) t = 1;
            var dx = dx0 - abx * t, dy = dy0 - aby * t, d2 = dx * dx + dy * dy;
            if (d2 < bestD2) {
              bestD2 = d2;
              bestIdx = i;
              bestT = t;
            }
          }
          if (bestIdx < 0) continue;
          var dxBest = (wx - segAx[bestIdx]) - segAbx[bestIdx] * bestT;
          var dyBest = (wy - segAy[bestIdx]) - segAby[bestIdx] * bestT;
          var bestNorm = dxBest * segNx[bestIdx] + dyBest * segNy[bestIdx];
          var bestProg = (segProg[bestIdx] + bestT) * invNSeg;
          var d = Math.sqrt(bestD2);
          var localR = rStart + (rEnd - rStart) * bestProg;
          if (taperTip && bestProg > 0.65) {
            var tf = (bestProg - 0.65) / 0.35;
            localR *= Math.max(0, 1 - tf * tf * 0.92);
          }
          var borderW = 2.6;
          if (d <= localR + borderW) {
            var idx = wy * W + wx;
            if (d > localR) {
              var cov = Math.min(1, (localR + borderW - d) / 0.7);
              bgRf[idx] *= (1 - cov); bgGf[idx] *= (1 - cov); bgBf[idx] *= (1 - cov);
            } else {
              var uCoord = Math.max(-1, Math.min(1, bestNorm / Math.max(0.5, localR)));
              var hi = Math.max(0, uCoord), sh = Math.max(0, -uCoord);
              var shim = 0.5 + 0.5 * Math.sin(bestProg * 14.0 + rStart);
              var cr = 13.0 + hi * (2.0 * shim) - sh * 2.2;
              var cg = 9.5 + hi * (2.2 * shim) - sh * 2.5;
              var cb = 10.5 + hi * (2.5 * shim) - sh * 1.8;
              if (hi > 0.75 && shim > 0.72) { cr = 15; cg = 14; cb = 14; }
              bgRf[idx] = Math.max(0, Math.min(15, cr));
              bgGf[idx] = Math.max(0, Math.min(15, cg));
              bgBf[idx] = Math.max(0, Math.min(15, cb));
            }
          }
        }
      }
    }
    function stepNebulaBand() {
      var NW = (W >> 2) + 2;
      if (nebBand === 0) {
        nebGrid = new Float32Array(NW * NW);
        for (var ny = 0; ny < NW; ny++) {
          var sy = ((ny << 2) + 80) * 0.015;
          for (var nx = 0; nx < NW; nx++) {
            nebGrid[ny * NW + nx] = (fbmNoise(((nx << 2) + 120) * 0.015, sy) - 0.5) * 3.0;
          }
        }
      }
      var y0 = nebBand * 256;
      var y1 = Math.min(W, y0 + 256);
      for (var wy = y0; wy < y1; wy++) {
        var uy = wy - 256;
        var ny0 = wy >> 2, nfy = (wy & 3) * 0.25, n1y = 1 - nfy;
        var nRow0 = ny0 * NW, nRow1 = nRow0 + NW;
        var cyDist = uy < 0 ? -uy : (uy > 255 ? uy - 255 : 0);
        for (var wx = 0; wx < W; wx++) {
          var vx = wx - 256;
          if (vx >= 0 && vx < 256 && uy >= 0 && uy < 256) continue;
          var cxDist = vx < 0 ? -vx : (vx > 255 ? vx - 255 : 0);
          var dist = Math.sqrt(cxDist * cxDist + cyDist * cyDist);
          var env = dist < 28.0 ? dist / 28.0 : 1.0;
          var nx0 = wx >> 2, nfx = (wx & 3) * 0.25;
          var nebVal = ((nebGrid[nRow0 + nx0] * (1 - nfx) + nebGrid[nRow0 + nx0 + 1] * nfx) * n1y +
            (nebGrid[nRow1 + nx0] * (1 - nfx) + nebGrid[nRow1 + nx0 + 1] * nfx) * nfy) * env;
          var grainEnv = dist < 8.0 ? dist * 0.0625 : 0.5;
          var n = (Math.imul(wx, 374761393) + Math.imul(wy, 668265263)) | 0;
          n = Math.imul(n ^ (n >>> 13), 1274126177);
          var grain = ((((n ^ (n >>> 16)) >>> 0) / 4294967296) - 0.5) * grainEnv;
          var idx = wy * W + wx;
          var rV = bgRf[idx] + nebVal * 0.75 + grain;
          var gV = bgGf[idx] + nebVal * 0.45 + grain;
          var bV = bgBf[idx] + nebVal * 1.15 + grain;
          bgRf[idx] = rV < 0 ? 0 : (rV > 15 ? 15 : rV);
          bgGf[idx] = gV < 0 ? 0 : (gV > 15 ? 15 : gV);
          bgBf[idx] = bV < 0 ? 0 : (bV > 15 ? 15 : bV);
        }
      }
      nebBand++;
      if (nebBand < 3) return;
      nebGrid = null;
      addLightning(255, 76 + 256, Math.PI + 0.12, 13, 5.2, 4.5, 5.8, 6.2, 101);
      addLightning(255, 16 + 256, Math.PI - 0.3, 24, 6.5, 3.8, 3.2, 6.0, 202);
      addLightning(255, 155 + 256, Math.PI + 0.08, 24, 6.5, 4.2, 2.8, 5.5, 303);
      addLightning(512, 90 + 256, 0.05, 17, 5.5, 6.8, 1.4, 1.4, 404);
      addLightning(512, 22 + 256, -0.25, 24, 6.5, 4.0, 4.0, 5.8, 505);
      addLightning(512, 165 + 256, 0.08, 24, 6.5, 4.5, 3.0, 5.8, 606);
      addLightning(256 + 175, 255, -Math.PI * 0.5, 8, 4.2, 4.0, 5.2, 5.6, 707);
      addLightning(256 + 65, 255, -Math.PI * 0.65, 20, 6.5, 3.8, 3.0, 6.0, 808);
      addLightning(256 + 18, 512, Math.PI * 0.72, 18, 6.5, 5.5, 2.2, 1.0, 909);
      addLightning(256 + 225, 512, Math.PI * 0.28, 18, 6.5, 3.2, 3.0, 6.2, 919);
      tendrilJobs = [
        [sampleHermitePts([256 + 139.8, 256 + 0.5], [34, -105], [256 + 213.0, 256 + 0.5], [45, 105], 48), 4.1, 4.6, false],
        [sampleHermitePts([256 - 0.5, 256 + 45.0], [-115, -32], [256 - 92, 256 + 68], [-25, 120], 48).concat(
          sampleHermitePts([256 - 92, 256 + 68], [25, 120], [256 - 0.5, 256 + 102.5], [115, 45], 48)), 4.8, 3.0, false],
        [sampleHermitePts([256 - 0.5, 256 + 209.5], [-145, 75], [256 - 135, 256 + 188], [-60, -90], 60), 5.2, 4.0, true],
        [sampleHermitePts([256 + 255.5, 256 + 49.5], [140, -65], [256 + 365, 256 + 92], [-5, 135], 50).concat(
          sampleHermitePts([256 + 365, 256 + 92], [-5, 135], [256 + 255.5, 256 + 134.0], [-145, -18], 50)), 4.6, 3.2, false],
        [sampleHermitePts([256 + 255.0, 256 + 211.5], [125, 95], [256 + 375, 256 + 225], [60, -85], 60), 6.2, 4.2, true],
      ];
      tendrilIdx = 0;
      phase = 5;
    }
    function finishQuantize() {
      extR = new Uint8Array(N); extG = new Uint8Array(N); extB = new Uint8Array(N);
      for (var i = 0; i < N; i++) {
        var r = (bgRf[i] + 0.5) | 0; if (r < 0) r = 0; else if (r > 15) r = 15;
        var g = (bgGf[i] + 0.5) | 0; if (g < 0) g = 0; else if (g > 15) g = 15;
        var b = (bgBf[i] + 0.5) | 0; if (b < 0) b = 0; else if (b > 15) b = 15;
        extR[i] = r;
        extG[i] = g;
        extB[i] = b;
      }
      for (var uy = 192; uy <= 198; uy++) {
        var wy = uy + 256;
        extR[wy * W + 511] = extR[wy * W + 512];
        extG[wy * W + 511] = extG[wy * W + 512];
        extB[wy * W + 511] = extB[wy * W + 512];
        extR[wy * W + 510] = (extR[wy * W + 510] + extR[wy * W + 512] + 1) >> 1;
        extG[wy * W + 510] = (extG[wy * W + 510] + extG[wy * W + 512] + 1) >> 1;
        extB[wy * W + 510] = (extB[wy * W + 510] + extB[wy * W + 512] + 1) >> 1;
      }
      for (var uy = 192; uy <= 194; uy++) {
        var wy = uy + 256;
        extR[wy * W + 256] = extR[wy * W + 255];
        extG[wy * W + 256] = extG[wy * W + 255];
        extB[wy * W + 256] = extB[wy * W + 255];
      }
      phase = 6;
    }
    return {
      step: function () {
        if (phase === 0) { initCoarse(); return false; }
        if (phase === 1) { stepCoarse(8); return false; }
        if (phase === 2) { upsampleFine(); return false; }
        if (phase === 3) { stepFine(1); return false; }
        if (phase === 4) { stepNebulaBand(); return false; }
        if (phase === 5) {
          if (tendrilIdx < tendrilJobs.length) {
            var j = tendrilJobs[tendrilIdx++];
            paintTendril(j[0], j[1], j[2], j[3]);
            return false;
          }
          finishQuantize();
          return true;
        }
        return true;
      },
      result: function () { return [extR, extG, extB]; },
    };
  }
  function buildSingleSkullWideTex(raw) {
    var b = createSingleSkullWideBuilder(raw);
    while (!b.step()) {}
    return b.result();
  }
  function buildPart09WideWorkerCode() {
    function workerReadU32LE(buf, off) {
      return (buf[off] | (buf[off + 1] << 8) | (buf[off + 2] << 16) | (buf[off + 3] << 24)) >>> 0;
    }
    return [
      "'use strict';",
      'if (!Math.imul) { Math.imul = function (a, b) { return (((a & 0xffff) * b) + ((((a >>> 16) * b) & 0xffff) << 16)) | 0; }; }',
      'var WIDE_TEX_W = ' + WIDE_TEX_W + ';',
      'var readU32LE = ' + workerReadU32LE.toString() + ';',
      isEdgeBgSample.toString(),
      buildCleanEdgeProfile.toString(),
      hash2Noise.toString(),
      fbmNoise.toString(),
      sampleHermitePts.toString(),
      createSingleSkullWideBuilder.toString(),
      'self.onmessage = function (ev) {',
      '  var raw = new Uint8Array(ev.data);',
      '  var b = createSingleSkullWideBuilder(raw);',
      '  function tick() {',
      '    if (!b.step()) { setTimeout(tick, 10); return; }',
      '    var res = b.result();',
      '    var rBuf = res[0].buffer, gBuf = res[1].buffer, bBuf = res[2].buffer;',
      '    self.postMessage({ rBuf: rBuf, gBuf: gBuf, bBuf: bBuf }, [rBuf, gBuf, bBuf]);',
      '  }',
      '  tick();',
      '};',
    ].join('\n');
  }
    return { GRID_W: GRID_W, GRID_H: GRID_H, Part09Warper: Part09Warper, buildPart09WideWorkerCode: buildPart09WideWorkerCode };
  })();
  var GRID_W = __mod11.GRID_W, GRID_H = __mod11.GRID_H, Part09Warper = __mod11.Part09Warper, buildPart09WideWorkerCode = __mod11.buildPart09WideWorkerCode;
  var __mod12 = (function () {
  function Part10Flash(assets) {
      this.centerPix = assets['part10_center.bin'];
      this.topPix = assets['part10_top.bin'];
      this.botPix = assets['part10_bot.bin'];
      var palRaw = assets['part10_palettes.bin'];
      this.centerPal = readAbgrPalette(palRaw, 32, 0);
      this.bannerPal = readAbgrPalette(palRaw, 4, 32 * 4);
      this.reset();
    }
  Part10Flash.prototype.reset = function () {
      this.showTop = false;
      this.showBot = false;
    };
  Part10Flash.prototype.stepVbl = function (syncWord) {
      if (syncWord >= 0x1804) this.showTop = true;
      if (syncWord >= 0x1807) this.showBot = true;
    };
  Part10Flash.prototype.render = function (outFb, width, height) {
      var bg = this.bannerPal[0];
      var cPal = this.centerPal;
      var bPal = this.bannerPal;
      var cPix = this.centerPix;
      var tPix = this.topPix;
      var botPix = this.botPix;
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var hires = wt.hires;
        var padH = hires ? (wt.padLo << 1) : wt.padLo;
        var bandBg = cPal[0];
        for (var sy = 0; sy < 256; sy++) {
          var dstBase = sy * width;
          if (sy >= 73 && sy < 180) {
            outFb.fill(bandBg, dstBase, dstBase + width);
            var row = (sy - 73) * 320;
            if (hires) {
              for (var cx = 0, d = dstBase + padH; cx < 320; cx++, d += 2) {
                var c = cPal[cPix[row + cx] & 31];
                outFb[d] = c; outFb[d + 1] = c;
              }
            } else {
              for (var cx = 0; cx < 320; cx++) outFb[dstBase + padH + cx] = cPal[cPix[row + cx] & 31];
            }
            continue;
          }
          outFb.fill(bg, dstBase, dstBase + width);
          if (sy >= 27 && sy < 46 && this.showTop) {
            var row = (sy - 27) * 640;
            if (hires) {
              for (var tx = 0; tx < 640; tx++) outFb[dstBase + padH + tx] = bPal[tPix[row + tx] & 3];
            } else {
              for (var dx = 0; dx < 320; dx++) outFb[dstBase + padH + dx] = bPal[tPix[row + (dx << 1)] & 3];
            }
          } else if (sy >= 209 && sy < 228 && this.showBot) {
            var row = (sy - 209) * 640;
            if (hires) {
              for (var bx = 0; bx < 640; bx++) outFb[dstBase + padH + bx] = bPal[botPix[row + bx] & 3];
            } else {
              for (var dx = 0; dx < 320; dx++) outFb[dstBase + padH + dx] = bPal[botPix[row + (dx << 1)] & 3];
            }
          }
        }
        return;
      }
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * 256) / height) | 0;
        var dstBase = dy * width;
        if (sy >= 27 && sy < 46) {
          if (!this.showTop) {
            outFb.fill(bg, dstBase, dstBase + width);
          } else {
            var row = (sy - 27) * 640;
            for (var dx = 0; dx < width; dx++) {
              var tx = ((dx * 640) / width) | 0;
              outFb[dstBase + dx] = bPal[tPix[row + tx] & 3];
            }
          }
        } else if (sy >= 73 && sy < 180) {
          var row = (sy - 73) * 320;
          for (var dx = 0; dx < width; dx++) {
            var cx = ((dx * 320) / width) | 0;
            outFb[dstBase + dx] = cPal[cPix[row + cx] & 31];
          }
        } else if (sy >= 209 && sy < 228) {
          if (!this.showBot) {
            outFb.fill(bg, dstBase, dstBase + width);
          } else {
            var row = (sy - 209) * 640;
            for (var dx = 0; dx < width; dx++) {
              var bx = ((dx * 640) / width) | 0;
              outFb[dstBase + dx] = bPal[botPix[row + bx] & 3];
            }
          }
        } else {
          outFb.fill(bg, dstBase, dstBase + width);
        }
      }
    };
    return { Part10Flash: Part10Flash };
  })();
  var Part10Flash = __mod12.Part10Flash;
  var __mod13 = (function () {
  var SRC_W = 320;
  var SRC_H = 256;
  var MAX_ROOM_VERTS = 256;
  var MAX_ROOM_QUADS = 256;
  var MAX_NODES_WORDS = 256; // 512 bytes covers all lamp nodes + 40 verts
  var BLACK_ABGR = packAbgr(0, 0, 0);
  var SCENES = [
    {
      rigTable: 0x28D4,
      rx: 0x00F0, ry: 0x0000, rz: 0x0000,
      focal: 0x02BC, // 700
      dxOff: -2, dyOff: 0,
      meshAV: 0x40B0, meshAF: 0x533E,
      meshBV: -1, meshBF: -1,
      extraDx: 0, extraDy: 0, extraDz: 0,
    },
    {
      rigTable: 0x2946,
      rx: 0x0140, ry: 0x00F0, rz: 0x0000,
      focal: 0x0258, // 600
      dxOff: 0, dyOff: 30,
      meshAV: 0x4ED8, meshAF: 0x63B2,
      meshBV: 0x460C, meshBF: 0x59E2,
      extraDx: 50, extraDy: -100, extraDz: 500,
    },
    {
      rigTable: 0x29B8,
      rx: 0x00F0, ry: 0x0890, rz: 0x0000,
      focal: 0x02BC, // 700
      dxOff: -24, dyOff: 0,
      meshAV: 0x4ED8, meshAF: 0x63B2,
      meshBV: 0x4A00, meshBF: 0x5E5E,
      extraDx: -150, extraDy: 0, extraDz: -500,
    },
  ];
  var SPIN_TBL = [
    [5, -3, 0],   [5, -6, 1],  [5, -6, 1],  [10, 3, 1],
    [10, 3, 1],   [10, 3, 1],  [8, 6, -1],  [8, 6, -1],
    [-4, 2, -1],  [-5, -3, 1], [5, -5, 1],  [5, -9, -1],
    [3, 4, -1],   [-3, 4, 0],  [-8, -6, -1], [-6, 4, 1],
    [5, 11, -1],  [6, -7, 1],
  ];
  function agaHiLoToAbgr(hi, lo) {
    var r = (((hi >>> 8) & 0xF) << 4) | ((lo >>> 8) & 0xF);
    var g = (((hi >>> 4) & 0xF) << 4) | ((lo >>> 4) & 0xF);
    var b = ((hi & 0xF) << 4) | (lo & 0xF);
    return packAbgr(r, g, b);
  }
  function buildCameraMat(rxIn, ryIn, rzIn) {
    var d0 = (rxIn >> 1) & 0x7FF;
    var d1 = (ryIn >> 1) & 0x7FF;
    var d2 = (rzIn >> 1) & 0x7FF;
    var d3 = (d0 - d1) & 0x7FF;
    var d4 = (d0 + d2) & 0x7FF;
    var d5 = (d0 - d2) & 0x7FF;
    var a3 = d3;
    var a4 = d4;
    var a5 = d5;
    var d6 = (d3 - d2) & 0x7FF;
    d3 = (d3 + d2) & 0x7FF;
    d4 = (d4 + d1) & 0x7FF;
    d5 = (d5 + d1) & 0x7FF;
    d0 = (d0 + d1) & 0x7FF;
    var a6 = d1;
    d1 = (d1 - d2) & 0x7FF;
    d2 = (d2 + a6) & 0x7FF;
    var r00 = (cosQ8(d2) + cosQ8(d1)) >> 1;
    var r01 = (sinQ8(d1) - sinQ8(d2)) >> 1;
    var r02 = -sinQ8(a6);
    var r10 = (((cosQ8(d4) + cosQ8(d5) - cosQ8(d3) - cosQ8(d6)) >> 1) + sinQ8(a4) - sinQ8(a5)) >> 1;
    var r11 = (((sinQ8(d5) + sinQ8(d3) - sinQ8(d4) - sinQ8(d6)) >> 1) + cosQ8(a4) + cosQ8(a5)) >> 1;
    var r12 = (-sinQ8(d0) - sinQ8(a3)) >> 1;
    var r20 = (((sinQ8(d4) + sinQ8(d5) - sinQ8(d3) - sinQ8(d6)) >> 1) + cosQ8(a5) - cosQ8(a4)) >> 1;
    var r21 = (((cosQ8(d4) - cosQ8(d5) - cosQ8(d3) + cosQ8(d6)) >> 1) + sinQ8(a4) + sinQ8(a5)) >> 1;
    var r22 = (cosQ8(d0) + cosQ8(a3)) >> 1;
    return [r00, r01, r02, r10, r11, r12, r20, r21, r22];
  }
  function lerpAbgr(c0, c1, t) {
    var inv = 128 - t;
    var r = (abgrR(c0) * inv + abgrR(c1) * t) >>> 7;
    var g = (abgrG(c0) * inv + abgrG(c1) * t) >>> 7;
    var b = (abgrB(c0) * inv + abgrB(c1) * t) >>> 7;
    return packAbgr(r, g, b);
  }
  function Part11Morph(assets) {
      this.data11a = assets['part11a_data.bin'];
      this.tex11b = assets['part11b_texture.bin'];
      this.bg11b = assets['part11b_bg.bin'];
      this.sph11b = assets['part11b_sphere.bin'];
      this.pal11a = readAbgrPalette(assets['part11a_palette.bin'], 32, 0);
      this.lampPal = new Uint32Array(32);
      for (var i = 0; i < 32; i++) {
        var w = readU32BE(this.data11a, 0x94E8 + i * 4);
        this.lampPal[i] = agaHiLoToAbgr((w >>> 16) & 0xFFFF, w & 0xFFFF);
      }
      var pal11bRaw = assets['part11b_palettes.bin'];
      this.pal11bSilver = readAbgrPalette(pal11bRaw, 32, 0);
      this.pal11bColor = readAbgrPalette(pal11bRaw, 32, 32 * 4);
      this.bg11bPal = readAbgrPalette(pal11bRaw, 4, 64 * 4);
      this.lampFaceNorm = new Int32Array(32);
      this.lampFaceNorm.fill(2048);
      var foff = 0x3D00;
      var fidx = 0;
      while (fidx < 32) {
        var grpCnt = readI16BE(this.data11a, foff);
        foff += 2;
        if (grpCnt < 0) break;
        for (var fi = 0; fi <= grpCnt && fidx < 32; fi++) {
          var v0 = readU16BE(this.data11a, foff + 2);
          var v1 = readU16BE(this.data11a, foff + 4);
          var v2 = readU16BE(this.data11a, foff + 6);
          var initDiv = readI16BE(this.data11a, foff + 12);
          foff += 16;
          var p0x = readI16BE(this.data11a, 0x303C + v0 * 6);
          var p0y = readI16BE(this.data11a, 0x303C + v0 * 6 + 2);
          var p0z = readI16BE(this.data11a, 0x303C + v0 * 6 + 4);
          var p1x = readI16BE(this.data11a, 0x303C + v1 * 6);
          var p1y = readI16BE(this.data11a, 0x303C + v1 * 6 + 2);
          var p1z = readI16BE(this.data11a, 0x303C + v1 * 6 + 4);
          var p2x = readI16BE(this.data11a, 0x303C + v2 * 6);
          var p2y = readI16BE(this.data11a, 0x303C + v2 * 6 + 2);
          var p2z = readI16BE(this.data11a, 0x303C + v2 * 6 + 4);
          var e1x = p1x - p0x, e1y = p1y - p0y, e1z = p1z - p0z;
          var e2x = p2x - p0x, e2y = p2y - p0y, e2z = p2z - p0z;
          var nx = e1y * e2z - e1z * e2y;
          var ny = e1z * e2x - e1x * e2z;
          var nz = e1x * e2y - e1y * e2x;
          var area = isqrt(nx * nx + ny * ny + nz * nz);
          this.lampFaceNorm[fidx] = Math.max(1, area + initDiv);
          fidx++;
        }
      }
      var uvRaw = assets['part11b_uv.bin'];
      this.sphU16 = new Int16Array(104 * 104);
      this.sphV16 = new Int16Array(104 * 104);
      for (var i = 0; i < 104 * 104; i++) {
        this.sphU16[i] = readI16LE(uvRaw, i * 4);
        this.sphV16[i] = readI16LE(uvRaw, i * 4 + 2);
      }
      this.tex90 = new Uint8Array(128 * 128);
      for (var v = 0; v < 128; v++) {
        for (var u = 0; u < 128; u++) {
          this.tex90[(v << 7) | u] = this.tex11b[((127 - u) << 7) | ((v + 64) & 127)];
        }
      }
      var envRaw = assets['part11b_env.bin'];
      this.envPairs = new Uint8Array(6732 * 8);
      var epIdx = 0;
      for (var wi = 0; wi < 6732; wi++) {
        var w = readU16BE(envRaw, wi * 2);
        for (var k = 0; k < 8; k++) {
          this.envPairs[epIdx++] = (w >>> (14 - k * 2)) & 3;
        }
      }
      this.roomBg = new Uint32Array(SRC_W * SRC_H);
      this.canvas = new Uint32Array(SRC_W * SRC_H);
      this.nodes = new Int16Array(MAX_NODES_WORDS);
      this.rigPtrs = new Int32Array(14);
      this.rigOps = new Uint32Array(14);
      this.splineFrames = new Uint16Array(14);
      this.rmSx = new Int32Array(MAX_ROOM_VERTS);
      this.rmSy = new Int32Array(MAX_ROOM_VERTS);
      this.rmRx = new Int32Array(MAX_ROOM_VERTS);
      this.rmRy = new Int32Array(MAX_ROOM_VERTS);
      this.rmRz = new Int32Array(MAX_ROOM_VERTS);
      this.rmQ0 = new Uint16Array(MAX_ROOM_QUADS);
      this.rmQ1 = new Uint16Array(MAX_ROOM_QUADS);
      this.rmQ2 = new Uint16Array(MAX_ROOM_QUADS);
      this.rmQ3 = new Uint16Array(MAX_ROOM_QUADS);
      this.rmQz = new Int32Array(MAX_ROOM_QUADS);
      this.rmQChk = new Uint8Array(MAX_ROOM_QUADS);
      this.rmOrder = new Uint16Array(MAX_ROOM_QUADS);
      this.rmVc = new Int32Array(4);
      this.banks = new Uint32Array(8 * 32);
      this.bgLive = new Uint32Array(4);
      this.bg11bCache = new Uint32Array(SRC_W * SRC_H);
      this.cachedColorT = -1;
      this.cachedBg43ColorT = -1;
      this.wideLoW = 0;
      this.wideBufW = 0;
      this.wideBg11b = null;
      this.wideBg11bCache = null;
      this.wideCanvas = null;
      this.wideRoomLoW = 0;
      this.wideRoomSceneIdx = -1;
      this.wideRoomBg = null;
      this.wideRoomCanvas = null;
      this.cachedWideColorT = -1;
      this._lampPx = new Int32Array(40);
      this._lampPy = new Int32Array(40);
      this._lampPz = new Int32Array(40);
      this._lampVx = new Int32Array(40);
      this._lampVy = new Int32Array(40);
      this.lastSphereD5 = 0;
      this.lastSphereCyOff = -33;
      this.lastColorT = 0;
      this.prevColorT = 0;
      this.sphereDroppedOff = false;
      this.prevRawRoll = 0;
      this.curRawRoll = 0;
      this.prevRawU = 0;
      this.curRawU = 0;
      this.prevRawV = 0;
      this.curRawV = 0;
      this.prevLiveEfc = 0x52AC;
      this.curLiveEfc = 0x52AC;
      this.hasPrevLiveSurf = false;
      this._sphLiveColorT = -1;
      this.liveBanks = new Uint32Array(8 * 32);
      this.sphIdxCache = new Uint16Array(208 * 208);
      this.suppressSphereSprite = false;
      this.sphSpritePixels = new Uint32Array(208 * 208);
      this._sphSurfGen = 0;
      this._sphSpriteSurfGen = -1;
      this._sphSpriteColorT = -1;
      this._sphUploadKey = 0;
      this._sphSprObj = {
        key: 0,
        w: 208,
        h: 208,
        x: 0,
        y: 0,
        loW: SRC_W,
        pixels: this.sphSpritePixels,
      };
      this.cachedDispRoll = -1;
      this.cachedDispSu = 99999;
      this.cachedDispSv = 99999;
      this.cachedDispEfc = -999999;
      this.sphMinX = new Int16Array(208);
      this.sphMaxX = new Int16Array(208);
      for (var sy = 0; sy < 208; sy++) {
        var mn = 208, mx = -1;
        var srow = sy * 256;
        for (var sx = 0; sx < 208; sx++) {
          if ((this.sph11b[srow + sx] & 7) !== 0) {
            if (sx < mn) mn = sx;
            mx = sx;
          }
        }
        this.sphMinX[sy] = mn;
        this.sphMaxX[sy] = mx;
      }
      this.reset();
    }
  Part11Morph.prototype.reset = function () {
      this.vbl = 0;
      this.sphereVbl = 0;
      this.isSpherePhase = false;
      this.sphereU = 0;
      this.sphereV = 0;
      this.sphereDu = 5;
      this.sphereDv = -3;
      this.sphereRoll = 0;
      this.sphereDroll = 0;
      this.sphereYOff = 0;
      this.sphereYPer = 112;
      this.sphereSpinIdx = 0;
      this.pendRoll = 0;
      this.pendSu = 0;
      this.pendSv = 0;
      this.pendEfc = 0x52AC;
      this.dispRoll = 0;
      this.dispSu = 0;
      this.dispSv = 0;
      this.dispEfc = 0x52AC;
      this.cachedColorT = -1;
      this.cachedBg43ColorT = -1;
      this.cachedWideColorT = -1;
      this.wideRoomSceneIdx = -1;
      this.lastSphereD5 = 0;
      this.lastSphereCxOff = -32;
      this.lastSphereCyOff = -33;
      this.prevSphereD5 = 0;
      this.prevSphereCxOff = -32;
      this.prevSphereCyOff = -33;
      this.hasPrevSpherePos = false;
      this.sphereDroppedOff = false;
      this.lastColorT = 0;
      this.prevColorT = 0;
      this.prevRawRoll = 0;
      this.curRawRoll = 0;
      this.prevRawU = 0;
      this.curRawU = 0;
      this.prevRawV = 0;
      this.curRawV = 0;
      this.prevLiveEfc = 0x52AC;
      this.curLiveEfc = 0x52AC;
      this.hasPrevLiveSurf = false;
      this._sphLiveColorT = -1;
      this.cachedDispRoll = -1;
      this._sphSpriteSurfGen = -1;
      this._sphSpriteColorT = -1;
      this.allScenesDone = false;
      this.sceneBlackVbls = 20; // ~0.4s black while 68EC020 renders Scene 1 Gouraud staircase
      this.loadScene(0);
    };
  Part11Morph.prototype.loadScene = function (idx) {
      this.sceneIdx = idx % 3;
      var sc = SCENES[this.sceneIdx];
      this.camMat = buildCameraMat(sc.rx, sc.ry, sc.rz);
      this.sceneDone = false;
      this.nodes.fill(0);
      this.lastOp4Cross = [0, 128, 0];
      for (var k = 0; k < 14; k++) {
        this.rigPtrs[k] = readU32BE(this.data11a, sc.rigTable + k * 8);
        this.rigOps[k] = readU32BE(this.data11a, sc.rigTable + k * 8 + 4);
        this.splineFrames[k] = 0;
      }
      this.roomBg.fill(this.pal11a[0]);
      this.renderRoomMesh(sc, false);
      if (sc.meshBV >= 0 && sc.meshBF >= 0) {
        this.renderRoomMesh(sc, true);
      }
      this.canvas.set(this.roomBg);
      this.wideRoomSceneIdx = -1;
    };
  Part11Morph.prototype._drawGouraudTriBuf = function (dst, dstW, dstH, x0, y0, c0, x1, y1, c1, x2, y2, c2) {
      var t;
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; t = c0; c0 = c1; c1 = t; }
      if (y1 > y2) { t = x1; x1 = x2; x2 = t; t = y1; y1 = y2; y2 = t; t = c1; c1 = c2; c2 = t; }
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; t = c0; c0 = c1; c1 = t; }
      if (y0 === y2) return;
      var yStart = y0 > 0 ? y0 : 0;
      var yEnd = y2 < dstH - 1 ? y2 : dstH - 1;
      var dy02 = y2 - y0;
      var dy01 = y1 - y0;
      var dy12 = y2 - y1;
      var pal = this.pal11a;
      for (var y = yStart; y <= yEnd; y++) {
        var xa = x0 + divTrunc((x2 - x0) * (y - y0), dy02);
        var ca = c0 + divTrunc((c2 - c0) * (y - y0), dy02);
        var xb, cb;
        if (y < y1 && dy01 > 0) {
          xb = x0 + divTrunc((x1 - x0) * (y - y0), dy01);
          cb = c0 + divTrunc((c1 - c0) * (y - y0), dy01);
        } else if (dy12 > 0) {
          xb = x1 + divTrunc((x2 - x1) * (y - y1), dy12);
          cb = c1 + divTrunc((c2 - c1) * (y - y1), dy12);
        } else {
          xb = x1;
          cb = c1;
        }
        var lx = xa, rx = xb, lc = ca, rc = cb;
        if (lx > rx) { t = lx; lx = rx; rx = t; t = lc; lc = rc; rc = t; }
        if (rx < 0 || lx >= dstW) continue;
        var span = rx - lx > 1 ? rx - lx : 1;
        var cx0 = lx > 0 ? lx : 0;
        var cx1 = rx < dstW - 1 ? rx : dstW - 1;
        var rowBase = y * dstW;
        for (var x = cx0; x <= cx1; x++) {
          var ci = clamp(lc + divTrunc((rc - lc) * (x - lx), span), 1, 31);
          dst[rowBase + x] = pal[ci];
        }
      }
    };
  Part11Morph.prototype._drawFlatTriBuf = function (dst, dstW, dstH, x0, y0, x1, y1, x2, y2, col) {
      var t;
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
      if (y1 > y2) { t = x1; x1 = x2; x2 = t; t = y1; y1 = y2; y2 = t; }
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
      if (y0 === y2) return;
      var yStart = Math.max(0, y0);
      var yEnd = Math.min(dstH - 1, y2);
      var dy02 = y2 - y0;
      var dy01 = y1 - y0;
      var dy12 = y2 - y1;
      for (var y = yStart; y <= yEnd; y++) {
        var xa = x0 + divTrunc((x2 - x0) * (y - y0), dy02);
        var xb;
        if (y < y1 && dy01 > 0) {
          xb = x0 + divTrunc((x1 - x0) * (y - y0), dy01);
        } else if (dy12 > 0) {
          xb = x1 + divTrunc((x2 - x1) * (y - y1), dy12);
        } else {
          xb = x1;
        }
        var lx = Math.max(0, Math.min(xa, xb));
        var rx = Math.min(dstW - 1, Math.max(xa, xb));
        if (lx <= rx) {
          var rowBase = y * dstW;
          dst.fill(col, rowBase + lx, rowBase + rx + 1);
        }
      }
    };
  Part11Morph.prototype._ensureWideRoomBg = function (loW, padLo) {
      if (this.wideRoomBg && this.wideRoomLoW === loW && this.wideRoomSceneIdx === this.sceneIdx) {
        return;
      }
      this.wideRoomLoW = loW;
      this.wideRoomSceneIdx = this.sceneIdx;
      if (!this.wideRoomBg || this.wideRoomBg.length !== loW * SRC_H) {
        this.wideRoomBg = new Uint32Array(loW * SRC_H);
        this.wideRoomCanvas = new Uint32Array(loW * SRC_H);
      }
      var dst = this.wideRoomBg;
      dst.fill(this.pal11a[0]);
      var sc = SCENES[this.sceneIdx];
      var data = this.data11a;
      var m = this.camMat;
      var wideScale = loW / SRC_W;
      var wideFocal = Math.round(sc.focal * wideScale);
      var cxScr = Math.round(loW * 0.5 + (5 + sc.dxOff) * wideScale);
      var cyScr = Math.round(128 + (32 + sc.dyOff) * wideScale);
      var self = this;
      function projectRawVert(rawX, rawY, rawZ, tx, ty, tz) {
        var x0 = ((rawX * 0x164) >> 8) + tx;
        var y0 = ((rawY * 0x164) >> 8) + 0x46 + ty;
        var z0 = ((rawZ * 0x164) >> 8) + tz;
        var xr = (x0 * m[0] + y0 * m[1] + z0 * m[2]) >> 8;
        var yr = (x0 * m[3] + y0 * m[4] + z0 * m[5]) >> 8;
        var zr = (x0 * m[6] + y0 * m[7] + z0 * m[8]) >> 8;
        var denom = Math.max(64, zr + 0x5DC);
        return {
          xr: xr, yr: yr, zr: zr,
          sx: cxScr + divTrunc(xr * wideFocal, denom),
          sy: cyScr + divTrunc(yr * wideFocal, denom),
        };
      }
      function renderMeshWithExt(isMeshB) {
        var voff = isMeshB ? sc.meshBV : sc.meshAV;
        var foff = isMeshB ? sc.meshBF : sc.meshAF;
        if (voff < 0 || foff < 0) return;
        var tx = isMeshB ? 0 : sc.extraDx;
        var ty = isMeshB ? 0 : sc.extraDy;
        var tz = isMeshB ? 0 : sc.extraDz;
        var nvRaw = (readU32BE(data, voff) | 0) + 1;
        var nv = nvRaw > MAX_ROOM_VERTS ? MAX_ROOM_VERTS : nvRaw;
        var nfRaw = (readU32BE(data, foff) | 0) + 1;
        var nq = Math.min(MAX_ROOM_QUADS, nfRaw >> 1);
        var verts = [];
        for (var i = 0; i < nv; i++) {
          var offV = voff + 4 + i * 6;
          verts.push(projectRawVert(
            readI16BE(data, offV),
            readI16BE(data, offV + 2),
            readI16BE(data, offV + 4),
            tx, ty, tz
          ));
        }
        var quads = [];
        for (var qi = 0; qi < nq; qi++) {
          var offF = foff + 4 + qi * 8;
          var v0 = verts[readU16BE(data, offF)];
          var v1 = verts[readU16BE(data, offF + 2)];
          var v2 = verts[readU16BE(data, offF + 4)];
          var v3 = verts[readU16BE(data, offF + 6)];
          quads.push({
            v0: v0, v1: v1, v2: v2, v3: v3,
            z: (v0.zr + v1.zr + v2.zr + v3.zr) >> 2,
            chk: (qi & 1) !== 0 ? 4 : 0,
          });
        }
        function pushExtQuad(p0, p1, p2, p3, isDark) {
          var v0 = projectRawVert(p0[0], p0[1], p0[2], tx, ty, tz);
          var v1 = projectRawVert(p1[0], p1[1], p1[2], tx, ty, tz);
          var v2 = projectRawVert(p2[0], p2[1], p2[2], tx, ty, tz);
          var v3 = projectRawVert(p3[0], p3[1], p3[2], tx, ty, tz);
          quads.push({
            v0: v0, v1: v1, v2: v2, v3: v3,
            z: (v0.zr + v1.zr + v2.zr + v3.zr) >> 2,
            chk: isDark ? 0 : 4,
          });
        }
        if (!isMeshB) {
          if (self.sceneIdx === 0) {
            for (var z = -375; z < 225; z += 50) {
              var iz = Math.round((z + 125) / 50);
              for (var x = -725; x < 725; x += 50) {
                if (x >= -325 && x < 325 && z >= -125 && z < 225) continue;
                var ix = Math.round((x + 325) / 50);
                var parity = (ix + iz) & 1;
                pushExtQuad([x, 0, z], [x + 50, 0, z], [x + 50, 0, z + 50], [x, 0, z + 50], parity === 0);
              }
            }
            for (var y = -450; y < 0; y += 50) {
              var iy = Math.round((y + 250) / 50);
              for (var x = -725; x < 725; x += 50) {
                if (x >= -325 && x < 325 && y >= -250 && y < 0) continue;
                var ix = Math.round((x + 325) / 50);
                var parity = (ix + iy) & 1;
                pushExtQuad([x, y, 225], [x + 50, y, 225], [x + 50, y + 50, 225], [x, y + 50, 225], parity === 0);
              }
            }
          } else {
            for (var y = -400; y < 400; y += 50) {
              var iy = y >= 200 ? 8 : Math.round((y + 250) / 50);
              for (var x = -830; x < 870; x += 50) {
                if (x >= -380 && x < 420 && y >= -250 && y < 250) continue;
                var ix = Math.round((x + 180) / 50);
                var parity = (ix + iy) & 1;
                pushExtQuad([x, y, 0], [x + 50, y, 0], [x + 50, y + 50, 0], [x, y + 50, 0], parity === 0);
              }
            }
          }
        } else if (self.sceneIdx === 1) {
          for (var x = 555; x < 1105; x += 50) {
            var ix = Math.round((x - 505) / 50);
            for (var y = -200; y < 50; y += 50) {
              var iy = Math.round((y + 200) / 50);
              var parity = (ix + iy + 1) & 1;
              pushExtQuad([x, y, -200], [x + 50, y, -200], [x + 50, y + 50, -200], [x, y + 50, -200], parity === 0);
            }
            for (var z = -200; z < -50; z += 50) {
              var iz = Math.round((z + 200) / 50);
              var parity = (ix + iz) & 1;
              pushExtQuad([x, -200, z], [x, -200, z + 50], [x + 50, -200, z + 50], [x + 50, -200, z], parity === 0);
            }
          }
        } else if (self.sceneIdx === 2) {
          for (var x = 236; x < 836; x += 50) {
            var ix = Math.round((x - 186) / 50);
            for (var y = -96; y < 354; y += 50) {
              var iy = Math.round((y + 96) / 50);
              var parity = (ix + iy) & 1;
              pushExtQuad([x + 50, y, 75], [x, y, 75], [x, y + 50, 75], [x + 50, y + 50, 75], parity === 0);
            }
            for (var z = -75; z < 75; z += 50) {
              var iz = Math.round((z + 75) / 50);
              var parity = (ix + iz + 1) & 1;
              pushExtQuad([x + 50, -96, z], [x, -96, z], [x, -96, z + 50], [x + 50, -96, z + 50], parity === 0);
            }
          }
          for (var x = -1085; x < -585; x += 50) {
            var ix = Math.round((-585 - x) / 50);
            pushExtQuad([x + 50, 28, 172], [x, 28, 172], [x, 78, 172], [x + 50, 78, 172], ((ix + 1) & 1) === 0);
            pushExtQuad([x + 50, 78, 172], [x, 78, 172], [x, 128, 172], [x + 50, 128, 172], (ix & 1) === 0);
            for (var z = -178; z < 172; z += 50) {
              var iz = Math.round((z + 178) / 50);
              var parity = (ix + iz + 1) & 1;
              pushExtQuad([x + 50, 28, z], [x, 28, z], [x, 28, z + 50], [x + 50, 28, z + 50], parity === 0);
            }
          }
        }
        quads.sort(function (a, b) { return b.z - a.z; });
        for (var qi = 0; qi < quads.length; qi++) {
          var q = quads[qi];
          var v0 = q.v0, v1 = q.v1, v2 = q.v2, v3 = q.v3;
          var dx1 = v1.xr - v0.xr, dy1 = v1.yr - v0.yr;
          var dx2 = v3.xr - v0.xr, dy2 = v3.yr - v0.yr;
          var areaAbs = Math.abs(dx1 * dy2 - dy1 * dx2);
          var baseShade = divTrunc(areaAbs * 15, 4450) + 12 + q.chk;
          var r2 = (v0.xr * v0.xr + v0.yr * v0.yr + v0.zr * v0.zr) >> 14;
          var c0 = clamp((baseShade * (r2 < 32 ? 32 - r2 : 0)) >> 5, 1, 31);
          r2 = (v1.xr * v1.xr + v1.yr * v1.yr + v1.zr * v1.zr) >> 14;
          var c1 = clamp((baseShade * (r2 < 32 ? 32 - r2 : 0)) >> 5, 1, 31);
          r2 = (v2.xr * v2.xr + v2.yr * v2.yr + v2.zr * v2.zr) >> 14;
          var c2 = clamp((baseShade * (r2 < 32 ? 32 - r2 : 0)) >> 5, 1, 31);
          r2 = (v3.xr * v3.xr + v3.yr * v3.yr + v3.zr * v3.zr) >> 14;
          var c3 = clamp((baseShade * (r2 < 32 ? 32 - r2 : 0)) >> 5, 1, 31);
          self._drawGouraudTriBuf(dst, loW, SRC_H, v0.sx, v0.sy, c0, v1.sx, v1.sy, c1, v2.sx, v2.sy, c2);
          self._drawGouraudTriBuf(dst, loW, SRC_H, v0.sx, v0.sy, c0, v2.sx, v2.sy, c2, v3.sx, v3.sy, c3);
        }
      }
      renderMeshWithExt(false);
      if (sc.meshBV >= 0 && sc.meshBF >= 0) {
        renderMeshWithExt(true);
      }
    };
  Part11Morph.prototype._renderWideLamp = function (outFb, width, loW, padLo, hires) {
      this._ensureWideRoomBg(loW, padLo);
      var wCanvas = this.wideRoomCanvas;
      wCanvas.set(this.wideRoomBg);
      var data = this.data11a;
      var sc = SCENES[this.sceneIdx];
      var m = this.camMat;
      var wideScale = loW / SRC_W;
      var wideFocal = Math.round(sc.focal * wideScale);
      var cxScr = Math.round(loW * 0.5 + (5 + sc.dxOff) * wideScale);
      var cyScr = Math.round(128 + (32 + sc.dyOff) * wideScale);
      var px = this._lampPx;
      var py = this._lampPy;
      var pz = this._lampPz;
      var vx = this._lampVx;
      var vy = this._lampVy;
      for (var i = 0; i < 40; i++) {
        var p = this.getNode(18 + i * 6);
        var xr = (p[0] * m[0] + p[1] * m[1] + p[2] * m[2]) >> 8;
        var yr = (p[0] * m[3] + p[1] * m[4] + p[2] * m[5]) >> 8;
        var zr = (p[0] * m[6] + p[1] * m[7] + p[2] * m[8]) >> 8;
        vx[i] = xr;
        vy[i] = yr;
        pz[i] = zr;
        var denom = Math.max(64, zr + 0x5DC);
        px[i] = cxScr + divTrunc(xr * wideFocal, denom);
        py[i] = cyScr + divTrunc(yr * wideFocal, denom);
      }
      var drawList = [];
      var foff = 0x3D00;
      var fidx = 0;
      while (drawList.length < 32 && fidx < 32) {
        var grpCnt = readI16BE(data, foff);
        foff += 2;
        if (grpCnt < 0) break;
        for (var fi = 0; fi <= grpCnt && fidx < 32; fi++) {
          var v0 = readU16BE(data, foff + 2);
          var v1 = readU16BE(data, foff + 4);
          var v2 = readU16BE(data, foff + 6);
          var v3 = readU16BE(data, foff + 8);
          var normDiv = this.lampFaceNorm[fidx];
          foff += 16;
          fidx++;
          if (v0 >= 40 || v1 >= 40 || v2 >= 40 || v3 >= 40) continue;
          var crossScr = (px[v1] - px[v0]) * (py[v2] - py[v0]) - (py[v1] - py[v0]) * (px[v2] - px[v0]);
          if (crossScr >= 0) continue;
          var crossV = (vx[v1] - vx[v0]) * (vy[v2] - vy[v0]) - (vy[v1] - vy[v0]) * (vx[v2] - vx[v0]);
          var shade = clamp(divTrunc(-crossV * 31, normDiv), 1, 31);
          drawList.push({
            x0: px[v0], x1: px[v1], x2: px[v2], x3: px[v3],
            y0: py[v0], y1: py[v1], y2: py[v2], y3: py[v3],
            z: (pz[v0] + pz[v1] + pz[v2] + pz[v3]) >> 2,
            col: this.lampPal[shade],
          });
        }
      }
      for (var i = 1; i < drawList.length; i++) {
        var key = drawList[i];
        var j = i;
        while (j > 0 && drawList[j - 1].z < key.z) {
          drawList[j] = drawList[j - 1];
          j--;
        }
        drawList[j] = key;
      }
      for (var i = 0; i < drawList.length; i++) {
        var q = drawList[i];
        this._drawFlatTriBuf(wCanvas, loW, SRC_H, q.x0, q.y0, q.x1, q.y1, q.x2, q.y2, q.col);
        this._drawFlatTriBuf(wCanvas, loW, SRC_H, q.x0, q.y0, q.x2, q.y2, q.x3, q.y3, q.col);
      }
      if (!hires) {
        outFb.set(wCanvas);
      } else {
        for (var i = 0, d = 0; i < loW * SRC_H; i++, d += 2) {
          var pxCol = wCanvas[i];
          outFb[d] = pxCol;
          outFb[d + 1] = pxCol;
        }
      }
    };
  Part11Morph.prototype.renderRoomMesh = function (sc, isMeshB) {
      var data = this.data11a;
      var voff = isMeshB ? sc.meshBV : sc.meshAV;
      var foff = isMeshB ? sc.meshBF : sc.meshAF;
      var focal = sc.focal;
      var tx = isMeshB ? 0 : sc.extraDx;
      var ty = isMeshB ? 0 : sc.extraDy;
      var tz = isMeshB ? 0 : sc.extraDz;
      var nvRaw = (readU32BE(data, voff) | 0) + 1;
      var nv = nvRaw > MAX_ROOM_VERTS ? MAX_ROOM_VERTS : nvRaw;
      var nfRaw = (readU32BE(data, foff) | 0) + 1;
      var nqRaw = nfRaw >> 1;
      var nq = nqRaw > MAX_ROOM_QUADS ? MAX_ROOM_QUADS : nqRaw;
      var sx = this.rmSx;
      var sy = this.rmSy;
      var rxArr = this.rmRx;
      var ryArr = this.rmRy;
      var rzArr = this.rmRz;
      var m = this.camMat;
      var cxScr = 165 + sc.dxOff;
      var cyScr = 128 + sc.dyOff;
      for (var i = 0; i < nv; i++) {
        var offV = voff + 4 + i * 6;
        var x0 = ((readI16BE(data, offV) * 0x164) >> 8) + tx;
        var y0 = ((readI16BE(data, offV + 2) * 0x164) >> 8) + 0x46 + ty;
        var z0 = ((readI16BE(data, offV + 4) * 0x164) >> 8) + tz;
        var xr = (x0 * m[0] + y0 * m[1] + z0 * m[2]) >> 8;
        var yr = (x0 * m[3] + y0 * m[4] + z0 * m[5]) >> 8;
        var zr = (x0 * m[6] + y0 * m[7] + z0 * m[8]) >> 8;
        rxArr[i] = xr;
        ryArr[i] = yr;
        rzArr[i] = zr;
        var denom = Math.max(64, zr + 0x5DC);
        sx[i] = cxScr + divTrunc(xr * focal, denom);
        sy[i] = cyScr + divTrunc(yr * focal, denom);
      }
      var q0Arr = this.rmQ0;
      var q1Arr = this.rmQ1;
      var q2Arr = this.rmQ2;
      var q3Arr = this.rmQ3;
      var qzArr = this.rmQz;
      var qChk = this.rmQChk;
      var order = this.rmOrder;
      for (var qi = 0; qi < nq; qi++) {
        var offF = foff + 4 + qi * 8;
        var q0 = readU16BE(data, offF);
        var q1 = readU16BE(data, offF + 2);
        var q2 = readU16BE(data, offF + 4);
        var q3 = readU16BE(data, offF + 6);
        q0Arr[qi] = q0;
        q1Arr[qi] = q1;
        q2Arr[qi] = q2;
        q3Arr[qi] = q3;
        qzArr[qi] = (rzArr[q0] + rzArr[q1] + rzArr[q2] + rzArr[q3]) >> 2;
        qChk[qi] = (qi & 1) !== 0 ? 4 : 0;
        order[qi] = qi;
      }
      for (var i = 1; i < nq; i++) {
        var ki = order[i];
        var kz = qzArr[ki];
        var j = i;
        while (j > 0 && qzArr[order[j - 1]] < kz) {
          order[j] = order[j - 1];
          j--;
        }
        order[j] = ki;
      }
      var vc = this.rmVc;
      for (var oi = 0; oi < nq; oi++) {
        var qi = order[oi];
        var v0 = q0Arr[qi], v1 = q1Arr[qi], v2 = q2Arr[qi], v3 = q3Arr[qi];
        var dx1 = rxArr[v1] - rxArr[v0];
        var dy1 = ryArr[v1] - ryArr[v0];
        var dx2 = rxArr[v3] - rxArr[v0];
        var dy2 = ryArr[v3] - ryArr[v0];
        var areaAbs = Math.abs(dx1 * dy2 - dy1 * dx2);
        var baseShade = divTrunc(areaAbs * 15, 4450) + 12 + qChk[qi];
        var r2 = (rxArr[v0] * rxArr[v0] + ryArr[v0] * ryArr[v0] + rzArr[v0] * rzArr[v0]) >> 14;
        vc[0] = clamp((baseShade * (r2 < 32 ? 32 - r2 : 0)) >> 5, 1, 31);
        r2 = (rxArr[v1] * rxArr[v1] + ryArr[v1] * ryArr[v1] + rzArr[v1] * rzArr[v1]) >> 14;
        vc[1] = clamp((baseShade * (r2 < 32 ? 32 - r2 : 0)) >> 5, 1, 31);
        r2 = (rxArr[v2] * rxArr[v2] + ryArr[v2] * ryArr[v2] + rzArr[v2] * rzArr[v2]) >> 14;
        vc[2] = clamp((baseShade * (r2 < 32 ? 32 - r2 : 0)) >> 5, 1, 31);
        r2 = (rxArr[v3] * rxArr[v3] + ryArr[v3] * ryArr[v3] + rzArr[v3] * rzArr[v3]) >> 14;
        vc[3] = clamp((baseShade * (r2 < 32 ? 32 - r2 : 0)) >> 5, 1, 31);
        this.drawRoomTri(v0, vc[0], v1, vc[1], v2, vc[2]);
        this.drawRoomTri(v0, vc[0], v2, vc[2], v3, vc[3]);
      }
    };
  Part11Morph.prototype.getNode = function (byteOff) {
      var wi = byteOff >>> 1;
      return [this.nodes[wi], this.nodes[wi + 1], this.nodes[wi + 2]];
    };
  Part11Morph.prototype.setNode = function (byteOff, v0, v1, v2) {
      var wi = byteOff >>> 1;
      this.nodes[wi] = v0;
      this.nodes[wi + 1] = v1;
      this.nodes[wi + 2] = v2;
    };
  Part11Morph.prototype.stepLampRig = function () {
      var data = this.data11a;
      for (var k = 0; k < 14; k++) {
        var ptr = this.rigPtrs[k];
        var op = this.rigOps[k];
        if (op === 0) {
          var cur = ptr;
          while (true) {
            if (readU16BE(data, cur) === 0x8888) {
              this.sceneDone = true;
              break;
            }
            var dur = readU16BE(data, cur + 2);
            if (this.splineFrames[k] >= dur) {
              cur += 0x1E;
              this.rigPtrs[k] = cur;
              this.splineFrames[k] = 0;
              continue;
            }
            var fr = this.splineFrames[k];
            this.splineFrames[k] = fr + 1;
            var tIdx = Math.min(255, Math.trunc((fr * 256) / Math.max(1, dur)));
            var bOff = 0x8A5A + tIdx * 8;
            var w0 = readI16BE(data, bOff);
            var w1 = readI16BE(data, bOff + 2);
            var w2 = readI16BE(data, bOff + 4);
            var w3 = readI16BE(data, bOff + 6);
            var p0x = readI16BE(data, cur + 6),  p0y = readI16BE(data, cur + 8),  p0z = readI16BE(data, cur + 10);
            var t0x = readI16BE(data, cur + 12), t0y = readI16BE(data, cur + 14), t0z = readI16BE(data, cur + 16);
            var t1x = readI16BE(data, cur + 18), t1y = readI16BE(data, cur + 20), t1z = readI16BE(data, cur + 22);
            var p1x = readI16BE(data, cur + 24), p1y = readI16BE(data, cur + 26), p1z = readI16BE(data, cur + 28);
            var c1x = p0x + t0x, c1y = p0y + t0y, c1z = p0z + t0z;
            var c2x = p1x - t1x, c2y = p1y - t1y, c2z = p1z - t1z;
            var ox = (p0x * w0 + c1x * w1 + c2x * w2 + p1x * w3) >> 15;
            var oy = (p0y * w0 + c1y * w1 + c2y * w2 + p1y * w3) >> 15;
            var oz = (p0z * w0 + c1z * w1 + c2z * w2 + p1z * w3) >> 15;
            this.setNode(readU16BE(data, cur + 4), ox, oy, oz);
            break;
          }
        } else if (op === 1) {
          var off0 = readU16BE(data, ptr);
          var off1 = readU16BE(data, ptr + 2);
          var l2Sq = readI16BE(data, ptr + 4);
          var l1Sq = readI16BE(data, ptr + 6);
          var dst = readU16BE(data, ptr + 8);
          var p0 = this.getNode(off0);
          var p1 = this.getNode(off1);
          var dx = p1[0] - p0[0];
          var dy = p1[1] - p0[1];
          var d2 = Math.max(1, dx * dx + dy * dy);
          var d5 = l1Sq - l2Sq + d2;
          var twoD2 = d2 * 2;
          var mx = p0[0] + Math.trunc((dx * d5) / twoD2);
          var my = p0[1] + Math.trunc((dy * d5) / twoD2);
          var dist = Math.max(1, isqrt(d2));
          var h2 = Math.max(0, l1Sq - Math.trunc((d5 * d5) / (twoD2 * 2)));
          var h = isqrt(h2);
          var ex = mx + Math.trunc((dy * h) / dist);
          var ey = my + Math.trunc((-dx * h) / dist);
          this.setNode(dst, ex, ey, p0[2]);
        } else if (op === 2) {
          var origOff = readU16BE(data, ptr);
          var vOff = readU16BE(data, ptr + 2);
          var vCnt = readU16BE(data, ptr + 4) + 1;
          var uOff = readU16BE(data, ptr + 6);
          var uRef = readI16BE(data, ptr + 8);
          var v1Off = readU16BE(data, ptr + 10);
          var v1Ref = readI16BE(data, ptr + 12);
          var u = this.getNode(uOff);
          if (uRef >= 0) {
            var r = this.getNode(uRef);
            u = [u[0] - r[0], u[1] - r[1], u[2] - r[2]];
          }
          var v1 = this.getNode(v1Off);
          if (v1Ref >= 0) {
            var r = this.getNode(v1Ref);
            v1 = [v1[0] - r[0], v1[1] - r[1], v1[2] - r[2]];
          }
          var uLen = Math.max(1, isqrt(u[0] * u[0] + u[1] * u[1] + u[2] * u[2]));
          u = [divTrunc(u[0] * 128, uLen), divTrunc(u[1] * 128, uLen), divTrunc(u[2] * 128, uLen)];
          this.setNode(uOff, u[0], u[1], u[2]);
          var w = [
            u[1] * v1[2] - u[2] * v1[1],
            u[2] * v1[0] - u[0] * v1[2],
            u[0] * v1[1] - u[1] * v1[0],
          ];
          var wLen = Math.max(1, isqrt(w[0] * w[0] + w[1] * w[1] + w[2] * w[2]));
          w = [divTrunc(w[0] * 128, wLen), divTrunc(w[1] * 128, wLen), divTrunc(w[2] * 128, wLen)];
          this.setNode(v1Off, w[0], w[1], w[2]);
          var t = [
            (u[1] * w[2] - u[2] * w[1]) >> 7,
            (u[2] * w[0] - u[0] * w[2]) >> 7,
            (u[0] * w[1] - u[1] * w[0]) >> 7,
          ];
          var orig = this.getNode(origOff);
          for (var vi = 0; vi < vCnt; vi++) {
            var bo = vOff + vi * 6;
            var lx = readI16BE(data, 0x302A + bo);
            var ly = readI16BE(data, 0x302A + bo + 2);
            var lz = readI16BE(data, 0x302A + bo + 4);
            var wx = orig[0] + ((lx * u[0] + ly * w[0] + lz * t[0]) >> 7);
            var wy = orig[1] + ((lx * u[1] + ly * w[1] + lz * t[1]) >> 7);
            var wz = orig[2] + ((lx * u[2] + ly * w[2] + lz * t[2]) >> 7);
            this.setNode(bo, wx, wy, wz);
          }
        } else if (op === 3) {
          var p = ptr;
          while (readU16BE(data, p) !== 0x8888) {
            var src = readU16BE(data, p);
            var dstRaw = readU16BE(data, p + 2);
            var dst = dstRaw === 0xFFFF ? src : dstRaw;
            this.setNode(
              dst,
              readI16BE(data, 0x302A + src),
              readI16BE(data, 0x302A + src + 2),
              readI16BE(data, 0x302A + src + 4)
            );
            p += 4;
          }
        } else if (op === 4) {
          var origOff = readU16BE(data, ptr);
          var uOff = readU16BE(data, ptr + 2);
          var uRef = readI16BE(data, ptr + 4);
          var v1Off = readU16BE(data, ptr + 6);
          var v1Ref = readI16BE(data, ptr + 8);
          var u = this.getNode(uOff);
          if (uRef >= 0) {
            var r = this.getNode(uRef);
            u = [u[0] - r[0], u[1] - r[1], u[2] - r[2]];
          }
          var v1 = this.getNode(v1Off);
          if (v1Ref >= 0) {
            var r = this.getNode(v1Ref);
            v1 = [v1[0] - r[0], v1[1] - r[1], v1[2] - r[2]];
          }
          var uLen = Math.max(1, isqrt(u[0] * u[0] + u[1] * u[1] + u[2] * u[2]));
          u = [divTrunc(u[0] * 128, uLen), divTrunc(u[1] * 128, uLen), divTrunc(u[2] * 128, uLen)];
          var w = [
            u[1] * v1[2] - u[2] * v1[1],
            u[2] * v1[0] - u[0] * v1[2],
            u[0] * v1[1] - u[1] * v1[0],
          ];
          var w2 = w[0] * w[0] + w[1] * w[1] + w[2] * w[2];
          if (w2 === 0) {
            w = this.lastOp4Cross;
            w2 = Math.max(1, w[0] * w[0] + w[1] * w[1] + w[2] * w[2]);
          } else {
            this.lastOp4Cross = w;
          }
          var wLen = Math.max(1, isqrt(w2));
          w = [divTrunc(w[0] * 128, wLen), divTrunc(w[1] * 128, wLen), divTrunc(w[2] * 128, wLen)];
          var t = [
            (u[1] * w[2] - u[2] * w[1]) >> 7,
            (u[2] * w[0] - u[0] * w[2]) >> 7,
            (u[0] * w[1] - u[1] * w[0]) >> 7,
          ];
          var orig = this.getNode(origOff);
          for (var vi = 0; vi < 40; vi++) {
            var bo = 18 + vi * 6;
            var p = this.getNode(bo);
            var dx = p[0] - orig[0];
            var dy = p[1] - orig[1];
            var dz = p[2] - orig[2];
            var wx = orig[0] + ((dx * u[0] + dy * t[0] + dz * w[0]) >> 7);
            var wy = orig[1] + ((dx * u[1] + dy * t[1] + dz * w[1]) >> 7);
            var wz = orig[2] + ((dx * u[2] + dy * t[2] + dz * w[2]) >> 7);
            this.setNode(bo, wx, wy, wz);
          }
        } else if (op === 5) {
          var p = ptr;
          while (readU16BE(data, p) !== 0x8888) {
            var src = readU16BE(data, p);
            var dst = readU16BE(data, p + 2);
            var s = this.getNode(src);
            var d = this.getNode(dst);
            this.setNode(dst, d[0] + s[0], d[1], d[2] + s[2]);
            p += 4;
          }
        }
      }
    };
  Part11Morph.prototype.renderLampOverlay = function () {
      this.canvas.set(this.roomBg);
      var data = this.data11a;
      var sc = SCENES[this.sceneIdx];
      var m = this.camMat;
      var cxScr = 165 + sc.dxOff;
      var cyScr = 128 + sc.dyOff;
      var px = this._lampPx;
      var py = this._lampPy;
      var pz = this._lampPz;
      var vx = this._lampVx;
      var vy = this._lampVy;
      for (var i = 0; i < 40; i++) {
        var p = this.getNode(18 + i * 6);
        var xr = (p[0] * m[0] + p[1] * m[1] + p[2] * m[2]) >> 8;
        var yr = (p[0] * m[3] + p[1] * m[4] + p[2] * m[5]) >> 8;
        var zr = (p[0] * m[6] + p[1] * m[7] + p[2] * m[8]) >> 8;
        vx[i] = xr;
        vy[i] = yr;
        pz[i] = zr;
        var denom = Math.max(64, zr + 0x5DC);
        px[i] = cxScr + divTrunc(xr * sc.focal, denom);
        py[i] = cyScr + divTrunc(yr * sc.focal, denom);
      }
      var drawList = [];
      var foff = 0x3D00;
      var fidx = 0;
      while (drawList.length < 32 && fidx < 32) {
        var grpCnt = readI16BE(data, foff);
        foff += 2;
        if (grpCnt < 0) break;
        for (var fi = 0; fi <= grpCnt && fidx < 32; fi++) {
          var v0 = readU16BE(data, foff + 2);
          var v1 = readU16BE(data, foff + 4);
          var v2 = readU16BE(data, foff + 6);
          var v3 = readU16BE(data, foff + 8);
          var normDiv = this.lampFaceNorm[fidx];
          foff += 16;
          fidx++;
          if (v0 >= 40 || v1 >= 40 || v2 >= 40 || v3 >= 40) continue;
          var crossScr = (px[v1] - px[v0]) * (py[v2] - py[v0]) - (py[v1] - py[v0]) * (px[v2] - px[v0]);
          if (crossScr >= 0) continue;
          var crossV = (vx[v1] - vx[v0]) * (vy[v2] - vy[v0]) - (vy[v1] - vy[v0]) * (vx[v2] - vx[v0]);
          var shade = clamp(divTrunc(-crossV * 31, normDiv), 1, 31);
          drawList.push({
            x0: px[v0], x1: px[v1], x2: px[v2], x3: px[v3],
            y0: py[v0], y1: py[v1], y2: py[v2], y3: py[v3],
            z: (pz[v0] + pz[v1] + pz[v2] + pz[v3]) >> 2,
            col: this.lampPal[shade],
          });
        }
      }
      for (var i = 1; i < drawList.length; i++) {
        var key = drawList[i];
        var j = i;
        while (j > 0 && drawList[j - 1].z < key.z) {
          drawList[j] = drawList[j - 1];
          j--;
        }
        drawList[j] = key;
      }
      for (var i = 0; i < drawList.length; i++) {
        var q = drawList[i];
        this.drawFlatTri(q.x0, q.y0, q.x1, q.y1, q.x2, q.y2, q.col);
        this.drawFlatTri(q.x0, q.y0, q.x2, q.y2, q.x3, q.y3, q.col);
      }
    };
  Part11Morph.prototype.stepVbl = function (syncWord) {
      this.vbl++;
      this.isSpherePhase = syncWord >= 0x1C3C;
      if (!this.isSpherePhase) {
        if (this.allScenesDone) return;
        if (this.sceneBlackVbls > 0) {
          this.sceneBlackVbls--;
          return;
        }
        this.stepLampRig();
        if (this.sceneDone) {
          if (this.sceneIdx + 1 < SCENES.length) {
            this.sceneBlackVbls = this.sceneIdx === 0 ? 45 : 44;
            this.loadScene(this.sceneIdx + 1);
          } else {
            this.allScenesDone = true;
          }
          return;
        }
        this.renderLampOverlay();
      } else {
        this._stepSphereVbl();
        this.sphereVbl++;
      }
    };
  Part11Morph.prototype.drawRoomTri = function (i0, c0, i1, c1, i2, c2) {
      var sx = this.rmSx;
      var sy = this.rmSy;
      var x0 = sx[i0], y0 = sy[i0];
      var x1 = sx[i1], y1 = sy[i1];
      var x2 = sx[i2], y2 = sy[i2];
      var t;
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; t = c0; c0 = c1; c1 = t; }
      if (y1 > y2) { t = x1; x1 = x2; x2 = t; t = y1; y1 = y2; y2 = t; t = c1; c1 = c2; c2 = t; }
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; t = c0; c0 = c1; c1 = t; }
      if (y0 === y2) return;
      var dst = this.roomBg;
      var yStart = y0 > 0 ? y0 : 0;
      var yEnd = y2 < SRC_H - 1 ? y2 : SRC_H - 1;
      var dy02 = y2 - y0;
      var dy01 = y1 - y0;
      var dy12 = y2 - y1;
      var pal = this.pal11a;
      for (var y = yStart; y <= yEnd; y++) {
        var xa = x0 + divTrunc((x2 - x0) * (y - y0), dy02);
        var ca = c0 + divTrunc((c2 - c0) * (y - y0), dy02);
        var xb, cb;
        if (y < y1 && dy01 > 0) {
          xb = x0 + divTrunc((x1 - x0) * (y - y0), dy01);
          cb = c0 + divTrunc((c1 - c0) * (y - y0), dy01);
        } else if (dy12 > 0) {
          xb = x1 + divTrunc((x2 - x1) * (y - y1), dy12);
          cb = c1 + divTrunc((c2 - c1) * (y - y1), dy12);
        } else {
          xb = x1;
          cb = c1;
        }
        var lx = xa, rx = xb, lc = ca, rc = cb;
        if (lx > rx) { t = lx; lx = rx; rx = t; t = lc; lc = rc; rc = t; }
        if (rx < 0 || lx >= SRC_W) continue;
        var span = rx - lx > 1 ? rx - lx : 1;
        var cx0 = lx > 0 ? lx : 0;
        var cx1 = rx < SRC_W - 1 ? rx : SRC_W - 1;
        var rowBase = y * SRC_W;
        for (var x = cx0; x <= cx1; x++) {
          var ci = clamp(lc + divTrunc((rc - lc) * (x - lx), span), 1, 31);
          dst[rowBase + x] = pal[ci];
        }
      }
    };
  Part11Morph.prototype.drawGouraudTri = function (dst, x0, y0, c0, x1, y1, c1, x2, y2, c2) {
      var t;
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; t = c0; c0 = c1; c1 = t; }
      if (y1 > y2) { t = x1; x1 = x2; x2 = t; t = y1; y1 = y2; y2 = t; t = c1; c1 = c2; c2 = t; }
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; t = c0; c0 = c1; c1 = t; }
      if (y0 === y2) return;
      var yStart = Math.max(0, y0);
      var yEnd = Math.min(SRC_H - 1, y2);
      var dy02 = y2 - y0;
      var dy01 = y1 - y0;
      var dy12 = y2 - y1;
      var pal = this.pal11a;
      for (var y = yStart; y <= yEnd; y++) {
        var xa = x0 + divTrunc((x2 - x0) * (y - y0), dy02);
        var ca = c0 + divTrunc((c2 - c0) * (y - y0), dy02);
        var xb, cb;
        if (y < y1 && dy01 > 0) {
          xb = x0 + divTrunc((x1 - x0) * (y - y0), dy01);
          cb = c0 + divTrunc((c1 - c0) * (y - y0), dy01);
        } else if (dy12 > 0) {
          xb = x1 + divTrunc((x2 - x1) * (y - y1), dy12);
          cb = c1 + divTrunc((c2 - c1) * (y - y1), dy12);
        } else {
          xb = x1;
          cb = c1;
        }
        var lx = xa, rx = xb, lc = ca, rc = cb;
        if (lx > rx) { t = lx; lx = rx; rx = t; t = lc; lc = rc; rc = t; }
        if (rx < 0 || lx >= SRC_W) continue;
        var span = Math.max(1, rx - lx);
        var cx0 = Math.max(0, lx);
        var cx1 = Math.min(SRC_W - 1, rx);
        var rowBase = y * SRC_W;
        for (var x = cx0; x <= cx1; x++) {
          var ci = clamp(lc + divTrunc((rc - lc) * (x - lx), span), 1, 31);
          dst[rowBase + x] = pal[ci];
        }
      }
    };
  Part11Morph.prototype.drawFlatTri = function (x0, y0, x1, y1, x2, y2, col) {
      var t;
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
      if (y1 > y2) { t = x1; x1 = x2; x2 = t; t = y1; y1 = y2; y2 = t; }
      if (y0 > y1) { t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
      if (y0 === y2) return;
      var yStart = Math.max(0, y0);
      var yEnd = Math.min(SRC_H - 1, y2);
      var dy02 = y2 - y0;
      var dy01 = y1 - y0;
      var dy12 = y2 - y1;
      var canvas = this.canvas;
      for (var y = yStart; y <= yEnd; y++) {
        var xa = x0 + divTrunc((x2 - x0) * (y - y0), dy02);
        var xb;
        if (y < y1 && dy01 > 0) {
          xb = x0 + divTrunc((x1 - x0) * (y - y0), dy01);
        } else if (dy12 > 0) {
          xb = x1 + divTrunc((x2 - x1) * (y - y1), dy12);
        } else {
          xb = x1;
        }
        var lx = Math.max(0, Math.min(xa, xb));
        var rx = Math.min(SRC_W - 1, Math.max(xa, xb));
        if (lx <= rx) {
          var rowBase = y * SRC_W;
          canvas.fill(col, rowBase + lx, rowBase + rx + 1);
        }
      }
    };
  Part11Morph.prototype._stepSphereVbl = function () {
      var d5 = this.sphereVbl;
      this.prevColorT = this.lastColorT;
      this.lastColorT = d5 <= 0xE1 ? 0 : (d5 < 0x102 ? (d5 - 0xE1) * 4 : 128);
      var oldD5 = this.lastSphereD5;
      var oldCxOff = this.lastSphereCxOff;
      var oldCyOff = this.lastSphereCyOff;
      var xm = (d5 % 176) - 88;
      var xRaw = Math.abs(xm);
      this.lastSphereCxOff = xRaw * 2 - 32;
      var per = this.sphereYPer;
      var halfPer = per >>> 1;
      var ym = ((d5 + this.sphereYOff) % per) - halfPer;
      var ySq = ym * ym;
      if (ySq === 0) {
        if (d5 >= 0x428) {
          this.sphereYOff = 0;
          this.sphereYPer = 112;
        } else {
          this.sphereYOff = 28;
          this.sphereYPer = 56;
        }
      }
      var cyOffRaw = (ySq >> 2) - 32;
      if (this.sphereDroppedOff) {
        cyOffRaw = 0x102;
      } else {
        if (cyOffRaw === 0xA4) {
          var sp = SPIN_TBL[this.sphereSpinIdx % SPIN_TBL.length];
          this.sphereDu = sp[0];
          this.sphereDv = sp[1];
          this.sphereDroll = sp[2];
          this.sphereSpinIdx++;
        }
        if (cyOffRaw >= 0x102) {
          cyOffRaw = 0x102;
          if (d5 >= 0x428 && this.sphereYPer === 112) {
            this.sphereDroppedOff = true;
          }
        }
      }
      this.lastSphereD5 = d5;
      this.lastSphereCyOff = cyOffRaw - 1;
      if (!this.hasPrevSpherePos) {
        this.prevSphereD5 = this.lastSphereD5;
        this.prevSphereCxOff = this.lastSphereCxOff;
        this.prevSphereCyOff = this.lastSphereCyOff;
        this.hasPrevSpherePos = true;
      } else {
        this.prevSphereD5 = oldD5;
        this.prevSphereCxOff = oldCxOff;
        this.prevSphereCyOff = oldCyOff;
      }
      var rawRoll = this.sphereRoll;
      var rollVbl = rawRoll & 0x7F;
      this.sphereRoll = (this.sphereRoll + this.sphereDroll) | 0;
      var rawU = this.sphereU;
      var rawV = this.sphereV;
      var uIdx = (rawU & 0xFFE) >> 1;
      var vIdx = (rawV & 0xFFE) >> 1;
      this.sphereU = (this.sphereU + this.sphereDu) | 0;
      this.sphereV = (this.sphereV + this.sphereDv) | 0;
      var sUVbl = sinQ8(uIdx);
      var sVVbl = sinQ8(vIdx);
      var efcVbl = 0x52AC + cyOffRaw * 176 + xRaw;
      if (!this.hasPrevLiveSurf) {
        this.prevRawRoll = rawRoll;
        this.curRawRoll = rawRoll;
        this.prevRawU = rawU;
        this.curRawU = rawU;
        this.prevRawV = rawV;
        this.curRawV = rawV;
        this.prevLiveEfc = efcVbl;
        this.curLiveEfc = efcVbl;
        this.hasPrevLiveSurf = true;
      } else {
        this.prevRawRoll = this.curRawRoll;
        this.curRawRoll = rawRoll;
        this.prevRawU = this.curRawU;
        this.curRawU = rawU;
        this.prevRawV = this.curRawV;
        this.curRawV = rawV;
        this.prevLiveEfc = this.curLiveEfc;
        this.curLiveEfc = efcVbl;
      }
      if (d5 === 0) {
        this.pendRoll = rollVbl; this.pendSu = sUVbl; this.pendSv = sVVbl; this.pendEfc = efcVbl;
        this.dispRoll = rollVbl; this.dispSu = sUVbl; this.dispSv = sVVbl; this.dispEfc = efcVbl;
      } else if ((d5 & 1) === 1) {
        this.dispRoll = this.pendRoll; this.dispSu = this.pendSu; this.dispSv = this.pendSv; this.dispEfc = this.pendEfc;
        this.pendRoll = rollVbl; this.pendSu = sUVbl; this.pendSv = sVVbl; this.pendEfc = efcVbl;
      }
    };
  Part11Morph.prototype._ensureSpherePalette = function (colorT, needBg43) {
      var banks = this.banks;
      if (colorT !== this.cachedColorT) {
        var bgLive = this.bgLive;
        for (var i = 0; i < 4; i++) {
          bgLive[i] = lerpAbgr(BLACK_ABGR, this.bg11bPal[i], colorT);
        }
        for (var bank = 0; bank < 8; bank++) {
          var bright = bank === 0 ? 0 : (128 - (7 - bank) * 18);
          var bOff = bank * 32;
          for (var c = 0; c < 32; c++) {
            var base = lerpAbgr(this.pal11bSilver[c], this.pal11bColor[c], colorT);
            var r = (abgrR(base) * bright) >>> 7;
            var g = (abgrG(base) * bright) >>> 7;
            var b = (abgrB(base) * bright) >>> 7;
            banks[bOff + c] = packAbgr(r, g, b);
          }
        }
        this.cachedColorT = colorT;
      }
      if (needBg43 && colorT !== this.cachedBg43ColorT) {
        var bgLive = this.bgLive;
        var bgCache = this.bg11bCache;
        var bg11b = this.bg11b;
        for (var sy = 0; sy < SRC_H; sy++) {
          var srcY = sy + 1 < SRC_H ? sy + 1 : SRC_H - 1;
          var dstBase = sy * SRC_W;
          var srcBase = srcY * SRC_W;
          for (var sx = 0; sx < SRC_W; sx++) {
            bgCache[dstBase + sx] = bgLive[bg11b[srcBase + sx] & 3];
          }
        }
        this.cachedBg43ColorT = colorT;
      }
    };
  Part11Morph.prototype._ensureSphereSurface = function () {
      var rollCur = this.dispRoll;
      var sU = this.dispSu;
      var sV = this.dispSv;
      var efc = this.dispEfc;
      if (rollCur === this.cachedDispRoll && sU === this.cachedDispSu &&
          sV === this.cachedDispSv && efc === this.cachedDispEfc) {
        return;
      }
      this.cachedDispRoll = rollCur;
      this.cachedDispSu = sU;
      this.cachedDispSv = sV;
      this.cachedDispEfc = efc;
      var sphIdxCache = this.sphIdxCache;
      var sphMinX = this.sphMinX;
      var sphMaxX = this.sphMaxX;
      var flip180 = (rollCur & 64) === 0;
      var rot90 = (rollCur & 63) < 32;
      var angIdx = (rollCur & 31) * 16;
      var sinA = sinQ8(angIdx);
      var cosA = cosQ8(angIdx);
      var baseTex = rot90 ? 0 : 64 * 128;
      var d2Off = rot90
        ? ((64 - sV) & 127) + (sU << 7)
        : ((64 + sU) & 127) + (sV << 7);
      var texSrc = rot90 ? this.tex90 : this.tex11b;
      var sph11b = this.sph11b;
      var sphU16 = this.sphU16;
      var sphV16 = this.sphV16;
      var envPairs = this.envPairs;
      var envLen = envPairs.length;
      for (var sy = 0; sy < 208; sy++) {
        var xMin = sphMinX[sy];
        var xMax = sphMaxX[sy];
        if (xMin > xMax) continue;
        var srow = sy * 256;
        var cRow = sy * 208;
        var topHalf = sy < 104;
        var byTop = topHalf ? (sy >> 1) : (103 - (sy >> 1));
        var uvRow = byTop * 104;
        var useNeg = (!topHalf) !== flip180;
        for (var sx = xMin; sx <= xMax; sx++) {
          var shade = sph11b[srow + sx] & 7;
          if (shade === 0) {
            sphIdxCache[cRow + sx] = 0;
            continue;
          }
          var bxTop = topHalf ? (sx >> 1) : (103 - (sx >> 1));
          var uvU = sphU16[uvRow + bxTop];
          var tv = 0;
          var eb = 0;
          if (uvU !== -32768) {
            var uvV = sphV16[uvRow + bxTop];
            var uRot = (uvU * cosA - uvV * sinA) >> 16;
            var vRot = (uvU * sinA + uvV * cosA) >> 16;
            var uvLin = (vRot << 7) + uRot;
            var tidxI = useNeg
              ? baseTex + d2Off - 129 - uvLin
              : baseTex + d2Off + uvLin;
            tv = texSrc[tidxI & 16383] & 15;
            var eoff = (uvV >> 8) * 176 + (uvU >> 9);
            var eidx = topHalf ? (efc + eoff) : (efc - 177 - eoff);
            if (eidx >= 0 && eidx < envLen) {
              eb = (envPairs[eidx] >>> (1 - (sx & 1))) & 1;
            }
          }
          sphIdxCache[cRow + sx] = (shade << 5) | tv | (eb << 4);
        }
      }
      this._sphSurfGen = (this._sphSurfGen + 1) | 0;
    };
  Part11Morph.prototype.getSphereBgStateKey = function () {
      return ((this.lastColorT & 0xFF) << 12) | (this.wideLoW | 0);
    };
  Part11Morph.prototype._renderLiveSpherePixels = function (rollF, uF, vF, efc, banks) {
      var rMod = ((rollF % 128) + 128) % 128;
      var flip180 = rMod < 64;
      var rot90 = (rMod % 64) < 32;
      var angRad = ((rMod % 32) * Math.PI) / 64;
      var sinA = Math.round(Math.sin(angRad) * 256);
      var cosA = Math.round(Math.cos(angRad) * 256);
      var sU = Math.round(Math.sin((uF * Math.PI) / 2048) * 256);
      var sV = Math.round(Math.sin((vF * Math.PI) / 2048) * 256);
      var baseTex = rot90 ? 0 : 64 * 128;
      var d2Off = rot90
        ? ((64 - sV) & 127) + (sU << 7)
        : ((64 + sU) & 127) + (sV << 7);
      var texSrc = rot90 ? this.tex90 : this.tex11b;
      var sph11b = this.sph11b;
      var sphU16 = this.sphU16;
      var sphV16 = this.sphV16;
      var envPairs = this.envPairs;
      var envLen = envPairs.length;
      var sphMinX = this.sphMinX;
      var sphMaxX = this.sphMaxX;
      var out = this.sphSpritePixels;
      for (var sy = 0; sy < 208; sy++) {
        var xMin = sphMinX[sy];
        var xMax = sphMaxX[sy];
        if (xMin > xMax) continue;
        var srow = sy * 256;
        var cRow = sy * 208;
        var topHalf = sy < 104;
        var byTop = topHalf ? (sy >> 1) : (103 - (sy >> 1));
        var uvRow = byTop * 104;
        var useNeg = (!topHalf) !== flip180;
        for (var sx = xMin; sx <= xMax; sx++) {
          var shade = sph11b[srow + sx] & 7;
          if (shade === 0) {
            out[cRow + sx] = 0;
            continue;
          }
          var bxTop = topHalf ? (sx >> 1) : (103 - (sx >> 1));
          var uvU = sphU16[uvRow + bxTop];
          var tv = 0;
          var eb = 0;
          if (uvU !== -32768) {
            var uvV = sphV16[uvRow + bxTop];
            var uRot = (uvU * cosA - uvV * sinA) >> 16;
            var vRot = (uvU * sinA + uvV * cosA) >> 16;
            var uvLin = (vRot << 7) + uRot;
            var tidxI = useNeg
              ? baseTex + d2Off - 129 - uvLin
              : baseTex + d2Off + uvLin;
            tv = texSrc[tidxI & 16383] & 15;
            var eoff = (uvV >> 8) * 176 + (uvU >> 9);
            var eidx = topHalf ? (efc + eoff) : (efc - 177 - eoff);
            if (eidx >= 0 && eidx < envLen) {
              eb = (envPairs[eidx] >>> (1 - (sx & 1))) & 1;
            }
          }
          out[cRow + sx] = banks[(shade << 5) | tv | (eb << 4)];
        }
      }
    };
  Part11Morph.prototype.getSphereSprite = function (alpha) { if (alpha === undefined) alpha = 0;
      if (!this.isSpherePhase) return null;
      if (this.sphereDroppedOff && this.lastSphereCyOff >= 256 && (!this.hasPrevSpherePos || this.prevSphereCyOff >= 256)) {
        return null;
      }
      var a = (alpha > 0 && alpha < 1 && this.hasPrevSpherePos) ? alpha : 0;
      if (a > 0 && this.hasPrevLiveSurf) {
        var colorTF = Math.round(this.prevColorT + (this.lastColorT - this.prevColorT) * a);
        var banks = this.liveBanks;
        if (colorTF !== this._sphLiveColorT) {
          this._sphLiveColorT = colorTF;
          for (var bank = 0; bank < 8; bank++) {
            var bright = bank === 0 ? 0 : (128 - (7 - bank) * 18);
            var bOff = bank * 32;
            for (var c = 0; c < 32; c++) {
              var base = lerpAbgr(this.pal11bSilver[c], this.pal11bColor[c], colorTF);
              var r = (abgrR(base) * bright) >>> 7;
              var g = (abgrG(base) * bright) >>> 7;
              var b = (abgrB(base) * bright) >>> 7;
              banks[bOff + c] = packAbgr(r, g, b);
            }
          }
        }
        var rollF = this.prevRawRoll + (this.curRawRoll - this.prevRawRoll) * a;
        var uF = this.prevRawU + (this.curRawU - this.prevRawU) * a;
        var vF = this.prevRawV + (this.curRawV - this.prevRawV) * a;
        this._renderLiveSpherePixels(rollF, uF, vF, this.curLiveEfc, banks);
        this._sphUploadKey = (this._sphUploadKey + 1) | 0;
      } else if (this.hasPrevLiveSurf) {
        this._ensureSpherePalette(this.lastColorT, false);
        this._renderLiveSpherePixels(this.curRawRoll, this.curRawU, this.curRawV, this.curLiveEfc, this.banks);
        this._sphUploadKey = (this._sphUploadKey + 1) | 0;
      } else {
        this._ensureSpherePalette(this.lastColorT, false);
        this._ensureSphereSurface();
        if (this._sphSpriteSurfGen !== this._sphSurfGen || this._sphSpriteColorT !== this.lastColorT) {
          var sphMinX = this.sphMinX;
          var sphMaxX = this.sphMaxX;
          var sphIdxCache = this.sphIdxCache;
          var banks = this.banks;
          var out = this.sphSpritePixels;
          for (var sy = 0; sy < 208; sy++) {
            var x0 = sphMinX[sy];
            var x1 = sphMaxX[sy];
            if (x0 > x1) continue;
            var cRow = sy * 208;
            for (var sx = x0; sx <= x1; sx++) {
              var idx = sphIdxCache[cRow + sx];
              out[cRow + sx] = idx !== 0 ? banks[idx] : 0;
            }
          }
          this._sphSpriteSurfGen = this._sphSurfGen;
          this._sphSpriteColorT = this.lastColorT;
          this._sphUploadKey = (this._sphUploadKey + 1) | 0;
        }
      }
      var isWide = this.wideLoW > SRC_W;
      var loW = isWide ? this.wideLoW : SRC_W;
      var cx = this.lastSphereCxOff;
      if (isWide) {
        var halfSpan = (loW - 144) >>> 1;
        var curCxW = Math.abs((this.lastSphereD5 % (halfSpan * 2)) - halfSpan) * 2 - 32;
        cx = curCxW;
        if (a > 0) {
          var prevCxW = Math.abs((this.prevSphereD5 % (halfSpan * 2)) - halfSpan) * 2 - 32;
          cx = prevCxW + (curCxW - prevCxW) * a;
        }
      } else if (a > 0) {
        cx = this.prevSphereCxOff + (this.lastSphereCxOff - this.prevSphereCxOff) * a;
      }
      var cy = a > 0
        ? this.prevSphereCyOff + (this.lastSphereCyOff - this.prevSphereCyOff) * a
        : this.lastSphereCyOff;
      var spr = this._sphSprObj;
      spr.key = this._sphUploadKey;
      spr.x = cx;
      spr.y = cy;
      spr.loW = loW;
      return spr;
    };
  Part11Morph.prototype._stampSphereToBuf = function (dst, dstW, cxOff, cyOff) {
      var syStart = cyOff < 0 ? -cyOff : 0;
      var syEnd = cyOff + 208 > SRC_H ? SRC_H - cyOff : 208;
      var sphMinX = this.sphMinX;
      var sphMaxX = this.sphMaxX;
      var sphIdxCache = this.sphIdxCache;
      var banks = this.banks;
      for (var sy = syStart; sy < syEnd; sy++) {
        var x0 = sphMinX[sy];
        var x1 = sphMaxX[sy];
        if (x0 > x1) continue;
        if (x0 + cxOff < 0) x0 = -cxOff;
        if (x1 + cxOff >= dstW) x1 = dstW - 1 - cxOff;
        if (x0 > x1) continue;
        var dstBase = (sy + cyOff) * dstW + cxOff;
        var cRow = sy * 208;
        for (var sx = x0; sx <= x1; sx++) {
          var idx = sphIdxCache[cRow + sx];
          if (idx !== 0) dst[dstBase + sx] = banks[idx];
        }
      }
    };
  Part11Morph.prototype.warmup = function (loW, padLo, scratchFb) {
      var isWide = loW > SRC_W;
      var dstW = isWide ? loW : SRC_W;
      if (isWide) {
        this._ensureWideRoomBg(loW, padLo);
        if (this.wideBufW !== loW || !this.wideCanvas) {
          this.wideBufW = loW;
          this.wideBg11b = getWideBg(this.bg11b, 'part11b', loW);
          this.wideBg11bCache = new Uint32Array(loW * SRC_H);
          this.wideCanvas = new Uint32Array(loW * SRC_H);
          this.cachedWideColorT = -1;
        }
      }
      this._ensureSpherePalette(0.5, !isWide);
      this.dispRoll = 0;
      this._ensureSphereSurface();
      this.dispRoll = 32;
      this._ensureSphereSurface();
      if (scratchFb && scratchFb.length >= dstW * SRC_H) {
        this.isSpherePhase = false;
        this.render(scratchFb, dstW, SRC_H, 0.5);
        this.isSpherePhase = true;
        this.render(scratchFb, dstW, SRC_H, 0.5);
        this.getSphereSprite(0.5);
      }
      this.reset();
    };
  Part11Morph.prototype.render = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      var canvas = this.canvas;
      if (!this.isSpherePhase) {
        if (this.allScenesDone || this.sceneBlackVbls > 0) {
          outFb.fill(BLACK_ABGR, 0, width * height);
          return;
        }
        var wtLamp = resolveWideTarget(width, height, this.wideLoW);
        if (wtLamp) {
          this._renderWideLamp(outFb, width, wtLamp.loW, wtLamp.padLo, wtLamp.hires);
          return;
        }
        if (width === SRC_W && height === SRC_H) {
          outFb.fill(BLACK_ABGR, 0, 32 * SRC_W);
          outFb.set(canvas.subarray(0, 192 * SRC_W), 32 * SRC_W);
          outFb.fill(BLACK_ABGR, 224 * SRC_W, SRC_H * SRC_W);
          return;
        }
        for (var dy = 0; dy < height; dy++) {
          var sy = ((dy * SRC_H) / height) | 0;
          var dstBase = dy * width;
          if (sy < 32 || sy >= 224) {
            outFb.fill(BLACK_ABGR, dstBase, dstBase + width);
            continue;
          }
          var srcBase = (sy - 32) * SRC_W;
          for (var dx = 0; dx < width; dx++) {
            var sx = ((dx * SRC_W) / width) | 0;
            outFb[dstBase + dx] = canvas[srcBase + sx];
          }
        }
        return;
      }
      var wt = resolveWideTarget(width, height, this.wideLoW);
      this._ensureSpherePalette(this.lastColorT, !wt);
      this._ensureSphereSurface();
      if (wt) {
        var loW = wt.loW;
        if (this.wideBufW !== loW || !this.wideCanvas) {
          this.wideBufW = loW;
          this.wideBg11b = getWideBg(this.bg11b, 'part11b', loW);
          this.wideBg11bCache = new Uint32Array(loW * SRC_H);
          this.wideCanvas = new Uint32Array(loW * SRC_H);
          this.cachedWideColorT = -1;
        }
        if (this.lastColorT !== this.cachedWideColorT) {
          var bgLive = this.bgLive;
          var wCache = this.wideBg11bCache;
          var wBg = this.wideBg11b;
          for (var sy = 0; sy < SRC_H; sy++) {
            var srcY = sy + 1 < SRC_H ? sy + 1 : SRC_H - 1;
            var dstBase = sy * loW;
            var srcBase = srcY * loW;
            for (var sx = 0; sx < loW; sx++) {
              wCache[dstBase + sx] = bgLive[wBg[srcBase + sx] & 3];
            }
          }
          this.cachedWideColorT = this.lastColorT;
        }
        var halfSpan = (loW - 144) >>> 1;
        var a = (alpha > 0 && alpha < 1 && this.hasPrevSpherePos) ? alpha : 0;
        var curCxW = Math.abs((this.lastSphereD5 % (halfSpan * 2)) - halfSpan) * 2 - 32;
        var cxOffW = curCxW;
        var cyOff = this.lastSphereCyOff;
        if (a > 0) {
          var prevCxW = Math.abs((this.prevSphereD5 % (halfSpan * 2)) - halfSpan) * 2 - 32;
          cxOffW = Math.round(prevCxW + (curCxW - prevCxW) * a);
          cyOff = Math.round(this.prevSphereCyOff + (this.lastSphereCyOff - this.prevSphereCyOff) * a);
        }
        if (!wt.hires) {
          outFb.set(this.wideBg11bCache);
          if (!this.suppressSphereSprite) {
            this._stampSphereToBuf(outFb, loW, cxOffW, cyOff);
          }
        } else {
          var wCanvas = this.wideCanvas;
          wCanvas.set(this.wideBg11bCache);
          if (!this.suppressSphereSprite) {
            this._stampSphereToBuf(wCanvas, loW, cxOffW, cyOff);
          }
          for (var i = 0, d = 0; i < loW * SRC_H; i++, d += 2) {
            var px = wCanvas[i];
            outFb[d] = px;
            outFb[d + 1] = px;
          }
        }
        return;
      }
      var a = (alpha > 0 && alpha < 1 && this.hasPrevSpherePos) ? alpha : 0;
      var cxOff43 = a > 0
        ? Math.round(this.prevSphereCxOff + (this.lastSphereCxOff - this.prevSphereCxOff) * a)
        : this.lastSphereCxOff;
      var cyOff43 = a > 0
        ? Math.round(this.prevSphereCyOff + (this.lastSphereCyOff - this.prevSphereCyOff) * a)
        : this.lastSphereCyOff;
      if (width === SRC_W && height === SRC_H) {
        outFb.set(this.bg11bCache);
        if (!this.suppressSphereSprite) {
          this._stampSphereToBuf(outFb, SRC_W, cxOff43, cyOff43);
        }
        return;
      }
      canvas.set(this.bg11bCache);
      if (!this.suppressSphereSprite) {
        this._stampSphereToBuf(canvas, SRC_W, cxOff43, cyOff43);
      }
      if (width === 640 && height === SRC_H) {
        for (var y = 0; y < SRC_H; y++) {
          var srcBase = y * SRC_W;
          var dstBase = y * 640;
          for (var sx = 0; sx < SRC_W; sx++) {
            var c = canvas[srcBase + sx];
            outFb[dstBase + sx * 2] = c;
            outFb[dstBase + sx * 2 + 1] = c;
          }
        }
        return;
      }
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * SRC_H) / height) | 0;
        var srcBase = sy * SRC_W;
        var dstBase = dy * width;
        for (var dx = 0; dx < width; dx++) {
          var sx = ((dx * SRC_W) / width) | 0;
          outFb[dstBase + dx] = canvas[srcBase + sx];
        }
      }
    };
    return { Part11Morph: Part11Morph };
  })();
  var Part11Morph = __mod13.Part11Morph;
  var __mod14 = (function () {
  var GRID_W = 128;
  var GRID_H = 86;
  var PACK_MASK = 0x0F0F00F0 >>> 0;
  var CENTER_MIRROR_MARKER = 0xFF;
  var PHASE_SEQ = [5, 2, 7, 0, 4, 8, 3, 1, 6, 9];
  var SEED_A4 = 0x1029FEFF >>> 0;
  var SEED_A5 = 0xE803FE23 >>> 0;
  var SEED_A6 = 0x03021731 >>> 0;
  var BLACK_ABGR = packAbgr(0, 0, 0);
  var SPR_COL1 = packAbgr(0xEE, 0xEE, 0xEE);
  var SPR_COL2 = packAbgr(0x88, 0x88, 0x88);
  var SPR_PAL12 = new Uint32Array([0, SPR_COL1, SPR_COL2, BLACK_ABGR]);
  var RGB12_TO_ABGR = new Uint32Array(4096);
  for (var c12 = 0; c12 < 4096; c12++) {
    var r4 = (c12 >>> 8) & 0xF;
    var g4 = (c12 >>> 4) & 0xF;
    var b4 = c12 & 0xF;
    RGB12_TO_ABGR[c12] = packAbgr(r4 * 0x11, g4 * 0x11, b4 * 0x11);
  }
  function rgb24ToRgb12(rgb24) {
    var r = (rgb24 >>> 20) & 0xF;
    var g = (rgb24 >>> 12) & 0xF;
    var b = (rgb24 >>> 4) & 0xF;
    return (r << 8) | (g << 4) | b;
  }
  function interpMask(c1, c2, t) {
    var r1 = c1 & 0x0F00;
    var r2 = c2 & 0x0F00;
    var r = ((((r2 - r1) * t) >> 7) + r1) & 0x0F00;
    var b1 = c1 & 0x000F;
    var b2 = c2 & 0x000F;
    var b = ((((b2 - b1) * t) >> 7) + b1) & 0x000F;
    var g1 = c1 & 0x00F0;
    var g2 = c2 & 0x00F0;
    var g = ((((g2 - g1) * t) >> 7) + g1) & 0x00F0;
    var packedCol = (((r | b) << 16) | g) >>> 0;
    return (packedCol >>> 3) >>> 0;
  }
  function spriteXPos(vbl) {
    var absDt = Math.abs(vbl - 0x36B);
    if (absDt >= 0x307) return null; // hidden before VBL 101 and after VBL 1649
    if (absDt < 0x2A3) return 32; // resting at `d1 = $0240 -> (576 >> 1) - 256 = 32`
    var u = absDt - 0x2A3;
    var d1 = 0x240 - ((u * u) >> 3);
    if (d1 < 0) return null;
    var hx = (d1 >> 1) - 256;
    if (hx <= -128) return null;
    return hx;
  }
  function spriteXPosInterp(vbl, alpha) {
    var cur = spriteXPos(vbl);
    if (cur === null || !(alpha > 0 && alpha < 1) || vbl <= 0) return cur;
    var prev = spriteXPos(vbl - 1);
    if (prev === null || prev === cur) return cur;
    return Math.round(prev + (cur - prev) * alpha);
  }
  function Part12Plasma(assets) {
      var rampsRaw = assets['part12_ramps.bin'];
      this.sprRaw = assets['part12_sprites.bin'];
      this.suppressSprite = false;
      this.rampA = new Uint16Array(15);
      this.rampB = new Uint16Array(15);
      for (var i = 0; i < 15; i++) {
        this.rampA[i] = rgb24ToRgb12(readU32LE(rampsRaw, (1 + i) * 4));
        this.rampB[i] = rgb24ToRgb12(readU32LE(rampsRaw, (17 + i) * 4));
      }
      this.colors = new Uint16Array(GRID_H * GRID_W);
      this.botRows = new Uint8Array(43);
      this.colIds = new Uint8Array(64);
      this.newBot = new Uint8Array(43);
      this.newCols = new Uint8Array(64);
      this.xSlot = new Uint8Array(320);
      this.rowOrder = new Uint8Array(GRID_H);
      this.rowAbgr = new Uint32Array(320);
      this.vTriples = [];
      for (var vi = 0; vi < 4; vi++) this.vTriples.push({ srcA: 0, dst: 0, srcB: 0 });
      this.hTriples = [];
      for (var hi = 0; hi < 6; hi++) this.hTriples.push({ left: 0, dst: 0, right: 0 });
      this.wideEnabled = false;
      this.wideLoW = 0;
      this.wBufLoW = 0;
      this.wHalfCols = 0;
      this.wGridW = 0;
      this.wHSubs = 0;
      this.wColors = null;
      this.wBotRows = null;
      this.wColIds = null;
      this.wNewBot = null;
      this.wNewCols = null;
      this.wXSlot = null;
      this.wRowOrder = null;
      this.wRowAbgr = null;
      this.wHTriples = null;
      this.wRngA4 = SEED_A4;
      this.wRngA5 = SEED_A5;
      this.wRngA6 = SEED_A6;
      this.reset();
    }
  Part12Plasma.prototype._ensureWideBuffers = function (loW) {
      var targetLoW = loW > 320 ? loW : (this.wideLoW > 320 ? this.wideLoW : 424);
      if (this.wColors && this.wBufLoW === targetLoW) return;
      var halfW = targetLoW >>> 1;
      var halfCols = Math.min(254, Math.ceil((halfW * 2) / 5));
      var gridW = halfCols * 2;
      var hSubs = Math.max(6, Math.floor(halfCols / 10));
      this.wBufLoW = targetLoW;
      this.wHalfCols = halfCols;
      this.wGridW = gridW;
      this.wHSubs = hSubs;
      this.wColors = new Uint16Array(GRID_H * gridW);
      this.wBotRows = new Uint8Array(43);
      this.wColIds = new Uint8Array(halfCols);
      this.wNewBot = new Uint8Array(43);
      this.wNewCols = new Uint8Array(halfCols);
      this.wXSlot = new Uint16Array(targetLoW);
      this.wRowOrder = new Uint8Array(GRID_H);
      this.wRowAbgr = new Uint32Array(targetLoW);
      this.wHTriples = [];
      for (var hi = 0; hi < hSubs; hi++) this.wHTriples.push({ left: 0, dst: 0, right: 0 });
      this._resetWideState();
    };
  Part12Plasma.prototype._resetWideState = function () {
      if (!this.wColors) return;
      this.wColors.fill(0x0FFF);
      for (var i = 0; i < 43; i++) this.wBotRows[i] = 43 + i;
      for (var i = 0; i < this.wHalfCols; i++) this.wColIds[i] = i;
      this.wRngA4 = SEED_A4;
      this.wRngA5 = SEED_A5;
      this.wRngA6 = SEED_A6;
    };
  Part12Plasma.prototype.blendWideColCell = function (c0, c1, mask) {
      var p0 = (((c0 << 16) | c0) & PACK_MASK) >>> 0;
      var p1 = (((c1 << 16) | c1) & PACK_MASK) >>> 0;
      var s = (p0 + p1) >>> 0;
      var d0 = ((s - (s >>> 3)) >>> 1) >>> 0;
      this.wRngA5 = (this.wRngA5 + this.wRngA4) >>> 0;
      this.wRngA6 = (this.wRngA6 + this.wRngA5) >>> 0;
      this.wRngA4 = (this.wRngA4 + this.wRngA6) >>> 0;
      var outP = ((d0 + ((this.wRngA4 & mask) >>> 0)) & PACK_MASK) >>> 0;
      return (((outP >>> 16) + (outP & 0xFFFF)) & 0x0FFF);
    };
  Part12Plasma.prototype.blendWideRowCell = function (c0, c1, mask) {
      var p0 = (((c0 << 16) | c0) & PACK_MASK) >>> 0;
      var p1 = (((c1 << 16) | c1) & PACK_MASK) >>> 0;
      var s = (p0 + p1) >>> 0;
      var d0 = ((s - (s >>> 3)) >>> 1) >>> 0;
      this.wRngA5 = (this.wRngA5 + this.wRngA4) >>> 0;
      this.wRngA4 = (this.wRngA4 + this.wRngA5) >>> 0;
      var outP = ((d0 + ((this.wRngA4 & mask) >>> 0)) & PACK_MASK) >>> 0;
      return (((outP >>> 16) + (outP & 0xFFFF)) & 0x0FFF);
    };
  Part12Plasma.prototype.reset = function () {
      this.colors.fill(0x0FFF);
      for (var i = 0; i < 43; i++) this.botRows[i] = 43 + i;
      for (var i = 0; i < 64; i++) this.colIds[i] = i;
      this.phaseH = 0;
      this.phaseV = 0;
      this.rampT = 0x20;
      this.rampAi = 0;
      this.rampBi = 0;
      this.rngA4 = SEED_A4;
      this.rngA5 = SEED_A5;
      this.rngA6 = SEED_A6;
      this.vbl = 0;
      this.pendingDone = false;
      this.done = false;
      this._resetWideState();
    };
  Part12Plasma.prototype.blendColCell = function (c0, c1, mask) {
      var p0 = (((c0 << 16) | c0) & PACK_MASK) >>> 0;
      var p1 = (((c1 << 16) | c1) & PACK_MASK) >>> 0;
      var s = (p0 + p1) >>> 0;
      var d0 = ((s - (s >>> 3)) >>> 1) >>> 0;
      this.rngA5 = (this.rngA5 + this.rngA4) >>> 0;
      this.rngA6 = (this.rngA6 + this.rngA5) >>> 0;
      this.rngA4 = (this.rngA4 + this.rngA6) >>> 0;
      var outP = ((d0 + ((this.rngA4 & mask) >>> 0)) & PACK_MASK) >>> 0;
      return (((outP >>> 16) + (outP & 0xFFFF)) & 0x0FFF);
    };
  Part12Plasma.prototype.blendRowCell = function (c0, c1, mask) {
      var p0 = (((c0 << 16) | c0) & PACK_MASK) >>> 0;
      var p1 = (((c1 << 16) | c1) & PACK_MASK) >>> 0;
      var s = (p0 + p1) >>> 0;
      var d0 = ((s - (s >>> 3)) >>> 1) >>> 0;
      this.rngA5 = (this.rngA5 + this.rngA4) >>> 0;
      this.rngA4 = (this.rngA4 + this.rngA5) >>> 0;
      var outP = ((d0 + ((this.rngA4 & mask) >>> 0)) & PACK_MASK) >>> 0;
      return (((outP >>> 16) + (outP & 0xFFFF)) & 0x0FFF);
    };
  Part12Plasma.prototype.stepPlasmaGrid = function () {
      var d0 = this.rampT;
      var maskA = interpMask(this.rampA[this.rampAi], this.rampA[Math.min(14, this.rampAi + 1)], d0);
      if (d0 === 0x80 && this.rampAi < 14) this.rampAi++;
      var maskB = interpMask(this.rampB[this.rampBi], this.rampB[Math.min(14, this.rampBi + 1)], d0);
      if (d0 === 0x80) {
        this.rampT = 0;
        if (this.rampBi < 14) this.rampBi++;
        if (this.rampBi === 14) this.pendingDone = true;
      }
      this.rampT++;
      this.phaseH = (this.phaseH + 1) % 10;
      this.phaseV = (this.phaseV + 1) % 10;
      var hFirst = PHASE_SEQ[this.phaseH];
      var vFirst = PHASE_SEQ[this.phaseV];
      var vIns0 = vFirst === 0 ? 0 : vFirst;
      var vIns1 = vFirst === 0 ? 9 : vFirst + 10;
      var vIns2 = vFirst === 0 ? 19 : vFirst + 20;
      var vIns3 = vFirst === 0 ? 29 : vFirst + 30;
      var vIns = [vIns0, vIns1, vIns2, vIns3];
      var botRows = this.botRows;
      var newBot = this.newBot;
      var vTriples = this.vTriples;
      var inI = 0;
      var recI = 0;
      for (var pos = 0; pos < 43; pos++) {
        if (recI < 4 && pos === vIns[recI]) {
          var nr = botRows[39 + recI];
          var nxt = botRows[inI];
          var tr = vTriples[recI];
          if (pos === 0) {
            tr.srcA = nxt;
            tr.dst = nr;
            tr.srcB = 85 - nxt;
          } else {
            tr.srcA = newBot[pos - 1];
            tr.dst = nr;
            tr.srcB = nxt;
          }
          newBot[pos] = nr;
          recI++;
        } else {
          newBot[pos] = botRows[inI++];
        }
      }
      botRows.set(newBot);
      var colIds = this.colIds;
      var newCols = this.newCols;
      var hTriples = this.hTriples;
      inI = 0;
      recI = 0;
      for (var pos = 0; pos < 64; pos++) {
        if (recI < 6 && pos === hFirst + recI * 10) {
          var nc = colIds[58 + recI];
          var nxt = colIds[inI];
          var tr = hTriples[recI];
          tr.left = pos === 0 ? CENTER_MIRROR_MARKER : newCols[pos - 1];
          tr.dst = nc;
          tr.right = nxt;
          newCols[pos] = nc;
          recI++;
        } else {
          newCols[pos] = colIds[inI++];
        }
      }
      colIds.set(newCols);
      var isWideActive = !!(this.wideEnabled && this.wideLoW > 320);
      if (!isWideActive) {
        var colors = this.colors;
        for (var ti = 0; ti < 6; ti++) {
          var t = hTriples[ti];
          var rc = t.right;
          var nc = t.dst;
          var rA = t.left === CENTER_MIRROR_MARKER ? 63 - rc : 64 + t.left;
          var rD = 64 + nc;
          var rB = 64 + rc;
          var lA = t.left === CENTER_MIRROR_MARKER ? 64 + rc : 63 - t.left;
          var lD = 63 - nc;
          var lB = 63 - rc;
          for (var r = 0; r < GRID_H; r++) {
            var rowOff = r * GRID_W;
            colors[rowOff + rD] = this.blendColCell(colors[rowOff + rA], colors[rowOff + rB], maskA);
          }
          for (var r = 0; r < GRID_H; r++) {
            var rowOff = r * GRID_W;
            colors[rowOff + lD] = this.blendColCell(colors[rowOff + lA], colors[rowOff + lB], maskA);
          }
        }
        for (var ti = 0; ti < 4; ti++) {
          var t = vTriples[ti];
          var saOff = t.srcA * GRID_W;
          var sdOff = t.dst * GRID_W;
          var sbOff = t.srcB * GRID_W;
          for (var c = 0; c < GRID_W; c++) {
            colors[sdOff + c] = this.blendRowCell(colors[saOff + c], colors[sbOff + c], maskB);
          }
          saOff = (85 - t.srcA) * GRID_W;
          sdOff = (85 - t.dst) * GRID_W;
          sbOff = (85 - t.srcB) * GRID_W;
          for (var c = 0; c < GRID_W; c++) {
            colors[sdOff + c] = this.blendRowCell(colors[saOff + c], colors[sbOff + c], maskB);
          }
        }
      }
      if (this.wideEnabled || this.wideLoW > 320) {
        this._ensureWideBuffers(this.wideLoW);
        var halfCols = this.wHalfCols;
        var gridW = this.wGridW;
        var hSubs = this.wHSubs;
        var wBot = this.wBotRows;
        var wNewBot = this.wNewBot;
        var wIn = 0, wRec = 0;
        for (var pos = 0; pos < 43; pos++) {
          if (wRec < 4 && pos === vIns[wRec]) {
            var nr = wBot[39 + wRec];
            var nxt = wBot[wIn];
            var tr = vTriples[wRec];
            if (pos === 0) {
              tr.srcA = nxt; tr.dst = nr; tr.srcB = 85 - nxt;
            } else {
              tr.srcA = wNewBot[pos - 1]; tr.dst = nr; tr.srcB = nxt;
            }
            wNewBot[pos] = nr;
            wRec++;
          } else {
            wNewBot[pos] = wBot[wIn++];
          }
        }
        wBot.set(wNewBot);
        var wColIds = this.wColIds;
        var wNewCols = this.wNewCols;
        var wHTriples = this.wHTriples;
        wIn = 0; wRec = 0;
        for (var pos = 0; pos < halfCols; pos++) {
          if (wRec < hSubs && pos === hFirst + wRec * 10) {
            var nc = wColIds[(halfCols - hSubs) + wRec];
            var nxt = wColIds[wIn];
            var tr = wHTriples[wRec];
            tr.left = pos === 0 ? CENTER_MIRROR_MARKER : wNewCols[pos - 1];
            tr.dst = nc;
            tr.right = nxt;
            wNewCols[pos] = nc;
            wRec++;
          } else {
            wNewCols[pos] = wColIds[wIn++];
          }
        }
        wColIds.set(wNewCols);
        var wColors = this.wColors;
        for (var ti = 0; ti < hSubs; ti++) {
          var t = wHTriples[ti];
          var rc = t.right;
          var nc = t.dst;
          var rA = t.left === CENTER_MIRROR_MARKER ? (halfCols - 1 - rc) : (halfCols + t.left);
          var rD = halfCols + nc;
          var rB = halfCols + rc;
          var lA = t.left === CENTER_MIRROR_MARKER ? (halfCols + rc) : (halfCols - 1 - t.left);
          var lD = halfCols - 1 - nc;
          var lB = halfCols - 1 - rc;
          for (var r = 0; r < GRID_H; r++) {
            var rowOff = r * gridW;
            wColors[rowOff + rD] = this.blendWideColCell(wColors[rowOff + rA], wColors[rowOff + rB], maskA);
          }
          for (var r = 0; r < GRID_H; r++) {
            var rowOff = r * gridW;
            wColors[rowOff + lD] = this.blendWideColCell(wColors[rowOff + lA], wColors[rowOff + lB], maskA);
          }
        }
        for (var ti = 0; ti < 4; ti++) {
          var t = vTriples[ti];
          var saOff = t.srcA * gridW;
          var sdOff = t.dst * gridW;
          var sbOff = t.srcB * gridW;
          for (var c = 0; c < gridW; c++) {
            wColors[sdOff + c] = this.blendWideRowCell(wColors[saOff + c], wColors[sbOff + c], maskB);
          }
          saOff = (85 - t.srcA) * gridW;
          sdOff = (85 - t.dst) * gridW;
          sbOff = (85 - t.srcB) * gridW;
          for (var c = 0; c < gridW; c++) {
            wColors[sdOff + c] = this.blendWideRowCell(wColors[saOff + c], wColors[sbOff + c], maskB);
          }
        }
      }
    };
  Part12Plasma.prototype.stepVbl = function () {
      if (this.done) return;
      if (this.pendingDone) {
        this.done = true;
        return;
      }
      this.vbl++;
      if (this.vbl === 1) return;
      this.stepPlasmaGrid();
    };
  Part12Plasma.prototype.render = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      if (this.done) {
        outFb.fill(BLACK_ABGR, 0, width * height);
        return;
      }
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var loW = wt.loW;
        this.wideEnabled = true;
        this.wideLoW = loW;
        this._ensureWideBuffers(loW);
        var halfW = loW >>> 1;
        var halfCols = this.wHalfCols;
        var gridW = this.wGridW;
        var wXSlot = this.wXSlot;
        var wColIds = this.wColIds;
        var px = 0;
        for (var k = 0; k < halfCols && px < halfW; k++) {
          var w = (k & 1) === 0 ? 2 : 3;
          var cid = wColIds[k];
          for (var j = 0; j < w && px < halfW; j++) {
            wXSlot[halfW + px] = halfCols + cid;
            wXSlot[halfW - 1 - px] = halfCols - 1 - cid;
            px++;
          }
        }
        var wRowOrder = this.wRowOrder;
        var wBot = this.wBotRows;
        for (var i = 0; i < 43; i++) {
          wRowOrder[i] = 85 - wBot[42 - i];
          wRowOrder[43 + i] = wBot[i];
        }
        var sprXOpt = this.suppressSprite ? null : spriteXPosInterp(this.vbl, alpha);
        var hasSpr = sprXOpt !== null;
        var sprX = hasSpr ? sprXOpt : 0;
        var sprRaw = this.sprRaw;
        var wColors = this.wColors;
        var wRowAbgr = this.wRowAbgr;
        var hires = wt.hires;
        var hiresW = loW << 1;
        var cachedPhysRow = GRID_H;
        for (var sy = 0; sy < 256; sy++) {
          var physRow = wRowOrder[Math.min(GRID_H - 1, ((sy + 1) / 3) | 0)];
          if (physRow !== cachedPhysRow) {
            cachedPhysRow = physRow;
            var cOff = physRow * gridW;
            for (var sx = 0; sx < loW; sx++) {
              wRowAbgr[sx] = RGB12_TO_ABGR[wColors[cOff + wXSlot[sx]]];
            }
          }
          var inSprY = hasSpr && sy >= 14 && sy < 46;
          var dstBase = sy * width;
          if (hires) {
            for (var sx = 0, d = dstBase; sx < loW; sx++, d += 2) {
              var c = wRowAbgr[sx];
              outFb[d] = c;
              outFb[d + 1] = c;
            }
            if (inSprY) {
              var sprRowOff = (sy - 14) * 128;
              var x0 = sprX > 0 ? sprX : 0;
              var x1 = sprX + 128 < hiresW ? sprX + 128 : hiresW;
              for (var hx = x0; hx < x1; hx++) {
                var sv = sprRaw[sprRowOff + (hx - sprX)];
                if (sv !== 0) {
                  outFb[dstBase + hx] = sv === 1 ? SPR_COL1 : (sv === 2 ? SPR_COL2 : BLACK_ABGR);
                }
              }
            }
          } else {
            outFb.set(wRowAbgr, dstBase);
            if (inSprY) {
              var sprRowOff = (sy - 14) * 128;
              var dx0 = sprX > 0 ? ((sprX + 1) >> 1) : 0;
              var dx1 = (sprX + 127) >> 1;
              if (dx1 > loW - 1) dx1 = loW - 1;
              for (var dx = dx0; dx <= dx1; dx++) {
                var lx = (dx << 1) - sprX;
                if (lx >= 0 && lx < 128) {
                  var sv = sprRaw[sprRowOff + lx];
                  if (sv !== 0) {
                    outFb[dstBase + dx] = sv === 1 ? SPR_COL1 : (sv === 2 ? SPR_COL2 : BLACK_ABGR);
                  }
                }
              }
            }
          }
        }
        return;
      }
      var xSlot = this.xSlot;
      var colIds = this.colIds;
      var px = 0;
      for (var k = 0; k < 64; k++) {
        var w = (k & 1) === 0 ? 2 : 3;
        var cid = colIds[k];
        for (var j = 0; j < w; j++) {
          xSlot[160 + px] = 64 + cid;
          xSlot[159 - px] = 63 - cid;
          px++;
        }
      }
      var rowOrder = this.rowOrder;
      var botRows = this.botRows;
      for (var i = 0; i < 43; i++) {
        rowOrder[i] = 85 - botRows[42 - i];
        rowOrder[43 + i] = botRows[i];
      }
      var sprXOpt = this.suppressSprite ? null : spriteXPosInterp(this.vbl, alpha);
      var hasSpr = sprXOpt !== null;
      var sprX = hasSpr ? sprXOpt : 0;
      var sprRaw = this.sprRaw;
      var colors = this.colors;
      var rowAbgr = this.rowAbgr;
      var cachedPhysRow = GRID_H;
      var is320 = width === 320 && height === 256;
      var is640 = width === 640 && height === 256;
      for (var dy = 0; dy < height; dy++) {
        var sy = (is320 || is640) ? dy : (((dy * 256) / height) | 0);
        var physRow = rowOrder[Math.min(GRID_H - 1, ((sy + 1) / 3) | 0)];
        if (physRow !== cachedPhysRow) {
          cachedPhysRow = physRow;
          var cOff = physRow * GRID_W;
          for (var sx = 0; sx < 320; sx++) {
            rowAbgr[sx] = RGB12_TO_ABGR[colors[cOff + xSlot[sx]]];
          }
        }
        var inSprY = hasSpr && sy >= 14 && sy < 46;
        var dstBase = dy * width;
        if (is320) {
          outFb.set(rowAbgr, dstBase);
          if (inSprY) {
            var sprRowOff = (sy - 14) * 128;
            var dx0 = sprX > 0 ? ((sprX + 1) >> 1) : 0;
            var dx1 = (sprX + 127) >> 1;
            if (dx1 > 319) dx1 = 319;
            for (var dx = dx0; dx <= dx1; dx++) {
              var lx = (dx << 1) - sprX;
              if (lx >= 0 && lx < 128) {
                var sv = sprRaw[sprRowOff + lx];
                if (sv !== 0) {
                  outFb[dstBase + dx] = sv === 1 ? SPR_COL1 : (sv === 2 ? SPR_COL2 : BLACK_ABGR);
                }
              }
            }
          }
          continue;
        }
        if (is640) {
          for (var sx = 0, d = dstBase; sx < 320; sx++, d += 2) {
            var c = rowAbgr[sx];
            outFb[d] = c;
            outFb[d + 1] = c;
          }
          if (inSprY) {
            var sprRowOff = (sy - 14) * 128;
            var x0 = sprX > 0 ? sprX : 0;
            var x1 = sprX + 128 < 640 ? sprX + 128 : 640;
            for (var hx = x0; hx < x1; hx++) {
              var sv = sprRaw[sprRowOff + (hx - sprX)];
              if (sv !== 0) {
                outFb[dstBase + hx] = sv === 1 ? SPR_COL1 : (sv === 2 ? SPR_COL2 : BLACK_ABGR);
              }
            }
          }
          continue;
        }
        if (!inSprY) {
          for (var dx = 0; dx < width; dx++) {
            var sx = ((dx * 320) / width) | 0;
            outFb[dstBase + dx] = rowAbgr[sx];
          }
        } else {
          var sprRowOff = (sy - 14) * 128;
          for (var dx = 0; dx < width; dx++) {
            var hx = ((dx * 640) / width) | 0;
            var lx = hx - sprX;
            if (lx >= 0 && lx < 128) {
              var sv = sprRaw[sprRowOff + lx];
              if (sv !== 0) {
                outFb[dstBase + dx] = sv === 1 ? SPR_COL1 : (sv === 2 ? SPR_COL2 : BLACK_ABGR);
                continue;
              }
            }
            var sx = ((dx * 320) / width) | 0;
            outFb[dstBase + dx] = rowAbgr[sx];
          }
        }
      }
    };
  Part12Plasma.prototype.getHardwareSprite = function (alpha) { if (alpha === undefined) alpha = 0;
      if (this.done) return null;
      var hx = spriteXPosInterp(this.vbl, alpha);
      if (hx === null || hx >= 640 || hx + 128 <= 0) return null;
      return {
        pixels: this.sprRaw,
        pal: SPR_PAL12,
        w: 128,
        h: 32,
        hx: hx,
        y: 14,
      };
    };
    return { Part12Plasma: Part12Plasma };
  })();
  var Part12Plasma = __mod14.Part12Plasma;
  var __mod15 = (function () {
  var FRAME_W = 352;
  var FRAME_H = 96;
  var NUM_FRAMES = 16;
  var MAX_GLYPHS = 30;
  var MAX_CONTOURS = 4;
  var MAX_PTS = 24;
  var MAX_SLOTS = 64;
  var BLACK_ABGR = packAbgr(0, 0, 0);
  var FLAT_REF_T = 24;
  var FLAT_ORTHO_D = 166.0;
  var FLAT_SPACING_K = 5.85;
  var FLAT_SPEED_PX = 5.85;
  var FLAT_SPACE_PX = 48.0;
  var FLAT_SLOPE = -34.0 / 245.0;
  function sByte(byteOff) {
    return sinQ8((byteOff & 0x0FFF) >> 1);
  }
  function cByte(byteOff) {
    return cosQ8((byteOff & 0x0FFF) >> 1);
  }
  function charToGlyph(ch) {
    if (ch >= 97 && ch <= 122) return ch - 97; // 'a'..'z'
    if (ch === 46) return 26; // '.'
    if (ch === 44) return 27; // ','
    if (ch === 45) return 28; // '-'
    if (ch === 33) return 29; // '!'
    return -1;
  }
  function cloneContours(srcContours, numContours, useFloat) {
    var out = new Array(numContours);
    var Ctor = useFloat ? Float64Array : Int32Array;
    for (var i = 0; i < numContours; i++) {
      var c = srcContours[i];
      out[i] = {
        z: new Ctor(c.z),
        x: new Ctor(c.x),
        y: new Ctor(c.y),
        count: c.count,
      };
    }
    return out;
  }
  function Part13Scroller(assets) {
      this.pal = readAbgrPalette(assets['part13_palette.bin'], 32, 0);
      this.framesRaw = assets['part13_frames.bin'];
      this.scrolltext = assets['part13_scrolltext.bin'];
      var vfontRaw = assets['part13_vfont.bin'];
      var widthsRaw = assets['part13_widths.bin'];
      var d0 = 0x0D30;
      var d1 = 0x0000;
      var d2 = 0x0F40;
      var d7 = 0x0FFF;
      var d3 = (d0 - d1) & d7;
      var d4 = (d0 + d2) & d7;
      var d5 = (d0 - d2) & d7;
      var a4 = d4;
      var a5 = d5;
      var d6 = (d3 - d2) & d7;
      d3 = (d3 + d2) & d7;
      d4 = (d4 + d1) & d7;
      d5 = (d5 + d1) & d7;
      d0 = (d0 + d1) & d7;
      var a6 = d1;
      d1 = (d1 - d2) & d7;
      d2 = (d2 + a6) & d7;
      var m0 = (cByte(d2) + cByte(d1)) >> 1; // 245
      var m1 = (sByte(d1) - sByte(d2)) >> 1; // 74
      var m3 = (((cByte(d4) + cByte(d5) - cByte(d3) - cByte(d6)) >> 1) + sByte(a4) - sByte(a5)) >> 1; // -34
      var m4 = (((sByte(d5) + sByte(d3) - sByte(d4) - sByte(d6)) >> 1) + cByte(a4) + cByte(a5)) >> 1; // 110
      var m6 = (((sByte(d4) + sByte(d5) - sByte(d3) - sByte(d6)) >> 1) + cByte(a5) - cByte(a4)) >> 1; // 66
      var m7 = (((cByte(d4) - cByte(d5) - cByte(d3) + cByte(d6)) >> 1) + sByte(a4) + sByte(a5)) >> 1; // -219
      this.glyphs = new Array(MAX_GLYPHS);
      for (var g = 0; g < MAX_GLYPHS; g++) {
        this.glyphs[g] = {
          contours: [],
          numContours: 0,
          widthVbls: readU16LE(widthsRaw, g * 2),
        };
      }
      this.velZ = 0;
      this.velX = 0;
      this.velY = 0;
      var totalWords = vfontRaw.byteLength >>> 1;
      var wi = 0;
      var entryIdx = 0;
      if (wi < totalWords) {
        var xRaw = readI16LE(vfontRaw, wi * 2);
        wi++;
        while (true) {
          var contoursTmp = [];
          var nc = 0;
          while (true) {
            var cz = [];
            var cx = [];
            var cy = [];
            while (true) {
              if (wi >= totalWords) break;
              var yRaw = readI16LE(vfontRaw, wi * 2);
              wi++;
              var pxW = xRaw + 160;
              var pyW = yRaw - 46;
              var pz = m6 * pxW + m7 * pyW;
              var px = m0 * pxW + m1 * pyW;
              var py = m3 * pxW + m4 * pyW;
              if (cz.length < MAX_PTS) {
                cz.push(pz);
                cx.push(px);
                cy.push(py);
              }
              if (wi >= totalWords) break;
              xRaw = readI16LE(vfontRaw, wi * 2);
              wi++;
              if (xRaw < 0) break;
            }
            if (cz.length > 0 && nc < MAX_CONTOURS) {
              contoursTmp.push({
                z: new Int32Array(cz),
                x: new Int32Array(cx),
                y: new Int32Array(cy),
                count: cz.length,
              });
              nc++;
            }
            if (wi >= totalWords) break;
            xRaw = readI16LE(vfontRaw, wi * 2);
            wi++;
            if (xRaw < 0) break;
          }
          if (entryIdx === 0) {
            if (nc > 0 && contoursTmp[0].count > 0) {
              this.velZ = contoursTmp[0].z[0];
              this.velX = contoursTmp[0].x[0];
              this.velY = contoursTmp[0].y[0];
            }
          } else if (entryIdx - 1 < MAX_GLYPHS) {
            this.glyphs[entryIdx - 1].contours = contoursTmp;
            this.glyphs[entryIdx - 1].numContours = nc;
          }
          entryIdx++;
          if (wi >= totalWords) break;
          xRaw = readI16LE(vfontRaw, wi * 2);
          wi++;
          if (xRaw < 0) break;
        }
      }
      var trimLen = this.scrolltext.length;
      while (trimLen > 0 && this.scrolltext[trimLen - 1] === 32) {
        trimLen--;
      }
      this.flatTextLen = trimLen;
      var totalFlatPx = 0;
      var flatGlobalMinX = 1e9;
      for (var g = 0; g < MAX_GLYPHS; g++) {
        var glyph = this.glyphs[g];
        var fContours = new Array(glyph.numContours);
        var gMaxX = -1e9;
        for (var ci = 0; ci < glyph.numContours; ci++) {
          var c = glyph.contours[ci];
          var px = new Float32Array(c.count);
          var py = new Float32Array(c.count);
          for (var pi = 0; pi < c.count; pi++) {
            var cx = c.x[pi] + FLAT_REF_T * this.velX;
            var cy = c.y[pi] + FLAT_REF_T * this.velY;
            var sx = cx / FLAT_ORTHO_D;
            var sy = cy / FLAT_ORTHO_D + 144.0;
            px[pi] = sx;
            py[pi] = sy;
            if (sx < flatGlobalMinX) flatGlobalMinX = sx;
            if (sx > gMaxX) gMaxX = sx;
          }
          fContours[ci] = { px: px, py: py, count: c.count };
        }
        glyph.flatContours = fContours;
        glyph.flatMaxPx = gMaxX;
        glyph.flatAdvPx = glyph.widthVbls * FLAT_SPACING_K;
      }
      if (flatGlobalMinX < 1e8) {
        for (var g = 0; g < MAX_GLYPHS; g++) {
          var glyph = this.glyphs[g];
          glyph.flatMaxPx -= flatGlobalMinX;
          for (var ci = 0; ci < glyph.numContours; ci++) {
            var fc = glyph.flatContours[ci];
            for (var pi = 0; pi < fc.count; pi++) {
              fc.px[pi] -= flatGlobalMinX;
            }
          }
        }
      }
      for (var si = 0; si < this.flatTextLen; si++) {
        var gi = charToGlyph(this.scrolltext[si]);
        totalFlatPx += gi >= 0 ? this.glyphs[gi].flatAdvPx : FLAT_SPACE_PX;
      }
      this.flatTotalPx = totalFlatPx;
      this.mask = new Uint8Array(FRAME_W * FRAME_H);
      this.fb96 = new Uint8Array(FRAME_W * FRAME_H);
      this.colVal = new Uint8Array(FRAME_W);
      this.row95Abgr320 = new Uint32Array(320);
      this.row95Abgr640 = new Uint32Array(640);
      this.nodesScratch = new Int32Array(MAX_PTS);
      this.sxScratch = new Int32Array(MAX_PTS);
      this.syScratch = new Int32Array(MAX_PTS);
      this.dirty = true;
      this.wideDirty = true;
      this.glActive = false;
      this.prevFrameIdx = 2;
      this._stepVelX = this.velX;
      this._stepVelY = this.velY;
      this._stepVelZ = this.velZ;
      this._stepSpeed = 1;
      this.glWallVerts = new Float32Array(2048 * 6 * 4);
      this.glFanVerts = new Float32Array(2048 * 4);
      this.glFanStarts = new Int32Array(256);
      this.glFanCounts = new Int32Array(256);
      this._glSx = new Float32Array(MAX_PTS);
      this._glSy = new Float32Array(MAX_PTS);
      this._glState = {
        loW: 320,
        frame0: 2,
        frame1: 2,
        waveAlpha: 0,
        wallVerts: this.glWallVerts,
        wallVertCount: 0,
        fanVerts: this.glFanVerts,
        fanVertCount: 0,
        fanStarts: this.glFanStarts,
        fanCounts: this.glFanCounts,
        contourCount: 0,
      };
      this.wideEnabled = false;
      this.wideLoW = 0;
      this.wBufLoW = 0;
      this.wFrameH = 0;
      this.wFxOff = 0;
      this.wFyOff = 0;
      this.wideMask = null;
      this.wideFb = null;
      this.wideColVal = null;
      this.wideRowLastLo = null;
      this.wideRowLastHi = null;
      this.wideRibbonMap = null; // -1 = outside ribbon, else `srcY * 352 + srcX`
      this.ribbonColMinNZ = null;
      this.ribbonColMaxNZ = null;
      this.reset();
    }
  Part13Scroller.prototype._ensureRibbonBounds = function () {
      if (this.ribbonColMinNZ) return;
      var minNZ = new Int16Array(FRAME_W);
      var maxNZ = new Int16Array(FRAME_W);
      var fr = this.framesRaw;
      for (var x = 0; x < FRAME_W; x++) {
        var mn = FRAME_H;
        var mx = -1;
        for (var y = 0; y < FRAME_H; y++) {
          var allNonZero = true;
          for (var f = 0; f < NUM_FRAMES; f++) {
            var m = y * FRAME_W + x;
            var packedB = fr[f * FRAME_H * 176 + (m >>> 1)];
            var texV = (m & 1) === 0 ? (packedB >>> 4) : (packedB & 0x0F);
            if (texV === 0) {
              allNonZero = false;
              break;
            }
          }
          if (allNonZero) {
            if (y < mn) mn = y;
            if (y > mx) mx = y;
          }
        }
        minNZ[x] = mn;
        maxNZ[x] = mx;
      }
      this.ribbonColMinNZ = minNZ;
      this.ribbonColMaxNZ = maxNZ;
    };
  Part13Scroller.prototype._ensureWideBuffers = function (loW) {
      if (this.wideMask && this.wBufLoW === loW) return;
      this._ensureRibbonBounds();
      var fxOff = (loW - FRAME_W) >> 1; // maps 4:3 active fx=16..335 cleanly into center of loW
      var extraR = Math.max(0, (loW - fxOff) - 335);
      var fyOff = Math.min(72, Math.max(32, Math.ceil(extraR * 0.16) + 29));
      var frameH = Math.min(256 - (96 - fyOff), FRAME_H + fyOff * 2);
      this.wBufLoW = loW;
      this.wFrameH = frameH;
      this.wFxOff = fxOff;
      this.wFyOff = fyOff;
      this.wideMask = new Uint8Array(loW * frameH);
      this.wideFb = new Uint8Array(loW * frameH);
      this.wideColVal = new Uint8Array(loW);
      this.wideRowLastLo = new Uint32Array(loW);
      this.wideRowLastHi = new Uint32Array(loW << 1);
      var minNZ = this.ribbonColMinNZ;
      var maxNZ = this.ribbonColMaxNZ;
      var L_LEN = 48;
      var L_SPAN = L_LEN * 2;
      var R_MIN = 320;
      var R_MAX = 350;
      var R_LEN = R_MAX - R_MIN;
      var R_SPAN = R_LEN * 2;
      var map = new Int32Array(loW * frameH);
      for (var wy = 0; wy < frameH; wy++) {
        var fy = wy - fyOff;
        var rowOff = wy * loW;
        for (var wx = 0; wx < loW; wx++) {
          var fx = wx - fxOff;
          var topFy = 28.83 - 0.138776 * fx;
          var v = (fy - topFy) / 46.37;
          if (v < 0) v = 0;
          if (v > 1) v = 1;
          var srcX;
          if (fx >= 0 && fx <= R_MAX) {
            srcX = fx;
          } else if (fx > R_MAX) {
            var d = fx - R_MAX;
            var p = d % R_SPAN;
            srcX = p <= R_LEN ? (R_MAX - p) : (R_MIN + (p - R_LEN));
          } else {
            var d = -fx;
            var p = d % L_SPAN;
            srcX = p <= L_LEN ? p : (L_SPAN - p);
          }
          var mn = minNZ[srcX];
          var mx = maxNZ[srcX];
          var srcY = Math.round(mn + v * (mx - mn));
          if (srcY < mn) srcY = mn;
          if (srcY > mx) srcY = mx;
          map[rowOff + wx] = srcY * FRAME_W + srcX;
        }
      }
      this.wideRibbonMap = map;
      this.wideDirty = true;
    };
  Part13Scroller.prototype.reset = function () {
      this.vbl = 0;
      this.frameIdx = 2;
      this.prevFrameIdx = 2;
      this.slots = [];
      for (var si = 0; si < MAX_SLOTS; si++) {
        this.slots.push({
          contours: [],
          numContours: 0,
          timer: 0,
          spawnedNext: false,
          flatGi: -1,
          flatX: 0,
          flatMaxPx: 0,
        });
      }
      this.head = 0;
      this.tail = 1;
      this.slots[0].numContours = 0;
      this.slots[0].timer = 1;
      this.textPos = 0;
      this.finished = false;
      this.scrollExited = false;
      this.flatMode = false;
      this.flatNextX = 0;
      this.flatAllSpawned = false;
      this.flatIdlePause = 0;
      this._stepVelX = this.velX;
      this._stepVelY = this.velY;
      this._stepVelZ = this.velZ;
      this._stepSpeed = 1;
      this.mask.fill(0);
      this.fb96.fill(0);
      if (this.wideMask) this.wideMask.fill(0);
      if (this.wideFb) this.wideFb.fill(0);
      this.dirty = false;
      this.wideDirty = false;
    };
  Part13Scroller.prototype.drawFilledPolyW = function (maskDst, w, h, ptsX, ptsY, n) {
      if (n < 3) return;
      var minY = h;
      var maxY = -1;
      for (var i = 0; i < n; i++) {
        var py = ptsY[i];
        if (py < minY) minY = py;
        if (py > maxY) maxY = py;
      }
      minY = Math.max(0, minY);
      maxY = Math.min(h - 1, maxY);
      if (minY > maxY) return;
      var nodes = this.nodesScratch;
      for (var y = minY; y <= maxY; y++) {
        var nc = 0;
        var j = n - 1;
        for (var i = 0; i < n; i++) {
          var yi = ptsY[i];
          var yj = ptsY[j];
          if ((yi < y && yj >= y) || (yj < y && yi >= y)) {
            if (nc < MAX_PTS) {
              nodes[nc++] = ptsX[i] + divTrunc((y - yi) * (ptsX[j] - ptsX[i]), yj - yi);
            }
          }
          j = i;
        }
        for (var a = 1; a < nc; a++) {
          var key = nodes[a];
          var b = a;
          while (b > 0 && nodes[b - 1] > key) {
            nodes[b] = nodes[b - 1];
            b--;
          }
          nodes[b] = key;
        }
        var rowBase = y * w;
        for (var k = 0; k + 1 < nc; k += 2) {
          var x0 = Math.max(0, nodes[k]);
          var x1 = Math.min(w - 1, nodes[k + 1]);
          for (var x = x0; x <= x1; x++) {
            maskDst[rowBase + x] ^= 1;
          }
        }
      }
    };
  Part13Scroller.prototype.drawFilledPoly = function (ptsX, ptsY, n) {
      if (n < 3) return;
      var minY = FRAME_H;
      var maxY = -1;
      for (var i = 0; i < n; i++) {
        var py = ptsY[i];
        if (py < minY) minY = py;
        if (py > maxY) maxY = py;
      }
      minY = Math.max(0, minY);
      maxY = Math.min(FRAME_H - 1, maxY);
      if (minY > maxY) return;
      var nodes = this.nodesScratch;
      var mask = this.mask;
      for (var y = minY; y <= maxY; y++) {
        var nc = 0;
        var j = n - 1;
        for (var i = 0; i < n; i++) {
          var yi = ptsY[i];
          var yj = ptsY[j];
          if ((yi < y && yj >= y) || (yj < y && yi >= y)) {
            if (nc < MAX_PTS) {
              nodes[nc++] = ptsX[i] + divTrunc((y - yi) * (ptsX[j] - ptsX[i]), yj - yi);
            }
          }
          j = i;
        }
        for (var a = 1; a < nc; a++) {
          var key = nodes[a];
          var b = a;
          while (b > 0 && nodes[b - 1] > key) {
            nodes[b] = nodes[b - 1];
            b--;
          }
          nodes[b] = key;
        }
        var rowBase = y * FRAME_W;
        for (var k = 0; k + 1 < nc; k += 2) {
          var x0 = Math.max(0, nodes[k]);
          var x1 = Math.min(FRAME_W - 1, nodes[k + 1]);
          for (var x = x0; x <= x1; x++) {
            mask[rowBase + x] ^= 1;
          }
        }
      }
    };
  Part13Scroller.prototype.stepVbl = function () {
      this.vbl++;
      if (this.vbl <= 4) return;
      this.prevFrameIdx = this.frameIdx;
      this.frameIdx = (this.frameIdx + 1) & (NUM_FRAMES - 1);
      var activeWideW = this.wideLoW > 320 ? this.wideLoW : (this.wideEnabled ? 424 : 0);
      if (activeWideW > 320) {
        var needSpeed = (this.flatTotalPx + activeWideW + 24) / 1640;
        var flatSpeed = needSpeed > FLAT_SPEED_PX ? needSpeed : FLAT_SPEED_PX;
        this._flatStepPx = flatSpeed;
        if (!this.flatMode) {
          this.flatMode = true;
          this.head = 0;
          this.tail = 0;
          this.textPos = 0;
          this.flatNextX = activeWideW + 8;
          this.flatAllSpawned = false;
          this.scrollExited = false;
          this.flatIdlePause = 0;
        }
        var si = this.head;
        while (si !== this.tail) {
          this.slots[si].flatX -= flatSpeed;
          si = (si + 1) & (MAX_SLOTS - 1);
        }
        this.flatNextX -= flatSpeed;
        while (this.head !== this.tail) {
          var hs = this.slots[this.head];
          if (hs.flatX + hs.flatMaxPx < -6) {
            this.head = (this.head + 1) & (MAX_SLOTS - 1);
          } else {
            break;
          }
        }
        while (!this.flatAllSpawned && this.flatNextX <= activeWideW + 8) {
          if (this.textPos < this.flatTextLen) {
            var ch = this.scrolltext[this.textPos++];
            var gi = charToGlyph(ch);
            if (gi >= 0) {
              var g = this.glyphs[gi];
              var nextSlot = this.tail;
              if (((nextSlot + 1) & (MAX_SLOTS - 1)) === this.head) break;
              var ns = this.slots[nextSlot];
              ns.flatGi = gi;
              ns.flatX = this.flatNextX;
              ns.flatMaxPx = g.flatMaxPx;
              ns.numContours = g.numContours;
              this.tail = (nextSlot + 1) & (MAX_SLOTS - 1);
              this.flatNextX += g.flatAdvPx;
            } else {
              this.flatNextX += FLAT_SPACE_PX;
            }
          } else {
            this.flatAllSpawned = true;
            this.finished = true;
          }
        }
        if (this.flatAllSpawned && this.head === this.tail) {
          this.scrollExited = true;
        }
        this.dirty = true;
        this.wideDirty = true;
        return;
      }
      this.flatMode = false;
      var vx = this.velX;
      var vy = this.velY;
      var vz = this.velZ;
      this._stepVelX = vx;
      this._stepVelY = vy;
      this._stepVelZ = vz;
      this._stepSpeed = 1;
      var slotIdx = this.head;
      while (slotIdx !== this.tail) {
        var slot = this.slots[slotIdx];
        for (var ci = 0; ci < slot.numContours; ci++) {
          var c = slot.contours[ci];
          for (var pi = 0; pi < c.count; pi++) {
            c.z[pi] += vz;
            c.x[pi] += vx;
            c.y[pi] += vy;
          }
        }
        slot.timer--;
        if (slot.timer === 0) {
          var nextSlot = this.tail;
          if (this.textPos < this.scrolltext.length) {
            var ch = this.scrolltext[this.textPos++];
            var gi = charToGlyph(ch);
            if (gi >= 0) {
              var g = this.glyphs[gi];
              this.slots[nextSlot] = {
                contours: cloneContours(g.contours, g.numContours, false),
                numContours: g.numContours,
                timer: g.widthVbls,
                spawnedNext: false,
                flatGi: -1,
                flatX: 0,
                flatMaxPx: 0,
              };
            } else {
              this.slots[nextSlot] = {
                contours: [],
                numContours: 0,
                timer: 11,
                spawnedNext: false,
                flatGi: -1,
                flatX: 0,
                flatMaxPx: 0,
              };
            }
          } else {
            this.finished = true;
            this.scrollExited = true;
            this.slots[nextSlot] = {
              contours: [],
              numContours: 0,
              timer: 11,
              spawnedNext: false,
              flatGi: -1,
              flatX: 0,
              flatMaxPx: 0,
            };
          }
          this.tail = (this.tail + 1) & (MAX_SLOTS - 1);
        }
        if (slot.timer === -65) {
          this.head = (this.head + 1) & (MAX_SLOTS - 1);
        }
        slotIdx = (slotIdx + 1) & (MAX_SLOTS - 1);
      }
      this.dirty = true;
      this.wideDirty = true;
    };
  Part13Scroller.prototype.getGlStaticData = function () {
      this._ensureRibbonBounds();
      return {
        pal: this.pal,
        framesRaw: this.framesRaw,
        minNZ: this.ribbonColMinNZ,
        maxNZ: this.ribbonColMaxNZ,
      };
    };
  Part13Scroller.prototype.getGlFrameState = function (alpha, loWOverride) { if (alpha === undefined) alpha = 0; if (loWOverride === undefined) loWOverride = 0;
      var loW = loWOverride > 320 ? loWOverride : (this.wideLoW > 320 ? this.wideLoW : 320);
      var a = (alpha > 0 && alpha < 1 && this.vbl > 4) ? alpha : 0;
      var st = this._glState;
      st.loW = loW;
      st.frame0 = this.prevFrameIdx;
      st.frame1 = this.frameIdx;
      st.waveAlpha = a;
      if (this.vbl <= 4) {
        st.wallVertCount = 0;
        st.fanVertCount = 0;
        st.contourCount = 0;
        return st;
      }
      var back = a > 0 ? (1 - a) : 0;
      var flatShiftX = this.flatMode ? ((this._flatStepPx || FLAT_SPEED_PX) * back) : 0;
      var ox = this._stepVelX * back;
      var oy = this._stepVelY * back;
      var oz = this._stepVelZ * back;
      var halfW = loW * 0.5;
      var sxArr = this._glSx;
      var syArr = this._glSy;
      var wallVerts = this.glWallVerts;
      var fanVerts = this.glFanVerts;
      var fanStarts = this.glFanStarts;
      var fanCounts = this.glFanCounts;
      var wv = 0;
      var fv = 0;
      var cc = 0;
      var maxWallTrisVerts = (wallVerts.length / 4) | 0;
      var maxFanVerts = (fanVerts.length / 4) | 0;
      var slotIdx = this.head;
      while (slotIdx !== this.tail) {
        var slot = this.slots[slotIdx];
        var fGlyph = (this.flatMode && slot.flatGi >= 0) ? this.glyphs[slot.flatGi] : null;
        var numC = fGlyph ? fGlyph.numContours : slot.numContours;
        var flatXOff = fGlyph ? (slot.flatX + flatShiftX) : 0;
        var flatYOff = fGlyph ? ((flatXOff - halfW) * FLAT_SLOPE) : 0;
        for (var ci = 0; ci < numC; ci++) {
          var n;
          if (fGlyph) {
            var fc = fGlyph.flatContours[ci];
            n = fc.count;
            if (n < 3) continue;
            for (var pi = 0; pi < n; pi++) {
              sxArr[pi] = fc.px[pi] + flatXOff;
              syArr[pi] = fc.py[pi] + flatYOff;
            }
          } else {
            var c = slot.contours[ci];
            n = c.count;
            if (n < 3) continue;
            var ok = true;
            for (var pi = 0; pi < n; pi++) {
              var denom = (c.z[pi] - oz) / 256.0 + 128.0;
              if (denom <= 1.0) {
                ok = false;
                break;
              }
              sxArr[pi] = (c.x[pi] - ox) / denom + halfW;
              syArr[pi] = (c.y[pi] - oy) / denom + 144.0;
            }
            if (!ok) continue;
          }
          if (cc < fanStarts.length && fv + n <= maxFanVerts) {
            fanStarts[cc] = fv;
            fanCounts[cc] = n;
            cc++;
            for (var pi = 0; pi < n; pi++) {
              var o = fv * 4;
              fanVerts[o] = sxArr[pi];
              fanVerts[o + 1] = syArr[pi];
              fanVerts[o + 2] = sxArr[pi];
              fanVerts[o + 3] = syArr[pi];
              fv++;
            }
          }
          if (wv + n * 6 <= maxWallTrisVerts) {
            for (var pi = 0; pi < n; pi++) {
              var pj = (pi + 1) < n ? (pi + 1) : 0;
              var x0 = sxArr[pi], y0 = syArr[pi];
              var x1 = sxArr[pj], y1 = syArr[pj];
              if (x0 === x1) continue;
              var o = wv * 4;
              wallVerts[o] = x0; wallVerts[o + 1] = y0; wallVerts[o + 2] = x0; wallVerts[o + 3] = y0;
              wallVerts[o + 4] = x1; wallVerts[o + 5] = y1; wallVerts[o + 6] = x1; wallVerts[o + 7] = y1;
              wallVerts[o + 8] = x1; wallVerts[o + 9] = 256.0; wallVerts[o + 10] = x1; wallVerts[o + 11] = y1;
              wallVerts[o + 12] = x0; wallVerts[o + 13] = y0; wallVerts[o + 14] = x0; wallVerts[o + 15] = y0;
              wallVerts[o + 16] = x1; wallVerts[o + 17] = 256.0; wallVerts[o + 18] = x1; wallVerts[o + 19] = y1;
              wallVerts[o + 20] = x0; wallVerts[o + 21] = 256.0; wallVerts[o + 22] = x0; wallVerts[o + 23] = y0;
              wv += 6;
            }
          }
        }
        slotIdx = (slotIdx + 1) & (MAX_SLOTS - 1);
      }
      st.wallVertCount = wv;
      st.fanVertCount = fv;
      st.contourCount = cc;
      return st;
    };
  Part13Scroller.prototype._rebuildWideFrame = function (alpha) { if (alpha === undefined) alpha = 0;
      this.wideDirty = false;
      var loW = this.wBufLoW;
      var frameH = this.wFrameH;
      var fxOff = this.wFxOff;
      var fyOff = this.wFyOff;
      var back = (alpha > 0 && alpha < 1 && this.vbl > 4) ? (1 - alpha) : 0;
      var flatShiftX = this.flatMode ? ((this._flatStepPx || FLAT_SPEED_PX) * back) : 0;
      var ox = back > 0 ? Math.round(this._stepVelX * back) : 0;
      var oy = back > 0 ? Math.round(this._stepVelY * back) : 0;
      var oz = back > 0 ? Math.round(this._stepVelZ * back) : 0;
      var mask = this.wideMask;
      mask.fill(0);
      var sx = this.sxScratch;
      var sy = this.syScratch;
      var slotIdx = this.head;
      var halfLoW = loW * 0.5;
      while (slotIdx !== this.tail) {
        var slot = this.slots[slotIdx];
        var fGlyph = (this.flatMode && slot.flatGi >= 0) ? this.glyphs[slot.flatGi] : null;
        var numC = fGlyph ? fGlyph.numContours : slot.numContours;
        var flatXOff = fGlyph ? (slot.flatX + flatShiftX) : 0;
        var flatYOff = fGlyph ? ((flatXOff - halfLoW) * FLAT_SLOPE) : 0;
        for (var ci = 0; ci < numC; ci++) {
          if (fGlyph) {
            var fc = fGlyph.flatContours[ci];
            if (fc.count < 3) continue;
            for (var pi = 0; pi < fc.count; pi++) {
              sx[pi] = Math.round(fc.px[pi] + flatXOff);
              sy[pi] = Math.round(fc.py[pi] + flatYOff - 96.0 + fyOff);
            }
            this.drawFilledPolyW(mask, loW, frameH, sx, sy, fc.count);
          } else {
            var c = slot.contours[ci];
            if (c.count < 3) continue;
            var ok = true;
            for (var pi = 0; pi < c.count; pi++) {
              var denom = ((c.z[pi] - oz) >> 8) + 128;
              if (denom <= 1) {
                ok = false;
                break;
              }
              sx[pi] = divTrunc(c.x[pi] - ox, denom) + 176 + fxOff;
              sy[pi] = divTrunc(c.y[pi] - oy, denom) + 48 + fyOff;
            }
            if (ok) {
              this.drawFilledPolyW(mask, loW, frameH, sx, sy, c.count);
            }
          }
        }
        slotIdx = (slotIdx + 1) & (MAX_SLOTS - 1);
      }
      var fbase = this.frameIdx * FRAME_H * 176;
      var framesRaw = this.framesRaw;
      var fb = this.wideFb;
      var colVal = this.wideColVal;
      var rMap = this.wideRibbonMap;
      colVal.fill(0);
      for (var wy = 0; wy < frameH; wy++) {
        var mrow = wy * loW;
        for (var wx = 0; wx < loW; wx++) {
          if (mask[mrow + wx] !== 0) {
            var mIdx = rMap[mrow + wx];
            var texV = 0;
            if (mIdx >= 0) {
              var packedB = framesRaw[fbase + (mIdx >>> 1)];
              texV = (mIdx & 1) === 0 ? (packedB >>> 4) : (packedB & 0x0F);
            }
            colVal[wx] = texV;
            fb[mrow + wx] = 16 | texV;
          } else {
            fb[mrow + wx] = colVal[wx];
          }
        }
      }
    };
  Part13Scroller.prototype._rebuildFrame = function (alpha) { if (alpha === undefined) alpha = 0;
      this.dirty = false;
      var back = (alpha > 0 && alpha < 1 && this.vbl > 4) ? (1 - alpha) : 0;
      var ox = back > 0 ? Math.round(this._stepVelX * back) : 0;
      var oy = back > 0 ? Math.round(this._stepVelY * back) : 0;
      var oz = back > 0 ? Math.round(this._stepVelZ * back) : 0;
      this.mask.fill(0);
      var sx = this.sxScratch;
      var sy = this.syScratch;
      var slotIdx = this.head;
      while (slotIdx !== this.tail) {
        var slot = this.slots[slotIdx];
        for (var ci = 0; ci < slot.numContours; ci++) {
          var c = slot.contours[ci];
          if (c.count < 3) continue;
          var ok = true;
          for (var pi = 0; pi < c.count; pi++) {
            var denom = ((c.z[pi] - oz) >> 8) + 128;
            if (denom <= 1) {
              ok = false;
              break;
            }
            sx[pi] = divTrunc(c.x[pi] - ox, denom) + 176;
            sy[pi] = divTrunc(c.y[pi] - oy, denom) + 48;
          }
          if (ok) {
            this.drawFilledPoly(sx, sy, c.count);
          }
        }
        slotIdx = (slotIdx + 1) & (MAX_SLOTS - 1);
      }
      var fbase = this.frameIdx * FRAME_H * 176;
      var framesRaw = this.framesRaw;
      var mask = this.mask;
      var fb96 = this.fb96;
      var colVal = this.colVal;
      colVal.fill(0);
      for (var y = 0; y < FRAME_H; y++) {
        var mrow = y * FRAME_W;
        var trow = fbase + y * 176;
        for (var x = 0; x < FRAME_W; x++) {
          if (mask[mrow + x] !== 0) {
            var packedB = framesRaw[trow + (x >>> 1)];
            var texV = (x & 1) === 0 ? (packedB >>> 4) : (packedB & 0x0F);
            colVal[x] = texV;
            fb96[mrow + x] = 16 | texV; // Bitplane 5 = 1: lit top face
          } else {
            fb96[mrow + x] = colVal[x]; // Bitplane 5 = 0: extruded vertical wall
          }
        }
      }
    };
  Part13Scroller.prototype.render = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      var a = (alpha > 0 && alpha < 1 && this.vbl > 4) ? alpha : 0;
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var loW = wt.loW;
        this.wideEnabled = true;
        this.wideLoW = loW;
        this._ensureWideBuffers(loW);
        if (this.wideDirty || a > 0) {
          this._rebuildWideFrame(a);
          if (a > 0) this.wideDirty = true;
        }
        var pal = this.pal;
        var wFb = this.wideFb;
        var frameH = this.wFrameH;
        var topBlackRows = 96 - this.wFyOff;
        var extStartRow = topBlackRows + frameH;
        var lastRow = (frameH - 1) * loW;
        outFb.fill(BLACK_ABGR, 0, topBlackRows * width);
        if (wt.hires) {
          for (var wy = 0; wy < frameH; wy++) {
            var rowOff = wy * loW;
            var dstBase = (wy + topBlackRows) * width;
            for (var wx = 0, d = dstBase; wx < loW; wx++, d += 2) {
              var c = pal[wFb[rowOff + wx]];
              outFb[d] = c;
              outFb[d + 1] = c;
            }
          }
          var rLast = this.wideRowLastHi;
          for (var wx = 0, d = 0; wx < loW; wx++, d += 2) {
            var c = pal[wFb[lastRow + wx] & 0x0F];
            rLast[d] = c;
            rLast[d + 1] = c;
          }
          for (var sy = extStartRow; sy < 256; sy++) {
            outFb.set(rLast, sy * width);
          }
        } else {
          for (var wy = 0; wy < frameH; wy++) {
            var rowOff = wy * loW;
            var dstBase = (wy + topBlackRows) * loW;
            for (var wx = 0; wx < loW; wx++) {
              outFb[dstBase + wx] = pal[wFb[rowOff + wx]];
            }
          }
          var rLast = this.wideRowLastLo;
          for (var wx = 0; wx < loW; wx++) {
            rLast[wx] = pal[wFb[lastRow + wx] & 0x0F];
          }
          for (var sy = extStartRow; sy < 256; sy++) {
            outFb.set(rLast, sy * loW);
          }
        }
        return;
      }
      if (this.dirty || a > 0) {
        this._rebuildFrame(a);
        if (a > 0) this.dirty = true;
      }
      var pal = this.pal;
      var fb96 = this.fb96;
      var lastRow = (FRAME_H - 1) * FRAME_W;
      if (width === 320 && height === 256) {
        outFb.fill(BLACK_ABGR, 0, 96 * 320);
        for (var sy = 0; sy < 96; sy++) {
          var rowOff = sy * FRAME_W + 16;
          var dstBase = (sy + 96) * 320;
          for (var dx = 0; dx < 320; dx++) {
            outFb[dstBase + dx] = pal[fb96[rowOff + dx]];
          }
        }
        var r95 = this.row95Abgr320;
        var lastOff = lastRow + 16;
        for (var dx = 0; dx < 320; dx++) {
          r95[dx] = pal[fb96[lastOff + dx] & 0x0F];
        }
        for (var sy = 192; sy < 256; sy++) {
          outFb.set(r95, sy * 320);
        }
        return;
      }
      if (width === 640 && height === 256) {
        outFb.fill(BLACK_ABGR, 0, 96 * 640);
        for (var sy = 0; sy < 96; sy++) {
          var rowOff = sy * FRAME_W + 16;
          var dstBase = (sy + 96) * 640;
          for (var sx = 0, d = dstBase; sx < 320; sx++, d += 2) {
            var c = pal[fb96[rowOff + sx]];
            outFb[d] = c;
            outFb[d + 1] = c;
          }
        }
        var r95 = this.row95Abgr640;
        var lastOff = lastRow + 16;
        for (var sx = 0, d = 0; sx < 320; sx++, d += 2) {
          var c = pal[fb96[lastOff + sx] & 0x0F];
          r95[d] = c;
          r95[d + 1] = c;
        }
        for (var sy = 192; sy < 256; sy++) {
          outFb.set(r95, sy * 640);
        }
        return;
      }
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * 256) / height) | 0;
        var dstBase = dy * width;
        if (sy < 96) {
          outFb.fill(BLACK_ABGR, dstBase, dstBase + width);
          continue;
        }
        if (sy < 192) {
          var rowOff = (sy - 96) * FRAME_W;
          for (var dx = 0; dx < width; dx++) {
            var fx = 16 + (((dx * 320) / width) | 0);
            outFb[dstBase + dx] = pal[fb96[rowOff + fx]];
          }
        } else {
          for (var dx = 0; dx < width; dx++) {
            var fx = 16 + (((dx * 320) / width) | 0);
            outFb[dstBase + dx] = pal[fb96[lastRow + fx] & 0x0F];
          }
        }
      }
    };
    return { Part13Scroller: Part13Scroller };
  })();
  var Part13Scroller = __mod15.Part13Scroller;
  var __mod16 = (function () {
  var SRC_W = 320;
  var HIRES_W = 640;
  var SRC_H = 256;
  var BLACK_ABGR = packAbgr(0, 0, 0);
  var ALPHA = 'abcdefghijklmnopqrstuvwxyz.7';
  var ROMAN_TABLE = [
    [1000, 'm'], [900, 'cm'], [500, 'd'], [400, 'cd'],
    [100, 'c'],  [90, 'xc'],  [50, 'l'],  [40, 'xl'],
    [10, 'x'],   [9, 'ix'],   [5, 'v'],   [4, 'iv'],
    [1, 'i'],
  ];
  function toRomanLower(year) {
    var n = Math.max(1, Math.min(3999, year | 0));
    var out = '';
    for (var i = 0; i < ROMAN_TABLE.length; i++) {
      var val = ROMAN_TABLE[i][0];
      var sym = ROMAN_TABLE[i][1];
      while (n >= val) {
        out += sym;
        n -= val;
      }
    }
    return out;
  }
  var EDGE_TABLE = [
    0, 0, 0, 0, 1, 1, 1, 1, 3, 3, 3, 3,
    4, 4, 4, 4, 5, 5, 5, 5, 7, 7, 7, 7,
  ];
  var WIDTH_TABLE = [
    [0, 0],     [-2, 2],    [-4, 4],    [-6, 6],
    [-8, 8],    [-10, 10],  [-12, 12],  [-14, 14],
    [-15, 15],  [-16, 16],  [-16, 17],  [-17, 18],
    [-17, 18],  [-17, 18],  [-16, 17],  [-15, 16],
    [-14, 15],  [-12, 13],  [-10, 12],  [-8, 10],
    [0, 0],     [0, 0],     [0, 0],     [-10, 10],
    [0, 0],     [0, 0],     [0, 0],     [-12, 12],
    [0, 0],     [0, 0],     [0, 0],     [-14, 14],
    [0, 0],     [0, 0],     [0, 0],     [-16, 16],
    [-18, 18],  [-23, 23],  [-24, 24],  [-25, 25],
    [-25, 25],  [-25, 25],  [-25, 25],  [-25, 25],
    [-25, 25],  [-25, 25],  [-25, 25],  [-25, 25],
    [-25, 25],  [-25, 25],  [-25, 25],  [-25, 25],
    [-25, 25],  [-25, 25],  [-25, 25],  [-25, 25],
    [-25, 25],  [-25, 25],  [-25, 25],  [-25, 25],
    [-25, 25],  [-25, 25],  [-25, 25],  [-25, 25],
  ];
  var FADE_STEPS = [0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10];
  var FLY_FACES = [
    { verts: [0, 1, 8, 9], col: 1, shadeDiv: 480, colSlot: 1 },
    { verts: [9, 8, 4, 5], col: 2, shadeDiv: 480, colSlot: 2 },
    { verts: [4, 8, 10, 3], col: 3, shadeDiv: 480, colSlot: 3 },
    { verts: [8, 1, 2, 10], col: 4, shadeDiv: 480, colSlot: 4 },
    { verts: [7, 11, 6], col: 4, shadeDiv: -1, colSlot: 0 },
    { verts: [9, 11, 7, 0], col: 5, shadeDiv: 240, colSlot: 5 },
    { verts: [3, 10, 2], col: 5, shadeDiv: -1, colSlot: 0 },
    { verts: [11, 9, 5, 6], col: 6, shadeDiv: 272, colSlot: 6 },
    { verts: [1, 0, 7, 6, 5, 4, 3, 2], col: 7, shadeDiv: 560, colSlot: 7 },
  ];
  function sByte(byteOff) {
    return sinQ8((byteOff & 0x0FFE) >> 1);
  }
  function cByte(byteOff) {
    return cosQ8((byteOff & 0x0FFE) >> 1);
  }
  function nextRand16(state) {
    var d0 = state[0];
    var d1 = state[1];
    var d2 = state[2];
    var d3 = state[3];
    d1 += d0;
    var c1 = d1 >>> 16;
    d1 &= 0xFFFF;
    d2 += d1 + c1;
    var c2 = d2 >>> 16;
    d2 &= 0xFFFF;
    d3 += d2 + c2;
    var c3 = d3 >>> 16;
    d3 &= 0xFFFF;
    d0 += d3 + c3;
    d0 &= 0xFFFF;
    state[0] = d0;
    state[1] = d1;
    state[2] = d2;
    state[3] = d3;
    return d0;
  }
  var POLY_NODES = new Int32Array(16);
  function fillPolyXorW(dst, strideW, ptsX, ptsY, n, maskBit) {
    if (n < 3) return;
    var minY = SRC_H;
    var maxY = -1;
    for (var i = 0; i < n; i++) {
      var py = ptsY[i];
      if (py < minY) minY = py;
      if (py > maxY) maxY = py;
    }
    minY = Math.max(0, minY);
    maxY = Math.min(SRC_H - 1, maxY);
    if (minY > maxY) return;
    var nodes = POLY_NODES;
    for (var y = minY; y <= maxY; y++) {
      var nc = 0;
      var j = n - 1;
      for (var i = 0; i < n; i++) {
        var yi = ptsY[i];
        var yj = ptsY[j];
        if ((yi < y && yj >= y) || (yj < y && yi >= y)) {
          if (nc < 16) {
            nodes[nc++] = ptsX[i] + divTrunc((y - yi) * (ptsX[j] - ptsX[i]), yj - yi);
          }
        }
        j = i;
      }
      for (var a = 1; a < nc; a++) {
        var key = nodes[a];
        var b = a;
        while (b > 0 && nodes[b - 1] > key) {
          nodes[b] = nodes[b - 1];
          b--;
        }
        nodes[b] = key;
      }
      var rowBase = y * strideW;
      for (var k = 0; k + 1 < nc; k += 2) {
        var x0 = Math.max(0, nodes[k]);
        var x1 = Math.min(strideW - 1, nodes[k + 1]);
        for (var x = x0; x <= x1; x++) {
          dst[rowBase + x] ^= maskBit;
        }
      }
    }
  }
  function fillPolyXor(dst, ptsX, ptsY, n, maskBit) {
    fillPolyXorW(dst, SRC_W, ptsX, ptsY, n, maskBit);
  }
  var BEAM_EDGE_STRIDE = 324; // >= SRC_W + 1 and multiple of 4 for fast Uint32Array zero-fill
  function fillPolyXorEdgeW(edgeBuf, strideW, maxW, ptsX, ptsY, n, maskBit) {
    if (n < 3) return;
    var minY = SRC_H;
    var maxY = -1;
    for (var i = 0; i < n; i++) {
      var py = ptsY[i];
      if (py < minY) minY = py;
      if (py > maxY) maxY = py;
    }
    if (minY < 0) minY = 0;
    if (maxY > SRC_H - 1) maxY = SRC_H - 1;
    if (minY > maxY) return;
    var nodes = POLY_NODES;
    for (var y = minY; y <= maxY; y++) {
      var nc = 0;
      var j = n - 1;
      for (var i = 0; i < n; i++) {
        var yi = ptsY[i];
        var yj = ptsY[j];
        if ((yi < y && yj >= y) || (yj < y && yi >= y)) {
          if (nc < 16) {
            nodes[nc++] = ptsX[i] + divTrunc((y - yi) * (ptsX[j] - ptsX[i]), yj - yi);
          }
        }
        j = i;
      }
      for (var a = 1; a < nc; a++) {
        var key = nodes[a];
        var b = a;
        while (b > 0 && nodes[b - 1] > key) {
          nodes[b] = nodes[b - 1];
          b--;
        }
        nodes[b] = key;
      }
      var eRow = y * strideW;
      for (var k = 0; k + 1 < nc; k += 2) {
        var x0 = nodes[k] > 0 ? nodes[k] : 0;
        var x1 = nodes[k + 1] < maxW - 1 ? nodes[k + 1] : maxW - 1;
        if (x0 <= x1) {
          edgeBuf[eRow + x0] ^= maskBit;
          edgeBuf[eRow + x1 + 1] ^= maskBit;
        }
      }
    }
  }
  function fillPolyXorEdge(edgeBuf, ptsX, ptsY, n, maskBit) {
    fillPolyXorEdgeW(edgeBuf, BEAM_EDGE_STRIDE, SRC_W, ptsX, ptsY, n, maskBit);
  }
  function fillPolyColorW(dst, strideW, ptsX, ptsY, n, color) {
    if (n < 3) return;
    var minY = SRC_H;
    var maxY = -1;
    for (var i = 0; i < n; i++) {
      var py = ptsY[i];
      if (py < minY) minY = py;
      if (py > maxY) maxY = py;
    }
    minY = Math.max(0, minY);
    maxY = Math.min(SRC_H - 1, maxY);
    if (minY > maxY) return;
    var nodes = POLY_NODES;
    for (var y = minY; y <= maxY; y++) {
      var nc = 0;
      var j = n - 1;
      for (var i = 0; i < n; i++) {
        var yi = ptsY[i];
        var yj = ptsY[j];
        if ((yi < y && yj >= y) || (yj < y && yi >= y)) {
          if (nc < 16) {
            nodes[nc++] = ptsX[i] + divTrunc((y - yi) * (ptsX[j] - ptsX[i]), yj - yi);
          }
        }
        j = i;
      }
      for (var a = 1; a < nc; a++) {
        var key = nodes[a];
        var b = a;
        while (b > 0 && nodes[b - 1] > key) {
          nodes[b] = nodes[b - 1];
          b--;
        }
        nodes[b] = key;
      }
      var rowBase = y * strideW;
      for (var k = 0; k + 1 < nc; k += 2) {
        var x0 = Math.max(0, nodes[k]);
        var x1 = Math.min(strideW - 1, nodes[k + 1]);
        if (x0 <= x1) {
          dst.fill(color, rowBase + x0, rowBase + x1 + 1);
        }
      }
    }
  }
  function fillPolyColor(dst, ptsX, ptsY, n, color) {
    fillPolyColorW(dst, SRC_W, ptsX, ptsY, n, color);
  }
  function fadeFromWhiteAbgr(target, step) {
    if (step >= 10) return target;
    var r = divTrunc((abgrR(target) - 255) * step, 10) + 255;
    var g = divTrunc((abgrG(target) - 255) * step, 10) + 255;
    var b = divTrunc((abgrB(target) - 255) * step, 10) + 255;
    return packAbgr(r, g, b);
  }
  function Part14End(assets) {
      this.fontRaw = assets['part14_font.bin'];
      var widthsRaw = assets['part14_widths.bin'];
      var palRaw = assets['part14_palette.bin'];
      var triRaw = assets['part14_triangle.bin'];
      var flyRampRaw = assets['part14_fly_ramp.bin'];
      var flyVertsRaw = assets['part14_fly_verts.bin'];
      this.beamPal = readAbgrPalette(palRaw, 32, 0);
      this.textPal = readAbgrPalette(palRaw, 4, 32 * 4);
      this.flyRamp = readAbgrPalette(flyRampRaw, 75, 0);
      this.flyVerts = new Array(12);
      for (var i = 0; i < 12; i++) {
        this.flyVerts[i] = [
          readI16LE(flyVertsRaw, i * 6),
          readI16LE(flyVertsRaw, i * 6 + 2),
          readI16LE(flyVertsRaw, i * 6 + 4),
        ];
      }
      this.widths = new Uint16Array(28);
      for (var i = 0; i < 28; i++) {
        this.widths[i] = readU16LE(widthsRaw, i * 2);
      }
      this.triX = new Int32Array(9);
      this.triY = new Int32Array(9);
      for (var i = 0; i < 8; i++) {
        this.triX[i] = readI16LE(triRaw, i * 4);
        this.triY[i] = readI16LE(triRaw, i * 4 + 2);
      }
      this.triX[8] = this.triX[0];
      this.triY[8] = this.triY[0];
      this.starburst = [];
      for (var sbi = 0; sbi < 8; sbi++) this.starburst.push(new Uint8Array(SRC_W * SRC_H));
      var initPrng = new Uint16Array([0xFDF6, 0xFEFF, 0xE803, 0xFE23]);
      var px4 = new Int32Array(4);
      var py4 = new Int32Array(4);
      for (var fr = 0; fr < 8; fr++) {
        var dst = this.starburst[fr];
        for (var w = 0; w < 240; w++) {
          var ang0Byte = nextRand16(initPrng) & 0x0FFE;
          var ang0Idx = ang0Byte >> 1;
          var r0 = nextRand16(initPrng) % 200;
          var s0 = sinQ8(ang0Idx);
          var c0 = cosQ8(ang0Idx);
          var x0 = 160 + ((s0 * r0) >> 8);
          var y0 = 128 + ((c0 * r0) >> 8);
          var x1 = 160 + divTrunc(s0 * r0, 136);
          var y1 = 128 + divTrunc(c0 * r0, 136);
          var ang1Idx = ((ang0Byte + 0x24) & 0x0FFE) >> 1;
          var s1 = sinQ8(ang1Idx);
          var c1 = cosQ8(ang1Idx);
          var x2 = 160 + ((s1 * r0) >> 8);
          var y2 = 128 + ((c1 * r0) >> 8);
          var x3 = 160 + divTrunc(s1 * r0, 136);
          var y3 = 128 + divTrunc(c1 * r0, 136);
          px4[0] = x0; px4[1] = x1; px4[2] = x3; px4[3] = x2;
          py4[0] = y0; py4[1] = y1; py4[2] = y3; py4[3] = y2;
          fillPolyXor(dst, px4, py4, 4, 1);
        }
      }
      this.triMask = new Uint8Array(SRC_W * SRC_H);
      fillPolyXor(this.triMask, this.triX, this.triY, 8, 1);
      this.triMaskShifted = new Uint8Array(SRC_W * SRC_H);
      for (var i = 0; i < SRC_W * SRC_H; i++) {
        this.triMaskShifted[i] = this.triMask[i] << 4;
      }
      this.triX[3] += 1;
      this.triX[4] += 1;
      this.textLayer = new Uint8Array(HIRES_W * SRC_H);
      this.textRowNonEmpty = new Uint8Array(SRC_H);
      this.yearLabel = 'in mcmxciv';
      this.rebuildTextLayer(this.yearLabel);
      this.beamXorEdge = new Uint8Array(SRC_H * BEAM_EDGE_STRIDE);
      this.beamXorEdge32 = new Uint32Array(this.beamXorEdge.buffer);
      this.beamRowScratch = new Uint8Array(SRC_W);
      this.flyCanvas = new Uint32Array(SRC_W * SRC_H);
      this.flyPal = new Uint32Array(8);
      this.pal32Scratch = new Uint32Array(32);
      this.tpal4Scratch = new Uint32Array(4);
      this.qxScratch = new Int32Array(4);
      this.qyScratch = new Int32Array(4);
      this.flyPx = new Int32Array(12);
      this.flyPy = new Int32Array(12);
      this.flyPz = new Int32Array(12);
      this.flyFx = new Int32Array(8);
      this.flyFy = new Int32Array(8);
      this.flyVisIdx = new Uint8Array(9);
      this.flyVisZ = new Int32Array(9);
      this.flyVisCount = 0;
      this.flyDirty = false;
      this.abCount = 0;
      this.abQx = new Int32Array(15 * 4);
      this.abQy = new Int32Array(15 * 4);
      this.abBit = new Uint8Array(15);
      this.beamDirty = false;
      this.wideBeamDirty = false;
      this.wideFlyDirty = false;
      this.wideLoW = 0;
      this.wBufLoW = 0;
      this.wEdgeStride = 0;
      this.wFlyBufLoW = 0;
      this.wideStarburst = null;
      this.wideTriShifted = null;
      this.wideBeamXorEdge = null;
      this.wideBeamXorEdge32 = null;
      this.wideFlyCanvas = null;
      this.prng = new Uint16Array(initPrng);
      this.reset();
    }
  Part14End.prototype._ensureWideBuffers = function (loW) {
      if (this.wideStarburst && this.wBufLoW === loW) return;
      this.wBufLoW = loW;
      var padLo = (loW - SRC_W) >>> 1;
      var edgeStride = (loW + 4) & ~3;
      this.wEdgeStride = edgeStride;
      this.wideStarburst = [];
      for (var sbi = 0; sbi < 8; sbi++) this.wideStarburst.push(new Uint8Array(loW * SRC_H));
      var initPrng = new Uint16Array([0xFDF6, 0xFEFF, 0xE803, 0xFE23]);
      var px4 = new Int32Array(4);
      var py4 = new Int32Array(4);
      var cx = 160 + padLo;
      for (var fr = 0; fr < 8; fr++) {
        var dst = this.wideStarburst[fr];
        for (var w = 0; w < 240; w++) {
          var ang0Byte = nextRand16(initPrng) & 0x0FFE;
          var ang0Idx = ang0Byte >> 1;
          var r0 = nextRand16(initPrng) % 200;
          var s0 = sinQ8(ang0Idx);
          var c0 = cosQ8(ang0Idx);
          var x0 = cx + ((s0 * r0) >> 8);
          var y0 = 128 + ((c0 * r0) >> 8);
          var x1 = cx + divTrunc(s0 * r0, 136);
          var y1 = 128 + divTrunc(c0 * r0, 136);
          var ang1Idx = ((ang0Byte + 0x24) & 0x0FFE) >> 1;
          var s1 = sinQ8(ang1Idx);
          var c1 = cosQ8(ang1Idx);
          var x2 = cx + ((s1 * r0) >> 8);
          var y2 = 128 + ((c1 * r0) >> 8);
          var x3 = cx + divTrunc(s1 * r0, 136);
          var y3 = 128 + divTrunc(c1 * r0, 136);
          px4[0] = x0; px4[1] = x1; px4[2] = x3; px4[3] = x2;
          py4[0] = y0; py4[1] = y1; py4[2] = y3; py4[3] = y2;
          fillPolyXorW(dst, loW, px4, py4, 4, 1);
        }
      }
      this.wideTriShifted = new Uint8Array(loW * SRC_H);
      for (var sy = 0; sy < SRC_H; sy++) {
        var srcOff = sy * SRC_W;
        var dstOff = sy * loW + padLo;
        for (var sx = 0; sx < SRC_W; sx++) {
          this.wideTriShifted[dstOff + sx] = this.triMaskShifted[srcOff + sx];
        }
      }
      this.wideBeamXorEdge = new Uint8Array(SRC_H * edgeStride);
      this.wideBeamXorEdge32 = new Uint32Array(this.wideBeamXorEdge.buffer);
      this.wideBeamDirty = true;
    };
  Part14End.prototype.rebuildTextLayer = function (footerLine) {
      this.textLayer.fill(0);
      this.textRowNonEmpty.fill(0);
      this.yearLabel = footerLine;
      this.drawTextLine('nexus 7', 80);
      this.drawTextLine('andromeda', 128);
      this.drawTextLine(footerLine, 152);
      for (var sy = 0; sy < SRC_H; sy++) {
        var hOff = sy * HIRES_W;
        for (var hx = 0; hx < HIRES_W; hx++) {
          if (this.textLayer[hOff + hx] !== 0) {
            this.textRowNonEmpty[sy] = 1;
            break;
          }
        }
      }
    };
  Part14End.prototype.setEasterEggYear = function (year) {
      var label = 'in ' + toRomanLower(year || 2026);
      if (this.yearLabel !== label) {
        this.rebuildTextLayer(label);
      }
    };
  Part14End.prototype.drawTextLine = function (line, baseY) {
      var totalW = 0;
      for (var i = 0; i < line.length; i++) {
        var ch = line[i];
        if (ch === ' ') {
          totalW += 16;
        } else {
          var ci = ALPHA.indexOf(ch);
          if (ci >= 0) totalW += this.widths[ci] + 4;
        }
      }
      if (totalW >= 4) totalW -= 4;
      var penX = HIRES_W > totalW ? ((HIRES_W - totalW) >>> 1) : 0;
      for (var i = 0; i < line.length; i++) {
        var ch = line[i];
        if (ch === ' ') {
          penX += 16;
          continue;
        }
        var ci = ALPHA.indexOf(ch);
        if (ci < 0) continue;
        var gw = Math.min(32, this.widths[ci]);
        for (var gy = 0; gy < 15; gy++) {
          var dy = baseY + gy;
          if (dy >= SRC_H) break;
          var dstBase = dy * HIRES_W;
          var gbase = (ci * 15 + gy) * 32;
          for (var gx = 0; gx < gw; gx++) {
            var v = this.fontRaw[gbase + gx];
            if (v !== 0 && penX + gx < HIRES_W) {
              this.textLayer[dstBase + penX + gx] = v;
            }
          }
        }
        penX += gw + 4;
      }
    };
  Part14End.prototype.reset = function () {
      this.vbl = 0;
      this.starIdx = 0;
      if (this.yearLabel !== 'in mcmxciv') {
        this.rebuildTextLayer('in mcmxciv');
      }
      this.beams = [];
      for (var bi = 0; bi < 15; bi++) {
        this.beams.push({ life: 0, planeBit: 1, edge: 0, t0: 0, age: 0 });
      }
      this.beamXorEdge32.fill(0);
      if (this.wideBeamXorEdge32) this.wideBeamXorEdge32.fill(0);
      this.abCount = 0;
      this.beamDirty = false;
      this.wideBeamDirty = false;
      this.resetFly();
    };
  Part14End.prototype.resetFly = function () {
      this.flyA0 = -385;
      this.flyA1 = -539;
      this.flyA2 = -231;
      this.flyZ = 0x0078;
      this.prevProjA0 = -385;
      this.prevProjA1 = -539;
      this.prevProjA2 = -231;
      this.prevProjZ = 0x0078;
      this.curProjA0 = -385;
      this.curProjA1 = -539;
      this.curProjA2 = -231;
      this.curProjZ = 0x0078;
      this.hasPrevFly = false;
      this.flyProjDirty = false;
      this.flyPal.fill(BLACK_ABGR);
      for (var i = 1; i < 8; i++) this.flyPal[i] = this.flyRamp[20];
      this.flyCanvas.fill(BLACK_ABGR);
      if (this.wideFlyCanvas) this.wideFlyCanvas.fill(BLACK_ABGR);
      this.flyVisCount = 0;
      this.flyDirty = false;
      this.wideFlyDirty = false;
    };
  Part14End.prototype.stepFlyVbl = function () {
      if (!this.hasPrevFly) {
        this.prevProjA0 = this.flyA0;
        this.prevProjA1 = this.flyA1;
        this.prevProjA2 = this.flyA2;
        this.prevProjZ = this.flyZ;
        this.hasPrevFly = true;
      } else {
        this.prevProjA0 = this.curProjA0;
        this.prevProjA1 = this.curProjA1;
        this.prevProjA2 = this.curProjA2;
        this.prevProjZ = this.curProjZ;
      }
      this.curProjA0 = this.flyA0;
      this.curProjA1 = this.flyA1;
      this.curProjA2 = this.flyA2;
      this.curProjZ = this.flyZ;
      this.flyProjDirty = false;
      this._projectFly(this.flyA0, this.flyA1, this.flyA2, this.flyZ);
      if (this.flyZ < 0x0C80) {
        this.flyA0 += 5;
        this.flyA1 += 7;
        this.flyA2 += 3;
        this.flyZ += 0x28;
      }
    };
  Part14End.prototype._projectFly = function (a0In, a1In, a2In, zIn) {
      var d0 = a0In & 0x0FFE;
      var d1 = a1In & 0x0FFE;
      var d2 = a2In & 0x0FFE;
      var d7 = 0x0FFE;
      var d3 = (d0 - d1) & d7;
      var d4 = (d0 + d2) & d7;
      var d5 = (d0 - d2) & d7;
      var a3 = d3;
      var a4 = d4;
      var a5 = d5;
      var d6 = (d3 - d2) & d7;
      d3 = (d3 + d2) & d7;
      d4 = (d4 + d1) & d7;
      d5 = (d5 + d1) & d7;
      d0 = (d0 + d1) & d7;
      var a6 = d1;
      d1 = (d1 - d2) & d7;
      d2 = (d2 + a6) & d7;
      var m0 = (cByte(d2) + cByte(d1)) >> 1;
      var m1 = (sByte(d1) - sByte(d2)) >> 1;
      var m2 = -sByte(a6);
      var m3 = (((cByte(d4) + cByte(d5) - cByte(d3) - cByte(d6)) >> 1) + sByte(a4) - sByte(a5)) >> 1;
      var m4 = (((sByte(d5) + sByte(d3) - sByte(d4) - sByte(d6)) >> 1) + cByte(a4) + cByte(a5)) >> 1;
      var m5 = (-sByte(d0) - sByte(a3)) >> 1;
      var m6 = (((sByte(d4) + sByte(d5) - sByte(d3) - sByte(d6)) >> 1) + cByte(a5) - cByte(a4)) >> 1;
      var m7 = (((cByte(d4) - cByte(d5) - cByte(d3) + cByte(d6)) >> 1) + sByte(a4) + sByte(a5)) >> 1;
      var m8 = (cByte(d0) + cByte(a3)) >> 1;
      var px = this.flyPx;
      var py = this.flyPy;
      var pz = this.flyPz;
      for (var i = 0; i < 12; i++) {
        var v = this.flyVerts[i];
        var rz = (m6 * v[0] + m7 * v[1] + m8 * v[2]) >> 8;
        var denom = Math.max(24, rz + zIn);
        var rx = (m0 * v[0] + m1 * v[1] + m2 * v[2]) >> 8;
        var ry = (m3 * v[0] + m4 * v[1] + m5 * v[2]) >> 8;
        pz[i] = rz;
        px[i] = divTrunc(rx * 800, denom) + 160;
        py[i] = divTrunc(ry * 800, denom) + 140;
      }
      var visIdx = this.flyVisIdx;
      var visZ = this.flyVisZ;
      var visCount = 0;
      for (var fi = 0; fi < FLY_FACES.length; fi++) {
        var face = FLY_FACES[fi];
        var v0 = face.verts[0];
        var v1 = face.verts[1];
        var v2 = face.verts[2];
        var cross = (px[v0] - px[v1]) * (py[v2] - py[v1]) - (py[v0] - py[v1]) * (px[v2] - px[v1]);
        if (cross >= 0) continue;
        if (face.shadeDiv > 0 && face.colSlot !== 0) {
          var shadeIdx = divTrunc(-cross, face.shadeDiv);
          if (shadeIdx < 0 || shadeIdx >= 75) shadeIdx = 72;
          this.flyPal[face.colSlot] = this.flyRamp[shadeIdx];
        }
        var zSum = 0;
        for (var k = 0; k < face.verts.length; k++) zSum += pz[face.verts[k]];
        visIdx[visCount] = fi;
        visZ[visCount] = divTrunc(zSum, face.verts.length);
        visCount++;
      }
      for (var i = 1; i < visCount; i++) {
        var ki = visIdx[i];
        var kz = visZ[i];
        var j = i;
        while (j > 0 && visZ[j - 1] < kz) {
          visIdx[j] = visIdx[j - 1];
          visZ[j] = visZ[j - 1];
          j--;
        }
        visIdx[j] = ki;
        visZ[j] = kz;
      }
      this.flyVisCount = visCount;
      this.flyDirty = true;
      this.wideFlyDirty = true;
    };
  Part14End.prototype.renderFly = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      var a = (alpha > 0 && alpha < 1 && this.hasPrevFly && this.prevProjZ !== this.curProjZ) ? alpha : 0;
      if (a > 0) {
        this._projectFly(
          Math.round(this.prevProjA0 + (this.curProjA0 - this.prevProjA0) * a),
          Math.round(this.prevProjA1 + (this.curProjA1 - this.prevProjA1) * a),
          Math.round(this.prevProjA2 + (this.curProjA2 - this.prevProjA2) * a),
          Math.round(this.prevProjZ + (this.curProjZ - this.prevProjZ) * a)
        );
        this.flyProjDirty = true;
      } else if (this.flyProjDirty) {
        this.flyProjDirty = false;
        this._projectFly(this.curProjA0, this.curProjA1, this.curProjA2, this.curProjZ);
      }
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var loW = wt.loW;
        var padLo = wt.padLo;
        if (this.wFlyBufLoW !== loW || !this.wideFlyCanvas) {
          this.wFlyBufLoW = loW;
          this.wideFlyCanvas = new Uint32Array(loW * SRC_H);
          this.wideFlyDirty = true;
        }
        if (this.wideFlyDirty) {
          this.wideFlyDirty = false;
          var directLo = !wt.hires;
          var dstBuf = directLo ? outFb : this.wideFlyCanvas;
          dstBuf.fill(BLACK_ABGR);
          var px = this.flyPx;
          var py = this.flyPy;
          var fx = this.flyFx;
          var fy = this.flyFy;
          var visIdx = this.flyVisIdx;
          var visCount = this.flyVisCount;
          for (var i = 0; i < visCount; i++) {
            var face = FLY_FACES[visIdx[i]];
            var n = face.verts.length;
            for (var k = 0; k < n; k++) {
              fx[k] = px[face.verts[k]] + padLo;
              fy[k] = py[face.verts[k]];
            }
            fillPolyColorW(dstBuf, loW, fx, fy, n, this.flyPal[face.col]);
          }
          if (directLo) return;
        }
        var wCanvas = this.wideFlyCanvas;
        if (!wt.hires) {
          outFb.set(wCanvas);
          return;
        }
        for (var y = 0; y < SRC_H; y++) {
          var srcBase = y * loW;
          var dstBase = y * width;
          for (var sx = 0, d = dstBase; sx < loW; sx++, d += 2) {
            var c = wCanvas[srcBase + sx];
            outFb[d] = c;
            outFb[d + 1] = c;
          }
        }
        return;
      }
      if (this.flyDirty) {
        this.flyDirty = false;
        var direct320 = width === SRC_W && height === SRC_H;
        var dstBuf = direct320 ? outFb : this.flyCanvas;
        dstBuf.fill(BLACK_ABGR);
        var px = this.flyPx;
        var py = this.flyPy;
        var fx = this.flyFx;
        var fy = this.flyFy;
        var visIdx = this.flyVisIdx;
        var visCount = this.flyVisCount;
        for (var i = 0; i < visCount; i++) {
          var face = FLY_FACES[visIdx[i]];
          var n = face.verts.length;
          for (var k = 0; k < n; k++) {
            fx[k] = px[face.verts[k]];
            fy[k] = py[face.verts[k]];
          }
          fillPolyColor(dstBuf, fx, fy, n, this.flyPal[face.col]);
        }
        if (direct320) return;
      }
      var flyCanvas = this.flyCanvas;
      if (width === SRC_W && height === SRC_H) {
        outFb.set(flyCanvas);
        return;
      }
      if (width === HIRES_W && height === SRC_H) {
        for (var y = 0; y < SRC_H; y++) {
          var srcBase = y * SRC_W;
          var dstBase = y * HIRES_W;
          for (var sx = 0; sx < SRC_W; sx++) {
            var c = flyCanvas[srcBase + sx];
            outFb[dstBase + sx * 2] = c;
            outFb[dstBase + sx * 2 + 1] = c;
          }
        }
        return;
      }
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * SRC_H) / height) | 0;
        var srcBase = sy * SRC_W;
        var dstBase = dy * width;
        for (var dx = 0; dx < width; dx++) {
          var sx = ((dx * SRC_W) / width) | 0;
          outFb[dstBase + dx] = flyCanvas[srcBase + sx];
        }
      }
    };
  Part14End.prototype.stepVbl = function () {
      this.vbl++;
      this.starIdx = this.starIdx === 0 ? 7 : this.starIdx - 1;
      var ox = 160;
      var oy = 123;
      var abQx = this.abQx;
      var abQy = this.abQy;
      var abBit = this.abBit;
      var abCount = 0;
      for (var i = 0; i < this.beams.length; i++) {
        var b = this.beams[i];
        b.life--;
        if (b.life < 0) {
          b.life = (nextRand16(this.prng) & 0xFF) + 1;
          var p = 0;
          while (p === 0) {
            p = nextRand16(this.prng) & 3;
          }
          b.planeBit = 1 << (p - 1);
          var eSlot = (nextRand16(this.prng) % 48) >>> 1;
          b.edge = EDGE_TABLE[eSlot];
          b.t0 = nextRand16(this.prng) & 0x7F;
          b.age = 0;
        }
        if (b.age >= WIDTH_TABLE.length) {
          b.life = 0;
          continue;
        }
        var wp = WIDTH_TABLE[b.age];
        var tHi = wp[1] + b.t0;
        var tLo = wp[0] + b.t0;
        if (tHi < 0 || tHi >= 128 || tLo < 0 || tLo >= 128) {
          b.life = 0;
          continue;
        }
        if (tHi !== tLo) {
          var e = b.edge;
          var vx0 = this.triX[e];
          var vy0 = this.triY[e];
          var dxE = this.triX[e + 1] - vx0;
          var dyE = this.triY[e + 1] - vy0;
          var pxHi = vx0 + ((dxE * tHi) >> 7);
          var pyHi = vy0 + ((dyE * tHi) >> 7);
          var pxLo = vx0 + ((dxE * tLo) >> 7);
          var pyLo = vy0 + ((dyE * tLo) >> 7);
          var qBase = abCount * 4;
          abQx[qBase] = pxLo;
          abQx[qBase + 1] = pxHi;
          abQx[qBase + 2] = ox + (pxHi - ox) * 32;
          abQx[qBase + 3] = ox + (pxLo - ox) * 32;
          abQy[qBase] = pyLo;
          abQy[qBase + 1] = pyHi;
          abQy[qBase + 2] = oy + (pyHi - oy) * 32;
          abQy[qBase + 3] = oy + (pyLo - oy) * 32;
          abBit[abCount] = b.planeBit;
          abCount++;
        }
        b.t0 += 2;
        b.age += 1;
      }
      this.abCount = abCount;
      this.beamDirty = true;
      this.wideBeamDirty = true;
    };
  Part14End.prototype._rebuildBeamLayer = function () {
      this.beamDirty = false;
      this.beamXorEdge32.fill(0);
      var edgeBuf = this.beamXorEdge;
      var abQx = this.abQx;
      var abQy = this.abQy;
      var abBit = this.abBit;
      var qx = this.qxScratch;
      var qy = this.qyScratch;
      var count = this.abCount;
      for (var i = 0; i < count; i++) {
        var qBase = i * 4;
        qx[0] = abQx[qBase]; qx[1] = abQx[qBase + 1]; qx[2] = abQx[qBase + 2]; qx[3] = abQx[qBase + 3];
        qy[0] = abQy[qBase]; qy[1] = abQy[qBase + 1]; qy[2] = abQy[qBase + 2]; qy[3] = abQy[qBase + 3];
        fillPolyXorEdge(edgeBuf, qx, qy, 4, abBit[i]);
      }
    };
  Part14End.prototype._rebuildWideBeamLayer = function () {
      this.wideBeamDirty = false;
      this.wideBeamXorEdge32.fill(0);
      var loW = this.wBufLoW;
      var padLo = (loW - SRC_W) >>> 1;
      var edgeStride = this.wEdgeStride;
      var edgeBuf = this.wideBeamXorEdge;
      var abQx = this.abQx;
      var abQy = this.abQy;
      var abBit = this.abBit;
      var qx = this.qxScratch;
      var qy = this.qyScratch;
      var count = this.abCount;
      for (var i = 0; i < count; i++) {
        var qBase = i * 4;
        qx[0] = abQx[qBase] + padLo;
        qx[1] = abQx[qBase + 1] + padLo;
        qx[2] = abQx[qBase + 2] + padLo;
        qx[3] = abQx[qBase + 3] + padLo;
        qy[0] = abQy[qBase]; qy[1] = abQy[qBase + 1]; qy[2] = abQy[qBase + 2]; qy[3] = abQy[qBase + 3];
        fillPolyXorEdgeW(edgeBuf, edgeStride, loW, qx, qy, 4, abBit[i]);
      }
    };
  Part14End.prototype.render = function (outFb, width, height) {
      var fadeStep = this.vbl < FADE_STEPS.length ? FADE_STEPS[this.vbl] : 10;
      var pal32 = this.pal32Scratch;
      for (var i = 0; i < 32; i++) pal32[i] = fadeFromWhiteAbgr(this.beamPal[i], fadeStep);
      var tpal4 = this.tpal4Scratch;
      for (var i = 0; i < 4; i++) tpal4[i] = fadeFromWhiteAbgr(this.textPal[i], fadeStep);
      var textLayer = this.textLayer;
      var textRowNonEmpty = this.textRowNonEmpty;
      var wt = resolveWideTarget(width, height, this.wideLoW);
      if (wt) {
        var loW = wt.loW;
        var padLo = wt.padLo;
        this._ensureWideBuffers(loW);
        if (this.wideBeamDirty) this._rebuildWideBeamLayer();
        var wStar = this.wideStarburst[this.starIdx];
        var wTri = this.wideTriShifted;
        var wEdge = this.wideBeamXorEdge;
        var edgeStride = this.wEdgeStride;
        if (wt.hires) {
          for (var sy = 0; sy < SRC_H; sy++) {
            var rowOff = sy * loW;
            var eRow = sy * edgeStride;
            var dstBase = sy * width;
            var b = 0;
            if (textRowNonEmpty[sy] === 0) {
              for (var sx = 0, d = dstBase; sx < loW; sx++, d += 2) {
                var ev = wEdge[eRow + sx];
                if (ev !== 0) b ^= ev;
                var off = rowOff + sx;
                var c = pal32[wTri[off] | ((b & 7) << 1) | (wStar[off] & 1)];
                outFb[d] = c;
                outFb[d + 1] = c;
              }
            } else {
              var hrowOff = sy * HIRES_W;
              for (var sx = 0, d = dstBase; sx < loW; sx++, d += 2) {
                var ev = wEdge[eRow + sx];
                if (ev !== 0) b ^= ev;
                var off = rowOff + sx;
                var c = pal32[wTri[off] | ((b & 7) << 1) | (wStar[off] & 1)];
                var hx = (sx - padLo) << 1;
                if (hx >= 0 && hx < HIRES_W) {
                  var tv0 = textLayer[hrowOff + hx];
                  var tv1 = textLayer[hrowOff + hx + 1];
                  outFb[d] = tv0 !== 0 ? tpal4[tv0 & 3] : c;
                  outFb[d + 1] = tv1 !== 0 ? tpal4[tv1 & 3] : c;
                } else {
                  outFb[d] = c;
                  outFb[d + 1] = c;
                }
              }
            }
          }
          return;
        }
        for (var sy = 0; sy < SRC_H; sy++) {
          var rowOff = sy * loW;
          var eRow = sy * edgeStride;
          var b = 0;
          if (textRowNonEmpty[sy] === 0) {
            for (var sx = 0; sx < loW; sx++) {
              var ev = wEdge[eRow + sx];
              if (ev !== 0) b ^= ev;
              var off = rowOff + sx;
              outFb[off] = pal32[wTri[off] | ((b & 7) << 1) | (wStar[off] & 1)];
            }
          } else {
            var hrowOff = sy * HIRES_W;
            for (var sx = 0; sx < loW; sx++) {
              var ev = wEdge[eRow + sx];
              if (ev !== 0) b ^= ev;
              var off = rowOff + sx;
              var hx = (sx - padLo) << 1;
              var tv = (hx >= 0 && hx < HIRES_W) ? textLayer[hrowOff + hx] : 0;
              outFb[off] = tv !== 0
                ? tpal4[tv & 3]
                : pal32[wTri[off] | ((b & 7) << 1) | (wStar[off] & 1)];
            }
          }
        }
        return;
      }
      if (this.beamDirty) this._rebuildBeamLayer();
      var bgStar = this.starburst[this.starIdx];
      var triShifted = this.triMaskShifted;
      var edgeBuf = this.beamXorEdge;
      if (width === SRC_W && height === SRC_H) {
        for (var sy = 0; sy < SRC_H; sy++) {
          var rowOff = sy * SRC_W;
          var eRow = sy * BEAM_EDGE_STRIDE;
          var b = 0;
          if (textRowNonEmpty[sy] === 0) {
            for (var sx = 0; sx < SRC_W; sx++) {
              var ev = edgeBuf[eRow + sx];
              if (ev !== 0) b ^= ev;
              var off = rowOff + sx;
              outFb[off] = pal32[triShifted[off] | ((b & 7) << 1) | (bgStar[off] & 1)];
            }
          } else {
            var hrowOff = sy * HIRES_W;
            for (var sx = 0; sx < SRC_W; sx++) {
              var ev = edgeBuf[eRow + sx];
              if (ev !== 0) b ^= ev;
              var tv = textLayer[hrowOff + (sx << 1)];
              var off = rowOff + sx;
              outFb[off] = tv !== 0
                ? tpal4[tv & 3]
                : pal32[triShifted[off] | ((b & 7) << 1) | (bgStar[off] & 1)];
            }
          }
        }
        return;
      }
      if (width === HIRES_W && height === SRC_H) {
        for (var sy = 0; sy < SRC_H; sy++) {
          var rowOff = sy * SRC_W;
          var eRow = sy * BEAM_EDGE_STRIDE;
          var dstBase = sy * HIRES_W;
          var b = 0;
          if (textRowNonEmpty[sy] === 0) {
            for (var sx = 0, d = dstBase; sx < SRC_W; sx++, d += 2) {
              var ev = edgeBuf[eRow + sx];
              if (ev !== 0) b ^= ev;
              var off = rowOff + sx;
              var c = pal32[triShifted[off] | ((b & 7) << 1) | (bgStar[off] & 1)];
              outFb[d] = c;
              outFb[d + 1] = c;
            }
          } else {
            for (var sx = 0, d = dstBase; sx < SRC_W; sx++, d += 2) {
              var ev = edgeBuf[eRow + sx];
              if (ev !== 0) b ^= ev;
              var off = rowOff + sx;
              var c = pal32[triShifted[off] | ((b & 7) << 1) | (bgStar[off] & 1)];
              var tv0 = textLayer[d];
              var tv1 = textLayer[d + 1];
              outFb[d] = tv0 !== 0 ? tpal4[tv0 & 3] : c;
              outFb[d + 1] = tv1 !== 0 ? tpal4[tv1 & 3] : c;
            }
          }
        }
        return;
      }
      var rowScratch = this.beamRowScratch;
      var cachedSy = -1;
      for (var dy = 0; dy < height; dy++) {
        var sy = ((dy * SRC_H) / height) | 0;
        if (sy !== cachedSy) {
          cachedSy = sy;
          var eRow = sy * BEAM_EDGE_STRIDE;
          var b = 0;
          for (var sx = 0; sx < SRC_W; sx++) {
            b ^= edgeBuf[eRow + sx];
            rowScratch[sx] = b;
          }
        }
        var rowOff = sy * SRC_W;
        var hrowOff = sy * HIRES_W;
        var dstBase = dy * width;
        for (var dx = 0; dx < width; dx++) {
          var hx = ((dx * HIRES_W) / width) | 0;
          var tv = textLayer[hrowOff + hx];
          if (tv !== 0) {
            outFb[dstBase + dx] = tpal4[tv & 3];
            continue;
          }
          var sx = ((dx * SRC_W) / width) | 0;
          var off = rowOff + sx;
          var colIdx = triShifted[off] | ((rowScratch[sx] & 7) << 1) | (bgStar[off] & 1);
          outFb[dstBase + dx] = pal32[colIdx];
        }
      }
    };
    return { Part14End: Part14End };
  })();
  var Part14End = __mod16.Part14End;
  var __mod17 = (function () {
  var BLACK_ABGR = packAbgr(0, 0, 0);
  var ActiveStage = Object.freeze({
    PART1_INTRO: 'part1_intro',
    PART2_GLITCH: 'part2_glitch',
    PART2_VOXEL: 'part2_voxel',
    PART3_TITLE: 'part3_title',
    PART4_SPHERE: 'part4_sphere',
    PART5_GOURAUD: 'part5_gouraud',
    PART6_CRACK: 'part6_crack',
    PART7_BEAMS: 'part7_beams',
    PART8_VOID: 'part8_void',
    PART9_WARPER: 'part9_warper',
    PART10_FLASH: 'part10_flash',
    PART11_MORPH: 'part11_morph',
    PART12_PLASMA: 'part12_plasma',
    PART13_SCROLLER: 'part13_scroller',
    PART14_FLY: 'part14_fly',
    PART14_END: 'part14_end',
  });
  var STAGE_MENU = Object.freeze([
    { id: 'part1_intro',   pos: 0x00, row: 0x00, label: '01/18 Opening Credits' },
    { id: 'part2_glitch',  pos: 0x04, row: 0x3A, label: '02/18 Glitch Collapse' },
    { id: 'part2_voxel',   pos: 0x05, row: 0x00, label: '03/18 Voxel Landscape' },
    { id: 'part3_title',   pos: 0x07, row: 0x0A, label: '04/18 Nexus 7 Title' },
    { id: 'part4_sphere',  pos: 0x08, row: 0x00, label: '05/18 Golden-Ring Sphere' },
    { id: 'part5_gouraud', pos: 0x0A, row: 0x00, label: '06/18 Gouraud Pulse' },
    { id: 'part6_crack',   pos: 0x0C, row: 0x22, label: '07/18 Jagged Crack Shutter' },
    { id: 'part7_beams',   pos: 0x0C, row: 0x3C, label: '08/18 Volumetric Beams' },
    { id: 'part8_void',    pos: 0x0F, row: 0x00, label: '09/18 Shade Cluster' },
    { id: 'part8_percept', pos: 0x12, row: 0x32, label: '10/18 Use Your Perception' },
    { id: 'part9_warper',  pos: 0x13, row: 0x16, label: '11/18 Motion Blur' },
    { id: 'part10_flash',  pos: 0x18, row: 0x00, label: '12/18 3-Beat Reveal' },
    { id: 'part11_morph',  pos: 0x18, row: 0x0C, label: '13/18 Natural Motion' },
    { id: 'part11_ball',   pos: 0x1C, row: 0x3C, label: '14/18 Celtic Swirl Ball' },
    { id: 'part12_plasma', pos: 0x20, row: 0x00, label: '15/18 Plasma Zoom' },
    { id: 'part13_scroller', pos: 0x24, row: 0x00, label: '16/18 Raytraced Scroller' },
    { id: 'part14_fly',    pos: 0x27, row: 0x2E, label: '17/18 Flying 3D Triangle' },
    { id: 'part14_end',    pos: 0x27, row: 0x3F, label: '18/18 End Screen' },
  ]);
  function DemoEngine(assets, sampleRate) {
      if (sampleRate === undefined) sampleRate = 44100;
      initFixedLut(assets['sin_lut.bin']);
      this.assets = assets;
      this.music = new ModPlayer(assets['nexus7.mod'], sampleRate);
      this.part1 = new Part01Intro(assets);
      this.part2 = new Part02Voxel(assets);
      this.part3 = new Part03Title(assets);
      this.part4 = new Part04Sphere(assets);
      this.part5 = new Part05Gouraud(assets);
      this.part6 = new Part06Crack(assets);
      this.part7 = new Part07Beams(assets);
      this.part8 = new Part08Void(assets);
      this.part9 = new Part09Warper(assets);
      this.part10 = new Part10Flash(assets);
      this.part11 = new Part11Morph(assets);
      this.part12 = new Part12Plasma(assets);
      this.part13 = new Part13Scroller(assets);
      this.part14 = new Part14End(assets);
      this.paused = false;
      this.endReached = false;
      this.wideFlyHoldVbls = 0;
      this.vblCount = 0;
      this.lastSyncWord = 0;
      this.prevStage = ActiveStage.PART1_INTRO;
      this._fb43 = null;
      this._warmScratch = null;
      this._warmedStepsMask = 0;
    }
  DemoEngine.prototype._getWarmScratch = function (minLen) {
      if (!this._warmScratch || this._warmScratch.length < minLen) {
        this._warmScratch = new Uint32Array(minLen);
      }
      return this._warmScratch;
    };
  DemoEngine.prototype.syncWord = function () {
      return this.lastSyncWord;
    };
  DemoEngine.prototype.stageForSyncWord = function (sw) {
      if (this.endReached) return ActiveStage.PART14_END;
      if (sw < 0x043A) return ActiveStage.PART1_INTRO;
      if (sw < 0x0500) return ActiveStage.PART2_GLITCH;
      if (sw < 0x070A) return ActiveStage.PART2_VOXEL;
      if (sw < 0x0800) return ActiveStage.PART3_TITLE;
      if (sw < 0x0A00) return ActiveStage.PART4_SPHERE;
      if (sw < 0x0C22) return ActiveStage.PART5_GOURAUD;
      if (sw < 0x0C3C) return ActiveStage.PART6_CRACK;
      if (sw < 0x0F00) return ActiveStage.PART7_BEAMS;
      if (sw < 0x1316) return ActiveStage.PART8_VOID;
      if (sw < 0x1800) return ActiveStage.PART9_WARPER;
      if (sw < 0x180C) return ActiveStage.PART10_FLASH;
      if (sw < 0x2000) return ActiveStage.PART11_MORPH;
      if (sw < 0x2400) return ActiveStage.PART12_PLASMA;
      if (sw < 0x272E) return ActiveStage.PART13_SCROLLER;
      if (sw < 0x273F) return ActiveStage.PART14_FLY;
      return ActiveStage.PART14_END;
    };
  DemoEngine.prototype.currentStage = function () {
      return this.stageForSyncWord(this.lastSyncWord);
    };
  DemoEngine.prototype.activePartLabel = function () {
      switch (this.prevStage) {
        case ActiveStage.PART1_INTRO: return '01/18: Opening Credits (DLTA Vortex)';
        case ActiveStage.PART2_GLITCH: return '02/18: Glitch Collapse ($04:3A)';
        case ActiveStage.PART2_VOXEL: return '03/18: Voxel Landscape + Logo ($05:00)';
        case ActiveStage.PART3_TITLE: return '04/18: Nexus 7 Title ($07:0A)';
        case ActiveStage.PART4_SPHERE: return '05/18: Golden-Ring Sphere ($08:00)';
        case ActiveStage.PART5_GOURAUD:
          return this.part5.useMesh2
            ? '06/18: Gouraud Pulse — Mesh 2 ($0A:00)'
            : '06/18: Gouraud Pulse — Torus ($0A:00)';
        case ActiveStage.PART6_CRACK: return '07/18: Jagged Crack Shutter ($0C:22)';
        case ActiveStage.PART7_BEAMS: return '08/18: Volumetric Light Beams ($0C:3C)';
        case ActiveStage.PART6_CRACK:
          return this.wideLoW > 320;
        case ActiveStage.PART8_VOID:
          return this.part8.inPhaseB
            ? '10/18: Use Your Perception ($12:32)'
            : '09/18: Shade Cluster ($0F:00)';
        case ActiveStage.PART9_WARPER: return '11/18: Motion Blur ($13:16)';
        case ActiveStage.PART10_FLASH: return '12/18: 3-Beat Title Reveal ($18:00)';
        case ActiveStage.PART11_MORPH:
          return this.part11.isSpherePhase
            ? '14/18: Celtic Swirl Ball ($1C:3C)'
            : '13/18: Natural Motion (3D Lamp) ($18:0C)';
        case ActiveStage.PART12_PLASMA: return '15/18: Plasma Zoom ($20:00)';
        case ActiveStage.PART13_SCROLLER: return '16/18: Raytraced Scroller ($24:00)';
        case ActiveStage.PART14_FLY: return '17/18: Flying 3D Triangle ($27:2E)';
        case ActiveStage.PART14_END: return '18/18: End Screen (Nexus 7)';
        default: return 'Nexus 7';
      }
    };
  DemoEngine.prototype.resetStage = function (stage) {
      switch (stage) {
        case ActiveStage.PART1_INTRO: break;
        case ActiveStage.PART2_GLITCH: this.part2.glitchVbl = 0; break;
        case ActiveStage.PART2_VOXEL: this.part2.reset(); break;
        case ActiveStage.PART3_TITLE: this.part3.reset(); break;
        case ActiveStage.PART4_SPHERE: this.part4.reset(); break;
        case ActiveStage.PART5_GOURAUD: this.part5.reset(); break;
        case ActiveStage.PART6_CRACK: this.part6.reset(); break;
        case ActiveStage.PART7_BEAMS: this.part7.reset(); break;
        case ActiveStage.PART6_CRACK:
          return this.wideLoW > 320;
        case ActiveStage.PART8_VOID: this.part8.reset(); break;
        case ActiveStage.PART9_WARPER: this.part9.reset(); break;
        case ActiveStage.PART10_FLASH: this.part10.reset(); break;
        case ActiveStage.PART11_MORPH: this.part11.reset(); break;
        case ActiveStage.PART12_PLASMA: this.part12.reset(); break;
        case ActiveStage.PART13_SCROLLER: this.part13.reset(); break;
        case ActiveStage.PART14_FLY: this.part14.resetFly(); break;
        case ActiveStage.PART14_END: this.part14.reset(); break;
      }
    };
  DemoEngine.prototype.jumpToStage = function (stageId) {
      if (stageId === 'part8_percept') {
        this.endReached = false;
        this.music.seek(0x12, 0x32);
        this.lastSyncWord = 0x1232;
        this.part8.reset();
        this.part8.inPhaseB = true;
        this.prevStage = ActiveStage.PART8_VOID;
        return { pos: 0x12, row: 0x32 };
      }
      if (stageId === 'part11_ball') {
        this.endReached = false;
        this.music.seek(0x1C, 0x3C);
        this.lastSyncWord = 0x1C3C;
        this.part11.reset();
        this.part11.isSpherePhase = true;
        this.prevStage = ActiveStage.PART11_MORPH;
        return { pos: 0x1C, row: 0x3C };
      }
      var targets = {
        part1_intro: [0x00, 0x00],
        part2_glitch: [0x04, 0x3A],
        part2_voxel: [0x05, 0x00],
        part3_title: [0x07, 0x0A],
        part4_sphere: [0x08, 0x00],
        part5_gouraud: [0x0A, 0x00],
        part6_crack: [0x0C, 0x22],
        part7_beams: [0x0C, 0x3C],
        part8_void: [0x0F, 0x00],
        part9_warper: [0x13, 0x16],
        part10_flash: [0x18, 0x00],
        part11_morph: [0x18, 0x0C],
        part12_plasma: [0x20, 0x00],
        part13_scroller: [0x24, 0x00],
        part14_fly: [0x27, 0x2E],
        part14_end: [0x27, 0x3F],
      };
      var target = targets[stageId] || [0, 0];
      var pos = target[0];
      var row = target[1];
      this.endReached = stageId === ActiveStage.PART14_END;
      this.wideFlyHoldVbls = 0;
      this.music.seek(pos, row);
      this.lastSyncWord = (pos << 8) | row;
      if (stageId === ActiveStage.PART1_INTRO) {
        this.part1.reset();
      } else if (stageId === ActiveStage.PART2_GLITCH && this.part1.vblTick < 128) {
        for (var i = 0; i < 128; i++) this.part1.stepVbl();
      }
      this.resetStage(stageId);
      this.prevStage = this.stageForSyncWord(this.lastSyncWord);
      return { pos: pos, row: row };
    };
  DemoEngine.prototype.stepVbl = function (externalSyncWord) {
      if (this.paused) return;
      this.vblCount++;
      var sw = externalSyncWord !== undefined ? externalSyncWord : this.music.syncWord();
      this.lastSyncWord = sw;
      var isWide = !!(this.wideEnabled || this.wideLoW > 320);
      var stage;
      if (
        isWide &&
        this.prevStage === ActiveStage.PART13_SCROLLER &&
        this.part13.flatMode &&
        !this.part13.scrollExited
      ) {
        stage = ActiveStage.PART13_SCROLLER;
      } else if (
        isWide &&
        this.prevStage === ActiveStage.PART13_SCROLLER &&
        this.part13.flatMode &&
        this.part13.scrollExited &&
        sw >= 0x272E
      ) {
        this.wideFlyHoldVbls = 95;
        stage = ActiveStage.PART14_FLY;
      } else if (
        isWide &&
        this.prevStage === ActiveStage.PART14_FLY &&
        (this.wideFlyHoldVbls > 0 || sw < 0x273F)
      ) {
        if (this.wideFlyHoldVbls > 0) this.wideFlyHoldVbls--;
        stage = ActiveStage.PART14_FLY;
      } else {
        if (sw >= 0x273F) this.endReached = true;
        stage = this.stageForSyncWord(sw);
      }
      if (stage !== this.prevStage) {
        this.resetStage(stage);
        this.prevStage = stage;
      }
      switch (stage) {
        case ActiveStage.PART1_INTRO: this.part1.stepVbl(); break;
        case ActiveStage.PART2_GLITCH: this.part2.stepGlitchVbl(); break;
        case ActiveStage.PART2_VOXEL: this.part2.stepVoxelVbl(sw); break;
        case ActiveStage.PART3_TITLE: this.part3.stepVbl(sw); break;
        case ActiveStage.PART4_SPHERE: this.part4.stepVbl(); break;
        case ActiveStage.PART5_GOURAUD: this.part5.stepVbl(); break;
        case ActiveStage.PART6_CRACK: this.part6.stepVbl(); break;
        case ActiveStage.PART7_BEAMS: this.part7.stepVbl(); break;
        case ActiveStage.PART6_CRACK:
          return this.wideLoW > 320;
        case ActiveStage.PART8_VOID: this.part8.stepVbl(sw); break;
        case ActiveStage.PART9_WARPER: this.part9.stepVbl(sw); break;
        case ActiveStage.PART10_FLASH: this.part10.stepVbl(sw); break;
        case ActiveStage.PART11_MORPH: this.part11.stepVbl(sw); break;
        case ActiveStage.PART12_PLASMA: this.part12.stepVbl(); break;
        case ActiveStage.PART13_SCROLLER: this.part13.stepVbl(); break;
        case ActiveStage.PART14_FLY: this.part14.stepFlyVbl(); break;
        case ActiveStage.PART14_END: this.part14.stepVbl(); break;
      }
    };
  DemoEngine.prototype.render = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      if (this.prevStage === ActiveStage.PART2_VOXEL) {
        this.part2.renderVoxel(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART3_TITLE) {
        this.part3.render(outFb, width, height);
        return;
      }
      if (this.prevStage === ActiveStage.PART4_SPHERE) {
        this.part4.render(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART5_GOURAUD) {
        this.part5.render(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART6_CRACK) {
        this.part6.render(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART7_BEAMS) {
        this.part7.render(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART8_VOID) {
        this.part8.render(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART9_WARPER) {
        this.part9.render(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART10_FLASH) {
        this.part10.render(outFb, width, height);
        return;
      }
      if (this.prevStage === ActiveStage.PART11_MORPH) {
        this.part11.render(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART12_PLASMA) {
        this.part12.render(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART13_SCROLLER) {
        this.part13.render(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART14_FLY) {
        this.part14.renderFly(outFb, width, height, alpha);
        return;
      }
      if (this.prevStage === ActiveStage.PART14_END) {
        this.part14.render(outFb, width, height);
        return;
      }
      if (width === 640 || width === 320) {
        this._renderStage(outFb, width, height, alpha);
        return;
      }
      var coreW = (this.wideLoW > 320 && width === this.wideLoW)
        ? 320
        : (width >= 640 ? 640 : 320);
      var need = coreW * height;
      if (!this._fb43 || this._fb43.length !== need) {
        this._fb43 = new Uint32Array(need);
      }
      var coreFb = this._fb43;
      this._renderStage(coreFb, coreW, height, alpha);
      var padX = (width - coreW) >> 1;
      var rightStart = padX + coreW;
      for (var y = 0; y < height; y++) {
        var dstRow = y * width;
        var srcRow = y * coreW;
        outFb.fill(BLACK_ABGR, dstRow, dstRow + padX);
        outFb.set(coreFb.subarray(srcRow, srcRow + coreW), dstRow + padX);
        outFb.fill(BLACK_ABGR, dstRow + rightStart, dstRow + width);
      }
    };
  DemoEngine.prototype._renderStage = function (outFb, width, height, alpha) { if (alpha === undefined) alpha = 0;
      switch (this.prevStage) {
        case ActiveStage.PART1_INTRO: this.part1.render(outFb, width, height); break;
        case ActiveStage.PART2_GLITCH: this.part2.renderGlitch(this.part1, outFb, width, height); break;
        case ActiveStage.PART2_VOXEL: this.part2.renderVoxel(outFb, width, height, alpha); break;
        case ActiveStage.PART3_TITLE: this.part3.render(outFb, width, height); break;
        case ActiveStage.PART4_SPHERE: this.part4.render(outFb, width, height, alpha); break;
        case ActiveStage.PART5_GOURAUD: this.part5.render(outFb, width, height, alpha); break;
        case ActiveStage.PART6_CRACK: this.part6.render(outFb, width, height); break;
        case ActiveStage.PART7_BEAMS: this.part7.render(outFb, width, height, alpha); break;
        case ActiveStage.PART8_VOID: this.part8.render(outFb, width, height, alpha); break;
        case ActiveStage.PART9_WARPER: this.part9.render(outFb, width, height, alpha); break;
        case ActiveStage.PART10_FLASH: this.part10.render(outFb, width, height); break;
        case ActiveStage.PART11_MORPH: this.part11.render(outFb, width, height, alpha); break;
        case ActiveStage.PART12_PLASMA: this.part12.render(outFb, width, height, alpha); break;
        case ActiveStage.PART13_SCROLLER: this.part13.render(outFb, width, height, alpha); break;
        case ActiveStage.PART14_FLY: this.part14.renderFly(outFb, width, height, alpha); break;
        case ActiveStage.PART14_END: this.part14.render(outFb, width, height); break;
      }
    };
  DemoEngine.prototype.setHardwareSpriteMode = function (enabled) {
      this.part1.suppressText = !!enabled;
      this.part9.suppressSprite = !!enabled;
      this.part11.suppressSphereSprite = !!enabled;
      this.part12.suppressSprite = !!enabled;
    };
  DemoEngine.prototype.setWebDisplayEnhancements = function (enabled) {
      var on = !!enabled;
      this.part2.logoTopY = on ? 5 : 0;
      this.part9.fullWidth43 = on;
    };
  DemoEngine.prototype.setWideWidth = function (loW) {
      var w = (loW && loW > 320) ? (loW | 0) : 0;
      var on = w > 320;
      this.wideLoW = w;
      this.part2.wideLoW = w;
      this.part3.wideLoW = w;
      this.part4.wideLoW = w;
      this.part5.wideLoW = w;
      this.part6.wideLoW = w;
      this.part6.wideEnabled = on;
      this.part7.wideLoW = w;
      this.part8.wideLoW = w;
      this.part9.wideLoW = w;
      this.part9.wideEnabled = on;
      this.part10.wideLoW = w;
      this.part11.wideLoW = w;
      this.part12.wideLoW = w;
      this.part12.wideEnabled = on;
      this.part13.wideLoW = w;
      this.part13.wideEnabled = on;
      this.part14.wideLoW = w;
    };
  DemoEngine.prototype.setWidescreenHint = function (enabled) {
      this.setWideWidth(enabled ? 424 : 0);
    };
  DemoEngine.prototype.prepareWideStep = function (stepIdx) {
      if ((this._warmedStepsMask & (1 << stepIdx)) !== 0) return true;
      var loW = this.wideLoW > 320 ? this.wideLoW : 320;
      var isWide = loW > 320;
      var padLo = (loW - 320) >>> 1;
      var scratch = this._getWarmScratch(loW * 2 * 256);
      switch (stepIdx) {
        case 0:
          if (!isWide && !this.part9.fullWidth43) {
            this._warmedStepsMask |= 1;
            return true;
          }
          if (!this.part9.stepWideTexBuild()) return false;
          this.part9._ensureWideBuffers(loW);
          this._warmedStepsMask |= 1;
          return true;
        case 1:
          this.part11.warmup(loW, padLo, scratch);
          if (isWide) getWideBg(this.part11.bg11b, 'part11b', loW);
          this.part5.warmup(loW, scratch);
          this._warmedStepsMask |= 2;
          return true;
        case 2:
          if (isWide) {
            this.part14._ensureWideBuffers(loW);
            this.part13._ensureWideBuffers(loW);
          }
          this.part7.warmup(loW, scratch);
          this._warmedStepsMask |= 4;
          return true;
        case 3:
          this.part8.warmup(loW, true, scratch);
          this.part6.warmup(loW, isWide, scratch);
          if (isWide) {
            this.part12._ensureWideBuffers(loW);
            getWideBg(this.part4.bgPixels, 'part04', loW);
            this.part2._ensureWideCols(loW >>> 2);
          }
          this._warmedStepsMask |= 8;
          return true;
        default:
          return true;
      }
    };
  DemoEngine.prototype.preparePart4 = function () {
      if ((this._warmedStepsMask & 16) !== 0) return;
      var loW = this.wideLoW > 320 ? this.wideLoW : 320;
      this.part4.warmup(this._getWarmScratch(loW * 2 * 256));
      this._warmedStepsMask |= 16;
    };
  DemoEngine.prototype.warmupPart1Slice = function (sliceIdx, width, height, scratchFb) {
      return this.part1.warmupSlice(sliceIdx, width, height, scratchFb);
    };
  DemoEngine.prototype.setEndScreenEasterEggYear = function (year) {
      this.part14.setEasterEggYear(year);
    };
  DemoEngine.prototype.isInterpolatedStage = function () {
      switch (this.prevStage) {
        case ActiveStage.PART1_INTRO:
          return this.part1.suppressText && this.part1.vblTick >= 0x190 && !this.part1.creditsDone &&
            (this.part1.wordTick <= 0x80 || this.part1.wordTick >= 0xF2);
        case ActiveStage.PART2_VOXEL:
          return this.part2.hasPrevVoxel && !this.part2.flashWhite;
        case ActiveStage.PART4_SPHERE:
          return this.part4.hasPrevSphere;
        case ActiveStage.PART5_GOURAUD:
          return this.part5.hasPrevGouraud;
        case ActiveStage.PART6_CRACK:
          return this.part6.hasPrevCrack;
        case ActiveStage.PART7_BEAMS:
          return this.part7.hasPrevBeams;
        case ActiveStage.PART8_VOID:
          return this.part8.inPhaseB ? !this.part8.pbHidden : this.part8.hasPrevVoid;
        case ActiveStage.PART9_WARPER:
          return !this.part9.suppressSprite && this.part9.displayOn &&
            this.part9.sprVisible && this.part9.prevSprVisible &&
            this.part9.sprHx !== this.part9.prevSprHx;
        case ActiveStage.PART11_MORPH:
          return this.part11.isSpherePhase && this.part11.hasPrevSpherePos;
        case ActiveStage.PART12_PLASMA:
          return !this.part12.done && !this.part12.suppressSprite;
        case ActiveStage.PART13_SCROLLER:
          return this.part13.vbl > 4;
        case ActiveStage.PART14_FLY:
          return this.part14.hasPrevFly && this.part14.prevProjZ !== this.part14.curProjZ;
        default:
          return false;
      }
    };
  DemoEngine.prototype.isHiresStage = function () {
      switch (this.prevStage) {
        case ActiveStage.PART1_INTRO:
        case ActiveStage.PART2_GLITCH:
        case ActiveStage.PART2_VOXEL:
        case ActiveStage.PART6_CRACK:
        case ActiveStage.PART8_VOID:
        case ActiveStage.PART10_FLASH:
        case ActiveStage.PART14_END:
          return true;
        case ActiveStage.PART9_WARPER:
        case ActiveStage.PART12_PLASMA:
          return !this.part9.suppressSprite;
        default:
          return false;
      }
    };
  DemoEngine.prototype.getHardwareSprite = function (alpha) { if (alpha === undefined) alpha = 0;
      if (this.prevStage === ActiveStage.PART9_WARPER) return this.part9.getHardwareSprite(alpha);
      if (this.prevStage === ActiveStage.PART12_PLASMA) return this.part12.getHardwareSprite(alpha);
      return null;
    };
  DemoEngine.prototype.getPart1Sprites = function (alpha) { if (alpha === undefined) alpha = 0;
      if (this.prevStage === ActiveStage.PART1_INTRO) return this.part1.getTextSprites(alpha);
      return null;
    };
  DemoEngine.prototype.getPart11SphereSprite = function (alpha) { if (alpha === undefined) alpha = 0;
      if (this.prevStage === ActiveStage.PART11_MORPH && this.part11.suppressSphereSprite) {
        return this.part11.getSphereSprite(alpha);
      }
      return null;
    };
  DemoEngine.prototype.getPart13GlState = function (alpha) { if (alpha === undefined) alpha = 0;
      if (this.prevStage === ActiveStage.PART13_SCROLLER) {
        return this.part13.getGlFrameState(alpha, this.wideLoW > 320 ? this.wideLoW : 320);
      }
      return null;
    };
    return { ActiveStage: ActiveStage, STAGE_MENU: STAGE_MENU, DemoEngine: DemoEngine };
  })();
  var ActiveStage = __mod17.ActiveStage, STAGE_MENU = __mod17.STAGE_MENU, DemoEngine = __mod17.DemoEngine;
__root.Nexus7Engine = { DemoEngine: DemoEngine, ActiveStage: ActiveStage, STAGE_MENU: STAGE_MENU };
})();
