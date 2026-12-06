; z486 DDR3 bring-up firmware for z486_uart_soc with EXT_RAM = 1: all RAM is
; the lower 128 MB of the board's DDR3, behind z486_ddr_axi_bridge. Talks
; over COM1.
;
; Steps (POST code in brackets, shown on LEDs D2/D3 as its low two bits):
;   [01] banner, before any DDR3 access (no stack: BP-return calls)
;   [02] first DDR3 write and read at 0000:0000
;   [03] 64 KB test of segment 0 (word, complement, byte), then stack there
;   [04] conventional memory 0x10000-0xEFFFF, one dot per 64 KB
;   [05] unreal mode (FS = flat 4 GB), then 1 MB write/read timing
;   [06] L1 cache on (CR0.CD = CR0.NW = 0), timing again, conventional again
;   [07+] endless passes over 1 MB..TOP_MB with a new pattern each pass;
;         POST = pass count. A failure prints address/expected/got, POST EE.
;         TOP_MB is at most 128: the z486 L1 tags hold only 27 address bits
;         (PHYS_ADDR_BITS), so writes above 128 MB alias cached lines (they
;         overwrote this loop's own code at F000:01A0 on hardware).
;
; Timing uses the SoC's cycle counter at I/O port 0x88 (CPU clocks).
; Image: 64 KB at F000:0000, reset vector at FFFF:0000 -> F000:FFF0.
; Assemble: nasm -f bin -o ddr3.bin ddr3.asm [-DTOP_MB=64]

bits 16
org 0

COM1     equ 0x3f8
LSR      equ COM1 + 5
POST     equ 0x80
CYCLES   equ 0x88

%ifndef TOP_MB
%define TOP_MB 128              ; multiple of 16, at most 128 (z486 L1 limit)
%endif

; Call without a stack: return address in BP.
%macro NCALL 1
    mov bp, %%ret
    jmp %1
%%ret:
%endmacro

%macro POSTCODE 1
    mov al, %1
    out POST, al
%endmacro

start:
    cli
    cld
    POSTCODE 0x01
    mov ax, cs                  ; strings live in the ROM segment
    mov ds, ax
    mov si, msg_banner
    NCALL nputs

    ; ---------------------------------------------------------- first touch
    POSTCODE 0x02
    xor ax, ax
    mov es, ax
    mov dword [es:0], 0x12345678
    mov eax, [es:0]
    cmp eax, 0x12345678
    je .first_ok
    mov si, msg_first_bad
    NCALL nputs
    mov eax, [es:0]
    NCALL nputhex32
    jmp halt
.first_ok:
    mov si, msg_first_ok
    NCALL nputs

    ; ---------------------------------------------------------- segment 0
    POSTCODE 0x03
    xor di, di
.fill1:
    mov [es:di], di
    add di, 2
    jnz .fill1
.check1:
    cmp [es:di], di
    jne seg0_fail
    add di, 2
    jnz .check1
.fill2:
    mov ax, di
    not ax
    mov [es:di], ax
    add di, 2
    jnz .fill2
.check2:
    mov ax, di
    not ax
    cmp [es:di], ax
    jne seg0_fail
    add di, 2
    jnz .check2
    mov di, 1                   ; odd bytes only, then check the even ones
.fill3:
    mov byte [es:di], 0x5a
    add di, 2
    jnc .fill3
    xor di, di
.check3:
    mov ax, di
    not ax
    cmp byte [es:di], al
    jne seg0_fail
    cmp byte [es:di+1], 0x5a
    jne seg0_fail
    add di, 2
    jnz .check3

    xor ax, ax                  ; stack at the top of segment 0
    mov ss, ax
    mov sp, 0xfffe
    mov si, msg_seg0_ok
    call puts

    ; ---------------------------------------------------------- conventional
    POSTCODE 0x04
    mov si, msg_conv
    call puts
    call conv_test
    mov si, msg_ok
    call puts

    ; ---------------------------------------------------------- above 1 MB
    POSTCODE 0x05
    call enter_unreal
    mov si, msg_unreal
    call puts
    mov si, msg_cache_off
    call puts
    call timing

    POSTCODE 0x06
    mov eax, cr0
    and eax, 0x9fffffff         ; CD = NW = 0: L1 on, write-through
    mov cr0, eax
    mov si, msg_cache_on
    call puts
    call timing
    mov si, msg_conv
    call puts
    call conv_test
    mov si, msg_ok
    call puts

    ; ---------------------------------------------------------- soak
    mov si, msg_high
    call puts
    xor ebx, ebx                ; pass number
.pass:
    inc ebx
    mov al, bl
    add al, 6
    out POST, al
    mov si, msg_pass
    call puts
    mov eax, ebx
    call puthex32
    mov al, ' '
    call putc
    mov edx, ebx
    imul edx, edx, 0x9e3779b9   ; this pass's pattern
    call high_test
    mov si, msg_ok
    call puts
    jmp .pass

; ------------------------------------------------------------------ tests
; Conventional memory 0x10000-0xEFFFF: each dword holds its linear address.
conv_test:
    push bx
    mov bx, 0x1000
.seg:
    mov es, bx
    movzx ebp, bx
    shl ebp, 4                  ; segment's linear base
    xor edi, edi
.fill:
    lea eax, [ebp+edi]
    mov [es:di], eax
    add di, 4
    jnz .fill
.check:
    lea eax, [ebp+edi]
    mov ecx, [es:di]
    cmp ecx, eax
    jne .bad
    add di, 4
    jnz .check
    mov al, '.'
    call putc
    add bx, 0x1000
    cmp bx, 0xf000
    jb .seg
    pop bx
    ret
.bad:
    lea edx, [ebp+edi]
    jmp mem_fail

; 1 MB..TOP_MB through FS (flat): each dword = address XOR EDX.
; Prints 'w' per 16 MB written, then 'r' per 16 MB checked.
high_test:
    mov esi, 0x100000
.fill:
    mov eax, esi
    xor eax, edx
    mov [fs:esi], eax
    add esi, 4
    test esi, 0xffffff
    jnz .fill
    mov al, 'w'
    call putc
    cmp esi, TOP_MB * 0x100000
    jb .fill
    mov esi, 0x100000
.check:
    mov eax, esi
    xor eax, edx
    mov ecx, [fs:esi]
    cmp ecx, eax
    jne .bad
    add esi, 4
    test esi, 0xffffff
    jnz .check
    mov al, 'r'
    call putc
    cmp esi, TOP_MB * 0x100000
    jb .check
    ret
.bad:
    mov edx, esi
    jmp mem_fail

; Write then read 1 MB at 1 MB (sequential dwords), printing CPU clocks.
timing:
    in eax, CYCLES
    mov edi, eax
    mov esi, 0x100000
.w:
    mov [fs:esi], esi
    add esi, 4
    cmp esi, 0x200000
    jb .w
    in eax, CYCLES
    sub eax, edi
    mov si, msg_wr
    call report

    in eax, CYCLES
    mov edi, eax
    mov esi, 0x100000
.r:
    mov eax, [fs:esi]
    add esi, 4
    cmp esi, 0x200000
    jb .r
    in eax, CYCLES
    sub eax, edi
    mov si, msg_rd
    call report
    ret

; SI = label, EAX = clocks for 2^18 dwords: prints "label XXXXXXXX clocks,
; N per dword".
report:
    push eax
    call puts
    call puthex32
    mov si, msg_clocks
    call puts
    pop eax
    shr eax, 18
    call putdec
    mov si, msg_per_dword
    call puts
    ret

; Real mode with FS cached as a flat 4 GB data segment ("unreal mode").
; Interrupts are off, so no IDT is needed for the moment in protected mode.
enter_unreal:
    lgdt [gdt_ptr]
    mov eax, cr0
    or al, 1
    mov cr0, eax
    jmp short .pm
.pm:
    mov bx, 8
    mov fs, bx
    and al, 0xfe
    mov cr0, eax
    jmp short .rm
.rm:
    xor bx, bx
    mov fs, bx                  ; base 0 again; the 4 GB limit stays cached
    ret

; EDX = address, EAX = expected, ECX = read back.
mem_fail:
    push ecx
    push eax
    mov si, msg_fail_at
    call puts
    mov eax, edx
    call puthex32
    mov si, msg_expected
    call puts
    pop eax
    call puthex32
    mov si, msg_got
    call puts
    pop eax
    call puthex32
    mov si, msg_crlf
    call puts
    jmp halt

seg0_fail:                      ; no stack yet
    mov si, msg_seg0_bad
    NCALL nputs
    movzx eax, di
    NCALL nputhex32
halt:
    POSTCODE 0xee
.h:
    hlt
    jmp .h

; ------------------------------------------------------------------ output
; Stackless versions (return via BP).
nputs:                          ; DS:SI = zero-terminated string
    mov al, [si]
    test al, al
    jz .done
.busy:
    mov dx, LSR
    in al, dx
    test al, 0x20
    jz .busy
    mov al, [si]
    mov dx, COM1
    out dx, al
    inc si
    jmp nputs
.done:
    jmp bp

nputhex32:                      ; EAX, 8 hex digits
    mov edi, eax
    mov cx, 8
.digit:
    rol edi, 4
    mov ax, di
    and al, 0x0f
    add al, '0'
    cmp al, '9'
    jbe .out
    add al, 'A' - '9' - 1
.out:
    mov ah, al
.busy:
    mov dx, LSR
    in al, dx
    test al, 0x20
    jz .busy
    mov al, ah
    mov dx, COM1
    out dx, al
    loop .digit
    jmp bp

; Stack versions.
putc:                           ; AL = character
    push dx
    push ax
    mov dx, LSR
.busy:
    in al, dx
    test al, 0x20               ; THR empty?
    jz .busy
    pop ax
    mov dx, COM1
    out dx, al
    pop dx
    ret

puts:                           ; DS:SI = zero-terminated string
    push ax
.next:
    lodsb
    test al, al
    jz .done
    call putc
    jmp .next
.done:
    pop ax
    ret

puthex32:                       ; EAX = value, printed as 8 hex digits
    push eax
    push cx
    mov cx, 8
.digit:
    rol eax, 4
    push eax
    and al, 0x0f
    add al, '0'
    cmp al, '9'
    jbe .out
    add al, 'A' - '9' - 1
.out:
    call putc
    pop eax
    loop .digit
    pop cx
    pop eax
    ret

putdec:                         ; EAX = value, printed in decimal
    push eax
    push ecx
    push edx
    push bx
    mov ecx, 10
    xor bx, bx
.div:
    xor edx, edx
    div ecx
    push dx
    inc bx
    test eax, eax
    jnz .div
.out:
    pop ax
    add al, '0'
    call putc
    dec bx
    jnz .out
    pop bx
    pop edx
    pop ecx
    pop eax
    ret

; ------------------------------------------------------------------ data
align 8
gdt:
    dq 0
    dq 0x00cf92000000ffff       ; 0x08: data, base 0, limit 4 GB, writable
gdt_ptr:
    dw 15
    dd 0xf0000 + gdt            ; linear address of gdt (ROM at 0xF0000)

msg_banner    db 13, 10, "z486 on QMTech XC7K325T: DDR3 test", 13, 10, 0
msg_first_ok  db "DDR3 first write/read: OK", 13, 10, 0
msg_first_bad db "DDR3 first write/read FAILED, read ", 0
msg_seg0_ok   db "Segment 0 (64 KB): OK", 13, 10, 0
msg_seg0_bad  db 13, 10, "Segment 0 test FAILED at offset ", 0
msg_conv      db "Conventional 64 KB-960 KB: ", 0
msg_ok        db " OK", 13, 10, 0
msg_unreal    db "Unreal mode: FS is flat", 13, 10, 0
msg_cache_off db "L1 cache off (reset state):", 13, 10, 0
msg_cache_on  db "L1 cache on:", 13, 10, 0
msg_wr        db "  write 1 MB: ", 0
msg_rd        db "  read 1 MB:  ", 0
msg_clocks    db " clocks, ", 0
msg_per_dword db " per dword", 13, 10, 0
msg_high      db "Soak test 1 MB-", %num(TOP_MB), " MB (w/r = 16 MB written/checked):", 13, 10, 0
msg_pass      db "pass ", 0
msg_fail_at   db 13, 10, "FAILED at ", 0
msg_expected  db " expected ", 0
msg_got       db " got ", 0
msg_crlf      db 13, 10, 0

; ------------------------------------------------------------------ reset
times 0xfff0 - ($ - $$) db 0xff
reset_vector:
    jmp 0xf000:start
times 0x10000 - ($ - $$) db 0xff
