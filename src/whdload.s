; RoboCop under WHDLoad: the main program, loaded, relocated and started by
; the slave (src/slave.s), with the game (src/game.s) after it.
;
; Memory comes from the slave: what's left of BaseMem (chip RAM) after this
; program's chip hunks, and of ExpMem (fast RAM) after its other hunks. The
; arcade's regions and the renderer's buffers are taken from it, the files
; loaded into them through resload (all built by tools/install.py from the
; user's ROMs, in the install's data directory). The effects bank goes in
; chip RAM if it fits (Paula never reads it, the decoder reads little).
;
; Music is loaded as it's needed: a command for a piece not in memory sets
; snd_want (src/sound.s), and the renderer's thread, between redraws
; (whd_idle), finds the piece room in what's left of the chip and fast RAM,
; dropping the pieces started longest ago if it must (never the one
; playing), loads it and hands it to the sound player. A load can mean
; WHDLoad going back to the OS for the file, so the blitter's queue is
; finished and the sounds stopped first (hush).
;
; High scores: the game copies its table from the program ($0F0A) at boot,
; so a saved table (highscores, 160 bytes) is loaded over those defaults.
; Every second whd_idle looks at the table in work RAM ($FF8ED8); when it
; has changed and then stayed the same for five looks, it's saved. Quitting
; (the quit key, F10 unless WHDLoad's QuitKey says otherwise) saves it too.
;
; Custom1=1 (a tooltype, or the splash window's gadget) turns off the
; one-button jump scheme (src/input.s).
;
; -DWHDTEST=n (a test build, with -DAUTOPLAY) saves whdtest.bin at tick n:
; the music areas and pieces, a log of the loads, the sound player's counts,
; the screens shown over the last 500 ticks and the high-score table
; (tools/whdtest.py). It also sends music commands of its own (wt_script),
; and at tick 1000 renames the top score SAVETEST, to be saved; with
; -DQUITAT=t, QUITTEST, and it quits at tick t, as the quit key would.
;
; Build: scripts/whdload.sh

WHDLOAD		= 1

	include	"whdload.i"

	ifd	WHDTEST
LOG_SIZE	= 64			; events: tick, kind, command, address
LOG_WANT	= 1			; a load starts
LOG_LOADED	= 2			; ... done
LOG_DROP	= 3			; a piece dropped for room
LOG_NOROOM	= 4			; no room even so
LOG_SAVE	= 5			; the scores saved
WLOG	macro				; kind, command (word), address (long)
	movem.l	d0/a0,-(sp)
	move.w	wt_n(pc),d0
	cmp.w	#LOG_SIZE,d0
	bhs.s	.wl\@
	addq.w	#1,wt_n
	lsl.w	#3,d0
	lea	wt_log(pc),a0
	add.w	d0,a0
	move.w	ticks(pc),(a0)+
	move.b	#\1,(a0)+
	move.b	\2,(a0)+
	move.l	\3,(a0)
.wl\@:	movem.l	(sp)+,d0/a0
	endm
	else
WLOG	macro
	endm
	endif

HS_TABLE	= $0ed8			; the high-score table in work RAM
HS_DEFAULTS	= $0f0a			; ... its defaults in the program
HS_SIZE		= 160			; ten entries of 16 bytes
HS_CHECK	= 50			; vertical blanks between looks at it
HS_STEADY	= 5			; looks the same before it's saved
MEM_ALIGN	= 16
NAREAS		= 2			; music areas: chip, fast

	section	code,code_f

; From the slave: a0 = resload, a1-a2 = free chip RAM (start, end), a3-a4 =
; free fast RAM (start, end), d0.b = the quit key. Supervisor mode.
start:
	move.l	a0,resload
	movem.l	a1-a4,chip_lo
	move.b	d0,key_quit
	move.l	a0,a2
	move.l	#WCPUF_Base_NC|WCPUF_Exp_CB|WCPUF_IC|WCPUF_DC,d0
	move.l	#WCPUF_Base|WCPUF_Exp|WCPUF_IC|WCPUF_DC,d1
	jsr	resload_SetCPU(a2)
	clr.l	-(sp)				; Custom1: no one-button jump
	clr.l	-(sp)
	pea	WHDLTAG_CUSTOM1_GET
	move.l	sp,a0
	jsr	resload_Control(a2)
	tst.l	4(sp)
	beq.s	.scheme
	move.b	#1,input_scheme
.scheme:
	lea	12(sp),sp

	; --- memory ---------------------------------------------------------
	lea	regions(pc),a3
	moveq	#NREGIONS-1,d7
.alloc:	move.l	4(a3),d0
	bsr	fastmem
	move.l	d0,8(a3)
	lea	12(a3),a3
	dbf	d7,.alloc
	move.l	#$40000,d0			; PF1 tiles (256 KB)
	bsr	fastmem
	move.l	d0,r_tiles1
	move.l	#L_SIZE,d0
	bsr	fastmem
	move.l	d0,r_layer1
	move.l	#$20000,d0			; PF2 tiles (128 KB)
	bsr	fastmem
	move.l	d0,r_tiles2
	move.l	#L2_SIZE,d0
	bsr	fastmem
	move.l	d0,r_layer2
	move.l	#M_SIZE,d0
	bsr	fastmem
	move.l	d0,r_mask1
	move.l	#$80000,d0			; sprite cells (512 KB)
	bsr	fastmem
	move.l	d0,r_sprgfx
	move.l	#$20000,d0			; characters (128 KB)
	bsr	fastmem
	move.l	d0,r_chars
	move.l	#R_SIZE,d0
	bsr	chipmem
	move.l	d0,r_display
	move.l	#R_SIZE,d0
	bsr	chipmem
	move.l	d0,r_screens
	move.l	#R_SIZE,d0
	bsr	chipmem
	move.l	d0,r_screens+4
	move.l	#SPR_SLOTS*SPR_SLOT,d0
	bsr	chipmem
	move.l	d0,r_sprcache

	; --- files ----------------------------------------------------------
	lea	progname(pc),a0
	move.l	regions+8(pc),a1
	bsr	loadfile
	lea	tilesname(pc),a0
	move.l	r_tiles1(pc),a1
	bsr	loadfile
	lea	tiles2name(pc),a0
	move.l	r_tiles2(pc),a1
	bsr	loadfile
	lea	spritesname(pc),a0
	move.l	r_sprgfx(pc),a1
	bsr	loadfile
	lea	charsname(pc),a0
	move.l	r_chars(pc),a1
	bsr	loadfile
	lea	sfxname(pc),a0			; no sfx.bin: no sound
	bsr	filesize
	beq.s	.nosfx
	move.l	d0,d2
	move.l	chip_hi(pc),d1			; chip RAM if it fits
	sub.l	chip_lo(pc),d1
	sub.l	#MEM_ALIGN,d1
	cmp.l	d1,d0
	bhi.s	.sfxfast
	bsr	chipmem
	bra.s	.sfxload
.sfxfast:
	bsr	fastmem
.sfxload:
	move.l	d0,sfxbank
	lea	sfxname(pc),a0
	move.l	d0,a1
	bsr	loadfile
	bsr	mus_init
.nosfx:

	; --- the program: relocated (its table in the free fast RAM) --------
	lea	relname(pc),a0
	bsr	filesize
	move.l	d0,d2
	moveq	#0,d0
	bsr	fastmem				; (where the free RAM starts)
	move.l	d0,a3
	add.l	d0,d2
	cmp.l	fast_hi(pc),d2
	bhi	nomem
	lea	relname(pc),a0
	move.l	a3,a1
	bsr	loadfile
	move.l	a3,a0
	bsr	game_prepare
	bne	badprog
	bsr	hs_load
	move.l	resload(pc),a2
	jsr	resload_FlushCache(a2)

	ifd	WHDTEST
	movem.l	fast_lo(pc),d0-d1
	movem.l	d0-d1,wt_mem
	movem.l	chip_lo(pc),d0-d1
	movem.l	d0-d1,wt_mem+8
	endif
	moveq	#0,d0				; the music: what's left
	bsr	chipmem
	move.l	d0,mus_areas
	move.l	chip_hi(pc),mus_areas+4
	moveq	#0,d0
	bsr	fastmem
	move.l	d0,mus_areas+8
	move.l	fast_hi(pc),mus_areas+12

	lea	CUSTOM,a5			; take over
	move.w	#$7fff,INTENA(a5)
	move.w	#$7fff,INTREQ(a5)
	move.w	#$7fff,INTREQ(a5)
	move.w	#$7fff,DMACON(a5)
	clr.l	vecbase				; (WHDLoad passes them on)
	bra	game_run

; d0 = bytes of fast (chip) RAM: returns d0 = their address. Not enough:
; WHDLoad ends with a message.
fastmem:
	lea	fast_lo(pc),a0
	bra.s	getmem
chipmem:
	lea	chip_lo(pc),a0
getmem:	move.l	(a0),d1
	add.l	#MEM_ALIGN-1,d1
	and.w	#-MEM_ALIGN,d1
	add.l	d1,d0
	cmp.l	4(a0),d0			; (the end, next)
	bhi.s	nomem
	move.l	d0,(a0)
	move.l	d1,d0
	rts

nomem:	pea	nomemmsg(pc)
	bra.s	fail
badprog:
	pea	badmsg(pc)
fail:	move.l	(sp)+,d0
	clr.l	-(sp)
	move.l	d0,-(sp)
	pea	TDREASON_FAILMSG
	move.l	resload(pc),-(sp)
	addq.l	#resload_Abort,(sp)
	rts

; Load file a0 to a1 (WHDLF_NoError: a failure ends the program).
; Returns d0 = its size. Uses d1/a0-a1.
loadfile:
	move.l	a2,-(sp)
	move.l	resload(pc),a2
	jsr	resload_LoadFile(a2)
	move.l	(sp)+,a2
	rts

; d0 = the size of file a0, 0 (Z set) if there is none. Uses d1/a0-a1.
filesize:
	move.l	a2,-(sp)
	move.l	resload(pc),a2
	jsr	resload_GetFileSize(a2)
	move.l	(sp)+,a2
	tst.l	d0
	rts

; Before a file access, which can take the machine to the OS for a while:
; the blitter's queue finished, the sounds stopped. Returns d0 = the music
; to start again afterwards (0: none).
hush:	bsr	render_drain
	bra	sound_hush

; --- music -------------------------------------------------------------

; Note each piece's size (0: no file), and mark the ones there are as to
; be loaded.
mus_init:
	moveq	#0,d7
.piece:	move.w	d7,d0
	bsr	musname
	bsr	filesize
	add.l	#MEM_ALIGN-1,d0
	and.w	#-MEM_ALIGN,d0
	lea	mus_size(pc),a0
	move.l	d0,(a0,d7.w*4)
	beq.s	.none
	moveq	#1,d0
.none:	lea	music(pc),a0
	move.l	d0,(a0,d7.w*4)
	addq.w	#1,d7
	cmp.w	#MUSIC_PIECES,d7
	bne.s	.piece
	rts

; a0 = the file name of piece d0.w (0-12: commands $31-$3D). Uses d1.
musname:
	lea	musfile+3(pc),a0		; "musNN.bin"
	add.w	#FIRST_MUSIC,d0
	move.b	d0,d1
	lsr.b	#4,d1
	add.b	#'0',d1
	move.b	d1,(a0)+
	and.b	#$f,d0
	add.b	#'0',d0
	cmp.b	#'9',d0
	bls.s	.dig
	add.b	#'a'-'9'-1,d0
.dig:	move.b	d0,(a0)
	lea	musfile(pc),a0
	rts

; The renderer's thread, between redraws (SR $2000): a piece of music to
; load, and the high scores to look at.
whd_idle:
	movem.l	d0-d7/a0-a6,-(sp)
	ifd	WHDTEST
	tst.l	wt_start			; the screens shown over the last
	bne.s	.t0				; 500 ticks
	cmp.w	#WHDTEST-500,ticks
	blo.s	.t0
	move.l	r_vbl(pc),wt_start
	move.l	r_swaps(pc),wt_start+4
.t0:	tst.b	wt_done
	bne.s	.t1
	cmp.w	#WHDTEST,ticks
	blo.s	.t1
	st	wt_done
	bsr	wt_save
.t1:
	endif
	tst.w	snd_want
	beq.s	.scores
	bsr.s	mus_load
.scores:
	move.l	r_vbl(pc),d0
	sub.l	hs_vbl(pc),d0
	cmp.l	#HS_CHECK,d0
	blo.s	.done
	move.l	r_vbl(pc),hs_vbl
	bsr	hs_check
.done:	movem.l	(sp)+,d0-d7/a0-a6
	rts

; Load the piece the sound player wants (snd_want), if it still has to be.
mus_load:
	move.w	snd_want(pc),d6			; d6 = its command
	moveq	#0,d5
	move.w	d6,d5
	beq	.done
	sub.w	#FIRST_MUSIC,d5			; d5 = the piece
	lea	snd_music,a4
	cmp.l	#1,(a4,d5.w*4)
	bne	.done				; (in already: it starts soon)
	lea	mus_size(pc),a0
	move.l	(a0,d5.w*4),d4
	WLOG	LOG_WANT,d6,d4
.place:	bsr	mus_place
	bne	.got
	bsr	mus_drop
	bne	.place
	WLOG	LOG_NOROOM,d6,d4
	move.w	sr,-(sp)			; no room even so: it stays
	move.w	#$2700,sr			; silent
	clr.l	(a4,d5.w*4)
	cmp.w	snd_want(pc),d6
	bne	.nw
	clr.w	snd_want
.nw:	move.w	(sp)+,sr
.done:	rts
.got:	move.l	d0,d7				; d7 = where
	bsr	hush
	move.w	d0,d3				; (a piece started meanwhile)
	move.w	d5,d0
	bsr	musname
	move.l	d7,a1
	bsr	loadfile
	move.w	sr,-(sp)
	move.w	#$2700,sr
	lea	mus_addr(pc),a0
	move.l	d7,(a0,d5.w*4)
	move.l	d7,(a4,d5.w*4)
	move.w	d6,snd_ready
	tst.w	d3
	beq	.go
	move.w	d3,snd_ready
.go:	move.w	(sp)+,sr
	WLOG	LOG_LOADED,d6,d7
	rts

; d0 = room for d4 bytes in the music areas, clear of the pieces loaded
; (0, Z set: none).
mus_place:
	movem.l	d1-d3/d5/a0-a2,-(sp)
	lea	mus_areas(pc),a2
	moveq	#NAREAS-1,d5
.area:	move.l	(a2),d0				; d0 = where to try
.try:	move.l	d0,d1
	add.l	d4,d1				; d1 = its end
	cmp.l	4(a2),d1
	bhi.s	.next
	lea	mus_addr(pc),a0
	lea	mus_size(pc),a1
	moveq	#MUSIC_PIECES-1,d3
.piece:	move.l	(a0)+,d2			; a piece in the way?
	beq.s	.clear
	cmp.l	d1,d2
	bhs.s	.clear
	add.l	(a1),d2
	cmp.l	d0,d2
	bls.s	.clear
	move.l	d2,d0				; yes: try after it
	bra.s	.try
.clear:	addq.l	#4,a1
	dbf	d3,.piece
	bra.s	.out
.next:	addq.l	#8,a2
	dbf	d5,.area
	moveq	#0,d0
.out:	movem.l	(sp)+,d1-d3/d5/a0-a2
	tst.l	d0
	rts

; Drop the loaded piece started longest ago, of those in an area big enough
; for d4 bytes, not the one playing or about to: it's to be loaded again.
; Returns Z set if there was none.
mus_drop:
	movem.l	d1-d3/d5/a0-a3,-(sp)
	move.w	sr,-(sp)
	move.w	#$2700,sr
	lea	mus_addr(pc),a0
	lea	snd_used,a1
	lea	snd_chans+MUSIC_CH*ch_size,a2
	moveq	#-1,d2				; the oldest start so far
	moveq	#-1,d3				; ... its piece
	moveq	#0,d1
.piece:	tst.l	(a0,d1.w*4)
	beq.s	.next
	move.w	d1,d0
	add.w	#FIRST_MUSIC,d0
	cmp.w	snd_ready(pc),d0
	beq.s	.next
	tst.w	ch_state(a2)
	beq.s	.free
	cmp.w	ch_cmd(a2),d0
	beq.s	.next
.free:	lea	mus_areas(pc),a3		; in an area big enough?
	moveq	#NAREAS-1,d5
.area:	move.l	(a0,d1.w*4),d0
	cmp.l	(a3),d0
	blo.s	.narea
	cmp.l	4(a3),d0
	bhs.s	.narea
	move.l	4(a3),d0
	sub.l	(a3),d0
	cmp.l	d4,d0
	bhs.s	.big
.narea:	addq.l	#8,a3
	dbf	d5,.area
	bra.s	.next
.big:	cmp.l	(a1,d1.w*4),d2
	bls.s	.next
	move.l	(a1,d1.w*4),d2
	move.w	d1,d3
.next:	addq.w	#1,d1
	cmp.w	#MUSIC_PIECES,d1
	bne.s	.piece
	moveq	#0,d0
	tst.w	d3
	bmi.s	.out
	ifd	WHDTEST
	move.w	d3,d1
	add.w	#FIRST_MUSIC,d1
	move.l	(a0,d3.w*4),d2
	WLOG	LOG_DROP,d1,d2
	endif
	clr.l	(a0,d3.w*4)
	lea	snd_music,a0
	moveq	#1,d0
	move.l	d0,(a0,d3.w*4)
.out:	move.w	(sp)+,sr
	movem.l	(sp)+,d1-d3/d5/a0-a3
	tst.l	d0
	rts

; --- high scores -------------------------------------------------------

; A saved table, if there is one, over the program's defaults; both copies
; start as what the game will start with.
hs_load:
	lea	hsname(pc),a0
	bsr	filesize
	cmp.l	#HS_SIZE,d0
	bne.s	.keep
	lea	hsname(pc),a0
	move.l	regions+8(pc),a1
	add.l	#HS_DEFAULTS,a1
	bsr	loadfile
.keep:	move.l	regions+8(pc),a0
	add.l	#HS_DEFAULTS,a0
	lea	hs_seen(pc),a1
	bsr.s	hs_copy
	lea	hs_seen(pc),a0
	lea	hs_saved(pc),a1
	; (on into hs_copy)

; Copy the table at a0 to a1. Uses d0/a0-a1.
hs_copy:
	moveq	#HS_SIZE/4-1,d0
.l:	move.l	(a0)+,(a1)+
	dbf	d0,.l
	rts

; Compare the tables at a0 and a1: Z set if they're the same. Uses d0-d1/a0-a1.
hs_same:
	moveq	#HS_SIZE/4-1,d0
.l:	move.l	(a0)+,d1
	cmp.l	(a1)+,d1
	dbne	d0,.l
	rts

; A look at the table in work RAM: changed, or the same for HS_STEADY looks
; (then saved, if it isn't what was saved last).
hs_check:
	move.l	regions+4*12+8(pc),a0
	lea	HS_TABLE(a0),a0
	lea	hs_seen(pc),a1
	move.l	a0,-(sp)
	bsr.s	hs_same
	move.l	(sp)+,a0
	beq.s	.same
	lea	hs_seen(pc),a1
	bsr.s	hs_copy
	clr.w	hs_steady
	rts
.same:	addq.w	#1,hs_steady
	cmp.w	#HS_STEADY,hs_steady
	bne.s	.done
	lea	hs_seen(pc),a0			; (not saved yet?)
	lea	hs_saved(pc),a1
	bsr.s	hs_same
	beq.s	.done
	bsr	hush
	move.w	d0,-(sp)
	bsr.s	hs_save
	move.w	(sp)+,d0
	beq.s	.done
	move.w	d0,snd_ready
.done:	rts

; Save hs_seen if it differs from what was saved last and looks like a
; table (a name in its first entry).
hs_save:
	lea	hs_seen(pc),a0
	lea	hs_saved(pc),a1
	bsr.s	hs_same
	beq.s	.done
	tst.b	hs_seen
	beq.s	.done
	move.l	#HS_SIZE,d0
	lea	hsname(pc),a0
	lea	hs_seen(pc),a1
	move.l	resload(pc),a2
	jsr	resload_SaveFile(a2)
	lea	hs_seen(pc),a0
	lea	hs_saved(pc),a1
	bsr	hs_copy
	WLOG	LOG_SAVE,#0,#0
.done:	rts

; The quit key (from the level 6 interrupt): everything stopped, the scores
; saved if they changed, back to WHDLoad.
quit:	move.w	#$2700,sr
	lea	CUSTOM,a5
	move.w	#$7fff,INTENA(a5)
	bsr	sound_exit
	tst.w	DMACONR(a5)
.blit:	btst	#14,DMACONR(a5)			; (a blit may be running)
	bne.s	.blit
	move.w	#$2000,sr			; (WHDLoad may need the OS)
	move.l	regions+4*12+8(pc),a0
	lea	HS_TABLE(a0),a0
	lea	hs_seen(pc),a1
	bsr	hs_copy
	bsr	hs_save
	pea	TDREASON_OK
	move.l	resload(pc),-(sp)
	addq.l	#resload_Abort,(sp)
	rts

	ifd	WHDTEST
; whdtest.bin: "RCW1", ticks (long), vertical blanks and screens shown over
; the last 500 ticks (longs), the music areas (4 longs), each piece's size
; and address (13 longs each), the sound player's counts (2 longs), the
; free fast and chip RAM's start and end as carved (4 longs), the tick
; each piece last started on (13 longs: snd_ticks, from 1), the log's
; length (word) and its events (8 bytes each: tick.w, kind.b, command.b,
; address or size.l, LOG_SIZE of them), then the high-score table.
wt_save:
	move.l	r_vbl(pc),d0
	sub.l	d0,wt_start
	neg.l	wt_start
	move.l	r_swaps(pc),d0
	sub.l	d0,wt_start+4
	neg.l	wt_start+4
	moveq	#0,d0
	move.w	ticks(pc),d0
	move.l	d0,wt_ticks
	lea	wt_buf,a1
	lea	wt_head(pc),a0
	move.w	#wt_end-wt_head-1,d0
.c:	move.b	(a0)+,(a1)+
	dbf	d0,.c
	lea	mus_areas(pc),a0
	moveq	#4+2*MUSIC_PIECES-1,d0
.m:	move.l	(a0)+,(a1)+
	dbf	d0,.m
	move.l	snd_stats(pc),(a1)+
	move.l	snd_stats+4(pc),(a1)+
	lea	wt_mem(pc),a0
	moveq	#4-1,d0
.f:	move.l	(a0)+,(a1)+
	dbf	d0,.f
	lea	snd_used,a0
	moveq	#MUSIC_PIECES-1,d0
.u:	move.l	(a0)+,(a1)+
	dbf	d0,.u
	move.w	wt_n(pc),(a1)+
	lea	wt_log(pc),a0
	move.w	#LOG_SIZE*2-1,d0
.l:	move.l	(a0)+,(a1)+
	dbf	d0,.l
	move.l	regions+4*12+8(pc),a0		; the high scores
	lea	HS_TABLE(a0),a0
	bsr	hs_copy
	bsr	hush
	move.l	a1,d0
	sub.l	#wt_buf,d0
	lea	wt_name(pc),a0
	lea	wt_buf,a1
	move.l	resload(pc),a2
	jsr	resload_SaveFile(a2)
	rts

; From autoplay (the level 6 interrupt): music commands into the game's
; sound queue at fixed ticks, to try the loading: a big piece that needs
; another dropped, the continue tune that needs the big one dropped,
; jingles, the big one again, and a piece stopped in the same tick.
wt_inject:
	movem.l	d0-d1/a0-a1,-(sp)
	lea	wt_script(pc),a1
.next:	move.w	(a1)+,d1
	beq.s	.done
	move.w	(a1)+,d0
	cmp.w	ticks(pc),d1
	bne.s	.next
	move.l	regions+3*12+8(pc),a0
	add.l	#IO_SOUND,a0
	moveq	#0,d1
	move.b	(a0),d1
	move.b	d0,2(a0,d1.w)
	addq.b	#1,d1
	and.b	#SND_QLEN-1,d1
	move.b	d1,(a0)
	bra.s	.next
.done:	cmp.w	#1000,ticks			; a new top name
	bne.s	.named
	move.l	regions+4*12+8(pc),a0
	lea	HS_TABLE(a0),a0
	move.l	wt_top(pc),(a0)
	move.l	wt_top+4(pc),4(a0)
.named:
	ifd	QUITAT
	cmp.w	#QUITAT,ticks
	beq	quit
	endif
	movem.l	(sp)+,d0-d1/a0-a1
	rts

	ifd	QUITAT
wt_top:		dc.b	"QUITTEST"
	else
wt_top:		dc.b	"SAVETEST"
	endif
wt_script:	dc.w	1500,$37,1800,$3d,2100,$3c,2200,$37,2600,$38,2700,$3b
		dc.w	2900,$3a,2900,$01,0

wt_head:	dc.b	"RCW1"
wt_ticks:	dc.l	0
wt_start:	dc.l	0,0		; r_vbl, r_swaps 500 ticks before
wt_end:
wt_mem:		dc.l	0,0,0,0		; free fast, chip as carved
wt_n:		dc.w	0
wt_log:		ds.b	LOG_SIZE*8
wt_done:	dc.b	0
wt_name:	dc.b	"whdtest.bin",0
	even
	endif

resload:	dc.l	0
chip_lo:	dc.l	0		; free chip RAM: start, end
chip_hi:	dc.l	0
fast_lo:	dc.l	0		; free fast RAM: start, end
fast_hi:	dc.l	0
mus_areas:	dc.l	0,0,0,0		; music areas: start, end
mus_size:	ds.l	MUSIC_PIECES	; each piece's bytes (0: no file)
mus_addr:	ds.l	MUSIC_PIECES	; where it's loaded (0: not)
hs_vbl:		dc.l	0		; r_vbl at the last look at the scores
hs_steady:	dc.w	0		; looks they've been the same
hs_seen:	ds.b	HS_SIZE		; the table at the last look
hs_saved:	ds.b	HS_SIZE		; ... as last saved (or loaded)

progname:	dc.b	"maincpu.bin",0
relname:	dc.b	"maincpu.rel",0
tilesname:	dc.b	"tiles1.bpl",0
tiles2name:	dc.b	"tiles2.bpl",0
spritesname:	dc.b	"sprites.bpl",0
charsname:	dc.b	"char.bpl",0
sfxname:	dc.b	"sfx.bin",0
musfile:	dc.b	"musNN.bin",0
hsname:		dc.b	"highscores",0
nomemmsg:	dc.b	"Not enough memory",0
badmsg:		dc.b	"maincpu.bin is not the program this build expects:",10
		dc.b	"run tools/install.py again",0
	even

	include	"game.s"

	ifd	WHDTEST
	section	wtbss,bss_f
wt_buf:		ds.b	1024
	endif
