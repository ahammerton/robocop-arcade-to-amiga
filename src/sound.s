; Sound: the arcade's sound commands played on Paula.
;
; The game's writes to the 6502's command latch are patched (src/patches.s)
; to go into a 16-byte queue in the I/O region; sound_tick, called once
; per arcade frame from the level 6 interrupt, empties it. The banks
; (tools/sfx.py: sfx.bin for the effects and speech, one musNN.bin per
; piece of music) give each command a sound, coded in 4 bits a sample
; (tools/dpcm.py), a Paula period and volume, the arcade channels it takes
; as group bits, and for music a loop. A command first stops every sound on
; its groups, as the 6502 would; the stop commands and the effects that
; only take a channel do just that. Music plays on channel 3 (when there is
; any), an effect on a free one of the others, or the one whose sound
; started first. Commands $C0-$DF set the music's fade (the game fades it
; out before a boss): 1.5 dB a step.
;
; Paula reads chip RAM only, so each channel plays a RING-byte ring in chip
; RAM, looping, and sound_tick keeps it filled, decoding the sound as it
; goes. A sound starts with its channel's DMA off: the ring is filled from
; its start and the DMA goes on at the next tick, so Paula starts at the
; ring's start. From then on the play position is known from the time:
; Paula reads a byte every period / 2 colour clocks, the CIA-B tick is
; TIMER E clocks, and an E clock is 5 colour clocks, so a tick plays
; 5 * TIMER / period bytes (kept in 24.8 fixed point). Each tick writes the
; ring up to LEAD ticks' worth ahead of that position (at most RING - GUARD
; bytes, so it never reaches what Paula is still to play), which spreads
; the work evenly and survives late ticks. Started afresh with each sound,
; the clock can't drift far. When a sound has played out, the channel's
; DMA goes off again; music loops until it is stopped.
;
; sound_init: a0 = sfx.bin (0: no sound), a1 = the queue, a2 = 13 longs:
; the music banks for commands $31-$3D (0: none, 1: to be loaded). Preserves
; all registers, as do sound_tick, sound_hush and sound_exit. Plain 68020
; code; uses CUSTOM, DMACON, TIMER (src/game.s) and CIAA_PRA (src/input.s).
;
; Music loaded as it's needed (src/whdload.s): a command for a piece still
; to be loaded stops the music as usual and sets snd_want. The front end
; loads it, puts the bank in snd_music and the command in snd_ready, and the
; next tick starts it if it's still wanted (no later command for the music's
; group came in the meantime). snd_used has the tick each piece last
; started, for choosing what to drop.

	ifd	WHDLOAD
	section	code,code_f		; (the slave puts these in ExpMem)
	else
	section	code,code
	endif

AUD0LC		= $0a0			; then LEN $a4, PER $a6, VOL $a8; $10 a channel
SFX_COMMANDS	= $50			; entries in sfx.bin
BANK_TABLES	= 8			; the delta tables (16 x 16 bytes)
BANK_ENTRIES	= 8+256			; then 20 bytes an entry:
E_OFFSET	= 0
E_SAMPLES	= 4
E_LOOP		= 8			; -1: none
E_PERIOD	= 12
E_VOLUME	= 14
E_GROUPS	= 16
BLOCK		= 64			; samples in a coded block
BLOCK_BYTES	= 34
FIRST_MUSIC	= $31
MUSIC_PIECES	= 13
MUSIC_CH	= 3
FADE		= $c0			; $C0-$DF: the music's fade
SND_QLEN	= 16			; as in src/patches.s
RING		= 2048			; bytes per channel (a power of two)
GUARD		= 64			; bytes kept clear of the play position
LEAD		= 4			; ticks written ahead
NCHAN		= 4

		rsreset
