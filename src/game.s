; The game: the relocated arcade program on the A1200, with the renderer
; and the sound beside it. Shared by the two front ends, which include it
; after their own code: src/bringup.s (under the OS, and the test builds)
; and src/whdload.s (under WHDLoad). A front end fills in the regions'
; bases, loads the files into them, sets vecbase, calls game_prepare, and
; with interrupts and DMA off, in supervisor mode, jumps to game_run. It
; also provides quit, where Esc (or the WHDLoad quit key) goes.
;
; The game's own vertical-blank interrupt handler is driven by CIA-B timer A
; at the arcade's 57.44 Hz. CIA-B interrupts at level 6, the same level the
; arcade uses, so the game's handler (and its RTE) run unchanged.
;
; The renderer (src/render.s) is a second thread that runs while the game
; waits: the game's frame-wait loop calls game_idle, which switches to the
; renderer, and the end of each tick's interrupt switches back, so the game
; keeps its speed however long a redraw takes. The renderer redraws for
; each frame the game commits (the sprite list it would have sent to the
; sprite chip). Level 3 feeds the blitter its queued blits and swaps the
; screens on the vertical blank.
; Controls: src/input.s (joystick or CD32 pad in port 2, keyboard; P pauses);
; -DAUTOPLAY plays itself instead. Sound: src/sound.s, ticked from the
; level 6 interrupt.
;
; The test builds (-DMEASURE, -DSNAPSHOT, -DPROFILE) are described in
; src/bringup.s.

CUSTOM		= $dff000
DMACON		= $096
INTENAR		= $01c
INTREQR		= $01e
INTENA		= $09a
INTREQ		= $09c
COP1LC		= $080
COPJMP1		= $088
CIAB_TALO	= $bfd400
CIAB_TAHI	= $bfd500
CIAB_ICR	= $bfdd00
CIAB_CRA	= $bfde00
CIAB_TBLO	= $bfd600
CIAB_TBHI	= $bfd700
CIAB_CRB	= $bfdf00
CIAB_TODLO	= $bfd800			; counts lines (HSYNC)
CIAB_TODMID	= $bfd900
CIAB_TODHI	= $bfda00


; Arcade regions, in maincpu.rel order: arcade start, size.
NREGIONS	= 5
ROM_SIZE	= $48000		; program + patch area, rounded
IO_INPUTS	= $c000			; $30c000 within the io region
IO_PRIORITY	= $c010
IO_SOUND	= $c100			; the sound command queue (src/patches.s)
RAM_SPRITES	= $4000			; $ffc000 within the work RAM region

TIMER		= 12350			; 709379 Hz / 57.44 Hz (PAL CIA clock)
RAM_IDLE	= $8			; $ff8008 (wait-loop count), $ff800a (frames)
CALIB_TICKS	= 4
WAIT_1		= $17ba			; the game's frame waits (one tick, two):
WAIT_2		= $17e8			; addq.w #1,$ff8008 loops
SR_1		= $164			; move.w #$2500,sr: the game's level
SR_2		= $1494

	ifd	PROFILE
; -DPROFILE (with -DSNAPSHOT): CIA-B timer B samples the interrupted PC
; about 2,000 times a second from STATS_FROM, in 4-byte buckets of the
; code section (the last bucket: anywhere else) and 16-byte buckets of
; the arcade program; the snapshot ends with the counts
; (tools/renderprof.py).
PROF_TIMER	= 355			; 709379 Hz / 355 = 1998 Hz
PROF_BYTES	= $10000
PROF_SHIFT	= 2
PROF_BUCKETS	= PROF_BYTES/4+1
PROF_ROMSHIFT	= 4			; then the arcade program in 16-byte
PROF_ROMBUCKETS	= ROM_SIZE/16		; buckets
	endif
	ifd	SNAPSHOT
	if	SNAPSHOT>500
STATS_FROM	= SNAPSHOT-500		; timing over the last 500 ticks
	else
STATS_FROM	= 0
	endif
	endif

	ifd	WHDLOAD
	section	code,code_f		; (the slave puts these in ExpMem)
	else
	section	code,code
	endif

