; ===========================================================================
; GCOPY.ASM  -  copy files from the Gotek USB stick to DOS
;               Tandy 1000 TX, Gotek (FlashFloppy) as drive B:
;
; Uses FlashFloppy Direct Access (cylinder 255) to read the FAT32 USB
; stick directly.  Read only: never writes to the stick.
;
; Build with MASM 4.0:
;     MASM GCOPY;
;     LINK GCOPY;            (ignore "Warning: no stack segment")
;     EXE2BIN GCOPY.EXE GCOPY.COM
;
; Use:
;     GCOPY DIR [\folder]           list a folder on the stick
;     GCOPY GET \path\file [dest]   copy file(s) to a folder or file name
;
; Names are 8.3 short names as DIR shows them.  * and ? work in the
; file name part of GET.  Esc stops a copy.  The destination must not
; be A: or B:, because GCOPY owns the floppy controller while it runs.
; ===========================================================================

DORPORT EQU     3F2H            ; drive control register (write only)
MSRPORT EQU     3F4H            ; 765 main status register
DATPORT EQU     3F5H            ; 765 data register
DORON   EQU     2DH             ; drive B, motor B, DMA/IRQ on, not reset
DORRST  EQU     29H             ; same with FDC reset asserted
UNIT    EQU     1               ; 765 unit number for drive B
DACYL   EQU     255             ; Direct Access cylinder
GAP3    EQU     1BH             ; gap length for 720K type media
TMOSEEK EQU     182             ; 10 s timeout (BIOS ticks)
TMOIO   EQU     55              ; 3 s timeout (BIOS ticks)
MAXBUR  EQU     32              ; sectors per read burst
BUFLEN  EQU     17408           ; (MAXBUR+2)*512 bytes per DMA buffer
MAXLIST EQU     128             ; most files one GET can copy

CODE    SEGMENT
        ASSUME  CS:CODE,DS:CODE,ES:CODE,SS:CODE
        ORG     100H

START:  JMP     MAIN

; ---------------------------------------------------------------------------
; Messages
; ---------------------------------------------------------------------------
MBANNER DB      'GCOPY v0.1  Gotek USB stick reader (FlashFloppy Direct Access)',13,10,'$'
MUSAGE  DB      13,10,'  GCOPY DIR [\folder]            list a folder on the USB stick',13,10
        DB      '  GCOPY GET \path\file [dest]    copy file(s) to dest',13,10,13,10
        DB      '  Use 8.3 names as DIR shows them.  * and ? are allowed in',13,10
        DB      '  the file name.  dest is a folder or a file name; default is',13,10
        DB      '  the current folder.  It cannot be on A: or B:.',13,10
        DB      '  Esc stops a copy.  GCOPY DIR | MORE pages a long list.',13,10,'$'
MNOMEM  DB      'Not enough memory (needs 50 KB).',13,10,'$'
MNODA   DB      'Gotek Direct Access not found on drive B:.',13,10
        DB      'Check that an image is loaded and FF.CFG max-cyl is 255.',13,10,'$'
MIOERR  DB      13,10,'Read error from the Gotek.',13,10,'$'
MNOFAT  DB      'No FAT32 volume found on the USB stick.',13,10,'$'
MNOTFND DB      'Not found: $'
MNOTDIR DB      'Not a folder: $'
MWILDD  DB      'Wildcards are only allowed in the file name.',13,10,'$'
MDRVAB  DB      'Destination cannot be on A: or B: (GCOPY uses the floppy',13,10
        DB      'controller).  Copy to the hard disk instead.',13,10,'$'
MDESTNF DB      'Destination folder not found: $'
MCREATE DB      13,10,'Cannot create $'
MFULL   DB      13,10,'Disk full or write error: $'
MSHORT  DB      13,10,'File is shorter on the stick than its size says.',13,10,'$'
MABORT  DB      13,10,'Stopped by Esc.  Partial file deleted.',13,10,'$'
MMANY   DB      'More than 128 matches: copying the first 128.',13,10,'$'
MDIRHDR DB      13,10,' Folder of USB stick $'
MDIRTAG DB      '     <DIR>$'
MFILES  DB      ' file(s) $'
MBYTES  DB      ' bytes, $'
MDIRS   DB      ' folder(s)',13,10,'$'
MARROW  DB      ' -> $'
MOKC    DB      ' OK',13,10,'$'
MCOPIED DB      13,10,'Copied $'
MKBIN   DB      ' KB in $'
MSECEQ  DB      ' s = $'
MKBS    DB      ' KB/s',13,10,'$'
MOK     DB      'OK$'
MFAIL   DB      'FAILED$'
MCRLF   DB      13,10,'$'
MSTX    DB      '  ST0 ST1 ST2 C H R N = $'
MSPACE  DB      ' $'
MBSLASH DB      '\$'
MSPC2   DB      '  $'

VDIR    DB      'DIR',0
VGET    DB      'GET',0
DASIG   DB      'HxCFEDA',0     ; command/status sector signature

; ---------------------------------------------------------------------------
; Variables
; ---------------------------------------------------------------------------
BUFPTR  DW      0               ; offset of DMA buffer in this segment
BUFLO   DW      0               ; physical address bits 0-15
BUFPG   DB      0               ; physical address bits 16-19
FATPTR  DW      0               ; 512 byte FAT sector cache
LISTPTR DW      0               ; list of matched directory entries
OLDISR  DD      0               ; saved INT 0Eh vector
OLDMSK  DB      0               ; saved 8259 mask
HOOKED  DB      0               ; 1 when INT 0Eh is hooked
INTFLG  DB      0               ; set by IRQ 6 handler
FAILED  DB      0               ; 1 when something failed
SPEC1   DB      0DFH            ; Specify byte 1 (SRT/HUT)
SPEC2   DB      02H             ; Specify byte 2 (HLT/ND)
CMDLEN  DW      0               ; bytes in CMDB
CMDB    DB      9 DUP(0)        ; 765 command bytes
RES     DB      7 DUP(0)        ; 765 result bytes
RSTART  DB      0               ; first sector ID to read
REOT    DB      0               ; last sector ID to read
PARAMS  DB      8 DUP(0)        ; Direct Access command parameters
CURLBA  DD      0               ; LBA of the current burst
NBURST  DB      0               ; sectors in the current burst
RETRY   DB      0               ; read retries left

VOLLBA  DD      0               ; first sector of the FAT32 volume
FATLBA  DD      0               ; first sector of FAT 1
DATLBA  DD      0               ; first sector of cluster 2
ROOTCL  DD      0               ; root folder cluster
SPC     DW      0               ; sectors per cluster
SPCSH   DB      0               ; log2(sectors per cluster)
FATCLBA DD      0               ; LBA held in the FAT cache (FFFFFFFF = none)

WCLUS   DD      0               ; cluster walker: current cluster
WSEC    DW      0               ; walker: next sector inside the cluster
WEOF    DB      0               ; walker: 1 at end of chain
RUNLBA  DD      0               ; NEXTRUN result: first LBA
RUNCNT  DW      0               ; NEXTRUN result: sector count
OLDCL   DD      0               ; NEXTRUN: cluster before the FAT step

DCOUNT  DW      0               ; folder reader: entries left in buffer
DPTR    DW      0               ; folder reader: next entry
DEND    DB      0               ; folder reader: 1 at end
CURDIR  DD      0               ; cluster of the folder being searched
NAMEBUF DB      11 DUP(' ')     ; 8.3 name pattern, FCB style
WILD    DB      0               ; 1 if NAMEBUF has wildcards
STARF   DB      0               ; MKNAME: a * was seen
DOTF    DB      0               ; MKNAME: a . was seen
DENTRY   DB      32 DUP(0)       ; copy of a found directory entry

TOK1    DW      0               ; command line tokens (0 = absent)
TOK2    DW      0
TOK3    DW      0
LASTBS  DW      0               ; last backslash in the GET path
NAMEP   DW      0               ; file name part of the GET path
LISTN   DW      0               ; entries in the list
DISDIR  DB      1               ; 1 = destination is a folder
HANDLE  DW      0               ; DOS file handle
RLEFT   DD      0               ; bytes left to copy
FTIME   DW      0               ; source file time
FDATE   DW      0               ; source file date
CPCL    DD      0               ; source file first cluster
NFILES  DW      0               ; DIR: file count
NDIRS   DW      0               ; DIR: folder count
TOTAL   DD      0               ; DIR: bytes / GET: bytes copied
T0      DW      0,0             ; tick count at start (low, high)
NUMBUF  DB      16 DUP(' ')     ; decimal output buffer
NUMEND  DB      '$'
NAMESTR DB      14 DUP(0)       ; NAME.EXT as text
CMDLN   DB      130 DUP(0)      ; copy of the command line
DESTP   DB      140 DUP(0)      ; destination path for one file

; ===========================================================================
; Output helpers (DOS, so output can be redirected to a file)
; ===========================================================================
PUTS:   PUSH    AX                      ; DX -> '$' string
        MOV     AH,09H
        INT     21H
        POP     AX
        RET

