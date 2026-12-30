; CMPTEST.CMD - the 8086 half of compare86.py (8080 model). The Zig half is
; src/user/test_progs/cmptest.zig: keep the two in step, call by call.
        org 0
        times 0x100 db 0

%macro BDOS 1
        mov cl,%1
        int 0xE0
%endmacro
%macro FCB 2                    ; clear the FCB and put a name in it
        mov si,%2
        mov di,%1
        call setfcb
%endmacro
%macro CALLF 2                  ; function on an FCB
        mov dx,%2
        BDOS %1
%endmacro
%macro MARK 1                   ; an open that fails: a line in the trace
        mov byte [nmark+6],%1
        FCB fcb,nmark
        CALLF 15,fcb
%endmacro

start:  mov ax,cs
        mov ds,ax
        mov es,ax
        cld
        mov dx,buf
        BDOS 26

        MARK '1'                ; --- part 1: one of each file function
        FCB fcb,nall
        CALLF 17,fcb
.next:  cmp al,0xFF
        je .sdone
        CALLF 18,fcb
        jmp .next
.sdone: FCB fcb,ndat
        CALLF 22,fcb            ; make
        mov cx,3
.wr:    push cx
        mov al,cl
        mov di,buf
        mov cx,128
        rep stosb
        CALLF 21,fcb            ; write sequential
        pop cx
        loop .wr
        CALLF 16,fcb            ; close
        FCB fcb,ndat
        CALLF 15,fcb            ; open
.rd:    CALLF 20,fcb            ; read sequential to the end
        or al,al
        jz .rd
        mov word [fcb+33],1
        mov byte [fcb+35],0
        CALLF 33,fcb            ; read random
        mov byte [buf],0x55
        CALLF 34,fcb            ; write random
        CALLF 36,fcb            ; set random record
        CALLF 42,fcb            ; lock record
        CALLF 43,fcb            ; unlock record
        CALLF 16,fcb
        FCB fcb,ndat
        CALLF 35,fcb            ; file size
        FCB fcb,ndat
        mov si,ndat2
        mov di,fcb+17
        mov cx,11
        rep movsb
        CALLF 23,fcb            ; rename
        FCB fcb,ndat2
        CALLF 30,fcb            ; set attributes
        FCB fcb,ndat2
        CALLF 19,fcb            ; delete

        FCB fcb,nbig            ; --- part 2: read 4096 records
        CALLF 15,fcb
        mov word [count],4096
        FCB fcb2,nmark2
        CALLF 15,fcb2
.big:   CALLF 20,fcb
        or al,al
        jnz .bend
        dec word [count]
        jnz .big
.bend:  mov byte [nmark+6],'3'
        FCB fcb2,nmark
        CALLF 15,fcb2

        mov bp,4                ; --- part 3: 200000 calls that send nothing
.outer: mov di,50000
.calls: push di
        push bp
        BDOS 25                 ; current disk
        pop bp
        pop di
        dec di
        jnz .calls
        dec bp
        jnz .outer
        MARK '4'

        mov dx,msg
        BDOS 9
        BDOS 0

setfcb: push si
        push di
        xor al,al
        mov cx,36
        rep stosb
        pop di
        pop si
        inc di
        mov cx,11
        rep movsb
        ret

nall:   db '???????????'
nmark:  db 'MARK  ? $$$'
nmark2: db 'MARK  2 $$$'
ndat:   db 'CMPDAT  TMP'
ndat2:  db 'CMPDAT2 TMP'
nbig:   db 'BIG     DAT'
msg:    db 'CMPTEST done',13,10,'$'
count:  dw 0
fcb:    times 36 db 0
fcb2:   times 36 db 0
buf:    times 128 db 0