; Make the loaded program runnable: a0 = its relocation table (maincpu.rel).
; Relocates it for the regions' bases, sets the hardware stubs, starts the
; renderer (render_init, and its thread's first frame) and patches the
; game's frame waits to call game_idle. The caller then flushes the caches
; (code was written as data). Returns d0 = 0, or -1 (Z clear) if the
; program isn't the one the patches expect.
game_prepare:
	movem.l	d1-d2/d6-d7/a0-a3,-(sp)
	; --- relocate: each field += region base - arcade start -------------
	move.l	regions+8(pc),a3		; program
	lea	regions(pc),a2
	moveq	#NREGIONS-1,d7
.region:
	move.l	8(a2),d2
	sub.l	(a2),d2				; delta
	move.l	(a0)+,d6			; count
	bra.s	.next
.field:	move.l	(a0)+,d0
	add.l	d2,(a3,d0.l)
.next:	subq.l	#1,d6
	bpl.s	.field
	lea	12(a2),a2
	dbf	d7,.region

	; --- hardware stubs: inputs idle, DIP switches at MAME's defaults ---
	move.l	regions+3*12+8(pc),a0		; io
	add.l	#IO_INPUTS,a0
	move.w	#$ffff,(a0)+			; player inputs (active low)
	move.w	#$007f,(a0)+			; system: coins, start, vblank bit 7 clear
	move.w	#$ff7f,(a0)			; DIP switches

	move.l	regions+2*12+8(pc),r_bac06
	move.l	regions+3*12+8(pc),r_io
	bsr	render_init

	ifnd	MEASURE
	; the game's frame waits call game_idle (the renderer's turn), and
	; the game runs at level 0, not 5, so the level 3 interrupt (blitter,
	; vertical blank) isn't held off while it runs; level 3 touches none
	; of its state
	move.l	regions+8(pc),a0
	lea	WAIT_1(a0),a1
	bsr.s	.wait
	bne.s	.out
	lea	WAIT_2(a0),a1
	bsr.s	.wait
	bne.s	.out
	lea	SR_1(a0),a1
	bsr.s	.sr
	bne.s	.out
	lea	SR_2(a0),a1
	bsr.s	.sr
	bne.s	.out
	move.l	regions+4*12+8(pc),d0
	addq.l	#RAM_IDLE,d0
	move.l	d0,idle_word
	lea	render_stack_end,a0		; the renderer starts in
	clr.w	-(a0)				; render_loop: an exception
	move.l	#render_loop,-(a0)		; frame (format 0), then
	move.w	#$2000,-(a0)			; d0-d7/a0-a6
	lea	-15*4(a0),a0
	move.l	a0,render_sp
	endif
	moveq	#0,d0
.out:	movem.l	(sp)+,d1-d2/d6-d7/a0-a3
	tst.l	d0
	rts
	ifnd	MEASURE
.wait:	cmp.w	#$5279,(a1)			; addq.w #1,(abs).l
	bne.s	.bad
	move.w	#$4eb9,(a1)+			; jsr (abs).l
	move.l	#game_idle,(a1)
	moveq	#0,d0
	rts
.sr:	cmp.l	#$46fc2500,(a1)
	bne.s	.bad
	move.w	#$2000,2(a1)
	moveq	#0,d0
	rts
.bad:	moveq	#-1,d0
	rts
	endif

; Start: supervisor mode, interrupts and DMA off. Takes the level 6 and 3
; vectors (at vecbase), starts the sound, the display and the tick, and
; jumps to the arcade's reset entry. Never returns.
game_run:
	lea	CUSTOM,a5
	move.l	vecbase(pc),a0
	move.l	#level6,$78(a0)			; CIA-B: level 6, like the arcade
	ifnd	MEASURE
	move.l	#level3,$6c(a0)			; blitter, vertical blank
	endif

	move.l	sfxbank(pc),a0
	move.l	regions+3*12+8(pc),a1		; io
	add.l	#IO_SOUND,a1
	lea	music(pc),a2
	bsr	sound_init

	move.l	#blankcop,COP1LC(a5)		; black until the first redraw
	move.w	d0,COPJMP1(a5)
	move.w	#$83c0,DMACON(a5)		; SET | DMAEN | BPLEN | COPEN | BLTEN

	move.l	regions+8(pc),a0		; the program's vectors (relocated)
	move.l	$78(a0),gameirq
	move.l	(a0),a7				; initial stack: end of work RAM
	move.l	4(a0),a1			; reset entry

	move.b	#$7f,CIAB_ICR			; CIA-B timer A at 57.44 Hz
	move.b	#TIMER&$ff,CIAB_TALO
	move.b	#TIMER>>8,CIAB_TAHI
	move.b	#$11,CIAB_CRA			; start, continuous, force load
	move.b	#$81,CIAB_ICR
	ifd	PROFILE
	move.b	#PROF_TIMER&$ff,CIAB_TBLO	; timer B: profile samples
	move.b	#PROF_TIMER>>8,CIAB_TBHI
	move.b	#$11,CIAB_CRB
	move.b	#$82,CIAB_ICR
	endif
	ifd	MEASURE
	move.w	#$e000,INTENA(a5)		; SET | INTEN | EXTER
	else
	move.w	#$e060,INTENA(a5)		; ... | BLIT | VERTB
	endif

	ifd	MEASURE
	bsr	calibrate
	endif
	move.w	#$2700,sr
	jmp	(a1)				; RoboCop starts

	ifd	MEASURE