ch_src		rs.l	1		; next byte of the coded sound
ch_left		rs.l	1		; samples to decode before its end
ch_pos		rs.l	1		; bytes played since the start, 24.8
ch_step		rs.l	1		; bytes played per tick, 24.8
ch_wr		rs.l	1		; bytes written to the ring since the start
ch_end		rs.l	1		; samples + GUARD; looping: $7fffffff
ch_lead		rs.l	1		; bytes written ahead of the play position
ch_age		rs.l	1		; the tick it was started on
ch_loopsrc	rs.l	1		; the loop's first block (0: no loop)
ch_looplen	rs.l	1		; samples from there to the end
ch_tab		rs.l	1		; the current block's table
ch_blk		rs.w	1		; samples left in the current block
ch_pred		rs.w	1		; the last sample (low byte)
ch_groups	rs.w	1		; (bit 8: the music)
ch_state	rs.w	1		; CH_FREE, CH_START, CH_PLAY
ch_cmd		rs.w	1		; the command (for tests)
ch_vol		rs.w	1		; the bank's volume (before a fade)
ch_size		rs.b	0

CH_FREE		= 0
CH_START	= 1			; ring filled, DMA on at the next tick
CH_PLAY		= 2

	xdef	sound_init
	xdef	sound_tick
	xdef	sound_exit
	xdef	snd_stats
	xdef	sound_hush
	xdef	snd_want
	xdef	snd_ready

sound_init:
	movem.l	d0/a0/a3,-(sp)
	move.l	a0,snd_bank
	move.l	a1,snd_queue
	move.w	#$000f,CUSTOM+DMACON		; audio DMA off
	lea	CUSTOM+AUD0LC,a0
	moveq	#NCHAN-1,d0
.ch:	clr.w	8(a0)				; volume 0
	lea	$10(a0),a0
	dbf	d0,.ch
	lea	snd_chans,a0
	move.w	#NCHAN*ch_size/2-1,d0
.clr:	clr.w	(a0)+
	dbf	d0,.clr
	lea	snd_music,a0			; the music, and a channel for it
	move.l	a2,a3
	move.w	#NCHAN,snd_nfx
	moveq	#MUSIC_PIECES-1,d0
.mus:	move.l	(a3)+,(a0)+
	beq.s	.none
	move.w	#NCHAN-1,snd_nfx
.none:	dbf	d0,.mus
	clr.w	snd_fade
	bsr	snd_mkpairs
	move.b	CIAA_PRA,d0			; the audio filter (the power LED)
	and.b	#2,d0				; off for the arcade's brightness;
	move.b	d0,snd_filter			; put back by sound_exit
	bset	#1,CIAA_PRA
	movem.l	(sp)+,d0/a0/a3
	rts

; Stop every sound, before the machine goes back to the OS for a while (a
; WHDLoad file access): the rings would play on, or restart out of step.
; Returns d0 = the music's command if music was playing (0: none), now
; wanted again: put it in snd_ready afterwards to start it afresh.
sound_hush:
	movem.l	d7/a2,-(sp)
	move.w	sr,-(sp)
	move.w	#$2700,sr
	moveq	#0,d0
	lea	snd_chans+MUSIC_CH*ch_size,a2
	cmp.w	#MUSIC_CH,snd_nfx
	bne.s	.stop
	tst.w	ch_state(a2)
	beq.s	.stop
	move.w	ch_cmd(a2),d0
.stop:	move.w	d0,-(sp)
	lea	snd_chans,a2
	moveq	#0,d7
.ch:	bsr	snd_off
	lea	ch_size(a2),a2
	addq.w	#1,d7
	cmp.w	#NCHAN,d7
	bne.s	.ch
	move.w	(sp)+,d0
	beq.s	.done
	move.w	d0,snd_want
.done:	move.w	(sp)+,sr
	movem.l	(sp)+,d7/a2
	tst.l	d0
	rts

sound_exit:
	move.w	#$000f,CUSTOM+DMACON
	bclr	#1,CIAA_PRA
	tst.b	snd_filter
	beq.s	.done
	bset	#1,CIAA_PRA
.done:	rts

