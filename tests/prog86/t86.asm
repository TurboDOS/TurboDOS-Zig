; T86.CMD: a 16-bit program for tests/run_cmd.py. "T86 NAME {ARGUMENTS}" runs
; one test. A test prints FAIL and a number for each check that is wrong, and
; "T86 DONE" at its end.
;
;   nasm -f bin -o t86.bin t86.asm      run_cmd.py puts the header in front
;
; Separate code and data groups. The word at 2 is the size of the code group in
; paragraphs; the data group is the rest.

        bits 16
        cpu 8086

%macro CFN 1                    ; C-function, argument in DX
        mov     cl, %1
        int     0xE0
%endmacro
%macro TFN 1                    ; T-function, CH kept
        mov     cl, %1
        int     0xDF
%endmacro
%macro CHECK 2                  ; CHECK condition, number
        j%+1    %%ok
        push    ax
        mov     al, %2
        call    fail
        pop     ax
%%ok:
%endmacro

FCB1    equ 0x5C
FCB2    equ 0x6C
TAIL    equ 0x80

        section code align=16 start=0 vstart=0
        jmp     short start
        dw      (code_end - $$ + 15) >> 4
start:  cld
        mov     si, tests               ; the first word of the command tail
.next:  mov     bx, [si]
        test    bx, bx
        jz      .none
        add     si, 2
        push    si
        mov     si, bx
        mov     di, FCB1 + 1
        mov     cx, 8
        mov     bp, [si + 8]
        repe    cmpsb
        pop     si
        jne     .next
        call    bp
        mov     dx, m_done
        CFN     9
        xor     dx, dx
        CFN     0
.none:  mov     dx, m_none
        CFN     9
        CFN     0

fail:   push    ax                      ; AL = number
        mov     dx, m_fail
        CFN     9
        pop     ax
        call    hexb
        mov     dx, m_crlf
        CFN     9
        ret

hexw:   push    ax
        mov     al, ah
        call    hexb
        pop     ax
hexb:   push    ax
        mov     cl, 4
        shr     al, cl
        call    .digit
        pop     ax
.digit: and     al, 15
        add     al, '0'
        cmp     al, '9'
        jbe     .put
        add     al, 7
.put:   mov     dl, al
        CFN     2
        ret

; --- Base page, registers, system functions ---
t_basic:
        mov     bl, [TAIL]
        xor     bh, bh
        mov     byte [TAIL + 1 + bx], '$'
        mov     dx, m_tail
        CFN     9
        mov     dx, TAIL + 1
        CFN     9
        mov     dx, m_end
        CFN     9
        cmp     byte [FCB2], 2          ; "b:mixed.txt"
        CHECK   e, 1
        cmp     word [FCB2 + 1], 'MI'
        CHECK   e, 2
        CFN     12
        cmp     bx, 0x31
        CHECK   e, 3
        TFN     12
        cmp     cl, 0x14
        CHECK   e, 4
        ; the same time from both functions, days from different years
        mov     dx, buf
        CFN     105
        xor     ch, ch
        TFN     10
        sub     bx, 0x2ACE
        cmp     bx, [buf]
        CHECK   e, 5
        cmp     dh, 24
        CHECK   b, 6
        CFN     25                      ; drive and disk parameters
        mov     dl, al
        push    dx
        TFN     20
        cmp     al, 2
        CHECK   e, 7
        cmp     bx, 32
        CHECK   e, 8
        pop     dx
        push    es
        CFN     31
        cmp     word [es:bx], 128       ; records per track
        CHECK   e, 9
        mov     al, [es:bx + 2]
        pop     es
        cmp     al, 3
        CHECK   ae, 10
        mov     dl, 0xFF                ; user number
        CFN     32
        cmp     al, 0
        CHECK   e, 11
        mov     dx, 300                 ; no such function
        CFN     200
        cmp     ax, 0
        CHECK   e, 12
        TFN     60
        cmp     al, 0
        CHECK   e, 13
        ret