CRLF:   PUSH    DX
        MOV     DX,OFFSET MCRLF
        CALL    PUTS
        POP     DX
        RET

SPACE:  PUSH    DX
        MOV     DX,OFFSET MSPACE
        CALL    PUTS
        POP     DX
        RET

PUTC:   PUSH    AX                      ; DL = character
        MOV     AH,02H
        INT     21H
        POP     AX
        RET

HEXNIB: PUSH    AX                      ; AL low nibble as hex digit
        PUSH    DX
        AND     AL,0FH
        ADD     AL,'0'
        CMP     AL,'9'
        JBE     HN1
        ADD     AL,7
HN1:    MOV     DL,AL
        CALL    PUTC
        POP     DX
        POP     AX
        RET

HEX8:   PUSH    AX                      ; AL as 2 hex digits
        PUSH    CX
        MOV     AH,AL
        MOV     CL,4
        SHR     AL,CL
        CALL    HEXNIB
        MOV     AL,AH
        CALL    HEXNIB
        POP     CX
        POP     AX
        RET

HEX16:  PUSH    AX                      ; AX as 4 hex digits
        XCHG    AH,AL
        CALL    HEX8
        XCHG    AH,AL
        CALL    HEX8
        POP     AX
        RET

HEX32:  PUSH    AX                      ; DX:AX as 8 hex digits
        MOV     AX,DX
        CALL    HEX16
        POP     AX
        CALL    HEX16
        RET

DEC16:  PUSH    AX                      ; AX as unsigned decimal
        PUSH    BX
        PUSH    CX
        PUSH    DX
        MOV     BX,10
        XOR     CX,CX
DE1:    XOR     DX,DX
        DIV     BX
        PUSH    DX
        INC     CX
        OR      AX,AX
        JNZ     DE1
DE2:    POP     AX
        CALL    HEXNIB
        LOOP    DE2
        POP     DX
        POP     CX
        POP     BX
        POP     AX
        RET

PRES7:  PUSH    DX                      ; print 7 result bytes
        PUSH    SI
        PUSH    CX
        MOV     DX,OFFSET MSTX
        CALL    PUTS
        MOV     SI,OFFSET RES
        MOV     CX,7
PR1:    LODSB
        CALL    HEX8
        CALL    SPACE
        LOOP    PR1
        CALL    CRLF
        POP     CX
        POP     SI
        POP     DX
        RET

OKMSG:  PUSH    DX
        MOV     DX,OFFSET MOK
        CALL    PUTS
        CALL    CRLF
        POP     DX
        RET

FAILMSG: PUSH   DX
        MOV     DX,OFFSET MFAIL
        CALL    PUTS
        CALL    CRLF
        MOV     FAILED,1
        POP     DX
        RET

; ===========================================================================
; Timing and BIOS bookkeeping
; ===========================================================================
TICKS:  PUSH    ES                      ; AX = BIOS tick count (low word)
        MOV     AX,40H
        MOV     ES,AX
        CLI
        MOV     AX,WORD PTR ES:[6CH]
        STI
        POP     ES
        RET

TICKS32: PUSH   ES                      ; DX:AX = full BIOS tick count
        MOV     AX,40H
        MOV     ES,AX
        CLI
        MOV     AX,WORD PTR ES:[6CH]
        MOV     DX,WORD PTR ES:[6EH]
        STI
        POP     ES
        RET

KEEPMOT: PUSH   ES                      ; stop BIOS turning motor B off
        PUSH    AX
        MOV     AX,40H
        MOV     ES,AX
        MOV     BYTE PTR ES:[40H],0FFH  ; motor-off countdown
        OR      BYTE PTR ES:[3FH],02H   ; BIOS: motor B is on
        POP     AX
        POP     ES
        RET

WAITTK: PUSH    AX                      ; wait CX ticks
        PUSH    BX
        CALL    TICKS
        MOV     BX,AX
WT1:    CALL    KEEPMOT
        CALL    TICKS
        SUB     AX,BX
        CMP     AX,CX
        JB      WT1
        POP     BX
        POP     AX
        RET

DELAY:  PUSH    CX                      ; short delay, > 12 us
        MOV     CX,40
DL1:    LOOP    DL1
        POP     CX
        RET

; ===========================================================================
; IRQ 6 handler and Ctrl-C handler
; ===========================================================================
FDCISR: PUSH    AX
        MOV     CS:INTFLG,1
        MOV     AL,20H                  ; end of interrupt to 8259
        OUT     20H,AL
        POP     AX
        IRET

NOBRK:  IRET                            ; ignore Ctrl-C / Ctrl-Break

; ===========================================================================
; 765 low level
; ===========================================================================
; FDCOUT: send AL to the 765.  CF set on timeout.
FDCOUT: PUSH    AX
        PUSH    BX
        PUSH    CX
        PUSH    DX
        MOV     BL,AL
        MOV     DX,MSRPORT
        MOV     BH,8
FO1:    XOR     CX,CX
FO2:    IN      AL,DX
        AND     AL,0C0H
        CMP     AL,80H                  ; RQM=1, DIO=0
        JE      FO3
        LOOP    FO2
        DEC     BH
        JNZ     FO1
        STC
        JMP     SHORT FO4
FO3:    MOV     AL,BL
        MOV     DX,DATPORT
        OUT     DX,AL
        CALL    DELAY
        CLC
FO4:    POP     DX
        POP     CX
        POP     BX
        POP     AX
        RET

; FDCIN: read a byte from the 765 into AL.  CF set on timeout.
FDCIN:  PUSH    BX
        PUSH    CX
        PUSH    DX
        MOV     DX,MSRPORT
        MOV     BH,8
FI1:    XOR     CX,CX
FI2:    IN      AL,DX
        AND     AL,0C0H
        CMP     AL,0C0H                 ; RQM=1, DIO=1
        JE      FI3
        LOOP    FI2
        DEC     BH
        JNZ     FI1
        STC
        JMP     SHORT FI4
FI3:    MOV     DX,DATPORT
        IN      AL,DX
        CALL    DELAY
        CLC
FI4:    POP     DX
        POP     CX
        POP     BX
        RET

; SENDCMD: send CMDLEN bytes from CMDB.  CF set on timeout.
SENDCMD: PUSH   CX
        PUSH    SI
        MOV     SI,OFFSET CMDB
        MOV     CX,CMDLEN
SC1:    LODSB
        CALL    FDCOUT
        JC      SC2
        LOOP    SC1
        CLC
SC2:    POP     SI
        POP     CX
        RET

; GETRES: read CX result bytes into RES.  CF set on timeout.
GETRES: PUSH    CX
        PUSH    DI
        MOV     DI,OFFSET RES
GR1:    CALL    FDCIN
        JC      GR2
        STOSB
        LOOP    GR1
        CLC
GR2:    POP     DI
        POP     CX
        RET

; WAITINT: wait for IRQ 6, CX = timeout in ticks.  CF set on timeout.
WAITINT: PUSH   AX
        PUSH    BX
        CALL    TICKS
        MOV     BX,AX
WI1:    CMP     INTFLG,0
        JNE     WI2
        CALL    KEEPMOT
        CALL    TICKS
        SUB     AX,BX
        CMP     AX,CX
        JB      WI1
        STC
        JMP     SHORT WI3
WI2:    MOV     INTFLG,0
        CLC
WI3:    POP     BX
        POP     AX
        RET

; SENSE: Sense Interrupt Status.  Returns RES = ST0, RES+1 = PCN.
SENSE:  PUSH    AX
        PUSH    CX
        MOV     AL,08H
        CALL    FDCOUT
        JC      SN1
        MOV     CX,2
        CALL    GETRES
SN1:    POP     CX
        POP     AX
        RET

; RESOK: CF clear if RES shows normal end of a read/write.
; ST0 = 40h with only ST1 bit 7 (end of cylinder) also counts as OK.
RESOK:  PUSH    AX
        MOV     AL,RES
        AND     AL,0C0H
        JZ      RO1
        CMP     AL,40H
        JNE     RO2
        CMP     RES+1,80H
        JNE     RO2
        CMP     RES+2,0
        JNE     RO2
RO1:    POP     AX
        CLC
        RET
RO2:    POP     AX
        STC
        RET

; ===========================================================================
; DMA channel 2
; ===========================================================================
; DMASET: AL = 8237 mode (46h disk->memory, 4Ah memory->disk),
;         CX = byte count - 1.  Uses the DMA buffer.
DMASET: PUSH    AX
        CLI
        MOV     AH,AL
        MOV     AL,06H                  ; mask channel 2
        OUT     0AH,AL
        OUT     0CH,AL                  ; clear byte flip-flop
        MOV     AL,AH
        OUT     0BH,AL                  ; mode
        MOV     AX,BUFLO
        OUT     04H,AL                  ; address low
        MOV     AL,AH
        OUT     04H,AL                  ; address high
        MOV     AL,BUFPG
        OUT     81H,AL                  ; page register, channel 2
        MOV     AX,CX
        OUT     05H,AL                  ; count low
        MOV     AL,AH
        OUT     05H,AL                  ; count high
        MOV     AL,02H                  ; unmask channel 2
        OUT     0AH,AL
        STI
        POP     AX
        RET