sound_tick:
	tst.l	snd_bank
	beq	.none
	movem.l	d0-d7/a0-a5,-(sp)
	lea	CUSTOM,a5
	addq.l	#1,snd_ticks

	; --- the clock: last tick's starts go on, the others move on -----
	lea	snd_chans,a2
	moveq	#0,d7
.clock:	move.w	ch_state(a2),d0
	beq.s	.cnext
	subq.w	#CH_START,d0
	bne.s	.moved
	move.w	#$8000,d0			; DMA on: Paula starts the ring
	bset	d7,d0
	move.w	d0,DMACON(a5)
	move.w	#CH_PLAY,ch_state(a2)
	bra.s	.cnext
.moved:	move.l	ch_step(a2),d0
	add.l	d0,ch_pos(a2)
	move.l	ch_pos(a2),d0
	lsr.l	#8,d0
	cmp.l	ch_end(a2),d0			; played out (and GUARD more): off
	blo.s	.cnext
	bsr	snd_off
.cnext:	lea	ch_size(a2),a2
	addq.w	#1,d7
	cmp.w	#NCHAN,d7
	bne.s	.clock

	; --- new commands ----------------------------------------------------
	move.l	snd_queue(pc),a0
	moveq	#0,d1
.queue:	move.b	1(a0),d1			; read
	cmp.b	(a0),d1				; write
	beq.s	.qdone
	moveq	#0,d0
	move.b	2(a0,d1.w),d0
	addq.l	#1,snd_stats
	addq.b	#1,d1
	and.b	#SND_QLEN-1,d1
	move.b	d1,1(a0)
	movem.l	d1/a0,-(sp)
	bsr.s	snd_command
	movem.l	(sp)+,d1/a0
	bra.s	.queue
.qdone:
	move.w	snd_ready(pc),d0		; a piece loaded: start it, if
	beq.s	.noready			; it's still wanted
	clr.w	snd_ready
	cmp.w	snd_want(pc),d0
	bne.s	.noready
	bsr	snd_command
.noready:

	; --- top up the rings ------------------------------------------------
	lea	snd_chans,a2
	moveq	#0,d7
.fill:	cmp.w	#CH_PLAY,ch_state(a2)
	bne.s	.fnext
	move.l	ch_pos(a2),d3
	lsr.l	#8,d3
	add.l	ch_lead(a2),d3
	bsr	snd_fill
.fnext:	lea	ch_size(a2),a2
	addq.w	#1,d7
	cmp.w	#NCHAN,d7
	bne.s	.fill

	movem.l	(sp)+,d0-d7/a0-a5
.none:	rts

; Command d0 (from the queue); a5 = CUSTOM. Uses d0-d7/a1-a4.
snd_command:
	cmp.w	#FADE,d0
	blo.s	.sound
	cmp.w	#FADE+32,d0
	bhs	.done
	sub.w	#FADE,d0			; the music's fade
	move.w	d0,snd_fade
	cmp.w	#MUSIC_CH,snd_nfx		; (no music channel)
	bne	.done
	lea	snd_chans+MUSIC_CH*ch_size,a2
	tst.w	ch_state(a2)
	beq	.done
	bsr	snd_volume
	move.w	d0,AUD0LC+MUSIC_CH*16+8(a5)
	bra	.done

.sound:	cmp.w	#SFX_COMMANDS,d0
	bhs	.done
	move.w	d0,d6
	move.l	snd_bank(pc),a4
	mulu	#20,d0
	lea	BANK_ENTRIES(a4,d0.l),a3
	move.w	E_GROUPS(a3),d2			; its groups: stop what plays there
	beq	.done
	btst	#8,d2				; (the music's: a piece still to be
	beq.s	.keep				; loaded isn't wanted any more)
	clr.w	snd_want
.keep:
	lea	snd_chans,a2
	moveq	#0,d7
.stop:	move.w	ch_groups(a2),d1
	and.w	d2,d1
	beq.s	.snext
	bsr	snd_off
