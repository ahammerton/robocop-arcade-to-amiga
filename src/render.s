; Renderer (phase 5, docs/RENDERER.md).
;
; Stages so far: the colour allocator, the front playfield (PF1) and
; scrolling (1); the back playfield (PF2) in PF1's holes (2); sprites (3);
; the text layer, from a screen-fixed overlay (4); double buffering, the
; blitter working from a queue beside the CPU (5).
;
; Tiles and holes are drawn by the CPU into a background buffer
; (r_display); the copper shows one of two screen buffers (r_screens) with
; the same layout. Each redraw draws the screen not shown: the background's
; cells changed since that screen was last drawn, and the cells its sprites
; covered then, are copied in by the blitter, then this redraw's sprites
; are cut in (blitter, from a chip RAM cache of converted cells). The blits
; go into a queue the level 3 interrupt feeds to the blitter (blitq_run),
; so render_frame returns once its work is queued, and the CPU builds the
; next background while the blitter finishes this screen. Each screen has
; its own copper list, with the colours when they changed, and the
; vertical blank interrupt (render_vblank) puts a finished screen up.
;
; The display buffer holds the arcade's whole PF1 tilemap (512x512 pixels,
; it wraps) in 8 interleaved bitplanes, with a 64-pixel margin on the left
; (the fetch can start up to 64 pixels before the window) and a copy of the
; map's left 256 pixels on the right, so the window never wraps inside a
; line. The copper points the bitplanes at the window and reloads them where
; the map wraps vertically. Eight pointers don't fit in one horizontal
; blank, so the buffer repeats the map's first 16 rows below row 511: the
; planes can run on into the copy, planes 1-4 are reloaded at the end of one
; line and planes 5-8 at the end of the next. Moves at lines 254-256 came
; out late in tests/render/scroll.sh, so the reload avoids those lines.
;
; Colours: one register per distinct colour value in the arcade palette
; (render_palette). Tiles are converted from the installer's 4-plane data
; to register numbers by the CPU into a clean copy of the layer in fast RAM
; (plus a 1-plane opacity mask), then copied into the display buffer.
;
; PF2 has no display copy of its own: it is converted into a clean layer in
; fast RAM, and wherever a PF1 cell in the window has transparent pixels,
; render_holes composites PF2 (at the current parallax offset) and PF1 into
; the display buffer. A stamp per display cell records the offset it was
; composited at, so cells are redone only when the offset or their content
; changes.
;
; Call render_init once, render_frame for each redraw (not from an
; interrupt: it waits for the blitter's interrupt). The caller's level 3
; interrupt calls blitq_run when the blitter finishes (BLIT) and
; render_vblank on each vertical blank (VERTB); it copies the game's
; sprite list to spr_dma_in and counts r_commit when the game commits one.
; Plain 68020 code. Include it in the program's code section, after that
; section's code: it ends by switching to its own BSS sections.

R_MARGIN	= 8			; bytes: 64 pixels
R_PLANEB	= R_MARGIN+64+32	; bytes per plane line: margin, map, copy
COPY_COLS	= 16			; tile columns that are copied
R_ROWB		= R_PLANEB*8		; bytes per pixel row (interleaved)
R_LINES		= 512+16
R_SIZE		= R_ROWB*R_LINES	; display buffer (chip RAM)
L_PLANEB	= 64			; clean layer: 512 pixels
L_ROWB		= L_PLANEB*8
L_SIZE		= L_ROWB*512		; clean layer (fast RAM)
M_SIZE		= L_PLANEB*512		; opacity mask (fast RAM)
L2_PLANEB	= 64+4			; PF2 clean layer: 512 pixels + words 0-1 again
L2_ROWB		= L2_PLANEB*8
L2_SIZE		= L2_ROWB*512		; (fast RAM)
STAMP_COLS	= 48			; display buffer cells: 32 map + 16 copied
CELL_ROWS	= 33			; ... 32 map rows + the copied rows 512-527
SPR_SLOTS	= 512			; sprite cache in chip RAM
SPR_SLOT	= 512			; 16 rows x 8 planes, and the mask per plane row
SPR_MASKS	= SPR_SLOTS*256		; the images first, then the masks, so a
					; run of slots holds a run of cells
SPR_RUN		= 4			; cells blitted together at most
SPR_HASH	= 4096
SPR_TRIES	= 16			; slots skipped at most to keep recent ones
NCELLS		= STAMP_COLS*CELL_ROWS	; display buffer cells
BQ_ENTRIES	= 1024			; blitter queue
BQ_SIZE		= 40
BQ_BLIT		= 0			; entry: type, BLTSIZE, then BLTCON0-1,
					; AFWM-ALWM, C, B, A, D, C-B, A-D modulos
BQ_SET		= 1			; word 2(entry) -> (4(entry))
BQ_WAIT		= 2			; hold until screen 2(entry) isn't shown
BC_COPY		= 0			; what a blit is for, at 36(entry): cells
BC_SPRITE	= 1			; copied, sprite cuts, text cuts, text
BC_TEXT		= 2			; copied back (test builds time each kind)
BC_RESTORE	= 3
VIS_TOP		= 8			; visible arcade lines
VIS_BOTTOM	= 248

TILE_BYTES	= 16*4*2		; installer tile: 16 rows of 4 plane words
ENTRY_BYTES	= 16*8*2+16*2		; converted tile: 16 rows of 8, mask
POOL_ENTRIES	= 2048
KLIST		= 8*17			; per palette: 8 lists of up to 16 + end

BAC06_PF1	= $6000			; control 0-3, then scroll at +$10
BAC06_PF1_VRAM	= $a000
BAC06_PF2	= $c000
BAC06_PF2_VRAM	= $d000
BAC06_TXT	= $0000
BAC06_TXT_ROWSCROLL	= $2400
BAC06_TXT_VRAM	= $4000
TXT_ROWS	= 30			; text: overlay rows (8 lines) and columns
TXT_COLS	= 32
OV_PLANEB	= 32			; overlay: 256 pixels a plane line
OV_ROWB		= OV_PLANEB*8
OV_SIZE		= OV_ROWB*240
TR_MAX		= 96			; text rectangles kept per screen
IO_PAL_RG	= $10000		; GGRR
IO_PAL_B	= $14000		; 00BB

; Screen: the 256x240 arcade picture centred in PAL lowres.
DIW_V		= $2c+8			; first line
DIW_H		= $81+32		; first pixel
DDF_START	= $28			; fetch starts 32 pixels before DIW_H (copper_at)
FETCH_BYTES	= 40			; 5 fetches of 64 bits per plane line
WAIT_H		= $e1			; copper waits: end of the line, after its fetch

BPLCON3		= $106
COLOR00		= $180
DMACONR		= $002
VPOSR		= $004
R_INTENA	= $09a
R_INTREQ	= $09c
COP1LC_		= $080
BLTCON0		= $040
BLTCON1		= $042
BLTAFWM		= $044
BLTCPT		= $048
BLTBPT		= $04c
BLTAPT		= $050
BLTDPT		= $054
BLTSIZE		= $058
BLTCMOD		= $060
BLTBMOD		= $062
BLTAMOD		= $064
BLTDMOD		= $066

	ifd	SNAPSHOT
	ifnd	NOTIMING
TIMING		= 1			; (-DNOTIMING: no timing, for the profile)
	endif
	endif

; Test builds time the renderer's waits: WT0 pushes the line counter, WT1 n
; pops it and adds the lines since to r_count_wait + 4 n (keeps d0-d7/a0-a6
; but the flags).
WT0	macro
	ifd	TIMING
	move.l	d0,-(sp)
	bsr	bq_lines
	move.l	(sp),-(sp)
	move.l	d0,4(sp)
	move.l	(sp)+,d0
	endif
	endm
WT1	macro
	ifd	TIMING
	movem.l	d0-d1/a1,-(sp)
	bsr	bq_lines
	sub.l	12(sp),d0
	and.l	#$ffffff,d0
	cmp.l	#65536,d0
	bhs.s	.wt\@
	lea	r_count_wait,a1
	add.l	d0,\1*4(a1)
.wt\@:	movem.l	(sp)+,d0-d1/a1
	addq.l	#4,sp
	endif
	endm

; ... and the phases of a redraw: PH n adds the lines since the last PH to
; r_count_cpu + 4 n (PH -1 only starts the clock).
PH	macro
	ifd	TIMING
	movem.l	d0-d1/a1,-(sp)
	bsr	bq_lines
	move.l	d0,d1
	sub.l	ph_t0(pc),d0
	move.l	d1,ph_t0
	if	\1>=0
	and.l	#$ffffff,d0
	cmp.l	#65536,d0
	bhs.s	.ph\@
	lea	r_count_cpu,a1
	add.l	d0,\1*4(a1)
	endif
.ph\@:	movem.l	(sp)+,d0-d1/a1
	endif
	endm

	xdef	render_init
	xdef	render_frame
	xdef	render_copper

; Pointers set by the caller before render_init.
r_bac06:	dc.l	0
r_io:		dc.l	0
r_tiles1:	dc.l	0		; installer tiles1.bpl (fast RAM)
r_tiles2:	dc.l	0		; installer tiles2.bpl (fast RAM)
r_display:	dc.l	0		; R_SIZE, chip RAM: background
r_screens:	dc.l	0,0		; R_SIZE each, chip RAM: the two screens
r_screen:	dc.l	0		; the one this redraw draws
r_sprgfx:	dc.l	0		; installer sprites.bpl (fast RAM)
r_sprcache:	dc.l	0		; SPR_SLOTS * SPR_SLOT, chip RAM
r_layer1:	dc.l	0		; L_SIZE, fast RAM
r_mask1:	dc.l	0		; M_SIZE, fast RAM
r_layer2:	dc.l	0		; L2_SIZE, fast RAM
r_chars:	dc.l	0		; installer char.bpl (fast RAM)
r_commit:	dc.w	0		; counted by the caller: sprite lists

; Layer descriptors: what differs between PF1 and PF2.
LD_CTRL		= 0			; .w control registers in the bac06 region
LD_VRAM		= 2			; .w tile RAM in the bac06 region
LD_SHADOW	= 4			; tile RAM last seen
LD_CACHE	= 8			; (tile, palette) -> converted entry
LD_SRC		= 12			; address of the source tiles pointer
LD_KLISTS	= 16
LD_DRAW		= 20			; draws one tile: d0 = word, d7 = index
LD_ENTRIES	= 24			; .w first palette entry of the layer
LD_DIRTY	= 26			; .w its word in pal_dirty
LD_TILES	= 28			; .w number of source tiles
LD_PEN0		= 30			; .b first pen with a colour (0 opaque, 1)
LD_ALL		= 31			; .b redraw everything

pf1_desc:	dc.w	BAC06_PF1,BAC06_PF1_VRAM
		dc.l	pf1_shadow,tile_cache,r_tiles1,klists,pf1_tile
		dc.w	512,4,2048
		dc.b	1,0
spr_desc:	dc.w	0,0		; (for build_klists and tile_convert)
		dc.l	0,0,r_sprgfx,klists3,0
		dc.w	256,2,4096
		dc.b	1,0
pf2_desc:	dc.w	BAC06_PF2,BAC06_PF2_VRAM
		dc.l	pf2_shadow,tile_cache2,r_tiles2,klists2,pf2_tile
		dc.w	768,6,1024
		dc.b	0,0

render_init:
	movem.l	d0-d1/a0,-(sp)
	bsr	pal_reset
	lea	pal_raw,a0
	move.w	#1024-1,d0
.pr:	move.l	#-1,(a0)+		; the BB half never reads -1
	dbf	d0,.pr
	lea	tile_cache,a0
	move.w	#(2048+1024)*16/4-1,d0
.tc:	clr.l	(a0)+
	clr.l	(a0)+
	clr.l	(a0)+
	clr.l	(a0)+
	dbf	d0,.tc
	move.l	#tile_pool,pool_next
	lea	stamps,a0
	move.w	#STAMP_COLS*32-1,d0
.s:	clr.l	(a0)+
	dbf	d0,.s
	lea	need0,a0		; each screen's first redraw: everything
	move.w	#2*NCELLS-1,d0
.d:	move.w	#-1,(a0)+
	dbf	d0,.d
	clr.l	bq_put
	clr.l	bq_got
	st	bq_idle
	move.w	#-1,bq_copied
	move.w	#-1,r_shown
	move.w	#-1,r_coplc
	move.w	#-1,r_swap_req
	bsr	spr_flush
	st	spr_all
	st	txt_all
	st	pf1_desc+LD_ALL
	st	pf2_desc+LD_ALL
	movem.l	(sp)+,d0-d1/a0
	rts

; The colour allocator with nothing allocated and no entry seen.
pal_reset:
	movem.l	d0/a0,-(sp)
	lea	pal_shadow,a0
	move.w	#1024-1,d0
.p:	move.l	#-1,(a0)+
	dbf	d0,.p
	lea	reg_value,a0
	move.w	#256-1,d0
.r:	move.l	#-1,(a0)+
	dbf	d0,.r
	lea	reg_count,a0
	move.w	#256/2-1,d0
.c:	clr.l	(a0)+
	dbf	d0,.c
	clr.l	reg_value		; register 0: black, the border and
	move.w	#$7fff,reg_count	; transparent PF1 pixels, never freed
	lea	entry_reg,a0
	move.w	#1024/4-1,d0
.e:	clr.l	(a0)+
	dbf	d0,.e
	movem.l	(sp)+,d0/a0
	rts

; One redraw, into the screen not shown. The game's sprite list and scroll
; registers are taken together first; then palette, tiles and holes (CPU,
; into the background, once the blitter has copied what the last redraw
; needed from it); then the screen's work is queued for the blitter: wait
; until the screen is off display, copy cells from the background, cut the
; sprites, and ask for the screen to be shown. Its copper list is written
; once the other screen is up.
render_frame:
	movem.l	d0-d7/a0-a6,-(sp)
	lea	CUSTOM,a5
	moveq	#1,d0
	and.w	r_frame(pc),d0
	move.w	d0,r_target
	lea	r_screens(pc),a0
	move.l	(a0,d0.w*4),r_screen
	mulu.w	#2*NCELLS,d0
	lea	need0,a0
	add.l	d0,a0
	move.l	a0,r_need
	lea	mark0,a0
	add.l	d0,a0
	move.l	a0,r_mark
	move.w	#$4000,R_INTENA(a5)	; (no interrupts: one consistent state)
	lea	spr_dma_in,a0
	lea	spr_dma,a1
	move.w	#$800/16-1,d0
.list:	move.l	(a0)+,(a1)+
	move.l	(a0)+,(a1)+
	move.l	(a0)+,(a1)+
	move.l	(a0)+,(a1)+
	dbf	d0,.list
	move.l	r_bac06(pc),a0
	move.l	BAC06_PF1+$10(a0),scr_pf1x
	move.l	BAC06_PF2+$10(a0),scr_pf2x
	move.w	#$c000,R_INTENA(a5)
	WT0
.copied:
	tst.w	bq_copied		; last redraw's copies from the background
	beq.s	.copied
	WT1	1
	PH	-1
	bsr	render_palette
	bsr	hole_offset
	lea	pf2_desc(pc),a4
	bsr	layer_tiles
	lea	pf1_desc(pc),a4
	bsr	layer_tiles
	PH	0
	bsr	render_holes
	PH	1
	bsr	screen_cells
	clr.w	bq_copied
	bsr	bq_entry		; the blitter waits for the screen
	move.w	#BQ_WAIT,(a0)
	move.w	r_target(pc),2(a0)
	bsr	bq_push
	bsr	copy_dirty
	bsr	txt_restore
	lea	bq_copied(pc),a1
	moveq	#-1,d1
	bsr	bq_set
	PH	2
	bsr	render_sprites
	PH	3
	bsr	render_text
	PH	4
	WT0
.free:	move.w	r_shown(pc),d0		; its copper list is free once the
	cmp.w	r_target(pc),d0		; other screen is up
	beq.s	.free
	WT1	2
	PH	-1
	bsr	render_copper
	PH	5
	lea	r_swap_req(pc),a1	; show it when the blits are done
	move.w	r_target(pc),d1
	bsr	bq_set
	addq.w	#1,r_frame
	movem.l	(sp)+,d0-d7/a0-a6
	rts

r_frame:	dc.w	0		; redraws
r_target:	dc.w	0		; the screen this redraw draws (0, 1)
r_need:		dc.l	0		; ... its cells to copy (need0 or need1)
r_mark:		dc.l	0		; ... the cells its sprites cover
scr_pf1x:	dc.w	0		; scroll registers this redraw
scr_pf1y:	dc.w	0
scr_pf2x:	dc.w	0
scr_pf2y:	dc.w	0
cop_colours:	dc.b	0		; the colours changed: into the copper list
	even

; --- the blitter queue and the screens -----------------------------------------

; The next free queue entry -> a0 (waits while the queue is full).
bq_entry:
	move.l	d0,-(sp)
	move.l	bq_put(pc),d0
	sub.l	bq_got(pc),d0
	cmp.l	#BQ_ENTRIES-1,d0
	blo.s	.room
	WT0
.full:	move.l	bq_put(pc),d0
	sub.l	bq_got(pc),d0
	cmp.l	#BQ_ENTRIES-1,d0
	bhs.s	.full
	WT1	3
.room:
	move.l	bq_put(pc),d0
	and.w	#BQ_ENTRIES-1,d0
	mulu.w	#BQ_SIZE,d0
	lea	bq_buf,a0
	add.l	d0,a0
	move.l	(sp)+,d0
	rts

; Queue the entry bq_entry gave; wake the blitter interrupt if it's idle.
bq_push:
	addq.l	#1,bq_put
	tst.b	bq_idle
	beq.s	.x
	move.w	#$8040,CUSTOM+R_INTREQ	; SET | BLIT
.x:	rts

; Queue a write of word d1 to (a1), done when the blitter gets there.
bq_set:	bsr	bq_entry
	move.w	#BQ_SET,(a0)
	move.w	d1,2(a0)
	move.l	a1,4(a0)
	bra.s	bq_push

; Wait until the blitter has done everything queued.
render_drain:
	move.l	bq_got(pc),d0
	cmp.l	bq_put(pc),d0
	bne.s	render_drain
	tst.b	bq_idle
	beq.s	render_drain
	rts

; Start the next queued blit, after the flag writes and waits in front of
; it. From the level 3 interrupt (a5 = CUSTOM), when a blit has finished or
; work was queued for an idle blitter. Uses d0-d7/a0-a1.
blitq_run:
	tst.w	DMACONR(a5)		; (Agnus: the first test can be early)
	btst	#14,DMACONR(a5)
	bne	.x			; busy: its own interrupt comes
	ifd	TIMING
	tst.b	bq_timing		; the last blit's time (lines), by kind
	beq.s	.next
	sf	bq_timing
	bsr	bq_lines
	sub.l	bq_t0(pc),d0
	and.l	#$ffffff,d0
	cmp.l	#4096,d0		; (a misread: ignore it)
	bhs.s	.next
	move.w	bq_cat(pc),d1
	lea	r_count_bl(pc),a1
	add.l	d0,(a1,d1.w*4)
	endif
.next:	move.l	bq_got(pc),d0
	cmp.l	bq_put(pc),d0
	beq	.idle
	and.w	#BQ_ENTRIES-1,d0
	mulu.w	#BQ_SIZE,d0
	lea	bq_buf,a0
	add.l	d0,a0
	move.w	(a0),d0
	beq.s	.blit
	subq.w	#BQ_SET,d0
	bne.s	.wait
	move.l	4(a0),a1
	move.w	2(a0),(a1)
	addq.l	#1,bq_got
	cmp.l	#r_swap_req,a1		; a finished screen: up at once if it
	bne.s	.next			; can be
	move.l	VPOSR(a5),d0		; (not near the frame's end, where
	lsr.l	#8,d0			; the copper may restart before the
	and.w	#$7ff,d0		; vertical blank interrupt is taken,
	cmp.w	#8,d0			; nor before that interrupt)
	blo.s	.next
	cmp.w	#300,d0
	bhs.s	.next
	bsr	swap_now
	bra.s	.next
.wait:	move.w	r_shown(pc),d0
	cmp.w	2(a0),d0
	bne.s	.go			; still shown: render_vblank wakes us
	ifd	TIMING
	move.b	#2,bq_why
	endif
	bra	.idle
.go:	addq.l	#1,bq_got
	bra.s	.next
.blit:
	ifd	TIMING
	clr.b	bq_why0
	tst.b	bq_why			; idle until now: for how long, and why
	beq.s	.busy
	moveq	#0,d1
	move.b	bq_why(pc),d1
	clr.b	bq_why
	bsr	bq_lines
	sub.l	bq_t0(pc),d0
	and.l	#$ffffff,d0
	cmp.l	#65536,d0
	bhs.s	.busy
	lea	r_count_wait+4*3(pc),a1	; (4: empty queue, 5: waiting)
	add.l	d0,(a1,d1.w*4)
.busy:
	endif
	movem.l	4(a0),d0-d7
	lea	BLTCON0(a5),a1
	movem.l	d0-d5,(a1)		; BLTCON0 .. BLTDPT
	lea	BLTCMOD(a5),a1
	movem.l	d6-d7,(a1)		; the four modulos
	addq.l	#1,bq_got
	sf	bq_idle
	ifd	TIMING
	move.w	36(a0),bq_cat
	bsr	bq_lines
	move.l	d0,bq_t0
	st	bq_timing
	endif
	move.w	2(a0),BLTSIZE(a5)
	rts
.idle:	st	bq_idle
	ifd	TIMING
	tst.b	bq_why0			; (already idle)
	bne.s	.x
	st	bq_why0
	tst.b	bq_why
	bne.s	.why
	move.b	#1,bq_why
.why:	bsr	bq_lines
	move.l	d0,bq_t0
	endif
.x:	rts

; Each vertical blank (level 3, a5 = CUSTOM): the list written to COP1LC
; during the last frame is now the copper's (r_shown); then a finished
; screen goes up if it can (swap_now). Uses d0-d7/a0-a1.
render_vblank:
	addq.l	#1,r_vbl
	move.w	r_coplc(pc),d0
	bmi.s	.req
	move.w	d0,r_shown
	move.w	#-1,r_coplc
	move.l	r_vbl(pc),r_shown_at
	tst.b	bq_idle
	beq.s	.req
	bsr	blitq_run		; (it may be waiting for that)
.req:				; (on into swap_now)

; Put the finished screen (r_swap_req) up: its list goes to COP1LC, which
; the copper starts at the next frame. Only if the screen shown now has
; been shown for a frame already, so each is shown for two frames at
; least (25 Hz), and no other is on its way. Called at the vertical blank
; and as soon as the blitter finishes a screen: waiting for the vertical
; blank to write COP1LC kept the old screen up a frame longer, and the
; blitter can't start the next redraw until it is gone. Uses d0-d1.
swap_now:
	move.w	r_swap_req(pc),d0
	bmi.s	.x
	tst.w	r_coplc
	bpl.s	.x
	move.l	r_vbl(pc),d1
	cmp.l	r_shown_at(pc),d1
	beq.s	.x
	move.w	d0,r_coplc
	move.w	#-1,r_swap_req
	mulu.w	#COPLIST_BYTES,d0
	add.l	#coplists,d0
	move.l	d0,COP1LC_(a5)		; the copper starts it next frame
	addq.l	#1,r_swaps
.x:	rts

	ifd	SNAPSHOT
; d0 = CIA-B's line counter (24 bits). Reading the high byte latches it.
bq_lines:
	move.w	sr,-(sp)
	or.w	#$0700,sr		; (level 6 reads it too)
	moveq	#0,d0
	move.b	$bfda00,d0
	swap	d0
	move.b	$bfd900,d0
	lsl.w	#8,d0
	move.b	$bfd800,d0
	move.w	(sp)+,sr
	rts
bq_t0:		dc.l	0
ph_t0:		dc.l	0
bq_cat:		dc.w	0
bq_timing:	dc.b	0
bq_why:		dc.b	0		; idle since bq_t0: 1 empty, 2 waiting
bq_why0:	dc.b	0		; ... (set while idle)
	even
	endif
bq_put:		dc.l	0		; entries queued
bq_got:		dc.l	0		; ... taken by the blitter interrupt
bq_idle:	dc.b	0		; the blitter interrupt has nothing to do
	even
bq_copied:	dc.w	0		; the blitter has copied the background
r_shown:	dc.w	0		; the screen the copper shows, -1 none
r_coplc:	dc.w	0		; ... its list from next frame, -1
r_swap_req:	dc.w	0		; a finished screen to show, -1
r_shown_at:	dc.l	0		; r_vbl when r_shown went up
r_vbl:		dc.l	0		; vertical blanks
r_swaps:	dc.l	0		; screens shown

; --- colours ---------------------------------------------------------------

; Compare the arcade palette with the shadow copy. Entries whose value
; changed give up their register; then each takes the register already
; holding its new value, or a free one. An entry that ends up in a
; different register marks its (layer, palette) dirty. For a small change
; (16 entries or fewer: a palette animation step) an entry keeps its
; register if nothing else uses it any more, and its colour changes in
; place, so nothing drawn needs redrawing; that can leave two registers
; with one colour, so if the registers ever run out, the allocation is
; rebuilt from scratch and everything redrawn.
render_palette:
	move.l	r_io(pc),a0		; any change at all? (cheap: long compares)
	lea	IO_PAL_RG(a0),a1
	lea	pal_raw,a2
	move.w	#1024/2-1,d0
.q1:	cmpm.l	(a1)+,(a2)+
	dbne	d0,.q1
	bne.s	.diff
	lea	IO_PAL_B(a0),a1
	move.w	#1024/2-1,d0
.q2:	cmpm.l	(a1)+,(a2)+
	dbne	d0,.q2
	bne.s	.diff
	rts
.diff:	lea	IO_PAL_RG(a0),a1
	lea	pal_raw,a2
	move.w	#1024/2-1,d0
.c1:	move.l	(a1)+,(a2)+
	dbf	d0,.c1
	lea	IO_PAL_B(a0),a1
	move.w	#1024/2-1,d0
.c2:	move.l	(a1)+,(a2)+
	dbf	d0,.c2
	sf	pal_full
	bsr.s	pal_pass
	tst.b	pal_full
	beq.s	.ok
	bsr	pal_reset		; out of registers: start again
	bsr.s	pal_pass
	moveq	#-1,d0
	move.l	d0,pal_dirty
	move.l	d0,pal_dirty+4
.ok:	st	cop_colours
	rts

pal_pass:
	move.l	r_io(pc),a0
	lea	IO_PAL_RG(a0),a1
	lea	IO_PAL_B(a0),a2
	lea	pal_shadow,a3
	lea	entry_reg,a4
	lea	changed,a6
	lea	reg_count,a0
	moveq	#0,d7			; entry
	moveq	#0,d2
.scan:	moveq	#0,d0
	move.b	1(a2,d7.w*2),d0		; BB
	swap	d0
	move.w	(a1,d7.w*2),d0		; GGRR
	cmp.l	(a3,d7.w*4),d0
	beq.s	.same
	move.l	d0,(a3,d7.w*4)
	move.w	d7,(a6)+
	move.b	(a4,d7.w),d2		; old register
	subq.w	#1,(a0,d2.w*2)
.same:	addq.w	#1,d7
	cmp.w	#1024,d7
	blo.s	.scan
	move.w	#-1,(a6)
	move.l	a6,d6
	sub.l	#changed+2*16,d6	; d6 <= 0: a small change
	lea	changed,a6
	cmp.w	#-1,(a6)
	beq	.done

	lea	reg_value,a1
.next:	move.w	(a6)+,d7
	bmi	.colours
	move.l	(a3,d7.w*4),d0
	; its own register, if nothing else uses it now: change its colour in
	; place, so nothing drawn with it needs redrawing (palette animation)
	moveq	#0,d1
	tst.l	d6
	bgt.s	.share
	move.b	(a4,d7.w),d1
	beq.s	.share			; (register 0 stays black)
	tst.w	(a0,d1.w*2)
	bne.s	.share
	move.l	d0,(a1,d1.w*4)
	bra.s	.got
.share:	; a register with this value?
	move.l	a1,a2
	move.w	#256-1,d1
.find:	cmp.l	(a2)+,d0
	dbeq	d1,.find
	beq.s	.found
	; a free one
	move.l	a0,a2
	move.w	#256-1,d1
.free:	tst.w	(a2)+
	dbeq	d1,.free
	bne.s	.full
	move.l	a2,d1
	sub.l	a0,d1
	lsr.l	#1,d1
	subq.l	#1,d1			; register number
	move.l	d0,(a1,d1.w*4)
	bra.s	.got
.full:	moveq	#0,d1			; all 256 taken: rebuild (see above)
	st	pal_full
	addq.w	#1,pal_overflow
	bra.s	.got
.found:	move.l	a2,d1
	sub.l	a1,d1
	lsr.l	#2,d1
	subq.l	#1,d1
.got:	addq.w	#1,(a0,d1.w*2)
	cmp.b	(a4,d7.w),d1
	beq	.next
	move.b	d1,(a4,d7.w)
	lea	pal_dirty(pc),a2	; dirty: bit palette of word layer
	move.w	d7,d0
	lsr.w	#4,d0
	moveq	#15,d2
	and.w	d0,d2
	lsr.w	#4,d0
	move.w	(a2,d0.w*2),d3
	bset	d2,d3
	move.w	d3,(a2,d0.w*2)
	bra	.next
.colours:
.done:	rts

pal_dirty:	dc.w	0,0,0,0		; text, sprites, PF1, PF2: a bit per palette
pal_overflow:	dc.w	0
pal_full:	dc.b	0
	even
pool_next:	dc.l	0
; Counters for test builds (the snapshot writes them): cells composited,
; times every stamp was dropped, PF2 tiles drawn, PF1 tiles drawn, sprite
; cells drawn, sprite cache misses, screen cells copied.
r_counts:
r_count_cells:	dc.l	0
r_count_clears:	dc.l	0
r_count_pf2:	dc.l	0
r_count_pf1:	dc.l	0
r_count_spr:	dc.l	0
r_count_miss:	dc.l	0
r_count_copy:	dc.l	0
r_count_txt:	dc.l	0
r_count_chr:	dc.l	0
r_count_bl:	dc.l	0,0,0,0		; blitter lines (64 us), by BC_ kind
r_count_wait:	dc.l	0,0,0,0,0,0	; lines waiting: renderer for a frame,
					; for the copies, for the copper list,
					; for queue room; blitter on an empty
					; queue, on a shown screen
r_count_cpu:	dc.l	0,0,0,0,0,0	; renderer lines: palette and tiles,
					; holes, copies, sprites, text, copper
R_COUNTS	= 25
cur_layer:	dc.l	0

; All 256 registers from reg_value: per bank of 32, the high nibbles, then
; the low nibbles with LOCT. Values are $00BBGGRR.
load_colours:
	lea	reg_value,a0
	moveq	#0,d6			; BPLCON3 bank bits
	moveq	#8-1,d7
.bank:	move.w	d6,BPLCON3(a5)
	lea	COLOR00(a5),a1
	move.l	a0,a2
	moveq	#32-1,d5
.hi:	move.l	(a2)+,d0
	bsr.s	rgb12
	move.w	d1,(a1)+
	dbf	d5,.hi
	move.w	d6,d0
	or.w	#$0200,d0		; LOCT
	move.w	d0,BPLCON3(a5)
	lea	COLOR00(a5),a1
	moveq	#32-1,d5
.lo:	move.l	(a0)+,d0
	and.l	#$0f0f0f,d0
	lsl.l	#4,d0
	bsr.s	rgb12
	move.w	d1,(a1)+
	dbf	d5,.lo
	add.w	#$2000,d6
	dbf	d7,.bank
	move.w	#0,BPLCON3(a5)
	rts

; d0 = $00BBGGRR -> d1 = $0RGB from the high nibbles. Uses d2.
rgb12:	move.l	d0,d1
	lsr.l	#4,d1
	and.w	#$000f,d1
	lsl.w	#8,d1			; R: bits 4-7
	move.l	d0,d2
	lsr.l	#8,d2
	and.w	#$00f0,d2		; G: bits 12-15
	or.w	d2,d1
	move.l	d0,d2
	swap	d2
	lsr.w	#4,d2
	and.w	#$000f,d2		; B: bits 20-23
	or.w	d2,d1
	rts

; --- tiles -------------------------------------------------------------------

; Redraw every tile of the layer at a4 whose tilemap word changed since the
; last redraw, or whose palette is dirty (everything on the first call).
layer_tiles:
	move.l	a4,cur_layer
	move.w	LD_DIRTY(a4),d1
	lea	pal_dirty(pc),a0
	move.w	(a0,d1.w),d0
	tst.b	LD_ALL(a4)
	beq.s	.part
	moveq	#-1,d0
.part:	tst.w	d0
	beq.s	.lists
	bsr	build_klists
.lists:	move.w	LD_DIRTY(a4),d1
	lea	pal_dirty(pc),a0
	move.w	(a0,d1.w),d5		; d5 = dirty palettes
	clr.w	(a0,d1.w)
	move.l	r_bac06(pc),a0
	moveq	#0,d1			; (offsets are over $7fff: no .w indexing)
	move.w	LD_CTRL(a4),d1
	cmp.w	#1,6(a0,d1.l)		; shape 1 (2x2 screens) only, for now
	bne	.out
	move.w	LD_VRAM(a4),d1
	add.l	d1,a0
	move.l	LD_SHADOW(a4),a1
	tst.b	LD_ALL(a4)
	bne.s	.full
	tst.w	d5
	bne.s	.dirty
	; nothing dirty: long compares, and only the words that differ
	move.w	#1024/2-1,d6
.q:	cmpm.l	(a0)+,(a1)+
	bne.s	.qdiff
.qnext:	dbf	d6,.q
	rts
.qdiff:	move.l	a1,d7
	sub.l	LD_SHADOW(a4),d7
	subq.l	#4,d7
	lsr.l	#1,d7			; index of the first word
	move.w	-4(a0),d0
	cmp.w	-4(a1),d0
	beq.s	.q2nd
	move.w	d0,-4(a1)
	bsr.s	.one
.q2nd:	addq.w	#1,d7
	move.w	-2(a0),d0
	cmp.w	-2(a1),d0
	beq.s	.qnext
	move.w	d0,-2(a1)
	bsr.s	.one
	bra.s	.qnext
.one:	movem.l	d5-d7/a0-a1/a4,-(sp)
	move.l	LD_DRAW(a4),a2
	jsr	(a2)
	movem.l	(sp)+,d5-d7/a0-a1/a4
	rts

	; dirty palettes: forget their converted tiles first
.dirty:	move.l	LD_CACHE(a4),a2
	moveq	#0,d1
.dp:	btst	d1,d5
	beq.s	.dpn
	lea	(a2,d1.w*4),a3
	move.w	LD_TILES(a4),d2
	subq.w	#1,d2
.dpc:	clr.l	(a3)
	lea	16*4(a3),a3
	dbf	d2,.dpc
.dpn:	addq.w	#1,d1
	cmp.w	#16,d1
	blo.s	.dp
.full:	moveq	#0,d7
.tile:	move.w	(a0,d7.w*2),d0
	tst.b	LD_ALL(a4)
	bne.s	.draw
	cmp.w	(a1,d7.w*2),d0
	bne.s	.draw
	move.w	d0,d1
	rol.w	#4,d1
	and.w	#15,d1
	btst	d1,d5
	beq.s	.skip
.draw:	move.w	d0,(a1,d7.w*2)
	bsr.s	.one
.skip:	addq.w	#1,d7
	cmp.w	#1024,d7
	blo.s	.tile
	sf	LD_ALL(a4)
.out:	rts

; Per palette p of the layer at a4 (bit set in d0), for each output plane k,
; the list of pens whose register has bit k set (as offsets into the
; minterm table, pen x 4), ending with -1. On PF1 pen 0 is transparent and
; gets register 0; PF2 is opaque.
build_klists:
	lea	entry_reg,a0
	add.w	LD_ENTRIES(a4),a0
	move.l	LD_KLISTS(a4),a1
	moveq	#0,d7			; palette
.pal:	btst	d7,d0
	beq.s	.nextp
	move.w	d7,d1
	mulu.w	#KLIST,d1
	lea	(a1,d1.l),a2
	moveq	#0,d6			; plane k
.k:	moveq	#0,d5
	move.b	LD_PEN0(a4),d5		; first pen
.pen:	move.w	d7,d1
	lsl.w	#4,d1
	add.w	d5,d1
	move.b	(a0,d1.w),d2
	btst	d6,d2
	beq.s	.nopen
	move.b	d5,d1
	lsl.b	#2,d1
	move.b	d1,(a2)+
.nopen:	addq.w	#1,d5
	cmp.w	#16,d5
	blo.s	.pen
	st	(a2)+
	addq.w	#1,d6
	cmp.w	#8,d6
	blo.s	.k
.nextp:	addq.w	#1,d7
	cmp.w	#16,d7
	blo.s	.pal
	rts

; The converted tile for tilemap word d0 of the current layer (cur_layer),
; from the cache or converted now. Returns a0. Keeps d1-d2.
get_tile:
	move.l	cur_layer(pc),a4
	moveq	#0,d3
	move.w	LD_TILES(a4),d3
	subq.w	#1,d3
	and.w	d0,d3			; tile
	lsl.l	#4,d3
	move.w	d0,d4
	rol.w	#4,d4
	and.w	#15,d4
	or.w	d4,d3			; key: tile x 16 + palette
	move.l	LD_CACHE(a4),a5
	lea	(a5,d3.l*4),a5
	move.l	(a5),d3
	bne.s	.hit
	move.l	pool_next(pc),a0	; a new entry; when the pool is full,
	cmp.l	#tile_pool_end,a0	; forget them all and start again
	blo.s	.room
	lea	tile_cache,a0
	move.w	#(2048+1024)*16-1,d3
.flush:	clr.l	(a0)+
	dbf	d3,.flush
	lea	pf2_entry,a0		; (its pointers could be reused)
	move.w	#1024-1,d3
.flush2:
	clr.l	(a0)+
	dbf	d3,.flush2
	lea	tile_pool,a0
.room:	lea	ENTRY_BYTES(a0),a1
	move.l	a1,pool_next
	move.l	a0,(a5)
	movem.l	d1-d2/a0,-(sp)
	bsr	tile_convert
	movem.l	(sp)+,d1-d2/a0
	rts
.hit:	move.l	d3,a0
	rts

; Tile index d7 (row-major, 2x2 screens) -> d1 = column, d2 = row (0-31).
tile_pos:
	move.w	d7,d1
	and.w	#15,d1
	move.w	d7,d2
	lsr.w	#5,d2
	and.w	#16,d2
	or.w	d2,d1
	move.w	d7,d2
	lsr.w	#4,d2
	and.w	#31,d2
	rts

; Draw one PF2 tile into its clean layer (d0 = word, d7 = index), and note
; its colour if it is all one (pf2_flat). Display cells that show it at
; the current offset are composited again; cells composited at other
; offsets are redone anyway, and cells stamped with a flat colour are
; checked against the tiles under them every redraw.
pf2_tile:
	bsr.s	tile_pos
	bsr	get_tile
	move.w	d2,d3			; already there?
	lsl.w	#5,d3
	add.w	d1,d3
	lea	pf2_entry,a1
	cmp.l	(a1,d3.w*4),a0
	beq	.same
	move.l	a0,(a1,d3.w*4)
	addq.l	#1,r_count_pf2
	moveq	#0,d4			; flat? each plane's word the same on
	moveq	#8-1,d5			; every row, and 0 or $ffff
.fpl:	move.w	(a0,d5.w*2),d3
	beq.s	.f0
	cmp.w	#-1,d3
	bne.s	.notflat
	bset	d5,d4
.f0:	lea	(a0,d5.w*2),a1
	moveq	#16-1,d6
.frow:	cmp.w	(a1),d3
	bne.s	.notflat
	lea	16(a1),a1
	dbf	d6,.frow
	dbf	d5,.fpl
	bra.s	.flat
.notflat:
	moveq	#-1,d4
.flat:	move.w	d2,d3
	lsl.w	#5,d3
	add.w	d1,d3
	lea	pf2_flat,a1
	move.w	d4,(a1,d3.w*2)
	move.l	r_layer2(pc),a1
	move.w	d2,d3
	mulu.w	#16*L2_ROWB,d3
	add.l	d3,a1
	lea	(a1,d1.w*2),a1
	moveq	#16*8-1,d7
	cmp.w	#2,d1
	blo.s	.twice
.lay:	move.w	(a0)+,(a1)
	lea	L2_PLANEB(a1),a1
	dbf	d7,.lay
	bra.s	.stamps
.twice:	move.w	(a0),64(a1)		; columns 0-1 again after column 31
	move.w	(a0)+,(a1)
	lea	L2_PLANEB(a1),a1
	dbf	d7,.twice
.stamps:
	; PF1 map cells under the tile: x from 16 column - dx, maybe 2 x 2
	lea	stamps,a1
	move.w	d1,d0
	lsl.w	#4,d0
	sub.w	hole_dx(pc),d0
	and.w	#511,d0
	move.w	d0,d4			; d4 = PF1 x
	move.w	d2,d0
	lsl.w	#4,d0
	sub.w	hole_dy(pc),d0
	and.w	#511,d0			; d0 = PF1 y
	moveq	#2-1,d6			; rows
.srow:	move.w	d0,d5
	lsr.w	#4,d5
	mulu.w	#STAMP_COLS*4,d5
	lea	(a1,d5.l),a2
	move.w	d4,d5
	moveq	#2-1,d7			; columns
.scol:	move.w	d5,d3
	lsr.w	#4,d3
	clr.l	(a2,d3.w*4)
	cmp.w	#STAMP_COLS-32,d3
	bhs.s	.snocopy
	clr.l	32*4(a2,d3.w*4)
.snocopy:
	add.w	#16,d5
	and.w	#511,d5
	dbf	d7,.scol
	add.w	#16,d0
	and.w	#511,d0
	dbf	d6,.srow
.same:	lea	CUSTOM,a5
	rts

; Draw one PF1 tile: into the clean layer and mask (fast RAM), and the
; display buffer (twice if it is in the copied left 256 pixels, and again
; below if it is in the copied top row). d0 = word, d7 = tile index.
pf1_tile:
	addq.l	#1,r_count_pf1
	bsr	tile_pos
	bsr	get_tile
	move.w	d2,d3			; its display cells need compositing again
	mulu.w	#STAMP_COLS*4,d3
	lea	stamps,a1
	add.l	d3,a1
	clr.l	(a1,d1.w*4)
	clr.l	32*4(a1,d1.w*4)		; (the copy, if there is one)
	; a0 = 16 rows x 8 planes, then 16 mask words
	move.l	r_layer1(pc),a1		; clean layer
	move.w	d2,d3
	mulu.w	#16*L_ROWB,d3
	add.l	d3,a1
	lea	(a1,d1.w*2),a1
	move.l	a0,a2
	moveq	#16*8-1,d7
.lay:	move.w	(a2)+,(a1)
	lea	L_PLANEB(a1),a1
	dbf	d7,.lay
	move.l	r_mask1(pc),a1		; mask
	move.w	d2,d3
	mulu.w	#16*L_PLANEB,d3
	add.l	d3,a1
	lea	(a1,d1.w*2),a1
	moveq	#16-1,d7
	moveq	#-1,d4			; d4: all opaque
.msk:	move.w	(a2),(a1)
	and.w	(a2)+,d4
	lea	L_PLANEB(a1),a1
	dbf	d7,.msk
	move.w	d2,d3
	lsl.w	#5,d3
	add.w	d1,d3
	lea	opaque,a1
	cmp.w	#-1,d4
	seq	(a1,d3.w)

	lea	dirty,a1		; the screen needs these cells again
	move.w	d2,d3
	mulu.w	#2*STAMP_COLS,d3
	add.l	d3,a1
	bsr	.mark
	tst.w	d2
	bne.s	.marked
	lea	dirty+2*32*STAMP_COLS,a1
	bsr	.mark
.marked:
	move.l	r_display(pc),a1	; background buffer
	move.w	d2,d3
	mulu.w	#16*R_ROWB,d3
	add.l	d3,a1
	lea	R_MARGIN(a1,d1.w*2),a1
	bsr.s	.disp
	tst.w	d2
	bne.s	.done
	add.l	#512*R_ROWB,a1		; tile row 0 again as rows 512-527
	bsr.s	.disp
.done:	lea	CUSTOM,a5
	rts
.mark:	move.w	#-1,(a1,d1.w*2)
	cmp.w	#COPY_COLS,d1
	bhs.s	.mk
	move.w	#-1,64(a1,d1.w*2)
.mk:	rts
.disp:	move.l	a0,a2
	move.l	a1,a3
	moveq	#16*8-1,d7
	cmp.w	#COPY_COLS,d1
	blo.s	.twice
.copy:	move.w	(a2)+,(a3)
	lea	R_PLANEB(a3),a3
	dbf	d7,.copy
	rts
.twice:	move.w	(a2)+,d0
	move.w	d0,(a3)
	move.w	d0,64(a3)		; the copy, 512 pixels right
	lea	R_PLANEB(a3),a3
	dbf	d7,.twice
	rts

; Convert a tile to 8 planes of register numbers: a0 = cache entry,
; d0 = tilemap word. Two rows at a time, as longs (row r high, r + 1 low):
; minterm v = the pixels with pen v, from the 4 source planes; output plane
; k = OR of the minterms of the pens whose register has bit k set. Only the
; pens with pixels in the two rows are taken, each into just the planes its
; register sets (shifted out a bit at a time: bfffo was slower).
PLANEOR	macro				; register bit \1 set: pixels d1 into
	lsr.b	#1,d2			; plane \1 (tc_acc holds 7 first); none
	bcc.s	.po\@			; left: done
	or.l	d1,(7-\1)*4(a3)
	tst.b	d2
.po\@:	beq.s	.pnext
	endm

MINTERMS	macro			; ab in d3 -> minterms ab & cd0..cd3
	move.l	d3,a3
	and.l	d6,d3
	move.l	d3,0*16(a6)
	move.l	a3,d3
	and.l	d7,d3
	move.l	d3,1*16(a6)
	move.l	a3,d3
	and.l	d2,d3
	move.l	d3,2*16(a6)
	move.l	a3,d3
	and.l	d5,d3
	move.l	d3,3*16(a6)
	endm

tile_convert:
	move.l	cur_layer(pc),a4
	moveq	#0,d3
	move.w	LD_TILES(a4),d3
	subq.w	#1,d3
	and.w	d0,d3
	mulu.w	#TILE_BYTES,d3
	move.l	LD_SRC(a4),a2
	move.l	(a2),a2
	add.l	d3,a2			; a2 = source
; ... from source tile a2 (16 rows of 4 plane words).
tile_convert_src:
	move.l	cur_layer(pc),a4
	move.w	d0,d3
	rol.w	#4,d3
	and.w	#15,d3
	lsl.w	#4,d3
	add.w	LD_ENTRIES(a4),d3
	moveq	#0,d7
	move.b	LD_PEN0(a4),d7
	move.w	d7,tc_pen0
	lea	entry_reg,a4
	add.w	d3,a4			; a4 = this palette's registers, by pen
	lea	16*8*2(a0),a1		; a1 = mask
	lea	minterms,a6
	moveq	#8-1,d4			; row pairs
.pair:	move.w	(a2),d0			; planes 0-3 of rows r, r+1 as longs
	swap	d0
	move.w	8(a2),d0
	move.w	2(a2),d1
	swap	d1
	move.w	10(a2),d1
	move.w	4(a2),d2
	swap	d2
	move.w	12(a2),d2
	move.w	6(a2),d3
	swap	d3
	move.w	14(a2),d3
	lea	16(a2),a2
	tst.w	tc_pen0			; pen 0 transparent and all the pixels
	beq.s	.mint			; pen 0: nothing but a clear mask
	move.l	d0,d5
	or.l	d1,d5
	or.l	d2,d5
	or.l	d3,d5
	bne.s	.mint
	moveq	#8-1,d6
.clear:	move.w	d5,16(a0)
	move.w	d5,(a0)+
	dbf	d6,.clear
	lea	16(a0),a0
	move.l	d5,(a1)+
	dbf	d4,.pair
	rts
.mint:	bsr	minterms_of
	lea	tc_acc,a3		; the planes, 7 first, cleared
	moveq	#0,d0
	move.l	d0,(a3)+
	move.l	d0,(a3)+
	move.l	d0,(a3)+
	move.l	d0,(a3)+
	move.l	d0,(a3)+
	move.l	d0,(a3)+
	move.l	d0,(a3)+
	move.l	d0,(a3)+
	lea	tc_acc,a3
	move.w	tc_pen0(pc),d6
	lea	(a6,d6.w*4),a5
.pen:	move.l	(a5)+,d1		; the pen's pixels, if any, into the
	beq.s	.pnext			; planes its register has set
	move.b	(a4,d6.w),d2
	beq.s	.pnext
	PLANEOR	0
	PLANEOR	1
	PLANEOR	2
	PLANEOR	3
	PLANEOR	4
	PLANEOR	5
	PLANEOR	6
	or.l	d1,(a3)			; (bit 7, the one left)
.pnext:	addq.w	#1,d6
	cmp.w	#16,d6
	blo.s	.pen
	lea	tc_acc+8*4,a3
	moveq	#8-1,d6
.put:	move.l	-(a3),d0		; plane 0 first
	move.w	d0,16(a0)		; row r + 1
	swap	d0
	move.w	d0,(a0)+		; row r
	dbf	d6,.put
	lea	16(a0),a0
	move.l	(a6),d0			; mask = not transparent
	not.l	d0
	move.w	d0,2(a1)
	swap	d0
	move.w	d0,(a1)
	addq.l	#4,a1
	dbf	d4,.pair
	rts

tc_pen0:	dc.w	0
tc_acc:		ds.l	8		; planes 7 .. 0 of a row pair

; The 16 minterms of 32 pixels: d0-d3 = source planes 0-3 (a long each)
; -> minterms (a6): pen v at v x 4, the pixels with that pen. Uses d2-d3,
; d5-d7, a3.
minterms_of:
	move.l	d2,d5
	and.l	d3,d5			; cd3 = c & d
	move.l	d2,d6
	or.l	d3,d6
	not.l	d6			; cd0 = ~c & ~d
	move.l	d3,d7
	not.l	d7
	and.l	d2,d7			; cd1 = c & ~d
	not.l	d2
	and.l	d3,d2			; cd2 = ~c & d
	move.l	d0,d3
	or.l	d1,d3
	not.l	d3			; ab0 = ~a & ~b
	MINTERMS
	addq.l	#4,a6
	move.l	d1,d3
	not.l	d3
	and.l	d0,d3			; ab1 = a & ~b
	MINTERMS
	addq.l	#4,a6
	move.l	d0,d3
	not.l	d3
	and.l	d1,d3			; ab2 = ~a & b
	MINTERMS
	addq.l	#4,a6
	move.l	d0,d3
	and.l	d1,d3			; ab3 = a & b
	MINTERMS
	lea	-12(a6),a6
	rts

; --- holes -------------------------------------------------------------------

; Composite PF2 into PF1's holes in the window: every display cell the
; copper shows whose PF1 tile has transparent pixels and whose stamp isn't
; the current parallax offset (PF2 scroll - PF1 scroll) + 1. Cells are done
; a cell row at a time, as runs of neighbours, line by line, writing long
; words (two cells) where the run allows: the chip RAM writes are the cost.
; The parallax offset this redraw: hole_dx, hole_dy, hole_key.
hole_offset:
	move.w	scr_pf2x(pc),d0
	sub.w	scr_pf1x(pc),d0
	and.w	#511,d0
	move.w	d0,hole_dx
	move.w	scr_pf2y(pc),d1
	sub.w	scr_pf1y(pc),d1
	and.w	#511,d1
	move.w	d1,hole_dy
	moveq	#0,d2
	move.w	d1,d2
	lsl.l	#8,d2
	add.l	d2,d2
	or.w	d0,d2
	addq.l	#1,d2
	move.l	d2,hole_key
	rts

render_holes:
	move.l	r_bac06(pc),a0
	cmp.w	#1,BAC06_PF1+6(a0)	; both maps 2x2 screens, as drawn
	bne	.out
	cmp.w	#1,BAC06_PF2+6(a0)
	bne	.out
	tst.b	holes_all
	beq.s	.window
	addq.l	#1,r_count_clears
	sf	holes_all
	lea	stamps,a1
	move.w	#STAMP_COLS*32-1,d0
.clr:	clr.l	(a1)+
	dbf	d0,.clr
.window:
	move.w	scr_pf1x(pc),d6
	and.w	#511,d6
	move.w	d6,d5
	lsr.w	#4,d5			; d5 = first display column
	add.w	#255,d6
	lsr.w	#4,d6			; d6 = last
	move.w	scr_pf1y(pc),d7
	addq.w	#8,d7
	and.w	#511,d7
	move.w	d7,d4
	and.w	#15,d4
	add.w	#239,d4
	lsr.w	#4,d4			; d4 = cell rows - 1
	lsr.w	#4,d7			; d7 = first cell row
.row:	; runs of cells to do in cell row d7: (first column, count) words
	move.w	d7,d0
	lsl.w	#5,d0
	lea	opaque,a2
	add.w	d0,a2			; this cell row's opacity flags
	lea	stamps,a1
	move.w	d7,d1
	mulu.w	#STAMP_COLS*4,d1
	add.l	d1,a1
	lea	runs,a3
	moveq	#0,d2			; d2 = length of the run so far
	move.w	d5,d3
.col:	move.w	d3,d0
	and.w	#31,d0
	tst.b	(a2,d0.w)
	bne.s	.end
	bsr	cell_key
	cmp.l	(a1,d3.w*4),d0
	beq.s	.end
	move.l	d0,(a1,d3.w*4)
	addq.l	#1,r_count_cells
	move.w	d7,d0			; the screen needs it again
	mulu.w	#2*STAMP_COLS,d0
	lea	dirty,a4
	add.l	d0,a4
	move.w	#-1,(a4,d3.w*2)
	tst.w	d7
	bne.s	.nd
	lea	dirty+2*32*STAMP_COLS,a4
	move.w	#-1,(a4,d3.w*2)
.nd:	tst.w	d2
	bne.s	.more
	move.w	d3,(a3)			; a run starts
.more:	addq.w	#1,d2
	bra.s	.ncol
.end:	tst.w	d2
	beq.s	.ncol
	move.w	d2,2(a3)
	addq.l	#4,a3
	moveq	#0,d2
.ncol:	addq.w	#1,d3
	cmp.w	d6,d3
	bls.s	.col
	tst.w	d2
	beq.s	.runs
	move.w	d2,2(a3)
	addq.l	#4,a3
.runs:	move.w	#-1,(a3)
	cmp.w	#-1,runs
	beq.s	.nrow
	movem.l	d4-d7,-(sp)
	move.w	d7,d0
	lsl.w	#4,d0			; display row = map y
	bsr	hole_runs
	tst.w	d7
	bne.s	.rdone
	move.w	#512,d0			; map row 0 again in the copied rows
	bsr	hole_runs
.rdone:	movem.l	(sp)+,d4-d7
.nrow:	addq.w	#1,d7
	and.w	#31,d7
	dbf	d4,.row
.out:	rts

hole_dx:	dc.w	0
hole_dy:	dc.w	0
hole_key:	dc.l	0

; The stamp a hole cell needs (d3 = display column, d7 = cell row) -> d0.
; If the PF2 pixels it shows are all one colour (the 1, 2 or 4 PF2 tiles
; under it flat and the same), $80000000 + that register: the composite
; is the same at any offset. Otherwise the offset key. Uses d1, a4.
cell_key:
	movem.l	d2-d4,-(sp)
	move.w	d3,d0
	and.w	#31,d0
	lsl.w	#4,d0
	add.w	hole_dx(pc),d0
	and.w	#511,d0			; PF2 x
	move.w	d7,d1
	lsl.w	#4,d1
	add.w	hole_dy(pc),d1
	and.w	#511,d1			; PF2 y
	lea	pf2_flat,a4
	move.w	d1,d2
	lsr.w	#4,d2
	lsl.w	#5,d2			; tile row x 32
	move.w	d0,d3
	lsr.w	#4,d3			; tile column
	move.w	d2,d4
	add.w	d3,d4
	move.w	(a4,d4.w*2),d4		; its colour, or -1
	bmi.s	.offset
	and.w	#15,d0
	beq.s	.below
	addq.w	#1,d3			; the tile to the right
	and.w	#31,d3
	move.w	d2,d0
	add.w	d3,d0
	cmp.w	(a4,d0.w*2),d4
	bne.s	.offset
	subq.w	#1,d3			; (and below it, if needed)
	moveq	#1,d0
	bra.s	.b
.below:	moveq	#0,d0
.b:	and.w	#15,d1
	beq.s	.flat
	add.w	#32,d2
	and.w	#31*32,d2
	add.w	d2,d3
	cmp.w	(a4,d3.w*2),d4
	bne.s	.offset
	tst.w	d0
	beq.s	.flat
	sub.w	d2,d3
	addq.w	#1,d3
	and.w	#31,d3
	add.w	d2,d3
	cmp.w	(a4,d3.w*2),d4
	bne.s	.offset
.flat:	moveq	#0,d0
	move.w	d4,d0
	bset	#31,d0
	movem.l	(sp)+,d2-d4
	rts
.offset:
	move.l	hole_key(pc),d0
	movem.l	(sp)+,d2-d4
	rts

; Composite the runs (in runs) of cell row d7, 16 lines, written from
; display row d0. All PF2 reads are at the same bit offset, dx & 15.
hole_runs:
	move.l	d7,-(sp)
	moveq	#15,d5
	and.w	hole_dx(pc),d5		; d5 = shift
	moveq	#16,d6
	sub.w	d5,d6			; d6 = 16 - shift
	move.l	r_display(pc),a3
	mulu.w	#R_ROWB,d0
	add.l	d0,a3
	addq.l	#R_MARGIN,a3
	move.l	a3,hr_disp		; display row
	move.w	d7,d0
	lsl.w	#4,d0			; map y
	move.w	d0,d1
	mulu.w	#L_ROWB,d1
	add.l	r_layer1(pc),d1
	move.l	d1,hr_pf1		; PF1 row
	move.w	d0,d1
	mulu.w	#L_PLANEB,d1
	add.l	r_mask1(pc),d1
	move.l	d1,hr_mask		; mask row
	add.w	hole_dy(pc),d0
	and.w	#511,d0
	move.w	d0,hr_y2		; PF2 row
	move.w	#16-1,hr_lines
.line:	move.w	hr_y2(pc),d0
	mulu.w	#L2_ROWB,d0
	add.l	r_layer2(pc),d0
	move.l	d0,a4			; a4 = PF2 row, a5 = where it wraps
	lea	64(a4),a5
	lea	runs,a6
.run:	move.w	(a6)+,d3		; first display column
	bmi	.nline
	move.w	(a6)+,d7		; cells
	move.w	d3,d0			; PF2 word for the column
	and.w	#31,d0
	lsl.w	#4,d0
	add.w	hole_dx(pc),d0
	and.w	#511,d0
	lsr.w	#4,d0
	lea	(a4,d0.w*2),a0
	move.w	d3,d0
	and.w	#31,d0
	move.l	hr_pf1(pc),a1
	lea	(a1,d0.w*2),a1
	move.l	hr_mask(pc),a2
	lea	(a2,d0.w*2),a2
	move.l	hr_disp(pc),a3
	lea	(a3,d3.w*2),a3
	btst	#0,d3			; odd column first: one word
	beq.s	.pairs
	bsr	.word
	subq.w	#1,d7
	beq.s	.run
	addq.w	#1,d3
	move.w	d3,d0			; the next column may be map column 0
	and.w	#31,d0
	bne.s	.pairs
	move.l	hr_pf1(pc),a1
	move.l	hr_mask(pc),a2
.pairs:	cmp.w	#2,d7
	blo.s	.last
	bsr	.long
	subq.w	#2,d7
	beq.s	.run
	addq.w	#2,d3
	move.w	d3,d0
	and.w	#31,d0
	bne.s	.pairs
	move.l	hr_pf1(pc),a1		; past map column 31: back to 0
	move.l	hr_mask(pc),a2
	bra.s	.pairs
.last:	bsr	.word
	bra.s	.run
.nline:	move.l	#R_ROWB,d0
	add.l	d0,hr_disp
	move.l	#L_ROWB,d0
	add.l	d0,hr_pf1
	moveq	#L_PLANEB,d0
	add.l	d0,hr_mask
	move.w	hr_y2(pc),d0
	addq.w	#1,d0
	and.w	#511,d0
	move.w	d0,hr_y2
	subq.w	#1,hr_lines
	bpl	.line
	move.l	(sp)+,d7
	rts

; One cell, one line: a0 PF2 word, a1 PF1, a2 mask, a3 display; advances.
WCLR	macro				; plane \1, no PF1 pixels
	move.l	\1*L2_PLANEB(a0),d0
	lsl.l	d5,d0
	swap	d0
	move.w	d0,\1*R_PLANEB(a3)
	endm
WMIX	macro				; plane \1, mask d1 / not mask d2
	move.l	\1*L2_PLANEB(a0),d0
	lsl.l	d5,d0
	swap	d0
	and.w	d2,d0
	move.w	\1*L_PLANEB(a1),d3
	and.w	d1,d3
	or.w	d3,d0
	move.w	d0,\1*R_PLANEB(a3)
	endm
.word:	move.w	(a2)+,d1
	cmp.w	#-1,d1
	beq	.wskip
	move.l	d3,-(sp)
	tst.w	d1
	bne	.wmix
	WCLR	0
	WCLR	1
	WCLR	2
	WCLR	3
	WCLR	4
	WCLR	5
	WCLR	6
	WCLR	7
	bra	.wdone
.wmix:	move.w	d1,d2
	not.w	d2
	WMIX	0
	WMIX	1
	WMIX	2
	WMIX	3
	WMIX	4
	WMIX	5
	WMIX	6
	WMIX	7
.wdone:	move.l	(sp)+,d3
.wskip:	addq.l	#2,a1
	addq.l	#2,a3
	addq.l	#2,a0
	cmp.l	a5,a0
	blo.s	.wok
	lea	-64(a0),a0
.wok:	rts

; Two cells, one line, as long words.
LCLR	macro				; plane \1: 32 PF2 pixels from bit d5
	move.l	\1*L2_PLANEB(a0),d0
	lsl.l	d5,d0
	move.w	\1*L2_PLANEB+4(a0),d3
	lsr.w	d6,d3
	or.w	d3,d0
	move.l	d0,\1*R_PLANEB(a3)
	endm
LMIX	macro
	move.l	\1*L2_PLANEB(a0),d0
	lsl.l	d5,d0
	move.w	\1*L2_PLANEB+4(a0),d3
	lsr.w	d6,d3
	or.w	d3,d0
	and.l	d2,d0
	move.l	\1*L_PLANEB(a1),d3
	and.l	d1,d3
	or.l	d3,d0
	move.l	d0,\1*R_PLANEB(a3)
	endm
.long:	move.l	(a2)+,d1
	cmp.l	#-1,d1
	beq	.lskip
	move.l	d3,-(sp)
	tst.l	d1
	bne	.lmix
	LCLR	0
	LCLR	1
	LCLR	2
	LCLR	3
	LCLR	4
	LCLR	5
	LCLR	6
	LCLR	7
	bra	.ldone
.lmix:	move.l	d1,d2
	not.l	d2
	LMIX	0
	LMIX	1
	LMIX	2
	LMIX	3
	LMIX	4
	LMIX	5
	LMIX	6
	LMIX	7
.ldone:	move.l	(sp)+,d3
.lskip:	addq.l	#4,a1
	addq.l	#4,a3
	addq.l	#4,a0
	cmp.l	a5,a0
	blo.s	.lok
	lea	-64(a0),a0
.lok:	rts

hr_disp:	dc.l	0
hr_pf1:		dc.l	0
hr_mask:	dc.l	0
hr_y2:		dc.w	0
hr_lines:	dc.w	0

; --- screen: background cells and sprites --------------------------------------

; The cells this redraw's screen needs from the background: those that
; changed there since the screen was last drawn (both screens collect the
; background's changes), and those its sprites covered then. Each cell has
; a word: bit 15 - r set if its row r is needed.
screen_cells:
	lea	dirty,a0
	lea	need0,a1
	lea	need0+2*NCELLS,a2
	move.l	r_mark(pc),a3
	move.l	r_need(pc),a4
	move.w	#NCELLS/2-1,d0
.m:	move.l	(a0)+,d1		; (mostly nothing: skip the writes)
	beq.s	.nod
	clr.l	-4(a0)
	or.l	d1,(a1)
	or.l	d1,(a2)
.nod:	addq.l	#4,a1
	addq.l	#4,a2
	move.l	(a3)+,d1
	beq.s	.nom
	clr.l	-4(a3)
	or.l	d1,(a4)
.nom:	addq.l	#4,a4
	dbf	d0,.m
	rts

; Queue a copy of every cell the screen needs from the background: per
; cell row, one blit per run of cells, over the rows any of them needs
; (from the first to the last).
copy_dirty:
	lea	CUSTOM,a5
	move.l	r_need(pc),a1
	moveq	#0,d7			; cell row
.row:	moveq	#0,d6			; column
.col:	tst.w	(a1,d6.w*2)
	beq	.nc
	move.w	d6,d5			; a run from d5
	moveq	#0,d4			; d4: the rows it needs
.ext:	or.w	(a1,d6.w*2),d4
	clr.w	(a1,d6.w*2)
	addq.w	#1,d6
	cmp.w	#STAMP_COLS,d6
	bhs.s	.blit
	tst.w	(a1,d6.w*2)
	bne.s	.ext
.blit:	bfffo	d4{16:16},d1		; first row (bit 15 is row 0)
	sub.w	#16,d1
	move.w	d4,d0
	neg.w	d0
	and.w	d4,d0			; the last row's bit alone
	bfffo	d0{16:16},d4
	sub.w	#16,d4
	sub.w	d1,d4
	addq.w	#1,d4			; d4 = rows
	move.w	d7,d0
	lsl.w	#4,d0
	add.w	d1,d0
	mulu.w	#R_ROWB,d0
	moveq	#0,d1
	move.w	d5,d1
	add.l	d1,d1
	add.l	d1,d0
	addq.l	#R_MARGIN,d0
	move.w	d6,d2
	sub.w	d5,d2			; cells (words)
	ext.l	d2
	add.l	d2,r_count_copy
	move.w	#R_PLANEB,d3
	sub.w	d2,d3
	sub.w	d2,d3			; modulo
	bsr	bq_entry
	clr.w	(a0)+			; BQ_BLIT
	lsl.w	#8,d4			; 8 plane rows a line, << 6
	add.w	d4,d4
	or.w	d4,d2
	move.w	d2,(a0)+		; BLTSIZE
	move.l	#$09f00000,(a0)+	; A -> D
	moveq	#-1,d4
	move.l	d4,(a0)+
	clr.l	(a0)+			; C
	clr.l	(a0)+			; B
	move.l	r_display(pc),d4
	add.l	d0,d4
	move.l	d4,(a0)+		; A
	move.l	r_screen(pc),d4
	add.l	d0,d4
	move.l	d4,(a0)+		; D
	clr.l	(a0)+			; C, B modulos
	move.w	d3,(a0)+		; A
	move.w	d3,(a0)+		; D
	move.w	#BC_COPY,(a0)
	bsr	bq_push
	cmp.w	#STAMP_COLS,d6
	blo	.col
	bra.s	.nrow
.nc:	addq.w	#1,d6
	cmp.w	#STAMP_COLS,d6
	blo	.col
.nrow:	lea	2*STAMP_COLS(a1),a1
	addq.w	#1,d7
	cmp.w	#CELL_ROWS,d7
	blo	.row
	rts

; Draw the sprites from the list the game last committed (spr_dma, copied
; when the arcade would have started its sprite DMA), in list order: later
; entries on top, which is what the arcade's chip does by drawing the list
; backwards and never overwriting a pixel. The flash bit shows a sprite on
; every other redraw.
render_sprites:
	lea	CUSTOM,a5
	lea	spr_desc(pc),a4
	move.l	a4,cur_layer
	move.w	pal_dirty+2(pc),d0
	tst.b	spr_all
	beq.s	.pal
	moveq	#-1,d0
	sf	spr_all
.pal:	tst.w	d0
	beq.s	.go
	clr.w	pal_dirty+2
	bsr	build_klists
	bsr	spr_flush
.go:	addq.w	#1,spr_frame
	move.l	spr_started(pc),spr_recent	; slots blitted since then are
	move.l	bq_put(pc),spr_started		; on screen: keep them
	move.w	scr_pf1x(pc),d0
	and.w	#511,d0
	add.w	#R_MARGIN*8,d0
	move.w	d0,spr_x0		; buffer pixel of arcade column 0
	move.w	scr_pf1y(pc),d0
	and.w	#511,d0
	move.w	d0,spr_y0		; map row of arcade line 0
	lea	spr_dma,a6
	moveq	#0,d7			; word offset in the list
.entry:	cmp.w	#$400,d7
	bhs	.done
	move.w	(a6,d7.w*2),d0
	bmi.s	.vis
	addq.w	#4,d7
	bra.s	.entry
.vis:	move.w	4(a6,d7.w*2),d2
	move.w	d2,d1
	rol.w	#4,d1
	and.w	#15,d1
	move.w	d1,spr_pal
	moveq	#0,d1			; flips: bit 0 x, bit 1 y
	btst	#13,d0
	beq.s	.nfx
	bset	#0,d1
.nfx:	btst	#14,d0
	beq.s	.nfy
	bset	#1,d1
.nfy:	move.w	d1,spr_flip
	st	spr_show
	btst	#11,d2			; flash: odd redraws only
	beq.s	.shown
	btst	#0,spr_frame+1
	sne	spr_show
.shown:	move.w	d0,d1
	rol.w	#5,d1
	and.w	#3,d1
	moveq	#1,d3
	lsl.w	d1,d3
	move.w	d3,spr_h		; cells tall
	move.w	d0,d1
	lsr.w	#8,d1
	lsr.w	#1,d1
	and.w	#3,d1
	moveq	#1,d3
	lsl.w	d1,d3
	move.w	d3,spr_w		; cells wide
	move.w	d2,d1			; x = 240 - (9-bit signed X)
	and.w	#$1ff,d1
	cmp.w	#256,d1
	blo.s	.x
	sub.w	#512,d1
.x:	neg.w	d1
	add.w	#240,d1
	move.w	d1,spr_sx
	move.w	d0,d1			; y the same
	and.w	#$1ff,d1
	cmp.w	#256,d1
	blo.s	.y
	sub.w	#512,d1
.y:	neg.w	d1
	add.w	#240,d1
	move.w	d1,spr_sy
	clr.w	spr_xi
.column:
	cmp.w	#$400,d7
	bhs	.done
	move.w	2(a6,d7.w*2),d0		; code of the column's first cell
	and.w	#$1fff,d0
	move.w	spr_h(pc),d1
	subq.w	#1,d1
	not.w	d1
	and.w	d1,d0
	moveq	#1,d6			; d6 = code step per cell up
	btst	#1,spr_flip+1
	bne.s	.fy
	add.w	spr_h(pc),d0
	subq.w	#1,d0
	moveq	#-1,d6
.fy:	tst.b	spr_show
	beq.s	.ncol
	movem.l	d7/a6,-(sp)
	bsr	spr_column
	movem.l	(sp)+,d7/a6
.ncol:	addq.w	#4,d7
	addq.w	#1,spr_xi
	move.w	spr_xi(pc),d0
	cmp.w	spr_w(pc),d0
	blo	.column
	bra	.entry
.done:	rts

spr_frame:	dc.w	0
spr_x0:		dc.w	0
spr_y0:		dc.w	0
spr_pal:	dc.w	0
spr_flip:	dc.w	0
spr_h:		dc.w	0
spr_w:		dc.w	0
spr_sx:		dc.w	0
spr_sy:		dc.w	0
spr_xi:		dc.w	0
spr_show:	dc.b	0
spr_all:	dc.b	0
	even

; A column of the sprite: d0 = code of its first cell (at spr_sy, cells
; going up), d6 = code step a cell up. Taken top down, so cells converted
; together get slots in order: neighbours in consecutive slots are one
; image, and are cut with one blit (up to SPR_RUN cells).
spr_column:
	move.w	spr_xi(pc),d1
	lsl.w	#4,d1
	neg.w	d1
	add.w	spr_sx(pc),d1		; d1 = x of the column
	cmp.w	#-16,d1			; on screen?
	ble	.out
	cmp.w	#256,d1
	bge	.out
	move.w	d1,run_x
	move.w	spr_h(pc),d7
	subq.w	#1,d7			; d7 = cells - 1
	move.w	d7,d2
	muls.w	d6,d2
	add.w	d2,d0			; the top cell's code,
	move.w	d7,d2
	lsl.w	#4,d2
	neg.w	d2
	add.w	spr_sy(pc),d2		; its y
	clr.w	run_n
.cell:	movem.l	d0/d2/d6-d7,-(sp)
	move.w	d2,run_cy
	bsr	spr_get			; a0 = the converted cell
	moveq	#0,d4
	move.b	spr_rows+1(pc),d4	; rows with pixels
	beq	.empty
	tst.w	run_n			; a neighbour of the run, in the
	beq	.new			; next slot?
	move.w	run_last(pc),d1
	addq.w	#1,d1
	cmp.w	spr_cur(pc),d1
	bne.s	.flush
	cmp.w	#SPR_RUN,run_n
	bhs.s	.flush
	move.w	d1,run_last		; yes: it joins
	move.w	run_n(pc),d1
	lsl.w	#4,d1
	moveq	#0,d5
	move.b	spr_rows(pc),d5
	add.w	d5,d1
	add.w	d4,d1
	move.w	d1,run_end		; its last row with pixels + 1
	move.b	spr_cols(pc),d1		; columns: the least first, the
	cmp.b	run_cols(pc),d1		; most last
	bls.s	.c1
	move.b	run_cols(pc),d1
.c1:	move.b	spr_cols+1(pc),d5
	cmp.b	run_cols+1(pc),d5
	bhs.s	.c2
	move.b	run_cols+1(pc),d5
.c2:	move.b	d1,run_cols
	move.b	d5,run_cols+1
	addq.w	#1,run_n
	bra.s	.next
.flush:	movem.l	d4/a0,-(sp)		; (the run's blit needs spr_cur and
	move.w	spr_cur(pc),-(sp)	; spr_cols: keep this cell's)
	move.w	spr_cols(pc),-(sp)
	move.w	spr_rows(pc),-(sp)
	bsr	spr_run
	move.w	(sp)+,spr_rows
	move.w	(sp)+,spr_cols
	move.w	(sp)+,spr_cur
	movem.l	(sp)+,d4/a0
.new:	move.w	spr_cur(pc),run_first	; a run from this cell
	move.w	spr_cur(pc),run_last
	move.l	a0,run_img
	move.w	run_cy(pc),run_y
	moveq	#0,d5
	move.b	spr_rows(pc),d5
	move.w	d5,run_top
	add.w	d4,d5
	move.w	d5,run_end
	move.w	spr_cols(pc),run_cols
	move.w	#1,run_n
	bra.s	.next
.empty:	bsr.s	spr_run			; (an empty cell ends the run)
	clr.w	run_n
.next:	movem.l	(sp)+,d0/d2/d6-d7
	sub.w	d6,d0			; the next cell down
	add.w	#16,d2
	dbf	d7,.cell
	bsr.s	spr_run
.out:	rts

run_x:		dc.w	0		; the column's x
run_cy:		dc.w	0		; the cell's y
run_n:		dc.w	0		; cells in the run (0: none)
run_first:	dc.w	0		; its slots
run_last:	dc.w	0
run_img:	dc.l	0		; its first cell's image
run_y:		dc.w	0		; its first cell's y
run_top:	dc.w	0		; its rows with pixels, from the first
run_end:	dc.w	0		; cell's top: first, last + 1
run_cols:	dc.w	0		; first << 8 + last column with pixels

; Cut the run (if any) into the screen.
spr_run:
	tst.w	run_n
	bne.s	.go
	rts
.go:	move.w	run_first(pc),spr_cur
	move.w	run_last(pc),d0
	sub.w	run_first(pc),d0
	addq.w	#1,d0
	move.w	d0,spr_curn
	move.w	run_cols(pc),spr_cols
	move.l	run_img(pc),a0
	move.w	run_x(pc),d1
	move.w	run_y(pc),d2
	move.w	run_top(pc),d4		; rows run_top .. run_end - 1
	move.w	run_end(pc),d5
	clr.w	run_n
	; (on into spr_cell)

; Cut rows d4 .. d5 - 1 of image a0 (a cell, or a run of them) at d1 = x
; (arcade column), d2 = y (arcade line) of its top: only the visible lines.
spr_cell:
	add.w	d2,d4			; the visible lines: y0 .. y1 - 1
	add.w	d2,d5
	cmp.w	#VIS_TOP,d4
	bge.s	.t
	moveq	#VIS_TOP,d4
.t:	cmp.w	#VIS_BOTTOM,d5
	ble.s	.b
	move.w	#VIS_BOTTOM,d5
.b:	sub.w	d4,d5			; d5 = lines
	ble	.out
	move.w	d4,d3
	sub.w	d2,d3			; d3 = first source row
	add.w	spr_y0(pc),d4
	and.w	#511,d4			; d4 = map row
	add.w	spr_x0(pc),d1		; buffer pixel
	move.w	d1,d6
	lsr.w	#4,d6			; d6 = word
	and.w	#15,d1			; d1 = shift
	move.w	#512,d2			; split where the map wraps
	sub.w	d4,d2
	cmp.w	d5,d2
	bge.s	.one
	move.w	d5,d7
	sub.w	d2,d7			; lines after the wrap
	move.w	d2,d5
	bsr.s	.part
	add.w	d5,d3
	moveq	#0,d4
	move.w	d7,d5
.one:
.part:	bsr	spr_blit		; rows d4.., source row d3, d5 lines
	cmp.w	#16,d4			; rows 0-15 again as 512-527
	bhs.s	.out
	movem.l	d4-d5,-(sp)
	move.w	#16,d2
	sub.w	d4,d2
	cmp.w	d2,d5
	ble.s	.c
	move.w	d2,d5
.c:	add.w	#512,d4
	bsr	spr_blit
	movem.l	(sp)+,d4-d5
.out:	rts

; Cut a cell into the screen: a0 = cell, d1 = shift, d6 = buffer word,
; d4 = first map row (512+ for the copied rows), d3 = first source row,
; d5 = lines. Two words wide, or one if the cell's pixels all land in one
; (most narrow cells: bullets, edges). Shifted right, the bits a word
; takes from the one before come from the previous plane row: in the
; first word they are columns the cell has no pixels in; for the second,
; the blit runs backwards (descending), shifting left by 16 - shift, and
; the masks clear the columns that would come in. Marks the cells it
; covers for the next redraw's restore.
spr_blit:
	movem.l	d0-d7/a0-a1,-(sp)
	addq.l	#1,r_count_spr
	move.l	a0,a1			; a1 = cell, a0 = queue entry
	bsr	bq_entry
	clr.w	(a0)			; BQ_BLIT
	moveq	#0,d0
	move.b	spr_cols+1(pc),d0	; last column + shift
	add.w	d1,d0
	cmp.w	#16,d0
	slo	d2
	and.b	#1,d2
	moveq	#0,d0
	move.b	spr_cols(pc),d0		; first column + shift
	add.w	d1,d0
	cmp.w	#16,d0
	blo.s	.nr
	moveq	#2,d2
.nr:	move.b	d2,spr_one
	move.w	d5,d0
	lsl.w	#3,d0			; 8 plane rows a line
	lsl.w	#6,d0
	or.w	#2,d0
	tst.b	d2
	beq.s	.two
	subq.w	#1,d0
.two:	move.w	d0,2(a0)		; BLTSIZE
	move.w	d1,d0
	ror.w	#4,d0
	move.w	d0,d2
	or.w	#$0fca,d0		; ABCD, D = AB + /AC
	move.w	d0,4(a0)		; BLTCON0
	move.w	d2,6(a0)		; BLTCON1
	move.l	#$ffff0000,8(a0)
	move.w	d3,d0
	lsl.w	#4,d0			; 16 bytes a source row
	lea	(a1,d0.w),a1
	move.l	a1,16(a0)		; B: image
	add.l	#SPR_MASKS,a1
	move.l	a1,20(a0)		; A: mask
	move.w	d4,d0
	mulu.w	#R_ROWB,d0
	moveq	#0,d2
	move.w	d6,d2
	add.l	d2,d2
	add.l	d2,d0
	add.l	r_screen(pc),d0
	move.l	d0,12(a0)		; C
	move.l	d0,24(a0)		; D
	move.l	#(R_PLANEB-4)<<16!$fffe,28(a0)	; C, B modulos
	move.l	#$fffe0000!(R_PLANEB-4),32(a0)	; A, D
	move.b	spr_one(pc),d0
	beq.s	.mods
	move.l	#(R_PLANEB-2)<<16,28(a0)	; one word
	move.w	#R_PLANEB-2,34(a0)
	clr.w	32(a0)
	move.l	#-1,8(a0)		; both masks
	subq.b	#1,d0
	beq.s	.mods
	moveq	#16,d0			; the second word, descending: the
	sub.w	d1,d0			; last plane row, shifted left by
	move.w	#$ffff,d2		; 16 - shift, columns before that
	lsr.w	d0,d2			; masked off
	move.w	d2,8(a0)
	move.w	d2,10(a0)
	ror.w	#4,d0
	move.w	d0,d2
	or.w	#$0fca,d0
	move.w	d0,4(a0)		; BLTCON0
	addq.w	#2,d2			; DESC
	move.w	d2,6(a0)		; BLTCON1
	move.w	d5,d0
	lsl.w	#3,d0
	subq.w	#1,d0			; plane rows - 1
	move.w	d0,d2
	add.w	d2,d2
	ext.l	d2
	add.l	d2,16(a0)		; B, A: 2 bytes a plane row
	add.l	d2,20(a0)
	mulu.w	#R_PLANEB,d0
	addq.l	#2,d0			; C, D: the second word
	add.l	d0,12(a0)
	add.l	d0,24(a0)
.mods:
	move.w	#BC_SPRITE,36(a0)
	move.w	spr_cur(pc),d0		; its slots are in use until this blit
	move.l	bq_put(pc),d2		; is done: queue position + 1
	addq.l	#1,d2
	lea	spr_slotuse,a1
	lea	(a1,d0.w*4),a1
	move.w	spr_curn(pc),d0
	subq.w	#1,d0
.use:	move.l	d2,(a1)+
	dbf	d0,.use
	bsr	bq_push
	; cells covered: columns word - 4 and the next, map rows d4 ..
	; d4 + d5 - 1, the rows of each cell row marked
	move.l	r_mark(pc),a1
	sub.w	#R_MARGIN/2,d6		; cell column
	move.w	d4,d0
	lsr.w	#4,d0			; first cell row (32: the copied rows)
	add.w	d4,d5
	subq.w	#1,d5			; d5 = last map row
.mrow:	move.w	d0,d1
	lsl.w	#4,d1			; the cell row's first map row
	move.w	d4,d2
	sub.w	d1,d2			; first row in it
	bpl.s	.r0
	moveq	#0,d2
.r0:	move.w	d5,d3
	sub.w	d1,d3			; last
	cmp.w	#15,d3
	ble.s	.r1
	moveq	#15,d3
.r1:	moveq	#-1,d7
	lsr.w	d2,d7
	moveq	#15,d1
	sub.w	d3,d1
	move.w	#$ffff,d2
	lsl.w	d1,d2
	and.w	d2,d7			; d7 = the rows (bit 15 - r)
	move.w	d0,d2
	mulu.w	#STAMP_COLS,d2
	move.w	d6,d3
	cmp.b	#2,spr_one		; (the second word only)
	beq.s	.mk2
	bsr.s	.mk
	tst.b	spr_one
	bne.s	.mk1
.mk2:	addq.w	#1,d3
	bsr.s	.mk
.mk1:	addq.w	#1,d0
	move.w	d0,d1
	lsl.w	#4,d1
	cmp.w	d5,d1
	bls.s	.mrow
	movem.l	(sp)+,d0-d7/a0-a1
	rts
.mk:	cmp.w	#STAMP_COLS,d3		; (unsigned: -1 is out too)
	bhs.s	.mkx
	move.w	d2,d1
	add.w	d3,d1
	or.w	d7,(a1,d1.w*2)
.mkx:	rts

; The cache slot (chip RAM) for cell d0 in palette spr_pal with flips
; spr_flip, converted now on a miss. Returns a0, and in spr_rows the first
; row with pixels and how many rows from there have any (bytes). The hash
; is two-way: a key can be in entry h or h ^ 1, and a miss takes a free one
; of the two, or the one whose cell was blitted longer ago. Slots are
; reused in turn, skipping those blitted in this redraw or the last (up to
; SPR_TRIES of them), so the cells on screen stay. Uses d0-d7/a1.
spr_get:
	and.w	#$fff,d0		; sprites has 4096 cells
	moveq	#0,d1
	move.w	spr_flip(pc),d1
	swap	d1
	move.w	spr_pal(pc),d2
	lsl.w	#8,d2
	lsl.w	#4,d2
	or.w	d0,d2
	move.w	d2,d1			; d1 = key: flips, palette, cell
	addq.l	#1,d1			; (never 0)
	move.w	d0,d2			; hash
	move.w	spr_pal(pc),d3
	lsl.w	#7,d3
	eor.w	d3,d2
	move.w	spr_flip(pc),d3
	ror.w	#6,d3
	eor.w	d3,d2
	and.w	#SPR_HASH-1,d2
	lea	spr_tag,a1
	cmp.l	(a1,d2.w*4),d1
	beq.s	.hit
	eor.w	#1,d2
	cmp.l	(a1,d2.w*4),d1
	bne.s	.miss
.hit:	lea	spr_slot,a1
	move.w	(a1,d2.w*2),d3
	bra	.slot
.miss:	addq.l	#1,r_count_miss
	tst.l	(a1,d2.w*4)		; a free way?
	beq.s	.way
	eor.w	#1,d2
	tst.l	(a1,d2.w*4)
	beq.s	.way
	lea	spr_slot,a0		; no: the one blitted longer ago,
	move.w	(a0,d2.w*2),d3		; and its slot now has no entry
	lea	spr_slotuse,a0
	move.l	(a0,d3.w*4),d4
	eor.w	#1,d2
	lea	spr_slot,a0
	move.w	(a0,d2.w*2),d5
	lea	spr_slotuse,a0
	cmp.l	(a0,d5.w*4),d4
	bhs.s	.older
	eor.w	#1,d2			; (the first was older)
	move.w	d3,d5
.older:	lea	spr_owner,a0
	move.w	#-1,(a0,d5.w*2)
.way:	moveq	#SPR_TRIES-1,d7		; the next slot not blitted lately;
	lea	spr_slotuse,a0		; forget its old owner
	move.l	spr_recent(pc),d5
.next:	move.w	spr_next(pc),d3
	move.w	d3,d4
	addq.w	#1,d4
	and.w	#SPR_SLOTS-1,d4
	move.w	d4,spr_next
	cmp.l	(a0,d3.w*4),d5
	dbhs	d7,.next
	lea	spr_owner,a0
	move.w	(a0,d3.w*2),d4
	bmi.s	.free
	clr.l	(a1,d4.w*4)
.free:	move.w	d2,(a0,d3.w*2)
	move.l	d1,(a1,d2.w*4)
	lea	spr_slot,a0
	move.w	d3,(a0,d2.w*2)
	movem.l	d1-d7/a1-a6,-(sp)
	move.w	d3,-(sp)
	move.w	spr_pal(pc),d1		; convert into spr_temp
	ror.w	#4,d1
	or.w	d1,d0
	lea	spr_temp,a0
	tst.w	spr_flip
	bne.s	.flipped
	bsr	tile_convert
	bra.s	.conv
.flipped:
	bsr	spr_flipsrc		; flipped: from a flipped copy of the
	bsr	tile_convert_src	; source (4 planes, not 8 and a mask)
.conv:	move.w	(sp)+,d3
	bsr.s	.store
	movem.l	(sp)+,d1-d7/a1-a6
	lea	CUSTOM,a5
.slot:	move.w	d3,spr_cur
	lea	spr_slotrows,a0
	move.w	(a0,d3.w*2),spr_rows
	lea	spr_slotcols,a0
	move.w	(a0,d3.w*2),spr_cols
	and.l	#$ffff,d3
	lsl.l	#8,d3			; * 256
	move.l	r_sprcache(pc),a0
	add.l	d3,a0
	rts

; spr_temp -> slot d3; the mask once per plane row (already flipped).
; A queued blit may still read the slot's old cell: wait for it first.
.store:	move.w	d3,-(sp)
	lea	spr_slotuse,a1
	move.l	(a1,d3.w*4),d0		; its last blit's queue position + 1
	beq.s	.unused
.busy:	move.l	bq_got(pc),d1
	sub.l	d0,d1
	bgt.s	.unused			; a later entry started: it's done
	bmi.s	.busy			; not started
	tst.b	bq_idle			; started: done once the blitter idles
	beq.s	.busy
.unused:
	clr.l	(a1,d3.w*4)
	move.w	#-1,a6			; a6 = first row with pixels, a5 = last
	and.l	#$ffff,d3
	lsl.l	#8,d3			; * 256
	move.l	r_sprcache(pc),a1
	add.l	d3,a1			; image
	moveq	#0,d3			; d3 = columns with pixels
	lea	SPR_MASKS(a1),a2	; mask
	lea	spr_temp,a0
	lea	16*8*2(a0),a3		; its mask, a word a row
	moveq	#0,d7			; row
.srow:	move.w	(a3)+,d2		; the row's mask
	beq.s	.empty
	tst.w	a6			; rows with pixels: first, last
	bpl.s	.notfirst
	move.w	d7,a6
.notfirst:
	move.w	d7,a5
	or.w	d2,d3
.empty:	move.w	d2,d0			; the mask, once per plane row: as
	swap	d0			; longs (chip RAM writes are the cost)
	move.w	d2,d0
	move.l	d0,(a2)+
	move.l	d0,(a2)+
	move.l	d0,(a2)+
	move.l	d0,(a2)+
	move.l	(a0)+,(a1)+		; the planes
	move.l	(a0)+,(a1)+
	move.l	(a0)+,(a1)+
	move.l	(a0)+,(a1)+
	addq.w	#1,d7
	cmp.w	#16,d7
	blo.s	.srow
	move.w	d3,d0			; its first and last columns with
	neg.w	d0			; pixels
	and.w	d3,d0
	bfffo	d0{16:16},d0
	sub.w	#16,d0
	bfffo	d3{16:16},d1
	sub.w	#16,d1
	lsl.w	#8,d1
	move.b	d0,d1
	move.w	(sp)+,d3		; slot: its rows
	lea	spr_slotcols,a0
	move.w	d1,(a0,d3.w*2)
	lea	spr_slotrows,a0
	move.w	a6,d0
	bmi.s	.none
	move.w	a5,d1
	sub.w	d0,d1
	addq.w	#1,d1
	lsl.w	#8,d0
	move.b	d1,d0
	move.w	d0,(a0,d3.w*2)
	rts
.none:	clr.w	(a0,d3.w*2)		; no pixels at all
	rts

; The source of sprite cell d0 (its low 12 bits), flipped as spr_flip says
; (bit 0 x, bit 1 y), to spr_src: a2 = spr_src. Keeps d0, a0.
spr_flipsrc:
	movem.l	d0-d4/a0-a1/a3,-(sp)
	and.w	#$fff,d0
	mulu.w	#TILE_BYTES,d0
	move.l	r_sprgfx(pc),a1
	add.l	d0,a1			; a1 = source
	lea	spr_src,a2
	lea	rev8(pc),a3
	moveq	#8,d3			; d3 = step to the next source row
	btst	#1,spr_flip+1
	beq.s	.down
	lea	15*8(a1),a1		; y: from the last row up
	moveq	#-8,d3
.down:	moveq	#16-1,d4
.row:	moveq	#4-1,d2			; four plane words
	btst	#0,spr_flip+1
	bne.s	.x
.copy:	move.l	(a1),(a2)+
	move.l	4(a1),(a2)+
	bra.s	.next
.x:	moveq	#0,d0			; x: each word mirrored
	moveq	#0,d1
.word:	move.b	(a1)+,d0
	move.b	(a1)+,d1
	move.b	(a3,d1.w),(a2)+
	move.b	(a3,d0.w),(a2)+
	dbf	d2,.word
	subq.l	#8,a1
.next:	add.w	d3,a1
	dbf	d4,.row
	movem.l	(sp)+,d0-d4/a0-a1/a3
	lea	spr_src,a2
	rts

spr_next:	dc.w	0
spr_recent:	dc.l	0		; queue position at the last redraw's
spr_started:	dc.l	0		; sprites, and at this one's
spr_rows:	dc.w	0
spr_cols:	dc.w	0		; ... its first and last columns with pixels
spr_one:	dc.b	0		; the cut is one word: 1 the first, 2 the
	even				; second
spr_cur:	dc.w	0		; the slot spr_get returned
spr_curn:	dc.w	1		; ... and the slots after it the blit reads

spr_flush:
	lea	spr_tag,a0
	move.w	#SPR_HASH-1,d0
.t:	clr.l	(a0)+
	dbf	d0,.t
	lea	spr_owner,a0
	move.w	#SPR_SLOTS-1,d0
.o:	move.w	#-1,(a0)+
	dbf	d0,.o
	rts

; Bits reversed, for mirrored sprites.
rev8:
	rept	256
	dc.b	((REPTN&1)<<7)|((REPTN&2)<<5)|((REPTN&4)<<3)|((REPTN&8)<<1)|((REPTN&16)>>1)|((REPTN&32)>>3)|((REPTN&64)>>5)|((REPTN&128)>>7)
	endr

; --- text --------------------------------------------------------------------

; The text layer (the arcade's 8x8 characters, on top of everything) is
; kept as a screen-fixed overlay in chip RAM: the 256x240 window in 8
; planes, and its mask repeated for each plane row (the blitter's A
; channel steps through it with the image). The CPU redraws the characters
; that changed; each redraw the blitter cuts the overlay into the screen
; after the sprites, as runs of 16-pixel words, a band of character rows
; with the same runs at a time. Each screen keeps the rectangles it was cut
; with and copies them back from the background the next time it is drawn
; (txt_restore), which costs much less than copying whole cells.
;
; The layer doesn't scroll during play; in the title its row scroll moves
; lines between the two halves of the map (offsets 0 and 256). So each
; overlay line has a column offset: the x scroll plus its row scroll, in
; whole characters, as the game only uses those; the y scroll is taken in
; whole rows. A character row whose lines have different offsets is drawn
; line by line.

txt_desc:	dc.w	0,0		; (for build_klists)
		dc.l	0,0,r_chars,klists4,0
		dc.w	0,0,4096
		dc.b	1,0

; Bring the overlay up to date and queue its cuts into the screen.
render_text:
	lea	txt_desc(pc),a4
	move.w	pal_dirty(pc),d0
	tst.b	txt_all
	beq.s	.pal
	moveq	#-1,d0
	sf	txt_all
.pal:	tst.w	d0
	beq.s	.go
	clr.w	pal_dirty
	bsr	build_klists
	lea	txt_off,a0		; every row again
	moveq	#TXT_ROWS-1,d1
.inv:	move.w	#-1,(a0)+
	dbf	d1,.inv
.go:	sf	txt_waited
	moveq	#-1,d0
	move.l	d0,txt_lastw
	move.l	r_bac06(pc),a3
	cmp.w	#1,BAC06_TXT+6(a3)	; 64x64 characters only (as the game)
	bne	.cut
	moveq	#0,d7			; overlay row
.row:	bsr	txt_offsets		; d0 = column offset, d1 = map row
	sf	txt_drawn
	lea	txt_off,a0
	tst.w	d0
	bmi	.mixed
	moveq	#0,d5			; d5: compare with the shadow
	cmp.w	(a0,d7.w*2),d0
	beq.s	.quick
	move.w	d0,(a0,d7.w*2)
	moveq	#-1,d5			; a new offset: every column
	bra.s	.cols
.quick:	moveq	#31,d2			; aligned: long compares first
	and.w	d0,d2
	bne.s	.cols
	move.w	d1,d2
	lsl.w	#5,d2
	moveq	#32,d3
	and.w	d0,d3
	lsl.w	#6,d3
	add.w	d3,d2			; the row's first tile RAM word
	lea	BAC06_TXT_VRAM(a3),a1
	lea	(a1,d2.w*2),a1
	lea	txt_shadow,a2
	move.w	d7,d3
	lsl.w	#6,d3
	add.w	d3,a2
	moveq	#TXT_COLS/2-1,d3
.q:	cmpm.l	(a1)+,(a2)+
	dbne	d3,.q
	beq.s	.nextrow
.cols:	moveq	#0,d6			; column
.col:	bsr	txt_word		; d2 = its tile RAM word
	lea	txt_shadow,a1
	move.w	d7,d3
	lsl.w	#5,d3
	add.w	d6,d3
	tst.w	d5
	bne.s	.draw
	cmp.w	(a1,d3.w*2),d2
	beq.s	.ncol
.draw:	move.w	d2,(a1,d3.w*2)
	bsr	txt_char
	st	txt_drawn
.ncol:	addq.w	#1,d6
	cmp.w	#TXT_COLS,d6
	blo.s	.col
	tst.b	txt_drawn
	beq.s	.nextrow
	bsr	txt_wmask
.nextrow:
	addq.w	#1,d7
	cmp.w	#TXT_ROWS,d7
	blo	.row
	bra.s	.cut
.mixed:	move.w	#-1,(a0,d7.w*2)		; each line from its own offset
	moveq	#0,d4			; line
.mline:	lea	txt_lo,a0
	moveq	#0,d0
	move.b	(a0,d4.w),d0
	moveq	#0,d6
.mcol:	bsr	txt_word
	bsr	txt_lineone
	addq.w	#1,d6
	cmp.w	#TXT_COLS,d6
	blo.s	.mcol
	addq.w	#1,d4
	cmp.w	#8,d4
	blo.s	.mline
	lea	txt_words,a0		; (every word: one row, rarely)
	move.w	#-1,(a0,d7.w*2)
	bra.s	.nextrow

	; the cuts: bands of rows with the same words, a blit per run
.cut:	addq.w	#1,txt_seq
	moveq	#0,d7			; overlay row
.band:	lea	txt_words,a0
	move.w	(a0,d7.w*2),d6
	beq.s	.nband
	move.w	d7,d5
.ext:	addq.w	#1,d5
	cmp.w	#TXT_ROWS,d5
	bhs.s	.runs
	cmp.w	(a0,d5.w*2),d6
	beq.s	.ext
.runs:	move.w	d7,d2
	lsl.w	#3,d2			; first line
	move.w	d5,d3
	sub.w	d7,d3
	lsl.w	#3,d3			; lines
	moveq	#0,d4			; word
.run:	btst	d4,d6
	beq.s	.nrun
	move.w	d4,d0			; a run from d0
.rext:	addq.w	#1,d4
	cmp.w	#16,d4
	bhs.s	.rend
	btst	d4,d6
	bne.s	.rext
.rend:	move.w	d4,d1
	sub.w	d0,d1			; words
	bsr	txt_blit
	bra.s	.rnext
.nrun:	addq.w	#1,d4
.rnext:	cmp.w	#16,d4
	blo.s	.run
	move.w	d5,d7
	bra.s	.bandn
.nband:	addq.w	#1,d7
.bandn:	cmp.w	#TXT_ROWS,d7
	blo.s	.band
	lea	txt_done(pc),a1		; the overlay is free again after these
	move.w	txt_seq(pc),d1
	bra	bq_set

; The column offsets of overlay row d7's 8 lines (txt_lo), a3 = the bac06
; region. Returns d0 = the offset if they are all the same, else -1, and
; d1 = the map row.
txt_offsets:
	movem.l	d2-d6/a1-a2,-(sp)
	move.w	BAC06_TXT+$12(a3),d1	; y scroll
	addq.w	#8,d1			; overlay line 0 is arcade line 8
	move.w	d7,d2
	lsl.w	#3,d2
	add.w	d2,d1			; map line of the row's first line
	move.w	BAC06_TXT+$10(a3),d3	; x scroll
	lea	txt_lo,a2
	moveq	#8-1,d6
	btst	#2,BAC06_TXT+1(a3)	; row scroll?
	bne.s	.rs
	lsr.w	#3,d3
	and.w	#63,d3
.fill:	move.b	d3,(a2)+
	dbf	d6,.fill
	move.w	d3,d0
	bra.s	.row
.rs:	moveq	#15,d4
	and.w	BAC06_TXT+$16(a3),d4	; row scroll shift
	move.w	#$1ff,d5
	lsr.w	d4,d5			; index mask
	lea	BAC06_TXT_ROWSCROLL(a3),a1
	move.w	d1,d2
.line:	move.w	d2,d0
	and.w	#511,d0
	lsr.w	d4,d0
	and.w	d5,d0
	move.w	(a1,d0.w*2),d0
	add.w	d3,d0
	lsr.w	#3,d0
	and.w	#63,d0
	move.b	d0,(a2)+
	addq.w	#1,d2
	dbf	d6,.line
	lea	txt_lo,a2		; all the same?
	moveq	#0,d0
	move.b	(a2)+,d0
	moveq	#7-1,d6
.same:	cmp.b	(a2)+,d0
	dbne	d6,.same
	beq.s	.row
	moveq	#-1,d0
.row:	lsr.w	#3,d1
	and.w	#63,d1
	movem.l	(sp)+,d2-d6/a1-a2
	rts

; d2 = the tile RAM word shown at column d6 with column offset d0, map
; row d1 (a3 = the bac06 region). Uses d3, a1.
txt_word:
	move.w	d0,d2
	add.w	d6,d2
	and.w	#63,d2			; map column
	moveq	#31,d3
	and.w	d2,d3
	and.w	#32,d2
	lsl.w	#6,d2
	add.w	d3,d2
	move.w	d1,d3
	lsl.w	#5,d3
	add.w	d3,d2			; index
	lea	BAC06_TXT_VRAM(a3),a1
	move.w	(a1,d2.w*2),d2
	rts

; Draw tile RAM word d2 at overlay row d7, column d6, all its lines.
txt_char:
	movem.l	d0-d7/a0-a6,-(sp)
	bsr	txt_wait
	addq.l	#1,r_count_chr
	moveq	#0,d0
	move.w	d2,d0
	move.l	d0,txt_lastw
	bsr	txt_convert		; d0 = its pixels (0: empty)
	lea	txt_ne,a0
	move.w	d7,d1
	lsl.w	#5,d1
	add.w	d6,d1
	tst.l	d0
	sne	(a0,d1.w)
	lea	txt_tmp,a2
	lea	txt_tmpm,a3
	move.w	d7,d1
	lsl.w	#3,d1
	moveq	#8-1,d5
	bsr.s	txt_put
	movem.l	(sp)+,d0-d7/a0-a6
	rts

; Draw line d4 of tile RAM word d2 at overlay row d7, column d6.
txt_lineone:
	movem.l	d0-d7/a0-a6,-(sp)
	bsr	txt_wait
	moveq	#0,d0
	move.w	d2,d0
	cmp.l	txt_lastw(pc),d0	; (spaces: the same one, many times)
	beq.s	.conv
	move.l	d0,txt_lastw
	bsr	txt_convert
.conv:	lea	txt_tmp,a2
	add.w	d4,a2
	lea	txt_tmpm,a3
	add.w	d4,a3
	move.w	d7,d1
	lsl.w	#3,d1
	add.w	d4,d1
	moveq	#0,d5
	bsr.s	txt_put
	movem.l	(sp)+,d0-d7/a0-a6
	rts

; Write converted lines into the overlay: a2 = txt_tmp + first line, a3 =
; txt_tmpm + first line, d1 = overlay line, d6 = column, d5 = lines - 1.
txt_put:
	mulu.w	#OV_ROWB,d1
	moveq	#0,d0
	move.w	d6,d0
	add.l	d0,d1
	lea	txt_img,a0
	add.l	d1,a0
	lea	txt_msk,a1
	add.l	d1,a1
.line:	move.b	(a3)+,d0
	rept	8
	move.b	REPTN*8(a2),REPTN*OV_PLANEB(a0)
	move.b	d0,REPTN*OV_PLANEB(a1)
	endr
	addq.l	#1,a2
	lea	OV_ROWB(a0),a0
	lea	OV_ROWB(a1),a1
	dbf	d5,.line
	rts

; The blitter may still be cutting the overlay into the last screen: wait
; for that before the first change to it in this redraw.
txt_wait:
	tst.b	txt_waited
	bne.s	.x
.w:	move.w	txt_done(pc),d0
	cmp.w	txt_seq(pc),d0
	bne.s	.w
	st	txt_waited
.x:	rts

; Convert character word d0 to register numbers: txt_tmp = 8 planes of 8
; rows (plane by plane), txt_tmpm = the 8 rows of its mask. Four rows at a
; time, as longs; see tile_convert. Returns d0 = the mask's pixels; keeps the
; other registers.
QUAD	macro				; plane \1 of 4 rows -> \2
	move.b	\1(a2),\2
	lsl.w	#8,\2
	move.b	\1+4(a2),\2
	swap	\2
	move.b	\1+8(a2),\2
	lsl.w	#8,\2
	move.b	\1+12(a2),\2
	endm

txt_convert:
	movem.l	d1-d7/a0-a6,-(sp)
	moveq	#0,d1
	move.w	d0,d1
	and.w	#$fff,d1
	lsl.l	#5,d1			; 32 bytes a character
	move.l	r_chars(pc),a2
	add.l	d1,a2
	rol.w	#4,d0
	and.w	#15,d0
	mulu.w	#KLIST,d0
	lea	klists4,a4
	add.l	d0,a4			; this palette's plane lists
	lea	txt_tmp,a0
	lea	txt_tmpm,a1
	lea	minterms,a6
	moveq	#2-1,d4			; rows 0-3, 4-7
.quad:	QUAD	0,d0
	QUAD	1,d1
	QUAD	2,d2
	QUAD	3,d3
	lea	16(a2),a2
	bsr	minterms_of
	move.l	a4,a5
	moveq	#8-1,d6
	moveq	#0,d1
.plane:	moveq	#0,d0
.or:	move.b	(a5)+,d1
	bmi.s	.put
	or.l	(a6,d1.w),d0
	bra.s	.or
.put:	move.l	d0,(a0)
	addq.l	#8,a0
	dbf	d6,.plane
	lea	4-64(a0),a0
	move.l	(a6),d0			; mask = not transparent
	not.l	d0
	move.l	d0,(a1)+
	dbf	d4,.quad
	move.l	-4(a1),d0
	or.l	-8(a1),d0
	movem.l	(sp)+,d1-d7/a0-a6
	rts

; txt_words for overlay row d7: bit j set where word j has a character.
txt_wmask:
	movem.l	d0-d2/a0,-(sp)
	lea	txt_ne,a0
	move.w	d7,d0
	lsl.w	#5,d0
	add.w	d0,a0
	moveq	#0,d1
	moveq	#0,d2			; word
.w:	move.b	(a0)+,d0
	or.b	(a0)+,d0
	beq.s	.e
	bset	d2,d1
.e:	addq.w	#1,d2
	cmp.w	#16,d2
	blo.s	.w
	lea	txt_words,a0
	move.w	d1,(a0,d7.w*2)
	movem.l	(sp)+,d0-d2/a0
	rts

; Cut words d0 .. d0 + d1 - 1 of overlay lines d2 .. d2 + d3 - 1 into the
; screen: at most 64 lines a blit (BLTSIZE), split where the map wraps, and
; again into the copied rows 512-527.
txt_blit:
	movem.l	d0-d7/a0-a2,-(sp)
.chunk:	moveq	#64,d5
	cmp.w	d5,d3
	bge.s	.c
	move.w	d3,d5			; d5 = lines this time
.c:	sub.w	d5,d3
	move.w	spr_y0(pc),d4
	addq.w	#8,d4
	add.w	d2,d4
	and.w	#511,d4			; d4 = map row
	move.w	#512,d6
	sub.w	d4,d6			; rows before the wrap
	cmp.w	d5,d6
	bge.s	.whole
	move.w	d5,d7
	sub.w	d6,d7			; d7 = after it
	move.w	d6,d5
	bsr.s	.part
	add.w	d5,d2
	moveq	#0,d4
	move.w	d7,d5
.whole:	bsr.s	.part
	add.w	d5,d2
	tst.w	d3
	bgt.s	.chunk
	movem.l	(sp)+,d0-d7/a0-a2
	rts
.part:	bsr.s	txt_cutone
	cmp.w	#16,d4			; rows 0-15 again as 512-527
	bhs.s	.px
	movem.l	d4-d5,-(sp)
	moveq	#16,d6
	sub.w	d4,d6
	cmp.w	d6,d5
	ble.s	.pc
	move.w	d6,d5
.pc:	add.w	#512,d4
	bsr.s	txt_cutone
	movem.l	(sp)+,d4-d5
.px:	rts

; One cut: words d0 + (d1 of them), overlay line d2, map row d4, d5 lines.
; Recorded for this screen's next redraw to copy back (or, when its list
; is full, the cells it covers are marked like a sprite's).
txt_cutone:
	movem.l	d0-d7/a0-a1,-(sp)
	addq.l	#1,r_count_txt
	bsr	bq_entry
	clr.w	(a0)			; BQ_BLIT
	move.w	d1,d6
	addq.w	#1,d6			; d6 = words: the run, + 1 for the shift
	move.w	d5,d3
	lsl.w	#8,d3
	add.w	d3,d3			; 8 plane rows a line, << 6
	or.w	d6,d3
	move.w	d3,2(a0)		; BLTSIZE
	move.w	d3,d1
	moveq	#15,d3
	and.w	spr_x0(pc),d3
	ror.w	#4,d3
	move.w	d3,6(a0)		; BLTCON1
	or.w	#$0fca,d3		; ABCD, D = AB + /AC
	move.w	d3,4(a0)		; BLTCON0
	move.l	#$ffff0000,8(a0)
	move.w	d2,d3			; source
	mulu.w	#OV_ROWB,d3
	moveq	#0,d7
	move.w	d0,d7
	add.l	d7,d7
	add.l	d7,d3
	move.l	#txt_img,d7
	add.l	d3,d7
	move.l	d7,16(a0)		; B: image
	add.l	#txt_msk,d3
	move.l	d3,20(a0)		; A: mask
	moveq	#0,d7			; destination
	move.w	d4,d7
	mulu.w	#R_ROWB,d7
	move.w	spr_x0(pc),d3
	lsr.w	#4,d3
	add.w	d0,d3
	ext.l	d3
	add.l	d3,d3
	add.l	d3,d7			; d7 = offset in the screen
	move.l	r_screen(pc),d3
	add.l	d7,d3
	move.l	d3,12(a0)		; C
	move.l	d3,24(a0)		; D
	move.w	#R_PLANEB,d3
	sub.w	d6,d3
	sub.w	d6,d3			; screen modulo
	moveq	#OV_PLANEB,d2
	sub.w	d6,d2
	sub.w	d6,d2			; overlay modulo
	move.w	d3,28(a0)		; C
	move.w	d2,30(a0)		; B
	move.w	d2,32(a0)		; A
	move.w	d3,34(a0)		; D
	move.w	#BC_TEXT,36(a0)
	bsr	bq_push
	move.w	r_target(pc),d0		; record it
	lea	txt_nrect(pc),a1
	lea	(a1,d0.w*2),a1
	move.w	(a1),d2
	cmp.w	#TR_MAX,d2
	bhs.s	.mark
	addq.w	#1,(a1)
	mulu.w	#TR_MAX*8,d0
	lea	txt_rects,a0
	add.l	d0,a0
	lsl.w	#3,d2
	add.w	d2,a0
	move.l	d7,(a0)+		; offset
	move.w	d1,(a0)+		; BLTSIZE
	move.w	d3,(a0)			; modulo
	bra.s	.x
.mark:	move.w	spr_x0(pc),d2
	lsr.w	#4,d2
	add.w	2(sp),d2		; (the first word, d0 as saved)
	subq.w	#R_MARGIN/2,d2		; first cell column
	move.l	r_mark(pc),a1
	move.w	d4,d0
	lsr.w	#4,d0			; first cell row
	add.w	d5,d4
	subq.w	#1,d4
	lsr.w	#4,d4			; last
.mrow:	move.w	d0,d7
	mulu.w	#STAMP_COLS,d7
	add.w	d2,d7
	move.w	d6,d1
	subq.w	#1,d1
.mcol:	move.w	#-1,(a1,d7.w*2)
	addq.w	#1,d7
	dbf	d1,.mcol
	addq.w	#1,d0
	cmp.w	d4,d0
	bls.s	.mrow
.x:	movem.l	(sp)+,d0-d7/a0-a1
	rts

; Queue copies from the background over the text this screen was last cut
; with.
txt_restore:
	move.w	r_target(pc),d0
	lea	txt_nrect(pc),a1
	move.w	(a1,d0.w*2),d7
	clr.w	(a1,d0.w*2)
	mulu.w	#TR_MAX*8,d0
	lea	txt_rects,a2
	add.l	d0,a2
	bra.s	.next
.one:	bsr	bq_entry
	clr.w	(a0)+			; BQ_BLIT
	move.l	(a2)+,d0		; offset
	move.w	(a2)+,(a0)+		; BLTSIZE
	move.l	#$09f00000,(a0)+	; A -> D
	moveq	#-1,d1
	move.l	d1,(a0)+
	clr.l	(a0)+			; C
	clr.l	(a0)+			; B
	move.l	r_display(pc),d1
	add.l	d0,d1
	move.l	d1,(a0)+		; A
	move.l	r_screen(pc),d1
	add.l	d0,d1
	move.l	d1,(a0)+		; D
	clr.l	(a0)+			; C, B modulos
	move.w	(a2),(a0)+		; A
	move.w	(a2)+,(a0)+		; D
	move.w	#BC_RESTORE,(a0)
	bsr	bq_push
.next:	dbf	d7,.one
	rts

txt_nrect:	dc.w	0,0		; per screen: rectangles in txt_rects
txt_seq:	dc.w	0		; redraws whose cuts were queued
txt_done:	dc.w	0		; ... and done by the blitter
txt_lastw:	dc.l	0		; the word in txt_tmp, -1 none
txt_all:	dc.b	0		; redraw everything
txt_waited:	dc.b	0
txt_drawn:	dc.b	0
	even

; --- copper ----------------------------------------------------------------

; Build this redraw's screen's copper list, for PF1's scroll position
; (render_vblank puts it up). Map pixel (x, y) is at display byte
; y * R_ROWB + R_MARGIN + x / 8.
render_copper:
	move.w	scr_pf1x(pc),d0
	move.w	scr_pf1y(pc),d1
	lea	coplists,a0
	move.w	r_target(pc),d2
	mulu.w	#COPLIST_BYTES,d2
	add.l	d2,a0
	bra	copper_at

; The copper list at a0 for r_screen: d0 = map x of the first pixel shown,
; d1 = map y of arcade line 0. With cop_colours set, the list loads all 256
; colours too (and cop_colours is cleared).
copper_at:
	and.w	#511,d0
	add.w	#8,d1			; arcade line 8 is the first shown
	and.w	#511,d1
	; With 64-bit fetch from P (a multiple of 64) and delay d, the first
	; pixel shown is P + 32 - d for d < 32 but P + 96 - d for d >= 32
	; (measured: tests/render/scroll.sh; DDFSTRT also moves in steps of 64
	; pixels). So P = the multiple of 64 in [x - 64, x - 1], t = x - P, and
	; d = 32 - t (t <= 32) or 96 - t.
	move.w	d0,d2
	subq.w	#1,d2
	asr.w	#6,d2
	lsl.w	#6,d2			; d2 = P (-64 for x = 0: the margin)
	move.w	d0,d4
	sub.w	d2,d4			; t
	moveq	#32,d3
	cmp.w	d3,d4
	bls.s	.low
	moveq	#96,d3
.low:	sub.w	d4,d3			; d3 = delay
	move.w	d3,d4			; BPLCON1: PF1H/PF2H bits 5-2 and 7-6
	and.w	#15,d4
	move.w	d4,d5
	lsl.w	#4,d5
	or.w	d5,d4
	move.w	d3,d5
	lsr.w	#4,d5
	and.w	#3,d5
	move.w	d5,d6
	lsl.w	#4,d6
	or.w	d6,d5
	lsl.w	#8,d5
	lsl.w	#2,d5
	or.w	d5,d4			; d4 = BPLCON1
	asr.w	#3,d2			; P in bytes
	ext.l	d2
	add.l	#R_MARGIN,d2
	add.l	r_screen(pc),d2	; d2 = row 0 at the window

	move.l	a0,a1
	lea	copfixed(pc),a2
.fix:	move.l	(a2)+,(a1)+
	cmp.l	#-1,(a2)
	bne.s	.fix
	tst.b	cop_colours
	beq.s	.nocol
	sf	cop_colours
	bsr	cop_palette
.nocol:
	move.w	#$0102,(a1)+		; BPLCON1
	move.w	d4,(a1)+
	move.w	d1,d5
	mulu.w	#R_ROWB,d5
	add.l	d2,d5
	moveq	#8,d7
	moveq	#0,d6
	bsr	.pointers
	; the map wraps at screen line w = 512 - y; reload at the end of line
	; L = the one before w, or 257 if L or L + 1 would be 254-256
	move.w	#512,d4
	sub.w	d1,d4
	cmp.w	#240,d4
	bhs.s	.end
	move.w	d4,d1			; d1 = w
	add.w	#DIW_V-1,d4		; d4 = L
	cmp.w	#$fd,d4
	blo.s	.l
	cmp.w	#$100,d4
	bhi.s	.l
	move.w	#$101,d4
.l:	move.w	d4,d0			; map row shown on line L + 1
	sub.w	#DIW_V-1,d0
	sub.w	d1,d0
	sf	d3			; d3: past line 255 yet
	bsr	.wait
	move.w	d0,d5
	mulu.w	#R_ROWB,d5
	add.l	d2,d5			; planes 1-4
	move.l	d5,d1
	moveq	#4,d7
	moveq	#0,d6
	bsr	.pointers
	addq.w	#1,d4			; planes 5-8, a row further
	bsr	.wait
	move.l	d1,d5
	add.l	#R_ROWB+4*R_PLANEB,d5
	moveq	#4,d7
	moveq	#4*4,d6
	bsr	.pointers
.end:	move.l	#$fffffffe,(a1)+
	lea	CUSTOM,a5
	rts

; Wait for line d4 at the end of its fetch (d3: the $ffdf wait for lines
; past 255 is in already). From line 255 on: the moves after the wait run
; into line 256, where a later $ffdf wait would never end.
.wait:	cmp.w	#$fe,d4
	bls.s	.w
	tst.b	d3
	bne.s	.w
	move.l	#$ffdffffe,(a1)+
	st	d3
.w:	move.w	d4,d5
	lsl.w	#8,d5
	move.b	#WAIT_H,d5
	move.w	d5,(a1)+
	move.w	#$fffe,(a1)+
	rts

; d7 bitplane pointers from d5, one plane line apart, starting with the
; register at BPL1PTH + d6.
.pointers:
	add.w	#$00e0,d6
	subq.w	#1,d7
.ptr:	move.w	d6,(a1)+
	swap	d5
	move.w	d5,(a1)+
	addq.w	#2,d6
	move.w	d6,(a1)+
	swap	d5
	move.w	d5,(a1)+
	addq.w	#2,d6
	add.l	#R_PLANEB,d5
	dbf	d7,.ptr
	rts

; Copper moves at a1 for all 256 colour registers from reg_value, as
; load_colours writes them.
cop_palette:
	movem.l	d0-d7/a0/a2,-(sp)
	lea	reg_value,a0
	moveq	#0,d6			; BPLCON3 bank bits
	moveq	#8-1,d7
.bank:	move.w	#BPLCON3,(a1)+
	move.w	d6,(a1)+
	move.l	a0,a2
	move.w	#COLOR00,d3
	moveq	#32-1,d5
.hi:	move.l	(a2)+,d0
	bsr	rgb12
	move.w	d3,(a1)+
	move.w	d1,(a1)+
	addq.w	#2,d3
	dbf	d5,.hi
	move.w	#BPLCON3,(a1)+
	move.w	d6,d0
	or.w	#$0200,d0		; LOCT
	move.w	d0,(a1)+
	move.w	#COLOR00,d3
	moveq	#32-1,d5
.lo:	move.l	(a0)+,d0
	and.l	#$0f0f0f,d0
	lsl.l	#4,d0
	bsr	rgb12
	move.w	d3,(a1)+
	move.w	d1,(a1)+
	addq.w	#2,d3
	dbf	d5,.lo
	add.w	#$2000,d6
	dbf	d7,.bank
	move.l	#BPLCON3<<16,(a1)+
	movem.l	(sp)+,d0-d7/a0/a2
	rts

copfixed:
	dc.w	$0100,$0211		; BPLCON0: 8 planes, colour, ECSENA
	dc.w	$0104,$0000
	dc.w	$0106,$0000
	dc.w	$0108,R_ROWB-FETCH_BYTES	; interleaved modulos
	dc.w	$010a,R_ROWB-FETCH_BYTES
	dc.w	$008e,(DIW_V<<8)!DIW_H
	dc.w	$0090,((DIW_V+240)&$ff)<<8!((DIW_H+256)&$ff)
	dc.w	$0092,DDF_START
	dc.w	$0094,DDF_START+$80
	dc.w	$01fc,$0003		; FMODE: 64-bit bitplane fetch
	dc.l	-1

COPLIST_BYTES	= 2560			; with the colours: about 2300

	ifd	WHDLOAD
	section	renderbss,bss_f		; (the slave puts these in ExpMem)
	else
	section	renderbss,bss
	endif
pal_shadow:	ds.l	1024		; arcade colour last seen, $00BBGGRR
reg_value:	ds.l	256		; colour of each register (-1: never used)
reg_count:	ds.w	256		; entries using it
entry_reg:	ds.b	1024		; register of each entry
changed:	ds.w	1025
pf1_shadow:	ds.w	1024
pal_raw:	ds.w	2*1024		; palette RAM last seen (both halves)
tile_cache:	ds.l	2048*16		; (tile, palette) -> converted, or 0: PF1
tile_cache2:	ds.l	1024*16		; ... PF2 (right after: flushed together)
pf2_shadow:	ds.w	1024
klists2:	ds.b	16*KLIST
stamps:		ds.l	STAMP_COLS*32	; parallax offset + 1 each cell was
					; composited at, 0 = needs doing
opaque:		ds.b	1024		; PF1 cell has no transparent pixel
runs:		ds.w	2*24+1		; holes: (first column, cells), -1
pf2_flat:	ds.w	1024		; PF2 tile (row x 32 + column): its one
					; colour register, or -1
pf2_entry:	ds.l	1024		; ... the converted tile drawn there
	cnop	0,4
dirty:		ds.w	NCELLS		; background cells changed this redraw
need0:		ds.w	2*NCELLS	; per screen: cells (rows) to copy from it
mark0:		ds.w	2*NCELLS	; per screen: cells (rows) its sprites covered
spr_dma_in:	ds.w	$400		; the sprite list the game last committed
spr_dma:	ds.w	$400		; ... as this redraw took it
spr_slotuse:	ds.l	SPR_SLOTS	; queue position + 1 of each slot's last blit
bq_buf:		ds.b	BQ_ENTRIES*BQ_SIZE
klists3:	ds.b	16*KLIST
spr_tag:	ds.l	SPR_HASH	; key + 1 of the cell in each hash entry
spr_slot:	ds.w	SPR_HASH	; ... its cache slot
spr_owner:	ds.w	SPR_SLOTS	; hash entry of each slot, -1
spr_temp:	ds.b	ENTRY_BYTES
spr_src:	ds.b	TILE_BYTES	; a flipped sprite source cell
spr_slotrows:	ds.w	SPR_SLOTS	; first row with pixels << 8 + rows
spr_slotcols:	ds.w	SPR_SLOTS	; first column with pixels << 8 + last
tile_pool:	ds.b	POOL_ENTRIES*ENTRY_BYTES
tile_pool_end:
klists:		ds.b	16*KLIST
klists4:	ds.b	16*KLIST
txt_off:	ds.w	TXT_ROWS	; column offset each row was drawn with, -1
txt_shadow:	ds.w	TXT_ROWS*TXT_COLS	; tile RAM word drawn at each place
txt_ne:		ds.b	TXT_ROWS*TXT_COLS	; ... has pixels
txt_words:	ds.w	TXT_ROWS	; words with characters, per row
txt_rects:	ds.b	2*TR_MAX*8	; per screen: offset.l, BLTSIZE, modulo
txt_lo:		ds.b	8		; a row's line offsets
txt_tmp:	ds.b	64		; a converted character
txt_tmpm:	ds.b	8
minterms:	ds.l	16
holes_all:	ds.b	1

	section	rendercop,bss_c
coplists:	ds.b	2*COPLIST_BYTES
txt_img:	ds.b	OV_SIZE		; text overlay: 8 planes interleaved
txt_msk:	ds.b	OV_SIZE		; ... its mask, once per plane row
