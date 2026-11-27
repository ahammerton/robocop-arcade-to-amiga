; Patches to the arcade 68000 program, applied by tools/patch.py.
;
; Each ORG block replaces code at that address in the user's ROM image (ROM
; set robocop, checked by SHA1 before patching). New code goes in the free
; space after the 256 KB ROM, at PATCH_AREA. Only this source ships; the game
; code itself never does. Patch table and reasons: docs/PROTECTION.md.
;
; Every absolute address is written as (addr).l: the loader relocates
; 32-bit fields only, and tools/patch.py rejects 16-bit absolute operands.
;
; Build: vasmm68k_mot -m68000 -Fsrec -s28 -o patches.s28 patches.s

PATCH_AREA	equ	$40000

DEM01		equ	$180000		; shared RAM (odd bytes) / port buffer
PROT_BLOCK	equ	$d772		; protection program in the ROM (HuC $2202)
RECORDS		equ	$ff983c		; the game's object records (shared $12 on)
STEPS		equ	$d7bf		; update-step table in that program (HuC $224f)
STEP_JUMPS	equ	$3f38		; the game's own jump table for those steps
LAST_STEP	equ	2
SND_QUEUE	equ	$30c100		; sound command queue (I/O region)
SND_QLEN	equ	16

; --- Boot: the program upload and handshake (called from $1c8) ----------
; Keep the shared-RAM clear at $1c8, then report the chip as ready instead
; of uploading the program and waiting for it to answer.
		org	$1ce
		move.b	#1,(DEM01+1).l
		rts

; --- Presence check: $80 out, wait for $81 back --------------------------
		org	$35a6
		bra.s	$35b8

; --- Update dispatcher: the chip fed these steps one at a time -----------
		org	$3eee
		jmp	(dispatch).l

; --- Collision / damage: the mailbox write that started the chip --------
		org	$7630
		jsr	(collide).l

; --- ... and the loops copying the 1,200 bytes of object records to the
; shared RAM ($75AE) and back ($7638): prot_collide reads and writes the
; game's own copy (RECORDS). The header bytes are still copied.
		org	$761c
		bra.s	$7628
		org	$767c
		rts

; --- Sound commands: the five writes to the 6502's latch ($30C014) --------
; Each goes into a queue in the I/O region instead, which the Amiga's sound
; player (src/sound.s) empties every tick, so two commands in one frame are
; both heard.
		org	$1362
		jsr	(snd_05).l
		nop
		org	$1498
		jsr	(snd_01).l
		nop
		org	$14b8
		jsr	(snd_04).l
		nop
		org	$14d8
		jsr	(snd_c0).l
		nop
		org	$19c6
		jsr	(snd_queue).l

; --- New code ------------------------------------------------------------
		org	PATCH_AREA

; Walk the step table and call each step's routine, as the chip did.
dispatch:	movem.l	d0/a0,-(sp)
		lea	(STEPS).l,a0
.next:		moveq	#0,d0
		move.b	(a0)+,d0
		movem.l	d0/a0,-(sp)
		lsl.w	#2,d0
		lea	(STEP_JUMPS).l,a0
		movea.l	(a0,d0.w),a0
		jsr	(a0)
		movem.l	(sp)+,d0/a0
		cmp.b	#LAST_STEP,d0
		bne.s	.next
		movem.l	(sp)+,d0/a0
		rts

collide:	movem.l	a0-a2,-(sp)
		lea	(DEM01).l,a0
		lea	(PROT_BLOCK).l,a1
		lea	(RECORDS).l,a2
		bsr	prot_collide
		movem.l	(sp)+,a0-a2
		rts

snd_05:		move.l	d0,-(sp)
		moveq	#$05,d0
		bra.s	snd_const
snd_01:		move.l	d0,-(sp)
		moveq	#$01,d0
		bra.s	snd_const
snd_04:		move.l	d0,-(sp)
		moveq	#$04,d0
		bra.s	snd_const
snd_c0:		move.l	d0,-(sp)
		move.w	#$c0,d0
snd_const:	bsr.s	snd_queue
		move.l	(sp)+,d0
		rts

; Queue the sound command in d0.b: SND_QUEUE+0 is the next slot to write,
; +1 the next to read (the player's), then SND_QLEN bytes. Interrupts are
; masked so the game's main code and its interrupt handler can both send.
snd_queue:	movem.l	d1/a0,-(sp)
		move.w	sr,-(sp)
		or.w	#$0700,sr
		lea	(SND_QUEUE).l,a0
		moveq	#0,d1
		move.b	(a0),d1
		move.b	d0,2(a0,d1.w)
		addq.b	#1,d1
		and.b	#SND_QLEN-1,d1
		move.b	d1,(a0)
		move.w	(sp)+,sr
		movem.l	(sp)+,d1/a0
		rts

		include	"prot.s"