.snext:	lea	ch_size(a2),a2
	addq.w	#1,d7
	cmp.w	#NCHAN,d7
	bne.s	.stop

	move.w	d6,d0				; music: its own bank, its channel
	sub.w	#FIRST_MUSIC,d0
	bcs.s	.effect
	cmp.w	#MUSIC_PIECES,d0
	bhs.s	.effect
	lea	snd_music,a4
	move.l	(a4,d0.w*4),d1
	beq	.done
	cmp.l	#1,d1				; still to be loaded: wanted
	bne.s	.inmem
	move.w	d6,snd_want
	bra	.done
.inmem:	lea	snd_used,a4
	move.l	snd_ticks(pc),(a4,d0.w*4)
	move.l	d1,a4
	lea	BANK_ENTRIES(a4),a3
	moveq	#MUSIC_CH,d7
	lea	snd_chans+MUSIC_CH*ch_size,a2
	bra.s	.start

.effect:
	tst.l	E_OFFSET(a3)			; a sound?
	beq	.done
	lea	snd_chans,a2			; a free channel, or the oldest
	moveq	#0,d7				; sound's
	moveq	#-1,d4				; the oldest start so far
	moveq	#0,d5
.pick:	tst.w	ch_state(a2)
	beq.s	.start
	cmp.l	ch_age(a2),d4
	bls.s	.older
	move.l	ch_age(a2),d4
	move.w	d7,d5
.older:	lea	ch_size(a2),a2
	addq.w	#1,d7
	cmp.w	snd_nfx(pc),d7
	bne.s	.pick
	move.w	d5,d7
	move.w	d5,d0
	mulu	#ch_size,d0
	lea	snd_chans,a2
	add.l	d0,a2

	; sound a3 of bank a4 on channel a2 (number d7)
.start:	bsr	snd_off
	move.w	d7,d0				; its registers
	lsl.w	#4,d0
	lea	AUD0LC(a5,d0.w),a1
	move.w	d7,d0
	mulu	#RING,d0
	add.l	#snd_rings,d0
	move.l	d0,(a1)				; AUDxLC
	move.w	#RING/2,4(a1)			; AUDxLEN (words)
	moveq	#0,d1
	move.w	E_PERIOD(a3),d1
	move.w	d1,6(a1)			; AUDxPER
	moveq	#0,d0
	move.b	E_VOLUME(a3),d0
	move.w	d0,ch_vol(a2)
	move.w	d2,ch_groups(a2)
	bsr	snd_volume
	move.w	d0,8(a1)			; AUDxVOL
	move.l	#5*TIMER<<8,d0			; bytes a tick, 24.8
	divu.l	d1,d0
	move.l	d0,ch_step(a2)
	mulu.l	#LEAD,d0			; the lead: LEAD ticks, whole longs
	lsr.l	#8,d0
	addq.l	#3,d0
	and.w	#-4,d0
	cmp.l	#RING-GUARD,d0
	bls.s	.lead
	move.l	#RING-GUARD,d0
.lead:	move.l	d0,ch_lead(a2)
	move.l	a4,d0
	add.l	E_OFFSET(a3),d0
	move.l	d0,ch_src(a2)
	move.l	E_SAMPLES(a3),d1
	move.l	d1,ch_left(a2)
	clr.l	ch_loopsrc(a2)
	move.l	E_LOOP(a3),d4
	bmi.s	.once
	sub.l	d4,d1				; a loop: from block d4 / BLOCK
	move.l	d1,ch_looplen(a2)
	lsr.l	#6,d4				; / BLOCK
	mulu.l	#BLOCK_BYTES,d4
	add.l	d4,d0
	move.l	d0,ch_loopsrc(a2)
	move.l	#$7fffffff,ch_end(a2)
	bra.s	.go
.once:	add.l	#GUARD,d1
	move.l	d1,ch_end(a2)
