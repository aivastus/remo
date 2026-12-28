//! Bare-Metal HTTP/1.1 Direct Live Video Server on Port 80 (`http://remox.local/` & `http://10.0.0.155/`)!
//! Zero Linux, zero nginx, zero Mac proxy — connect Safari / Chrome / iPhone directly to the Raspberry Pi:
//!   - GET /        -> Minimal pure-OLED HTML5 <canvas> viewer with live app switcher & RLE16 JIT decoder
//!   - GET /stream  -> Single persistent TCP binary stream of Core 3's triple-buffered 640x360 RLE16 frames
//!                     Header per frame (16 bytes LE): "RMO3" | w:u16 | h:u16 | seq:u32 | byte_len:u32
//!   - GET /app/<n> -> Live switch REMOX mode (0=desktop, 1=nexus7, 2=testcard, 3=js, 4=rex, 5=v3d)

const std = @import("std");
const hw = @import("hw.zig");
const tcp = @import("tcp.zig");
const multikernel = @import("multikernel.zig");
const shell = @import("shell.zig");

const INDEX_HTML =
    "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: text/html; charset=utf-8\r\n" ++
    "Cache-Control: no-store\r\n" ++
    "Connection: close\r\n\r\n" ++
    "<!doctype html><html><head><meta charset=utf-8><meta name=viewport content=\"width=device-width,initial-scale=1\">" ++
    "<title>REMOX Live // Direct Pi Stream</title>" ++
    "<style>*{box-sizing:border-box}body{margin:0;background:#000;color:#ebebeb;font:12px ui-monospace,Menlo,monospace;" ++
    "display:flex;flex-direction:column;align-items:center;justify-content:center;min-height:100vh;padding:12px}" ++
    "canvas{width:min(98vw,1920px);aspect-ratio:16/9;border:1px solid #777;background:#000;display:block}" ++
    "#bar{margin:10px 0 8px;color:#9a9a9a;text-align:center;font-variant-numeric:tabular-nums}" ++
    ".row{display:flex;gap:8px;flex-wrap:wrap;justify-content:center;margin-bottom:6px}" ++
    "button{background:#000;color:#ebebeb;border:1px solid #777;padding:5px 12px;font:inherit;cursor:pointer}" ++
    "button:hover{border-color:#e04828;color:#e04828}</style></head><body>" ++
    "<canvas id=c width=960 height=540></canvas>" ++
    "<div id=bar>Connecting directly to REMOX Port 80...</div>" ++
    "<div class=row>" ++
    "<button onclick=res(0)>640x360 FAST</button>" ++
    "<button onclick=res(1)>960x540 HD</button>" ++
    "<button onclick=res(2)>1920x1080 FULL HD</button>" ++
    "<span style=color:#555>|</span>" ++
    "<button onclick=go(0)>DESKTOP</button>" ++
    "<button onclick=go(5)>V3D 12-QPU 3D</button>" ++
    "<button onclick=go(1)>NEXUS 7</button>" ++
    "<button onclick=go(3)>JS 16:9</button>" ++
    "<button onclick=go(4)>RPL JIT</button>" ++
    "<button onclick=go(2)>TESTCARD</button>" ++
    "</div><script>" ++
    "const c=document.getElementById('c'),x=c.getContext('2d',{alpha:false}),bar=document.getElementById('bar');" ++
    "let img=x.createImageData(960,540),p32=new Uint32Array(img.data.buffer);" ++
    "const R5=new Uint32Array(32),G6=new Uint32Array(64),B5=new Uint32Array(32);" ++
    "for(let i=0;i<32;i++){R5[i]=(i*255/31)|0;B5[i]=((i*255/31)|0)<<16;}" ++
    "for(let i=0;i<64;i++)G6[i]=((i*255/63)|0)<<8;" ++
    "function go(n){fetch('/app/'+n);}" ++
    "function res(n){fetch('/res/'+n);}" ++
    "function dec(fw,fh,ab){if(c.width!==fw||c.height!==fh){c.width=fw;c.height=fh;img=x.createImageData(fw,fh);p32=new Uint32Array(img.data.buffer);}" ++
    "const w=new Uint16Array(ab);let i=0,o=0,n=w.length,m=p32.length;" ++
    "while(i<n&&o<m){const h=w[i++],cnt=(h&32767)+1;if(h&32768){const v=w[i++],col=0xFF000000|R5[v>>>11]|G6[(v>>>5)&63]|B5[v&31],e=Math.min(o+cnt,m);p32.fill(col,o,e);o=e;}" ++
    "else{const e=Math.min(o+cnt,m);while(o<e){const v=w[i++];p32[o++]=0xFF000000|R5[v>>>11]|G6[(v>>>5)&63]|B5[v&31];}}}x.putImageData(img,0,0);}" ++
    "async function run(){let f=0,t0=performance.now(),fps=0;while(true){try{" ++
    "const res=await fetch('/stream');const rd=res.body.getReader();" ++
    "let buf=new Uint8Array(0);" ++
    "while(true){const{value,done}=await rd.read();if(done)break;" ++
    "const nb=new Uint8Array(buf.length+value.length);nb.set(buf);nb.set(value,buf.length);buf=nb;" ++
    "while(buf.length>=16){" ++
    "if(buf[0]!==82||buf[1]!==77||buf[2]!==79||buf[3]!==51){buf=buf.subarray(1);continue;}" ++
    "const dv=new DataView(buf.buffer,buf.byteOffset,16);" ++
    "const fw=dv.getUint16(4,true),fh=dv.getUint16(6,true),seq=dv.getUint32(8,true),blen=dv.getUint32(12,true);" ++
    "if(buf.length<16+blen)break;" ++
    "const fr=buf.slice(16,16+blen);buf=buf.subarray(16+blen);" ++
    "dec(fw,fh,fr.buffer);f++;const now=performance.now();if(now-t0>=750){fps=f*1000/(now-t0);f=0;t0=now;}" ++
    "bar.textContent=`REMOX DIRECT TCP (${location.host})  |  ${fw}x${fh} RLE16  |  ${fps.toFixed(1)} FPS  |  ${(blen/1024).toFixed(1)} KB  |  Core3 #${seq}`;}" ++
    "}}catch(e){bar.textContent='Reconnecting to REMOX...';await new Promise(r=>setTimeout(r,300));}}}" ++
    "run();</script></body></html>";

