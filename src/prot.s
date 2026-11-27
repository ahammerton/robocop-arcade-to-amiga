; RoboCop protection replacement: the HuC6280's collision / damage command.
;
; The arcade 68000 copies the player and object state into the DEM-01 shared
; RAM, writes command 0 to the mailbox and waits for the HuC6280 to clear the
; "done" byte. The port calls prot_collide at the mailbox write instead; it does
; the same work at once. The object records it reads where the game keeps
; them (from $FF983C, one byte for each shared byte from $12 on): the game's
; loops copying the 1,200 bytes there and back are patched out
; (src/patches.s). Behaviour is documented in docs/PROTECTION.md and
; checked against captured arcade calls by tests/prot/run.py.
;
; The hitbox and damage tables are read from the protection program inside the
; user's 68000 ROM (the block the arcade uploads to the HuC6280), so no game
; data lives in this file.
;
; Plain 68000 code: no 68020 instructions or addressing modes.

; Shared RAM, as the 68000 sees it: byte n at offset 2n+1 from the base.
SHOFF		equ	1			; byte n is at SHOFF+2*n

PROT_HUC	equ	$2202			; HuC6280 address the block is loaded to
OBJECT_HITBOXES	equ	$24da			; word per object type -> per-frame lists
PLAYER_HITBOXES	equ	$248a			; word per player hitbox set -> list
DAMAGE		equ	$2335			; byte per object type

S_ENERGY	equ	SHOFF+2*$05
S_PLAYER_SET	equ	SHOFF+2*$06
S_PLAYER_X	equ	SHOFF+2*$07		; big-endian: hi, lo
S_PLAYER_Y	equ	SHOFF+2*$09
S_DONE		equ	SHOFF+2*$04
S_HIT_FLAG	equ	SHOFF+2*$0b
S_DAMAGE_ON	equ	SHOFF+2*$0c
S_DAMAGE_MODE	equ	SHOFF+2*$0d
S_INVULN	equ	SHOFF+2*$0e		; two bytes
S_COUNT		equ	SHOFF+2*$11

; The object records, as bytes (the game's copy, not the shared RAM's).
OBJECTS		equ	30			; records the game copies
RECORD		equ	$28			; object record stride
O_TYPE		equ	$00
O_X		equ	$02
O_Y		equ	$06
O_FRAME		equ	$16
O_STATE		equ	$1f
O_FLAGS		equ	$27

; Little-endian word from the protection block: LEW offset,An,Dn
LEW		macro
		move.b	\1+1(\2),\3
		lsl.w	#8,\3
		move.b	\1(\2),\3
		endm

; Turn a HuC6280 pointer stored at offset(An) into a block address in Am.
; Uses d7. HUCPTR offset,An,Am
HUCPTR		macro
		moveq	#0,d7
		LEW	\1,\2,d7
		movea.l	a1,\3
		adda.l	d7,\3
		suba.w	#PROT_HUC,\3
		endm

		xdef	prot_collide

; In:  a0 = shared RAM base, a1 = protection block (HuC6280 $2202),
;      a2 = the object records (shared bytes $12 on, a byte each)
; Out: shared RAM and records updated as the HuC6280 would leave them;
;      done byte cleared. All registers preserved.
prot_collide:
		movem.l	d0-d7/a2-a6,-(sp)
		movea.l	a2,a5				; the records
		lea	OBJECTS*RECORD(a2),a6

		; Player hitbox list -> a4, position -> d4 (x low word, y high word).
		moveq	#0,d0
		move.b	S_PLAYER_SET(a0),d0
		add.w	d0,d0
		lea	PLAYER_HITBOXES-PROT_HUC(a1),a2
		adda.w	d0,a2
		HUCPTR	0,a2,a4
		move.b	S_PLAYER_Y(a0),d4
		lsl.w	#8,d4
		move.b	S_PLAYER_Y+2(a0),d4
		swap	d4
		move.b	S_PLAYER_X(a0),d4
		lsl.w	#8,d4
		move.b	S_PLAYER_X+2(a0),d4

		moveq	#0,d3
		move.b	S_COUNT(a0),d3			; live objects still to test