; SETBUF: choose a DMA buffer inside BUFAREA that does not cross a
; 64 KB physical boundary.  Sets BUFPTR, BUFLO, BUFPG.
SETBUF: PUSH    AX
        PUSH    BX
        PUSH    CX
        PUSH    DX
        MOV     BX,OFFSET BUFAREA
SB1:    MOV     AX,CS
        MOV     DX,AX
        MOV     CL,4
        SHL     AX,CL                   ; segment * 16, low word
        MOV     CL,12
        SHR     DX,CL                   ; segment * 16, high bits
        ADD     AX,BX
        ADC     DX,0                    ; DX:AX = physical address
        MOV     CX,AX
        ADD     CX,BUFLEN-1
        JNC     SB2                     ; fits below the boundary
        NEG     AX                      ; bytes to next 64 KB boundary
        ADD     BX,AX
        JMP     SHORT SB1
SB2:    MOV     BUFPTR,BX
        MOV     BUFLO,AX
        MOV     BUFPG,DL
        POP     DX
        POP     CX
        POP     BX
        POP     AX
        RET

; ===========================================================================
; 765 operations on drive B
; ===========================================================================
; FDCRST: reset the controller, then Specify.  CF set on failure.
FDCRST: PUSH    AX
        PUSH    CX
        PUSH    DX
        MOV     INTFLG,0
        MOV     DX,DORPORT
        MOV     AL,DORRST
        OUT     DX,AL
        MOV     CX,10
FR0:    CALL    DELAY
        LOOP    FR0
        MOV     AL,DORON
        OUT     DX,AL
        MOV     CX,TMOIO
        CALL    WAITINT
        JC      FR9
        MOV     CX,4                    ; clear the four polling interrupts
FR1:    CALL    SENSE
        LOOP    FR1
        MOV     CMDB,03H                ; Specify
        MOV     AL,SPEC1
        MOV     CMDB+1,AL
        MOV     AL,SPEC2
        MOV     CMDB+2,AL
        MOV     CMDLEN,3
        CALL    SENDCMD
FR9:    POP     DX
        POP     CX
        POP     AX
        RET

; RECAL: recalibrate drive B.  RES = ST0, PCN.  CF set on timeout.
RECAL:  PUSH    CX
        MOV     INTFLG,0
        MOV     CMDB,07H
        MOV     CMDB+1,UNIT
        MOV     CMDLEN,2
        CALL    SENDCMD
        JC      RC9
        MOV     CX,TMOSEEK
        CALL    WAITINT
        JC      RC9
        CALL    SENSE
RC9:    POP     CX
        RET

; SEEK: seek drive B to cylinder AL.  RES = ST0, PCN.  CF set on error.
SEEK:   PUSH    CX
        MOV     INTFLG,0
        MOV     CMDB,0FH
        MOV     CMDB+1,UNIT
        MOV     CMDB+2,AL
        MOV     CMDLEN,3
        CALL    SENDCMD
        JC      SK9
        MOV     CX,TMOSEEK
        CALL    WAITINT
        JC      SK9
        CALL    SENSE
        JC      SK9
        MOV     CL,RES
        AND     CL,0F8H
        CMP     CL,20H                  ; seek end, normal
        JNE     SK8
        CMP     RES+1,AL                ; arrived at the cylinder?
        JE      SK9
SK8:    STC
SK9:    POP     CX
        RET

; READID: Read ID, head 0.  RES = 7 result bytes.  CF set on error.
READID: PUSH    CX
        MOV     INTFLG,0
        MOV     CMDB,4AH
        MOV     CMDB+1,UNIT
        MOV     CMDLEN,2
        CALL    SENDCMD
        JC      RI9
        MOV     CX,TMOIO
        CALL    WAITINT
        JC      RI9
        MOV     CX,7
        CALL    GETRES
        JC      RI9
        CALL    RESOK
RI9:    POP     CX
        RET

; SETRW: fill CMDB with a 9 byte read/write command for cylinder 255.
;        AL = command byte, RSTART/REOT = sector IDs.
SETRW:  MOV     CMDB,AL
        MOV     CMDB+1,UNIT
        MOV     CMDB+2,DACYL
        MOV     CMDB+3,0
        MOV     AL,RSTART
        MOV     CMDB+4,AL
        MOV     CMDB+5,2                ; 512 byte sectors
        MOV     AL,REOT
        MOV     CMDB+6,AL
        MOV     CMDB+7,GAP3
        MOV     CMDB+8,0FFH
        MOV     CMDLEN,9
        RET

; RWDO: send CMDB, wait, read results, check them.  CF set on error.
RWDO:   PUSH    CX
        MOV     INTFLG,0
        CALL    SENDCMD
        JC      RW9
        MOV     CX,TMOIO
        CALL    WAITINT
        JC      RW9
        MOV     CX,7
        CALL    GETRES
        JC      RW9
        CALL    RESOK
RW9:    POP     CX
        RET

; READS: read sector IDs AL..AH of cylinder 255 into the buffer.
READS:  PUSH    AX
        PUSH    CX
        MOV     RSTART,AL
        MOV     REOT,AH
        SUB     AH,AL
        MOV     CL,AH
        XOR     CH,CH
        INC     CX                      ; number of sectors
        XCHG    CH,CL                   ; * 256
        SHL     CX,1                    ; * 512
        DEC     CX                      ; byte count - 1
        MOV     AL,46H                  ; DMA: disk to memory
        CALL    DMASET
        MOV     AL,46H                  ; Read Data, MFM
        CALL    SETRW
        CALL    RWDO
        POP     CX
        POP     AX
        RET

; WRCMD: write the buffer's first 512 bytes to sector 0 (command).
WRCMD:  PUSH    AX
        PUSH    CX
        MOV     RSTART,0
        MOV     REOT,0
        MOV     CX,511
        MOV     AL,4AH                  ; DMA: memory to disk
        CALL    DMASET
        MOV     AL,45H                  ; Write Data, MFM
        CALL    SETRW
        CALL    RWDO
        POP     CX
        POP     AX
        RET

; ===========================================================================
; Direct Access helpers
; ===========================================================================
; BLDCMD: build a command sector in the buffer.  AL = command code,
;         parameters from PARAMS.
BLDCMD: PUSH    AX
        PUSH    CX
        PUSH    SI
        PUSH    DI
        PUSH    AX
        MOV     DI,BUFPTR
        MOV     CX,256
        XOR     AX,AX
        REP     STOSW                   ; zero 512 bytes
        MOV     DI,BUFPTR
        MOV     SI,OFFSET DASIG
        MOV     CX,8
        REP     MOVSB
        POP     AX
        STOSB                           ; command code
        MOV     SI,OFFSET PARAMS
        MOV     CX,8
        REP     MOVSB
        POP     DI
        POP     SI
        POP     CX
        POP     AX
        RET

; CHKSIG: ZF set if the buffer starts with "HxCFEDA".
CHKSIG: PUSH    CX
        PUSH    SI
        PUSH    DI
        MOV     SI,BUFPTR
        MOV     DI,OFFSET DASIG
        MOV     CX,7
        REPE    CMPSB
        POP     DI
        POP     SI
        POP     CX
        RET

; ZPARAM: clear PARAMS.
ZPARAM: PUSH    AX
        PUSH    CX
        PUSH    DI
        MOV     DI,OFFSET PARAMS
        MOV     CX,8
        XOR     AL,AL
        REP     STOSB
        POP     DI
        POP     CX
        POP     AX
        RET

; ---------------------------------------------------------------------------
; FASTRD: SET_LBA for CURLBA / NBURST, then read sectors 1..NBURST in the
; same revolution, straight after the command.  Data lands at BUFPTR.
; FlashFloppy finishes processing a write before it restarts the read
; stream, so the data sectors after the command already use the new LBA.
; CF set on error.
; ---------------------------------------------------------------------------
FASTRD: PUSH    AX
        CALL    ZPARAM
        MOV     AX,WORD PTR CURLBA
        MOV     WORD PTR PARAMS,AX
        MOV     AX,WORD PTR CURLBA+2
        MOV     WORD PTR PARAMS+2,AX
        MOV     AL,NBURST
        MOV     PARAMS+5,AL
        MOV     AL,1                    ; CMD_SET_LBA
        CALL    BLDCMD
        CALL    WRCMD
        JC      FA8
        MOV     AL,1
        MOV     AH,NBURST
        CALL    READS
        JNC     FA9
FA8:    STC
FA9:    POP     AX
        RET


; ===========================================================================
; More output helpers
; ===========================================================================
; PUTZ: print the ASCIIZ string at SI.
PUTZ:   PUSH    AX
        PUSH    DX
        PUSH    SI