; --- Files on the drive of the second argument ---
t_files:
        mov     si, FCB2                ; "B:NAME"
        mov     di, fcb
        mov     cx, 12
        rep     movsb
        call    clear
        mov     dx, fcb
        CFN     19
        call    clear
        mov     dx, fcb
        CFN     22
        cmp     al, 0
        CHECK   e, 1
        mov     dx, buf
        CFN     26
        mov     dl, 3                   ; three records at once
        CFN     44
        mov     di, buf
        mov     cx, 384
        mov     al, 'x'
        rep     stosb
        mov     byte [buf + 256], 'z'
        mov     dx, fcb
        CFN     21
        cmp     al, 0
        CHECK   e, 2
        mov     dl, 1
        CFN     44
        mov     dx, fcb
        CFN     16
        cmp     al, 0
        CHECK   e, 3

        call    clear                   ; open shared, with the length
        mov     bl, 0xFF
        mov     dx, fcb
        mov     ch, 0x0C
        TFN     44
        cmp     al, 0
        CHECK   e, 4
        cmp     word [fcb + 32], 384
        CHECK   e, 5
        cmp     word [fcb + 34], 0
        CHECK   e, 6
        mov     word [fcb + 32], 0x5500 ; T-49 leaves these alone
        mov     word [buf], 300
        mov     word [buf + 2], 0
        mov     dx, fcb
        TFN     48
        cmp     al, 0
        CHECK   e, 7
        mov     word [buf], 0
        mov     dx, fcb
        TFN     49
        cmp     al, 0
        CHECK   e, 8
        cmp     word [buf], 300
        CHECK   e, 9
        cmp     word [fcb + 32], 0x5500
        CHECK   e, 10
        mov     word [buf], 100         ; bytes 100-149
        mov     word [buf + 2], 0
        mov     word [buf + 4], 50
        mov     word [buf + 6], 0
        mov     dx, fcb
        TFN     46
        cmp     al, 0
        CHECK   e, 11
        mov     dx, fcb
        TFN     47
        cmp     al, 0
        CHECK   e, 12
        mov     word [fcb + 33], 2      ; the third record
        mov     byte [fcb + 35], 0
        mov     dx, fcb
        CFN     33
        cmp     al, 0
        CHECK   e, 13
        cmp     byte [buf], 'z'
        CHECK   e, 14
        mov     word [fcb + 33], 3
        mov     dx, fcb
        CFN     33
        cmp     al, 0
        CHECK   ne, 15
        mov     dx, fcb
        CFN     16

        mov     dl, [fcb]               ; drive status, and write protection
        dec     dl
        mov     dh, 0xFF
        TFN     21
        cmp     bx, 0x00FF
        CHECK   e, 16
        call    drive
        mov     dh, 1
        TFN     21
        call    drive
        mov     dh, 0xFF
        TFN     21
        cmp     bh, 0xFF
        CHECK   e, 17
        call    clear
        mov     dx, fcb
        CFN     19
        cmp     al, 0xFF
        CHECK   e, 18
        call    drive
        mov     dh, 0
        TFN     21
        call    clear
        mov     dx, fcb
        CFN     19
        cmp     al, 0
        CHECK   e, 19

        call    clear                   ; T-45 creates an empty file
        mov     ch, 0x0C
        mov     bl, 0
        mov     dx, fcb
        TFN     45
        cmp     al, 0
        CHECK   e, 20
        mov     dx, fcb
        CFN     16
        call    clear
        mov     dx, fcb
        CFN     15
        cmp     al, 0
        CHECK   e, 21
        cmp     byte [fcb + 15], 0
        CHECK   e, 22
        call    drive                   ; no lock on B: while a file is open
        mov     dh, 0xFF                ; (tdfsd only counts those of others)
        or      dl, dl
        jz      .remote
        TFN     25
        cmp     al, 0xFF
        CHECK   e, 26
.remote:
        mov     dx, fcb
        CFN     16
        call    clear
        mov     dx, fcb
        CFN     19

        call    drive                   ; T-19
        TFN     19
        cmp     al, 3
        CHECK   ae, 23
        cmp     bx, dx                  ; total, free
        CHECK   ae, 24
        call    drive
        mov     dh, 0
        TFN     26
        cmp     al, 0
        CHECK   e, 25
        call    drive                   ; T-25 as CHANGE uses it
        mov     dh, 0xFF
        TFN     25
        cmp     al, 0
        CHECK   e, 27
        call    drive
        mov     dh, 0
        TFN     25
        cmp     al, 0
        CHECK   e, 28
        ret

