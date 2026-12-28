#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["numpy==2.2.6", "pillow==11.3.0"]
# ///
"""Clip one static BFG view and bake sampled vertex colors for the VC4 Gouraud path."""
import argparse
from pathlib import Path
import numpy as np
from PIL import Image

def clip(tri):
    poly = list(tri)
    for plane in ((0,0,1,1), (1,0,0,1), (-1,0,0,1), (0,1,0,1), (0,-1,0,1)):
        out = []
        a = poly[-1]
        da = a @ plane
        for b in poly:
            db = b @ plane
            if (da < 0) != (db < 0):
                out.append(a + (b-a)*(da/(da-db)))
            if db >= 0:
                out.append(b)
            a, da = b, db
        if len(out) < 3:
            return
        poly = out
    for i in range(2,len(poly)):
        yield np.array([poly[0],poly[i-1],poly[i]])

def split(v):
    # Work in screen coordinates and reciprocal depth for perspective-correct subdivision.
    a,b,c = v
    cross = (b[0]-a[0])*(c[1]-a[1]) - (c[0]-a[0])*(b[1]-a[1])
    if abs(cross) < 0.6:
        return
    if abs(cross) > 1600:
        lengths = ((v[:,:2] - np.roll(v[:,:2],-1,axis=0))**2).sum(axis=1)
        a,b,c = np.roll(v, -int(lengths.argmax()),axis=0)
        mid = (a+b)/2
        yield from split(np.array([a,mid,c]))
        yield from split(np.array([mid,b,c]))
    else:
        yield v

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('trace','reference','output'):
        parser.add_argument(name,type=Path)
    p = parser.parse_args()
    src = np.fromfile(p.trace,'<f4').reshape(-1,3,4).astype(float)
    if not len(src) or not np.isfinite(src).all():
        parser.error('Invalid clip coordinates')
    pic = np.array(Image.open(p.reference).convert('RGB'))
    if pic.shape != (1080,1920,3):
        parser.error('Expected 1080p reference')
    tris = []
    for tri in src:
        for v in clip(tri):
            if np.min(v[:,3]) <= 0:
                continue
            xy = v[:,:2] / v[:,3:] * [960,-540] + [960,540]
            tris.extend(split(np.column_stack([xy,1/v[:,3]])))
    # Determine visible surfaces at pixel centers. The Pi draws those triangles far to near.
    t = np.array(tris)
    depth = np.zeros((1080,1920))
    owner = np.full(depth.shape,-1,dtype=int)
    weights = np.zeros((*depth.shape,3),dtype=np.float32)
    for i, v in enumerate(t):
        (ax,ay,az),(bx,by,bz),(cx,cy,cz) = v
        x,y = np.maximum(0,v[:,:2].min(axis=0).astype(int))
        u,w = np.minimum([1920,1080],np.ceil(v[:,:2].max(axis=0)).astype(int))
        yy,xx = np.ogrid[y:w,x:u]
        dx,dy = xx+.5-ax,yy+.5-ay
        det = (bx-ax)*(cy-ay)-(cx-ax)*(by-ay)
        s = (dx*(cy-ay)-dy*(cx-ax))/det
        r = (dy*(bx-ax)-dx*(by-ay))/det
        z = az + s*(bz-az) + r*(cz-az)
        mask = (s>=0)&(r>=0)&(s+r<=1)&(z>depth[y:w,x:u])
        depth[y:w,x:u][mask] = z[mask]
        owner[y:w,x:u][mask] = i
        weights[y:w,x:u][mask] = np.stack([(1-s-r)[mask], s[mask], r[mask]],axis=1)
    # Fit the Gouraud gradient to pixels belonging to each face only. This avoids
    # sampling foreground pipes when estimating a partially occluded wall.
    ids = np.unique(owner[owner>=0])
    print(f'{len(src)} source, {len(ids)} visible subdivided, {(owner>=0).mean():.2%} coverage')
    if not 0 < len(ids) <= 14000:
        parser.error('View outside vertex budget')
    pic[973:, :300] = [58,59,61]
    valid = owner>=0
    idx = owner[valid]
    rgb = pic[valid].astype(float)
    bary = weights[valid]
    def group(a):
        return np.bincount(idx,weights=a,minlength=len(t))[ids]
    gram = np.stack([group(x*y) for x in bary.T for y in bary.T],axis=1).reshape(-1,3,3)
    rhs = np.stack([group(x*y) for x in bary.T for y in rgb.T],axis=1).reshape(-1,3,3)
    # Regularize toward the face mean where few samples constrain a corner.
    reg = 0.02 * gram.sum(axis=(1,2),keepdims=True)
    colors = np.linalg.solve(gram + reg*np.eye(3),rhs + 0.02*rhs.sum(axis=1,keepdims=True))
    order = np.argsort(t[ids,:,2].mean(axis=1))
    colors = colors[order].round().clip(0,255)
    t = t[ids[order]]
    z = 1/t[:,:,2:]
    pos = np.concatenate([(t[:,:,:2]-[960,540])*z/[960,-540],z],axis=2)
    packed = np.zeros(t.shape[:2],dtype=[('xyz','<f4',3),('rgb','u1',3),('pad','u1')])
    packed['xyz'],packed['rgb'] = pos,colors
    packed.tofile(p.output)

if __name__ == '__main__':
    main()