PZ1:    LODSB
        OR      AL,AL
        JZ      PZ2
        MOV     DL,AL
        CALL    PUTC
        JMP     SHORT PZ1
PZ2:    POP     SI
        POP     DX
        POP     AX
        RET

; DEC32W: print DX:AX in decimal, right aligned in CX characters.
DEC32W: PUSH    AX
        PUSH    BX
        PUSH    CX
        PUSH    DX
        PUSH    SI
        PUSH    DI
        MOV     BX,CX                   ; width still to fill
        MOV     DI,OFFSET NUMEND
        MOV     SI,10
DV1:    MOV     CX,AX                   ; DX:AX / 10, digit in DL
        MOV     AX,DX
        XOR     DX,DX
        DIV     SI
        PUSH    AX                      ; high word of quotient
        MOV     AX,CX
        DIV     SI                      ; AX = low word of quotient
        POP     CX
        ADD     DL,'0'
        DEC     DI
        MOV     [DI],DL
        DEC     BX
        MOV     DX,CX                   ; DX:AX = quotient
        OR      CX,AX
        JNZ     DV1
DV2:    CMP     BX,0
        JLE     DV3
        DEC     DI
        MOV     BYTE PTR [DI],' '
        DEC     BX
        JMP     SHORT DV2
DV3:    MOV     DX,DI
        CALL    PUTS
        POP     DI
        POP     SI
        POP     DX
        POP     CX
        POP     BX
        POP     AX
        RET

; DEC2: print AL (0-99) as two digits.
DEC2:   PUSH    AX
        PUSH    DX
        AAM                             ; AH = tens, AL = units
        PUSH    AX
        MOV     DL,AH
        ADD     DL,'0'
        CALL    PUTC
        POP     AX
        MOV     DL,AL
        ADD     DL,'0'
        CALL    PUTC
        POP     DX
        POP     AX
        RET

; MUL32: DX:AX = DX:AX * CX.
MUL32:  PUSH    BX
        PUSH    SI
        MOV     BX,AX
        MOV     AX,DX                   ; high word * CX
        MUL     CX
        MOV     SI,AX
        MOV     AX,BX                   ; low word * CX
        MUL     CX
        ADD     DX,SI
        POP     SI
        POP     BX
        RET

; DIV32: DX:AX = DX:AX / DI:BX, remainder in SI:CX.
DIV32:  PUSH    BP
        MOV     BP,32
        XOR     CX,CX
        XOR     SI,SI
DQ1:    SHL     AX,1
        RCL     DX,1
        RCL     CX,1
        RCL     SI,1
        CMP     SI,DI
        JB      DQ3
        JA      DQ2
        CMP     CX,BX
        JB      DQ3
DQ2:    SUB     CX,BX
        SBB     SI,DI
        INC     AX
DQ3:    DEC     BP
        JNZ     DQ1
        POP     BP
        RET

; PTENTH: print DX:AX tenths as "n.n".
PTENTH: PUSH    AX
        PUSH    BX
        PUSH    CX
        PUSH    DX
        PUSH    SI
        PUSH    DI
        MOV     BX,10
        XOR     DI,DI
        CALL    DIV32
        PUSH    CX                      ; tenths digit
        MOV     CX,1
        CALL    DEC32W
        MOV     DL,'.'
        CALL    PUTC
        POP     AX
        CALL    HEXNIB
        POP     DI
        POP     SI
        POP     DX
        POP     CX
        POP     BX
        POP     AX
        RET

; ===========================================================================
; Direct Access session
; ===========================================================================
; DAOPEN: take over the controller, reach cylinder 255, check signature.
; CF set on failure (message printed).
DAOPEN: PUSH    AX
        PUSH    BX
        PUSH    CX
        PUSH    DX
        PUSH    SI
        MOV     AX,2523H                ; ignore Ctrl-C while we own the FDC
        MOV     DX,OFFSET NOBRK
        INT     21H
        PUSH    DS                      ; Specify bytes from INT 1Eh table
        XOR     AX,AX
        MOV     DS,AX
        LDS     SI,DWORD PTR DS:[78H]
        MOV     AL,[SI]
        MOV     AH,[SI+1]
        POP     DS
        AND     AH,0FEH
        MOV     SPEC1,AL
        MOV     SPEC2,AH
        MOV     AX,350EH                ; hook IRQ 6
        INT     21H
        MOV     WORD PTR OLDISR,BX
        MOV     WORD PTR OLDISR+2,ES
        PUSH    CS
        POP     ES
        MOV     AX,250EH
        MOV     DX,OFFSET FDCISR
        INT     21H
        IN      AL,21H
        MOV     OLDMSK,AL
        AND     AL,0BFH
        OUT     21H,AL
        MOV     HOOKED,1
        CALL    KEEPMOT
        CALL    FDCRST
        JC      DO8
        MOV     CX,10
        CALL    WAITTK
        CALL    RECAL
        CALL    RECAL
        MOV     AL,DACYL
        CALL    SEEK
        JC      DO8
        MOV     CX,2
        CALL    WAITTK
        MOV     AX,0                    ; status sector
        CALL    READS
        JC      DO8
        CALL    CHKSIG
        JNE     DO8
        CLC
        JMP     SHORT DO9
DO8:    MOV     DX,OFFSET MNODA
        CALL    PUTS
        STC
DO9:    POP     SI
        POP     DX
        POP     CX
        POP     BX
        POP     AX
        RET

; RECOVER: reset and return to cylinder 255 after a read error.
RECOVER: PUSH   AX
        PUSH    CX
        CALL    FDCRST
        CALL    RECAL
        CALL    RECAL
        MOV     AL,DACYL
        CALL    SEEK
        MOV     CX,2
        CALL    WAITTK
        POP     CX
        POP     AX
        RET

; DACLOSE: back to cylinder 0, restore IRQ 6 and the BIOS state.
DACLOSE: PUSH   AX
        PUSH    DX
        CMP     HOOKED,0
        JE      DC9
        MOV     AL,0
        CALL    SEEK
        CALL    RECAL
        CLI
        MOV     AL,OLDMSK
        OUT     21H,AL
        STI
        PUSH    DS
        LDS     DX,OLDISR
        MOV     AX,250EH
        INT     21H
        POP     DS
        PUSH    ES
        MOV     AX,40H
        MOV     ES,AX
        AND     BYTE PTR ES:[3EH],0FCH  ; both drives need recalibrating
        OR      BYTE PTR ES:[3FH],02H   ; motor B on, BIOS turns it off
        MOV     BYTE PTR ES:[40H],37
        POP     ES
        MOV     HOOKED,0
DC9:    POP     DX
        POP     AX
        RET

; RDLBA: read CL sectors (1-32) from LBA DX:AX into the DMA buffer.
; Retries 3 times.  CF set on failure (message printed).
RDLBA:  PUSH    AX
        MOV     WORD PTR CURLBA,AX
        MOV     WORD PTR CURLBA+2,DX
        MOV     NBURST,CL
        MOV     RETRY,4
RL1:    CALL    FASTRD
        JNC     RL9
        DEC     RETRY
        JZ      RL8
        CALL    RECOVER
        JMP     SHORT RL1
RL8:    PUSH    DX
        MOV     DX,OFFSET MIOERR
        CALL    PUTS
        POP     DX
        CALL    PRES7
        MOV     FAILED,1
        STC
RL9:    POP     AX
        RET

; ===========================================================================
; FAT32
; ===========================================================================
; MOUNT: find the FAT32 volume and read its boot sector.
; CF set on failure (message printed).
MOUNT:  PUSH    AX
        PUSH    BX
        PUSH    CX
        PUSH    DX
        PUSH    SI
        XOR     AX,AX                   ; LBA 0
        XOR     DX,DX
        MOV     CL,1
        CALL    RDLBA
        JNC     MO1
        JMP     MO9
MO1:    MOV     SI,BUFPTR
        CMP     WORD PTR [SI+510],0AA55H
        JNE     MO8A
        XOR     AX,AX
        XOR     DX,DX
        CMP     WORD PTR [SI+52H],4146H ; "FA": volume starts at LBA 0
        JE      MO3
        ADD     SI,1BEH                 ; look for partition type 0B or 0C
        MOV     CX,4
MO2:    MOV     AL,[SI+4]
        CMP     AL,0BH
        JE      MO2A
        CMP     AL,0CH
        JE      MO2A
        ADD     SI,16
        LOOP    MO2
MO8A:   JMP     MO8                     ; in short range of the checks
MO2A:   MOV     AX,[SI+8]
        MOV     DX,[SI+10]
MO3:    MOV     WORD PTR VOLLBA,AX
        MOV     WORD PTR VOLLBA+2,DX
        MOV     CL,1
        CALL    RDLBA
        JNC     MO3A
        JMP     MO9
MO3A:   MOV     SI,BUFPTR
        CMP     WORD PTR [SI+52H],4146H ; "FA"
        JNE     MO8A
        CMP     WORD PTR [SI+54H],3354H ; "T3"
        JNE     MO8A
        CMP     WORD PTR [SI+0BH],512
        JNE     MO8A
        MOV     AL,[SI+0DH]             ; sectors per cluster, power of 2
        XOR     AH,AH
        OR      AX,AX
        JZ      MO8A
        MOV     SPC,AX
        XOR     CL,CL