.go:	clr.w	ch_blk(a2)
	clr.l	ch_pos(a2)
	clr.l	ch_wr(a2)
	move.l	snd_ticks(pc),ch_age(a2)
	move.w	d6,ch_cmd(a2)
	move.w	#CH_START,ch_state(a2)
	addq.l	#1,snd_stats+4
	move.l	ch_lead(a2),d3
	bsr	snd_fill
.done:	rts

; d0.w = channel a2's volume: its bank's, faded if it is the music.
snd_volume:
	move.w	ch_vol(a2),d0
	btst	#0,ch_groups(a2)		; (the high byte: bit 8, the music)
	beq.s	.done
	movem.l	d1/a1,-(sp)
	move.w	snd_fade(pc),d1
	lea	fades(pc),a1
	move.b	(a1,d1.w),d1
	and.w	#$ff,d1
	mulu	d1,d0
	lsr.l	#8,d0
	movem.l	(sp)+,d1/a1
.done:	rts

; Channel a2 (number d7) off: DMA and volume, and free. Uses d0.
snd_off:
	moveq	#0,d0
	bset	d7,d0
	move.w	d0,CUSTOM+DMACON
	move.w	d7,d0
	lsl.w	#4,d0
	move.l	a1,-(sp)
	lea	CUSTOM+AUD0LC,a1
	clr.w	8(a1,d0.w)
	move.l	(sp)+,a1
	clr.w	ch_state(a2)
	clr.w	ch_groups(a2)
	rts

; Write channel a2's (number d7) ring up to d3 bytes from the sound's
; start: the sound, decoded, then silence. Writes multiples of 4 bytes.
; Uses d0/d3.
snd_fill:
	and.w	#-4,d3
	sub.l	ch_wr(a2),d3			; d3 = bytes to write
	ble	.none
	movem.l	d1-d2/d4-d6/a0-a1/a3-a4,-(sp)
	move.w	d7,d0
	mulu	#RING,d0
	lea	snd_rings,a1
	add.l	d0,a1				; a1 = the ring
	move.l	ch_src(a2),a0
	move.l	ch_left(a2),d6
	move.w	ch_blk(a2),d4
	move.w	ch_pred(a2),d2
	move.l	ch_tab(a2),a4
.run:	move.l	ch_wr(a2),d0
	and.l	#RING-1,d0
	lea	(a1,d0.l),a3			; where; up to the ring's end
	move.l	#RING,d5
	sub.l	d0,d5
	cmp.l	d3,d5
	bls.s	.part
	move.l	d3,d5				; d5 = bytes in this run
.part:	add.l	d5,ch_wr(a2)
	sub.l	d5,d3
	move.l	d3,-(sp)
	bsr.s	snd_decode
	move.l	(sp)+,d3
	tst.l	d3
	bne.s	.run
	move.l	a0,ch_src(a2)
	move.l	d6,ch_left(a2)
	move.w	d4,ch_blk(a2)
	move.w	d2,ch_pred(a2)
	move.l	a4,ch_tab(a2)
	movem.l	(sp)+,d1-d2/d4-d6/a0-a1/a3-a4
.none:	rts

; Decode d5 samples (a multiple of 4) to a3: a0 = the coded sound, d6 =
; samples left in it, d4.w = left in the block, d2.b = the last sample,
; a4 = the block's pair table (snd_pairs; all updated). Silence after the
; end, or back to the loop. Uses d0-d1.
snd_decode:
	move.l	d7,-(sp)
.next:	tst.l	d5
	beq	.out
	tst.l	d6
	bne.s	.have
	move.l	ch_loopsrc(a2),d0		; the end: loop, or silence
	beq.s	.quiet
	move.l	d0,a0
	move.l	ch_looplen(a2),d6
	moveq	#0,d4
.have:	tst.w	d4
	bne.s	.inblk
	moveq	#0,d0				; a block: its table and start
	move.b	(a0)+,d0
	lsl.w	#8,d0				; * 512 (snd_pairs)
	add.w	d0,d0
	lea	snd_pairs,a4
	add.l	d0,a4
	move.b	(a0)+,d2
	moveq	#BLOCK,d4
