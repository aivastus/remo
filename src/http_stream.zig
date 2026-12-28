//! Bare-Metal HTTP/1.1 Direct Live Video Server on Port 80 (`http://remox.local/` & `http://10.0.0.155/`)!
//! Zero Linux, zero nginx, zero Mac proxy — smart User-Agent negotiation:
//!   - QuickTime / AppleCoreMedia / VLC / ffplay opening `http://remox.local/` -> AUTO-SERVES Apple HLS `.m3u8`!
//!   - Safari / Chrome opening `http://remox.local/` -> OLED Web UI with Native Apple HLS `<video>` (M1 Silicon!),
//!     WebCodecs H.264, and Core 3 RLE16 direct streaming!
//!   - GET /live.m3u8   -> Live RFC 8216 Apple HLS playlist (`application/vnd.apple.mpegurl`)
//!   - GET /seg/<n>.ts  -> 188-byte MPEG-TS 1080p H.264 segment (`video/mp2t` + `206 Partial Content` Range support!)
//!   - GET /h264        -> Live length-framed H.264 stream for WebCodecs (`H264`|w|h|seq|flags|len)
//!   - GET /h264.raw    -> Raw Annex-B `video/h264` elementary stream
//!   - GET /stream      -> Live Core 3 RLE16 binary stream

