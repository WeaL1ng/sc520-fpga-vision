# probe_cmd.ps1 -- 发一条命令，记录命令前后每帧的到达时刻，验证 RX 是否真的收到
param([string]$Port="COM5", [int]$Cmd=0x11, [int]$Arg=0)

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

$sp = New-Object System.IO.Ports.SerialPort $Port,115200,None,8,one
$sp.ReadTimeout = 200
$sp.Open()
$sw = [Diagnostics.Stopwatch]::StartNew()
$buf = New-Object System.Collections.Generic.List[byte]
$events = New-Object System.Collections.Generic.List[object]
$sent = $false
$done = $false

# 命令帧
$payload = [byte[]](0x4D,0x43,($Cmd -band 0xFF),($Arg -band 0xFF))
$crc = Get-Crc16 $payload
$frameL = New-Object System.Collections.Generic.List[byte]
foreach ($b in @(0xAA,0x55,0x04,0x00)) { $frameL.Add([byte]$b) }
foreach ($b in $payload) { $frameL.Add([byte]$b) }
$frameL.Add([byte]($crc -band 0xFF))
$frameL.Add([byte](($crc -shr 8) -band 0xFF))
$frame = $frameL.ToArray()

$i = 0
while ($sw.ElapsedMilliseconds -lt 5000) {
    if (-not $sent -and $sw.ElapsedMilliseconds -ge 1500) {
        $sp.Write($frame,0,$frame.Length)
        $tag = "TX cmd=0x{0:X2} arg={1}" -f $Cmd, $Arg
        $events.Add([pscustomobject]@{t=$sw.ElapsedMilliseconds; ev=$tag; fid=$null; flags=$null})
        $sent = $true
    }
    try { $b = $sp.ReadByte(); if ($b -ge 0) { $buf.Add([byte]$b) } } catch { }
    # 简易切帧：每凑够 38 字节尝试解析
    while ($buf.Count -ge 38) {
        if ($buf[0] -eq 0xAA -and $buf[1] -eq 0x55) {
            $len = [int]$buf[2] -bor ([int]$buf[3] -shl 8)
            $total = 4 + $len + 2
            if ($buf.Count -lt $total) { break }
            $pl = $buf.GetRange(4,$len).ToArray()
            $crcRx = [int]$buf[4+$len] -bor ([int]$buf[5+$len] -shl 8)
            if ((Get-Crc16 $pl) -eq $crcRx -and $pl[0] -eq 0x44 -and $pl[1] -eq 0x4D) {
                $fid = [int]$pl[4] -bor ([int]$pl[5] -shl 8)
                $events.Add([pscustomobject]@{t=$sw.ElapsedMilliseconds; ev="RX frame"; fid=$fid; flags=("0x{0:X2}" -f [int]$pl[13])})
            }
            $buf.RemoveRange(0,$total)
        } else { $buf.RemoveAt(0) }
    }
}
$sp.Close()
$prev = $null
foreach ($e in $events) {
    $dt = if ($prev -ne $null) { $e.t - $prev } else { 0 }
    "{0,5} ms  (+{1,4} ms)  {2,-22} fid={3,-6} flags={4}" -f $e.t,$dt,$e.ev,$e.fid,$e.flags
    $prev = $e.t
}
