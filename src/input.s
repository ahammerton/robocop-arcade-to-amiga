; Controls: Amiga joystick, CD32 pad and keyboard to the arcade's input
; ports.
;
; poll_input, called once per arcade frame (57.44 Hz) from the interrupt,
; writes the two arcade input words the game reads (docs/INPUT.md):
;   inputs ($30C000)  active low: 1 up, 2 down, 4 left, 8 right,
;                     $10 attack, $20 jump (player 1)
;   system ($30C002)  active low: 4 start 1, $10 coin 1; bit 7 (vblank) clear
;
; Port 2: directions from JOY1DAT. A joystick's fire (Attack) is CIA-A PRA
; bit 7 and a second button (Jump) pin 9, read through POTGO / POTINP. A
; CD32 pad is read every frame through its shift register (read_cd32) and
; recognised by its identity bits: Red = Attack, Blue = Jump, Play = Start,
; either shoulder = Coin, Green = Pause.
;
; Keyboard, from CIA-A's serial port: cursor keys, Ctrl = Attack, Alt =
; Jump, Space = Start, 5 = Coin, P = Pause, Esc = Quit.
;
; One-button sticks: a fresh push of Up (from not Up) jumps, unless Attack
; was pressed in the last JUMP_COOLDOWN frames, so Up + Attack still aims.
; The scheme switches itself off once a second button (pin 9, a CD32 pad,
; the Jump key) has been pressed, or for good with input_scheme = 1.
;
; Pause and Quit are only reported (input_paused toggles, input_quit is
; set): the caller acts on them.
;
; Plain 68000 code. Call with a0 = the arcade's input words (io region
; + $C000); preserves all registers.

JOY1DAT		= $dff00c
POTINP		= $dff016
POTGO		= $dff034
CIAA_PRA	= $bfe001
CIAA_SDR	= $bfec01
CIAA_ICR	= $bfed01
CIAA_CRA	= $bfee01

; key_state bits: the arcade's input bits first (1 up .. $20 jump)
KB_START	= 8
KB_COIN		= 9
KB_PAUSE	= 10
KB_QUIT		= 11

JUMP_COOLDOWN	= 28			; frames (~0.5 s) after Attack when Up only aims
JUMP_FRAMES	= 6			; how long a scheme jump holds the button
COIN_FRAMES	= 6

	xdef	poll_input
	xdef	input_scheme
	xdef	input_paused
	xdef	input_quit
	xdef	key_quit

poll_input:
	movem.l	d0-d4/a1,-(sp)
	lea	inputvars(pc),a1
	bsr	poll_keyboard

	; --- joystick ------------------------------------------------------
	moveq	#0,d1				; d1 = pressed bits (active high)
	move.w	JOY1DAT,d0
	btst	#1,d0
	beq.s	.noright
	or.b	#$08,d1
.noright:
	btst	#9,d0
	beq.s	.noleft
	or.b	#$04,d1
.noleft:
	move.w	d0,d2				; down = bit 1 xor bit 0
	lsr.w	#1,d2
	eor.w	d0,d2
	btst	#0,d2
	beq.s	.nodown
	or.b	#$02,d1
.nodown:
	btst	#8,d2				; up = bit 9 xor bit 8
	beq.s	.noup
	or.b	#$01,d1
.noup:
	btst	#7,CIAA_PRA
	bne.s	.nofire
	or.b	#$10,d1
.nofire:
	btst	#6,POTINP			; pin 9 of port 2 (DATRY)
	bne.s	.nobutton2
	or.b	#$20,d1
	st	two_buttons-inputvars(a1)
.nobutton2:
	move.w	#$ff00,POTGO			; pins as pulled-up inputs again

	; --- CD32 pad: its buttons in d4 (KB_ bits, as the keyboard's) -----
	moveq	#0,d4
	bsr	read_cd32
	moveq	#7,d2
	and.w	d0,d2
	cmp.w	#%011,d2			; its identity: high, low, low
	bne.s	.nopad
	st	two_buttons-inputvars(a1)
	and.b	#$0f,d1				; its buttons, not the fire line's
	btst	#8,d0				; red
	beq.s	.nored
	or.b	#$10,d1
.nored:	btst	#9,d0				; blue
	beq.s	.noblue
	or.b	#$20,d1
.noblue:
	btst	#3,d0				; play
	beq.s	.noplay
	bset	#KB_START,d4
.noplay:
	moveq	#%110000,d2			; forward, reverse
	and.w	d0,d2
	beq.s	.noshoulder
	bset	#KB_COIN,d4
.noshoulder:
	btst	#6,d0				; green
	beq.s	.nopad
	bset	#KB_PAUSE,d4
.nopad:

	; --- keyboard --------------------------------------------------------
	move.w	key_state-inputvars(a1),d0
	or.w	d0,d4				; d4 = keyboard + pad buttons
	moveq	#$3f,d2
	and.b	d0,d2
	or.b	d2,d1				; cursor keys, Ctrl, Alt
	btst	#5,d0
	beq.s	.nokeyjump
	st	two_buttons-inputvars(a1)
.nokeyjump:

	; --- one-button jump scheme ------------------------------------------
	btst	#4,d1				; Attack: restart the cooldown
	beq.s	.cool
	move.b	#JUMP_COOLDOWN,cooldown-inputvars(a1)
	bra.s	.edge
.cool:	tst.b	cooldown-inputvars(a1)
	beq.s	.edge
	subq.b	#1,cooldown-inputvars(a1)
.edge:	move.b	d1,d2
	and.b	#$01,d2				; Up now
	move.b	last_up-inputvars(a1),d3
	move.b	d2,last_up-inputvars(a1)
	tst.b	two_buttons-inputvars(a1)
	bne.s	.held
	tst.b	input_scheme-inputvars(a1)
	bne.s	.held
	tst.b	d2				; fresh Up push?
	beq.s	.held
	tst.b	d3
	bne.s	.held
	tst.b	cooldown-inputvars(a1)		; shooting: Up only aims
	bne.s	.held
	move.b	#JUMP_FRAMES,jumping-inputvars(a1)
.held:	tst.b	jumping-inputvars(a1)
	beq.s	.write
	subq.b	#1,jumping-inputvars(a1)
	or.b	#$20,d1
	and.b	#$fe,d1				; the jump push is not an aim

.write:	not.b	d1
	move.b	#$ff,(a0)			; player 2: nothing pressed
	move.b	d1,1(a0)

	; --- coin, pause and quit on a fresh press ------------------------------
	move.w	last_buttons-inputvars(a1),d2
	move.w	d4,last_buttons-inputvars(a1)
	not.w	d2
	and.w	d4,d2				; d2 = just pressed
	btst	#KB_COIN,d2
	beq.s	.nocoinpress
	move.b	#COIN_FRAMES,coin-inputvars(a1)
.nocoinpress:
	btst	#KB_PAUSE,d2
	beq.s	.nopause
	not.b	input_paused-inputvars(a1)
.nopause:
	btst	#KB_QUIT,d2
	beq.s	.noquit
	st	input_quit-inputvars(a1)
.noquit:

	; --- system: start, coin -----------------------------------------------
	moveq	#$7f,d1
	btst	#KB_START,d4
	beq.s	.nostart
	and.b	#$fb,d1				; start 1
.nostart:
	tst.b	coin-inputvars(a1)
	beq.s	.nocoin
	subq.b	#1,coin-inputvars(a1)
	and.b	#$ef,d1				; coin 1
.nocoin:
	move.b	#$ff,2(a0)
	move.b	d1,3(a0)
	movem.l	(sp)+,d0-d4/a1
	rts

; Read a CD32 pad in port 2: d0 = the 10 bits it shifts out, each set
; where the line read low (pressed): bit 9 blue, 8 red, 7 yellow, 6 green,
; 5 forward, 4 reverse, 3 play, 2-0 the pad's identity (%011 for a pad;
; a joystick gives 0, or all ones while pin 9 is held). Pin 5 low puts the
; pad in shift mode; pin 6 (the fire line, CIA-A PRA bit 7, made an output)
; clocks it; the bits come in on pin 9. Preserves the other registers.
read_cd32:
	movem.l	d1-d2/a0-a1,-(sp)
	lea	CIAA_PRA,a0
	lea	$dff000,a1
	bset	#7,$200(a0)			; DDRA: fire line as output
	bclr	#7,(a0)				; clock low
	move.w	#$6f00,POTGO-$dff000(a1)	; pin 5 low (shift mode), pin 9 in
	moveq	#0,d0
	moveq	#10-1,d1
	bra.s	.first
.next:	tst.b	(a0)				; (CIA accesses: time for the pad)
	tst.b	(a0)
.first:	tst.b	(a0)
	tst.b	(a0)
	tst.b	(a0)
	tst.b	(a0)
	tst.b	(a0)
	tst.b	(a0)
	move.w	POTINP-$dff000(a1),d2
	bset	#7,(a0)				; clock: the next bit
	bclr	#7,(a0)
	btst	#14,d2				; pin 9 (DATRY)
	bne.s	.high
	bset	d1,d0
.high:	dbf	d1,.next
	bclr	#7,$200(a0)			; fire line an input again
	move.w	#$ff00,POTGO-$dff000(a1)	; pins pulled up again
	movem.l	(sp)+,d1-d2/a0-a1
	rts

; Read a key from CIA-A's serial port if one has arrived (polled: the game
; runs with level 2 interrupts masked) and update key_state from keymap.
poll_keyboard:
	btst	#3,CIAA_ICR			; SP: a byte has arrived (clears ICR)
	beq.s	.none
	move.b	CIAA_SDR,d0
	or.b	#$40,CIAA_CRA			; handshake: SP as output, low
	not.b	d0
	ror.b	#1,d0				; d0 = key code, bit 7 = released
	lea	keymap(pc),a1
.find:	move.b	(a1)+,d2			; code, key_state bit
	bmi.s	.wait				; (not a key we use)
	move.b	(a1)+,d3
	move.b	d0,d4
	and.b	#$7f,d4
	cmp.b	d2,d4
	bne.s	.find
	lea	inputvars(pc),a1
	move.w	key_state-inputvars(a1),d2
	bset	d3,d2
	tst.b	d0
	bpl.s	.down
	bclr	d3,d2				; released
.down:	move.w	d2,key_state-inputvars(a1)
.wait:	moveq	#100,d0				; hold the handshake for > 85 us
.hold:	tst.b	CIAA_PRA
	dbf	d0,.hold
	and.b	#$bf,CIAA_CRA
.none:	lea	inputvars(pc),a1
	rts

; Key code, key_state bit.
keymap:	dc.b	$4c,0,$4d,1,$4f,2,$4e,3		; cursor up, down, left, right
	dc.b	$63,4				; Ctrl: Attack
	dc.b	$64,5,$65,5			; Alt (left, right): Jump
	dc.b	$40,KB_START			; Space
	dc.b	$05,KB_COIN			; 5
	dc.b	$19,KB_PAUSE			; P
key_quit:	dc.b	$45,KB_QUIT		; Esc (under WHDLoad: its quit key)
	dc.b	-1
	even

inputvars:
key_state:	dc.w	0		; keys held (KB_ bits)
last_buttons:	dc.w	0		; keyboard + pad buttons last frame
cooldown:	dc.b	0
last_up:	dc.b	0
jumping:	dc.b	0
two_buttons:	dc.b	0
coin:		dc.b	0
input_scheme:	dc.b	0		; 1: no one-button jump scheme
input_paused:	dc.b	0		; toggled by P / Green
input_quit:	dc.b	0		; set by Esc
	even
