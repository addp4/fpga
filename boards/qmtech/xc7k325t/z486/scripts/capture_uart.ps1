# Capture the debug UART (8N1, default 1 Mbaud as build_pc.tcl sets it) to a
# file for -Seconds, rewriting the file as bytes arrive. Start it before
# loading a bitstream to catch the
# banner. Only one program can hold the port at a time.
#   powershell -File scripts/capture_uart.ps1 -Seconds 120 [-Port COM3] [-Baud 1000000] [-Out file]
param([int]$Seconds = 60, [string]$Port = "COM3", [int]$Baud = 1000000, [string]$Out = "$env:TEMP\com3.log")
$p = New-Object System.IO.Ports.SerialPort $Port, $Baud, 'None', 8, 'One'
$p.Open()
$sb = New-Object System.Text.StringBuilder
$end = (Get-Date).AddSeconds($Seconds)
while ((Get-Date) -lt $end) {
    $s = $p.ReadExisting()
    if ($s) {
        [void]$sb.Append($s)
        [System.IO.File]::WriteAllText($Out, $sb.ToString())
    }
    Start-Sleep -Milliseconds 100
}
$p.Close()
[System.IO.File]::WriteAllText($Out, $sb.ToString())
"BYTES $($sb.Length)"
