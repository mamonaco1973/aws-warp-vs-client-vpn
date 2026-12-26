<powershell>
# ==============================================================================
# First boot of windows.lab.internal: the local admin "labadmin" (password
# from Secrets Manager) and RDP with Network Level Authentication.
# Log: C:\ProgramData\cvw-userdata.log
# ==============================================================================

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
Start-Transcript -Path 'C:\ProgramData\cvw-userdata.log' -Append -Force

try {
    # Server 2025 images ship the modular AWS.Tools, not AWSPowerShell.
    # The instance role may take a few seconds to reach a new instance.
    Import-Module AWS.Tools.SecretsManager
    $json = $null
    for ($i = 1; $i -le 30; $i++) {
        try {
            $json = Get-SECSecretValue -SecretId '${user_secret}' `
                -Region us-east-1 | Select-Object -ExpandProperty SecretString
            break
        } catch {
            Start-Sleep -Seconds 10
        }
    }
    if (-not $json) { throw 'could not read the password' }
    $cred = $json | ConvertFrom-Json
    $password = ConvertTo-SecureString $cred.password -AsPlainText -Force

    if (-not (Get-LocalUser -Name $cred.username -ErrorAction SilentlyContinue)) {
        New-LocalUser -Name $cred.username -Password $password `
            -PasswordNeverExpires | Out-Null
        Add-LocalGroupMember -Group 'Administrators' -Member $cred.username
    }
    Write-Output "Created $($cred.username)"

    # RDP on, TLS only (2), Network Level Authentication on.
    $ts = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    Set-ItemProperty $ts -Name fDenyTSConnections -Value 0
    Set-ItemProperty "$ts\WinStations\RDP-Tcp" -Name SecurityLayer -Value 2
    Set-ItemProperty "$ts\WinStations\RDP-Tcp" -Name UserAuthentication -Value 1
    Enable-NetFirewallRule -DisplayGroup 'Remote Desktop'

    # A clean desktop at first sign-in: no Server Manager, no privacy
    # questions. New-Item -Force on an existing key throws, so test first.
    $sm   = 'HKLM:\SOFTWARE\Microsoft\ServerManager'
    $oobe = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE'
    foreach ($key in $sm, $oobe) {
        if (-not (Test-Path $key)) { New-Item $key | Out-Null }
    }
    Set-ItemProperty $sm -Name DoNotOpenServerManagerAtLogon -Value 1 -Type DWord
    Set-ItemProperty $oobe -Name DisablePrivacyExperience -Value 1 -Type DWord

    Write-Output 'user-data complete'
}
catch {
    Write-Output "FAILED: $_"
}
finally {
    Stop-Transcript | Out-Null
}
</powershell>
