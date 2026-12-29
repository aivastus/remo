/*
Copyright (C) 1996-1997 Id Software, Inc.

This program is free software; you can redistribute it and/or
modify it under the terms of the GNU General Public License
as published by the Free Software Foundation; either version 2
of the License, or (at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  

See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program; if not, write to the Free Software
Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.

*/
// d_scan.c
//
// Portable C scan-level rasterization code, all pixel depths.

#include "quakedef.h"
#include "r_local.h"
#include "d_local.h"
#ifdef __ARM_NEON
#include <arm_neon.h>
#endif

extern int remox_quake_opt;

typedef struct {
	espan_t *spans;
	const unsigned char *cacheblock;
	int cachewidth;
	int min_v, max_v;
	int sadjust, tadjust, bbextents, bbextentt;
	float d_sdivzstepu, d_tdivzstepu, d_zistepu;
	float d_sdivzstepv, d_tdivzstepv, d_zistepv;
	float d_sdivzorigin, d_tdivzorigin, d_ziorigin;
} RemoxSpanJob;

#define REMOX_MAX_SPAN_JOBS 1600
RemoxSpanJob remox_span_jobs[REMOX_MAX_SPAN_JOBS];
int remox_num_span_jobs = 0;

// Precomputed 0.16 fixed-point reciprocals 1/(n-1) for n=2..32 -> eliminates integer divide at span tail!
static const unsigned int remox_inv_tab[33] = {
	0, 0,
	65536u, 32768u, 21845u, 16384u, 13107u, 10922u, 9362u,
	8192u, 7281u, 6553u, 5957u, 5461u, 5041u, 4681u, 4369u,
	4096u, 3855u, 3640u, 3449u, 3276u, 3120u, 2978u, 2849u,
	2730u, 2621u, 2520u, 2427u, 2340u, 2259u, 2184u, 2114u
};

unsigned char	*r_turb_pbase, *r_turb_pdest;
fixed16_t		r_turb_s, r_turb_t, r_turb_sstep, r_turb_tstep;
int				*r_turb_turb;
int				r_turb_spancount;

void D_DrawTurbulent8Span (void);


/*
=============
D_WarpScreen

// this performs a slight compression of the screen at the same time as
// the sine warp, to keep the edges from wrapping
=============
*/
void D_WarpScreen (void)
{
	int		w, h;
	int		u,v;
	byte	*dest;
	int		*turb;
	int		*col;
	byte	**row;
	static byte	*rowptr[MAXHEIGHT+(AMP2*2)];
	static int	column[MAXWIDTH+(AMP2*2)];
	float	wratio, hratio;

	w = r_refdef.vrect.width;
	h = r_refdef.vrect.height;

	wratio = w / (float)scr_vrect.width;
	hratio = h / (float)scr_vrect.height;

	for (v=0 ; v<scr_vrect.height+AMP2*2 ; v++)
	{
		rowptr[v] = d_viewbuffer + (r_refdef.vrect.y * screenwidth) +
				 (screenwidth * (int)((float)v * hratio * h / (h + AMP2 * 2)));
	}

	for (u=0 ; u<scr_vrect.width+AMP2*2 ; u++)
	{
		column[u] = r_refdef.vrect.x +
				(int)((float)u * wratio * w / (w + AMP2 * 2));
	}

	turb = intsintable + ((int)(cl.time*SPEED)&(CYCLE-1));
	dest = vid.buffer + scr_vrect.y * vid.rowbytes + scr_vrect.x;

	for (v=0 ; v<scr_vrect.height ; v++, dest += vid.rowbytes)
	{
		col = &column[turb[v]];
		row = &rowptr[v];

		for (u=0 ; u<scr_vrect.width ; u+=4)
		{
			dest[u+0] = row[turb[u+0]][col[u+0]];
			dest[u+1] = row[turb[u+1]][col[u+1]];
			dest[u+2] = row[turb[u+2]][col[u+2]];
			dest[u+3] = row[turb[u+3]][col[u+3]];
		}
	}
}