drive:  mov     dl, [fcb]
        dec     dl
        ret

clear:  mov     di, fcb + 12
        mov     cx, 24
        xor     al, al
        rep     stosb
        ret

; --- Memory: all there is, and a program loaded beside this one ---
t_memory:
        mov     word [buf + 2], 0xFFFF
        mov     dx, buf
        CFN     53
        cmp     al, 0
        CHECK   e, 1
        cmp     word [buf + 2], 0x8000  ; at least 512 KB
        CHECK   a, 2
        push    es
        mov     es, [buf]
        mov     word [es:0], 0x1234
        cmp     word [es:0], 0x1234
        CHECK   e, 3
        pop     es
        mov     dx, buf
        CFN     57
        cmp     al, 0
        CHECK   e, 4
        mov     dx, own                 ; C-function 59
        CFN     15
        cmp     al, 0
        CHECK   e, 5
        mov     dx, own
        CFN     59
        cmp     ax, 0xFFFF
        CHECK   ne, 6
        push    es
        mov     es, ax
        mov     ax, [es:3]              ; its code group
        mov     es, ax
        mov     ax, [es:0]
        pop     es
        cmp     ax, [cs:0]
        CHECK   e, 7
        ret

; --- Ways to end ---
t_spin: mov     dx, m_spin
        CFN     9
        jmp     $

t_divide:
        xor     cx, cx
        div     cx
t_video:
        mov     ax, 3
        int     0x10
t_chain:
        mov     dl, 1                   ; changes drive and user, which 0xFF keeps
        CFN     14
        mov     dl, 5
        CFN     32
        mov     dx, m_chain
        CFN     26
        mov     dl, 0xFF
        CFN     47
t_user: mov     dl, 0xFF
        CFN     32
        push    ax
        mov     dx, m_user
        CFN     9
        pop     ax
        call    hexb
        CFN     25
        call    hexb
        mov     dx, m_crlf
        CFN     9
        ret
t_drive:                                ; leaves another drive and user
        mov     dl, 1
        CFN     14
        mov     dl, 5
        CFN     32
        ret

; --- Beside another session: registers and memory stay the program's own ---
t_hold: mov     al, [FCB2 + 1]
        mov     ah, al
        mov     bx, 60
.fill:  mov     di, buf
        mov     cx, 2048
        rep     stosw
        push    ax
        push    bx
        mov     dx, 5
        CFN     141
        pop     bx
        pop     ax
        mov     di, buf
        mov     cx, 2048
        repe    scasw
        CHECK   e, 1
        dec     bx
        jnz     .fill
        ret
code_end:

        section data align=16 follows=code vstart=0
        times   0x100 db 0
tests   dw n_basic, n_files, n_memory, n_spin, n_divide, n_video, n_chain, n_user, n_drive, n_hold, 0
%macro NAME 3
%1      db %2
        times 8 - ($ - %1) db ' '
        dw %3
%endmacro
        NAME    n_basic, 'BASIC', t_basic
        NAME    n_files, 'FILES', t_files
        NAME    n_memory, 'MEMORY', t_memory
        NAME    n_spin, 'SPIN', t_spin
        NAME    n_divide, 'DIVIDE', t_divide
        NAME    n_video, 'VIDEO', t_video
        NAME    n_chain, 'CHAIN', t_chain
        NAME    n_user, 'USER', t_user
        NAME    n_drive, 'DRIVE', t_drive
        NAME    n_hold, 'HOLD', t_hold
m_done  db 'T86 DONE', 13, 10, '$'
m_none  db 'T86: no such test', 13, 10, '$'
m_fail  db 'FAIL $'
m_tail  db 'TAIL[$'
m_end   db ']'
m_crlf  db 13, 10, '$'
m_spin  db 'SPINNING$'
m_user  db 'USER AND DRIVE $'
m_chain db 'A:T86 USER', 0
own     db 1, 'T86     CMD'
        times 24 db 0
fcb     times 36 db 0
buf:
data_end:
