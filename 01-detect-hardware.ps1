# Run this on the WINDOWS laptop, in PowerShell.
# Reports CPU / RAM / GPU / VRAM and checks the link to the Kali node.
# Usage:  powershell -ExecutionPolicy Bypass -File .\01-detect-hardware.ps1

param(
    [string]$KaliIP = "192.168.50.2"
)

$ErrorActionPreference = "Continue"

function Line { "-" * 58 }

Write-Output "=========================================================="
Write-Output " WINDOWS NODE HARDWARE REPORT   ($(Get-Date))"
Write-Output "=========================================================="

Line
Write-Output "HOST"
Line
$os = Get-CimInstance Win32_OperatingSystem
Write-Output "hostname : $env:COMPUTERNAME"
Write-Output "os       : $($os.Caption) $($os.Version)"

Line
Write-Output "CPU"
Line
Get-CimInstance Win32_Processor |
    Select-Object Name, NumberOfCores, NumberOfLogicalProcessors |
    Format-List

Line
Write-Output "MEMORY"
Line
$totalGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
$freeGB  = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
Write-Output "Total RAM : $totalGB GB"
Write-Output "Free  RAM : $freeGB GB"

Line
Write-Output "GPU"
Line
$nvsmi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
if ($nvsmi) {
    & nvidia-smi --query-gpu=name,memory.total,memory.free,driver_version,compute_cap --format=csv,noheader
    Write-Output ""
    $nvcc = Get-Command nvcc -ErrorAction SilentlyContinue
    if ($nvcc) {
        Write-Output "CUDA toolkit: $((& nvcc --version | Select-Object -Last 2) -join ' ')"
    } else {
        Write-Output "CUDA toolkit (nvcc): NOT on PATH."
        Write-Output "  Only needed if you build llama.cpp from source."
    }
} else {
    Write-Output "nvidia-smi not found on PATH."
    Write-Output "Video controllers detected:"
    Get-CimInstance Win32_VideoController |
        Select-Object Name, @{n='VRAM_GB';e={[math]::Round($_.AdapterRAM/1GB,1)}}, DriverVersion |
        Format-Table -AutoSize
    Write-Output "NOTE: Win32_VideoController AdapterRAM is unreliable above 4 GB."
    Write-Output "      Trust nvidia-smi if you have an NVIDIA card."
}

Line
Write-Output "DISK SPACE"
Line
Get-PSDrive -PSProvider FileSystem |
    Where-Object { $_.Used -ne $null } |
    Select-Object Name, @{n='Used_GB';e={[math]::Round($_.Used/1GB,1)}}, @{n='Free_GB';e={[math]::Round($_.Free/1GB,1)}} |
    Format-Table -AutoSize

Line
Write-Output "NETWORK"
Line
Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object { $_.IPAddress -notlike "127.*" } |
    Select-Object InterfaceAlias, IPAddress, PrefixLength |
    Format-Table -AutoSize

Get-NetAdapter | Where-Object Status -eq 'Up' |
    Select-Object Name, LinkSpeed, MacAddress |
    Format-Table -AutoSize

Write-Output "Reachability to Kali node ${KaliIP}:"
if (Test-Connection -ComputerName $KaliIP -Count 3 -Quiet) {
    Write-Output "  OK - Kali is reachable."
} else {
    Write-Output "  UNREACHABLE. Check cable/subnet and this laptop's firewall profile."
}

Write-Output ""
Write-Output "RPC port 50052 on Kali (will fail until the worker is running):"
$t = Test-NetConnection -ComputerName $KaliIP -Port 50052 -WarningAction SilentlyContinue
Write-Output "  TcpTestSucceeded: $($t.TcpTestSucceeded)"

Line
Write-Output "SUMMARY FOR SIZING"
Line
Write-Output "  Windows RAM  : $totalGB GB"
if ($nvsmi) {
    $vram = (& nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits) |
            ForEach-Object { [int]$_ } | Measure-Object -Sum
    Write-Output "  Windows VRAM : $([math]::Round($vram.Sum/1024,1)) GB"
}
Write-Output ""
Write-Output "Send this output plus the Kali report back to size the model."