; Time the game's frame-wait loop: the same instructions, counting into a
; fast RAM word until CALIB_TICKS ticks have passed (calib6 counts them).
calibrate:
	movem.l	a0-a1,-(sp)
	move.l	vecbase(pc),a0
	move.l	#calib6,$78(a0)
	clr.w	calticks
	move.w	#$2000,sr
.sync:	tst.w	calticks			; start on a tick
	beq.s	.sync
	clr.w	calcount
	clr.w	calticks
.loop:	addq.w	#1,(calcount).l			; the game's loop, $17ba
	cmpi.w	#CALIB_TICKS,(calticks).l
	bcs.b	.loop
	move.w	#$2700,sr
	moveq	#CALIB_TICKS,d0
	move.l	d0,calib
	moveq	#0,d0
	move.w	calcount(pc),d0
	move.l	d0,calib+4
	move.l	#level6,$78(a0)
	clr.w	ticks
	movem.l	(sp)+,a0-a1
	rts

calib6:	tst.b	CIAB_ICR
	move.w	#$2000,CUSTOM+INTREQ
	move.w	#$2000,CUSTOM+INTREQ
	addq.w	#1,calticks
	rte
	endif

	ifd	SNAPSHOT
; d0 = CIA-B's line counter (24 bits). Reading the high byte latches it.
todlines:
	moveq	#0,d0
	move.b	CIAB_TODHI,d0
	swap	d0
	move.b	CIAB_TODMID,d0
	lsl.w	#8,d0
	move.b	CIAB_TODLO,d0
	rts
	endif

; Level 6: CIA-B timer. Acknowledge, poll the controls, take the sprite
; list if the game committed a frame, then continue in the game's own
; interrupt handler (irq_tail).
level6:
	ifd	PROFILE
	movem.l	d0-d1/a0,-(sp)
	move.b	CIAB_ICR,d0
	btst	#1,d0			; timer B: a profile sample of the PC
	beq.s	.nosamp			; interrupted, from STATS_FROM on
	cmp.w	#STATS_FROM,ticks
	blo.s	.nosamp
	move.l	12+2(sp),d1
	sub.l	#start,d1
	cmp.l	#PROF_BYTES,d1
	blo.s	.in
	move.l	12+2(sp),d1		; the arcade program: its own buckets
	sub.l	regions+8(pc),d1
	cmp.l	#ROM_SIZE,d1
	blo.s	.rom
	move.l	#PROF_BYTES,d1		; elsewhere: the last bucket
.in:	lsr.l	#PROF_SHIFT,d1
	lea	prof_hist,a0
	addq.l	#1,(a0,d1.l*4)
	bra.s	.nosamp
.rom:	lsr.l	#PROF_ROMSHIFT,d1
	lea	prof_rom,a0
	addq.l	#1,(a0,d1.l*4)
.nosamp:
	move.w	#$2000,CUSTOM+INTREQ
	move.w	#$2000,CUSTOM+INTREQ
	btst	#0,d0			; and timer A, the tick?
	movem.l	(sp)+,d0-d1/a0
	bne.s	.tick
	rte