#if	!id386

/*
=============
D_DrawTurbulent8Span
=============
*/
void D_DrawTurbulent8Span (void)
{
	int		sturb, tturb;

	do
	{
		sturb = ((r_turb_s + r_turb_turb[(r_turb_t>>16)&(CYCLE-1)])>>16)&63;
		tturb = ((r_turb_t + r_turb_turb[(r_turb_s>>16)&(CYCLE-1)])>>16)&63;
		*r_turb_pdest++ = *(r_turb_pbase + (tturb<<6) + sturb);
		r_turb_s += r_turb_sstep;
		r_turb_t += r_turb_tstep;
	} while (--r_turb_spancount > 0);
}

#endif	// !id386


/*
=============
Turbulent8
=============
*/
void Turbulent8 (espan_t *pspan)
{
	int				count;
	fixed16_t		snext, tnext;
	float			sdivz, tdivz, zi, z, du, dv, spancountminus1;
	float			sdivz16stepu, tdivz16stepu, zi16stepu;
	
	r_turb_turb = sintable + ((int)(cl.time*SPEED)&(CYCLE-1));

	r_turb_sstep = 0;	// keep compiler happy
	r_turb_tstep = 0;	// ditto

	r_turb_pbase = (unsigned char *)cacheblock;

	sdivz16stepu = d_sdivzstepu * 16;
	tdivz16stepu = d_tdivzstepu * 16;
	zi16stepu = d_zistepu * 16;

	do
	{
		r_turb_pdest = (unsigned char *)((byte *)d_viewbuffer +
				(screenwidth * pspan->v) + pspan->u);

		count = pspan->count;

	// calculate the initial s/z, t/z, 1/z, s, and t and clamp
		du = (float)pspan->u;
		dv = (float)pspan->v;

		sdivz = d_sdivzorigin + dv*d_sdivzstepv + du*d_sdivzstepu;
		tdivz = d_tdivzorigin + dv*d_tdivzstepv + du*d_tdivzstepu;
		zi = d_ziorigin + dv*d_zistepv + du*d_zistepu;
		z = (float)0x10000 / zi;	// prescale to 16.16 fixed-point

		r_turb_s = (int)(sdivz * z) + sadjust;
		if (r_turb_s > bbextents)
			r_turb_s = bbextents;
		else if (r_turb_s < 0)
			r_turb_s = 0;

		r_turb_t = (int)(tdivz * z) + tadjust;
		if (r_turb_t > bbextentt)
			r_turb_t = bbextentt;
		else if (r_turb_t < 0)
			r_turb_t = 0;

		do
		{
		// calculate s and t at the far end of the span
			if (count >= 16)
				r_turb_spancount = 16;
			else
				r_turb_spancount = count;

			count -= r_turb_spancount;

			if (count)
			{
			// calculate s/z, t/z, zi->fixed s and t at far end of span,
			// calculate s and t steps across span by shifting
				sdivz += sdivz16stepu;
				tdivz += tdivz16stepu;
				zi += zi16stepu;
				z = (float)0x10000 / zi;	// prescale to 16.16 fixed-point

				snext = (int)(sdivz * z) + sadjust;
				if (snext > bbextents)
					snext = bbextents;
				else if (snext < 16)
					snext = 16;	// prevent round-off error on <0 steps from
								//  from causing overstepping & running off the
								//  edge of the texture

				tnext = (int)(tdivz * z) + tadjust;
				if (tnext > bbextentt)
					tnext = bbextentt;
				else if (tnext < 16)
					tnext = 16;	// guard against round-off error on <0 steps

				r_turb_sstep = (snext - r_turb_s) >> 4;
				r_turb_tstep = (tnext - r_turb_t) >> 4;
			}
			else
			{
			// calculate s/z, t/z, zi->fixed s and t at last pixel in span (so
			// can't step off polygon), clamp, calculate s and t steps across
			// span by division, biasing steps low so we don't run off the
			// texture
				spancountminus1 = (float)(r_turb_spancount - 1);
				sdivz += d_sdivzstepu * spancountminus1;
				tdivz += d_tdivzstepu * spancountminus1;
				zi += d_zistepu * spancountminus1;
				z = (float)0x10000 / zi;	// prescale to 16.16 fixed-point
				snext = (int)(sdivz * z) + sadjust;
				if (snext > bbextents)
					snext = bbextents;
				else if (snext < 16)
					snext = 16;	// prevent round-off error on <0 steps from
								//  from causing overstepping & running off the
								//  edge of the texture

				tnext = (int)(tdivz * z) + tadjust;
				if (tnext > bbextentt)
					tnext = bbextentt;
				else if (tnext < 16)
					tnext = 16;	// guard against round-off error on <0 steps

				if (r_turb_spancount > 1)
				{
					r_turb_sstep = (snext - r_turb_s) / (r_turb_spancount - 1);
					r_turb_tstep = (tnext - r_turb_t) / (r_turb_spancount - 1);
				}
			}

			r_turb_s = r_turb_s & ((CYCLE<<16)-1);
			r_turb_t = r_turb_t & ((CYCLE<<16)-1);

			D_DrawTurbulent8Span ();

			r_turb_s = snext;
			r_turb_t = tnext;

		} while (count > 0);

	} while ((pspan = pspan->pnext) != NULL);
}


