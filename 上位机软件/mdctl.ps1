# mdctl.ps1 -- FPGA 遥测/控制（UART，mdlink 协议），只依赖 .NET，无需 pyserial
#
#   收遥测： .\mdctl.ps1 -Port COM5 -Listen -Seconds 5
#   发命令： .\mdctl.ps1 -Port COM5 -Cmd 0x11 -Arg 0        # 关 OSD 文字
#            .\mdctl.ps1 -Port COM5 -Cmd 0x11 -Arg 1        # 开 OSD 文字
#            .\mdctl.ps1 -Port COM5 -Cmd 0x12 -Arg 0        # 关动作识别
#            .\mdctl.ps1 -Port COM5 -Cmd 0x10 -Arg 0        # AE 手动
#            .\mdctl.ps1 -Port COM5 -Cmd 0x20               # 只回一帧状态
#
# 物理帧： AA 55 | LEN(2,LE) | PAYLOAD | CRC16(2,LE)
# 命令：   PAYLOAD = 'M','C', cmd, arg
param(
    [string]$Port = "COM5",
    [int]$Baud = 921600,
    [int]$Cmd = -1,
    [int]$Arg = 0,
    [switch]$Listen,
    [int]$Seconds = 3
)

function Get-Crc16([byte[]]$data) {
    $crc = 0xFFFF
    foreach ($b in $data) {
        $crc = $crc -bxor ([int]$b -shl 8)
        for ($i = 0; $i -lt 8; $i++) {
            if ($crc -band 0x8000) { $crc = (($crc -shl 1) -bxor 0x1021) -band 0xFFFF }
            else { $crc = ($crc -shl 1) -band 0xFFFF }
        }
    }
    return $crc
}

$sp = New-Object System.IO.Ports.SerialPort $Port, $Baud, None, 8, one
$sp.ReadTimeout = 300
$sp.Open()
try {
    if ($Cmd -ge 0) {
        $payload = [byte[]](0x4D, 0x43, ($Cmd -band 0xFF), ($Arg -band 0xFF))
        $crc = Get-Crc16 $payload
        $frame = [byte[]](0xAA, 0x55, 0x04, 0x00) + $payload + [byte[]](($crc -band 0xFF), (($crc -shr 8) -band 0xFF))
        $sp.Write($frame, 0, $frame.Length)
        Write-Host ("TX: " + (($frame | ForEach-Object { $_.ToString('X2') }) -join ' '))
        Start-Sleep -Milliseconds 120
    }
    if ($Listen -or $Cmd -ge 0) {
        $sec = if ($Listen) { $Seconds } else { 2 }
        $ms = New-Object System.IO.MemoryStream
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalSeconds -lt $sec) {
            try { $b = $sp.ReadByte(); if ($b -ge 0) { $ms.WriteByte([byte]$b) } } catch { }
        }
        $buf = $ms.ToArray()
        Write-Host ("RX bytes: " + $buf.Length)
        # 切帧
        $i = 0
        while ($i -lt $buf.Length - 6) {
            if ($buf[$i] -eq 0xAA -and $buf[$i+1] -eq 0x55) {
                $len = [int]$buf[$i+2] -bor ([int]$buf[$i+3] -shl 8)
                if ($len -gt 0 -and ($i + 4 + $len + 2) -le $buf.Length) {
                    $pl = $buf[($i+4)..($i+3+$len)]
                    $crcRx = [int]$buf[$i+4+$len] -bor ([int]$buf[$i+5+$len] -shl 8)
                    $crcCalc = Get-Crc16 $pl
                    if ($crcCalc -eq $crcRx -and $pl[0] -eq 0x44 -and $pl[1] -eq 0x4D) {
                        $fid   = [int]$pl[4] -bor ([int]$pl[5] -shl 8)
                        $mode  = [int]$pl[12]
                        $flags = [int]$pl[13]
                        $luma  = [int]$pl[16]
                        $clip  = [int]$pl[18] -bor ([int]$pl[19] -shl 8)
                        $ae    = [int]$pl[20] -bor ([int]$pl[21] -shl 8)
                        $ag    = [int]$pl[22]
                        $fps   = (([int]$pl[24] -bor ([int]$pl[25] -shl 8)) / 10.0)
                        "{0,-4} frame={1,-6} mode={2} flags=0x{3:X2} luma={4,3} clip={5,3}permil ae={6,4} ag={7,3} fps={8,5:N1}" -f "[OK]", $fid, $mode, $flags, $luma, $clip, $ae, $ag, $fps
                    }
                    $i += 4 + $len + 2
                    continue
                }
            }
            $i++
        }
    }
}
finally { if ($sp.IsOpen) { $sp.Close() } }
