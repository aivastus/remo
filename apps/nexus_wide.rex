// REMOX Native Language (.rex) -> Compiled ON-DEVICE to ARMv7-A Machine Code!
// 16:9 Widescreen (424x256) Amiga Copper Plasma + Interference Tunnel @ 60 FPS!
fn render(fb, w, h, tick, sinlut) {
  let y = 0;
  let t1 = tick * 9;
  let t2 = tick * 13;
  let t3 = tick * 5;
  let cx = w >> 1;
  let cy = h >> 1;
  while (y < h) {
    let dy = y - cy;
    let dy2 = dy * dy;
    let sy = i16(sinlut, (y * 11 + t1) & 2047);
    let row = y * w;
    let x = 0;
    while (x < w) {
      let dx = x - cx;
      let dist = (dx * dx + dy2) >> 4;
      let s1 = i16(sinlut, (x * 7 - t2) & 2047);
      let s2 = i16(sinlut, (dist * 3 - t1 * 2) & 2047);
      let s3 = i16(sinlut, ((x + y) * 5 + t3) & 2047);
      let v = (s1 + sy + s2 + s3) >> 4;
      let r = (i16(sinlut, (v * 3 + t3) & 2047) + 256) >> 1;
      let g = (i16(sinlut, (v * 3 + 680 + t3) & 2047) + 256) >> 1;
      let b = (i16(sinlut, (v * 3 + 1360 + t3) & 2047) + 256) >> 1;
      if (r < 0) { r = 0; }
      if (r > 255) { r = 255; }
      if (g < 0) { g = 0; }
      if (g > 255) { g = 255; }
      if (b < 0) { b = 0; }
      if (b > 255) { b = 255; }
      fb[row + x] = 0xFF000000 | (r << 16) | (g << 8) | b;
      x = x + 1;
    }
    y = y + 1;
  }
  return w * h;
}
