//! Bare-Metal HTTP/1.1 Direct Live Video Server on Port 80 (`http://remox.local/` & `http://10.0.0.155/`)!
//! Zero Linux, zero nginx, zero Mac proxy — connect Safari / Chrome / ffplay / VLC directly to the Raspberry Pi:
//!   - GET /         -> Minimal pure-OLED HTML5 <canvas> viewer with Hardware H.264 WebCodecs (M1 Silicon!) + RLE16!
//!   - GET /h264     -> Live 1280x720 VideoCore IV Hardware H.264 stream (20B header: "H264"|w|h|seq|flags|len + Annex-B)
//!   - GET /h264.raw -> Pure raw Annex-B H.264 elementary stream (plays directly in ffplay / VLC / VideoToolbox!)
//!   - GET /stream   -> Live 640x360 / 960x540 / 1920x1080 Core 3 RLE16 binary stream
//!   - GET /app/<n>  -> Live switch REMOX mode (0=desktop, 1=nexus7, 2=testcard, 3=js, 4=rex, 5=v3d)

const std = @import("std");
const hw = @import("hw.zig");
const tcp = @import("tcp.zig");
const multikernel = @import("multikernel.zig");
const vchiq = @import("vchiq.zig");
const shell = @import("shell.zig");

const INDEX_HTML =
    "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: text/html; charset=utf-8\r\n" ++
    "Cache-Control: no-store\r\n" ++
    "Connection: close\r\n\r\n" ++
    "<!doctype html><html><head><meta charset=utf-8><meta name=viewport content=\"width=device-width,initial-scale=1\">" ++
    "<title>REMOX Live // VC4 H.264 Silicon -> M1 Media Engine</title>" ++
    "<style>*{box-sizing:border-box}body{margin:0;background:#000;color:#ebebeb;font:12px ui-monospace,Menlo,monospace;" ++
    "display:flex;flex-direction:column;align-items:center;justify-content:center;min-height:100vh;padding:12px}" ++
    "canvas{width:min(98vw,1920px);aspect-ratio:16/9;border:1px solid #777;background:#000;display:block}" ++
    "#bar{margin:10px 0 6px;color:#9a9a9a;text-align:center;font-variant-numeric:tabular-nums}" ++
    "#tip{margin:0 0 8px;color:#666;font-size:11px;text-align:center}" ++
    ".row{display:flex;gap:8px;flex-wrap:wrap;justify-content:center;margin-bottom:6px}" ++
    "button{background:#000;color:#ebebeb;border:1px solid #777;padding:5px 12px;font:inherit;cursor:pointer}" ++
    "button.hi{border-color:#e04828;color:#e04828}" ++
    "button:hover{border-color:#e04828;color:#e04828}</style></head><body>" ++
    "<canvas id=c width=1920 height=1080></canvas>" ++
    "<div id=bar>Connecting directly to REMOX Port 80...</div>" ++
    "<div id=tip></div>" ++
    "<div class=row>" ++
    "<button class=hi onclick=setH264(1)>1080p H.264 HW</button>" ++
    "<button onclick=setH264(0)>720p H.264 HW</button>" ++
    "<button onclick=setRle(0)>640x360 RLE</button>" ++
    "<button onclick=setRle(1)>960x540 RLE</button>" ++
    "<button onclick=setRle(2)>1080p RLE</button>" ++
    "<span style=color:#555>|</span>" ++
    "<button onclick=go(0)>DESKTOP</button>" ++
    "<button onclick=go(5)>V3D 12-QPU 3D</button>" ++
    "<button onclick=go(1)>NEXUS 7</button>" ++
    "<button onclick=go(3)>JS 16:9</button>" ++
    "<button onclick=go(4)>RPL JIT</button>" ++
    "<button onclick=go(2)>TESTCARD</button>" ++
    "</div><script>" ++
    "const c=document.getElementById('c'),x=c.getContext('2d',{alpha:false}),bar=document.getElementById('bar'),tip=document.getElementById('tip');" ++
    "let img=x.createImageData(960,540),p32=new Uint32Array(img.data.buffer),ac=null,mode=(typeof VideoDecoder!=='undefined')?'h264':'rle';" ++
    "const R5=new Uint32Array(32),G6=new Uint32Array(64),B5=new Uint32Array(32);" ++
    "for(let i=0;i<32;i++){R5[i]=(i*255/31)|0;B5[i]=((i*255/31)|0)<<16;}" ++
    "for(let i=0;i<64;i++)G6[i]=((i*255/63)|0)<<8;" ++
    "function go(n){fetch('/app/'+n);}" ++
    "function setRle(n){fetch('/res/'+n);setCodec('rle');}" ++
    "function setH264(n){fetch('/h264res/'+n);setCodec('h264');}" ++
    "function setCodec(m){if(m==='h264'&&typeof VideoDecoder==='undefined'){" ++
    "tip.textContent='Safari hides WebCodecs on plain HTTP LAN: run `ssh -N -L 8080:127.0.0.1:80 remox@remox.local` & open http://localhost:8080/  (or `ffplay -fflags nobuffer http://remox.local/h264.raw`)';return;}" ++
    "mode=m;if(ac)ac.abort();}" ++
    "if(typeof VideoDecoder==='undefined')tip.textContent='Tip: For Pi VC4 H.264 -> M1 Media Engine in Safari, use `ssh -N -L 8080:127.0.0.1:80 remox@remox.local` -> http://localhost:8080/ or `ffplay -fflags nobuffer http://remox.local/h264.raw`';" ++
    "function splitNals(u8){const nals=[];let i=0,n=u8.length;" ++
    "while(i<n){if(i+3<n&&u8[i]===0&&u8[i+1]===0&&u8[i+2]===0&&u8[i+3]===1){i+=4;}else if(i+2<n&&u8[i]===0&&u8[i+1]===0&&u8[i+2]===1){i+=3;}else{i++;continue;}" ++
    "let j=i;while(j+2<n){if(u8[j]===0&&u8[j+1]===0&&(u8[j+2]===1||(j+3<n&&u8[j+2]===0&&u8[j+3]===1)))break;j++;}" ++
    "if(j>i)nals.push(u8.subarray(i,j));i=j;}return nals;}" ++
    "function makeAvcC(sps,pps){const b=new Uint8Array(11+sps.length+pps.length);" ++
    "b[0]=1;b[1]=sps[1];b[2]=sps[2];b[3]=sps[3];b[4]=0xFF;b[5]=0xE1;" ++
    "b[6]=sps.length>>8;b[7]=sps.length&255;b.set(sps,8);" ++
    "const o=8+sps.length;b[o]=1;b[o+1]=pps.length>>8;b[o+2]=pps.length&255;b.set(pps,o+3);return b;}" ++
    "function packAvcc(nals){let tot=0;for(const s of nals)tot+=4+s.length;const out=new Uint8Array(tot);let o=0;" ++
    "for(const s of nals){const l=s.length;out[o++]=(l>>>24)&255;out[o++]=(l>>>16)&255;out[o++]=(l>>>8)&255;out[o++]=l&255;out.set(s,o);o+=l;}return out;}" ++
    "function decRle(fw,fh,ab){if(c.width!==fw||c.height!==fh){c.width=fw;c.height=fh;img=x.createImageData(fw,fh);p32=new Uint32Array(img.data.buffer);}" ++
    "const w=new Uint16Array(ab);let i=0,o=0,n=w.length,m=p32.length;" ++
    "while(i<n&&o<m){const h=w[i++],cnt=(h&32767)+1;if(h&32768){const v=w[i++],col=0xFF000000|R5[v>>>11]|G6[(v>>>5)&63]|B5[v&31],e=Math.min(o+cnt,m);p32.fill(col,o,e);o=e;}" ++
    "else{const e=Math.min(o+cnt,m);while(o<e){const v=w[i++];p32[o++]=0xFF000000|R5[v>>>11]|G6[(v>>>5)&63]|B5[v&31];}}}x.putImageData(img,0,0);}" ++
    "async function runH264(sig){let f=0,t0=performance.now(),fps=0,ts=0,sps=null,pps=null,cfg=false;" ++
    "const vd=new VideoDecoder({output:fr=>{if(c.width!==fr.displayWidth||c.height!==fr.displayHeight){c.width=fr.displayWidth;c.height=fr.displayHeight;}x.drawImage(fr,0,0);fr.close();},error:e=>{bar.textContent='H.264 decode err: '+e.message;cfg=false;}});" ++
    "try{const res=await fetch('/h264',{signal:sig});const rd=res.body.getReader();let buf=new Uint8Array(0);" ++
    "while(true){const{value,done}=await rd.read();if(done)break;" ++
    "const nb=new Uint8Array(buf.length+value.length);nb.set(buf);nb.set(value,buf.length);buf=nb;" ++
    "while(buf.length>=20){" ++
    "if(buf[0]!==72||buf[1]!==50||buf[2]!==54||buf[3]!==52){buf=buf.subarray(1);continue;}" ++
    "const dv=new DataView(buf.buffer,buf.byteOffset,20);" ++
    "const fw=dv.getUint16(4,true),fh=dv.getUint16(6,true),seq=dv.getUint32(8,true),fl=dv.getUint32(12,true),blen=dv.getUint32(16,true);" ++
    "if(buf.length<20+blen)break;" ++
    "const raw=buf.slice(20,20+blen);buf=buf.subarray(20+blen);" ++
    "const nals=splitNals(raw),slices=[];let isKey=false;" ++
    "for(const nl of nals){const t=nl[0]&31;if(t===7)sps=nl;else if(t===8)pps=nl;else{if(t===5)isKey=true;slices.push(nl);}}" ++
    "if(!cfg&&sps&&pps){const hex=v=>v.toString(16).padStart(2,'0');const codec=`avc1.${hex(sps[1])}${hex(sps[2])}${hex(sps[3])}`;" ++
    "vd.configure({codec,description:makeAvcC(sps,pps),codedWidth:fw,codedHeight:fh,hardwareAcceleration:'prefer-hardware',optimizeForLatency:true});cfg=true;}" ++
    "if(cfg&&slices.length>0&&(isKey||ts>0)){vd.decode(new EncodedVideoChunk({type:isKey?'key':'delta',timestamp:ts,data:packAvcc(slices)}));ts+=33333;}" ++
    "f++;const now=performance.now();if(now-t0>=750){fps=f*1000/(now-t0);f=0;t0=now;}" ++
    "bar.textContent=`REMOX VC4 H.264 SILICON -> M1 HARDWARE  |  ${fw}x${fh}  |  ${fps.toFixed(1)} FPS  |  ${(blen/1024).toFixed(1)} KB ${isKey?'[IDR]':'[P]'}  |  #${seq}`;}}" ++
    "}finally{try{vd.close();}catch(_){}}}" ++
    "async function runRle(sig){let f=0,t0=performance.now(),fps=0;" ++
    "const res=await fetch('/stream',{signal:sig});const rd=res.body.getReader();let buf=new Uint8Array(0);" ++
    "while(true){const{value,done}=await rd.read();if(done)break;" ++
    "const nb=new Uint8Array(buf.length+value.length);nb.set(buf);nb.set(value,buf.length);buf=nb;" ++
    "while(buf.length>=16){" ++
    "if(buf[0]!==82||buf[1]!==77||buf[2]!==79||buf[3]!==51){buf=buf.subarray(1);continue;}" ++
    "const dv=new DataView(buf.buffer,buf.byteOffset,16);" ++
    "const fw=dv.getUint16(4,true),fh=dv.getUint16(6,true),seq=dv.getUint32(8,true),blen=dv.getUint32(12,true);" ++
    "if(buf.length<16+blen)break;" ++
    "const fr=buf.slice(16,16+blen);buf=buf.subarray(16+blen);" ++
    "decRle(fw,fh,fr.buffer);f++;const now=performance.now();if(now-t0>=750){fps=f*1000/(now-t0);f=0;t0=now;}" ++
    "bar.textContent=`REMOX DIRECT TCP (${location.host})  |  ${fw}x${fh} RLE16  |  ${fps.toFixed(1)} FPS  |  ${(blen/1024).toFixed(1)} KB  |  Core3 #${seq}`;}}}" ++
    "async function main(){while(true){ac=new AbortController();try{if(mode==='h264')await runH264(ac.signal);else await runRle(ac.signal);}catch(e){if(!ac.signal.aborted){bar.textContent='Reconnecting to REMOX...';await new Promise(r=>setTimeout(r,300));}}}}" ++
    "main();</script></body></html>";