MO4:    SHR     AX,1
        JC      MO5
        INC     CL
        JMP     SHORT MO4
MO5:    OR      AX,AX                   ; any bit left = not a power of 2
        JNZ     MO8A
        MOV     SPCSH,CL
        MOV     AX,WORD PTR VOLLBA      ; FAT = volume + reserved
        MOV     DX,WORD PTR VOLLBA+2
        ADD     AX,[SI+0EH]
        ADC     DX,0
        MOV     WORD PTR FATLBA,AX
        MOV     WORD PTR FATLBA+2,DX
        MOV     CL,[SI+10H]             ; data = FAT + FATs * FAT size
        XOR     CH,CH
        OR      CX,CX
        JNZ     MO6
        JMP     MO8
MO6:    ADD     AX,[SI+24H]
        ADC     DX,[SI+26H]
        LOOP    MO6
        MOV     WORD PTR DATLBA,AX
        MOV     WORD PTR DATLBA+2,DX
        MOV     AX,[SI+2CH]
        MOV     DX,[SI+2EH]
        MOV     WORD PTR ROOTCL,AX
        MOV     WORD PTR ROOTCL+2,DX
        MOV     WORD PTR FATCLBA,0FFFFH
        MOV     WORD PTR FATCLBA+2,0FFFFH
        CLC
        JMP     SHORT MO10
MO8:    MOV     DX,OFFSET MNOFAT
        CALL    PUTS
        MOV     FAILED,1
MO9:    STC
MO10:   POP     SI
        POP     DX
        POP     CX
        POP     BX
        POP     AX
        RET

; CL2LBA: DX:AX = cluster -> DX:AX = its first LBA.
CL2LBA: PUSH    CX
        SUB     AX,2
        SBB     DX,0
        MOV     CL,SPCSH
        XOR     CH,CH
        JCXZ    CB2
CB1:    SHL     AX,1
        RCL     DX,1
        LOOP    CB1
CB2:    ADD     AX,WORD PTR DATLBA
        ADC     DX,WORD PTR DATLBA+2
        POP     CX
        RET

; FATGET: DX:AX = cluster -> DX:AX = next cluster (28 bits).
; CF set on read failure.
FATGET: PUSH    BX
        PUSH    CX
        PUSH    SI
        PUSH    DI
        MOV     BX,AX                   ; offset in sector = (cl AND 127) * 4
        AND     BX,127
        SHL     BX,1
        SHL     BX,1
        MOV     CX,7                    ; sector = FAT + cl / 128
FG1:    SHR     DX,1
        RCR     AX,1
        LOOP    FG1
        ADD     AX,WORD PTR FATLBA
        ADC     DX,WORD PTR FATLBA+2
        CMP     AX,WORD PTR FATCLBA
        JNE     FG2
        CMP     DX,WORD PTR FATCLBA+2
        JE      FG3
FG2:    MOV     CL,1
        CALL    RDLBA
        JC      FG9
        MOV     WORD PTR FATCLBA,AX
        MOV     WORD PTR FATCLBA+2,DX
        MOV     SI,BUFPTR               ; keep a copy of the FAT sector
        MOV     DI,FATPTR
        MOV     CX,256
        REP     MOVSW
FG3:    ADD     BX,FATPTR
        MOV     AX,[BX]
        MOV     DX,[BX+2]
        AND     DH,0FH
        CLC
FG9:    POP     DI
        POP     SI
        POP     CX
        POP     BX
        RET

; WINIT: start the cluster walker at cluster DX:AX.
WINIT:  MOV     WORD PTR WCLUS,AX
        MOV     WORD PTR WCLUS+2,DX
        MOV     WSEC,0
        MOV     WEOF,0
        OR      DX,DX
        JNZ     WI9A
        CMP     AX,2
        JAE     WI9A
        MOV     WEOF,1                  ; cluster 0 or 1: empty
WI9A:   RET

; NEXTRUN: next run of contiguous sectors in the chain, at most MAXBUR.
; Returns DX:AX = LBA, CX = sector count (0 at end of chain).
; CF set on read failure.
NEXTRUN: PUSH   BX
        XOR     CX,CX
        CMP     WEOF,0
        JE      NR0
        JMP     NR8
NR0:    MOV     AX,WORD PTR WCLUS
        MOV     DX,WORD PTR WCLUS+2
        CALL    CL2LBA
        ADD     AX,WSEC
        ADC     DX,0
        MOV     WORD PTR RUNLBA,AX
        MOV     WORD PTR RUNLBA+2,DX
        MOV     RUNCNT,0
NR1:    MOV     AX,SPC                  ; take = min(SPC-WSEC, MAXBUR-RUNCNT)
        SUB     AX,WSEC
        MOV     BX,MAXBUR
        SUB     BX,RUNCNT
        CMP     AX,BX
        JBE     NR2
        MOV     AX,BX
NR2:    ADD     RUNCNT,AX
        ADD     WSEC,AX
        MOV     AX,WSEC
        CMP     AX,SPC
        JB      NR7                     ; run is full inside this cluster
        MOV     AX,WORD PTR WCLUS       ; cluster finished: follow the FAT
        MOV     DX,WORD PTR WCLUS+2
        MOV     WORD PTR OLDCL,AX
        MOV     WORD PTR OLDCL+2,DX
        CALL    FATGET
        JC      NR9
        MOV     WORD PTR WCLUS,AX
        MOV     WORD PTR WCLUS+2,DX
        MOV     WSEC,0
        CMP     DX,0FFFH                ; end of chain (0FFFFFF7h and up)
        JNE     NR3
        CMP     AX,0FFF7H
        JAE     NR6
NR3:    OR      DX,DX                   ; 0 or 1 is not a valid next cluster
        JNZ     NR4
        CMP     AX,2
        JB      NR6
NR4:    CMP     RUNCNT,MAXBUR           ; continue if the next cluster follows
        JAE     NR7
        MOV     CX,WORD PTR OLDCL       ; BX:CX = old cluster + 1
        MOV     BX,WORD PTR OLDCL+2
        ADD     CX,1
        ADC     BX,0
        CMP     AX,CX
        JNE     NR7
        CMP     DX,BX
        JNE     NR7
        JMP     NR1
NR6:    MOV     WEOF,1
NR7:    MOV     AX,WORD PTR RUNLBA
        MOV     DX,WORD PTR RUNLBA+2
        MOV     CX,RUNCNT
NR8:    CLC
NR9:    POP     BX
        RET

; ===========================================================================
; Folders and names
; ===========================================================================
; DIRINIT: start reading the folder at cluster DX:AX (0 = root).
DIRINIT: OR     DX,DX
        JNZ     DI1
        OR      AX,AX
        JNZ     DI1
        MOV     AX,WORD PTR ROOTCL
        MOV     DX,WORD PTR ROOTCL+2
DI1:    CALL    WINIT
        MOV     DCOUNT,0
        MOV     DEND,0
        RET

; DIRNEXT: SI = next directory entry (skips deleted, long name and
; volume label entries).  At the end: CF set, AL = 0.  On a read error:
; CF set, AL = 1.
DIRNEXT: PUSH   CX
        PUSH    DX
DN0:    CMP     DEND,0
        JNE     DNEND
        CMP     DCOUNT,0
        JNE     DN1
        PUSH    AX
        CALL    NEXTRUN
        JC      DNERRP
        JCXZ    DNENDP
        CALL    RDLBA
        JC      DNERRP
        POP     AX
        XCHG    CH,CL                   ; entries = sectors * 16
        SHR     CX,1
        SHR     CX,1
        SHR     CX,1
        SHR     CX,1
        MOV     DCOUNT,CX
        MOV     CX,BUFPTR
        MOV     DPTR,CX
DN1:    MOV     SI,DPTR
        ADD     DPTR,32
        DEC     DCOUNT
        MOV     CL,[SI]
        OR      CL,CL
        JZ      DNENDS
        CMP     CL,0E5H
        JE      DN0
        MOV     CL,[SI+0BH]
        CMP     CL,0FH
        JE      DN0
        TEST    CL,08H
        JNZ     DN0
        CLC
        JMP     SHORT DN9
DNENDP: POP     AX
DNENDS: MOV     DEND,1
DNEND:  XOR     AL,AL
        STC
        JMP     SHORT DN9
DNERRP: POP     AX
        MOV     AL,1
        STC
DN9:    POP     DX
        POP     CX
        RET