const std = @import("std");
const hw = @import("hw.zig");
const tcp = @import("tcp.zig");
const multikernel = @import("multikernel.zig");
const vchiq = @import("vchiq.zig");
const hls = @import("hls.zig");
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
    "canvas,video{width:min(98vw,1920px);aspect-ratio:16/9;border:1px solid #777;background:#000;display:block}" ++
    "#v{display:none}#bar{margin:10px 0 6px;color:#9a9a9a;text-align:center;font-variant-numeric:tabular-nums}" ++
    "#tip{margin:0 0 8px;color:#666;font-size:11px;text-align:center}" ++
    ".row{display:flex;gap:8px;flex-wrap:wrap;justify-content:center;margin-bottom:6px}" ++
    "button{background:#000;color:#ebebeb;border:1px solid #777;padding:5px 12px;font:inherit;cursor:pointer}" ++
    "button.hi{border-color:#e04828;color:#e04828}" ++
    "button:hover{border-color:#e04828;color:#e04828}</style></head><body>" ++
    "<canvas id=c width=1920 height=1080></canvas>" ++
    "<video id=v autoplay muted playsinline controls></video>" ++
    "<div id=bar>Connecting directly to REMOX Port 80...</div>" ++
    "<div id=tip>QuickTime Player: File &gt; Open Location &gt; http://remox.local/  (auto-detects Apple HLS 1080p H.264!)</div>" ++
    "<div class=row>" ++
    "<button class=hi onclick=setHls(1)>APPLE HLS 1080p (M1 HW)</button>" ++
    "<button onclick=setHls(0)>APPLE HLS 720p</button>" ++
    "<button onclick=setHls(2)>NEXUS 7 HLS 360p50</button>" ++
    "<button onclick=setH264(1)>WEBCODECS 1080p</button>" ++
    "<button onclick=setRle(1)>960x540 RLE</button>" ++
    "<button onclick=setRle(0)>640x360 RLE</button>" ++
    "<span style=color:#555>|</span>" ++
    "<button onclick=go(0)>DESKTOP</button>" ++
    "<button onclick=go(5)>V3D 12-QPU 3D</button>" ++
    "<button onclick=go(1)>NEXUS 7</button>" ++
    "<button onclick=go(3)>JS 16:9</button>" ++
    "<button onclick=go(4)>RPL JIT</button>" ++
    "<button onclick=go(2)>TESTCARD</button>" ++
    "</div><script>" ++
    "const c=document.getElementById('c'),v=document.getElementById('v'),x=c.getContext('2d',{alpha:false}),bar=document.getElementById('bar');" ++
    "const canHls=!!v.canPlayType('application/vnd.apple.mpegurl');" ++
    "let img=x.createImageData(960,540),p32=new Uint32Array(img.data.buffer),ac=null;" ++
    "let mode=canHls?'hls':((typeof VideoDecoder!=='undefined')?'h264':'rle');" ++
    "const R5=new Uint32Array(32),G6=new Uint32Array(64),B5=new Uint32Array(32);" ++
    "for(let i=0;i<32;i++){R5[i]=(i*255/31)|0;B5[i]=((i*255/31)|0)<<16;}" ++
    "for(let i=0;i<64;i++)G6[i]=((i*255/63)|0)<<8;" ++
    "function go(n){fetch('/app/'+n);}" ++
    "function setRle(n){fetch('/res/'+n);setMode('rle');}" ++
    "function setH264(n){fetch('/h264res/'+n);setMode('h264');}" ++
    "function setHls(n){fetch('/h264res/'+n);setMode('hls');}" ++
    "function setMode(m){if(m==='h264'&&typeof VideoDecoder==='undefined'){bar.textContent='WebCodecs needs localhost tunnel; use APPLE HLS (works directly on http://remox.local/!)';return;}" ++
    "if(m==='hls'&&!canHls){bar.textContent='Native HLS requires Safari/QuickTime; using WebCodecs/RLE';m=(typeof VideoDecoder!=='undefined')?'h264':'rle';}" ++
    "mode=m;if(ac)ac.abort();}" ++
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
    "async function runHls(sig){c.style.display='none';v.style.display='block';v.src='/live.m3u8?t='+Date.now();v.play().catch(()=>{});" ++
    "bar.textContent='REMOX APPLE HLS -> NATIVE M1 HARDWARE DECODER (H.264 MPEG-TS)';" ++
    "const iv=setInterval(()=>{if(v.videoWidth)bar.textContent=`REMOX APPLE HLS (M1 SILICON)  |  ${v.videoWidth}x${v.videoHeight} H.264  |  t=${v.currentTime.toFixed(1)}s`;},500);" ++
    "await new Promise(res=>{sig.addEventListener('abort',res,{once:true});});clearInterval(iv);v.pause();v.removeAttribute('src');v.load();v.style.display='none';c.style.display='block';}" ++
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
    "if(cfg&&slices.length>0&&(isKey||ts>0)){vd.decode(new EncodedVideoChunk({type:isKey?'key':'delta',timestamp:ts,data:packAvcc(slices)}));ts+=(fw===640&&fh===360)?20000:33333;}" ++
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
    "async function main(){while(true){ac=new AbortController();try{if(mode==='hls')await runHls(ac.signal);else if(mode==='h264')await runH264(ac.signal);else await runRle(ac.signal);}catch(e){if(!ac.signal.aborted){bar.textContent='Reconnecting to REMOX...';await new Promise(r=>setTimeout(r,300));}}}}" ++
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
    wait_hls_ready,
    send_static,
    send_dyn,
    send_seg,
    streaming_rle,
    streaming_h264,
    streaming_h264_raw,
};

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var ok = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(hay[i + j]) != std.ascii.toLower(needle[j])) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

/// Detect Apple QuickTime Player / AppleCoreMedia / VLC / ffplay / mpv from HTTP headers so `http://remox.local/` auto-serves HLS!
fn isMediaPlayerClient(hdrs: []const u8) bool {
    return containsIgnoreCase(hdrs, "AppleCoreMedia") or
        containsIgnoreCase(hdrs, "QuickTime") or
        containsIgnoreCase(hdrs, "CoreMedia") or
        containsIgnoreCase(hdrs, "AVFoundation") or
        containsIgnoreCase(hdrs, "Lavf") or
        containsIgnoreCase(hdrs, "VLC/") or
        containsIgnoreCase(hdrs, "mpv") or
        containsIgnoreCase(hdrs, "mpegurl");
}

const ByteRange = struct {
    has_range: bool = false,
    start: usize = 0,
    end: usize = 0,
    has_end: bool = false,
};