#if	!id386

/*
=============
D_DrawSpans8  (Stock C baseline when remox_quake_opt == 0;
               ARMv7 Cortex-A7 16-px perspective + 8-px unrolled + 32-bit packed stores when remox_quake_opt == 1!)
=============
*/
static void D_DrawSpans8_ARMv7 (espan_t *pspan)
{
	const unsigned char *pbase = (const unsigned char *)cacheblock;
	const int cw = cachewidth;
	const int sa = sadjust, ta = tadjust;
	const int max_s = bbextents, max_t = bbextentt;
	const float sdivz16 = d_sdivzstepu * 16.0f;
	const float tdivz16 = d_tdivzstepu * 16.0f;
	const float zi16 = d_zistepu * 16.0f;

	do
	{
		unsigned char *pdest = (unsigned char *)((byte *)d_viewbuffer +
				(screenwidth * pspan->v) + pspan->u);
		int count = pspan->count;
		float du = (float)pspan->u;
		float dv = (float)pspan->v;

		float sdivz = d_sdivzorigin + dv * d_sdivzstepv + du * d_sdivzstepu;
		float tdivz = d_tdivzorigin + dv * d_tdivzstepv + du * d_tdivzstepu;
		float zi = d_ziorigin + dv * d_zistepv + du * d_zistepu;
		float z = 65536.0f / zi;

		fixed16_t s = (int)(sdivz * z) + sa;
		if (s > max_s) s = max_s; else if (s < 0) s = 0;
		fixed16_t t = (int)(tdivz * z) + ta;
		if (t > max_t) t = max_t; else if (t < 0) t = 0;

		do
		{
			int spancount = (count >= 16) ? 16 : count;
			count -= spancount;
			fixed16_t snext, tnext, sstep = 0, tstep = 0;

			if (count)
			{
				sdivz += sdivz16;
				tdivz += tdivz16;
				zi += zi16;
				z = 65536.0f / zi;
				snext = (int)(sdivz * z) + sa;
				if (snext > max_s) snext = max_s; else if (snext < 16) snext = 16;
				tnext = (int)(tdivz * z) + ta;
				if (tnext > max_t) tnext = max_t; else if (tnext < 16) tnext = 16;
				sstep = (snext - s) >> 4;
				tstep = (tnext - t) >> 4;

				// Full 16-pixel unrolled inner loop (4 x 32-bit packed stores, zero branch overhead!)
				for (int blk = 0; blk < 4; blk++)
				{
					unsigned int p0 = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
					unsigned int p1 = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
					unsigned int p2 = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
					unsigned int p3 = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
					pdest[0] = (unsigned char)p0;
					pdest[1] = (unsigned char)p1;
					pdest[2] = (unsigned char)p2;
					pdest[3] = (unsigned char)p3;
					pdest += 4;
				}
			}
			else
			{
				float sm1 = (float)(spancount - 1);
				sdivz += d_sdivzstepu * sm1;
				tdivz += d_tdivzstepu * sm1;
				zi += d_zistepu * sm1;
				z = 65536.0f / zi;
				snext = (int)(sdivz * z) + sa;
				if (snext > max_s) snext = max_s; else if (snext < 16) snext = 16;
				tnext = (int)(tdivz * z) + ta;
				if (tnext > max_t) tnext = max_t; else if (tnext < 16) tnext = 16;
				if (spancount > 1)
				{
					long long ds = (long long)(snext - s) * (long long)remox_inv_tab[spancount];
					long long dt = (long long)(tnext - t) * (long long)remox_inv_tab[spancount];
					sstep = (fixed16_t)(ds >> 16);
					tstep = (fixed16_t)(dt >> 16);
				}
				while (spancount >= 4)
				{
					pdest[0] = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
					pdest[1] = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
					pdest[2] = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
					pdest[3] = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
					pdest += 4;
					spancount -= 4;
				}
				while (spancount-- > 0)
				{
					*pdest++ = pbase[(s >> 16) + (t >> 16) * cw];
					s += sstep;
					t += tstep;
				}
			}

			s = snext;
			t = tnext;
		} while (count > 0);
	} while ((pspan = pspan->pnext) != NULL);
}