; MKNAME: turn the path part at SI into an 11 byte pattern in NAMEBUF.
; SI ends on the "\" or 0 after the part.  WILD = 1 if * or ? used.
MKNAME: PUSH    AX
        PUSH    CX
        PUSH    DX
        PUSH    DI
        MOV     DI,OFFSET NAMEBUF
        MOV     CX,11
        MOV     AL,' '
        REP     STOSB
        MOV     WILD,0
        MOV     STARF,0
        MOV     DOTF,0
        CMP     BYTE PTR [SI],'.'       ; "." and ".."
        JNE     MK0
        MOV     NAMEBUF,'.'
        INC     SI
        CMP     BYTE PTR [SI],'.'
        JNE     MKSKIP
        MOV     NAMEBUF+1,'.'
        INC     SI
MKSKIP: MOV     AL,[SI]
        OR      AL,AL
        JZ      MKEND
        CMP     AL,'\'
        JE      MKEND
        INC     SI
        JMP     SHORT MKSKIP
MK0:    MOV     DI,OFFSET NAMEBUF       ; name part, up to 8
        MOV     CX,8
        MOV     DL,1
        CALL    MKPART
        CMP     BYTE PTR [SI],'.'
        JNE     MKEND
        MOV     DOTF,1                  ; extension, up to 3
        INC     SI
        MOV     DI,OFFSET NAMEBUF+8
        MOV     CX,3
        XOR     DL,DL
        CALL    MKPART
MKEND:  CMP     STARF,0                 ; "NAME*" without a dot = any extension
        JE      MKE9
        CMP     DOTF,0
        JNE     MKE9
        MOV     NAMEBUF+8,'?'
        MOV     NAMEBUF+9,'?'
        MOV     NAMEBUF+10,'?'
MKE9:   POP     DI
        POP     DX
        POP     CX
        POP     AX
        RET

; MKPART: copy name characters from SI to DI, at most CX of them.
; Stops at 0 or "\", and at "." when DL = 1.  * fills with ?.
MKPART:
MP1:    MOV     AL,[SI]
        OR      AL,AL
        JZ      MP9
        CMP     AL,'\'
        JE      MP9
        CMP     AL,'.'
        JNE     MP2
        OR      DL,DL
        JNZ     MP9
MP2:    CMP     AL,'*'
        JNE     MP3
        MOV     WILD,1
        MOV     STARF,1
        MOV     AL,'?'
        REP     STOSB
        JMP     SHORT MP5
MP3:    CMP     AL,'?'
        JNE     MP4
        MOV     WILD,1
MP4:    JCXZ    MP5
        STOSB
        DEC     CX
MP5:    INC     SI
        JMP     SHORT MP1
MP9:    RET

; NMATCH: ZF set if the 11 byte name at SI matches NAMEBUF.
NMATCH: PUSH    AX
        PUSH    CX
        PUSH    SI
        PUSH    DI
        MOV     DI,OFFSET NAMEBUF
        MOV     CX,11
NM1:    MOV     AL,[DI]
        CMP     AL,'?'
        JE      NM2
        CMP     AL,[SI]
        JNE     NM9
NM2:    INC     SI
        INC     DI
        LOOP    NM1
        XOR     AL,AL                   ; ZF = 1
NM9:    POP     DI
        POP     SI
        POP     CX
        POP     AX
        RET

; FMTNAME: write "NAME.EXT",0 for the entry at SI to DI.
; DI ends on the 0.
FMTNAME: PUSH   AX
        PUSH    BX
        PUSH    CX
        PUSH    SI
        MOV     BX,SI
        MOV     CX,8
FN1:    MOV     AL,[SI]
        CMP     AL,' '
        JE      FN2
        MOV     [DI],AL
        INC     DI
        INC     SI
        LOOP    FN1
FN2:    LEA     SI,[BX+8]
        CMP     BYTE PTR [SI],' '
        JE      FN4
        MOV     BYTE PTR [DI],'.'
        INC     DI
        MOV     CX,3
FN3:    MOV     AL,[SI]
        CMP     AL,' '
        JE      FN4
        MOV     [DI],AL
        INC     DI
        INC     SI
        LOOP    FN3
FN4:    MOV     BYTE PTR [DI],0
        POP     SI
        POP     CX
        POP     BX
        POP     AX
        RET

; FINDIN: look for NAMEBUF in folder CURDIR.  Found: CF clear, entry
; copied to DENTRY.  Not found: CF set, AL = 0.  Error: CF set, AL = 1.
FINDIN: PUSH    CX
        PUSH    SI
        PUSH    DI
        MOV     AX,WORD PTR CURDIR
        MOV     DX,WORD PTR CURDIR+2
        CALL    DIRINIT
FI0:    CALL    DIRNEXT
        JC      FI9
        CALL    NMATCH
        JNE     FI0
        MOV     DI,OFFSET DENTRY
        MOV     CX,16
        REP     MOVSW
        CLC
FI9:    POP     DI
        POP     SI
        POP     CX
        RET

; RESDIR: follow the folder path at SI (ASCIIZ, may be empty) from the
; root.  Result in CURDIR.  CF set on failure (message printed).
RESDIR: PUSH    AX
        PUSH    DX
        PUSH    SI
        PUSH    BX
        MOV     BX,SI                   ; whole path, for messages
        MOV     AX,WORD PTR ROOTCL
        MOV     DX,WORD PTR ROOTCL+2
        MOV     WORD PTR CURDIR,AX
        MOV     WORD PTR CURDIR+2,DX
RD0:    CMP     BYTE PTR [SI],'\'
        JNE     RD1
        INC     SI
        JMP     SHORT RD0
RD1:    CMP     BYTE PTR [SI],0
        JNE     RD2
        CLC
        JMP     RD9
RD2:    CALL    MKNAME
        CMP     WILD,0
        JE      RD3
        MOV     DX,OFFSET MWILDD
        CALL    PUTS
        JMP     SHORT RD8
RD3:    CALL    FINDIN
        JNC     RD4
        OR      AL,AL
        JNZ     RD8                     ; read error, already reported
        MOV     DX,OFFSET MNOTFND
        JMP     SHORT RD7
RD4:    TEST    DENTRY+0BH,10H
        JNZ     RD5
        MOV     DX,OFFSET MNOTDIR
        JMP     SHORT RD7
RD5:    MOV     AX,WORD PTR DENTRY+1AH
        MOV     DX,WORD PTR DENTRY+14H
        MOV     WORD PTR CURDIR,AX
        MOV     WORD PTR CURDIR+2,DX
        OR      AX,DX                   ; ".." to the root is cluster 0
        JNZ     RD0
        MOV     AX,WORD PTR ROOTCL
        MOV     DX,WORD PTR ROOTCL+2
        MOV     WORD PTR CURDIR,AX
        MOV     WORD PTR CURDIR+2,DX
        JMP     SHORT RD0
RD7:    CALL    PUTS
        MOV     SI,BX
        CALL    PUTZ
        CALL    CRLF
RD8:    MOV     FAILED,1
        STC
RD9:    POP     BX
        POP     SI
        POP     DX
        POP     AX
        RET

; ===========================================================================
; DIR command
; ===========================================================================
DODIR:  MOV     SI,TOK2
        OR      SI,SI
        JNZ     DR0
        MOV     SI,OFFSET CMDLN+129     ; empty string at the end of CMDLN
DR0:    CALL    RESDIR
        JNC     DR1
        RET
DR1:    MOV     DX,OFFSET MDIRHDR
        CALL    PUTS
        MOV     DX,OFFSET MBSLASH
        CMP     BYTE PTR [SI],'\'
        JE      DR1A
        CALL    PUTS
DR1A:   CALL    PUTZ
        CALL    CRLF
        CALL    CRLF
        MOV     NFILES,0
        MOV     NDIRS,0
        MOV     WORD PTR TOTAL,0
        MOV     WORD PTR TOTAL+2,0
        MOV     AX,WORD PTR CURDIR
        MOV     DX,WORD PTR CURDIR+2
        CALL    DIRINIT
DR2:    CALL    DIRNEXT
        JC      DR3
        CALL    PRENT
        JMP     SHORT DR2
DR3:    OR      AL,AL
        JZ      DR4
        RET                             ; read error, already reported
DR4:    CALL    CRLF
        MOV     AX,NFILES
        XOR     DX,DX
        MOV     CX,8
        CALL    DEC32W
        MOV     DX,OFFSET MFILES
        CALL    PUTS
        MOV     AX,WORD PTR TOTAL
        MOV     DX,WORD PTR TOTAL+2
        MOV     CX,1
        CALL    DEC32W
        MOV     DX,OFFSET MBYTES
        CALL    PUTS
        MOV     AX,NDIRS
        CALL    DEC16
        MOV     DX,OFFSET MDIRS
        CALL    PUTS
        RET

; PRENT: print one directory entry (SI) in DIR format.
PRENT:  PUSH    AX
        PUSH    CX
        PUSH    DX
        PUSH    SI
        MOV     CX,8                    ; name
PE1:    MOV     DL,[SI]
        CALL    PUTC
        INC     SI
        LOOP    PE1
        MOV     DL,' '
        CALL    PUTC
        MOV     CX,3                    ; extension