fn parseByteRange(hdrs: []const u8) ByteRange {
    // Look for "Range: bytes=START-END"
    var it = std.mem.splitScalar(u8, hdrs, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (line.len < 13) continue;
        if (!containsIgnoreCase(line[0..6], "range:")) continue;
        const eq = std.mem.indexOf(u8, line, "bytes=") orelse continue;
        const spec = std.mem.trim(u8, line[eq + 6 ..], " \r\t");
        const dash = std.mem.indexOfScalar(u8, spec, '-') orelse continue;
        const s_str = spec[0..dash];
        const e_str = spec[dash + 1 ..];
        const s = std.fmt.parseInt(usize, s_str, 10) catch continue;
        if (e_str.len > 0) {
            const e = std.fmt.parseInt(usize, e_str, 10) catch return .{ .has_range = true, .start = s };
            return .{ .has_range = true, .start = s, .end = e, .has_end = true };
        }
        return .{ .has_range = true, .start = s };
    }
    return .{};
}

const HttpSession = struct {
    phase: HttpPhase = .idle,
    is_head: bool = false,
    wait_start_us: u64 = 0,
    static_slice: []const u8 = &.{},
    static_off: usize = 0,
    dyn_buf: [1280]u8 = undefined,
    dyn_len: usize = 0,
    dyn_off: usize = 0,
    // Segment transfer (/seg/<n>.ts)
    seg_ptr: ?[*]const u8 = null,
    seg_off: usize = 0,
    seg_end: usize = 0,
    // Streaming state
    frame_active: bool = false,
    frame_slot: usize = 0,
    frame_len: usize = 0,
    frame_off: usize = 0,
    last_sent_seq: u32 = 0,
    wait_keyframe: bool = true,

    fn reset(self: *HttpSession) void {
        self.phase = .idle;
        self.is_head = false;
        self.static_off = 0;
        self.dyn_len = 0;
        self.dyn_off = 0;
        self.seg_ptr = null;
        self.frame_active = false;
    }

    fn sendHlsPlaylistNow(self: *HttpSession, conn: *tcp.TcpConn) void {
        var body_buf: [768]u8 = undefined;
        const body = hls.formatPlaylist(&body_buf);
        const resp = if (self.is_head)
            std.fmt.bufPrint(
                &self.dyn_buf,
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: application/vnd.apple.mpegurl\r\n" ++
                    "Content-Length: {d}\r\n" ++
                    "Cache-Control: no-store, no-cache\r\n" ++
                    "Access-Control-Allow-Origin: *\r\n" ++
                    "Connection: close\r\n\r\n",
                .{body.len},
            ) catch self.dyn_buf[0..0]
        else
            std.fmt.bufPrint(
                &self.dyn_buf,
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: application/vnd.apple.mpegurl\r\n" ++
                    "Content-Length: {d}\r\n" ++
                    "Cache-Control: no-store, no-cache\r\n" ++
                    "Access-Control-Allow-Origin: *\r\n" ++
                    "Connection: close\r\n\r\n{s}",
                .{ body.len, body },
            ) catch self.dyn_buf[0..0];

        self.dyn_len = resp.len;
        self.dyn_off = 0;
        self.phase = .send_dyn;
        _ = conn;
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
                // Wait for full HTTP headers (\r\n\r\n or \n\n) so we reliably read User-Agent & Range!
                const hdr_end = std.mem.indexOf(u8, rx, "\r\n\r\n") orelse std.mem.indexOf(u8, rx, "\n\n") orelse {
                    if (rx.len > 2048) conn.close();
                    return .none;
                };
                const all_hdrs = rx[0 .. hdr_end + 2];
                const nl = std.mem.indexOfScalar(u8, all_hdrs, '\n') orelse all_hdrs.len;
                const req_line = std.mem.trim(u8, all_hdrs[0..nl], " \r\t");

                // Copy headers we need before consuming RX
                var is_head = false;
                var path: []const u8 = "/";
                if (std.mem.startsWith(u8, req_line, "HEAD ")) {
                    is_head = true;
                    const rest = req_line[5..];
                    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
                    path = rest[0..sp];
                } else if (std.mem.startsWith(u8, req_line, "GET ")) {
                    const rest = req_line[4..];
                    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
                    path = rest[0..sp];
                } else {
                    conn.consumeRx(rx.len);
                    _ = conn.writeTx(NOT_FOUND_HDR);
                    conn.close();
                    self.phase = .idle;
                    return .none;
                }

                // Strip optional query string (?t=...)
                const qpos = std.mem.indexOfScalar(u8, path, '?') orelse path.len;
                const clean_path = path[0..qpos];
                const media_client = isMediaPlayerClient(all_hdrs);
                const brange = parseByteRange(all_hdrs);

                // Parse /seg/<seq>.ts BEFORE consuming RX
                var seg_seq: ?u32 = null;
                if (std.mem.startsWith(u8, clean_path, "/seg/") and std.mem.endsWith(u8, clean_path, ".ts")) {
                    const num_str = clean_path[5 .. clean_path.len - 3];
                    seg_seq = std.fmt.parseInt(u32, num_str, 10) catch null;
                }

                // Copy tiny route decision info before consuming RX
                const is_root = std.mem.eql(u8, clean_path, "/") or std.mem.eql(u8, clean_path, "/index.html");
                const is_m3u8 = std.mem.eql(u8, clean_path, "/live.m3u8") or std.mem.eql(u8, clean_path, "/stream.m3u8");
                const is_h264_raw = std.mem.eql(u8, clean_path, "/h264.raw");
                const is_h264 = std.mem.eql(u8, clean_path, "/h264");
                const is_rle = std.mem.eql(u8, clean_path, "/stream");
                const h264_res_ch: u8 = if (std.mem.startsWith(u8, clean_path, "/h264res/") and clean_path.len >= 10) clean_path[9] else 0;
                const rle_res_ch: u8 = if (std.mem.startsWith(u8, clean_path, "/res/") and clean_path.len >= 6) clean_path[5] else 0;
                const app_ch: u8 = if (std.mem.startsWith(u8, clean_path, "/app/") and clean_path.len >= 6) clean_path[5] else 0;

                conn.consumeRx(rx.len);
                self.is_head = is_head;

                // 1. Apple HLS Playlist (`/live.m3u8` OR auto-detected QuickTime/VLC/ffplay hitting `/`!)
                if (is_m3u8 or (is_root and media_client)) {
                    multikernel.touchH264Stream();
                    if (@atomicLoad(u32, &hls.published_seq, .acquire) < 3) {
                        multikernel.requestH264Keyframe();
                        self.wait_start_us = hw.nowUs();
                        self.phase = .wait_hls_ready;
                        return .none;
                    }
                    self.sendHlsPlaylistNow(conn);
                    return .none;
                }

                // 2. Apple HLS MPEG-TS Segment (`/seg/<seq>.ts`) with full HTTP 206 Partial Content support!
                if (seg_seq) |sseq| {
                    multikernel.touchH264Stream();
                    if (hls.getSegmentSlice(sseq)) |seg| {
                        var start: usize = 0;
                        var end: usize = seg.len;
                        var is_partial = false;
                        if (brange.has_range and brange.start < seg.len) {
                            start = brange.start;
                            end = if (brange.has_end and brange.end + 1 <= seg.len) brange.end + 1 else seg.len;
                            if (end < start) end = seg.len;
                            is_partial = true;
                        }
                        const send_len = end - start;
                        const hdr = if (is_partial)
                            std.fmt.bufPrint(
                                &self.dyn_buf,
                                "HTTP/1.1 206 Partial Content\r\n" ++
                                    "Content-Type: video/mp2t\r\n" ++
                                    "Accept-Ranges: bytes\r\n" ++
                                    "Content-Range: bytes {d}-{d}/{d}\r\n" ++
                                    "Content-Length: {d}\r\n" ++
                                    "Cache-Control: no-store\r\n" ++
                                    "Access-Control-Allow-Origin: *\r\n" ++
                                    "Connection: close\r\n\r\n",
                                .{ start, end - 1, seg.len, send_len },
                            ) catch self.dyn_buf[0..0]
                        else
                            std.fmt.bufPrint(
                                &self.dyn_buf,
                                "HTTP/1.1 200 OK\r\n" ++
                                    "Content-Type: video/mp2t\r\n" ++
                                    "Accept-Ranges: bytes\r\n" ++
                                    "Content-Length: {d}\r\n" ++
                                    "Cache-Control: no-store\r\n" ++
                                    "Access-Control-Allow-Origin: *\r\n" ++
                                    "Connection: close\r\n\r\n",
                                .{send_len},
                            ) catch self.dyn_buf[0..0];

                        self.dyn_len = hdr.len;
                        self.dyn_off = 0;
                        if (is_head) {
                            self.seg_ptr = null;
                            self.phase = .send_dyn;
                        } else {
                            self.seg_ptr = seg.ptr;
                            self.seg_off = start;
                            self.seg_end = end;
                            self.phase = .send_seg;
                        }
                        return .none;
                    }
                    _ = conn.writeTx(NOT_FOUND_HDR);
                    conn.close();
                    self.phase = .idle;
                    return .none;
                }

                // 3. Control endpoints & Direct Streams
                if (h264_res_ch >= '0' and h264_res_ch <= '2') {
                    multikernel.setH264ResMode(h264_res_ch - '0');
                    _ = conn.writeTx(OK_HDR);
                    conn.close();
                    self.phase = .idle;
                    return .none;
                }
                if (rle_res_ch >= '0' and rle_res_ch <= '2') {
                    multikernel.setStreamMode(rle_res_ch - '0');
                    _ = conn.writeTx(OK_HDR);
                    conn.close();
                    self.phase = .idle;
                    return .none;
                }
                if (app_ch >= '0' and app_ch <= '5') {
                    _ = conn.writeTx(OK_HDR);
                    conn.close();
                    self.phase = .idle;
                    return .{ .set_app = app_ch - '0' };
                }
                if (is_h264_raw) {
                    multikernel.touchH264Stream();
                    multikernel.requestH264Keyframe();
                    _ = conn.writeTx(H264_RAW_HDR);
                    self.phase = .streaming_h264_raw;
                    self.frame_active = false;
                    self.last_sent_seq = @atomicLoad(u32, &multikernel.h264_frame_seq, .acquire);
                    self.wait_keyframe = true;
                    return .none;
                }
                if (is_h264) {
                    multikernel.touchH264Stream();
                    multikernel.requestH264Keyframe();
                    _ = conn.writeTx(STREAM_HDR);
                    self.phase = .streaming_h264;
                    self.frame_active = false;
                    self.last_sent_seq = @atomicLoad(u32, &multikernel.h264_frame_seq, .acquire);
                    self.wait_keyframe = true;
                    return .none;
                }
                if (is_rle) {
                    multikernel.touchVideoStream();
                    _ = conn.writeTx(STREAM_HDR);
                    self.phase = .streaming_rle;
                    self.frame_active = false;
                    self.last_sent_seq = 0;
                    return .none;
                }
                if (is_root) {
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
            .wait_hls_ready => {
                // Non-blocking wait (up to 3.5s) on cold start for Core 3 to pre-fill 3 live segments (~3s jitter buffer)!
                multikernel.touchH264Stream();
                if (@atomicLoad(u32, &hls.published_seq, .acquire) >= 3 or (hw.nowUs() -% self.wait_start_us) > 3_500_000) {
                    self.sendHlsPlaylistNow(conn);
                }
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
            .send_dyn => {
                if (self.dyn_off < self.dyn_len) {
                    const n = conn.writeTx(self.dyn_buf[self.dyn_off..self.dyn_len]);
                    self.dyn_off += n;
                }
                if (self.dyn_off >= self.dyn_len) {
                    conn.close();
                    self.phase = .idle;
                }
                return .none;
            },
            .send_seg => {
                multikernel.touchH264Stream();
                if (self.dyn_off < self.dyn_len) {
                    const n = conn.writeTx(self.dyn_buf[self.dyn_off..self.dyn_len]);
                    self.dyn_off += n;
                    return .none;
                }
                if (self.seg_ptr) |sp| {
                    if (self.seg_off < self.seg_end and conn.txFree() > 0) {
                        const rem = self.seg_end - self.seg_off;
                        const take = @min(rem, conn.txFree());
                        const written = conn.writeTx(sp[self.seg_off .. self.seg_off + take]);
                        self.seg_off += written;
                    }
                    if (self.seg_off >= self.seg_end) {
                        conn.close();
                        self.phase = .idle;
                    }
                } else {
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