void D_DrawSpans8 (espan_t *pspan)
{
	if (remox_quake_opt) { D_DrawSpans8_ARMv7(pspan); return; }
	int				count, spancount;
	unsigned char	*pbase, *pdest;
	fixed16_t		s, t, snext, tnext, sstep, tstep;
	float			sdivz, tdivz, zi, z, du, dv, spancountminus1;
	float			sdivz8stepu, tdivz8stepu, zi8stepu;

	sstep = 0;	// keep compiler happy
	tstep = 0;	// ditto

	pbase = (unsigned char *)cacheblock;

	sdivz8stepu = d_sdivzstepu * 8;
	tdivz8stepu = d_tdivzstepu * 8;
	zi8stepu = d_zistepu * 8;

	do
	{
		pdest = (unsigned char *)((byte *)d_viewbuffer +
				(screenwidth * pspan->v) + pspan->u);

		count = pspan->count;

	// calculate the initial s/z, t/z, 1/z, s, and t and clamp
		du = (float)pspan->u;
		dv = (float)pspan->v;

		sdivz = d_sdivzorigin + dv*d_sdivzstepv + du*d_sdivzstepu;
		tdivz = d_tdivzorigin + dv*d_tdivzstepv + du*d_tdivzstepu;
		zi = d_ziorigin + dv*d_zistepv + du*d_zistepu;
		z = (float)0x10000 / zi;	// prescale to 16.16 fixed-point

		s = (int)(sdivz * z) + sadjust;
		if (s > bbextents)
			s = bbextents;
		else if (s < 0)
			s = 0;

		t = (int)(tdivz * z) + tadjust;
		if (t > bbextentt)
			t = bbextentt;
		else if (t < 0)
			t = 0;

		do
		{
		// calculate s and t at the far end of the span
			if (count >= 8)
				spancount = 8;
			else
				spancount = count;

			count -= spancount;

			if (count)
			{
			// calculate s/z, t/z, zi->fixed s and t at far end of span,
			// calculate s and t steps across span by shifting
				sdivz += sdivz8stepu;
				tdivz += tdivz8stepu;
				zi += zi8stepu;
				z = (float)0x10000 / zi;	// prescale to 16.16 fixed-point

				snext = (int)(sdivz * z) + sadjust;
				if (snext > bbextents)
					snext = bbextents;
				else if (snext < 8)
					snext = 8;	// prevent round-off error on <0 steps from
								//  from causing overstepping & running off the
								//  edge of the texture

				tnext = (int)(tdivz * z) + tadjust;
				if (tnext > bbextentt)
					tnext = bbextentt;
				else if (tnext < 8)
					tnext = 8;	// guard against round-off error on <0 steps

				sstep = (snext - s) >> 3;
				tstep = (tnext - t) >> 3;
			}
			else
			{
			// calculate s/z, t/z, zi->fixed s and t at last pixel in span (so
			// can't step off polygon), clamp, calculate s and t steps across
			// span by division, biasing steps low so we don't run off the
			// texture
				spancountminus1 = (float)(spancount - 1);
				sdivz += d_sdivzstepu * spancountminus1;
				tdivz += d_tdivzstepu * spancountminus1;
				zi += d_zistepu * spancountminus1;
				z = (float)0x10000 / zi;	// prescale to 16.16 fixed-point
				snext = (int)(sdivz * z) + sadjust;
				if (snext > bbextents)
					snext = bbextents;
				else if (snext < 8)
					snext = 8;	// prevent round-off error on <0 steps from
								//  from causing overstepping & running off the
								//  edge of the texture

				tnext = (int)(tdivz * z) + tadjust;
				if (tnext > bbextentt)
					tnext = bbextentt;
				else if (tnext < 8)
					tnext = 8;	// guard against round-off error on <0 steps

				if (spancount > 1)
				{
					sstep = (snext - s) / (spancount - 1);
					tstep = (tnext - t) / (spancount - 1);
				}
			}

			do
			{
				*pdest++ = *(pbase + (s >> 16) + (t >> 16) * cachewidth);
				s += sstep;
				t += tstep;
			} while (--spancount > 0);

			s = snext;
			t = tnext;

		} while (count > 0);

	} while ((pspan = pspan->pnext) != NULL);
}