PE2:    MOV     DL,[SI]
        CALL    PUTC
        INC     SI
        LOOP    PE2
        POP     SI
        PUSH    SI
        TEST    BYTE PTR [SI+0BH],10H
        JZ      PE3
        MOV     DX,OFFSET MDIRTAG
        CALL    PUTS
        INC     NDIRS
        JMP     SHORT PE4
PE3:    MOV     AX,[SI+1CH]
        MOV     DX,[SI+1EH]
        ADD     WORD PTR TOTAL,AX
        ADC     WORD PTR TOTAL+2,DX
        MOV     CX,10
        CALL    DEC32W
        INC     NFILES
PE4:    MOV     DX,OFFSET MSPC2
        CALL    PUTS
        MOV     AX,[SI+18H]             ; date: mm-dd-yy
        PUSH    AX
        MOV     CL,5
        SHR     AX,CL
        AND     AL,0FH
        CALL    DEC2
        MOV     DL,'-'
        CALL    PUTC
        POP     AX
        PUSH    AX
        AND     AL,1FH
        CALL    DEC2
        MOV     DL,'-'
        CALL    PUTC
        POP     AX
        MOV     CL,9
        SHR     AX,CL
        ADD     AX,80
        MOV     CL,100
        DIV     CL                      ; AH = year mod 100
        MOV     AL,AH
        CALL    DEC2
        MOV     DX,OFFSET MSPC2
        CALL    PUTS
        MOV     AX,[SI+16H]             ; time: hh:mm
        PUSH    AX
        MOV     CL,11
        SHR     AX,CL
        CALL    DEC2
        MOV     DL,':'
        CALL    PUTC
        POP     AX
        MOV     CL,5
        SHR     AX,CL
        AND     AL,3FH
        CALL    DEC2
        CALL    CRLF
        POP     SI
        POP     DX
        POP     CX
        POP     AX
        RET

; ===========================================================================
; GET command
; ===========================================================================
; CHKDEST: refuse a destination on A: or B:.  CF set if refused.
CHKDEST: PUSH   AX
        PUSH    DX
        PUSH    SI
        MOV     SI,TOK3
        OR      SI,SI
        JZ      CK1
        CMP     BYTE PTR [SI+1],':'
        JNE     CK1
        MOV     AL,[SI]
        SUB     AL,'A'
        JMP     SHORT CK2
CK1:    MOV     AH,19H                  ; current drive, 0 = A:
        INT     21H
CK2:    CMP     AL,1
        JA      CK3
        MOV     DX,OFFSET MDRVAB
        CALL    PUTS
        MOV     FAILED,1
        STC
        JMP     SHORT CK9
CK3:    CLC
CK9:    POP     SI
        POP     DX
        POP     AX
        RET

; SETDEST: decide whether the destination is a folder (DISDIR = 1) or a
; file name.  CF set on failure (message printed).
SETDEST: PUSH   AX
        PUSH    CX
        PUSH    DX
        PUSH    SI
        MOV     DISDIR,1
        MOV     SI,TOK3
        OR      SI,SI
        JZ      SD8                     ; no destination: current folder
SD1:    CMP     BYTE PTR [SI],0         ; last character
        JE      SD2
        INC     SI
        JMP     SHORT SD1
SD2:    MOV     AL,[SI-1]
        CMP     AL,'\'
        JE      SD8
        CMP     AL,':'
        JE      SD8
        MOV     AX,4300H                ; existing folder?
        MOV     DX,TOK3
        INT     21H
        JC      SD3
        TEST    CX,10H
        JNZ     SD8
SD3:    CMP     LISTN,1                 ; a file name needs exactly one file
        JNE     SD4
        CMP     WILD,0
        JNE     SD4
        MOV     DISDIR,0
        JMP     SHORT SD8
SD4:    MOV     DX,OFFSET MDESTNF
        CALL    PUTS
        MOV     SI,TOK3
        CALL    PUTZ
        CALL    CRLF
        MOV     FAILED,1
        STC
        JMP     SHORT SD9
SD8:    CLC
SD9:    POP     SI
        POP     DX
        POP     CX
        POP     AX
        RET

; MKDEST: build DESTP for the entry at SI.
MKDEST: PUSH    AX
        PUSH    BX
        PUSH    SI
        PUSH    DI
        MOV     BX,SI                   ; entry pointer
        MOV     DI,OFFSET DESTP
        MOV     SI,TOK3
        OR      SI,SI
        JZ      MD3
MD1:    MOV     AL,[SI]                 ; copy the destination text
        OR      AL,AL
        JZ      MD2
        MOV     [DI],AL
        INC     DI
        INC     SI
        JMP     SHORT MD1
MD2:    CMP     DISDIR,0
        JE      MD9                     ; plain file name
        MOV     AL,[DI-1]
        CMP     AL,'\'
        JE      MD3
        CMP     AL,':'
        JE      MD3
        MOV     BYTE PTR [DI],'\'
        INC     DI
MD3:    MOV     SI,BX
        CALL    FMTNAME
MD9:    MOV     BYTE PTR [DI],0
        POP     DI
        POP     SI
        POP     BX
        POP     AX
        RET

; CHKESC: CF set if Esc was pressed.
CHKESC: PUSH    AX
        MOV     AH,01H
        INT     16H
        JZ      CE8
        MOV     AH,00H
        INT     16H
        CMP     AL,27
        JNE     CE8
        STC
        JMP     SHORT CE9
CE8:    CLC
CE9:    POP     AX
        RET

; COPYONE: copy the file whose entry is at SI.  CF set on failure.
COPYONE: PUSH   AX
        PUSH    BX
        PUSH    CX
        PUSH    DX
        PUSH    SI
        PUSH    DI
        MOV     AX,[SI+1AH]
        MOV     DX,[SI+14H]
        MOV     WORD PTR CPCL,AX
        MOV     WORD PTR CPCL+2,DX
        MOV     AX,[SI+1CH]
        MOV     DX,[SI+1EH]
        MOV     WORD PTR RLEFT,AX
        MOV     WORD PTR RLEFT+2,DX
        MOV     AX,[SI+16H]
        MOV     FTIME,AX
        MOV     AX,[SI+18H]
        MOV     FDATE,AX
        CALL    MKDEST
        MOV     DI,OFFSET NAMESTR
        CALL    FMTNAME
        MOV     SI,OFFSET NAMESTR
        CALL    PUTZ
        MOV     DX,OFFSET MARROW
        CALL    PUTS
        MOV     SI,OFFSET DESTP
        CALL    PUTZ
        MOV     DL,' '
        CALL    PUTC
        MOV     AH,3CH                  ; create
        XOR     CX,CX
        MOV     DX,OFFSET DESTP
        INT     21H
        JNC     CO1
        MOV     DX,OFFSET MCREATE
        CALL    PUTS
        MOV     SI,OFFSET DESTP
        CALL    PUTZ
        CALL    CRLF
        JMP     COFAIL
CO1:    MOV     HANDLE,AX
        MOV     AX,WORD PTR CPCL
        MOV     DX,WORD PTR CPCL+2
        CALL    WINIT
CO2:    MOV     AX,WORD PTR RLEFT       ; anything left?
        OR      AX,WORD PTR RLEFT+2
        JNZ     CO3
        JMP     CODONE
CO3:    CALL    CHKESC
        JNC     CO4
        MOV     DX,OFFSET MABORT
        CALL    PUTS
        JMP     CODEL
CO4:    CALL    NEXTRUN
        JNC     CO5
        JMP     CODEL                   ; read error, already reported
CO5:    JCXZ    COSHORT
        CALL    RDLBA
        JNC     CO6
        JMP     CODEL
CO6:    XCHG    CH,CL                   ; bytes = sectors * 512
        SHL     CX,1
        CMP     WORD PTR RLEFT+2,0
        JNE     CO7
        CMP     CX,WORD PTR RLEFT
        JBE     CO7
        MOV     CX,WORD PTR RLEFT       ; last part of the file
CO7:    MOV     AH,40H
        MOV     BX,HANDLE
        MOV     DX,BUFPTR
        INT     21H
        JC      COFULL
        CMP     AX,CX
        JNE     COFULL
        SUB     WORD PTR RLEFT,CX
        SBB     WORD PTR RLEFT+2,0
        ADD     WORD PTR TOTAL,CX
        ADC     WORD PTR TOTAL+2,0
        MOV     DL,'.'
        CALL    PUTC
        JMP     CO2
COSHORT: MOV    DX,OFFSET MSHORT
        CALL    PUTS
        JMP     SHORT CODEL
COFULL: MOV     DX,OFFSET MFULL
        CALL    PUTS
        MOV     SI,OFFSET DESTP
        CALL    PUTZ
        CALL    CRLF
CODEL:  MOV     AH,3EH                  ; close and delete the partial file
        MOV     BX,HANDLE
        INT     21H
        MOV     AH,41H
        MOV     DX,OFFSET DESTP
        INT     21H
COFAIL: MOV     FAILED,1
        STC
        JMP     SHORT CO9