const STREAM_HDR =
    "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: application/octet-stream\r\n" ++
    "X-Content-Type-Options: nosniff\r\n" ++
    "Cache-Control: no-store, no-transform\r\n" ++
    "Connection: close\r\n\r\n";

const H264_RAW_HDR =
    "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: video/h264\r\n" ++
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
    streaming_rle,
    streaming_h264,
    streaming_h264_raw,
};

const HttpSession = struct {
    phase: HttpPhase = .idle,
    static_slice: []const u8 = &.{},
    static_off: usize = 0,
    frame_active: bool = false,
    frame_slot: usize = 0,
    frame_len: usize = 0,
    frame_off: usize = 0,
    last_sent_seq: u32 = 0,
    wait_keyframe: bool = true,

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
                const nl = std.mem.indexOfScalar(u8, rx, '\n') orelse {
                    if (rx.len > 1024) conn.close();
                    return .none;
                };
                const line = rx[0..nl];
                conn.consumeRx(rx.len);

                if (std.mem.startsWith(u8, line, "GET /h264res/") and line.len >= 14) {
                    const ch = line[13];
                    if (ch == '0' or ch == '1') {
                        multikernel.setH264ResMode(ch - '0');
                    }
                    _ = conn.writeTx(OK_HDR);
                    conn.close();
                    self.phase = .idle;
                    return .none;
                }
                if (std.mem.startsWith(u8, line, "GET /h264.raw")) {
                    multikernel.touchH264Stream();
                    multikernel.requestH264Keyframe();
                    _ = conn.writeTx(H264_RAW_HDR);
                    self.phase = .streaming_h264_raw;
                    self.frame_active = false;
                    self.last_sent_seq = @atomicLoad(u32, &multikernel.h264_frame_seq, .acquire);
                    self.wait_keyframe = true;
                    return .none;
                }
                if (std.mem.startsWith(u8, line, "GET /h264")) {
                    multikernel.touchH264Stream();
                    multikernel.requestH264Keyframe();
                    _ = conn.writeTx(STREAM_HDR);
                    self.phase = .streaming_h264;
                    self.frame_active = false;
                    self.last_sent_seq = @atomicLoad(u32, &multikernel.h264_frame_seq, .acquire);
                    self.wait_keyframe = true;
                    return .none;
                }
                if (std.mem.startsWith(u8, line, "GET /stream")) {
                    multikernel.touchVideoStream();
                    _ = conn.writeTx(STREAM_HDR);
                    self.phase = .streaming_rle;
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
            .streaming_h264, .streaming_h264_raw => {
                multikernel.touchH264Stream();
                if (conn.rx_len > 0) conn.consumeRx(conn.rx_len);

                if (!self.frame_active) {
                    const latest_seq = @atomicLoad(u32, &multikernel.h264_frame_seq, .acquire);
                    if (latest_seq == 0 or latest_seq == self.last_sent_seq) return .none;
                    if (conn.txFree() < 64) return .none;

                    const slot = multikernel.latchH264TxSlot();
                    const blen = @atomicLoad(u32, &multikernel.h264_slot_len[slot], .acquire);
                    const fl = @atomicLoad(u32, &multikernel.h264_slot_flags[slot], .acquire);
                    if (blen == 0) return .none;

                    if (self.wait_keyframe) {
                        if ((fl & vchiq.BUF_FLAG_KEYFRAME) == 0) {
                            multikernel.requestH264Keyframe();
                            self.last_sent_seq = latest_seq;
                            return .none;
                        }
                        self.wait_keyframe = false;
                    }

                    if (self.phase == .streaming_h264) {
                        var hdr: [20]u8 = undefined;
                        @memcpy(hdr[0..4], "H264");
                        std.mem.writeInt(u16, hdr[4..6], @truncate(vchiq.hw_enc.width), .little);
                        std.mem.writeInt(u16, hdr[6..8], @truncate(vchiq.hw_enc.height), .little);
                        std.mem.writeInt(u32, hdr[8..12], latest_seq, .little);
                        std.mem.writeInt(u32, hdr[12..16], fl, .little);
                        std.mem.writeInt(u32, hdr[16..20], blen, .little);
                        _ = conn.writeTx(&hdr);
                    }

                    self.frame_slot = slot;
                    self.frame_len = blen;
                    self.frame_off = 0;
                    self.last_sent_seq = latest_seq;
                    self.frame_active = true;
                }

                if (self.frame_active and conn.txFree() > 0) {
                    const src_bytes = multikernel.h264SlotPtr(self.frame_slot);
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
            .streaming_rle => {
                multikernel.touchVideoStream();
                if (conn.rx_len > 0) conn.consumeRx(conn.rx_len);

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