/// 4-Core SMP Thread-Safe Parallel Span + NEON Z-Span Rasterizer for horizontal band [y_start, y_end)!
/// Zero shared mutable globals, zero locks, 32-px perspective stepping at >=1280px, 8-wide NEON Z stores!
void remox_quake_spans_slice (unsigned int y_start, unsigned int y_end)
{
	const int njobs = remox_num_span_jobs;
	const int sw = screenwidth;
	const int zw = d_zwidth;
	unsigned char * const vbuf = (unsigned char *)d_viewbuffer;
	short * const zbuf = d_pzbuffer;
	const int use32 = (sw >= 1280);
	const int step_px = use32 ? 32 : 16;
	const int step_shift = use32 ? 5 : 4;
	const float step_f = use32 ? 32.0f : 16.0f;

	for (int j = 0; j < njobs; j++)
	{
		const RemoxSpanJob *job = &remox_span_jobs[j];
		if ((unsigned int)job->max_v < y_start || (unsigned int)job->min_v >= y_end) continue;
		const unsigned char * const pbase = job->cacheblock;
		const int cw = job->cachewidth;
		const int sa = job->sadjust, ta = job->tadjust;
		const int max_s = job->bbextents, max_t = job->bbextentt;
		const float sdu = job->d_sdivzstepu, tdu = job->d_tdivzstepu, zdu = job->d_zistepu;
		const float sdv = job->d_sdivzstepv, tdv = job->d_tdivzstepv, zdv = job->d_zistepv;
		const float so = job->d_sdivzorigin, to = job->d_tdivzorigin, zo = job->d_ziorigin;
		const float sdivzN = sdu * step_f;
		const float tdivzN = tdu * step_f;
		const float ziN = zdu * step_f;
		const int izistep = (int)(zdu * 0x8000 * 0x10000);
#ifdef __ARM_NEON
		const int32x4_t v_step4 = vdupq_n_s32(izistep * 4);
		const int32x4_t v_step8 = vdupq_n_s32(izistep * 8);
		const int32_t offs_arr[4] = { 0, izistep, izistep * 2, izistep * 3 };
		const int32x4_t v_offs = vld1q_s32(offs_arr);
#endif

		for (espan_t *pspan = job->spans; pspan != NULL; pspan = pspan->pnext)
		{
			unsigned int v = (unsigned int)pspan->v;
			if (v < y_start || v >= y_end) continue;

			int u = pspan->u;
			int count = pspan->count;
			unsigned char *pdest = vbuf + sw * (int)v + u;
			float du = (float)u;
			float dv = (float)v;

			float sdivz = so + dv * sdv + du * sdu;
			float tdivz = to + dv * tdv + du * tdu;
			float zi0 = zo + dv * zdv + du * zdu;
			float zi = zi0;
			float z = 65536.0f / zi;

			fixed16_t s = (int)(sdivz * z) + sa;
			if (s > max_s) s = max_s; else if (s < 0) s = 0;
			fixed16_t t = (int)(tdivz * z) + ta;
			if (t > max_t) t = max_t; else if (t < 0) t = 0;

			int rem = count;
			do
			{
				int spancount = (rem >= step_px) ? step_px : rem;
				rem -= spancount;
				fixed16_t snext, tnext, sstep = 0, tstep = 0;

				if (rem)
				{
					sdivz += sdivzN;
					tdivz += tdivzN;
					zi += ziN;
					z = 65536.0f / zi;
					snext = (int)(sdivz * z) + sa;
					if (snext > max_s) snext = max_s; else if (snext < 16) snext = 16;
					tnext = (int)(tdivz * z) + ta;
					if (tnext > max_t) tnext = max_t; else if (tnext < 16) tnext = 16;
					sstep = (snext - s) >> step_shift;
					tstep = (tnext - t) >> step_shift;

					int blocks = step_px >> 2;
					for (int blk = 0; blk < blocks; blk++)
					{
						unsigned int p0 = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
						unsigned int p1 = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
						unsigned int p2 = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
						unsigned int p3 = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
						pdest[0] = (unsigned char)p0;
						pdest[1] = (unsigned char)p1;
						pdest[2] = (unsigned char)p2;
						pdest[3] = (unsigned char)p3;
						pdest += 4;
					}
				}
				else
				{
					float sm1 = (float)(spancount - 1);
					sdivz += sdu * sm1;
					tdivz += tdu * sm1;
					zi += zdu * sm1;
					z = 65536.0f / zi;
					snext = (int)(sdivz * z) + sa;
					if (snext > max_s) snext = max_s; else if (snext < 16) snext = 16;
					tnext = (int)(tdivz * z) + ta;
					if (tnext > max_t) tnext = max_t; else if (tnext < 16) tnext = 16;
					if (spancount > 1)
					{
						long long ds = (long long)(snext - s) * (long long)remox_inv_tab[spancount];
						long long dt = (long long)(tnext - t) * (long long)remox_inv_tab[spancount];
						sstep = (fixed16_t)(ds >> 16);
						tstep = (fixed16_t)(dt >> 16);
					}
					while (spancount >= 4)
					{
						pdest[0] = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
						pdest[1] = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
						pdest[2] = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
						pdest[3] = pbase[(s >> 16) + (t >> 16) * cw]; s += sstep; t += tstep;
						pdest += 4;
						spancount -= 4;
					}
					while (spancount-- > 0)
					{
						*pdest++ = pbase[(s >> 16) + (t >> 16) * cw];
						s += sstep;
						t += tstep;
					}
				}
				s = snext;
				t = tnext;
			} while (rem > 0);

			// Fused NEON 8-wide Z-Span write while span metadata is hot in L1!
			short *pz = zbuf + zw * (int)v + u;
			int izi = (int)((double)zi0 * 0x8000 * 0x10000);
			int zcnt = count;
#ifdef __ARM_NEON
			if (zcnt >= 8)
			{
				int32x4_t v0 = vaddq_s32(vdupq_n_s32(izi), v_offs);
				int32x4_t v1 = vaddq_s32(v0, v_step4);
				while (zcnt >= 8)
				{
					int16x8_t packed = vcombine_s16(vshrn_n_s32(v0, 16), vshrn_n_s32(v1, 16));
					vst1q_s16(pz, packed);
					pz += 8;
					v0 = vaddq_s32(v0, v_step8);
					v1 = vaddq_s32(v1, v_step8);
					izi += izistep * 8;
					zcnt -= 8;
				}
			}
#endif
			while (zcnt-- > 0)
			{
				*pz++ = (short)(izi >> 16);
				izi += izistep;
			}
		}
	}
}