const STREAM_HDR =
    "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: application/octet-stream\r\n" ++
    "X-Content-Type-Options: nosniff\r\n" ++
    "Cache-Control: no-store, no-transform\r\n" ++
    "Connection: close\r\n\r\n";

const OK_HDR =
    "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: text/plain\r\n" ++
    "Content-Length: 2\r\n" ++
    "Connection: close\r\n\r\nOK";

const NOT_FOUND_HDR =
    "HTTP/1.1 404 Not Found\r\n" ++
    "Content-Length: 0\r\n" ++
    "Connection: close\r\n\r\n";

const HttpPhase = enum {
    idle,
    wait_req,
    send_static,
    streaming,
};

const HttpSession = struct {
    phase: HttpPhase = .idle,
    static_slice: []const u8 = &.{},
    static_off: usize = 0,
    // Persistent /stream state
    frame_active: bool = false,
    frame_slot: usize = 0,
    frame_len: usize = 0,
    frame_off: usize = 0,
    last_sent_seq: u32 = 0,

    fn reset(self: *HttpSession) void {
        self.* = .{};
    }

    fn poll(self: *HttpSession, conn: *tcp.TcpConn) shell.ShellEffect {
        if (conn.state == .closed) {
            self.reset();
            return .none;
        }
        if (conn.just_accepted) {
            conn.just_accepted = false;
            self.reset();
            self.phase = .wait_req;
        }

        switch (self.phase) {
            .idle => return .none,
            .wait_req => {
                const rx = conn.rxSlice();
                if (rx.len == 0) return .none;
                // Wait until end of request line (or header end)
                const nl = std.mem.indexOfScalar(u8, rx, '\n') orelse {
                    if (rx.len > 1024) conn.close();
                    return .none;
                };
                const line = rx[0..nl];
                conn.consumeRx(rx.len);

                if (std.mem.startsWith(u8, line, "GET /stream")) {
                    multikernel.touchVideoStream();
                    _ = conn.writeTx(STREAM_HDR);
                    self.phase = .streaming;
                    self.frame_active = false;
                    self.last_sent_seq = 0;
                    return .none;
                }
                if (std.mem.startsWith(u8, line, "GET /res/") and line.len >= 10) {
                    const ch = line[9];
                    if (ch >= '0' and ch <= '2') {
                        multikernel.setStreamMode(ch - '0');
                    }
                    _ = conn.writeTx(OK_HDR);
                    conn.close();
                    self.phase = .idle;
                    return .none;
                }
                if (std.mem.startsWith(u8, line, "GET /app/") and line.len >= 10) {
                    const ch = line[9];
                    _ = conn.writeTx(OK_HDR);
                    conn.close();
                    self.phase = .idle;
                    if (ch >= '0' and ch <= '5') {
                        return .{ .set_app = ch - '0' };
                    }
                    return .none;
                }
                if (std.mem.startsWith(u8, line, "GET / ") or std.mem.startsWith(u8, line, "GET /index")) {
                    self.static_slice = INDEX_HTML;
                    self.static_off = 0;
                    self.phase = .send_static;
                    return .none;
                }
                _ = conn.writeTx(NOT_FOUND_HDR);
                conn.close();
                self.phase = .idle;
                return .none;
            },
            .send_static => {
                if (self.static_off < self.static_slice.len) {
                    const n = conn.writeTx(self.static_slice[self.static_off..]);
                    self.static_off += n;
                }
                if (self.static_off >= self.static_slice.len) {
                    conn.close();
                    self.phase = .idle;
                }
                return .none;
            },
            .streaming => {
                // Keep Core 3 HD RLE16 encoder awake!
                multikernel.touchVideoStream();
                if (conn.rx_len > 0) conn.consumeRx(conn.rx_len);

                // Pump as many bytes as fit into TCP's 32 KB TX window!
                if (!self.frame_active) {
                    const cur_seq = @atomicLoad(u32, &multikernel.stream_frame_seq, .acquire);
                    if (cur_seq == 0) {
                        multikernel.captureStreamFrameOnCore3();
                    }
                    const latest_seq = @atomicLoad(u32, &multikernel.stream_frame_seq, .acquire);
                    if (latest_seq == 0 or latest_seq == self.last_sent_seq) return .none;
                    if (conn.txFree() < 64) return .none;

                    const slot = multikernel.latchStreamTxSlot();
                    const blen = @atomicLoad(u32, &multikernel.stream_rle_bytes[slot], .acquire);
                    const sw = @atomicLoad(u32, &multikernel.stream_slot_w[slot], .acquire);
                    const sh = @atomicLoad(u32, &multikernel.stream_slot_h[slot], .acquire);
                    if (blen == 0) return .none;

                    var hdr: [16]u8 = undefined;
                    @memcpy(hdr[0..4], "RMO3");
                    std.mem.writeInt(u16, hdr[4..6], @truncate(sw), .little);
                    std.mem.writeInt(u16, hdr[6..8], @truncate(sh), .little);
                    std.mem.writeInt(u32, hdr[8..12], latest_seq, .little);
                    std.mem.writeInt(u32, hdr[12..16], blen, .little);
                    _ = conn.writeTx(&hdr);

                    self.frame_slot = slot;
                    self.frame_len = blen;
                    self.frame_off = 0;
                    self.last_sent_seq = latest_seq;
                    self.frame_active = true;
                }

                if (self.frame_active and conn.txFree() > 0) {
                    const src_bytes: [*]const u8 = @ptrCast(multikernel.streamSlotPtr(self.frame_slot));
                    const rem = self.frame_len - self.frame_off;
                    const take = @min(rem, conn.txFree());
                    if (take > 0) {
                        const written = conn.writeTx(src_bytes[self.frame_off .. self.frame_off + take]);
                        self.frame_off += written;
                    }
                    if (self.frame_off >= self.frame_len) {
                        self.frame_active = false;
                    }
                }
                return .none;
            },
        }
    }
};

pub const HttpServer = struct {
    sessions: [tcp.MAX_CONNS]HttpSession = @splat(.{}),

    pub fn pollAll(self: *HttpServer, tcp_stack: *tcp.TcpStack) shell.ShellEffect {
        for (&tcp_stack.conns, 0..) |*conn, idx| {
            if (conn.state != .closed and conn.local_port != tcp.HTTP_PORT) continue;
            if (conn.state == .closed) {
                self.sessions[idx].reset();
                continue;
            }
            const eff = self.sessions[idx].poll(conn);
            if (eff != .none) return eff;
        }
        return .none;
    }
};
