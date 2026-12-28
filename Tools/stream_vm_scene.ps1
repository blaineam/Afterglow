# Run in the throwaway VM's desktop by stream_vm.mjs while the app watches: the four-colour window
# (scene.ps1), the released streamer, and a tone, until the file `stop` appears.
$here = 'C:\Users\qa\afterglow'
Remove-Item "$here\stop", "$here\scene.log", "$here\streamer.txt" -ErrorAction SilentlyContinue
$scene = Start-Process powershell -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$here\scene.ps1", '-Log', "$here\scene.log"
Start-Sleep 3
. "$here\stream_vm_bridge.ps1"
[Bridge]::Start(47900, 47811)
$streamer = Start-Process "$here\afterglow-streamer.exe" -PassThru -WindowStyle Minimized -ArgumentList '--text', '--folder', "$here\paired" -RedirectStandardOutput "$here\streamer.txt"
$end = (Get-Date).AddMinutes(12)
while (-not (Test-Path "$here\stop") -and (Get-Date) -lt $end) { [console]::beep(440, 400); Start-Sleep -Milliseconds 100 }
Stop-Process -Id $streamer.Id, $scene.Id -Force -ErrorAction SilentlyContinue