.object:	tst.b	d3
		beq	.done
		cmpa.l	a6,a5				; never walk past the records
		bhs	.done
		moveq	#0,d0
		move.b	O_TYPE(a5),d0
		beq	.skip				; empty slot: doesn't count
		btst	#0,O_FLAGS(a5)
		bne	.counted
		tst.b	O_STATE(a5)
		bne	.counted

		; Hitbox list for this type and animation frame -> a3.
		add.w	d0,d0
		lea	OBJECT_HITBOXES-PROT_HUC(a1),a2
		adda.w	d0,a2
		HUCPTR	0,a2,a2				; per-frame table
		moveq	#0,d0
		move.b	O_FRAME(a5),d0
		add.w	d0,d0
		adda.w	d0,a2
		HUCPTR	0,a2,a3

		move.b	O_X(a5),d1
		lsl.w	#8,d1
		move.b	O_X+1(a5),d1
		move.b	O_Y(a5),d2
		lsl.w	#8,d2
		move.b	O_Y+1(a5),d2
		bsr.s	overlap
		beq	.counted

		moveq	#0,d0
		move.b	O_TYPE(a5),d0
		cmp.b	#6,d0
		bne.s	.state
		bset	#0,O_FLAGS(a5)
		bra.s	.damage
.state:		move.b	#4,O_STATE(a5)
.damage:	lea	DAMAGE-PROT_HUC(a1),a2
		move.b	(a2,d0.w),d0
		bsr	damage

.counted:	subq.b	#1,d3
.skip:		lea	RECORD(a5),a5
		bra	.object

.done:		clr.b	S_DONE(a0)
		movem.l	(sp)+,d0-d7/a2-a6
		rts

; Does any box in the object's list overlap any box in the player's?
; In:  a3 = object list, a4 = player list, d1 = object x, d2 = object y,
;      d4 = player x (low word) / y (high word)
; Out: Z clear (d0 = 1) on overlap, Z set (d0 = 0) otherwise.
;      Uses d0, d3 (saved), d5-d7, a2, a6.
; A list is a count-1 byte, a pad byte, then 8-byte boxes of little-endian
; words: x offset, y offset, x half-size, y half-size.
overlap:
		move.l	d3,-(sp)
		move.l	a6,-(sp)
		moveq	#0,d6
		move.b	(a3)+,d6			; object boxes - 1
		addq.l	#1,a3
.obox:		moveq	#0,d7
		move.b	(a4),d7				; player boxes - 1
		lea	2(a4),a6
.pbox:		LEW	0,a3,d0				; |(ox + ob.x) - (px + pb.x)|
		add.w	d1,d0
		LEW	0,a6,d5
		add.w	d4,d5
		sub.w	d5,d0
		bcc.s	.xabs
		neg.w	d0
.xabs:		LEW	4,a3,d5				; < ob.w + pb.w ?
		LEW	4,a6,d3
		add.w	d3,d5
		cmp.w	d5,d0
		bhs.s	.next
		LEW	2,a3,d0				; |(oy + ob.y) - (py + pb.y)|
		add.w	d2,d0
		swap	d4
		LEW	2,a6,d5
		add.w	d4,d5
		swap	d4
		sub.w	d5,d0
		bcc.s	.yabs
		neg.w	d0
.yabs:		LEW	6,a3,d5				; < ob.h + pb.h ?
		LEW	6,a6,d3
		add.w	d3,d5
		cmp.w	d5,d0
		blo.s	.hit
.next:		addq.l	#8,a6
		dbf	d7,.pbox
		addq.l	#8,a3
		dbf	d6,.obox
		moveq	#0,d0
		bra.s	.out
.hit:		moveq	#1,d0
.out:		move.l	(sp)+,a6
		move.l	(sp)+,d3
		tst.l	d0
		rts

; Apply a hit to the player.
; In: d0.b = damage for the object type. Uses d5.
damage:
		move.b	S_INVULN(a0),d5			; invulnerable: no effect
		or.b	S_INVULN+2(a0),d5
		bne.s	.out
		move.b	#8,S_HIT_FLAG(a0)
		tst.b	S_DAMAGE_ON(a0)
		bpl.s	.out
		btst	#1,S_DAMAGE_MODE(a0)
		beq.s	.out
		move.b	S_ENERGY(a0),d5
		sub.b	d0,d5
		bcc.s	.store
		moveq	#0,d5
.store:		move.b	d5,S_ENERGY(a0)
.out:		rts
