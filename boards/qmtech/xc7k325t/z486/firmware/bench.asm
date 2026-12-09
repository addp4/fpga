; bench.asm - IPC microbenchmarks for the z486 PMU (DOS .COM, nasm -f bin)
;
; Runs a fixed set of kernels one after another. Each kernel is bracketed
; by markers written to I/O port 402h, which the z486-pc chipset copies to
; the debug log (UART):  "@B name\n" before, "@E name\n" after.
; tools/pmu/bench.py watches for them and reads the PMU counters between.
;
; Most kernels are generated at run time: COPIES copies of one instruction
; pattern, then DEC EBP / JNZ back to the top, run COUNT times. Each goes
; to its own buffer, never fetched before, so no stale code is cached.
; The body is at most 768 bytes, well inside the 8 KB I-cache.
;
; Loads read [SI] and stores write [DI]: the same cached dword every time.
; Interrupts stay enabled (timer, keyboard); bench.py reports how many came.
;
; The image ends with a 16-bit byte sum of everything before it, appended
; by bench.py; a mismatch (a key lost while typing it into DEBUG) prints
; "@X" and exits without running anything.

        cpu     486
        org     100h

PORT    equ     402h
GENBUF  equ     4000h           ; kernel k is generated at GENBUF + k*400h
DATABUF equ     0C000h

start:
        cld
        ; ---- self check
        mov     si, 100h
        mov     cx, csum - 100h
        xor     bx, bx
        xor     ah, ah
.sum:   lodsb
        add     bx, ax
        loop    .sum
        cmp     bx, [csum]
        je      .ok
        mov     si, s_bad
        call    out_str
        jmp     exit
.ok:
        mov     si, s_start
        call    out_str

        ; ---- data buffer
        mov     di, DATABUF
        mov     cx, 1024
        mov     ax, 0101h
        rep     stosw

        mov     bx, table
        mov     word [genptr], GENBUF
.next:  cmp     word [bx], 0
        je      .done
        push    bx
        call    run_kernel
        pop     bx
        add     bx, ENTRY
        jmp     .next
.done:
        mov     si, s_end
        call    out_str
exit:   mov     ax, 4C00h
        int     21h

; ---- run the kernel described by the table entry at BX
run_kernel:
        mov     si, [bx + E_PAT]
        or      si, si
        jz      .fixed
        ; generate COPIES copies of the pattern at [genptr]
        mov     di, [genptr]
        mov     dx, [bx + E_COPIES]
.copy:  push    si
        mov     cx, [bx + E_LEN]
        rep     movsb
        pop     si
        dec     dx
        jnz     .copy
        mov     ax, 4D66h       ; dec ebp
        stosw
        mov     ax, 850Fh       ; jnz rel16 (back to the top)
        stosw
        mov     ax, [genptr]
        sub     ax, di
        sub     ax, 2           ; relative to the end of the jnz
        stosw
        mov     al, 0C3h        ; ret
        stosb
        mov     ax, [genptr]
        add     word [genptr], 400h
        jmp     .go
.fixed: mov     ax, [bx + E_LEN]          ; routine address
.go:    mov     [target], ax
        push    bx
        mov     al, 'B'
        call    marker
        pop     bx
        push    bx
        mov     ebp, [bx + E_COUNT]
        mov     ax, 1
        mov     bx, 1
        mov     si, DATABUF
        mov     di, DATABUF + 100h
        call    [target]
        pop     bx
        mov     al, 'E'
        call    marker
        ret

; ---- "@<AL> <name>\n" to the log; the name also to the screen after 'B'
marker:
        mov     dx, PORT
        mov     ah, al
        mov     al, '@'
        out     dx, al
        mov     al, ah
        out     dx, al
        mov     al, ' '
        out     dx, al
        mov     si, [bx + E_NAME]
        push    si
        call    out_str
        pop     si
        mov     al, 0Ah
        out     dx, al
        cmp     ah, 'B'
        jne     .r
.scr:   lodsb                   ; screen: name, CR LF
        or      al, al
        jz      .crlf
        mov     dl, al
        mov     ah, 2
        int     21h
        jmp     .scr
.crlf:  mov     dl, 0Dh
        mov     ah, 2
        int     21h
        mov     dl, 0Ah
        int     21h
.r:     ret

; ---- ASCIIZ at SI to the log port (keeps AH)
out_str:
        mov     dx, PORT
.l:     lodsb
        or      al, al
        jz      .r
        out     dx, al
        jmp     .l
.r:     ret

; ---- fixed kernel: byte checksum loop, 5 instructions, one taken branch
loop5:
.outer: mov     si, DATABUF
        mov     di, DATABUF + 1024
.inner: mov     al, [si]
        add     bx, ax
        inc     si
        cmp     si, di
        jne     .inner
        dec     ebp
        jnz     .outer
        ret

; ---- kernel table
E_NAME   equ 0
E_PAT    equ 2                  ; 0 = fixed routine, address in E_LEN
E_LEN    equ 4
E_COPIES equ 6
E_COUNT  equ 8
ENTRY    equ 12

%macro K 5      ; name, pattern, len, copies, count
        dw      %1, %2, %3, %4
        dd      %5
%endmacro

table:
        K n_nop,   p_nop,   1, 256, 30000h
        K n_alu16, p_alu16, 2, 256, 30000h
        K n_alu32, p_alu32, 3, 256, 30000h
        K n_movi,  p_movi,  3, 256, 30000h
        K n_load,  p_load,  2, 256, 30000h
        K n_ldalu, p_ldalu, 2, 256, 30000h
        K n_store, p_store, 2, 256, 10000h
        K n_push,  p_push,  2, 128, 10000h
        K n_jmp,   p_jmp,   2, 256, 30000h
        K n_mul,   p_mul,   2, 64,  10000h
        K n_loop5, 0,       loop5, 0, 2000h
        dw      0

p_nop:   nop
p_alu16: add ax, bx
p_alu32: add eax, ebx
p_movi:  mov ax, 1234h
p_load:  mov ax, [si]
p_ldalu: add ax, [si]
p_store: mov [di], ax
p_push:  push ax
         pop ax
p_jmp:   jmp short $+2
p_mul:   mul bx

n_nop:   db "nop", 0
n_alu16: db "add_r16", 0
n_alu32: db "add_r32", 0
n_movi:  db "mov_r16_imm", 0
n_load:  db "load", 0
n_ldalu: db "add_r16_mem", 0
n_store: db "store", 0
n_push:  db "push_pop", 0
n_jmp:   db "jmp_taken", 0
n_mul:   db "mul_r16", 0
n_loop5: db "loop5", 0

s_start: db "@S bench 1", 0Ah, 0
s_end:   db "@Z", 0Ah, 0
s_bad:   db "@X checksum", 0Ah, 0

genptr:  dw 0
target:  dw 0

csum:                           ; bench.py appends the 16-bit byte sum here
