; The WHDLoad slave: loads the main program (robocop.main, src/whdload.s)
; into BaseMem (free chip RAM at LOAD_AT, for now), relocates its hunks to
; the start of ExpMem and its chip hunks to CHIP_START, and starts it with
; the memory left over.
;
; BaseMem is all 2 MB of chip RAM: the renderer's screens and sprite cache
; need 1.7 MB of it, the effects bank goes there too. ExpMem holds the
; program, the arcade's memory and the graphics; the music goes in what's
; left of both (docs/WHDLOAD.md). The top STACK bytes of BaseMem are the supervisor
; stack WHDLoad starts us on, until the game takes its own.
;
; Build: scripts/whdload.sh. One hunk, PC-relative only, as WHDLoad needs.

	include	"whdload.i"

BASEMEM		= $200000
	ifnd	EXPMEM
EXPMEM		= $370000
	endif
CHIP_START	= $1000			; above the vectors
LOAD_AT		= $100000		; the file, until it's relocated
STACK		= $2000

base:	SLAVE_HEADER
	dc.w	17				; ws_Version
	dc.w	WHDLF_NoError|WHDLF_ReqAGA|WHDLF_Req68020|WHDLF_NoKbd|WHDLF_ClearMem
	dc.l	BASEMEM
	dc.l	0				; ws_ExecInstall
	dc.w	slv_start-base			; ws_GameLoader
	dc.w	slv_dir-base			; ws_CurrentDir
	dc.w	0				; ws_DontCache
slv_keydebug:
	dc.b	0
slv_keyexit:
	dc.b	$59				; F10
slv_expmem:
	dc.l	EXPMEM
	dc.w	slv_name-base
	dc.w	slv_copy-base
	dc.w	slv_info-base
	dc.w	0				; ws_kickname
	dc.l	0				; ws_kicksize
	dc.w	0				; ws_kickcrc
	dc.w	slv_config-base

slv_name:	dc.b	"RoboCop",0
slv_copy:	dc.b	"1988 Data East",0
slv_info:	dc.b	"the arcade game, from your own ROMs",-1
		dc.b	"robocop-amiga",0
slv_config:	dc.b	"C1:B:No Up-to-jump (two buttons)",0
slv_dir:	dc.b	"data",0
slv_main:	dc.b	"robocop.main",0
	even

; a0 = resload. Supervisor mode, SR $2000.
slv_start:
	move.l	a0,a2
	lea	slv_main(pc),a0
	lea	LOAD_AT,a1
	jsr	resload_LoadFile(a2)
	lea	LOAD_AT,a0
	clr.l	-(sp)				; TAG_DONE
	move.l	slv_expmem(pc),-(sp)		; the other hunks
	pea	WHDLTAG_FASTPTR
	pea	CHIP_START			; chip hunks
	pea	WHDLTAG_CHIPPTR
	pea	8				; 8-byte hunks, like LoadSeg
	pea	WHDLTAG_ALIGN
	move.l	sp,a1
	jsr	resload_Relocate(a2)
	move.l	12(sp),d1			; chip bytes used
	move.l	20(sp),d0			; fast bytes used
	lea	28(sp),sp
	move.l	slv_expmem(pc),a3
	lea	(a3,d0.l),a3			; free fast RAM: after the program
	move.l	slv_expmem(pc),a4
	add.l	#EXPMEM,a4
	lea	CHIP_START,a1
	add.l	d1,a1				; free chip RAM: after its hunks
	move.l	a2,a0
	move.l	#BASEMEM-STACK,a2
	moveq	#0,d0
	move.b	slv_keyexit(pc),d0
	move.l	slv_expmem(pc),a5
	jmp	(a5)