.inblk:	moveq	#0,d1				; d1 = samples now: the least of
	move.w	d4,d1				; the block's, the sound's and
	cmp.l	d6,d1				; the run's
	bls.s	.l1
	move.l	d6,d1
.l1:	cmp.l	d5,d1
	bls.s	.l2
	move.l	d5,d1
.l2:	sub.w	d1,d4
	sub.l	d1,d6
	sub.l	d1,d5
	lsr.w	#2,d1				; four samples (two bytes) to a
	subq.w	#1,d1				; long, so chip RAM gets one
	moveq	#0,d0				; write, not four
.quad:	move.b	(a0)+,d0			; a byte: the first sample is
	move.b	d2,d7				; the last + its first delta,
	add.b	(a4,d0.w),d7			; the second the last + both
	add.b	256(a4,d0.w),d2
	lsl.w	#8,d7
	move.b	d2,d7
	swap	d7
	move.b	(a0)+,d0
	move.b	d2,d7
	add.b	(a4,d0.w),d7
	add.b	256(a4,d0.w),d2
	lsl.w	#8,d7
	move.b	d2,d7
	move.l	d7,(a3)+
	dbf	d1,.quad
	bra	.next
.quiet:	lsr.l	#2,d5
	bra.s	.z1
.z0:	clr.l	(a3)+
.z1:	dbf	d5,.z0
	moveq	#0,d5
.out:	move.l	(sp)+,d7
	rts

; snd_pairs from sfx.bin's delta tables (every bank has the same ones,
; tools/dpcm.py): for each table 512 bytes, for each code byte (two 4-bit
; codes) the first code's delta, then 256 on, the sum of both, so a byte
; decodes with two adds.
snd_mkpairs:
	movem.l	d0-d4/a0-a1,-(sp)
	move.l	snd_bank(pc),a0
	lea	BANK_TABLES(a0),a0
	lea	snd_pairs,a1
	moveq	#16-1,d4			; tables
.tab:	moveq	#0,d0				; code bytes
.byte:	move.w	d0,d1
	lsr.w	#4,d1
	move.b	(a0,d1.w),d2			; the first code's delta
	move.w	d0,d1
	and.w	#$f,d1
	move.b	(a0,d1.w),d3
	add.b	d2,d3				; both
	move.b	d2,(a1,d0.w)
	move.b	d3,256(a1,d0.w)
	addq.w	#1,d0
	cmp.w	#256,d0
	bne.s	.byte
	lea	16(a0),a0
	lea	512(a1),a1
	dbf	d4,.tab
	movem.l	(sp)+,d0-d4/a0-a1
	rts

; The music's fade, 1.5 dB a step: 256 * 10^(-1.5 n / 20), to 255.
fades:	dc.b	255,215,181,152,128,108,91,76,64,54,46,38,32,27,23,19
	dc.b	16,14,11,10,8,7,6,5,4,3,3,2,2,2,1,1

snd_bank:	dc.l	0
snd_queue:	dc.l	0
snd_ticks:	dc.l	0
snd_stats:	dc.l	0,0		; commands taken, sounds started
snd_nfx:	dc.w	NCHAN		; channels for effects (3 with music)
snd_fade:	dc.w	0		; the music's fade step (0-31)
snd_want:	dc.w	0		; a piece to be loaded (its command), 0
snd_ready:	dc.w	0		; ... loaded now, to start
snd_filter:	dc.b	0
		even

	ifd	WHDLOAD
	section	soundbss,bss_f		; (the slave puts these in ExpMem)
	else
	section	soundbss,bss
	endif
snd_chans:	ds.b	NCHAN*ch_size
snd_music:	ds.l	MUSIC_PIECES
snd_used:	ds.l	MUSIC_PIECES	; snd_ticks when each last started
snd_pairs:	ds.b	16*512

	section	soundchip,bss_c
snd_rings:	ds.b	NCHAN*RING
