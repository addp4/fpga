; z486 bring-up firmware for z486_uart_soc: talks over COM1 (polled 16550
; subset at 0x3F8), tests the 64 KB RAM, then loops printing a counter and
; echoing received characters.
;
; Image: 64 KB, mapped at F000:0000 (physical 0xF0000, aliased at
; 0xFFFF0000). The reset vector at offset 0xFFF0 jumps to start.
; Assemble: nasm -f bin -o hello.bin hello.asm

bits 16
org 0

COM1     equ 0x3f8
LSR      equ COM1 + 5
POST     equ 0x80
RAM_TOP  equ 0x10000            ; 64 KB of RAM at 0000:0000

%ifndef LOOP_DELAY
%define LOOP_DELAY 3000000      ; poll iterations per line; each does an I/O
                                ; read, so this is a guess to tune on hardware
%endif

start:
    cli
    cld
    mov al, 0x01
    out POST, al

    mov ax, cs                  ; strings live in the ROM segment
    mov ds, ax

    ; RAM test before using the stack: write each word's own offset, then
    ; its complement, over the whole 64 KB, reading back each time.
    xor ax, ax
    mov es, ax
    mov al, 0x02
    out POST, al

    xor di, di
.fill1:
    mov [es:di], di
    add di, 2
    jnz .fill1
.check1:
    cmp [es:di], di
    jne ram_fail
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
    jne ram_fail
    add di, 2
    jnz .check2

    ; byte writes: odd bytes only, then check the even ones were untouched
    mov di, 1
.fill3:
    mov byte [es:di], 0x5a
    add di, 2
    jnc .fill3
    xor di, di
.check3:
    mov ax, di
    not ax
    cmp byte [es:di], al
    jne ram_fail
    cmp byte [es:di+1], 0x5a
    jne ram_fail
    add di, 2
    jnz .check3

    ; RAM works: set up a stack at the top of it
    xor ax, ax
    mov ss, ax
    mov sp, 0xfffe
    mov al, 0x03
    out POST, al

    mov si, msg_banner
    call puts
    mov si, msg_ram_ok
    call puts

    xor ebx, ebx                ; line counter
main_loop:
    mov si, msg_tick
    call puts
    mov eax, ebx
    call puthex32
    mov si, msg_crlf
    call puts

    mov al, bl
    out POST, al
    inc ebx

    mov ecx, LOOP_DELAY
.wait:
    mov dx, LSR                 ; echo any received character
    in al, dx
    test al, 0x01
    jz .no_rx
    mov dx, COM1
    in al, dx
    call putc
.no_rx:
    dec ecx
    jnz .wait
    jmp main_loop

ram_fail:
    ; no stack here: report with inline polling only
    mov al, 0xee
    out POST, al
    mov si, msg_ram_fail
.next:
    mov al, [si]
    test al, al
    jz .halt
.busy:
    mov dx, LSR
    in al, dx
    test al, 0x20
    jz .busy
    mov al, [si]
    mov dx, COM1
    out dx, al
    inc si
    jmp .next
.halt:
    hlt
    jmp .halt

; ------------------------------------------------------------------ helpers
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

msg_banner   db 13, 10, "z486 on QMTech XC7K325T: hello from x86 firmware", 13, 10, 0
msg_ram_ok   db "RAM 64 KB: OK (word, complement and byte tests)", 13, 10
             db "Type to echo.", 13, 10, 0
msg_ram_fail db 13, 10, "RAM test FAILED", 13, 10, 0
msg_tick     db "tick ", 0
msg_crlf     db 13, 10, 0

; ------------------------------------------------------------------ reset
times 0xfff0 - ($ - $$) db 0xff
reset_vector:
    jmp 0xf000:start
times 0x10000 - ($ - $$) db 0xff