.tick:
	else
	tst.b	CIAB_ICR
	move.w	#$2000,CUSTOM+INTREQ
	move.w	#$2000,CUSTOM+INTREQ
	endif
	ifd	MEASURE
	cmp.w	#MEASURE,ticks
	beq	exitos
	movem.l	d0/a0,-(sp)
	moveq	#0,d0
	move.w	ticks(pc),d0
	lsl.l	#2,d0
	add.l	measbuf(pc),d0
	move.l	regions+4*12+8(pc),a0		; work RAM
	move.l	RAM_IDLE(a0),-(sp)		; $ff8008 and $ff800a
	move.l	d0,a0
	move.l	(sp)+,(a0)
	movem.l	(sp)+,d0/a0
	endif
	ifd	SNAPSHOT
	addq.w	#1,wd_ticks			; no snapshot 600 ticks on:
	cmp.w	#SNAPSHOT+600,wd_ticks		; report where the renderer is
	beq	stuck
	tst.b	frozen				; the game stopped: the renderer
	bne	.rte				; draws the state and exits
	cmp.w	#SNAPSHOT,ticks			; stop the game when it next
	blo.s	.live				; waits (game_idle): it may wait
	st	freeze_req			; for its handler elsewhere
.live:
	endif
	addq.w	#1,ticks
	movem.l	d0-d7/a0-a6,-(sp)
	ifd	SNAPSHOT
	cmp.w	#STATS_FROM+1,ticks		; (registers saved first: this
	bne.s	.nostats			; interrupts either thread)
	move.l	r_vbl(pc),stats_from
	move.l	r_swaps(pc),stats_from+4
	move.w	r_commit(pc),stats_from+10
	lea	r_counts,a0			; (the counters too)
	moveq	#R_COUNTS-1,d0
.clr:	clr.l	(a0)+
	dbf	d0,.clr
.nostats:
	endif
	bsr	sound_tick
	move.l	regions+3*12+8(pc),a0		; io
	add.l	#IO_INPUTS,a0
	ifd	AUTOPLAY
	bsr	autoplay
	else
	bsr	poll_input
	tst.b	input_quit			; Esc / the quit key: the front
	bne	quit				; end's way out
	tst.b	input_paused			; paused: the game's handler
	beq.s	.run				; doesn't run, so the game stops
	movem.l	(sp)+,d0-d7/a0-a6		; at its next frame wait (and the
	rte					; renderer keeps its picture up)
.run:
	endif
	ifnd	MEASURE
	move.l	regions+4*12+8(pc),a0		; a frame ready ($ff8006): the
	tst.w	6(a0)				; game's handler starts the sprite
	beq.s	.nodma				; DMA; take the list now
	lea	RAM_SPRITES(a0),a0
	lea	spr_dma_in,a1
	move.w	#$800/4-1,d0
.dma:	move.l	(a0)+,(a1)+
	dbf	d0,.dma
	addq.w	#1,r_commit
.nodma:
	endif
	movem.l	(sp)+,d0-d7/a0-a6
	ifd	MEASURE
	move.l	gameirq(pc),-(sp)
	rts
	else
	st	tick_pending
	bra	irq_tail
.rte:	rte

	ifd	SNAPSHOT
; The watchdog: the snapshot never came. crash.bin gets the renderer
; thread's place (its interrupted frame and registers) and state.
stuck:	movem.l	d0-d7/a0-a7,crashregs
	move.w	(sp),crashinfo
	move.l	2(sp),crashinfo+2
	move.w	6(sp),crashinfo+6
	tst.b	in_render
	bne.s	.cur
	move.l	2(sp),gamepc			; (the game's place, interrupted)
	move.w	(sp),gamepc+4
	move.l	regions+4*12+8(pc),a0		; and where it is: level, stage,
	move.b	$3218(a0),gamepc+6		; level finished
	move.b	$321d(a0),gamepc+7
	move.b	$3235(a0),gamepc+8
	move.l	render_sp(pc),a0		; not running: its saved place
	lea	crashregs,a1
	moveq	#15-1,d0
.r:	move.l	(a0)+,(a1)+
	dbf	d0,.r
	move.l	a0,(a1)
	move.w	(a0),crashinfo
	move.l	2(a0),crashinfo+2
	move.w	6(a0),crashinfo+6
.cur:	bsr.s	crashvars
	st	stuckflag
	st	crashed
	bra	exitos

; The renderer's state for crash.bin (tools/crash.py).
crashvars:
	lea	dbgvars,a0
	move.l	#start,(a0)+			; the code section, for PCs
	move.l	bq_put(pc),(a0)+
	move.l	bq_got(pc),(a0)+
	move.b	bq_idle(pc),(a0)+
	move.b	in_render(pc),(a0)+
	move.b	frozen(pc),(a0)+
	move.b	freeze_req(pc),(a0)+
	move.w	r_shown(pc),(a0)+
	move.w	r_coplc(pc),(a0)+
	move.w	r_swap_req(pc),(a0)+
	move.w	bq_copied(pc),(a0)+
	move.l	r_vbl(pc),(a0)+
	move.w	r_frame(pc),(a0)+
	move.w	r_commit(pc),(a0)+
	move.w	ticks(pc),(a0)+
	move.w	wd_ticks(pc),(a0)+
	rts

wd_ticks:	dc.w	0
chipfree:	dc.l	0,0,0		; largest chip block, all chip, largest fast
loop_t0:	dc.l	0
dbgvars:	ds.b	36		; written by crashvars
stuckflag:	dc.b	0
	even
gamepc:		dc.l	0		; the watchdog: the game thread's PC, SR
		dc.w	0		; when the renderer wasn't running,
		dc.b	0,0,0		; its $FFB218, $FFB21D, $FFB235
	ds.b	1			; (48 bytes in all)
	endif

; Level 3: the blitter finished (start the next queued blit), the vertical
; blank (screen swap).
level3:	movem.l	d0-d7/a0-a1/a5,-(sp)
	lea	CUSTOM,a5
	btst	#6,INTREQR+1(a5)
	beq.s	.nb
	move.w	#$0040,INTREQ(a5)
	move.w	#$0040,INTREQ(a5)
	bsr	blitq_run
.nb:	btst	#5,INTREQR+1(a5)
	beq.s	.nv
	move.w	#$0020,INTREQ(a5)
	move.w	#$0020,INTREQ(a5)
	bsr	render_vblank
.nv:	movem.l	(sp)+,d0-d7/a0-a1/a5
	; fall through

; The end of an interrupt, (sp) the interrupted frame, registers as they
; were: after a tick, run the game's handler, always as the game. It can
; abandon what it interrupted (it restarts the game's main loop with a new
; stack, $1464), so not inside a level 3 handler (it runs when that one
; ends), and if the tick came while the renderer ran, the renderer's place
; is kept and the handler runs on the game's stack as if the tick had come
; in game_idle: its RTE goes back to the game's frame wait.
irq_tail:
	tst.b	tick_pending
	beq.s	.rte
	move.l	d0,-(sp)
	move.w	4(sp),d0			; interrupted SR
	and.w	#$0700,d0
	cmp.w	#$0300,d0
	movem.l	(sp)+,d0			; (flags kept)
	bhs.s	.rte				; inside a level 3 handler
	move.w	#$2700,sr
	sf	tick_pending
	tst.b	in_render
	beq.s	.game
	movem.l	d0-d7/a0-a6,-(sp)
	move.l	sp,render_sp
	move.l	game_sp(pc),sp
	sf	in_render
	movem.l	(sp)+,d0-d7/a0-a6
.game:	move.l	gameirq(pc),-(sp)
	rts
.rte:	rte

; The game's frame-wait loops call this in place of their
; addq.w #1,$ff8008: count as the loop did, then let the renderer run until
; the next tick.
game_idle:
	move.l	a0,-(sp)
	move.l	idle_word(pc),a0
	addq.w	#1,(a0)
	move.l	(sp)+,a0
	ifd	SNAPSHOT
	tst.b	freeze_req			; stopping it: no more ticks
	beq.s	.run
	st	frozen
.run:
	endif
	clr.w	-(sp)				; a frame to come back with
	pea	.back(pc)
	move.w	sr,-(sp)
	move.w	#$2700,sr
	movem.l	d0-d7/a0-a6,-(sp)
	move.l	sp,game_sp
	move.l	render_sp(pc),sp
	st	in_render
	movem.l	(sp)+,d0-d7/a0-a6
	rte
.back:	rts

; The renderer's thread: a redraw for each frame the game commits, or
; every 4 vertical blanks if it commits none (screens without sprites).
render_loop:
	ifd	SNAPSHOT
	bsr	bq_lines
	move.l	d0,loop_t0
	endif
.wait:
	ifd	SNAPSHOT
	tst.b	frozen
	bne	.final
	endif
	ifd	WHDLOAD
	bsr	whd_idle			; (loading music, saving scores)
	endif
	move.w	r_commit(pc),d0
	cmp.w	drawn(pc),d0
	bne.s	.go
	move.l	r_vbl(pc),d0
	sub.l	drawn_vbl(pc),d0
	cmp.l	#4,d0
	blo.s	.wait
.go:
	ifd	SNAPSHOT
	bsr	bq_lines			; (time waiting for a frame)
	sub.l	loop_t0(pc),d0
	and.l	#$ffffff,d0
	cmp.l	#65536,d0
	bhs.s	.go2
	add.l	d0,r_count_wait
.go2:
	endif
	move.w	r_commit(pc),drawn
	move.l	r_vbl(pc),drawn_vbl
	ifd	SNAPSHOT
	bsr	todlines
	move.l	d0,d7
	endif
	bsr	render_frame
	ifd	SNAPSHOT
	bsr	todlines			; redraw time, in lines: until
	sub.l	d7,d0				; its blits were queued
	bmi.s	render_loop			; (a bad reading: skip it)
	cmp.w	#STATS_FROM,ticks
	bls.s	render_loop
	add.l	d0,redraw_lines
	addq.l	#1,redraws
	cmp.l	redraw_max(pc),d0
	bls	render_loop
	move.l	d0,redraw_max
	endif
	bra	render_loop
	ifd	SNAPSHOT
.final:	lea	stats_from,a0			; vertical blanks, screens shown,
	move.l	r_vbl(pc),d0			; frames committed since STATS_FROM
	sub.l	d0,(a0)
	neg.l	(a0)+
	move.l	r_swaps(pc),d0
	sub.l	d0,(a0)
	neg.l	(a0)+
	moveq	#0,d0
	move.w	r_commit(pc),d0
	sub.l	d0,(a0)
	neg.l	(a0)
	bsr	render_frame			; the stopped game, drawn whole
	bsr	render_drain
	bra	exitos
	endif
	endif

	ifd	AUTOPLAY
; Scripted play for unattended tests (build with -DAUTOPLAY), as
; tools/run68k.py --play: a coin at tick 300, start at 400, then from 450
; six input patterns in turn, 64 ticks each, all firing, with RoboCop's
; energy kept topped up. -DLEVEL=n also forces the level number while the
; game starts (only 1-7 are played in the real game); -DSKIP=n finishes
; n levels from tick SKIP_FIRST, so the game moves through its own stage
; table (SKIP=2: bonus stage 1, after levels 1 and 2). a0 = the input words.
RAM_LEVEL	= $3218				; $ffb218
RAM_DONE	= $3235				; $ffb235: 7 = the level is finished
RAM_STAGE	= $321d				; $ffb21d: the stage
SKIP_FIRST	= 700				; -DSKIP: when the first is finished
SKIP_EVERY	= 300				; ... and each one after it
RAM_ENERGY	= $3242				; $ffb242
autoplay:
	ifd	WHDTEST
	bsr	wt_inject			; (src/whdload.s)
	endif
	move.w	ticks(pc),d0
	move.l	#$ffff007f,d1			; nothing pressed
	cmp.w	#300,d0
	blo.s	.set
	cmp.w	#310,d0
	bhs.s	.start
	move.l	#$ffff006f,d1			; coin 1
	bra.s	.set
.start:	cmp.w	#400,d0
	blo.s	.set
	cmp.w	#410,d0
	bhs.s	.play
	move.l	#$ffff007b,d1			; start 1
	bra.s	.set
.play:	cmp.w	#450,d0
	blo.s	.set
	move.w	d0,d2
	lsr.w	#6,d2
	ext.l	d2
	divu.w	#6,d2
	swap	d2				; pattern number
	move.b	.patterns(pc,d2.w),d2
	not.b	d2				; active low
	move.l	#$ff00007f,d1			; inputs word $ffxx, system $007f
	swap	d1
	move.b	d2,d1
	swap	d1
	move.l	regions+4*12+8(pc),a1		; work RAM
	move.b	#40,RAM_ENERGY(a1)
.set:	move.l	d1,(a0)
	ifd	LEVEL
	cmp.w	#405,d0
	blo.s	.done
	cmp.w	#600,d0
	bhs.s	.done
	move.l	regions+4*12+8(pc),a1
	move.b	#LEVEL,RAM_LEVEL(a1)
.done:
	endif
	ifd	SKIP
	move.l	regions+4*12+8(pc),a1		; log the stage and level byte
	move.b	RAM_STAGE(a1),d2		; when they change (crash.bin)
	lsl.w	#8,d2
	move.b	RAM_LEVEL(a1),d2
	cmp.w	skip_last(pc),d2
	beq.s	.same
	move.w	d2,skip_last
	move.w	skip_n(pc),d3
	cmp.w	#64,d3
	bhs.s	.same
	addq.w	#1,skip_n
	lea	skip_log(pc),a1
	move.w	d0,(a1,d3.w*4)
	move.w	d2,2(a1,d3.w*4)
.same:
	cmp.w	#SKIP_FIRST,d0			; from SKIP_FIRST, while the stage
	blo.s	.sdone				; is below SKIP: finish the level,
	move.l	regions+4*12+8(pc),a1		; at most every SKIP_EVERY ticks;
	cmp.b	#SKIP,RAM_STAGE(a1)		; the game goes on to its next
	bhs.s	.sdone				; stage itself
	move.w	d0,d2
	sub.w	skip_at(pc),d2
	cmp.w	#SKIP_EVERY,d2
	blo.s	.sdone
	move.w	d0,skip_at
	move.b	#7,RAM_DONE(a1)
.sdone:
	endif
	rts
; right, jump, aim up, crouch, left, up-right; each with attack
.patterns:
	dc.b	$18,$38,$11,$12,$14,$19
	even
	ifd	SKIP
skip_at:	dc.w	0		; the tick a level was last finished
skip_last:	dc.w	-1		; stage << 8 + level byte last seen
skip_n:		dc.w	0
skip_log:	ds.l	64		; tick, stage, level byte at each change
	endif
	endif

	include	"input.s"

; Arcade start, size, Amiga base (filled in), for each region.
regions:
	dc.l	$000000,ROM_SIZE,0		; program
	dc.l	$180000,$1000,0			; DEM-01 protection RAM
	dc.l	$240000,$10000,0		; tilemap chips
	dc.l	$300000,$20000,0		; I/O, palette
	dc.l	$ff8000,$8000,0			; work and sprite RAM

vecbase:	dc.l	0		; the vector table (the front end's)
gameirq:	dc.l	0
sfxbank:	dc.l	0		; sfx.bin (0: no sound)
music:		ds.l	13		; the music banks, commands $31-$3D
					; (0: none, 1: to be loaded)
ticks:		dc.w	0
	ifnd	MEASURE
idle_word:	dc.l	0		; $ff8008, relocated
game_sp:	dc.l	0		; each thread's place while the other runs
render_sp:	dc.l	0
drawn:		dc.w	0		; r_commit at the last redraw
drawn_vbl:	dc.l	0		; r_vbl then
in_render:	dc.b	0		; the renderer is running
tick_pending:	dc.b	0		; the game's handler is to run
	even
	endif
	ifd	MEASURE
measbuf:	dc.l	0
calib:		dc.l	0,0
calticks:	dc.w	0
calcount:	dc.w	0
	endif
	ifd	SNAPSHOT
redraws:	dc.l	0
redraw_lines:	dc.l	0
redraw_max:	dc.l	0
stats_from:	dc.l	0,0,0		; r_vbl, r_swaps, r_commit at STATS_FROM
frozen:		dc.b	0
freeze_req:	dc.b	0
	even
	endif
	even

	include	"render.s"
	include	"sound.s"

	section	bringchip,data_c
blankcop:
	dc.w	$0100,$0200		; no bitplanes
	dc.w	$0180,$0000
	dc.l	$fffffffe

	ifnd	MEASURE
	ifd	WHDLOAD
	section	bringbss,bss_f		; (the slave puts these in ExpMem)
	else
	section	bringbss,bss
	endif
render_stack:	ds.b	16384
render_stack_end:
	endif

	ifd	PROFILE
	ifd	WHDLOAD
	section	profbss,bss_f		; (the slave puts these in ExpMem)
	else
	section	profbss,bss
	endif
prof_hist:	ds.l	PROF_BUCKETS
prof_rom:	ds.l	PROF_ROMBUCKETS
	endif