CODONE: MOV     AX,5701H                ; same date and time as the source
        MOV     BX,HANDLE
        MOV     CX,FTIME
        MOV     DX,FDATE
        INT     21H
        MOV     AH,3EH
        INT     21H
        MOV     DX,OFFSET MOKC
        CALL    PUTS
        CLC
CO9:    POP     DI
        POP     SI
        POP     DX
        POP     CX
        POP     BX
        POP     AX
        RET

; DOGET: GCOPY GET path [dest]
DOGET:  MOV     SI,TOK2                 ; split path at the last "\"
        MOV     LASTBS,0
GT1:    MOV     AL,[SI]
        OR      AL,AL
        JZ      GT2
        CMP     AL,'\'
        JNE     GT1A
        MOV     LASTBS,SI
GT1A:   INC     SI
        JMP     SHORT GT1
GT2:    MOV     SI,LASTBS
        OR      SI,SI
        JNZ     GT3
        MOV     AX,TOK2                 ; no "\": file in the root
        MOV     NAMEP,AX
        MOV     SI,OFFSET CMDLN+129     ; empty folder path
        CALL    RESDIR
        JMP     SHORT GT4
GT3:    MOV     BYTE PTR [SI],0         ; folder part = TOK2 up to "\"
        INC     SI
        MOV     NAMEP,SI
        MOV     SI,TOK2
        CALL    RESDIR
        MOV     SI,LASTBS
        MOV     BYTE PTR [SI],'\'
GT4:    JNC     GT5
        RET
GT5:    MOV     SI,NAMEP
        CMP     BYTE PTR [SI],0
        JNE     GT6
        MOV     DX,OFFSET MUSAGE
        CALL    PUTS
        RET
GT6:    CALL    MKNAME
        MOV     LISTN,0                 ; collect matching files
        MOV     AX,WORD PTR CURDIR
        MOV     DX,WORD PTR CURDIR+2
        CALL    DIRINIT
GT7:    CALL    DIRNEXT
        JC      GT9
        TEST    BYTE PTR [SI+0BH],18H   ; skip folders and labels
        JNZ     GT7
        CALL    NMATCH
        JNE     GT7
        CMP     LISTN,MAXLIST
        JAE     GT8
        MOV     AX,LISTN
        MOV     CL,5
        SHL     AX,CL
        MOV     DI,LISTPTR
        ADD     DI,AX
        MOV     CX,16
        REP     MOVSW
        INC     LISTN
        JMP     SHORT GT7
GT8:    MOV     DX,OFFSET MMANY
        CALL    PUTS
        XOR     AL,AL
GT9:    OR      AL,AL
        JZ      GT10
        RET                             ; read error, already reported
GT10:   CMP     LISTN,0
        JNE     GT11
        MOV     DX,OFFSET MNOTFND
        CALL    PUTS
        MOV     SI,TOK2
        CALL    PUTZ
        CALL    CRLF
        MOV     FAILED,1
        RET
GT11:   CALL    SETDEST
        JNC     GT12
        RET
GT12:   MOV     WORD PTR TOTAL,0
        MOV     WORD PTR TOTAL+2,0
        CALL    CRLF
        CALL    TICKS32
        MOV     T0,AX
        MOV     T0+2,DX
        MOV     SI,LISTPTR
        MOV     CX,LISTN
GT13:   CALL    COPYONE
        JC      GT14
        ADD     SI,32
        LOOP    GT13
GT14:   CALL    TICKS32                 ; summary: KB, seconds, KB/s
        SUB     AX,T0
        SBB     DX,T0+2
        JNC     GT14A
        ADD     AX,00B0H                ; ran past midnight: the BIOS count
        ADC     DX,0018H                ; restarts at 0 after 1800B0H ticks
GT14A:  MOV     BX,AX
        OR      BX,DX
        JNZ     GT15
        INC     AX
GT15:   MOV     BX,AX                   ; DI:BX = ticks
        MOV     DI,DX
        MOV     DX,OFFSET MCOPIED
        CALL    PUTS
        MOV     AX,WORD PTR TOTAL       ; KB = bytes / 1024
        MOV     DX,WORD PTR TOTAL+2
        MOV     CX,10
GT16:   SHR     DX,1
        RCR     AX,1
        LOOP    GT16
        MOV     CX,1
        CALL    DEC32W
        PUSH    DX                      ; keep all 32 bits of KB
        PUSH    AX
        MOV     DX,OFFSET MKBIN
        CALL    PUTS
        PUSH    BX
        PUSH    DI
        MOV     AX,BX                   ; seconds in tenths = ticks*100/182
        MOV     DX,DI
        MOV     CX,100
        CALL    MUL32
        MOV     BX,182
        XOR     DI,DI
        CALL    DIV32
        CALL    PTENTH
        POP     DI
        POP     BX
        MOV     DX,OFFSET MSECEQ
        CALL    PUTS
        POP     AX                      ; KB/s in tenths = KB*182/ticks
        POP     DX
        MOV     CX,182
        CALL    MUL32
        CALL    DIV32
        CALL    PTENTH
        MOV     DX,OFFSET MKBS
        CALL    PUTS
        RET

; ===========================================================================
; Command line
; ===========================================================================
; PARSE: copy the command tail upper case, split it into TOK1..TOK3.
PARSE:  MOV     SI,81H
        MOV     DI,OFFSET CMDLN
        MOV     CL,BYTE PTR DS:[80H]
        XOR     CH,CH
        CMP     CX,126
        JBE     PA1
        MOV     CX,126
PA1:    JCXZ    PA4
PA2:    LODSB
        CMP     AL,13
        JE      PA4
        CMP     AL,'a'
        JB      PA3
        CMP     AL,'z'
        JA      PA3
        SUB     AL,20H
PA3:    CMP     AL,'/'
        JNE     PA3A
        MOV     AL,'\'
PA3A:   STOSB
        LOOP    PA2
PA4:    MOV     BYTE PTR [DI],0
        MOV     SI,OFFSET CMDLN
        CALL    NEXTTOK
        MOV     TOK1,DX
        CALL    NEXTTOK
        MOV     TOK2,DX
        CALL    NEXTTOK
        MOV     TOK3,DX
        RET

; NEXTTOK: DX = next token at SI (0 if none), token ends with 0.
NEXTTOK: XOR    DX,DX
NT1:    MOV     AL,[SI]
        CMP     AL,' '
        JE      NT2
        CMP     AL,9
        JNE     NT3
NT2:    INC     SI
        JMP     SHORT NT1
NT3:    OR      AL,AL
        JZ      NT9
        MOV     DX,SI
NT4:    MOV     AL,[SI]
        OR      AL,AL
        JZ      NT9
        CMP     AL,' '
        JE      NT5
        CMP     AL,9
        JE      NT5
        INC     SI
        JMP     SHORT NT4
NT5:    MOV     BYTE PTR [SI],0
        INC     SI
NT9:    RET

; STREQ: ZF set if ASCIIZ strings at SI and DI are equal.
STREQ:  PUSH    AX
        PUSH    SI
        PUSH    DI
SE1:    MOV     AL,[SI]
        CMP     AL,[DI]
        JNE     SE9
        INC     SI
        INC     DI
        OR      AL,AL
        JNZ     SE1
SE9:    POP     DI
        POP     SI
        POP     AX
        RET

; ===========================================================================
; Main program
; ===========================================================================
MAIN:   CLD
        MOV     DX,OFFSET MBANNER
        CALL    PUTS
        MOV     AX,OFFSET BUFAREA       ; memory: DMA buffers, FAT, list
        ADD     AX,2*BUFLEN
        MOV     FATPTR,AX
        ADD     AX,512
        MOV     LISTPTR,AX
        ADD     AX,MAXLIST*32+1024      ; plus room for the stack
        JC      NOMEM
        CMP     AX,SP
        JB      MEMOK
NOMEM:  MOV     DX,OFFSET MNOMEM
        CALL    PUTS
        MOV     AX,4C02H
        INT     21H
MEMOK:  CALL    SETBUF
        CALL    PARSE
        MOV     SI,TOK1
        OR      SI,SI
        JZ      USAGE
        MOV     DI,OFFSET VDIR
        CALL    STREQ
        JE      CMDDIR
        MOV     DI,OFFSET VGET
        CALL    STREQ
        JE      CMDGET
USAGE:  MOV     DX,OFFSET MUSAGE
        CALL    PUTS
        MOV     AX,4C01H
        INT     21H

CMDDIR: CALL    DAOPEN
        JC      FINISH
        CALL    MOUNT
        JC      FINISH
        CALL    DODIR
        JMP     SHORT FINISH

CMDGET: CMP     TOK2,0
        JE      USAGE
        CALL    CHKDEST
        JC      EXIT
        CALL    DAOPEN
        JC      FINISH
        CALL    MOUNT
        JC      FINISH
        CALL    DOGET

FINISH: CALL    DACLOSE
EXIT:   MOV     AL,FAILED
        MOV     AH,4CH
        INT     21H


BUFAREA LABEL   BYTE                    ; DMA buffers, FAT cache, list (not in file)

CODE    ENDS
        END     START