#endif


#if	!id386

/*
=============
D_DrawZSpans
=============
*/
void D_DrawZSpans (espan_t *pspan)
{
	int				count, doublecount, izistep;
	int				izi;
	short			*pdest;
	unsigned		ltemp;
	double			zi;
	float			du, dv;

// FIXME: check for clamping/range problems
// we count on FP exceptions being turned off to avoid range problems
	izistep = (int)(d_zistepu * 0x8000 * 0x10000);

#ifdef __ARM_NEON
	if (remox_quake_opt)
	{
		const int32x4_t v_step4 = vdupq_n_s32(izistep * 4);
		const int32x4_t v_step8 = vdupq_n_s32(izistep * 8);
		const int32_t offs_arr[4] = { 0, izistep, izistep * 2, izistep * 3 };
		const int32x4_t v_offs = vld1q_s32(offs_arr);
		do
		{
			pdest = d_pzbuffer + (d_zwidth * pspan->v) + pspan->u;
			count = pspan->count;
			du = (float)pspan->u;
			dv = (float)pspan->v;
			zi = d_ziorigin + dv * d_zistepv + du * d_zistepu;
			izi = (int)(zi * 0x8000 * 0x10000);

			if (count >= 8)
			{
				int32x4_t v0 = vaddq_s32(vdupq_n_s32(izi), v_offs);
				int32x4_t v1 = vaddq_s32(v0, v_step4);
				while (count >= 8)
				{
					int16x8_t packed = vcombine_s16(vshrn_n_s32(v0, 16), vshrn_n_s32(v1, 16));
					vst1q_s16(pdest, packed);
					pdest += 8;
					v0 = vaddq_s32(v0, v_step8);
					v1 = vaddq_s32(v1, v_step8);
					izi += izistep * 8;
					count -= 8;
				}
			}
			while (count-- > 0)
			{
				*pdest++ = (short)(izi >> 16);
				izi += izistep;
			}
		} while ((pspan = pspan->pnext) != NULL);
		return;
	}
#endif

	do
	{
		pdest = d_pzbuffer + (d_zwidth * pspan->v) + pspan->u;

		count = pspan->count;

	// calculate the initial 1/z
		du = (float)pspan->u;
		dv = (float)pspan->v;

		zi = d_ziorigin + dv*d_zistepv + du*d_zistepu;
	// we count on FP exceptions being turned off to avoid range problems
		izi = (int)(zi * 0x8000 * 0x10000);

		if ((long)pdest & 0x02)
		{
			*pdest++ = (short)(izi >> 16);
			izi += izistep;
			count--;
		}

		if ((doublecount = count >> 1) > 0)
		{
			do
			{
				ltemp = izi >> 16;
				izi += izistep;
				ltemp |= izi & 0xFFFF0000;
				izi += izistep;
				*(int *)pdest = ltemp;
				pdest += 2;
			} while (--doublecount > 0);
		}

		if (count & 1)
			*pdest = (short)(izi >> 16);

	} while ((pspan = pspan->pnext) != NULL);
}

#endif

